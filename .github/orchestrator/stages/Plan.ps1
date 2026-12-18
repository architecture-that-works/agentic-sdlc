#Requires -Version 7.0
<#
.SYNOPSIS
    Backlog gate, Plan -- the implementation plan, or Lean PRD synthesis + child issues (epics).

.DESCRIPTION
    Orchestrator library -- loaded by Orchestrator.psm1. The Plan step, Invoke-Plan
    (at the end of this file), dispatches on size: an ordinary issue gets the
    lightweight implementation-plan section; an EPIC (estimate >= DecomposeThreshold)
    is handed to Invoke-PlanDecomposition, which synthesises a Lean PRD and fans the
    epic out into child issues.

    Plan is the third readiness stage (refine -> architect -> plan) -- NOT a kanban
    lane. The GitHub issue is the cross-runtime carrier:
      * Blast-radius is read FROM the issue's ARCH-IMPACT body section (written by
        Architect.ps1) -- there is no .planning/ directory.
      * The Lean PRD is published as a BODY SECTION of the parent issue (between
        AGENT-PRD markers) -- not as a free-floating comment.

    Steps for one parent epic issue:
      1. Dedupe -- query open issues + grep `.out-of-scope.md` against the parent
         issue's key terms. Abort with a `🤖❌ Plan Aborted -- duplicate` signal
         comment (and WITHOUT granting readiness.planned) if overlap is found.
      2. PRD synthesis -- Claude produces a Lean PRD with the plan/SKILL.md six-
         section structure (Problem Statement, User Stories, Tracer Bullet,
         Implementation Decisions, Testing Decisions, Out of Scope) plus a
         children[] array sized >= 3.
      3. PRD published into the parent issue body section (AGENT-PRD markers); a
         signal comment announces it for downstream agents and humans.
      4. Child-issue emission -- sync.ps1 block format (LABELS:/ESTIMATE:/
         PRIORITY: header + one section per issue-template heading).
         children[0] is the tracer bullet; children are created over REST and their
         numbers recorded in the parent's carrier (`children`); the parent then ends
         at agent:split and is never built itself (#523).
      5. Heuristic:
           * wide blast OR open_questions[] non-empty -> human:decision
         Children may opt UP to human:decision via the synthesised PRD; never down.
#>

$ErrorActionPreference = 'Stop'
# Module-internal library -- loaded by Orchestrator.psm1 (which loads Config.ps1 and
# GitHub.ps1 first, so $KanbanStopWords, $KanbanRepo, $_Root, the AGENT-PRD /
# ARCH-IMPACT markers and the issue-body helpers are all in module scope). Not
# dot-sourced individually; carries no top-level param() block.

# ── Key-term extraction ──────────────────────────────────────────────────────
# Title → top-K content tokens after stop-word filtering. Used to query
# `gh issue list` for duplicates and to grep `.out-of-scope.md` headings.

function Get-PlanKeyTerms {
    param([string]$Title, [int]$Top = 5)
    $words = ($Title -replace '[^a-zA-Z0-9\s\-]', ' ' -split '\s+') |
        Where-Object { $_ -and $KanbanStopWords -notcontains $_.ToLower() -and $_.Length -ge 3 } |
        ForEach-Object { $_.ToLower() }
    $unique = [System.Collections.Generic.List[string]]::new()
    foreach ($w in $words) {
        if (-not $unique.Contains($w)) { $unique.Add($w) }
    }
    if ($unique.Count -gt $Top) { return @($unique[0..($Top - 1)]) }
    return @($unique)
}

# ── Out-of-scope overlap ─────────────────────────────────────────────────────
# Returns the `## ` headings in `.out-of-scope.md` whose text overlaps any
# key term — the plan-phase dedupe gate's machine source of truth.

function Find-OutOfScopeOverlap {
    param(
        [Parameter(Mandatory)][string]$OutOfScopePath,
        [Parameter(Mandatory)][string[]]$KeyTerms
    )
    if (-not (Test-Path $OutOfScopePath)) { return @() }
    $hits = [System.Collections.Generic.List[string]]::new()
    foreach ($line in (Get-Content $OutOfScopePath)) {
        if ($line -match '^##\s+(.+)$') {
            $heading  = $Matches[1].Trim()
            $haystack = $heading.ToLower()
            foreach ($term in $KeyTerms) {
                if (-not $term) { continue }
                $needle = [regex]::Escape($term.ToLower())
                if ($haystack -match "\b$needle\b") {
                    $hits.Add($heading)
                    break
                }
            }
        }
    }
    return @($hits)
}

# ── Open-issue overlap ───────────────────────────────────────────────────────

function Find-OpenIssueOverlap {
    param(
        [Parameter(Mandatory)][string[]]$KeyTerms,
        [int]$ExcludeIssue = 0
    )
    if (-not $KeyTerms -or $KeyTerms.Count -eq 0) { return @() }
    # gh issue list --search uses GitHub code-search syntax — only the first
    # 3 terms drive the query so noisy long titles do not over-constrain it.
    $query = ($KeyTerms | Select-Object -First 3) -join ' '
    $listJson = gh issue list --repo $KanbanRepo --search $query --state open `
        --json number,title --limit 20 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { return @() }
    try {
        $items = $listJson | ConvertFrom-Json -ErrorAction Stop
    } catch { return @() }
    return @(@($items) | Where-Object { $_.number -ne $ExcludeIssue })
}

# ── Blast radius (read from the issue's ARCH-IMPACT body section) ────────────
# The Architect step (Architect.ps1) writes the blast-radius impact
# INTO the issue body between ARCH-IMPACT markers — not a free-standing comment
# and not a .planning/ file. Read that section back so the Plan heuristic uses
# the freshest analysis on the cross-runtime carrier.

function Get-IssueBlastRadius {
    param([int]$IssueNumber)
    $body = gh issue view $IssueNumber --repo $KanbanRepo --json body --jq '.body' 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0 -or -not $body) { return '' }
    $pattern = [regex]::Escape($KanbanArchBeginMarker) + '(?<impact>.*?)' + [regex]::Escape($KanbanArchEndMarker)
    $match   = [regex]::Match($body, $pattern, [System.Text.RegularExpressions.RegexOptions]::Singleline)
    if ($match.Success) { return $match.Groups['impact'].Value.Trim() }
    return ''
}

# Narrow blast → at-risk is empty OR recommendation is "proceed".
# Missing report → treat as narrow (no signal of widespread risk).

function Test-NarrowBlast {
    param([string]$BlastText)
    if (-not $BlastText) { return $true }
    if ($BlastText -match '\*\*At-risk:\*\*\s*none\b')           { return $true }
    if ($BlastText -match '\*\*Recommendation:\*\*\s*proceed\b') { return $true }
    return $false
}

# ── Labelling heuristic ──────────────────────────────────────────────────────
# No label when blast is narrow AND there are no unresolved open_questions.
# Either signal flips the issue to human:decision — correctness for recursive issue
# creation matters more than throughput.

function Get-PlanLabel {
    param(
        [Parameter(Mandatory)][bool]$NarrowBlast,
        [int]$OpenQuestionCount = 0
    )
    if ($NarrowBlast -and $OpenQuestionCount -eq 0) { return '' }
    return 'human:decision'
}

# ── Child-issue block format (matches sync.ps1 ISSUE: ... END_ISSUE) ──
# Returns the body string for one child issue — header fields first, then one
# section per heading of the issue template (Get-IssueHeadings, lib/Util.ps1), in
# template order and in the style the template writes it. No heading is spelled
# here: the template is the one place they are written (#369). The block is
# identical in shape to a hand-written ISSUES.md block so existing tooling
# (sync.ps1, the refine phase parser) handles them unchanged.
#
# -Sections maps heading name → value (a hashtable, or the planner's JSON object).
# A list heading takes an array of strings, an inline heading a string. A heading
# with no value gets a placeholder line. -Footer is appended after the sections.

function Format-ChildIssue {
    param(
        [string]$Label,
        [int]$Estimate = 0,
        [string]$Priority,
        $Sections = @{},
        [string]$Footer = ''
    )
    $placeholder = '_(populated by plan synthesis)_'
    $sb = [System.Text.StringBuilder]::new()
    if ($Label) { $null = $sb.AppendLine("LABELS: $Label") }
    if ($Estimate -gt 0) { $null = $sb.AppendLine("ESTIMATE: $Estimate") }
    if ($Priority)       { $null = $sb.AppendLine("PRIORITY: $Priority") }
    if ($sb.Length -gt 0) { $null = $sb.AppendLine() }
    foreach ($heading in @(Get-IssueHeadings)) {
        $value = $null
        if ($Sections -is [System.Collections.IDictionary]) {
            if ($Sections.Contains($heading.Name)) { $value = $Sections[$heading.Name] }
        } elseif ($Sections -and $Sections.PSObject.Properties[$heading.Name]) {
            $value = $Sections.PSObject.Properties[$heading.Name].Value
        }
        $items = @(@($value) | Where-Object { $null -ne $_ -and "$_".Trim() } | ForEach-Object { "$_".Trim() })

        if ($heading.Style -eq 'inline') {
            $text = if ($items.Count -gt 0) { $items -join ' ' } else { $placeholder }
            $null = $sb.AppendLine("**$($heading.Name)**: $text")
            continue
        }
        $null = $sb.AppendLine("**$($heading.Name)**:")
        if ($items.Count -eq 0) { $items = @($placeholder) }
        $i = 1
        foreach ($item in $items) {
            $line = switch ($heading.Style) {
                'numbered' { "$i. $item" }
                'checkbox' { "- [ ] $item" }
                default    { "- $item" }
            }
            $null = $sb.AppendLine($line)
            $i++
        }
    }
    if ($Footer) {
        $null = $sb.AppendLine()
        $null = $sb.AppendLine($Footer.Trim())
    }
    return $sb.ToString().TrimEnd()
}

function New-ChildIssue {
    param(
        [Parameter(Mandatory)][int]$ParentNumber,
        [Parameter(Mandatory)][pscustomobject]$Child
    )
    $sections = if ($Child.PSObject.Properties['sections'] -and $Child.sections) { $Child.sections } else { @{} }
    $estimate = 0
    if ($Child.PSObject.Properties['estimate'] -and $null -ne $Child.estimate) { try { $estimate = [int]$Child.estimate } catch { $estimate = 0 } }
    $priority = ''
    if ($Child.PSObject.Properties['priority'] -and $Child.priority) { $priority = "$($Child.priority)" }
    # The planner's human:decision heuristic becomes a note for refine, not a label.
    $note = if ($Child.label -eq 'human:decision') {
        "_Planner note: wide blast radius or open questions — refine should confirm the decisions with the owner._`n`n"
    } else { '' }
    $body = Format-ChildIssue `
        -Label    '' `
        -Estimate $estimate `
        -Priority $priority `
        -Sections $sections `
        -Footer   "${note}Parent: #$ParentNumber"

    $tmp = New-TemporaryFile
    try {
        $body | Out-File $tmp.FullName -Encoding utf8
        # Created over REST, and the child's number read from the API's `number` field —
        # the parent's carrier records it (`children`), so it is never parsed from text.
        # No label at creation: a child is refined on open like any issue, and refine
        # (not the planner) decides whether it needs a decision from the owner.
        $out = gh api "repos/$KanbanRepo/issues" --method POST -f "title=$($Child.title)" -F "body=@$($tmp.FullName)" --jq '.number' 2>&1 | Out-String
        $number = 0
        if ($LASTEXITCODE -ne 0 -or -not [int]::TryParse($out.Trim(), [ref]$number) -or $number -le 0) {
            Write-Log "  ⚠️ Could not create child issue '$($Child.title)': $($out.Trim())" -Color Yellow
            return $null
        }
        return $number
    } finally {
        Remove-Item $tmp.FullName -ErrorAction SilentlyContinue
    }
}

# ── Lean PRD body section ───────────────────────────────────────────────────
# Renders the synthesised PRD into the parent issue body between AGENT-PRD
# markers ($KanbanPrdBeginMarker/$KanbanPrdEndMarker from GitHub.ps1).
# Idempotent — re-runs replace the previous block in place.

function Format-PRDSection {
    param([Parameter(Mandatory)][pscustomobject]$Prd)
    $stories = if ($Prd.PSObject.Properties['user_stories'] -and $Prd.user_stories) {
        ($Prd.user_stories | ForEach-Object { "- $_" }) -join "`n"
    } else { '- _(none stated)_' }
    $impl = if ($Prd.PSObject.Properties['implementation_decisions'] -and $Prd.implementation_decisions) {
        ($Prd.implementation_decisions | ForEach-Object { "- $_" }) -join "`n"
    } else { '- _(none stated)_' }
    $tests = if ($Prd.PSObject.Properties['testing_decisions'] -and $Prd.testing_decisions) {
        ($Prd.testing_decisions | ForEach-Object { "- $_" }) -join "`n"
    } else { '- _(none stated)_' }
    $oos = if ($Prd.PSObject.Properties['out_of_scope'] -and $Prd.out_of_scope) {
        ($Prd.out_of_scope | ForEach-Object { "- $_" }) -join "`n"
    } else { '- _(none stated)_' }
    $tracer = if ($Prd.PSObject.Properties['tracer_bullet'] -and $Prd.tracer_bullet) { $Prd.tracer_bullet } else { '_(not yet identified)_' }
    $problem = if ($Prd.PSObject.Properties['problem_statement'] -and $Prd.problem_statement) { $Prd.problem_statement } else { '_(not yet stated)_' }

    @"
$KanbanPrdBeginMarker
## Lean PRD

**Problem Statement**
$problem

**User Stories**
$stories

**Tracer Bullet**
$tracer

**Implementation Decisions**
$impl

**Testing Decisions**
$tests

**Out of Scope**
$oos
$KanbanPrdEndMarker
"@
}

function Set-PRDSection {
    param(
        [Parameter(Mandatory)][int]$IssueNumber,
        [Parameter(Mandatory)][pscustomobject]$Prd
    )
    # Format-PRDSection already embeds the AGENT-PRD markers (the announce comment
    # reuses the same rendered block), so upsert it directly rather than through
    # Set-IssueBodySection — that helper would wrap a SECOND marker pair around it.
    $section = Format-PRDSection -Prd $Prd
    $body = gh issue view $IssueNumber --repo $KanbanRepo --json body --jq '.body' 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Log "  ⚠️ Could not read issue body for #${IssueNumber} — skipping PRD section write." -Color Yellow
        return
    }
    $body = $body.TrimEnd("`r", "`n")
    $pattern = [regex]::Escape($KanbanPrdBeginMarker) + '.*?' + [regex]::Escape($KanbanPrdEndMarker)
    $opts    = [System.Text.RegularExpressions.RegexOptions]::Singleline
    if ([regex]::IsMatch($body, $pattern, $opts)) {
        # Callback-based Replace sidesteps $1/$& substitution in the replacement string.
        $newBody = [regex]::Replace($body, $pattern, { param($m) $section }, $opts)
    } else {
        $newBody = "$body`n`n$section"
    }
    $tmp = New-TemporaryFile
    try {
        $newBody | Out-File $tmp.FullName -Encoding utf8
        $out = gh issue edit $IssueNumber --repo $KanbanRepo --body-file $tmp.FullName 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            Write-Log "  ⚠️ Failed to write Lean PRD on #${IssueNumber}: $($out.Trim())" -Color Yellow
        }
    } finally {
        Remove-Item $tmp.FullName -ErrorAction SilentlyContinue
    }
}

