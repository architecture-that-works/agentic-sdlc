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
      * The Lean PRD is published as a BODY SECTION of the parent issue (between
        AGENT-PRD markers) -- not as a free-floating comment.

    Steps for one parent epic issue:
      1. Open questions -- while the carrier still holds one, the epic is held: refine
         asks the owner first, and the split waits until every question is answered,
         so the owner's decisions reach the children (#667).
      2. PRD synthesis -- Claude produces a Lean PRD with the plan/SKILL.md six-
         section structure (Problem Statement, User Stories, Tracer Bullet,
         Implementation Decisions, Testing Decisions, Out of Scope) plus a
         children[] array sized >= 3, as a checked answer (plan/prd.schema.json).
      3. PRD published into the parent issue body section (AGENT-PRD markers); a
         signal comment announces it for downstream agents and humans.
      4. Child-issue emission -- one section per issue-template heading; no label,
         estimate or priority line (refine sizes children). children[0] is the tracer
         bullet; every child is opened through New-AgentIssue (lib/GitHub.ps1) -- title
         and body only, no label, ending with the Parent footer -- and its number
         recorded in the parent's carrier (`children`); the parent then ends at
         agent:split and is never built itself (#523).
      5. A child the synthesised PRD marks needs_owner gets an advisory planner note in
         its body for refine, never a label: refine, not the planner, decides whether to
         ask the owner.
#>

$ErrorActionPreference = 'Stop'
# Module-internal library -- loaded by Orchestrator.psm1 (which loads Config.ps1 and
# GitHub.ps1 first, so the AGENT-PRD markers and the issue-body helpers are in module
# scope). Not dot-sourced individually; carries no top-level param() block.

# Decision: whether one child needs the owner — the synthesised PRD says so for that child.
# It is an advisory note for refine, never a label.
function Test-ChildNeedsOwner {
    param([Parameter(Mandatory)][pscustomobject]$Child)
    return [bool]($Child.PSObject.Properties['needs_owner'] -and $Child.needs_owner -eq $true)
}

# Decision: the open-question count of a carrier; 0 when it is unreadable or holds none.
# An epic is split only at 0 (Invoke-PlanDecomposition).
function Measure-OpenQuestions {
    param($State)
    if ($State -and $State.open_questions) { return @($State.open_questions).Count }
    return 0
}

# ── Child-issue body ─────────────────────────────────────────────────────────
# Returns the body string for one child issue: one section per heading of the issue
# template (-Headings: Get-IssueHeadings, lib/Util.ps1, read by the caller and passed
# in), in template order and in the style the template writes it (Format-HeadingBlock,
# lib/Util.ps1). No heading is spelled here: the template is the one place they are
# written (#369). Nothing else goes above the
# headings — no label, estimate or priority line: refine sizes a child on the board
# like any other issue (#539).
#
# -Sections maps heading name → value (a hashtable, or the planner's JSON object).
# A list heading takes an array of strings, an inline heading a string. A heading
# with no value gets a placeholder line. -Footer is appended after the sections.

function Format-ChildIssue {
    param(
        [Parameter(Mandatory)][object[]]$Headings,
        $Sections = @{},
        [string]$Footer = ''
    )
    $blocks = foreach ($heading in $Headings) {
        $value = $null
        if ($Sections -is [System.Collections.IDictionary]) {
            if ($Sections.Contains($heading.Name)) { $value = $Sections[$heading.Name] }
        } elseif ($Sections -and $Sections.PSObject.Properties[$heading.Name]) {
            $value = $Sections.PSObject.Properties[$heading.Name].Value
        }
        Format-HeadingBlock -Heading $heading -Items @(@($value) | Where-Object { $null -ne $_ } | ForEach-Object { "$_" })
    }
    $body = @($blocks) -join "`n"
    if ($Footer) { $body += "`n`n$($Footer.Trim())" }
    return $body.TrimEnd()
}

# The body of one child issue from the planner's child object: its sections, then the
# parent's owner decisions (-Inherited: Format-InheritedDecisions) and the advisory planner
# note when it needs the owner. New-AgentIssue adds the `Parent: #<n>` line. An empty
# -Inherited gives today's body, byte for byte.
function Format-PlanChildBody {
    param(
        [Parameter(Mandatory)][pscustomobject]$Child,
        [Parameter(Mandatory)][object[]]$Headings,
        [bool]$NeedsOwner = $false,
        [string]$Inherited = ''
    )
    $sections = if ($Child.PSObject.Properties['sections'] -and $Child.sections) { $Child.sections } else { @{} }
    $note = if ($NeedsOwner) { '_Planner note: needs a human decision — refine should confirm it with the owner._' } else { '' }
    $footer = @($Inherited, $note | Where-Object { $_ }) -join "`n`n"
    return Format-ChildIssue -Headings $Headings -Sections $sections -Footer $footer
}

# Decision: the parent's owner decisions as the section plan writes into every child of a
# split (#667) — '' when the owner decided nothing, else the INHERITED-DECISIONS block: one
# intro line, then `- <text> → <decision> (#<parent>)` per owner decision in carrier order,
# copied word for word from the carrier, never written by a model.
function Format-InheritedDecisions {
    param([object[]]$Decided = @(), [Parameter(Mandatory)][int]$ParentNumber)
    $owner = @($Decided | Where-Object { Test-OwnerDecision -Record $_ })
    if ($owner.Count -eq 0) { return '' }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add($KanbanInheritedBeginMarker)
    $lines.Add("Decided by the owner on parent #${ParentNumber}; they apply where they concern this issue:")
    $lines.Add('')
    foreach ($q in $owner) { $lines.Add("- $($q.text) → $($q.decision) (#$ParentNumber)") }
    $lines.Add($KanbanInheritedEndMarker)
    return $lines -join "`n"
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
    # reuses the same rendered block), so splice it with Update-BodySection directly
    # rather than through Set-IssueBodySection — that helper would wrap a SECOND
    # marker pair around it.
    $body = Read-IssueBody -IssueNumber $IssueNumber -What 'PRD section'
    $newBody = Update-BodySection -Body $body -BeginMarker $KanbanPrdBeginMarker `
        -EndMarker $KanbanPrdEndMarker -Section (Format-PRDSection -Prd $Prd)
    Write-IssueBody -IssueNumber $IssueNumber -Body $newBody -What 'Lean PRD'
}

# ── PRD synthesis (Claude) ──────────────────────────────────────────────────

# The PRD synthesis call, against the plan skill's PRD schema: the checked answer, never
# the reply text. A usage limit pauses the stage; any other end without a checked answer
# throws (ConvertFrom-PrdRun).
function Invoke-PrdSynthesis {
    param([int]$IssueNumber)
    $issue  = Read-Issue -IssueNumber $IssueNumber -What 'PRD'
    $prompt = Format-PrdPrompt -Title $issue.title -Body $issue.body -Headings @(Get-IssueHeadings) `
        -DecomposeThreshold $OrchestratorConfig.DecomposeThreshold
    # The copy read when the module was imported, never the branch's.
    $schema = Get-StageSchema -Stage plan -Name Prd
    $run = Invoke-EngineTask -Task 'Plan' -Prompt $prompt -Label 'PRD synthesis' -Schema $schema
    Stop-StageOnUsageLimit -Run $run -Label 'PRD synthesis'
    return ConvertFrom-PrdRun -Run $run
}

# Decision: the PRD synthesis prompt. The child's sections follow the issue template's
# -Headings (#369); -DecomposeThreshold is the size at which an issue is split.
function Format-PrdPrompt {
    param(
        [string]$Title,
        [string]$Body,
        [Parameter(Mandatory)][object[]]$Headings,
        $DecomposeThreshold
    )
    $sectionShape = ($Headings | ForEach-Object {
        $shape = if ($_.Style -eq 'inline') { '"<text>"' } else { '["<item>", "<item>"]' }
        "        `"$($_.Name)`": $shape"
    }) -join ",`n"

    return @"
You are synthesising a Lean PRD from a refined GitHub Issue per the plan/SKILL.md schema.

ISSUE TITLE: $Title
ISSUE BODY:
$Body

Your answer is checked against the plan skill's prd.schema.json, in this shape:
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
      "needs_owner": false,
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
- Set "needs_owner" to true if the child genuinely needs a human decision
  (UX, credentials, business call); otherwise false. Never name a label: the
  orchestrator opens every child without one.
- Keep each child small enough to build without decomposing it again: an issue sized
  $DecomposeThreshold story points or more is split. Refine sizes and prioritises every child.
"@
}

# Decision: the synthesised PRD — the engine run's checked answer. Throws when the run
# did not finish with one (failed, no_answer); the reply text is never read.
function ConvertFrom-PrdRun {
    param([Parameter(Mandatory)]$Run)
    if ($Run.Outcome -ne 'finished' -or $null -eq $Run.Answer) {
        throw "The engine's PRD synthesis gave no checked answer: $($Run.Cause)`n$($Run.Output)"
    }
    return $Run.Answer
}

# ── The epic test (#564) ─────────────────────────────────────────────────────

# Decision: an issue is an epic when the estimate its carrier records is at or above
# -Threshold (DecomposeThreshold). No estimate (0) is no epic.
function Test-IsEpic {
    param([int]$Estimate, [int]$Threshold)
    return $Estimate -gt 0 -and $Estimate -ge $Threshold
}

# ── Epic decomposition entry point ───────────────────────────────────────────
# Called by Invoke-Plan (below) when the issue is an epic. It never falls through to a
# build (#564); it returns how the plan ended, a name from $StageOutcomes on .Outcome:
#   split   { Children = <the child numbers> } once the children exist — the refine run
#           ends at agent:split, never agent:backlog (#523)
#   held    the carrier still holds an open question (#667): readiness.planned is withheld,
#           and the refine run asks the owner (human:decision); the split runs once every
#           question is answered
# A PRD with zero children ends the attempt 'failed'.
#
# The carrier's `children` is the one record of the split. A second run on an issue that
# already has it creates nothing and ends at agent:split again; a split that created no
# child is a retryable failure and marks nothing planned.

function Invoke-PlanDecomposition {
    param([int]$IssueNumber)
    Write-Log "  Plan — decomposing epic #$IssueNumber into child issues" -Color Yellow

    # Everything up to the first engine call fails before the agent runs (#565).
    try {
        $state = Get-IssueState -IssueNumber $IssueNumber
        $known = @(Select-SplitChildren -State $state)
        if ($known.Count -gt 0) {
            Write-Log "  #$IssueNumber was already split into $($known.Count) child issue(s) — none created again." -Color DarkGray
            return [pscustomobject]@{ Outcome = 'split'; Children = $known }
        }
    } catch { Set-BeforeAgent -ErrorRecord $_; throw }

    # ── 1. Open questions ───────────────────────────────────────────────────
    # An open question is asked before the split, never after: the children are opened
    # once the owner has answered, so every decision reaches them (#667).
    $openCount = Measure-OpenQuestions -State $state
    if ($openCount -gt 0) {
        Write-Log "  #$IssueNumber has $openCount open question(s) — the split waits on the owner." -Color Yellow
        return [pscustomobject]@{ Outcome = 'held' }
    }

    # ── 2. PRD synthesis ────────────────────────────────────────────────────
    $prd = Invoke-PrdSynthesis -IssueNumber $IssueNumber

    # ── 3. Publish PRD to body section + announce via signal comment ────────
    Set-PRDSection -IssueNumber $IssueNumber -Prd $prd
    $announce = Format-PRDSection -Prd $prd
    Add-Comment -Number $IssueNumber -Body "🤖 Plan — Lean PRD published`n`n$announce"
    Write-Log "  Lean PRD written into #$IssueNumber body and announced via signal comment" -Color Green

    # ── 4. Inherited decisions ──────────────────────────────────────────────
    $state = Get-IssueState -IssueNumber $IssueNumber
    # The owner's decisions on this issue go into every child, from the carrier just read (#667).
    $inherited = Format-InheritedDecisions -Decided @($state.decided_questions) -ParentNumber $IssueNumber

    # ── 5. Child-issue emission ─────────────────────────────────────────────
    $children = @(Select-PrdChildren -Prd $prd)
    # No child, no split: the epic is never handed on as an ordinary issue (#564).
    if ($children.Count -eq 0) {
        Stop-Stage -Outcome failed -Message 'Plan: PRD synthesis returned zero children'
    }

    $headings = @(Get-IssueHeadings)
    $created  = [System.Collections.Generic.List[int]]::new()
    $emitted  = [System.Collections.Generic.List[object]]::new()
    foreach ($c in $children) {
        $needsOwner = Test-ChildNeedsOwner -Child $c
        $number = New-AgentIssue -ParentNumber $IssueNumber -Title "$($c.title)" `
            -Body (Format-PlanChildBody -Child $c -Headings $headings -NeedsOwner $needsOwner -Inherited $inherited)
        if ($number) {
            $created.Add($number)
            $emitted.Add([pscustomobject]@{ Number = $number; Title = "$($c.title)"; NeedsOwner = $needsOwner })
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

    Add-Comment -Number $IssueNumber -Body (Format-DecompositionSummary -Emitted $emitted)

    Set-PlanningReadiness -IssueNumber $IssueNumber -Stage 'planned' -StageLabel 'plan' -PopulatedBy 'plan-decomposition'
    Write-Log "  Plan decomposition complete for #$IssueNumber — $($created.Count) child(ren) created." -Color Green
    return [pscustomobject]@{ Outcome = 'split'; Children = @($created) }
}

# Decision: the child numbers a carrier already records under `children`; @() when it
# is unreadable or records none.
function Select-SplitChildren {
    param($State)
    if (-not ($State -and $State.PSObject.Properties['children'])) { return @() }
    return @($State.children | Where-Object { $_ } | ForEach-Object { [int]$_ })
}

# Decision: the children the synthesised PRD lists; @() when it lists none.
function Select-PrdChildren {
    param([Parameter(Mandatory)]$Prd)
    if ($Prd.PSObject.Properties['children']) { return @($Prd.children) }
    return @()
}

# Decision: the decomposition-complete comment, one line per emitted child
# ({ Number; Title; NeedsOwner }).
function Format-DecompositionSummary {
    param([object[]]$Emitted = @())
    $lines = foreach ($e in $Emitted) {
        $note = if ($e.NeedsOwner) { ' (needs the owner)' } else { '' }
        "- #$($e.Number) — $($e.Title)$note"
    }
    return "🤖 Plan — decomposition complete`n`n" +
           "**Children emitted**: $(@($Emitted).Count)`n" +
           (@($lines) -join "`n")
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
#   * EPIC (the carrier's estimate ≥ DecomposeThreshold, Test-IsEpic) — too big to
#     implement directly, so decompose it into child issues via Lean PRD synthesis
#     (Invoke-PlanDecomposition, above), which returns split or held — never done.
#   * ordinary issue — write an ordered implementation plan into the body and mark
#     readiness.planned. A failure throws: the orchestrator's attempt loop retries it.
# Returns how the plan ended, a name from $StageOutcomes on .Outcome: the epic's result
# unchanged, and 'done' only for an ordinary issue that got its implementation plan.
function Invoke-Plan {
    param([int]$Number)
    Write-Log "  Plan — issue #$Number" -Color Yellow

    # The estimate refine recorded in the carrier — no board read takes part (#564).
    try   { $estimate = Get-IssueEstimate -IssueNumber $Number }
    catch { Set-BeforeAgent -ErrorRecord $_; throw }   # before the agent runs (#565)
    if (Test-IsEpic -Estimate $estimate -Threshold $OrchestratorConfig.DecomposeThreshold) {
        Write-Log "  Estimate $estimate ≥ $($OrchestratorConfig.DecomposeThreshold) — epic; decomposing into child issues." -Color DarkGray
        return Invoke-PlanDecomposition -IssueNumber $Number
    }

    # Everything up to the engine call fails before the agent runs (#565).
    try {
        $issue  = Read-Issue -IssueNumber $Number -What 'plan'
        $prompt = Format-PlanPrompt -Title $issue.title -Body $issue.body -OwnerComments (Format-OwnerComments -IssueNumber $Number)

        # The copy read when the module was imported, never the branch's.
        $schema = Get-StageSchema -Stage plan -Name Answer
    } catch { Set-BeforeAgent -ErrorRecord $_; throw }

    # No plan, no readiness: a run that did not finish with a checked answer fails this
    # attempt with the engine's cause, and the orchestrator retries. Nothing is written to
    # the issue before the answer is in hand.
    $run = Invoke-EngineTask -Task 'Plan' -Prompt $prompt -Label 'Plan' `
        -Tools 'Read', 'Glob', 'Grep' -MaxTurns $OrchestratorConfig.MaxTurns_Plan -Schema $schema
    Stop-StageOnUsageLimit -Run $run -Label 'Plan'
    $planMd = ConvertFrom-PlanRun -Run $run
    $docsRead = Format-DocsReadSection -DocsRead $run.Answer.docs_read -ApprovedHosts @($EngineConfig.AllowedWebDomains)

    $section = "## Implementation Plan`n`n$planMd`n`n$docsRead"
    Set-IssueBodySection -IssueNumber $Number `
        -BeginMarker $KanbanPlanBeginMarker -EndMarker $KanbanPlanEndMarker -Markdown $section
    Write-Log "  Implementation Plan written to issue #$Number body." -Color DarkGray

    Set-PlanningReadiness -IssueNumber $Number -Stage 'planned' -StageLabel 'plan' -PopulatedBy "plan ($($EngineConfig.Engine))"

    # Get-IssueState returns $null when the carrier cannot be parsed: nothing to clean up.
    $state = Get-IssueState -IssueNumber $Number
    if ($state) {
        $update = Update-PlanCarrier -State $state
        if ($update.Write) { Set-PlanningState -IssueNumber $Number -State $update.State }
    }

    Add-Comment -Number $Number -Body '· planned — implementation plan written to issue body'
    Write-Log "  Issue #$Number — readiness.planned ✓" -Color Green
    return [pscustomobject]@{ Outcome = 'done' }
}

# Decision: the implementation-plan prompt for an issue, with its owner comments.
function Format-PlanPrompt {
    param([string]$Title, [string]$Body, [string]$OwnerComments)
    return @"
You are writing a concise implementation plan for a GitHub issue that has already
been refined and had its architectural impact analysed.

ISSUE TITLE: $Title
ISSUE BODY:
$Body
$OwnerComments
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
}

# Decision: the plan from a finished engine run's checked answer, trimmed. Throws when
# the run ended without a checked answer or the answer holds an empty plan.
function ConvertFrom-PlanRun {
    param([Parameter(Mandatory)]$Run)
    if ($Run.Outcome -ne 'finished' -or $null -eq $Run.Answer) {
        $why = if ($Run.Cause) { $Run.Cause } else { "the run ended on $($Run.Outcome) without a checked answer" }
        throw "Plan: the engine returned no implementation plan ($why)"
    }
    $planMd = "$($Run.Answer.plan_markdown)".Trim()
    if (-not $planMd) {
        throw "Plan: the engine's checked answer holds an empty plan_markdown."
    }
    return $planMd
}

# Decision: the carrier after a plan, on a copy of -State: the legacy "outside the
# agent-writable allowlist" question dropped, so issues the old gate parked unblock on
# their next plan run instead of needing the carrier edited by hand. That question was
# unanswerable by construction: every plan run re-created it (#273 looped three times;
# #285 made it a proposal). Returns { State; Write } — Write is $false when nothing changed.
function Update-PlanCarrier {
    param([Parameter(Mandatory)][pscustomobject]$State)
    $next  = $State.PSObject.Copy()
    $open  = @($next.open_questions | Where-Object { $_ })
    $kept  = @($open | Where-Object { "$($_.text)" -notlike '*outside the agent-writable allowlist*' })
    $dirty = $kept.Count -ne $open.Count
    if ($dirty) { $next.open_questions = $kept }
    return [pscustomobject]@{ State = $next; Write = $dirty }
}