# ── PRD synthesis (Claude) ──────────────────────────────────────────────────

function Invoke-PrdSynthesis {
    param([int]$IssueNumber)
    $issue = gh issue view $IssueNumber --repo $KanbanRepo --json title,body | ConvertFrom-Json

    # The child's sections follow the issue template's headings (#369).
    $sectionShape = (@(Get-IssueHeadings) | ForEach-Object {
        $shape = if ($_.Style -eq 'inline') { '"<text>"' } else { '["<item>", "<item>"]' }
        "        `"$($_.Name)`": $shape"
    }) -join ",`n"

    $prompt = @"
You are synthesising a Lean PRD from a refined GitHub Issue per the plan/SKILL.md schema.

ISSUE TITLE: $($issue.title)
ISSUE BODY:
$($issue.body)

Return ONLY valid JSON — no fences, no prose — matching this shape:
{
  "problem_statement": "<one paragraph from user's perspective; final sentence states the success criterion>",
  "user_stories": ["<As a ..., I want ..., so that ...>", "<...>", "<...>"],
  "tracer_bullet": "<single narrowest vertical slice that proves the pipe end-to-end>",
  "implementation_decisions": ["<schema/contract only — no file paths>"],
  "testing_decisions": ["<per behaviour: the existing table or test that gains rows, at the lowest level that can catch the bug; a new test only for new behaviour>"],
  "out_of_scope": ["<X — deferred because Y>"],
  "children": [
    {
      "title": "<short, action-oriented child issue title>",
      "label": "<leave empty, or 'human:decision'>",
      "estimate": 2,
      "priority": "P3",
      "sections": {
$sectionShape
      }
    }
  ]
}

Rules:
- "sections" has exactly one key per heading of the issue template, named as above:
  a list (array of strings) where the shape shows one, otherwise one string.
- children[0] MUST be the tracer bullet (narrowest vertical slice).
- >= 3 children in total.
- Assign the 'human:decision' label if the child genuinely needs a human decision
  (UX, credentials, business call). Otherwise leave the label empty.
  The orchestrator may upgrade to human:decision based on the blast-radius heuristic;
  it never downgrades.
- Estimates are one of $($EstimateScale -join '/') (Fibonacci). Use $($OrchestratorConfig.DecomposeThreshold) or more only when
  the child needs decomposition itself — prefer breaking it further.
- Priorities are $($PriorityScale -join ', '), $($PriorityScale[0]) the highest. Use P3 unless the child is explicitly higher.
"@

    $run = Invoke-EngineTask -Task 'Plan' -Prompt $prompt -Label 'PRD synthesis'
    Stop-StageOnUsageLimit -Run $run -Label 'PRD synthesis'
    if ($run.Outcome -ne 'finished') { throw "The engine's PRD synthesis failed: $($run.Cause)`n$($run.Output)" }
    $raw = $run.Reply
    $json = $raw.Trim()
    if ($json -match '(?s)```(?:json)?\s*(\{.+\})\s*```') { $json = $Matches[1] }
    return ($json | ConvertFrom-Json -ErrorAction Stop)
}

# ── Epic decomposition entry point ───────────────────────────────────────────
# Called by Invoke-Plan (below) when the issue is an epic. Returns
# { Outcome = 'split'; Children = <the child numbers> } once the children exist — the
# refine run then ends at agent:split, never agent:backlog (#523) — or $null when it
# aborts (duplicate / zero children). On abort it deliberately does NOT set
# readiness.planned, so the refine → architect → plan stays closed for a duplicate epic.
#
# The carrier's `children` is the one record of the split. A second run on an issue that
# already has it creates nothing and ends at agent:split again; a split that created no
# child is a retryable failure and marks nothing planned.

function Invoke-PlanDecomposition {
    param([int]$IssueNumber)
    Write-Log "  Plan — decomposing epic #$IssueNumber into child issues" -Color Yellow

    $state = Get-IssueState -IssueNumber $IssueNumber
    if ($state -and $state.PSObject.Properties['children'] -and @($state.children | Where-Object { $_ }).Count -gt 0) {
        $known = @($state.children | Where-Object { $_ } | ForEach-Object { [int]$_ })
        Write-Log "  #$IssueNumber was already split into $($known.Count) child issue(s) — none created again." -Color DarkGray
        return [pscustomobject]@{ Outcome = 'split'; Children = $known }
    }

    $issue = gh issue view $IssueNumber --repo $KanbanRepo --json title,body | ConvertFrom-Json

    # ── 1. Dedupe ───────────────────────────────────────────────────────────
    $keyTerms = Get-PlanKeyTerms -Title $issue.title -Top 5
    Write-Log "  Key terms: $($keyTerms -join ', ')" -Color DarkGray

    $oosPath     = "$_Root\.out-of-scope.md"
    $oosOverlap  = Find-OutOfScopeOverlap -OutOfScopePath $oosPath -KeyTerms $keyTerms
    $openOverlap = Find-OpenIssueOverlap  -KeyTerms       $keyTerms -ExcludeIssue $IssueNumber

    if (@($oosOverlap).Count -gt 0 -or @($openOverlap).Count -gt 0) {
        $msg = [System.Text.StringBuilder]::new()
        $null = $msg.AppendLine('🤖❌ Plan Aborted — duplicate')
        $null = $msg.AppendLine()
        if (@($oosOverlap).Count -gt 0) {
            $null = $msg.AppendLine('**Out-of-scope overlap:**')
            foreach ($h in $oosOverlap) { $null = $msg.AppendLine("- $h") }
        }
        if (@($openOverlap).Count -gt 0) {
            if (@($oosOverlap).Count -gt 0) { $null = $msg.AppendLine() }
            $null = $msg.AppendLine('**Open-issue overlap:**')
            foreach ($i in $openOverlap) { $null = $msg.AppendLine("- #$($i.number) $($i.title)") }
        }
        Add-Comment -Number $IssueNumber -Body $msg.ToString().TrimEnd()
        Write-Log "  Plan aborted — duplicate detected for issue #$IssueNumber" -Color Red
        return $null
    }

    # ── 2. PRD synthesis ────────────────────────────────────────────────────
    $prd = Invoke-PrdSynthesis -IssueNumber $IssueNumber

    # ── 3. Publish PRD to body section + announce via signal comment ────────
    Set-PRDSection -IssueNumber $IssueNumber -Prd $prd
    $announce = Format-PRDSection -Prd $prd
    Add-Comment -Number $IssueNumber -Body "🤖 Plan — Lean PRD published`n`n$announce"
    Write-Log "  Lean PRD written into #$IssueNumber body and announced via signal comment" -Color Green

    # ── 4. Labelling heuristic ──────────────────────────────────────────────
    $blastText = Get-IssueBlastRadius -IssueNumber $IssueNumber
    $narrow    = Test-NarrowBlast -BlastText $blastText
    $state     = Get-IssueState -IssueNumber $IssueNumber
    $openCount = if ($state -and $state.open_questions) { @($state.open_questions).Count } else { 0 }
    $defaultLabel = Get-PlanLabel -NarrowBlast $narrow -OpenQuestionCount $openCount
    Write-Log "  Heuristic: narrowBlast=$narrow openQuestions=$openCount → default label = $defaultLabel" -Color DarkGray

    # ── 5. Child-issue emission ─────────────────────────────────────────────
    $children = if ($prd.PSObject.Properties['children']) { @($prd.children) } else { @() }
    if ($children.Count -eq 0) {
        Write-Log "  ⚠️ PRD synthesis returned zero children — nothing to emit." -Color Yellow
        Add-Comment -Number $IssueNumber -Body '🤖⚠️ Plan — PRD synthesis returned zero children; decomposition skipped.'
        return $null
    }

    $created = [System.Collections.Generic.List[int]]::new()
    $lines   = [System.Collections.Generic.List[string]]::new()
    foreach ($c in $children) {
        # Children may opt UP to human:decision (Claude flagged it as such); the heuristic
        # may opt the orchestrator's default UP to human:decision — never down.
        $modelLabel = if ($c.PSObject.Properties['label'] -and $c.label) { "$($c.label)" } else { '' }
        $effective  = if ($modelLabel -eq 'human:decision' -or $defaultLabel -eq 'human:decision') { 'human:decision' } else { '' }
        $c | Add-Member -NotePropertyName label -NotePropertyValue $effective -Force

        $number = New-ChildIssue -ParentNumber $IssueNumber -Child $c
        if ($number) {
            $created.Add($number)
            $note = if ($effective) { " ($effective)" } else { '' }
            $lines.Add("- #$number — $($c.title)$note")
        }
    }

    # No child, no split: the parent is neither planned nor queued, and the attempt is retried.
    if ($created.Count -eq 0) {
        Stop-Stage -Outcome failed -Message 'Plan: no child issue could be created'
    }

    # The children first, then readiness: the record of the split is never missing from
    # a parent marked planned.
    $state = Get-IssueState -IssueNumber $IssueNumber
    if (-not $state) {
        Stop-Stage -Outcome blocked -Message ("Plan: created the child issues $(($created | ForEach-Object { "#$_" }) -join ', ') " +
            "but could not read the carrier of #$IssueNumber to record them — fix its AGENT-STATE block and record them under ``children``.")
    }
    $state | Add-Member -NotePropertyName children -NotePropertyValue @($created) -Force
    Set-PlanningState -IssueNumber $IssueNumber -State $state

    $summary = "🤖 Plan — decomposition complete`n`n" +
               "**Children emitted**: $($created.Count)`n" +
               ($lines -join "`n")
    Add-Comment -Number $IssueNumber -Body $summary

    Set-PlanningReadiness -IssueNumber $IssueNumber -Stage 'planned' -StageLabel 'plan' -PopulatedBy 'plan-decomposition'
    Write-Log "  Plan decomposition complete for #$IssueNumber — $($created.Count) child(ren) created." -Color Green
    return [pscustomobject]@{ Outcome = 'split'; Children = @($created) }
}

# ── Docs read subsection ─────────────────────────────────────────────────────
# Renders the `### Docs read` subsection of the Implementation Plan from the checked
# answer's docs_read field (#528) — never from the model's markdown. Exactly one shape
# holds: entries (one line each) or a none_reason. Every entry's link must be on a host
# of the approved documentation sites (-ApprovedHosts, the AllowedWebDomains setting),
# matched exactly as the site list writes it. Anything else throws, so the attempt fails
# and is retried before a word is written to the issue.

function Format-DocsReadSection {
    param(
        $DocsRead,
        [string[]]$ApprovedHosts = @()
    )
    if ($null -eq $DocsRead) { throw "Plan: the engine's checked answer holds no docs_read." }
    $entries = if ($DocsRead.PSObject.Properties['entries']) { @($DocsRead.entries | Where-Object { $_ }) } else { @() }
    $reason  = if ($DocsRead.PSObject.Properties['none_reason']) { "$($DocsRead.none_reason)".Trim() } else { '' }
    if (($entries.Count -gt 0) -eq [bool]$reason) {
        throw "Plan: docs_read must hold either entries or a none_reason, exactly one of them."
    }
    if (-not $entries) { return "### Docs read`n`nnone — $reason" }

    $lines = foreach ($e in $entries) {
        $fields = foreach ($name in 'package', 'version', 'url', 'practice') {
            $value = if ($e.PSObject.Properties[$name]) { "$($e.$name)".Trim() } else { '' }
            if (-not $value) { throw "Plan: a docs_read entry has no $name." }
            $value
        }
        $uri = $null
        $docsHost = if ([uri]::TryCreate($fields[2], [System.UriKind]::Absolute, [ref]$uri)) { $uri.Host } else { $fields[2] }
        if (-not ($ApprovedHosts | Where-Object { $_ -ieq $docsHost })) {
            throw "Plan: Docs read link host '$docsHost' is not an approved documentation site."
        }
        "- $($fields[0]) $($fields[1]) — $($fields[2]) — $($fields[3])"
    }
    return "### Docs read`n`n$($lines -join "`n")"
}

# ── Plan (Backlog gate, third step) ───────────────────────────────────────────
# Dispatches on issue size:
#   * EPIC (estimate ≥ DecomposeThreshold) — too big to implement directly, so
#     decompose it into child issues via Lean PRD synthesis (Invoke-PlanDecomposition,
#     above). That path owns its own readiness/abort semantics.
#   * ordinary issue — write an ordered implementation plan into the body and mark
#     readiness.planned. A failure throws: the orchestrator's attempt loop retries it.
# Returns how the plan ended, a name from $StageOutcomes on .Outcome: 'split' with
# .Children for an epic split into child issues, 'done' otherwise.
function Invoke-Plan {
    param([int]$Number)
    Write-Log "  Plan — issue #$Number" -Color Yellow

    # Epic → hand off to decomposition (it sets readiness.planned on success, and
    # deliberately withholds it on a duplicate/zero-children abort so the gate stays
    # closed).
    $estimate = Get-IssueEstimate -IssueNumber $Number
    if ($estimate -ge $OrchestratorConfig.DecomposeThreshold) {
        Write-Log "  Estimate $estimate ≥ $($OrchestratorConfig.DecomposeThreshold) — epic; decomposing into child issues." -Color DarkGray
        $split = Invoke-PlanDecomposition -IssueNumber $Number
        if ($split) { return $split }
        return [pscustomobject]@{ Outcome = 'done' }
    }

    $issue = gh issue view $Number --repo $KanbanRepo --json title,body | ConvertFrom-Json

    $prompt = @"
You are writing a concise implementation plan for a GitHub issue that has already
been refined and had its architectural impact analysed.

ISSUE TITLE: $($issue.title)
ISSUE BODY:
$($issue.body)
$(Format-OwnerComments -IssueNumber $Number)
Before you plan, read the repository with your tools: first the Module Map and the
Issue-Type Index of CONTEXT.md (the project's paths) and TEMPLATE.md (the
template-owned paths), then the files you plan to change.

The Architecture Impact section above is binding where it places logic: for each
line of its Placement list, ``paths_to_modify`` includes that line's owning file, and
the plan never puts that logic in another file; reuse the functions it names. Plan a
split for each file its Purpose risks list names. When Placement reads ``unknown``,
place the logic by the Module Map yourself. Follow the plan skill's § Placement.

Write an ordered implementation plan: the concrete steps an engineer (or coding
agent) will take to satisfy every requirement and acceptance criterion, in order.
Reference the files the plan changes. Name the existing test file or table that gains rows;
add a test file only for new behaviour (.agents/skills/implement/REFERENCE.md § Test Strategy).
Keep it tight — 3 to 8 numbered steps, no preamble.

Read the official docs of each package that is new to the repository or central to
the change, with your web tool and from the approved documentation sites only (the
hosts in .github/allowed-web-domains.txt). Read the docs version uv.lock pins where
the site versions its docs; otherwise read the latest, which covers anything outside
uv.lock. When no package qualifies, read nothing and say why in one line. Follow the
plan skill's § Docs read.

Your answer has three fields, checked against the plan skill's answer.schema.json:
- ``plan_markdown``: the ordered implementation plan in markdown, no preamble.
- ``paths_to_modify``: every relative repository path the plan creates or changes.
  Each path is a file you found in the repository, or one the plan creates —
  never a path you guessed.
- ``docs_read``: either ``entries`` — one per package read, each with ``package``,
  ``version`` (the uv.lock version, or ``latest``), ``url`` (the page, on an approved
  host) and ``practice`` (the one practice from it the change follows) — or
  ``none_reason``, one line, when no package qualifies. The orchestrator writes it
  under the plan as its Docs read subsection; do not repeat it in ``plan_markdown``.
"@

    $schema = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '../../../.agents/skills/plan/answer.schema.json') |
              ConvertFrom-Json | ConvertTo-Json -Depth 20 -Compress

    # No plan, no readiness: a run that did not finish with a checked answer fails this
    # attempt with the engine's cause, and the orchestrator retries. Nothing is written to
    # the issue before the answer is in hand.
    $run = Invoke-EngineTask -Task 'Plan' -Prompt $prompt -Label 'Plan' `
        -Tools 'Read', 'Glob', 'Grep' -MaxTurns $OrchestratorConfig.MaxTurns_Plan -Schema $schema
    Stop-StageOnUsageLimit -Run $run -Label 'Plan'
    if ($run.Outcome -ne 'finished' -or $null -eq $run.Answer) {
        $why = if ($run.Cause) { $run.Cause } else { "the run ended on $($run.Outcome) without a checked answer" }
        throw "Plan: the engine returned no implementation plan ($why)"
    }
    $result = $run.Answer
    $planMd = "$($result.plan_markdown)".Trim()
    if (-not $planMd) {
        throw "Plan: the engine's checked answer holds an empty plan_markdown."
    }

    $docsRead = Format-DocsReadSection -DocsRead $result.docs_read -ApprovedHosts @($OrchestratorConfig.AllowedWebDomains)

    $section = "## Implementation Plan`n`n$planMd`n`n$docsRead"
    $ok = Set-IssueBodySection -IssueNumber $Number `
        -BeginMarker $KanbanPlanBeginMarker -EndMarker $KanbanPlanEndMarker -Markdown $section
    if ($ok) { Write-Log "  Implementation Plan written to issue #$Number body." -Color DarkGray }

    Set-PlanningReadiness -IssueNumber $Number -Stage 'planned' -StageLabel 'plan' -PopulatedBy "plan ($($OrchestratorConfig.Engine))"

    # Writable-path gate: a plan that touches a path outside WritablePaths cannot be
    # auto-implemented. readiness.planned still goes true (the plan was written) —
    # the injected open question is what blocks Test-Readiness and routes to
    # Request-Decisions, the same human:decision flow an unresolved question uses.
    # Paths outside WritablePaths are a *proposal*, not a question (#285). The agent
    # implements them like anything else; ship then holds the PR at human:approval
    # with the files and their diffstat named, and the owner merges or rejects. The
    # PR is never auto-merged, so the change is a proposal the owner approves.
    #
    # This used to inject an open question, which was unanswerable by construction:
    # Invoke-Plan regenerates it from the plan on every run, so answering it re-ran
    # architect and plan, which re-created it. #273 looped three times that way, and
    # the question's own recommended answer was "implement it hands-on" — a question
    # whose best outcome is "the orchestrator cannot help you" should not be asked.
    $plannedPaths = @($result.paths_to_modify | Where-Object { $_ })
    $proposed     = Get-UnwritablePaths -Paths $plannedPaths

    # Get-IssueState returns $null when the carrier cannot be parsed. Skip the write
    # rather than crash the stage: ship re-derives the proposal from the PR diff, so
    # an unwritten note costs an early warning, not the hold itself.
    $state = Get-IssueState -IssueNumber $Number
    if ($state) {
        # Drop the legacy question so issues the old gate parked unblock on their next
        # plan run instead of needing the carrier edited by hand.
        $open  = @($state.open_questions | Where-Object { $_ })
        $kept  = @($open | Where-Object { "$($_.text)" -notlike '*outside the agent-writable allowlist*' })
        $dirty = $kept.Count -ne $open.Count

        if ($proposed.Count -gt 0) {
            $state | Add-Member -NotePropertyName proposed_paths -NotePropertyValue $proposed -Force
            $dirty = $true
        }
        if ($dirty) {
            $state.open_questions = $kept
            Set-PlanningState -IssueNumber $Number -State $state
        }
    } else {
        Write-Log "  ⚠️ Carrier unreadable on #${Number} — skipping the proposal note; ship still derives it from the PR." -Color Yellow
    }
    if ($proposed.Count -gt 0) {
        Write-Log "  Plan proposes $($proposed.Count) path(s) outside the write allowlist — the PR will be held for approval." -Color DarkGray
    }

    if ($proposed.Count -gt 0) {
        Add-Comment -Number $Number -Body ("🤖 Proposal — this plan changes files outside the agent write allowlist`n`n" +
            (($proposed | ForEach-Object { "- ``$_``" }) -join "`n") +
            "`n`nThe agent will implement them, but the PR will **not** be merged automatically: it is held at " +
            "``human:approval`` with the exact diff for you to approve or reject. Nothing here reaches the default branch without you.")
    }

    Add-Comment -Number $Number -Body '· planned — implementation plan written to issue body'
    Write-Log "  Issue #$Number — readiness.planned ✓" -Color Green
    return [pscustomobject]@{ Outcome = 'done' }
}
