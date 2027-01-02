#Requires -Version 7.0
<#
    GitHub.ps1 — every GitHub interaction for the Kanban module.

    Labels and agent:* state transitions, issue comments, feature branches, the
    Projects v2 board (items, lanes, fields), and the issue-body carriers: the
    AGENT-STATE planning JSON, the AGENT-BRIEF section, and
    HITL child issues, the project's .github/CODEOWNERS (Write-CodeOwners, once from
    setup.ps1) and the project's own files in a copy of the template (Initialize-Project). Label reads/writes use REST (issues/{n}/labels); board ops
    are GraphQL-only (no REST API) and cache the item list per process.
    Loaded after Config.ps1 + Util.ps1.

    Every function is a pure decision or an edge (.agents/skills/implement/REFERENCE.md
    § Coding Principles 4). A decision's comment starts with "Decision:", and it sits
    directly above the edge that calls it; it reaches no gh, git, file, clock or
    environment and logs nothing — the App slug, the repository and "now" come in as
    parameters. Edges do the I/O and switch only on what a decision returned.
#>

# ── Label helpers ─────────────────────────────────────────────────────────────
# Base labels (agent:*, HITL, etc.) are provisioned once by setup.ps1. The
# orchestrator assumes a configured project and never re-creates them per issue.

# Decision: gh's answer to a label removal says the label was already absent (a 404).
function Test-LabelAbsent {
    param([string]$Output)
    return $Output -match 'HTTP 404|Not Found'
}

function Set-IssueLabel {
    param([int]$Number, [string]$Add = '', [string]$Remove = '')
    # Route label add/remove through REST (issues/{n}/labels), NOT `gh issue edit`
    # which is GraphQL. This runs on every state transition — the single most
    # frequent gh call in a drain — so moving it onto the near-idle REST budget is
    # the biggest GraphQL lever. A swap is two REST calls (DELETE then POST) rather
    # than one GraphQL edit; REST capacity is plentiful, so that trade is worth it.
    # Each is retried like every other write (Invoke-GhWrite): one that still fails
    # throws write_failed, so no run goes on as if the label had moved (#655).
    if ($Remove) {
        # URL-encode the label name — it is a path segment. agent:* labels work
        # unencoded, but a future label with a space or slash would not; gh api
        # passes the path through without re-encoding (%3A stays %3A).
        $removeEnc = [uri]::EscapeDataString($Remove)
        $null = Invoke-GhWrite -Step "remove the label $Remove from #$Number" -Block {
            $out = gh api --method DELETE "repos/$KanbanRepo/issues/$Number/labels/$removeEnc" 2>&1 | Out-String
            # 404 just means the label was already absent: the removal is done.
            if ($LASTEXITCODE -ne 0 -and (Test-LabelAbsent -Output $out)) { $global:LASTEXITCODE = 0 }
            $out
        }
    }
    if ($Add) {
        $null = Invoke-GhWrite -Step "add the label $Add to #$Number" -Block {
            gh api --method POST "repos/$KanbanRepo/issues/$Number/labels" -f "labels[]=$Add" 2>&1 | Out-String
        }
    }
}

# ── Issue-carried planning state (the only cross-runtime state) ──────────────
# State lives inside the issue body as a fenced JSON block between two HTML
# comment markers. Human-readable Markdown coexists outside the block and is
# never touched. Single source of truth across runtimes — no local files.

$KanbanStateBeginMarker = '<!-- AGENT-STATE:BEGIN -->'
$KanbanStateEndMarker   = '<!-- AGENT-STATE:END -->'

# AGENT-BRIEF is refine's questioning's structured Agent Brief, rendered as a
# Markdown section (same carrier as AGENT-STATE, different markers so each can be
# regex-replaced independently).
$KanbanBriefBeginMarker = '<!-- AGENT-BRIEF:BEGIN -->'
$KanbanBriefEndMarker   = '<!-- AGENT-BRIEF:END -->'

# ARCH-IMPACT and PLAN are the Backlog-gate alignment artefacts (Architect and
# Plan steps). The architectural blast-radius and the implementation
# plan live IN the issue body — there is no .planning/ directory. Each is a
# marker-bounded Markdown section so Set-IssueBodySection can upsert it without
# touching the prose, the Agent Brief, or the AGENT-STATE block.
$KanbanArchBeginMarker = '<!-- ARCH-IMPACT:BEGIN -->'
$KanbanArchEndMarker   = '<!-- ARCH-IMPACT:END -->'
$KanbanPlanBeginMarker = '<!-- PLAN:BEGIN -->'
$KanbanPlanEndMarker   = '<!-- PLAN:END -->'

# AGENT-PRD is the Lean PRD the Plan step publishes into an EPIC's body when it
# decomposes the epic into child issues (Plan.ps1). Same independent-marker
# pattern — regex-replaceable without touching the plan/arch/brief/state blocks.
$KanbanPrdBeginMarker = '<!-- AGENT-PRD:BEGIN -->'
$KanbanPrdEndMarker   = '<!-- AGENT-PRD:END -->'

# DECISIONS is the human-readable view of the open/decided questions in AGENT-STATE,
# re-rendered whenever they change, so the owner reads (and answers) them in the issue.
$KanbanDecisionsBeginMarker = '<!-- DECISIONS:BEGIN -->'
$KanbanDecisionsEndMarker   = '<!-- DECISIONS:END -->'

# INHERITED-DECISIONS bounds the parent's owner decisions that plan copies into each child
# of a split (Format-InheritedDecisions, Plan.ps1, #667). Apart from DECISIONS, which
# Set-DecisionSection rewrites from the child's own carrier; the BEGIN line also ends the
# list section above it, so Get-IssueSectionLines never reads the block as criteria.
$KanbanInheritedBeginMarker = '<!-- INHERITED-DECISIONS:BEGIN -->'
$KanbanInheritedEndMarker   = '<!-- INHERITED-DECISIONS:END -->'

# ATTEMPTS is the failure history: every failed attempt (stage, what failed, when)
# and the current status, so the next attempt — agent or human — sees what was tried.
$KanbanAttemptsBeginMarker = '<!-- ATTEMPTS:BEGIN -->'
$KanbanAttemptsEndMarker   = '<!-- ATTEMPTS:END -->'

# Decision: the readiness block of a carrier with no stage done yet.
function New-EmptyReadiness {
    return [pscustomobject]@{
        refined     = [pscustomobject]@{ done = $false; populated_by = $null; timestamp = $null }
        architected = [pscustomobject]@{ done = $false; populated_by = $null; timestamp = $null }
        planned     = [pscustomobject]@{ done = $false; populated_by = $null; timestamp = $null }
    }
}

# Decision: the carrier of an issue whose body has none yet — a backlog issue, nothing done.
function New-CarrierState {
    param([int]$IssueNumber)
    return [pscustomobject]@{
        issue_number       = $IssueNumber
        lane               = 'backlog'
        readiness          = (New-EmptyReadiness)
        open_questions    = @()
        decided_questions = @()
        transitions       = @()
    }
}

# Decision: the carrier read from an issue body — { Kind; State; Error }. Kind is
# 'parsed' (the AGENT-STATE block), 'default' (no block: New-CarrierState) or 'failed'
# (a block that is not JSON, with the parser's message in Error).
function ConvertFrom-CarrierBody {
    param([string]$Body, [int]$IssueNumber)
    $pattern = [regex]::Escape($KanbanStateBeginMarker) +
               '\s*```json\s*\r?\n(?<json>.+?)\r?\n```\s*' +
               [regex]::Escape($KanbanStateEndMarker)
    $match = [regex]::Match($Body, $pattern, [System.Text.RegularExpressions.RegexOptions]::Singleline)
    if (-not $match.Success) {
        return [pscustomobject]@{ Kind = 'default'; State = (New-CarrierState -IssueNumber $IssueNumber); Error = '' }
    }
    try {
        $state = $match.Groups['json'].Value | ConvertFrom-Json -ErrorAction Stop
        return [pscustomobject]@{ Kind = 'parsed'; State = $state; Error = '' }
    } catch {
        return [pscustomobject]@{ Kind = 'failed'; State = $null; Error = "$_" }
    }
}

# The issue's carrier, read from its body (Read-IssueBody — a failed read throws
# read_failed). A body with no AGENT-STATE block gives the default backlog carrier;
# a block that is not JSON gives $null, its warning logged.
function Get-IssueState {
    param([int]$IssueNumber)

    $body    = Read-IssueBody -IssueNumber $IssueNumber -What 'state'
    $carrier = ConvertFrom-CarrierBody -Body $body -IssueNumber $IssueNumber
    if ($carrier.Kind -eq 'failed') {
        Write-Log "  ⚠️ Could not parse AGENT-STATE block on #${IssueNumber}: $($carrier.Error)" -Color Yellow
        return $null
    }
    return $carrier.State
}

# The one reader of an issue's estimate, for plan's epic test, implement's task and turn
# budget, and review: the `estimate` refine recorded in the carrier (Get-EstimateFromFields),
# 0 when there is no carrier, no estimate or it is not a number. The board is never read
# for it: a failed board read, or an issue missing from the board, read as 0 and let an
# epic through to a build (#564). The board's Estimate field is a copy refine writes.
function Get-IssueEstimate {
    param([int]$IssueNumber)
    return Get-EstimateFromFields -Fields (Get-IssueState -IssueNumber $IssueNumber)
}

# Decision: the issue body with the marker-bounded -Section upserted — replaced in place
# when -BeginMarker … -EndMarker is there, otherwise appended after a blank line. The one
# definition behind every body writer (the carrier, the Agent Brief, every section).
function Update-BodySection {
    param([string]$Body, [string]$BeginMarker, [string]$EndMarker, [string]$Section)
    $Body    = $Body.TrimEnd("`r", "`n")
    $pattern = [regex]::Escape($BeginMarker) + '.*?' + [regex]::Escape($EndMarker)
    $opts    = [System.Text.RegularExpressions.RegexOptions]::Singleline
    if ([regex]::IsMatch($Body, $pattern, $opts)) {
        # Callback-based Replace sidesteps $1/$& substitution in the replacement string.
        return [regex]::Replace($Body, $pattern, { param($m) $Section }, $opts)
    }
    return "$Body`n`n$Section"
}

# The issue fields every stage reads, as one REST answer (GET repos/<repo>/issues/<n>).
$KanbanIssueJq = '{title: .title, body: .body, state: .state, labels: [.labels[].name], login: .user.login, type: .user.type, association: .author_association}'

# The one reader of an issue, shared by every stage: { title; body; state; labels[]; login;
# type; association } — the last three its author's fields — over REST — never GraphQL, whose limit every project of the App shares (#645). state is REST's
# lowercase 'open' or 'closed', labels their names, a missing body ''. Read through
# Invoke-GhRead, so a read that still fails after its retries throws read_failed; an
# answer that is not JSON, or has no title or state, throws read_failed too. It never
# answers with an empty issue (#635). -What names what the read is for, for the log.
function Read-Issue {
    param([Parameter(Mandatory)][int]$IssueNumber, [string]$What = '')
    $step  = "read issue #$IssueNumber$(if ($What) { " ($What)" })"
    $raw   = "$(Invoke-GhRead -Step $step -Block {
        gh api "repos/$KanbanRepo/issues/$IssueNumber" --jq $KanbanIssueJq 2>&1 | Out-String
    })".Trim()
    $issue = $null
    if ($raw) { try { $issue = $raw | ConvertFrom-Json -ErrorAction Stop } catch { $issue = $null } }
    if ($null -eq $issue -or -not "$($issue.title)" -or -not "$($issue.state)") {
        Stop-Stage -Outcome read_failed -Message "Could not ${step}: gh's answer names no title or state:`n$raw"
    }
    return [pscustomobject]@{
        title  = "$($issue.title)"
        body   = "$($issue.body)"
        state  = "$($issue.state)"
        labels = @($issue.labels | Where-Object { $_ } | ForEach-Object { "$_" })
        login       = "$($issue.login)"
        type        = "$($issue.type)"
        association = "$($issue.association)"
    }
}

# The one reader of an issue body: for Get-IssueState and for every writer that upserts a
# section into it (-What names the section, for the log). The body of Read-Issue, so a
# failed read throws read_failed — never $null (#635).
function Read-IssueBody {
    param([int]$IssueNumber, [string]$What)
    return (Read-Issue -IssueNumber $IssueNumber -What "body: $What").body
}

# The one body writer: the whole issue body, PATCH repos/<repo>/issues/<n> over REST, the
# request a JSON file so the text is sent as it is. Retried like a read (Invoke-GhWrite):
# a write that still fails after its retries throws write_failed (-What names the
# section), so no caller goes on as if it were saved (#645). Returns nothing.
function Write-IssueBody {
    param([int]$IssueNumber, [string]$Body, [string]$What)
    $tmp = New-TemporaryFile
    try {
        ConvertTo-Json -InputObject @{ body = $Body } -Compress | Out-File $tmp.FullName -Encoding utf8
        $null = Invoke-GhWrite -Step "write the $What of issue #$IssueNumber" -Block {
            gh api --method PATCH "repos/$KanbanRepo/issues/$IssueNumber" --input $tmp.FullName 2>&1 | Out-String
        }
    } finally {
        Remove-Item $tmp.FullName -ErrorAction SilentlyContinue
    }
}

# Decision: the AGENT-STATE block for a carrier — its JSON fenced between the markers.
function Format-CarrierBlock {
    param([pscustomobject]$State)
    $json = $State | ConvertTo-Json -Depth 10
    return "$KanbanStateBeginMarker`n``````json`n$json`n```````n$KanbanStateEndMarker"
}

function Set-PlanningState {
    param([int]$IssueNumber, [pscustomobject]$State)

    $body = Read-IssueBody -IssueNumber $IssueNumber -What 'state'
    $newBody = Update-BodySection -Body $body -BeginMarker $KanbanStateBeginMarker -EndMarker $KanbanStateEndMarker `
        -Section (Format-CarrierBlock -State $State)
    Write-IssueBody -IssueNumber $IssueNumber -Body $newBody -What 'planning state'
}

# Decision: is the issue ready to be built — refined, architected and planned, with nothing open?
# A parent split into child issues (its carrier records `children`, #523) never is: its
# children are built, so no path — the refine run's gate, Set-AgentState's backlog gate,
# Restart-Issue — can queue it at agent:backlog.
function Test-Readiness {
    param([pscustomobject]$State)
    if ($null -eq $State) { return $false }
    if ($null -eq $State.readiness) { return $false }
    if ($State.PSObject.Properties['children'] -and @($State.children | Where-Object { $_ }).Count -gt 0) { return $false }
    $refined     = [bool]$State.readiness.refined.done
    $architected = [bool]$State.readiness.architected.done
    $planned     = [bool]$State.readiness.planned.done
    $openCount   = if ($null -ne $State.open_questions) { @($State.open_questions).Count } else { 0 }
    return ($refined -and $architected -and $planned -and $openCount -eq 0)
}

# Decision: the carrier with pre-backlog stage -Stage marked done at -Now by -PopulatedBy,
# every missing field filled in, and the first transitions[] entry seeded (-Runtime). A
# copy: the state given is left as it was. `(phase-1 stub)` remains the default provenance
# for the architect/plan stubs that have not yet been replaced; refine's questioning
# (issue #85) passes -PopulatedBy 'refine' so audit trails tell the real alignment phase
# from the stub copies.
function Update-PlanningReadiness {
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [Parameter(Mandatory)][int]$IssueNumber,
        [Parameter(Mandatory)][string]$Stage,
        [string]$StageLabel,
        [string]$PopulatedBy,
        [Parameter(Mandatory)][datetime]$Now,
        [string]$Runtime = ''
    )
    if (-not $StageLabel) {
        $StageLabel = switch ($Stage) {
            'refined'     { 'refine' }
            'architected' { 'architect' }
            'planned'     { 'plan' }
        }
    }
    if (-not $PopulatedBy) {
        $PopulatedBy = "$StageLabel (phase-1 stub)"
    }

    $ts    = $Now.ToUniversalTime().ToString('o')
    $state = $State.PSObject.Copy()

    if ($null -eq $state.readiness) {
        $state | Add-Member -NotePropertyName readiness -NotePropertyValue (New-EmptyReadiness) -Force
    } else {
        $state.readiness = $state.readiness.PSObject.Copy()
    }
    $flag = [pscustomobject]@{
        done         = $true
        populated_by = $PopulatedBy
        timestamp    = $ts
    }
    $state.readiness | Add-Member -NotePropertyName $Stage -NotePropertyValue $flag -Force

    if ($null -eq $state.issue_number) {
        $state | Add-Member -NotePropertyName issue_number -NotePropertyValue $IssueNumber -Force
    }
    if ($null -eq $state.lane) {
        $state | Add-Member -NotePropertyName lane -NotePropertyValue 'backlog' -Force
    }
    if ($null -eq $state.open_questions) {
        $state | Add-Member -NotePropertyName open_questions -NotePropertyValue @() -Force
    }
    if ($null -eq $state.decided_questions) {
        $state | Add-Member -NotePropertyName decided_questions -NotePropertyValue @() -Force
    }
    if ($null -eq $state.transitions) {
        $state | Add-Member -NotePropertyName transitions -NotePropertyValue @() -Force
    }
    # Seed an initial transitions[] entry so the audit log is never empty after
    # the first stage completes — Phase 3 schedulers parse this on resume.
    if (@($state.transitions).Count -eq 0) {
        $state.transitions = @([pscustomobject]@{
            from      = $null
            to        = [string]$state.lane
            runtime   = $Runtime
            timestamp = $ts
        })
    }
    return $state
}

# Marks a pre-backlog stage (refine|architect|plan) complete in the issue-carried
# state (Update-PlanningReadiness). Used by Invoke-Refine and the architect/plan stubs.
function Set-PlanningReadiness {
    param(
        [Parameter(Mandatory)][int]$IssueNumber,
        [Parameter(Mandatory)][ValidateSet('refined','architected','planned')][string]$Stage,
        [string]$StageLabel,
        [string]$PopulatedBy
    )
    $state = Get-IssueState -IssueNumber $IssueNumber
    if ($null -eq $state) {
        Write-Log "  ⚠️ Could not load planning state for #${IssueNumber} — skipping readiness update." -Color Yellow
        return
    }
    $state = Update-PlanningReadiness -State $state -IssueNumber $IssueNumber -Stage $Stage -StageLabel $StageLabel `
        -PopulatedBy $PopulatedBy -Now (Get-Date) -Runtime (Get-RuntimeName)
    Set-PlanningState -IssueNumber $IssueNumber -State $state
}

# Decision: the carrier with refine's questioning merged in, as a copy. Open questions are
# REPLACED (the latest questioning is authoritative); decided questions are APPENDED.
function Merge-PlanningQuestions {
    param([Parameter(Mandatory)][pscustomobject]$State, [pscustomobject[]]$Open = @(), [pscustomobject[]]$Decided = @())
    $state = $State.PSObject.Copy()
    if ($null -eq $state.open_questions)    { $state | Add-Member -NotePropertyName open_questions    -NotePropertyValue @() -Force }
    if ($null -eq $state.decided_questions) { $state | Add-Member -NotePropertyName decided_questions -NotePropertyValue @() -Force }

    $state.open_questions    = @($Open)
    $state.decided_questions = @(@($state.decided_questions) + @($Decided))
    return $state
}

# Merges refine's questioning's open_questions[] and decided_questions[] into
# the issue-carried planning state (Merge-PlanningQuestions).
function Set-PlanningQuestions {
    param(
        [Parameter(Mandatory)][int]$IssueNumber,
        [pscustomobject[]]$Open    = @(),
        [pscustomobject[]]$Decided = @()
    )

    $state = Get-IssueState -IssueNumber $IssueNumber
    if ($null -eq $state) {
        Write-Log "  ⚠️ Could not load planning state for #${IssueNumber} — skipping question merge." -Color Yellow
        return
    }
    Set-PlanningState -IssueNumber $IssueNumber -State (Merge-PlanningQuestions -State $state -Open $Open -Decided $Decided)
}

# ── Agent Brief writer (refine's questioning output → issue body) ────────────
# Decision: the marker-bounded Agent Brief section, stamped -Now (round-trip UTC).
function Format-AgentBrief {
    param([Parameter(Mandatory)][pscustomobject]$Brief, [string]$PopulatedBy = 'refine', [Parameter(Mandatory)][datetime]$Now)

    $ts = $Now.ToUniversalTime().ToString('o')

    $interfaces  = if ($Brief.interfaces)  { ($Brief.interfaces  | ForEach-Object { "- $_" }) -join "`n" } else { '- _(none stated)_' }
    $constraints = if ($Brief.constraints) { ($Brief.constraints | ForEach-Object { "- $_" }) -join "`n" } else { '- _(none stated)_' }
    $outOfScope  = if ($Brief.out_of_scope){ ($Brief.out_of_scope| ForEach-Object { "- $_" }) -join "`n" } else { '- _(none stated)_' }
    $tracer      = if ($Brief.tracer_bullet) { $Brief.tracer_bullet } else { '_(not yet identified)_' }

    return @"
$KanbanBriefBeginMarker
## Agent Brief

``````yaml
feature_name: $($Brief.feature_name)
populated_by: $PopulatedBy
timestamp:    $ts
``````

**Problem Statement**
$($Brief.problem_statement)

**Interfaces**
$interfaces

**Constraints**
$constraints

**Out of Scope**
$outOfScope

**Tracer Bullet**
$tracer
$KanbanBriefEndMarker
"@
}

function Set-AgentBrief {
    param(
        [Parameter(Mandatory)][int]$IssueNumber,
        [Parameter(Mandatory)][pscustomobject]$Brief,
        [string]$PopulatedBy = 'refine'
    )

    $body = Read-IssueBody -IssueNumber $IssueNumber -What 'Agent Brief'
    $newBody = Update-BodySection -Body $body -BeginMarker $KanbanBriefBeginMarker -EndMarker $KanbanBriefEndMarker `
        -Section (Format-AgentBrief -Brief $Brief -PopulatedBy $PopulatedBy -Now (Get-Date))
    Write-IssueBody -IssueNumber $IssueNumber -Body $newBody -What 'Agent Brief'
}

# Upserts a marker-bounded Markdown section into the issue body (Update-BodySection). The
# section is delimited by HTML-comment markers so it can be regex-replaced
# without disturbing the prose, the Agent Brief, or the AGENT-STATE JSON block.
# Used by the Backlog-gate Architect (ARCH-IMPACT) and Plan (PLAN) steps so their
# artefacts live in the issue — the single cross-runtime carrier, no .planning/.
function Set-IssueBodySection {
    param(
        [Parameter(Mandatory)][int]$IssueNumber,
        [Parameter(Mandatory)][string]$BeginMarker,
        [Parameter(Mandatory)][string]$EndMarker,
        [Parameter(Mandatory)][string]$Markdown
    )

    $body = Read-IssueBody -IssueNumber $IssueNumber -What 'body-section'
    $newBody = Update-BodySection -Body $body -BeginMarker $BeginMarker -EndMarker $EndMarker `
        -Section "$BeginMarker`n$Markdown`n$EndMarker"
    Write-IssueBody -IssueNumber $IssueNumber -Body $newBody -What 'body section'
}

# ── Decisions in the issue (the carrier) ─────────────────────────────────────
# Open questions are asked IN the issue they block: a "## Decisions" body section
# rendered from the AGENT-STATE block, plus a 🤖⏸ comment. The owner answers with a
# plain comment; Invoke-AnswerCheck (Refine.ps1) reads it back.
# Decision: open questions as multiple choice: A is the recommendation, B and C the
# alternatives, "Other" the owner's own words. Shared by the body section and the
# 🤖⏸ comment so both read the same.
function Format-DecisionQuestions {
    param([object[]]$Questions)
    $n = 1
    $blocks = foreach ($q in @($Questions | Where-Object { $_ })) {
        $lines = @("**$n. $($q.text)**")
        if ($q.decision) { $lines += "- **A — recommended:** $($q.decision)" }
        $letter = [int][char]'B'
        foreach ($alt in @($q.alternatives | Where-Object { $_ })) {
            $lines += "- **$([char]$letter):** $alt"
            $letter++
        }
        $lines += '- **Other:** your own answer'
        if ($q.PSObject.Properties['follow_up'] -and $q.follow_up) { $lines += "- _Still needed:_ $($q.follow_up)" }
        $n++
        $lines -join "`n"
    }
    return ($blocks -join "`n`n")
}

$KanbanReplyGuide = @'
**How to reply** — a plain comment on this issue; no @-mention or keyword needed:
- `ok` — accept every recommendation (A)
- `1B` or `2C` — pick an option per question
- `2: <your own words>` — your own answer
- mix them: `ok, but 2B` · `1A, 2: only for src/`

Your reply is checked automatically: answered questions are recorded under **Decisions** in the issue, anything unclear comes back as a follow-up, and implementation starts on its own once nothing is open.
'@

# Decision: the "## Decisions" section for a carrier's open and decided questions; $null
# when it has neither.
function Format-DecisionSection {
    param([Parameter(Mandatory)]$State)

    $open    = @($State.open_questions    | Where-Object { $_ })
    $decided = @($State.decided_questions | Where-Object { $_ })
    if ($open.Count -eq 0 -and $decided.Count -eq 0) { return $null }

    $sb = [System.Text.StringBuilder]::new()
    $null = $sb.AppendLine('## Decisions')
    if ($open.Count -gt 0) {
        $null = $sb.AppendLine()
        $null = $sb.AppendLine('### Waiting on you')
        $null = $sb.AppendLine()
        $null = $sb.AppendLine((Format-DecisionQuestions -Questions $open))
        $null = $sb.AppendLine()
        $null = $sb.AppendLine($KanbanReplyGuide)
    }
    if ($decided.Count -gt 0) {
        $null = $sb.AppendLine()
        $null = $sb.AppendLine('### Decided')
        $null = $sb.AppendLine()
        foreach ($q in $decided) {
            $by = if ($q.decided_by) { " _($($q.decided_by))_" } else { '' }
            $null = $sb.AppendLine("- $($q.text) → $($q.decision)$by")
        }
    }
    return $sb.ToString().TrimEnd()
}

function Set-DecisionSection {
    param([Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)]$State)
    $markdown = Format-DecisionSection -State $State
    if ($null -eq $markdown) { return }
    Set-IssueBodySection -IssueNumber $IssueNumber `
        -BeginMarker $KanbanDecisionsBeginMarker -EndMarker $KanbanDecisionsEndMarker `
        -Markdown $markdown
}

# Decision: a person (not a bot) whose association is one of TrustedAuthors — someone with
# write access. The one copy of that rule, for the orchestrator, the owner and the issue author.
function Test-TrustedPerson {
    param([string]$Type = '', [string]$Association = '')
    return $Type -ne 'Bot' -and $Association -in $OrchestratorConfig.TrustedAuthors
}

# Decision: the text starts, after leading blanks, with an orchestrator prefix — 🤖 (signal)
# or · (noise), the prefix Add-Comment enforces.
function Test-OrchestratorPrefix {
    param([string]$Text = '')
    $lead = "$Text".TrimStart()
    return $lead.StartsWith('🤖') -or $lead.StartsWith('·')
}

# Decision: the one answer to "did the orchestrator write this?", for a comment or an
# issue, from the author's REST fields (login, type, association) — never GraphQL, which
# gives no account type. The orchestrator is
#   - its GitHub App: the bot account '<slug>[bot]' of type Bot, where <slug> is -AppSlug —
#     what the token step passed in GH_APP_SLUG (run by hand, the
#     Actions variable of that name), read by the edge that read the author. A user account named like the slug
#     is not the App; or
#   - a person with write access running it by hand on their own gh login, who posts
#     with the 🤖 / · prefix Add-Comment enforces: a trusted author, not a bot, whose
#     -Body starts with that prefix.
# Anyone else — any other bot, any author outside TrustedAuthors — never is, whatever the
# text starts with: identity is read from the author's fields, never from the text alone.
function Test-OrchestratorAuthor {
    param([string]$Login = '', [string]$Type = '', [string]$Association = '', [string]$Body = '', [string]$AppSlug = '')
    $slug = "$AppSlug".Trim()
    if ($slug -and $Type -eq 'Bot' -and $Login -eq "$slug[bot]") { return $true }
    if (-not (Test-TrustedPerson -Type $Type -Association $Association)) { return $false }
    return Test-OrchestratorPrefix -Text $Body
}

# The App's slug as the token step, or orchestrator.ps1 run by hand, passed it (GH_APP_SLUG);
# '' when unset. Every edge that
# reads authors reads it here and passes it to Test-OrchestratorAuthor.
function Get-AppSlug {
    return "$env:GH_APP_SLUG".Trim()
}

# Decision: a moment as UTC — a [datetime] (ConvertFrom-Json turns the carrier's and the
# API's ISO timestamps into one) or an ISO string. The one normaliser for comment times.
function ConvertTo-UtcTime {
    param([object]$Value)
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    return [datetimeoffset]::Parse("$Value", [cultureinfo]::InvariantCulture).UtcDateTime
}

# Decision: the REST path of an issue's comments in -Repo, limited to those created or
# edited after -Since when it is given (string or [datetime], ConvertTo-UtcTime). A
# [datetime] interpolates as "09/23/2026 23:05:54" — a format the API rejects (HTTP 422) —
# so it is written as yyyy-MM-ddTHH:mm:ssZ.
function Get-CommentsPath {
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][int]$IssueNumber, [object]$Since = $null)
    $path = "repos/$Repo/issues/$IssueNumber/comments?per_page=100"
    if ($Since) {
        $at = ConvertTo-UtcTime -Value $Since
        $path += "&since=$($at.ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture))"
    }
    return $path
}

# Every comment on an issue over REST, oldest first, across every page — an issue that
# went through the orchestrator carries many comments, so the one wanted can sit beyond
# the first hundred. Each is { login; type; association; created_at; body }: the author's
# fields Test-OrchestratorAuthor reads. -Since limits to comments created or edited after
# that moment (Get-CommentsPath). Read through Invoke-GhRead: a read that still fails after
# its retries throws read_failed, never a plain error (#645).
function Read-IssueComments {
    param([Parameter(Mandatory)][int]$IssueNumber, [object]$Since = $null)

    $path = Get-CommentsPath -Repo $KanbanRepo -IssueNumber $IssueNumber -Since $Since
    # One JSON object per line (@json), across every page.
    $jq = '.[] | {login: .user.login, type: .user.type, association: .author_association, created_at: .created_at, body: .body} | @json'
    $out = Invoke-GhRead -Step "read the comments on issue #$IssueNumber" -Block { gh api --paginate $path --jq $jq 2>&1 }
    return @($out | Where-Object { "$_".Trim() } | ForEach-Object {
        try { "$_" | ConvertFrom-Json } catch { $null }
    } | Where-Object { $_ })
}

# Decision: the one answer to "is this the owner's text?", for an issue comment, a pull
# request comment, a review or an inline review comment, from the author's REST fields: a
# person with write access (Test-TrustedPerson), and not the orchestrator itself
# (Test-OrchestratorAuthor, with -AppSlug). Anything else — any bot, anyone without write
# access — never reaches an agent prompt.
function Test-OwnerAuthor {
    param([Parameter(Mandatory)]$Comment, [string]$AppSlug = '')
    return (Test-TrustedPerson -Type "$($Comment.type)" -Association "$($Comment.association)") -and
        -not (Test-OrchestratorAuthor -Login "$($Comment.login)" -Type "$($Comment.type)" -Association "$($Comment.association)" -Body "$($Comment.body)" -AppSlug $AppSlug)
}

# Decision: a decided record is the owner's when its decided_by is neither refine nor empty
# (#667). Only two writers set it: the questioning ('refine') and the answer check (the
# commenter's login). The one copy of that test.
function Test-OwnerDecision {
    param($Record)
    if (-not $Record -or -not $Record.PSObject.Properties['decided_by']) { return $false }
    $by = "$($Record.decided_by)".Trim()
    return [bool]$by -and $by -ne 'refine'
}

# Decision: a person with write access opened the issue (-Issue: Read-Issue's fields), and
# not the orchestrator: neither its App nor, run by hand on a person's login, New-AgentIssue,
# whose `Parent: #<n>` line ends every issue it opens.
function Test-PersonOpenedIssue {
    param([Parameter(Mandatory)]$Issue, [string]$AppSlug = '')
    return (Test-OwnerAuthor -Comment $Issue -AppSlug $AppSlug) -and "$($Issue.body)" -notmatch '(?m)^Parent: #\d+\s*$'
}

# Decision: the one rule of what the owner decided in an issue, as the text the review is
# given: only the owner's own words. Their comments (-Comments, Select-OwnerComments), the
# answers recorded under their name (-Decided, the carrier's decided_questions), the
# parent's owner answers (-Inherited, Format-InheritedDecisions) and, only when a person
# opened the issue (-PersonOpened), its numbered and checkbox sections: the requirements
# and the acceptance criteria. Never what refine decided, the brief, the plan, or an issue
# the orchestrator opened: an agent would then write the permission for its own change.
# 'none' when the owner decided nothing.
function Format-OwnerDecisionRule {
    param([object[]]$Comments = @(), [object[]]$Decided = @(), [string]$Inherited = '',
          [string]$Body = '', [Parameter(Mandatory)][object[]]$Headings, [bool]$PersonOpened)
    $parts = [System.Collections.Generic.List[string]]::new()
    if ($PersonOpened) {
        $lines  = @("$Body" -split "`n" | ForEach-Object { $_.TrimEnd("`r") })
        $listed = @($Headings | Where-Object { $_.Style -in 'numbered', 'checkbox' } | ForEach-Object { $_.Name })
        foreach ($range in @(Get-IssueSectionLines -Body $Body -Headings $Headings | Where-Object { $_.Name -in $listed -and $_.End -ge $_.Start })) {
            $text = ($lines[$range.Start..$range.End] -join "`n").Trim()
            if ($text -and $text -notlike "*$KanbanHeadingPlaceholder*") { $parts.Add("$($range.Name), in the issue the owner opened:`n$text") }
        }
    }
    $answers = @($Decided | Where-Object { Test-OwnerDecision -Record $_ } | ForEach-Object { "- $($_.text) → $($_.decision)" })
    if ($answers.Count -gt 0) { $parts.Add("Answers of the owner:`n$($answers -join "`n")") }
    if ($Inherited.Trim()) { $parts.Add($Inherited.Trim()) }
    foreach ($c in @($Comments | Where-Object { $_ })) { $parts.Add("Comment of the owner:$(Format-FeedbackWhere -Entry $c)`n$($c.body)") }
    if ($parts.Count -eq 0) { return 'none' }
    return $parts -join "`n`n"
}

# Decision: the owner's comments (Test-OwnerAuthor) among -Comments, each as
# { login; created_at; body }.
function Select-OwnerComments {
    param([object[]]$Comments = @(), [string]$AppSlug = '')
    return @($Comments | Where-Object { Test-OwnerAuthor -Comment $_ -AppSlug $AppSlug } |
        ForEach-Object { [pscustomobject]@{ login = $_.login; created_at = $_.created_at; body = $_.body } })
}

# Decision: the owner's issue comments with their pull request feedback merged in, oldest
# first; the comments as they are when there is no feedback.
function Join-OwnerFeedback {
    param([object[]]$Owner = @(), [object[]]$Feedback = @())
    if ($Feedback.Count -eq 0) { return $Owner }
    return @(@($Owner) + $Feedback | Sort-Object { [datetime]$_.created_at })
}

# Comments written by a person with write access — the owner's answers and
# guidance (Select-OwnerComments). -Since as Read-IssueComments. -Strict throws on a failed
# read instead of returning nothing, for callers that must not mistake "could not read"
# for "no comments". -WithPR adds the owner's feedback on the issue's open feature pull
# request (Get-PRFeedback), merged oldest first (Join-OwnerFeedback); each entry is
# { login; created_at; body }, and an inline review comment also carries path and line.
function Get-OwnerComments {
    param([Parameter(Mandatory)][int]$IssueNumber, [object]$Since = $null, [switch]$Strict, [switch]$WithPR)

    try { $comments = Read-IssueComments -IssueNumber $IssueNumber -Since $Since }
    catch {
        if ($Strict) { throw }
        Write-Log "  ⚠️ $($_.Exception.Message)" -Color Yellow
        return @()
    }
    $owner = @(Select-OwnerComments -Comments @($comments) -AppSlug (Get-AppSlug))
    if (-not $WithPR) { return $owner }
    return Join-OwnerFeedback -Owner $owner -Feedback @(Get-PRFeedback -IssueNumber $IssueNumber)
}

# Decision: the owner-comments prompt block for -Comments ('' when there are none). An
# inline comment is headed by its path:line, and every body is copied verbatim, so a
# suggestion block arrives unchanged.
function Format-OwnerCommentBlock {
    param([object[]]$Comments = @())
    if ($Comments.Count -eq 0) { return '' }
    $lines = $Comments | ForEach-Object {
        "[$($_.login), $($_.created_at)]$(Format-FeedbackWhere -Entry $_)`n$($_.body)"
    }
    return "`nOWNER COMMENTS (oldest first — the issue owner's decisions, context and instructions; " +
           "they take precedence over earlier agent output):`n" + ($lines -join "`n---`n") + "`n"
}

# The owner's comments, and their feedback on the issue's open pull request, as a prompt
# block (Format-OwnerCommentBlock). Every stage that writes or judges the work reads it, so
# context or guidance written in a comment, a review or on a line of the diff reaches the
# agent without editing the issue body.
function Format-OwnerComments {
    param([Parameter(Mandatory)][int]$IssueNumber)
    return Format-OwnerCommentBlock -Comments @(Get-OwnerComments -IssueNumber $IssueNumber -WithPR)
}

# ── Feedback on a pull request (#537) ─────────────────────────────────────────
# The owner reviews a held pull request where it lives. Its conversation comments, its
# reviews and the inline comments on its diff are owner comments on its issue: routed by
# the comment router (Invoke-Orchestration -From comment -PRNumber) and read into the
# owner-comments block. Every result comes from REST fields, never from the text.

# Decision: the one copy of the branch rule: feature/<n>-… is issue n's branch (Get-BranchName
# builds it). 0 for any other branch — Dependabot's, template-update, main.
function Get-BranchIssue {
    param([string]$Branch)
    if ("$Branch" -match '^feature/(\d+)-') { return [int]$Matches[1] }
    return 0
}

# Decision: the issue a pull request belongs to, from its REST fields — n for an open PR
# whose head is the branch feature/<n>-… in repository -Repo, 0 for any other: closed or
# merged, a fork's, Dependabot's, template-update.
function Get-PRHeadIssue {
    param([string]$State, [string]$HeadRepo, [string]$Ref, [Parameter(Mandatory)][string]$Repo)
    if ($State -ne 'open' -or $HeadRepo -ne $Repo) { return 0 }
    return Get-BranchIssue -Branch $Ref
}

# Decision: whether a review's state makes it feedback. Only a Comment or a Request changes
# review counts: an Approve never does (the owner's merge stays the one approval), nor does
# a dismissed or a pending one. The one copy of that rule, for routing and for the prompt.
function Test-FeedbackReviewState {
    param([string]$State)
    return $State -in @('COMMENTED', 'CHANGES_REQUESTED')
}

# Decision: whether a review is feedback the router acts on — a counting state
# (Test-FeedbackReviewState), written by the owner (Test-OwnerAuthor: no bot, no outsider,
# not the orchestrator's own review), and with a body or at least one inline comment
# (-InlineCount). A missing review ($null) is not.
function Test-ReviewFeedback {
    param($Review, [int]$InlineCount = 0, [string]$AppSlug = '')
    if (-not $Review) { return $false }
    if (-not (Test-FeedbackReviewState -State "$($Review.state)")) { return $false }
    if (-not (Test-OwnerAuthor -Comment $Review -AppSlug $AppSlug)) { return $false }
    return [bool]("$($Review.body)".Trim()) -or $InlineCount -gt 0
}

# Decision: the owner's feedback entries from a pull request's conversation comments
# (-Talk), reviews (-Reviews) and inline comments (-Inline), each as Read-IssueComments and
# Read-PRList give them. A review counts with a body in a counting state
# (Test-FeedbackReviewState); an inline comment counts unless its review is in a state that
# does not count (an Approve's inline comments are not feedback either). Every entry is by
# the owner (Test-OwnerAuthor). Entries as Get-OwnerComments gives them; an inline one
# carries path and line — original_line when line is null, $null for a whole-file comment.
# Bodies verbatim.
function Select-PRFeedback {
    param([object[]]$Talk = @(), [object[]]$Reviews = @(), [object[]]$Inline = @(), [string]$AppSlug = '')
    $silent = @($Reviews | Where-Object { -not (Test-FeedbackReviewState -State "$($_.state)") } | ForEach-Object { [long]$_.id })
    $entries = [System.Collections.Generic.List[object]]::new()
    foreach ($c in $Talk) {
        if (Test-OwnerAuthor -Comment $c -AppSlug $AppSlug) { $entries.Add([pscustomobject]@{ login = $c.login; created_at = $c.created_at; body = $c.body }) }
    }
    foreach ($r in $Reviews) {
        if ((Test-FeedbackReviewState -State "$($r.state)") -and "$($r.body)".Trim() -and (Test-OwnerAuthor -Comment $r -AppSlug $AppSlug)) {
            $entries.Add([pscustomobject]@{ login = $r.login; created_at = $r.created_at; body = $r.body })
        }
    }
    foreach ($c in $Inline) {
        if ($null -ne $c.review_id -and [long]$c.review_id -in $silent) { continue }
        if (-not (Test-OwnerAuthor -Comment $c -AppSlug $AppSlug)) { continue }
        $line = if ($null -ne $c.line) { $c.line } else { $c.original_line }
        $entries.Add([pscustomobject]@{ login = $c.login; created_at = $c.created_at; body = $c.body; path = $c.path; line = $line })
    }
    return @($entries)
}

# Decision: the header an owner-comments entry is shown under — '' for a comment, the
# path for a whole-file inline comment, path:line for one on a line.
function Format-FeedbackWhere {
    param([Parameter(Mandatory)]$Entry)
    if (-not ($Entry.PSObject.Properties['path'] -and $Entry.path)) { return '' }
    if ($Entry.PSObject.Properties['line'] -and $null -ne $Entry.line -and "$($Entry.line)") { return "`n$($Entry.path):$($Entry.line)" }
    return "`n$($Entry.path)"
}

# The issue an open pull request of this repository belongs to (Get-PRHeadIssue). Read over
# REST: the issue_comment payload has no head. Throws on a failed read.
$KanbanPRHeadJq = '{state: .state, ref: .head.ref, repo: .head.repo.full_name, sha: .head.sha}'

function Resolve-PRIssue {
    param([Parameter(Mandatory)][int]$PRNumber)
    $raw = gh api "repos/$KanbanRepo/pulls/$PRNumber" --jq $KanbanPRHeadJq 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Could not read pull request #${PRNumber}: $($raw.Trim())" }
    $pr = $raw | ConvertFrom-Json
    return Get-PRHeadIssue -State "$($pr.state)" -HeadRepo "$($pr.repo)" -Ref "$($pr.ref)" -Repo $KanbanRepo
}

# A pull request's state ('open' or 'closed', a merged one too), head branch and head
# commit: { State; Branch; Sha }, from the fields of one REST answer. A read that still
# fails after its retries, or an answer without a state or a commit, throws read_failed: it
# never passes as closed or as another commit (#703).
function Read-PRHead {
    param([Parameter(Mandatory)][int]$PRNumber)
    $step = "read the head of pull request #$PRNumber"
    $raw  = "$(Invoke-GhRead -Step $step -Block {
        gh api "repos/$KanbanRepo/pulls/$PRNumber" --jq $KanbanPRHeadJq 2>&1 | Out-String
    })".Trim()
    $pr = $null
    if ($raw) { try { $pr = $raw | ConvertFrom-Json -ErrorAction Stop } catch { $pr = $null } }
    if ($null -eq $pr -or -not "$($pr.state)" -or "$($pr.sha)" -notmatch '^[0-9a-f]{40}$') {
        Stop-Stage -Outcome read_failed -Message "Could not ${step}: gh's answer names no state or no head commit:`n$raw"
    }
    return [pscustomobject]@{ State = "$($pr.state)"; Branch = "$($pr.ref)"; Sha = "$($pr.sha)" }
}

# The patch of pull request -PRNumber as one text, no line of it trimmed or dropped (#713).
# A read that still fails after its retries throws read_failed; what gh writes to its error
# stream is captured for that message only, never part of the patch.
function Read-PRPatch {
    param([Parameter(Mandatory)][int]$PRNumber)
    $out = Invoke-GhRead -Step "read the patch of pull request #$PRNumber" -Block {
        gh pr diff $PRNumber --repo $KanbanRepo 2>&1
    }
    return @($out | Where-Object { $_ -is [string] }) -join "`n"
}

# Every review of a pull request, oldest first, across every page: { id; state; login;
# type; association; created_at (submitted); body }. state is APPROVED, CHANGES_REQUESTED,
# COMMENTED, … as REST gives it. Throws on a failed read.
$KanbanReviewsJq = '.[] | {id: .id, state: .state, login: .user.login, type: .user.type, association: .author_association, created_at: .submitted_at, body: .body} | @json'

# Every inline comment on a pull request's diff, oldest first, across every page:
# { review_id; login; type; association; created_at; body; path; line; original_line }.
# line is null on a line the diff no longer shows; original_line is where it was written.
$KanbanReviewCommentsJq = '.[] | {review_id: .pull_request_review_id, login: .user.login, type: .user.type, association: .author_association, created_at: .created_at, body: .body, path: .path, line: .line, original_line: .original_line} | @json'

function Read-PRList {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Jq)
    $out = gh api --paginate "repos/$KanbanRepo/$Path`?per_page=100" --jq $Jq 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Could not read $($Path): $(($out | Out-String).Trim())" }
    return @($out | Where-Object { "$_".Trim() } | ForEach-Object { "$_" | ConvertFrom-Json })
}

# Decision: whether review -ReviewId, among a pull request's -Reviews and its -Inline
# comments, is feedback the router acts on (Test-ReviewFeedback).
function Test-ReviewByIdFeedback {
    param([object[]]$Reviews = @(), [object[]]$Inline = @(), [Parameter(Mandatory)][long]$ReviewId, [string]$AppSlug = '')
    $review = @($Reviews | Where-Object { [long]$_.id -eq $ReviewId }) | Select-Object -First 1
    $count  = @($Inline | Where-Object { [long]$_.review_id -eq $ReviewId }).Count
    return Test-ReviewFeedback -Review $review -InlineCount $count -AppSlug $AppSlug
}

# True when review -ReviewId on pull request -PRNumber is feedback the router acts on
# (Test-ReviewByIdFeedback). The dispatched run checks again what the relay's gate checked,
# from REST: the relay ran a workflow the pull request may have changed.
function Test-PRFeedback {
    param([Parameter(Mandatory)][int]$PRNumber, [Parameter(Mandatory)][long]$ReviewId)
    $reviews = @(Read-PRList -Path "pulls/$PRNumber/reviews" -Jq $KanbanReviewsJq)
    $inline  = @(Read-PRList -Path "pulls/$PRNumber/comments" -Jq $KanbanReviewCommentsJq)
    return Test-ReviewByIdFeedback -Reviews $reviews -Inline $inline -ReviewId $ReviewId -AppSlug (Get-AppSlug)
}

# Decision: the number of issue -IssueNumber's feature pull request among -PullRequests
# (gh pr list's number, headRefName, isCrossRepository); 0 when it has none. Found by the
# branch rule (Get-BranchIssue), not by the title; a fork's is never the issue's.
function Select-IssuePR {
    param([object[]]$PullRequests = @(), [Parameter(Mandatory)][int]$IssueNumber)
    $pr = @($PullRequests | Where-Object { -not $_.isCrossRepository -and (Get-BranchIssue -Branch $_.headRefName) -eq $IssueNumber }) | Select-Object -First 1
    return $(if ($pr) { [int]$pr.number } else { 0 })
}

# The number of issue -IssueNumber's open feature pull request in this repository; 0 when
# it has none (Select-IssuePR).
function Get-IssuePR {
    param([Parameter(Mandatory)][int]$IssueNumber)
    $raw = gh pr list --repo $KanbanRepo --state open --limit 200 --json number,headRefName,isCrossRepository 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Could not list the open pull requests:`n$($raw.Trim())" }
    return Select-IssuePR -PullRequests @($raw | ConvertFrom-Json) -IssueNumber $IssueNumber
}

# The owner's feedback on the issue's open feature pull request (Select-PRFeedback): its
# conversation comments, reviews and inline comments, read over REST. A failed read is
# logged and gives none: a prompt is built without it.
function Get-PRFeedback {
    param([Parameter(Mandatory)][int]$IssueNumber)
    try {
        $pr = Get-IssuePR -IssueNumber $IssueNumber
        if ($pr -eq 0) { return @() }
        $talk    = @(Read-IssueComments -IssueNumber $pr)
        $reviews = @(Read-PRList -Path "pulls/$pr/reviews" -Jq $KanbanReviewsJq)
        $inline  = @(Read-PRList -Path "pulls/$pr/comments" -Jq $KanbanReviewCommentsJq)
    } catch {
        Write-Log "  ⚠️ $($_.Exception.Message)" -Color Yellow
        return @()
    }
    return @(Select-PRFeedback -Talk $talk -Reviews $reviews -Inline $inline -AppSlug (Get-AppSlug))
}

# Decision: the bodies of the orchestrator's own signal comments among -Comments, oldest
# first: comments that start with -Prefix AND were written by the orchestrator
# (Test-OrchestratorAuthor). The prefix alone is not proof of origin — anyone who can
# comment can type it — so a comment from any other author is never orchestrator history,
# whatever it starts with.
function Select-SignalComments {
    param([object[]]$Comments = @(), [string]$Prefix = '🤖', [string]$AppSlug = '')
    return @($Comments |
        Where-Object {
            "$($_.body)".StartsWith($Prefix) -and
                (Test-OrchestratorAuthor -Login "$($_.login)" -Type "$($_.type)" -Association "$($_.association)" -Body "$($_.body)" -AppSlug $AppSlug)
        } |
        ForEach-Object { "$($_.body)" })
}

# The orchestrator's own signal comments on an issue (Select-SignalComments). Read over
# REST (Read-IssueComments), every page, for the author's type; an unreadable issue gives none.
function Get-SignalComments {
    param([Parameter(Mandatory)][int]$IssueNumber, [string]$Prefix = '🤖')

    try { $comments = Read-IssueComments -IssueNumber $IssueNumber } catch { return @() }
    return Select-SignalComments -Comments @($comments) -Prefix $Prefix -AppSlug (Get-AppSlug)
}

# ── Attempts (run history in the carrier) ────────────────────────────────────
# Every implement run is recorded in attempts[] in AGENT-STATE — both successes
# and failures — with the five optional fields (implemented, left_undone,
# issues_discovered, follow_ups, commands, procedure) populated on runs that gave a
# closing note. The three note lists are arrays holding every item of the note, a
# discovered one as { item, ending, outcome } (plain text in attempts before #751);
# follow_ups holds the proposed follow-ups ({ title, why, waits_on_owner }), which
# Open-FollowUps opens from the last attempt, with the review's, after the merge, or after the issue is
# closed as already implemented.
# The "## Attempts" body section is re-rendered after each write.

# Decision: one attempts[] entry, stamped -Now. The reason is stored in the form
# Format-AttemptReason gives (one line, cut at 400 characters). -Note holds the closing note's lists by parameter name (Implemented,
# LeftUndone, IssuesDiscovered): every item kept, an empty list being the agent's "none";
# a list that is not in -Note gives no field — a failed run passes no note, and its entry
# gets no note fields (#418).
function New-AttemptEntry {
    param(
        [Parameter(Mandatory)][string]$Stage,
        [string]$Reason = '',
        [Parameter(Mandatory)][int]$Attempt,
        [Parameter(Mandatory)][int]$Max,
        [Parameter(Mandatory)][datetime]$Now,
        [System.Collections.IDictionary]$Note = @{},
        [string]$Commands  = '',
        [string]$Procedure = ''
    )
    $short = Format-AttemptReason -Reason $Reason
    $entry = [pscustomobject]@{
        attempt   = $Attempt
        of        = $Max
        stage     = $Stage
        reason    = $short
        timestamp = $Now.ToUniversalTime().ToString('o')
    }
    $noteFields = [ordered]@{ Implemented = 'implemented'; LeftUndone = 'left_undone'; IssuesDiscovered = 'issues_discovered' }
    foreach ($param in $noteFields.Keys) {
        if ($Note.ContainsKey($param)) {
            $items = @($Note[$param] | Where-Object { "$_".Trim() })
            $entry | Add-Member -NotePropertyName $noteFields[$param] -NotePropertyValue $items -Force
        }
    }
    if ($Note.ContainsKey('FollowUps')) {
        $entry | Add-Member -NotePropertyName follow_ups -NotePropertyValue @($Note['FollowUps'] | Where-Object { $_ }) -Force
    }
    if ($Commands)         { $entry | Add-Member -NotePropertyName commands            -NotePropertyValue $Commands         -Force }
    if ($Procedure)        { $entry | Add-Member -NotePropertyName procedure           -NotePropertyValue $Procedure        -Force }
    return $entry
}

# Decision: the carrier with -Entry appended to attempts[] and attempt_count set to
# -Attempt, as a copy. -KeptCount is the count a successful run leaves unchanged, in the
# review's extra round (Get-ExtraRoundAttemptCount); a failed run always stores -Attempt.
function Update-AttemptHistory {
    param([Parameter(Mandatory)][pscustomobject]$State, [Parameter(Mandatory)][pscustomobject]$Entry, [Parameter(Mandatory)][int]$Attempt, $KeptCount = $null)
    $count   = if ($null -ne $KeptCount -and -not "$($Entry.reason)") { [int]$KeptCount } else { $Attempt }
    $state   = $State.PSObject.Copy()
    $history = @($state.attempts | Where-Object { $_ }) + $Entry
    $state | Add-Member -NotePropertyName attempts      -NotePropertyValue @($history) -Force
    $state | Add-Member -NotePropertyName attempt_count -NotePropertyValue $count      -Force
    return $state
}

function Add-ImplementAttempt {
    param(
        [Parameter(Mandatory)][int]$IssueNumber,
        [Parameter(Mandatory)][string]$Stage,
        [string]$Reason           = '',
        [Parameter(Mandatory)][int]$Attempt,
        $KeptCount                = $null,
        [Parameter(Mandatory)][int]$Max,
        [string[]]$Implemented      = @(),
        [string[]]$LeftUndone       = @(),
        [object[]]$IssuesDiscovered = @(),
        [object[]]$FollowUps        = @(),
        [string]$Commands         = '',
        [string]$Procedure        = ''
    )
    $state = Get-IssueState -IssueNumber $IssueNumber
    if ($null -eq $state) { return }
    # The bound parameters carry the note: a list the caller did not pass gives no field.
    $entry = New-AttemptEntry -Stage $Stage -Reason $Reason -Attempt $Attempt -Max $Max -Now (Get-Date) `
        -Note $PSBoundParameters -Commands $Commands -Procedure $Procedure
    $state = Update-AttemptHistory -State $state -Entry $entry -Attempt $Attempt -KeptCount $KeptCount
    Set-PlanningState -IssueNumber $IssueNumber -State $state
    Set-AttemptsSection -IssueNumber $IssueNumber -State $state -Max $Max
}

# The form an attempt record stores its reason in (a decision): whitespace collapsed,
# trimmed, and cut to 397 characters and '...' when longer than 400. The one
# definition, shared by the record and the repeat comparison (Get-RepeatDecision).
function Format-AttemptReason {
    param([string]$Reason = '')
    $short = ("$Reason" -replace '\s+', ' ').Trim()
    if ($short.Length -gt 400) { $short = $short.Substring(0, 397) + '...' }
    return $short
}

# The reason recorded for the attempt before this one in the current round (a
# decision over the carrier -State): the last attempts[] entry's reason while
# attempt_count is above 0, '' otherwise — after a reset (a success, an owner's
# comment) an earlier round's attempts never count.
function Get-PreviousAttemptReason {
    param($State)
    if (-not $State -or -not $State.PSObject.Properties['attempt_count'] -or [int]$State.attempt_count -le 0) { return '' }
    $last = @($State.attempts | Where-Object { $_ }) | Select-Object -Last 1
    if (-not $last) { return '' }
    return "$($last.reason)"
}

function Add-FailedAttempt {
    param(
        [Parameter(Mandatory)][int]$IssueNumber,
        [Parameter(Mandatory)][string]$Stage,
        [string]$Reason,
        [Parameter(Mandatory)][int]$Attempt,
        [Parameter(Mandatory)][int]$Max
    )
    Add-ImplementAttempt -IssueNumber $IssueNumber -Stage $Stage -Reason $Reason -Attempt $Attempt -Max $Max
}

# Decision: the carrier with a new round started (attempt_count 0), as a copy; $null when
# there is no carrier or no failed attempt in the current round — nothing to reset.
function Get-AttemptReset {
    param($State)
    if ($null -eq $State -or -not $State.PSObject.Properties['attempt_count'] -or -not $State.attempt_count) { return $null }
    $state = $State.PSObject.Copy()
    $state | Add-Member -NotePropertyName attempt_count -NotePropertyValue 0 -Force
    return $state
}

# Starts a new round: after success, or when the owner asks for a retry (Get-AttemptReset).
function Reset-AttemptCount {
    param([Parameter(Mandatory)][int]$IssueNumber)
    $state = Get-AttemptReset -State (Get-IssueState -IssueNumber $IssueNumber)
    if ($null -eq $state) { return }
    Set-PlanningState -IssueNumber $IssueNumber -State $state
    Set-AttemptsSection -IssueNumber $IssueNumber -State $state
}

# Decision: the Attempts status line for -Count failed attempts this round, of -Max (0: unknown).
function Get-AttemptsStatus {
    param([int]$Count, [int]$Max = 0)
    if ($Count -eq 0)                     { return 'no failure in the current round' }
    if ($Max -gt 0 -and $Count -ge $Max)  { return "failed $Count/$Max — waiting on you: fix it hands-on or comment with guidance, then comment to retry" }
    if ($Max -gt 0)                       { return "retrying — $Count/$Max attempts used" }
    return "$Count failed attempt(s) this round"
}

# Decision: the "## Attempts" section for a carrier — its status (Get-AttemptsStatus) and
# every attempt; $null when it records none.
function Format-AttemptsSection {
    param([Parameter(Mandatory)]$State, [int]$Max = 0)
    $history = @($State.attempts | Where-Object { $_ })
    if ($history.Count -eq 0) { return $null }
    $count  = if ($State.PSObject.Properties['attempt_count']) { [int]$State.attempt_count } else { 0 }
    $status = Get-AttemptsStatus -Count $count -Max $Max

    $sb = [System.Text.StringBuilder]::new()
    $null = $sb.AppendLine('## Attempts')
    $null = $sb.AppendLine()
    $null = $sb.AppendLine("**Status:** $status")
    $null = $sb.AppendLine()
    foreach ($a in $history) {
        $null = $sb.AppendLine("- **Attempt $($a.attempt)/$($a.of)** · $($a.stage) · $($a.timestamp) — $($a.reason)")
    }
    return $sb.ToString().TrimEnd()
}

function Set-AttemptsSection {
    param([Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)]$State, [int]$Max = 0)
    $markdown = Format-AttemptsSection -State $State -Max $Max
    if ($null -eq $markdown) { return }
    Set-IssueBodySection -IssueNumber $IssueNumber `
        -BeginMarker $KanbanAttemptsBeginMarker -EndMarker $KanbanAttemptsEndMarker `
        -Markdown $markdown
}

# ── Usage-limit pause and resume ──────────────────────────────────────────────
# A spent usage allowance parks the issue on agent:paused with the resume time in
# the carrier; no attempt is counted and no stage is stored — where the issue goes
# on is decided at the resume, from its readiness (#380). Every orchestrator run calls
# Resume-PausedIssues before its own stage (#306); orchestrator.yml's hourly reconcile is the
# fallback for a quiet repo.

# Decision: the carrier with its resume time set to -Until (the round-trip text), as a copy.
function Update-PauseUntil {
    param([Parameter(Mandatory)][pscustomobject]$State, [Parameter(Mandatory)][string]$Until)
    $state = $State.PSObject.Copy()
    $state | Add-Member -NotePropertyName paused_until -NotePropertyValue $Until -Force
    return $state
}

# Decision: the carrier without its resume time, as a copy; $null when there is no carrier
# or it stores none — nothing to clear.
function Get-PauseClear {
    param($State)
    if (-not ($State -and $State.PSObject.Properties['paused_until'])) { return $null }
    $state = $State.PSObject.Copy()
    $state.PSObject.Properties.Remove('paused_until')
    return $state
}

# Decision: the 🤖⏳ comment a pause posts, naming the resume time -Until in UTC.
function Format-PauseComment {
    param([Parameter(Mandatory)][datetime]$Until)
    return ("🤖⏳ Paused — the Claude usage limit is reached. Work resumes " +
        "after $($Until.ToUniversalTime().ToString('yyyy-MM-dd HH:mm')) UTC, on the next orchestrator run or the hourly check " +
        "(``pwsh -NoProfile -File .github/orchestrator/orchestrator.ps1 reconcile`` resumes it now). No attempt was counted; nothing for you to do.")
}

function Suspend-ForUsageLimit {
    param([Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][datetime]$Until)
    $state = Get-IssueState -IssueNumber $IssueNumber
    if ($state) {
        Set-PlanningState -IssueNumber $IssueNumber -State (Update-PauseUntil -State $state -Until $Until.ToUniversalTime().ToString('o'))
    }
    Set-AgentState -IssueNumber $IssueNumber -Label 'agent:paused'
    Add-Comment -Number $IssueNumber -Body (Format-PauseComment -Until $Until)
    Write-Log "⏳ Issue #$IssueNumber paused until $($Until.ToString('o'))." -Color Yellow
}

# Decision: the paused issues due at -Now among -Paused ({ Number; State } each): those
# whose resume time has passed, and those with no resume time stored.
function Select-DuePausedIssues {
    param([object[]]$Paused = @(), [Parameter(Mandatory)][datetime]$Now)
    $due = foreach ($p in $Paused) {
        $st = $p.State
        $until = if ($st -and $st.PSObject.Properties['paused_until'] -and $st.paused_until) {
            ([datetime]$st.paused_until).ToUniversalTime()
        } else { $Now }
        if ($until -le $Now) { [pscustomobject]@{ Number = $p.Number; State = $st } }
    }
    return @($due | Where-Object { $_ })
}

# Resumes every agent:paused issue whose resume time has passed (Select-DuePausedIssues) —
# after one probe (Invoke-EngineCheck) confirms the engine answers again; if its Outcome is
# still usage_limit, the resume times move to the new reset time (Get-PauseUntil) without a
# comment. A due issue — also one with no resume time
# stored — starts again through Restart-Issue, the one re-entry function: a ready
# issue goes to agent:backlog, any other loses its state labels and gets a refine
# run, which reads an owner's answer that came during the pause (#380). The resume
# posts no comment of its own; Restart-Issue's comment is the record.
function Resume-PausedIssues {
    # REST, not `gh issue list` (GraphQL): every orchestrator run now pays for this call.
    $raw = gh api "repos/$KanbanRepo/issues?labels=agent:paused&state=open&per_page=100" `
        --jq '.[] | select(.pull_request == null) | .number' 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Failed to list agent:paused issues: $raw" }
    $numbers = @($raw | Where-Object { "$_".Trim() } | ForEach-Object { [int]"$_" })
    if ($numbers.Count -eq 0) { Write-Log "No paused issues." -Color DarkGray; return }

    $now    = (Get-Date).ToUniversalTime()
    $paused = foreach ($n in $numbers) { [pscustomobject]@{ Number = $n; State = (Get-IssueState -IssueNumber $n) } }
    $due    = @(Select-DuePausedIssues -Paused @($paused) -Now $now)
    if ($due.Count -eq 0) { Write-Log "$($numbers.Count) paused issue(s); none due yet." -Color DarkGray; return }

    $probe = Invoke-EngineCheck
    $still = if ($probe.Outcome -eq 'usage_limit') { Get-PauseUntil -ResumeAt $probe.ResumeAt } else { $null }
    if ($still) {
        foreach ($d in $due) {
            if ($d.State) {
                Set-PlanningState -IssueNumber $d.Number -State (Update-PauseUntil -State $d.State -Until $still.ToString('o'))
            }
        }
        Write-Log "⏳ Usage limit still in effect — $($due.Count) issue(s) now resume after $($still.ToString('o'))." -Color Yellow
        return
    }

    # Each due issue in its own catch: one whose write fails is logged and does not stop the others.
    foreach ($d in $due) {
        # Clear the pause first: Restart-Issue re-reads the carrier, so writing this
        # older state object after it would undo its attempt reset.
        $went = try {
            $cleared = Get-PauseClear -State $d.State
            if ($cleared) { Set-PlanningState -IssueNumber $d.Number -State $cleared }
            Restart-Issue -IssueNumber $d.Number -Reason 'usage limit lifted'
        } catch { Write-Log "  ⚠️ Issue #$($d.Number): $($_.Exception.Message)" -Color Yellow; $null }
        if ($went) {
            Write-Log "▶ Issue #$($d.Number) resumed ($went)." -Color Green
        } else {
            Write-Log "  ⚠️ Issue #$($d.Number) could not be restarted after the pause — the hourly check retries it." -Color Yellow
        }
    }
}

# ── Atomic state transition (label + lane in one call) ───────────────────────

# Decision: the carrier with the failure recorded (failed_at, failed_reason), as a copy.
function Update-FailedState {
    param([Parameter(Mandatory)][pscustomobject]$State, [string]$FailedAt, [string]$Reason)
    $state = $State.PSObject.Copy()
    if ($null -eq $state.failed_at) {
        $state | Add-Member -NotePropertyName failed_at -NotePropertyValue $FailedAt -Force
    } else {
        $state.failed_at = $FailedAt
    }
    if ($null -eq $state.failed_reason) {
        $state | Add-Member -NotePropertyName failed_reason -NotePropertyValue $Reason -Force
    } else {
        $state.failed_reason = $Reason
    }
    return $state
}

# The agent:failed hand-over: -Body tells the owner why, then failed_at and failed_reason
# go into the carrier, then the label (Submit-OwnerHandover). Every agent:failed with a
# message goes through here; a pull request closed unmerged alone sets it label first.
function Set-AgentFailedState {
    param([int]$IssueNumber, [string]$FailedAt, [string]$Reason, [Parameter(Mandatory)][string]$Body)

    $state  = Get-IssueState -IssueNumber $IssueNumber
    $failed = if ($state) { Update-FailedState -State $state -FailedAt $FailedAt -Reason $Reason } else { $null }
    Submit-OwnerHandover -IssueNumber $IssueNumber -Label 'agent:failed' -Body $Body -State $failed
}

# Decision: the open questions were already asked (the carrier's questions_asked_at).
function Test-QuestionsAsked {
    param($State = $null)
    return [bool]($State -and $State.PSObject.Properties['questions_asked_at'] -and $State.questions_asked_at)
}

# Decision: a hand-over to -Label may go without a message — only back to human:decision,
# and only when the carrier -State records that the questions were already asked.
function Test-HandoverMessageOptional {
    param([string]$Label, $State = $null)
    return $Label -eq 'human:decision' -and (Test-QuestionsAsked -State $State)
}

# The one hand-over of the turn to the owner (#655): human:decision, human:approval or
# agent:failed. In a fixed order — -Body as a required comment, then -State into the
# carrier when given, then the label, always last. A post or a write that still fails
# throws write_failed and the label has not moved, so the issue is still the agent's and
# the recovery pass retries it: an issue never waits on the owner without a message that
# says so. -Body may be left out only when the carrier shows the questions were asked
# (Test-HandoverMessageOptional); otherwise it throws before anything is written.
function Submit-OwnerHandover {
    param(
        [Parameter(Mandatory)][int]$IssueNumber,
        [Parameter(Mandatory)][ValidateSet('human:decision', 'human:approval', 'agent:failed')][string]$Label,
        [string]$Body = '',
        [pscustomobject]$State = $null
    )
    if ($Body) {
        Add-Comment -Number $IssueNumber -Required -Body $Body
    } else {
        $carrier = if ($State) { $State } else { Get-IssueState -IssueNumber $IssueNumber }
        if (-not (Test-HandoverMessageOptional -Label $Label -State $carrier)) {
            throw "Submit-OwnerHandover: issue #$IssueNumber cannot go to $Label without a message — no message has told the owner."
        }
    }
    if ($State) { Set-PlanningState -IssueNumber $IssueNumber -State $State }
    Set-AgentState -IssueNumber $IssueNumber -Label $Label
}

# Decision: the board lane of state label -Label, from $StateLabels (lib/Config.ps1) — the
# one table that says what each state label means; '' for a label it does not hold.
function Get-StateLane {
    param([string]$Label)
    $spec = $StateLabels[$Label]
    return $(if ($spec) { $spec.LaneName } else { '' })
}

# Decision: entering -Label passes the readiness gate — backlog entry requires refined +
# architected + planned and zero open questions (Test-Readiness).
function Test-ReadinessGated {
    param([string]$Label)
    return $Label -eq 'agent:backlog'
}

# Decision: the state labels among -Labels. "Which labels are the orchestrator's" is the
# key set of $StateLabels, so a new state is recognised by adding its row.
function Select-StateLabels {
    param([string[]]$Labels = @())
    return @($Labels | Where-Object { $StateLabels.Contains($_) })
}

# Decision: what setting state label -Label does to an issue carrying the state labels
# -Current: { Kind; Message; Remove; Add; CarryHold }.
#   same         the label the issue already carries is no transition: nothing on the issue
#                changes, so AllowedFrom is not asked; the lane still follows the label.
#   not-allowed  AllowedFrom refuses it — strict, so invalid paths surface immediately
#                rather than silently reaching the wrong state. A refused transition means
#                the issue left the designed path somewhere: the entry point that brought
#                it here is what to close; the table is never widened to accept it
#                (TEMPLATE.md, "The state machine is rigid"). Message is the refusal.
#   move         remove the labels in Remove, add Add ('' when it is already there), and
#                when CarryHold, move an owner's human:approval into the carrier.
function Get-StateTransition {
    param([string]$Label, [string[]]$Current = @())
    $current = @($Current)
    $replace = @($current | Where-Object { $_ -ne $Label })
    if ($current.Count -eq 1 -and $current[0] -eq $Label) {
        return [pscustomobject]@{ Kind = 'same'; Message = ''; Remove = @(); Add = ''; CarryHold = $false }
    }
    $spec = $StateLabels[$Label]
    if ($spec -and $spec.ContainsKey('AllowedFrom') -and $null -ne $spec.AllowedFrom -and @($spec.AllowedFrom).Count -gt 0) {
        $currentLabel = if ($current.Count -gt 0) { $current[0] } else { $null }
        if (-not (@($spec.AllowedFrom) -contains $currentLabel)) {
            return [pscustomobject]@{
                Kind = 'not-allowed'; Remove = @(); Add = ''; CarryHold = $false
                Message = "Set-AgentState: transition from '$currentLabel' to '$Label' is not allowed — the issue left the designed path; close the entry point that brought it to '$currentLabel', never widen the label table."
            }
        }
    }
    return [pscustomobject]@{
        Kind      = 'move'
        Message   = ''
        Remove    = $replace
        Add       = $(if ($current -notcontains $Label) { $Label } else { '' })
        CarryHold = ($replace -contains 'human:approval' -and $Label -ne 'agent:shipped')
    }
}

# Decision: the carrier with the owner's merge-hold request recorded (approval_required), as a copy.
function Update-ApprovalHold {
    param([Parameter(Mandatory)][pscustomobject]$State)
    $state = $State.PSObject.Copy()
    $state | Add-Member -NotePropertyName approval_required -NotePropertyValue $true -Force
    return $state
}

# The one setter for every state label: the agent:* states and the two human:*
# holds. An issue carries exactly one of them (#225) — setting one replaces whichever
# the issue has, other labels are untouched, and the board lane follows. An owner's
# human:approval is a merge-hold request: when a later state replaces the label, the
# request moves into the carrier (approval_required) so ship still holds the PR.
# What the transition is, is Get-StateTransition's answer.
function Set-AgentState {
    param([int]$IssueNumber, [string]$Label)

    # The board option id is resolved here, not stored in the table: the KANBAN_OPT_*
    # ids are repository variables, and freezing them into the table at load time made
    # every lane move a no-op whenever they were set after the module loaded.
    $laneName = Get-StateLane -Label $Label
    $laneId   = if ($laneName) { Get-LaneOptionId -LaneName $laneName } else { '' }

    if (Test-ReadinessGated -Label $Label) {
        if (-not (Test-Readiness -State (Get-IssueState -IssueNumber $IssueNumber))) {
            Write-Log "  ⚠️ Readiness gate FAILED for #${IssueNumber} — refusing entry to Backlog. Run refine/architect/plan first." -Color Yellow
            return
        }
    }

    # Read the labels via REST (Get-IssueLabel), not the GraphQL `gh issue view`.
    # Hot path — runs on every transition.
    $current    = @(Select-StateLabels -Labels @(Get-IssueLabel -IssueNumber $IssueNumber))
    $transition = Get-StateTransition -Label $Label -Current $current

    if ($transition.Kind -eq 'same') {
        if ($laneId -and $laneName) { $null = Move-ToLane -IssueNumber $IssueNumber -OptionId $laneId -LaneName $laneName }
        return
    }
    if ($transition.Kind -eq 'not-allowed') { throw $transition.Message }

    if ($transition.CarryHold) {
        $state = Get-IssueState -IssueNumber $IssueNumber
        if ($state) { Set-PlanningState -IssueNumber $IssueNumber -State (Update-ApprovalHold -State $state) }
    }
    foreach ($old in @($transition.Remove)) { Set-IssueLabel -Number $IssueNumber -Remove $old }
    if ($transition.Add) { Set-IssueLabel -Number $IssueNumber -Add $transition.Add }

    if ($laneId -and $laneName) {
        $null = Move-ToLane -IssueNumber $IssueNumber -OptionId $laneId -LaneName $laneName
    }
}

# True when the issue was opened by a person in TrustedAuthors (Test-TrustedPerson) or by
# the orchestrator's own GitHub App (an epic's child issue, Test-OrchestratorAuthor),
# whatever association GitHub reports for the App (#312). An outsider's issue on a public
# repo, and any other bot's, is never processed: the workflow's refine gate admits every
# bot, so this door is what turns a foreign one away. One REST call — never GraphQL: it
# runs on every Invoke-Orchestration. An unreadable author ends the run red (#635): a read
# that still fails after its retries (Invoke-GhRead), or an answer that is empty or not
# JSON, throws read_failed — it is never taken for an untrusted author.
function Test-TrustedAuthor {
    param([Parameter(Mandatory)][int]$IssueNumber)
    $step = "read the author of issue #$IssueNumber"
    $raw  = "$(Invoke-GhRead -Step $step -Block {
        gh api "repos/$KanbanRepo/issues/$IssueNumber" --jq '{association: .author_association, login: .user.login, type: .user.type}' 2>&1 | Out-String
    })".Trim()
    $author = $null
    if ($raw) { try { $author = $raw | ConvertFrom-Json -ErrorAction Stop } catch { $author = $null } }
    if ($null -eq $author) {
        Stop-Stage -Outcome read_failed -Message "Could not ${step}: gh's answer names no author:`n$raw"
    }
    return (Test-OrchestratorAuthor -Login "$($author.login)" -Type "$($author.type)" -AppSlug (Get-AppSlug)) -or
        (Test-TrustedPerson -Type "$($author.type)" -Association "$($author.association)")
}

function Get-IssueLabel {
    <#
    .SYNOPSIS
        All label names on an issue, read via REST.
    .DESCRIPTION
        The orchestrator is GraphQL-bound, and reading labels through
        `gh issue view` costs GraphQL points. Every label read goes through this
        one REST call, so there is a single place to hold the line.
    #>
    param([int]$IssueNumber)

    # A read that still fails after its retries throws read_failed (#635) — never @().
    $out = Invoke-GhRead -Step "read the labels of issue #$IssueNumber" -Block {
        gh api "repos/$KanbanRepo/issues/$IssueNumber/labels" --jq 'map(.name) | .[]' 2>&1 | Out-String
    }
    return @($out.Trim() -split '
?
' | Where-Object { $_ })
}

# Decision: the single definition of "this issue's own merge/close event was already
# processed" (#275), from the issue's -Labels. agent:shipped is the only terminal label for
# this question — agent:failed is NOT: a human fixing a failed issue by hand and merging is
# exactly the case that must still transition to agent:shipped (#266).
function Test-ShippedLabel {
    param([string[]]$Labels = @())
    return (@($Labels) -contains 'agent:shipped')
}

# Whether the issue shipped (Test-ShippedLabel). Exported so both the cheap pre-check in
# orchestrator.yml's pr-closed job and Complete-HeldPR's own guard call the same rule
# instead of each re-typing it — orchestrator.yml's bash check re-typing this exact rule,
# and drifting from it, is what left #268 stuck at agent:failed after #267.
function Test-IssueShipped {
    param([int]$IssueNumber)
    return Test-ShippedLabel -Labels @(Get-IssueLabel -IssueNumber $IssueNumber)
}

# The shipped guard (#377): checked at the start of every attempt and right before
# every push, PR lookup and PR creation. The shipped label can arrive at any moment
# of the agent's run (the owner merged by hand), so one check per round is not
# enough. It ends the stage on the outcome 'shipped' (Stop-Stage); the orchestrator says
# so once and changes no label.
function Assert-NotShipped {
    param([int]$IssueNumber)
    if (Test-IssueShipped -IssueNumber $IssueNumber) { Stop-Stage -Outcome shipped -Message "issue #$IssueNumber already shipped" }
}

# Decision: the one line an implement run posts when its issue already shipped: a round
# stopped mid-way by a merge, or a run the start rule refused at agent:shipped. Names the
# merged pull request when -MergedPRs (gh pr list's numbers) has one.
function Format-ShippedStopComment {
    param([object[]]$MergedPRs = @())
    $which = if ($MergedPRs.Count -gt 0) { " (PR #$($MergedPRs[0].number) merged)" } else { '' }
    return "🤖⏹ Stopped — issue already shipped$which; this round pushes nothing more and opens no pull request."
}

function Add-ShippedStopComment {
    param([Parameter(Mandatory)][int]$IssueNumber)
    $title    = (Read-Issue -IssueNumber $IssueNumber -What 'title for the branch').title
    $branch   = Get-BranchName -Number $IssueNumber -Title $title
    $mergedPR = @(gh pr list --head $branch --state merged --json number --limit 1 2>$null | ConvertFrom-Json)
    Add-Comment -Number $IssueNumber -Body (Format-ShippedStopComment -MergedPRs $mergedPR)
}

# Ends a round whose attempt failed before the agent ran with the same reason as the
# attempt before it (Get-RepeatDecision 'stop', #565): agent:failed at -Stage with
# -Reason, through the agent:failed hand-over with one 🤖❌ comment naming the repeated
# reason. The attempt is recorded by the caller, as every failed attempt is.
function Stop-RepeatedRound {
    param([Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][string]$Stage, [string]$Reason = '')
    $errBlock = Format-ErrorBlock -Raw $Reason
    Set-AgentFailedState -IssueNumber $IssueNumber -FailedAt $Stage -Reason $Reason -Body ("🤖❌ Stopped — the same failure happened twice before the agent ran at **$Stage**`n`n" +
        "$errBlock`n`nAnother attempt would fail the same way, so none was started. Every attempt is listed in the " +
        "issue's **Attempts** section. Fix the cause, then comment on this issue — that starts a new round.")
    Write-Log "⛔ Issue #$IssueNumber — the same failure twice before the agent ran at $Stage; round stopped." -Color Red
}

# ── A closed issue without a merge (#522) ─────────────────────────────────────
# An issue closed with no merged pull request carries no state label, rests in the
# Shipped lane and has one close note. agent:shipped alone means a merged PR.

# Removes every state label the issue carries (Select-StateLabels) and sets none. Not a
# transition into a state (Set-AgentState): a closed issue, or one refine is about to
# claim again, is in no state.
function Clear-StateLabels {
    param([Parameter(Mandatory)][int]$IssueNumber)
    foreach ($stale in @(Select-StateLabels -Labels @(Get-IssueLabel -IssueNumber $IssueNumber))) {
        Set-IssueLabel -Number $IssueNumber -Remove $stale
    }
}

# The issue's close as REST gives it: state (open | closed), state_reason (completed |
# not_planned | duplicate | null), closed_by (the closer's login), pull_request (true
# for a pull request) and labels. Read from the fields, never from text. Read through
# Invoke-GhRead, so a read that still fails after its retries throws read_failed (#656).
$KanbanIssueCloseJq = '{state: .state, state_reason: .state_reason, closed_by: .closed_by.login, pull_request: (.pull_request != null), labels: [.labels[].name]}'

function Get-IssueClose {
    param([Parameter(Mandatory)][int]$IssueNumber)
    $raw = Invoke-GhRead -Step "read issue #$IssueNumber (close)" -Block {
        gh api "repos/$KanbanRepo/issues/$IssueNumber" --jq $KanbanIssueCloseJq 2>&1 | Out-String
    }
    return $raw | ConvertFrom-Json
}

# The issue's dependency summary as REST gives it ({ blocked_by; blocking; ... }), or
# nothing when it serves none. Read through Invoke-GhRead, so a read that still fails
# after its retries throws read_failed (#656); a read that succeeds with no summary is $null.
$KanbanDependencySummaryJq = '.issue_dependencies_summary'
function Get-IssueDependencySummary {
    param([Parameter(Mandatory)][int]$IssueNumber)
    $raw = "$(Invoke-GhRead -Step "read issue #$IssueNumber (dependencies)" -Block {
        gh api "repos/$KanbanRepo/issues/$IssueNumber" --jq $KanbanDependencySummaryJq 2>&1 | Out-String
    })"
    if (-not $raw.Trim() -or $raw.Trim() -eq 'null') { return $null }
    return $raw | ConvertFrom-Json
}

# A split parent's child -IssueNumber as REST gives it: { Number; State (open | closed);
# Reason (its state_reason); Title }, for Get-SplitClose. -ParentNumber names the parent,
# for the log. Read through Invoke-GhRead, so a read that still fails after its retries
# throws read_failed (#656).
$KanbanSplitChildJq = '{state, state_reason, title}'
function Get-SplitChild {
    param([Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][int]$ParentNumber)
    $raw = Invoke-GhRead -Step "read child issue #$IssueNumber of #$ParentNumber" -Block {
        gh api "repos/$KanbanRepo/issues/$IssueNumber" --jq $KanbanSplitChildJq 2>&1 | Out-String
    }
    $child = $raw | ConvertFrom-Json
    return [pscustomobject]@{ Number = $IssueNumber; State = "$($child.state)"; Reason = "$($child.state_reason)"; Title = "$($child.title)" }
}

# The open issues that block issue -IssueNumber ("blocked by" relationship), by number:
# { Number; Title } rows. Throws when the list cannot be read.
$KanbanOpenBlockersJq = '.[] | select(.state == "open") | {number, title} | @json'
function Get-OpenBlockers {
    param([Parameter(Mandatory)][int]$IssueNumber)
    $raw = gh api "repos/$KanbanRepo/issues/$IssueNumber/dependencies/blocked_by?per_page=100" --jq $KanbanOpenBlockersJq 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Could not list the blockers of issue #${IssueNumber}: $($raw.Trim())" }
    return @($raw -split '\r?\n' | Where-Object { $_.Trim().StartsWith('{') } | ForEach-Object {
        $row = $_ | ConvertFrom-Json
        [pscustomobject]@{ Number = [int]$row.number; Title = "$($row.title)" }
    } | Sort-Object Number)
}

# The issues issue -IssueNumber blocks ("blocking" relationship), one page of 100, as gh's
# JSON lines: {n: number, s: state, l: label names, b: open-blocker count} each. Returns
# gh's output and leaves its exit code in $LASTEXITCODE, so the caller can wrap it in
# Invoke-GhRetry (Start-UnblockedQueue, #652).
$KanbanBlockingJq = '.[] | {n: .number, s: .state, l: [.labels[].name], b: (.issue_dependencies_summary.blocked_by // 0)} | @json'
function Get-BlockedIssueLines {
    param([Parameter(Mandatory)][int]$IssueNumber)
    return gh api "repos/$KanbanRepo/issues/$IssueNumber/dependencies/blocking?per_page=100" --jq $KanbanBlockingJq 2>&1
}

# Decision: the issues whose feature/<n>-* branch (Get-BranchIssue) is among the head refs
# in -Refs (one per line): the numbers, sorted, each once.
function Select-FeatureIssues {
    param([string]$Refs = '')
    return @($Refs -split '\r?\n' | ForEach-Object { Get-BranchIssue -Branch $_.Trim() } | Where-Object { $_ -gt 0 } | Sort-Object -Unique)
}

# The issues that have a merged pull request on their feature/<n>-* branch, as Complete-HeldPR
# names an issue's branch (Select-FeatureIssues), from one REST listing of the closed pull
# requests of this repository (a fork's branch is not the issue's). Throws on a failed
# read — a closed issue must never lose agent:shipped because its merge could not be read.
function Get-MergedFeatureIssues {
    $raw = gh api --paginate "repos/$KanbanRepo/pulls?state=closed&per_page=100" `
        --jq '.[] | select(.merged_at != null and .head.repo.full_name == .base.repo.full_name) | .head.ref' 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Could not list the merged pull requests: $($raw.Trim())" }
    return Select-FeatureIssues -Refs $raw
}

# The one heading of the close note — how the handler, reconciliation and the
# orchestrator's own close recognise a note already posted.
$KanbanCloseNoteHeading = '🤖⏹ Closed without a merge'

# GitHub's close reasons (state_reason) in words.
$KanbanCloseReasons = @{ completed = 'completed'; not_planned = 'not planned'; duplicate = 'duplicate' }

# Decision: the close note: why the issue closed (-Reason: GitHub's close reason in words, or the
# orchestrator's own), who closed it, and that no pull request was merged.
function Format-CloseNote {
    param([Parameter(Mandatory)][string]$Reason, [string]$ClosedBy = '')
    $by = if ($ClosedBy) { "``$ClosedBy``" } else { 'unknown' }
    return ("$KanbanCloseNoteHeading`n`n- Reason: $Reason`n- Closed by: $by`n" +
        "- No pull request was merged, so this issue carries no ``agent:*`` or ``human:*`` label and rests in the Shipped lane.")
}

# Decision: whether -Comments hold the orchestrator's close note (Test-OrchestratorAuthor)
# posted since the issue was last reopened — the latest of the times in -Reopened, one per
# line — or ever, when it never was.
function Test-CloseNotePosted {
    param([object[]]$Comments = @(), [string]$Reopened = '', [string]$AppSlug = '')
    $latest = @($Reopened -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Sort-Object) | Select-Object -Last 1
    $since = if ($latest) { ConvertTo-UtcTime -Value $latest } else { [datetime]::MinValue }
    return @($Comments | Where-Object {
        $at = ConvertTo-UtcTime -Value $_.created_at
        "$($_.body)".StartsWith($KanbanCloseNoteHeading) -and $at -ge $since -and
            (Test-OrchestratorAuthor -Login "$($_.login)" -Type "$($_.type)" -Association "$($_.association)" -Body "$($_.body)" -AppSlug $AppSlug)
    }).Count -gt 0
}

# True when the orchestrator already posted the close note since the issue was last
# reopened (Test-CloseNotePosted). The orchestrator's own close posts the note just
# before it closes the issue, so the window opens at the reopen, not at the close. A
# failed read throws: better no repair this pass than a second note.
function Test-CloseNote {
    param([Parameter(Mandatory)][int]$IssueNumber)
    $raw = gh api --paginate "repos/$KanbanRepo/issues/$IssueNumber/events?per_page=100" `
        --jq '.[] | select(.event == "reopened") | .created_at' 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Could not read the events of #${IssueNumber}: $($raw.Trim())" }
    $comments = @(Read-IssueComments -IssueNumber $IssueNumber)
    return Test-CloseNotePosted -Comments $comments -Reopened $raw -AppSlug (Get-AppSlug)
}

# ── Draft until released (#377) ───────────────────────────────────────────────
# GitHub refuses to merge a draft, so a draft is the workflow's work in progress and
# a PR marked ready is the one to merge. A private repository on a plan without
# drafts refuses them; only that refusal is tolerated — any other failure is real.
# Decision: gh's answer names that refusal.
function Test-DraftUnsupported {
    param([string]$Output)
    return $Output -match '(?i)draft[^\r\n]*not (supported|available|enabled)'
}

# Marks the PR ready for review (-Undo: back to draft). Does nothing to a PR already
# in that state. $false when the repository has no drafts, $true otherwise.
function Set-PRReady {
    param([Parameter(Mandatory)][int]$PRNumber, [switch]$Undo)
    $ghArgs = @('pr', 'ready', $PRNumber, '--repo', $KanbanRepo)
    if ($Undo) { $ghArgs += '--undo' }
    $out = gh @ghArgs 2>&1 | Out-String
    if ($LASTEXITCODE -eq 0) { return $true }
    if (Test-DraftUnsupported -Output $out) {
        Write-Log "  ⚠️ PR #$PRNumber stays as it is — this repository does not support draft pull requests." -Color Yellow
        $global:LASTEXITCODE = 0
        return $false
    }
    throw "gh $($ghArgs -join ' ') failed:`n$($out.Trim())"
}

# ── Comment helper ────────────────────────────────────────────────────────────

# Decision: the comment body as it is posted. Every orchestrator comment starts with 🤖
# (signal) or · (noise): a body with neither (Test-OrchestratorPrefix) gets the noise
# prefix. In a workflow the orchestrator posts as its GitHub App and is recognised by that
# author; run by hand it posts on the person's own gh login, and then this prefix is what
# tells its comments apart from that person's (Test-OrchestratorAuthor) — orchestrator.yml
# ignores a trusted author's prefixed comment, and a missing prefix would make the
# orchestrator react to its own output. Every non-empty value in -Secrets (the values of
# Get-OrchestratorSecretNames) is masked as ***.
function Format-CommentBody {
    param([string]$Body = '', [object[]]$Secrets = @())
    if (-not (Test-OrchestratorPrefix -Text $Body)) { $Body = "· $Body" }
    foreach ($val in $Secrets) {
        if ($val) { $Body = $Body.Replace($val, '***') }
    }
    return $Body
}

# Posts -Body (Format-CommentBody) on issue or pull request -Number: POST
# repos/<repo>/issues/<n>/comments over REST, where a pull request's conversation comment
# is an issue comment on its number. Every post is retried (Invoke-GhRetry). -Required
# marks a comment that asks the owner something: a post that still fails after its
# retries throws write_failed (Invoke-GhWrite), since nothing would ask again (#645).
# Any other comment is best-effort: its failure is logged.
function Add-Comment {
    param([int]$Number, [string]$Body, [switch]$Required)
    $secrets = @(foreach ($name in Get-OrchestratorSecretNames) { Get-SecretValue -Name $name })
    $Body = Format-CommentBody -Body $Body -Secrets $secrets
    $tmp = New-TemporaryFile
    try {
        ConvertTo-Json -InputObject @{ body = $Body } -Compress | Out-File $tmp.FullName -Encoding utf8
        $step = "post a comment on #$Number"
        $post = { gh api --method POST "repos/$KanbanRepo/issues/$Number/comments" --input $tmp.FullName 2>&1 | Out-String }
        if ($Required) {
            $null = Invoke-GhWrite -Step $step -Block $post
            return
        }
        $out = Invoke-GhRetry -Description $step -Block $post
        if ($LASTEXITCODE -ne 0) {
            Write-Log "  ⚠️ Failed to post comment on #${Number}: $("$out".Trim())" -Color Yellow
        }
    } finally {
        Remove-Item $tmp.FullName -ErrorAction SilentlyContinue
    }
}

# ── Opening an issue (#536) ───────────────────────────────────────────────────
# Every issue an agent's work leads to — plan's child issues and the follow-ups of implement
# and review — is opened here, by the orchestrator, never by an agent. One REST call with a title and
# a body only: no label, so the new issue enters the flow like any other and refine runs
# on open. The body ends with the `Parent: #<n>` line that links it to its parent.
#
# The owner-wait note is written once, here: a fixed marker line and the reason. Refine
# reads it back (Get-OwnerWait) and, when its questioning leaves nothing open, asks the
# owner about the wait, so an issue that waits on the owner stops at human:decision and
# never reaches agent:backlog by itself.
$KanbanOwnerWaitMarker = '<!-- OWNER-WAIT -->'
$KanbanOwnerWaitLead   = '**Waits on the owner:**'

function Format-OwnerWaitNote {
    param([string]$Reason = '')
    $line = ("$Reason" -replace '\s+', ' ').Trim()
    if (-not $line) { $line = 'the owner confirms it before it is built.' }
    return "$KanbanOwnerWaitMarker`n$KanbanOwnerWaitLead $line"
}

# The reason of the owner-wait note in -Body, or $null when the body carries none.
function Get-OwnerWait {
    param([string]$Body)
    $pattern = [regex]::Escape($KanbanOwnerWaitMarker) + '[ \t]*\r?\n[ \t]*' + [regex]::Escape($KanbanOwnerWaitLead) + '[ \t]*(?<reason>[^\r\n]*)'
    $match = [regex]::Match("$Body", $pattern)
    if (-not $match.Success) { return $null }
    return $match.Groups['reason'].Value.Trim()
}

# Opens one issue and returns its number, read from the API's `number` field — or $null,
# with a warning logged, when GitHub refuses it.
function New-AgentIssue {
    param(
        [Parameter(Mandatory)][int]$ParentNumber,
        [Parameter(Mandatory)][string]$Title,
        [string]$Body = '',
        [switch]$WaitsOnOwner,
        [string]$WaitReason = ''
    )
    $parts = @("$Body".Trim())
    if ($WaitsOnOwner) { $parts += Format-OwnerWaitNote -Reason $WaitReason }
    $parts += "Parent: #$ParentNumber"
    $full = (@($parts | Where-Object { $_ }) -join "`n`n")

    $tmp = New-TemporaryFile
    try {
        $full | Out-File $tmp.FullName -Encoding utf8
        $out = gh api "repos/$KanbanRepo/issues" --method POST -f "title=$Title" -F "body=@$($tmp.FullName)" --jq '.number' 2>&1 | Out-String
        $number = 0
        if ($LASTEXITCODE -ne 0 -or -not [int]::TryParse($out.Trim(), [ref]$number) -or $number -le 0) {
            Write-Log "  ⚠️ Could not open issue '$Title': $($out.Trim())" -Color Yellow
            return $null
        }
        return $number
    } finally {
        Remove-Item $tmp.FullName -ErrorAction SilentlyContinue
    }
}

# Decision: the follow-ups still to open for a parent ({ title; why; waits_on_owner }), from
# its carrier: those of the last attempt that recorded follow-ups, then the review's
# (-ReviewFollowUps), minus every title already in `follow_ups_opened`. Titles are compared
# trimmed, in any case: the first entry of a title is opened, and it waits on the owner when
# any entry of that title does.
function Get-PendingFollowUps {
    param($State, [object[]]$ReviewFollowUps = @())
    if ($null -eq $State) { return @() }
    $last = @($State.attempts | Where-Object { $_ -and $_.PSObject.Properties['follow_ups'] }) | Select-Object -Last 1
    $done = if ($State.PSObject.Properties['follow_ups_opened']) { @($State.follow_ups_opened | Where-Object { $_ } | ForEach-Object { "$($_.title)" }) } else { @() }
    $pending = [ordered]@{}
    foreach ($f in @($last.follow_ups) + @($ReviewFollowUps)) {
        $title = "$($f.title)".Trim()
        if (-not $title -or $done -contains $title) { continue }
        if (-not $pending.Contains($title)) { $pending[$title] = [pscustomobject]@{ title = $title; why = "$($f.why)"; waits_on_owner = $false } }
        if ([bool]$f.waits_on_owner) { $pending[$title].waits_on_owner = $true }
    }
    return @($pending.Values)
}

# After the merge (Complete-Ship), or after the close of an issue that was already implemented
# (Invoke-ImplementRound): opens the follow-ups the last implement attempt proposed, and those
# of the review that approved the merged pull request -PRNumber (Get-ApprovalFollowUps).
# Each opened number is recorded in the parent's carrier straight after its POST, so a
# second run opens none twice; one 🤖 note on the parent names every follow-up as
# `#<n> — <title>`. Returns the opened follow-ups ({ title, number }).
function Open-FollowUps {
    param([Parameter(Mandatory)][int]$IssueNumber, [int]$PRNumber = 0)
    $state = Get-IssueState -IssueNumber $IssueNumber
    if ($null -eq $state) {
        Write-Log "  ⚠️ Could not read the carrier of #$IssueNumber — no follow-up opened." -Color Yellow
        return @()
    }
    $pending = @(Get-PendingFollowUps -State $state -ReviewFollowUps @(Get-ApprovalFollowUps -State $state -PRNumber $PRNumber))
    if ($pending.Count -eq 0) { return @() }

    $recorded = [System.Collections.Generic.List[object]]::new()
    if ($state.PSObject.Properties['follow_ups_opened']) { foreach ($o in @($state.follow_ups_opened | Where-Object { $_ })) { $recorded.Add($o) } }
    $opened = [System.Collections.Generic.List[object]]::new()
    $lines  = [System.Collections.Generic.List[string]]::new()
    foreach ($f in $pending) {
        $title  = $f.title
        $number = New-AgentIssue -ParentNumber $IssueNumber -Title $title -Body "$($f.why)" `
            -WaitsOnOwner:([bool]$f.waits_on_owner) -WaitReason "$($f.why)"
        if (-not $number) {
            $lines.Add("- $title — could not be opened")
            continue
        }
        $entry = [pscustomobject]@{ title = $title; number = $number }
        $recorded.Add($entry)
        $opened.Add($entry)
        $state | Add-Member -NotePropertyName follow_ups_opened -NotePropertyValue @($recorded) -Force
        Set-PlanningState -IssueNumber $IssueNumber -State $state
        $wait = if ([bool]$f.waits_on_owner) { ' (waits on the owner)' } else { '' }
        $lines.Add("- #$number — $title$wait")
    }
    Add-Comment -Number $IssueNumber -Body "🤖 Follow-ups opened`n`n$($lines -join "`n")"
    return $opened.ToArray()
}

# ── Branch helpers ────────────────────────────────────────────────────────────

# Decision: issue -Number's feature branch, feature/<n>-<up to three words of -Title>.
function Get-BranchName {
    param([int]$Number, [string]$Title)
    $words = ($Title -replace '[^a-zA-Z0-9\s]', '' -split '\s+') |
        Where-Object { $_ -and $KanbanStopWords -notcontains $_.ToLower() } |
        Select-Object -First 3 |
        ForEach-Object { $_.ToLower() }
    "feature/$Number-$($words -join '-')"
}

# The top of the git work tree the run is checked out in, never the module's install
# root ($_Root): the project files a stage reads (src/, .out-of-scope.md) come from here.
# Falls back to the current location when git gives nothing.
function Get-WorkTreeRoot {
    $root = "$(git rev-parse --show-toplevel 2>$null)".Trim()
    if ($root) { return $root }
    return (Get-Location).ProviderPath
}

function Get-CurrentIssueNumber {
    return Get-BranchIssue -Branch "$(git rev-parse --abbrev-ref HEAD 2>$null)"
}

# True when origin already carries this branch. Used to distinguish "first run for
# this issue" from "resuming work that was already pushed" — a distinction an
# ephemeral CI runner cannot make from local refs alone, because it clones only the
# default branch and therefore never has a local feature branch.
function Test-RemoteBranch {
    param([string]$Branch)
    # Deliberately NOT `--exit-code`: that flag makes git exit 2 when the ref is absent,
    # leaving $LASTEXITCODE poisoned for whatever the caller does next. This module
    # tests $LASTEXITCODE after native commands throughout, so a predicate must not
    # disturb it. Without the flag ls-remote exits 0 either way and empty output is the
    # signal.
    $out = git ls-remote --heads origin $Branch 2>$null | Out-String
    return (-not [string]::IsNullOrWhiteSpace($out))
}

# Decision: how issue work reaches branch -Branch, from what the clone shows (-Local: the
# output of `git branch --list`; -Current: the checked-out branch) and, once asked, whether
# origin carries it (-RemoteExists; $null while not asked):
#   stay                the branch exists locally and is checked out
#   checkout-local      it exists locally; check it out
#   ask-remote          no local branch: ask origin (Test-RemoteBranch), then decide again
#   resume-from-origin  origin carries prior work for this issue but this clone has no
#                       local branch — the NORMAL state on a hosted runner, which checks
#                       out only the default branch
#   create              no branch anywhere and -Default is checked out: create it
#   switch-then-create  no branch anywhere: switch to -Default first, then create it
function Get-FeatureBranchPath {
    param([object]$Local, [string]$Current, [string]$Branch, [string]$Default, [object]$RemoteExists = $null)
    if ($Local) {
        if ($Current -ne $Branch) { return 'checkout-local' }
        return 'stay'
    }
    if ($null -eq $RemoteExists) { return 'ask-remote' }
    if ($RemoteExists) { return 'resume-from-origin' }
    if ($Current -ne $Default) { return 'switch-then-create' }
    return 'create'
}

# Decision: the work tree has leftover changes — `git status --porcelain` printed something.
function Test-WorkTreeDirty {
    param([object]$Porcelain)
    return [bool]$Porcelain
}

function New-FeatureBranch {
    param([int]$Number, [string]$Title)
    $branch  = Get-BranchName -Number $Number -Title $Title
    $default = $KanbanDefaultBranch
    $current = git rev-parse --abbrev-ref HEAD

    $path = Get-FeatureBranchPath -Local (git branch --list $branch) -Current $current -Branch $branch -Default $default
    if ($path -eq 'ask-remote') {
        $path = Get-FeatureBranchPath -Local $null -Current $current -Branch $branch -Default $default `
            -RemoteExists (Test-RemoteBranch -Branch $branch)
    }

    if ($path -eq 'checkout-local') {
        git checkout --quiet $branch
    } elseif ($path -eq 'resume-from-origin') {
        # Falling through to the creation path below would cut a new branch from the
        # default, orphaning the pushed commits and guaranteeing a non-fast-forward
        # rejection at push time. Observed on issue #154: the agent re-implemented the
        # work, the suite passed (251 tests), then the push was refused and everything
        # died with the runner.
        #
        # Fetch with an explicit refspec so refs/remotes/origin/<branch> definitely
        # exists — HEAD then descends from the pushed tip, so the later plain push
        # fast-forwards, and Update-Branch can compare against it.
        git fetch --quiet origin "+refs/heads/${branch}:refs/remotes/origin/${branch}" 2>$null
        if ($LASTEXITCODE -ne 0) { throw "Could not fetch existing remote branch $branch" }
        git checkout --quiet -B $branch "origin/$branch"
        if ($LASTEXITCODE -ne 0) { throw "Could not check out existing branch $branch from origin" }
        Write-Log "  Resumed branch $branch from origin (prior work preserved)." -Color DarkGray
    } elseif ($path -in 'create', 'switch-then-create') {
        if ($path -eq 'switch-then-create') {
            git checkout --quiet $default
            if ($LASTEXITCODE -ne 0) { throw "Could not switch to $default before creating feature branch" }
        }
        git fetch --quiet origin $default 2>$null
        git reset --hard --quiet "origin/$default" 2>$null
        if ($LASTEXITCODE -ne 0) { throw "Could not sync $default with origin" }

        gh issue develop $Number --name $branch --base $default --checkout 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Log "  gh issue develop failed — falling back to git checkout -b" -Color Yellow
            git checkout --quiet -b $branch
        }
        Write-Log "  Created branch $branch (linked to issue #$Number)" -Color DarkGray
    }

    $dirty = git status --porcelain 2>$null
    if (Test-WorkTreeDirty -Porcelain $dirty) {
        git stash push --include-untracked -m "auto-stash before retry of issue #$Number" 2>&1 | Out-Null
        Write-Log "  Stashed leftover changes on $branch before retry." -Color DarkGray
    }

    Write-Log "  Branch $branch — ready." -Color DarkGray
    return $branch
}

# ── Project board helpers ─────────────────────────────────────────────────────

$script:_CachedProjectId  = $null
$script:_CachedCards      = @{}        # issue number → its card (Read-BoardCard)
$script:_ProjectIdFailed  = $false
$script:_BoardReadFailed  = $false
$script:_BoardUnavailable = $false     # no accepted sign-in for the board (Stop-BoardCalls)
$script:_BoardOwnerType   = $null      # the board owner's account type, once read (Get-BoardOwnerType)
$script:_AuthDiagPrinted  = $false

# Trusts the configured owner. Setup resolves and validates it once; runtime
# probing masked the real gh error from callers. Downstream gh project calls
# surface their actual error message instead of a generic "cannot resolve owner".
# Read from the board's settings on every call (Get-BoardSettings).
function Get-ResolvedOwner {
    $owner = (Get-BoardSettings).ProjectOwner

    if (-not $script:_AuthDiagPrinted) {
        Write-Log "── gh auth diagnostic (once per run) ──" -Color DarkGray
        $authOut  = (gh auth status 2>&1 | Out-String).Trim()
        foreach ($l in ($authOut -split "`r?`n")) { Write-Log "  $l" -Color DarkGray }
        $viewer   = (gh api user --jq '.login' 2>&1 | Out-String).Trim()
        Write-Log "  gh api user → '[$viewer]'" -Color DarkGray
        Write-Log "  KANBAN_PROJECT_OWNER = '[$owner]' (length=$($owner.Length))" -Color DarkGray
        $script:_AuthDiagPrinted = $true
    }

    if ($owner) { return $owner }
    Write-Log "  ⚠️ KANBAN_PROJECT_OWNER not configured — run: pwsh -NoProfile -File .github/orchestrator/setup.ps1" -Color Yellow
    return $null
}

# The one retry of a `gh` call: how many attempts, and the back-off between them (#630).
$script:GhRetryMaxAttempts  = 3
$script:GhRetryDelaySeconds = @(10, 30)

# Decision: whether a `gh` call is tried again — the seconds to wait before the next
# attempt, or $null to return now: when -ExitCode is 0 or -Attempt was the last of
# -MaxAttempts. Read from the exit code alone; gh's wording is never matched.
function Get-GhRetryDelay {
    param([int]$Attempt, [int]$MaxAttempts, [int]$ExitCode)
    if ($ExitCode -eq 0 -or $Attempt -ge $MaxAttempts) { return $null }
    $schedule = $script:GhRetryDelaySeconds
    return [int]$schedule[[Math]::Min($Attempt, $schedule.Count) - 1]
}

# Decision: the last non-blank line, trimmed, of what a `gh` call printed (-Output: one string,
# or a list of lines and error records), or nothing when there is none.
function Get-GhLastLine {
    param([object]$Output)
    return @($Output) | ForEach-Object { "$_" -split "`n" } | ForEach-Object Trim |
        Where-Object { $_ } | Select-Object -Last 1
}

# Runs -Block, a `gh` call, and tries it again whenever it exits non-zero, whatever the
# error, up to -MaxAttempts with the back-off of Get-GhRetryDelay. Returns the output of
# the attempt that succeeded, or of the last one, and leaves its exit code in $LASTEXITCODE.
# The retry line ends with the last line gh printed (Get-GhLastLine), which is only shown.
# -StopWhen is asked after every failed attempt: when it answers true, no further one is made.
function Invoke-GhRetry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][scriptblock]$Block,
        [string]$Description = 'gh',
        [int]$MaxAttempts = $script:GhRetryMaxAttempts,
        [scriptblock]$StopWhen
    )
    for ($attempt = 1; ; $attempt++) {
        $out  = & $Block
        $exit = $LASTEXITCODE
        if ($exit -ne 0 -and $StopWhen -and (& $StopWhen)) { $global:LASTEXITCODE = $exit; return $out }
        $delay = Get-GhRetryDelay -Attempt $attempt -MaxAttempts $MaxAttempts -ExitCode $exit
        if ($null -eq $delay) { $global:LASTEXITCODE = $exit; return $out }
        $line   = Get-GhLastLine -Output $out
        $reason = if ($line) { ": $line" } else { '' }
        Write-Log "  ⚠️ $Description failed (attempt $attempt/$MaxAttempts) — retrying in ${delay}s$reason" -Color DarkYellow
        Start-Sleep -Seconds $delay
    }
}

# The one GitHub read that never answers with a value it did not read (#635): runs -Block, a
# `gh` read, through Invoke-GhRetry with its attempts and back-off, and returns its output.
# When the last attempt still exits non-zero it throws read_failed (Stop-Stage) naming
# -Step in plain words, the attempts made and gh's last output verbatim (#467). Whether
# the read failed is read from the exit code alone.
function Invoke-GhRead {
    param([Parameter(Mandatory)][string]$Step, [Parameter(Mandatory)][scriptblock]$Block)
    $out = Invoke-GhRetry -Description $Step -Block $Block
    if ($LASTEXITCODE -ne 0) {
        Stop-Stage -Outcome read_failed -Message "Could not $Step after $script:GhRetryMaxAttempts attempts:`n$("$out".Trim())"
    }
    return $out
}

# The one GitHub write that never passes as saved when it was not (#645): Invoke-GhRead's
# sibling for a body write and a required comment. Runs -Block, a `gh` write, through
# Invoke-GhRetry and returns its output; when the last attempt still exits non-zero it
# throws write_failed (Stop-Stage) naming -Step, the attempts made and gh's last output.
function Invoke-GhWrite {
    param([Parameter(Mandatory)][string]$Step, [Parameter(Mandatory)][scriptblock]$Block)
    $out = Invoke-GhRetry -Description $Step -Block $Block
    if ($LASTEXITCODE -ne 0) {
        Stop-Stage -Outcome write_failed -Message "Could not $Step after $script:GhRetryMaxAttempts attempts:`n$("$out".Trim())"
    }
    return $out
}

# The text of file -Path at -Ref (a branch or a commit) over REST, $null when the file does
# not exist there: GitHub's 404 is an answer, read from the HTTP status line and never asked
# again. Any other failure throws read_failed after Invoke-GhRetry's attempts, and so does an
# answer without a 200: a file that was not read never passes as an absent or an empty one.
function Read-RepositoryFile {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Ref)
    $step = "read $Path at $Ref"
    $url  = "repos/$KanbanRepo/contents/$($Path)?ref=$([uri]::EscapeDataString($Ref))"
    $read = @{ Out = @() }
    $null = Invoke-GhRetry -Description $step -StopWhen { (Get-HttpStatus -Output ($read.Out -join "`n")) -eq 404 } -Block {
        $read.Out = @(gh api --include -H 'Accept: application/vnd.github.raw+json' $url 2>&1)
        $read.Out
    }
    $failed = $LASTEXITCODE -ne 0
    $global:LASTEXITCODE = 0
    $status = Get-HttpStatus -Output ($read.Out -join "`n")
    if ($failed -and $status -eq 404) { return $null }
    if ($failed -or $status -ne 200) {
        Stop-Stage -Outcome read_failed -Message "Could not $step after $script:GhRetryMaxAttempts attempts:`n$(($read.Out -join "`n").Trim())"
    }
    # The headers end at the first empty line; gh's error-stream text is never the file's.
    $text = @($read.Out | Where-Object { $_ -is [string] }) -join "`n"
    return ($text -split '\r?\n\r?\n', 2)[1]
}

# ── A second sign-in (#665) ───────────────────────────────────────────────────
# The implement job signs in again after its build step (orchestrator.yml app-token-save).
# Its last step asks GitHub whether the first token is still accepted, and pushes with the
# new one rather than with the one actions/checkout stored. Ship's wait for the required
# checks asks the same of its own token when a read of them fails (#703).

# Decision: the HTTP status of the first status line in `gh api --include` output
# (`HTTP/2.0 401 Unauthorized`), or 0 when it has none — a call that never reached GitHub.
function Get-HttpStatus {
    param([AllowEmptyString()][string]$Output)
    if ("$Output" -match '(?m)^HTTP/\S+\s+(\d{3})\b') { return [int]$Matches[1] }
    return 0
}

# Decision: what one sign-in probe's -Status says — 'refused' (401: GitHub no longer
# accepts the token), 'unknown' (no status, or a server error: ask again), else 'accepted'.
function Get-SignInProbeVerdict {
    param([int]$Status)
    if ($Status -eq 401) { return 'refused' }
    if ($Status -eq 0 -or $Status -ge 500) { return 'unknown' }
    return 'accepted'
}

# Whether GitHub refuses -Token: one authenticated read of this repository made with it
# (`gh api --include`), the answer read from its HTTP status line, never from gh's error
# text. A 401 is final, so it is never asked again; a call with no status or a server
# error is asked again with Invoke-GhRetry's back-off, and still unknown after the last
# attempt it counts as not refused. An empty -Token is not refused. GH_TOKEN is put back.
function Test-SignInRefused {
    param([AllowEmptyString()][string]$Token)
    if (-not $Token) { return $false }
    $saved = $env:GH_TOKEN
    try {
        $env:GH_TOKEN = $Token
        for ($attempt = 1; ; $attempt++) {
            $out     = gh api --include "repos/$KanbanRepo" 2>&1 | Out-String
            $verdict = Get-SignInProbeVerdict -Status (Get-HttpStatus -Output $out)
            if ($verdict -ne 'unknown') { return $verdict -eq 'refused' }
            $delay = Get-GhRetryDelay -Attempt $attempt -MaxAttempts $script:GhRetryMaxAttempts -ExitCode 1
            if ($null -eq $delay) { return $false }
            Write-Log "  ⚠️ asking GitHub whether it still accepts the sign-in gave no answer (attempt $attempt/$script:GhRetryMaxAttempts) — retrying in ${delay}s" -Color DarkYellow
            Start-Sleep -Seconds $delay
        }
    } finally {
        $env:GH_TOKEN = $saved
        $global:LASTEXITCODE = 0
    }
}

# Decision: the git settings that make git present -Token to -ServerUrl over the
# credential actions/checkout stored — one { Key; Value } each, in order. An empty
# extraheader first empties the list git reads from the checkout's config, so the stored
# header is never sent beside the new one.
function Get-GitCredentialConfig {
    param([Parameter(Mandatory)][string]$Token, [string]$ServerUrl = 'https://github.com')
    $key   = "http.$($ServerUrl.TrimEnd('/'))/.extraheader"
    $basic = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("x-access-token:$Token"))
    return @(
        [pscustomobject]@{ Key = $key; Value = '' }
        [pscustomobject]@{ Key = $key; Value = "AUTHORIZATION: basic $basic" }
    )
}

# Makes every later git call of this process push and fetch with -Token, through git's
# GIT_CONFIG_COUNT settings, read after every config file. Returns what it replaced, for
# Restore-GitCredential.
function Set-GitCredential {
    param([Parameter(Mandatory)][string]$Token)
    $server  = if ($env:GITHUB_SERVER_URL) { $env:GITHUB_SERVER_URL } else { 'https://github.com' }
    $entries = @(Get-GitCredentialConfig -Token $Token -ServerUrl $server)
    $names   = @('GIT_CONFIG_COUNT') + @(0..($entries.Count - 1) | ForEach-Object { "GIT_CONFIG_KEY_$_"; "GIT_CONFIG_VALUE_$_" })
    $saved   = @{}
    foreach ($n in $names) { $saved[$n] = [Environment]::GetEnvironmentVariable($n) }
    for ($i = 0; $i -lt $entries.Count; $i++) {
        [Environment]::SetEnvironmentVariable("GIT_CONFIG_KEY_$i", $entries[$i].Key)
        [Environment]::SetEnvironmentVariable("GIT_CONFIG_VALUE_$i", $entries[$i].Value)
    }
    $env:GIT_CONFIG_COUNT = "$($entries.Count)"
    return $saved
}

# Puts back the git settings Set-GitCredential replaced (-Saved).
function Restore-GitCredential {
    param([hashtable]$Saved)
    foreach ($n in @($Saved.Keys)) { [Environment]::SetEnvironmentVariable($n, $Saved[$n]) }
}

# ── The one board call (#721) ─────────────────────────────────────────────────
# Every run-time read and write of the board goes through Invoke-BoardCall, the only place
# that signs in with the board token (SECURITY.md § Board token). Every other call stays on
# the run's own sign-in.

$script:BoardTokenScopes = @('project', 'repo')

# Decision: what a board call signs in with — 'token' (there is a board token), 'missing'
# (an unattended run without one on a user's board, which no GitHub App reaches) or
# 'current' (the run's own sign-in: an organization's board, an owner type that could not
# be read, or a person's own login by hand).
function Get-BoardSignIn {
    param([bool]$HasToken, [string]$OwnerType = '', [string]$Runtime = '')
    if ($HasToken) { return 'token' }
    if ($OwnerType -eq 'User' -and $Runtime -eq 'github-actions') { return 'missing' }
    return 'current'
}

# Decision: why a board call made with the board token failed, from the `gh api --include
# user` answer that token gets (-Probe) — 'refused': GitHub does not accept the token (401),
# or its X-OAuth-Scopes header is absent or lacks a scope of $BoardTokenScopes;
# 'temporary': anything else.
function Get-BoardTokenVerdict {
    param([AllowEmptyString()][string]$Probe)
    $status = Get-HttpStatus -Output $Probe
    if ((Get-SignInProbeVerdict -Status $status) -eq 'refused') { return 'refused' }
    if ($status -lt 200 -or $status -ge 300) { return 'temporary' }
    $header = [regex]::Match($Probe, '(?im)^X-OAuth-Scopes:[ \t]*(.*?)[ \t]*\r?$')
    $scopes = @($header.Groups[1].Value -split ',' | ForEach-Object Trim)
    if (@($script:BoardTokenScopes | Where-Object { $_ -notin $scopes })) { return 'refused' }
    return 'temporary'
}

# Decision: the REST path of board -Number's items under the filter -Query, by the account
# type of its -Owner: a user's board has a path of its own.
function Get-BoardItemsPath {
    param([string]$OwnerType = '', [string]$Owner, [int]$Number, [string]$Query)
    $account = if ($OwnerType -eq 'User') { 'users' } else { 'orgs' }
    return "$account/$Owner/projectsV2/$Number/items?per_page=100&q=$([uri]::EscapeDataString($Query))"
}

# The account type of the board's owner (Get-OwnerType), read at most once per process.
function Get-BoardOwnerType {
    if ($null -eq $script:_BoardOwnerType) { $script:_BoardOwnerType = Get-OwnerType -Owner (Get-BoardSettings).ProjectOwner }
    return $script:_BoardOwnerType
}

# Ends the board calls of this process with the one warning, which names the secret to renew.
function Stop-BoardCalls {
    param([Parameter(Mandatory)][string]$Reason)
    $script:_BoardUnavailable = $true
    Write-Log "  ⚠️ $Reason — add or renew the Actions secret $BoardTokenSecret (SECURITY.md § Board token). The board is left alone for the rest of this run; the labels show the state." -Color Yellow
}

# Whether the board has no accepted sign-in in this process: already warned about, so what
# follows from it is not.
function Test-BoardUnavailable { return $script:_BoardUnavailable }

# Whether GitHub refuses the board token, asked with it as GH_TOKEN after a failed board
# call. The answer holds the account's details and is never logged.
function Test-BoardTokenRefused {
    $probe = gh api --include user 2>&1 | Out-String
    if ((Get-BoardTokenVerdict -Probe $probe) -ne 'refused') { return $false }
    Stop-BoardCalls -Reason 'GitHub refuses the board token (expired, revoked or without the needed scopes)'
    return $true
}

# Runs one `gh` board call, tried up to -BoardAttempts times (Invoke-GhRetry), and returns
# { Output; ExitCode; Unavailable }. It signs in as Get-BoardSignIn says and puts GH_TOKEN
# back, also after a throw. Unavailable: the board has no accepted sign-in, so the caller
# returns without a word. A failed board call never fails the run, so $LASTEXITCODE is left
# at 0. The block sees the locals here, so their names are its own.
function Invoke-BoardCall {
    param(
        [Parameter(Mandatory)][string]$BoardStep,
        [Parameter(Mandatory)][scriptblock]$BoardBlock,
        [int]$BoardAttempts = $script:GhRetryMaxAttempts
    )
    $boardResult = [pscustomobject]@{ Output = ''; ExitCode = 1; Unavailable = $true }
    if (Test-BoardUnavailable) { return $boardResult }

    $boardToken  = Get-SecretValue -Name $BoardTokenSecret
    $boardSignIn = Get-BoardSignIn -HasToken ([bool]$boardToken) -Runtime (Get-RuntimeName) `
        -OwnerType $(if ($boardToken) { '' } else { Get-BoardOwnerType })
    if ($boardSignIn -eq 'missing') {
        Stop-BoardCalls -Reason 'The board belongs to a user account and there is no board token'
        $global:LASTEXITCODE = 0
        return $boardResult
    }

    $boardSavedToken = $env:GH_TOKEN
    $boardRetry = @{ Description = $BoardStep; Block = $BoardBlock; MaxAttempts = $BoardAttempts }
    try {
        if ($boardSignIn -eq 'token') {
            $env:GH_TOKEN = $boardToken
            $boardRetry.StopWhen = { Test-BoardTokenRefused }
        }
        $boardResult.Output      = Invoke-GhRetry @boardRetry
        $boardResult.ExitCode    = $LASTEXITCODE
        $boardResult.Unavailable = Test-BoardUnavailable
        return $boardResult
    } finally {
        $env:GH_TOKEN = $boardSavedToken
        $global:LASTEXITCODE = 0
    }
}

# Sends one GraphQL request of the board as a board call and returns { Data; Output;
# Unavailable }: Data is the answer's data, $null when the call failed, its JSON is malformed
# or it carries errors, and Output is then the text gh printed, to be shown in the caller's
# warning. Only what is asked for needs a scope, so a query here selects ids and values and
# never an owner or a team: the board token has no read:org (#735).
function Invoke-BoardQuery {
    param(
        [Parameter(Mandatory)][string]$QueryStep,
        [Parameter(Mandatory)][string]$Query,
        [Parameter(Mandatory)][hashtable]$Variables,
        [int]$QueryAttempts = $script:GhRetryMaxAttempts
    )
    $queryFile = New-TemporaryFile
    try {
        @{ query = $Query; variables = $Variables } | ConvertTo-Json -Depth 4 -Compress |
            Set-Content -LiteralPath $queryFile.FullName -Encoding utf8NoBOM -NoNewline
        $call = Invoke-BoardCall -BoardStep $QueryStep -BoardAttempts $QueryAttempts -BoardBlock {
            gh api graphql --input $queryFile.FullName 2>&1 | Out-String
        }
    } finally {
        Remove-Item -LiteralPath $queryFile.FullName -ErrorAction SilentlyContinue
    }
    $answer = $null
    if ($call.ExitCode -eq 0) { try { $answer = $call.Output | ConvertFrom-Json } catch { $answer = $null } }
    return [pscustomobject]@{
        Data        = $(if ($answer -and -not $answer.PSObject.Properties['errors']) { $answer.data })
        Output      = "$($call.Output)".Trim()
        Unavailable = $call.Unavailable
    }
}

# The configured board's node id: KANBAN_PROJECT_ID as setup resolved it, with no call. Only
# when that is not set is the board looked up by its owner and number, once per process; a
# lookup that fails or finds no such board warns once, naming setup, and gives $null.
function Get-ProjectId {
    if ($script:_CachedProjectId) { return $script:_CachedProjectId }
    if ($script:_ProjectIdFailed) { return $null }

    if ($env:KANBAN_PROJECT_ID) {
        $script:_CachedProjectId = $env:KANBAN_PROJECT_ID
        return $script:_CachedProjectId
    }
    $owner = Get-ResolvedOwner
    if (-not $owner) { $script:_ProjectIdFailed = $true; return $null }
    $boardNumber = (Get-BoardSettings).ProjectNumber
    $call = Invoke-BoardCall -BoardStep 'gh project list' -BoardBlock {
        gh project list --owner $owner --limit 200 --format json --jq ".projects[] | select(.number == $boardNumber) | .id" 2>&1 | Out-String
    }
    if ($call.Unavailable) { return $null }
    $found = "$($call.Output)".Trim()
    if ($call.ExitCode -ne 0 -or -not $found) {
        $reason = if ($found) { $found } else { "$owner has no board number $boardNumber" }
        Write-Log "  ⚠️ KANBAN_PROJECT_ID is not set and the board could not be looked up — run: pwsh -NoProfile -File .github/orchestrator/setup.ps1 ($reason)" -Color Yellow
        $script:_ProjectIdFailed = $true
        return $null
    }
    $script:_CachedProjectId = $found
    return $script:_CachedProjectId
}

# The one read of an issue's card on the configured board (#650): GraphQL's
# issue.projectItems, archived cards left out (GitHub's default includes them), at most
# 100 — one page, about 1 point, whatever the board's size or the issue's age. REST cannot
# find one issue's card without its item id, so this read stays on GraphQL. It gives the
# issue's node id too, which adding its card needs (Add-IssueToBoard).
$script:BoardCardQuery = @'
query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    issue(number: $number) {
      id
      projectItems(first: 100, includeArchived: false) {
        nodes {
          id
          isArchived
          project { id }
          fieldValues(first: 50) {
            nodes {
              ... on ProjectV2ItemFieldSingleSelectValue { name field { ... on ProjectV2FieldCommon { id } } }
              ... on ProjectV2ItemFieldNumberValue { number field { ... on ProjectV2FieldCommon { id } } }
            }
          }
        }
      }
    }
  }
}
'@

# Decision: issue's card on the configured board among the projectItems -Nodes of one GraphQL
# answer. The one node that is not archived and whose project's id is the board's
# (-ProjectId) gives { onBoard = $true; id; status; estimate; priority }, each value read by
# the field ids of -Board (Get-BoardSettings; $null when unset); no such node gives
# { onBoard = $false } — the issue is not on the board.
function Select-BoardCard {
    param([object[]]$Nodes = @(), [Parameter(Mandatory)][object]$Board, [Parameter(Mandatory)][string]$ProjectId)
    $node = @($Nodes | Where-Object { $_ -and -not $_.isArchived -and $_.project.id -ceq $ProjectId }) | Select-Object -First 1
    if (-not $node) { return [pscustomobject]@{ onBoard = $false } }
    $values = @($node.fieldValues.nodes | Where-Object { $_ -and $_.field -and $_.field.id })
    $pick = { param($FieldId) if ($FieldId) { $values | Where-Object { $_.field.id -eq $FieldId } | Select-Object -First 1 } }
    $status   = & $pick $Board.StatusFieldId
    $estimate = & $pick $Board.EstimateFieldId
    $priority = & $pick $Board.PriorityFieldId
    return [pscustomobject]@{
        onBoard  = $true
        id       = $node.id
        status   = $(if ($status) { $status.name } else { $null })
        estimate = $(if ($estimate -and $null -ne $estimate.number) { [int]$estimate.number } else { $null })
        priority = $(if ($priority) { $priority.name } else { $null })
    }
}

# Issue -IssueNumber's card on the configured board, read once per process and cached by
# issue number: { onBoard = $true; id; status; estimate; priority }, { onBoard = $false }
# when it is not on the board (each as read holds the issue's node id, issueId), or $null when
# there is no board or the read failed — never "not on the board". A failed read warns and sets $script:_BoardReadFailed, so
# one outage does not retrigger the 3-attempt retry for every later issue of the process. A
# board without an accepted sign-in (Invoke-BoardCall) or without an id (Get-ProjectId) reads
# as $null too, with no warning here.
function Read-BoardCard {
    param([int]$IssueNumber)
    if ($script:_CachedCards.ContainsKey($IssueNumber)) { return $script:_CachedCards[$IssueNumber] }
    if ($script:_BoardReadFailed) { return $null }
    if (-not (Test-BoardConfigured)) { return $null }
    $projectId = Get-ProjectId
    if (-not $projectId) { return $null }

    $repoOwner, $repoName = "$KanbanRepo" -split '/', 2
    $read = Invoke-BoardQuery -QueryStep 'gh api graphql (board card)' -Query $script:BoardCardQuery `
        -Variables @{ owner = $repoOwner; name = $repoName; number = $IssueNumber }
    if ($read.Unavailable) { return $null }
    $issue = $read.Data.repository.issue
    if (-not $issue.id -or -not $issue.projectItems) {
        Write-Log "  ⚠️ Could not read the board card of issue #${IssueNumber} — skipping project-board ops this pass: $($read.Output)" -Color Yellow
        $script:_BoardReadFailed = $true
        return $null
    }
    $card = Select-BoardCard -Nodes @($issue.projectItems.nodes) -Board (Get-BoardSettings) -ProjectId $projectId
    $card | Add-Member -NotePropertyName issueId -NotePropertyValue $issue.id
    $script:_CachedCards[$IssueNumber] = $card
    return $card
}

# The closed issues of this repository whose card rests outside Shipped, over REST (its
# own limit, not GraphQL's): one paginated listing of the board's items filtered by q.
# Returns the items as REST gives them (archived ones and non-issues included — the
# caller filters them, Select-ClosedStrayNumber), or $null when the listing fails (warned)
# or the board has no accepted sign-in (Invoke-BoardCall).
function Get-ClosedStrayBoardItems {
    $board = Get-BoardSettings
    $owner = Get-ResolvedOwner
    if (-not $owner) { return $null }
    $q   = "repo:$KanbanRepo is:issue is:closed -status:$(Get-StateLane -Label 'agent:shipped')"
    $url = Get-BoardItemsPath -OwnerType (Get-BoardOwnerType) -Owner $owner -Number $board.ProjectNumber -Query $q
    $call = Invoke-BoardCall -BoardStep 'gh api projectsV2 items' -BoardBlock {
        gh api --paginate $url --jq '.[] | @json' 2>&1 | Out-String
    }
    if ($call.Unavailable) { return $null }
    if ($call.ExitCode -ne 0) {
        Write-Log "  ⚠️ Could not list the board's closed issues outside Shipped — skipping the board half this pass: $($call.Output.Trim())" -Color Yellow
        return $null
    }
    try {
        $items = @("$($call.Output)" -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json })
    } catch {
        Write-Log "  ⚠️ The board's item listing returned malformed JSON — skipping the board half this pass." -Color Yellow
        return $null
    }
    return , $items
}

# Decision: the issue numbers among the REST board -Items — an item whose card is
# archived (archived_at set) or that is not an issue (content_type) is dropped.
function Select-ClosedStrayNumber {
    param([object[]]$Items = @())
    return @($Items | Where-Object {
        $_ -and -not $_.archived_at -and "$($_.content_type)" -eq 'Issue' -and $_.content -and $_.content.number
    } | ForEach-Object { [int]$_.content.number })
}

function Get-ProjectStatus {
    param([int]$IssueNumber)
    $card = Read-BoardCard -IssueNumber $IssueNumber
    if (-not $card -or -not $card.onBoard) { return $null }
    return $card.status
}

function Get-ProjectItemId {
    param([int]$IssueNumber)
    $card = Read-BoardCard -IssueNumber $IssueNumber
    if (-not $card -or -not $card.onBoard) { return $null }
    return $card.id
}

# The board option id for one of the four lanes. Separate from $StateLabels on
# purpose: that table declares the state machine, which is fixed, while these ids
# are repository variables written by setup.ps1 and read from the environment.
# Resolving them here means a transition reads whatever is configured when it runs
# — holding them in the table instead froze the values at module-load time, which
# silently turned every lane move into a no-op for any caller that set them after
# the import (and any re-setup mid-session).
function Get-LaneOptionId {
    param([string]$LaneName)
    # The lane's variable comes from $LaneVariables (lib/Config.ps1); an unknown lane has none.
    if (-not $LaneName -or -not $LaneVariables.Contains($LaneName)) { return '' }
    return "$([Environment]::GetEnvironmentVariable($LaneVariables[$LaneName]))"
}

# Decision: the board already shows the item in lane -LaneName (its -Status).
function Test-LaneCurrent {
    param($Status, [string]$LaneName)
    return $Status -eq $LaneName
}

# Sets one field of a card to -Value, a ProjectV2FieldValue (@{ singleSelectOptionId } or
# @{ number }), and returns whether it was set; a failed edit warns with -Failure and GitHub's
# reason. `gh project item-edit` is not used: its answer always asks for the names of teams,
# which GitHub refuses a token without read:org (#735).
$script:BoardFieldMutation = @'
mutation($project: ID!, $item: ID!, $field: ID!, $value: ProjectV2FieldValue!) {
  updateProjectV2ItemFieldValue(input: { projectId: $project, itemId: $item, fieldId: $field, value: $value }) {
    projectV2Item { id }
  }
}
'@
function Set-BoardFieldValue {
    param(
        [Parameter(Mandatory)][string]$ProjectId, [Parameter(Mandatory)][string]$ItemId,
        [Parameter(Mandatory)][AllowEmptyString()][string]$FieldId,   # an unset one is GitHub's to refuse, never a throw
        [Parameter(Mandatory)][hashtable]$Value,
        [Parameter(Mandatory)][string]$Step, [Parameter(Mandatory)][string]$Failure,
        [int]$Attempts = $script:GhRetryMaxAttempts
    )
    $edit = Invoke-BoardQuery -QueryStep $Step -Query $script:BoardFieldMutation -QueryAttempts $Attempts `
        -Variables @{ project = $ProjectId; item = $ItemId; field = $FieldId; value = $Value }
    if ($edit.Unavailable) { return $false }
    if ($edit.Data.updateProjectV2ItemFieldValue.projectV2Item.id) { return $true }
    Write-Log "  ⚠️ ${Failure}: $($edit.Output)" -Color Yellow
    return $false
}

# Moves the issue's card to lane -LaneName and returns whether this call moved it: $false when
# the move was skipped, failed, or had nothing to do because the card is there already.
function Move-ToLane {
    param([int]$IssueNumber, [string]$OptionId, [string]$LaneName)
    if (-not (Test-BoardConfigured)) { return $false }
    if (-not $OptionId) {
        Write-Log "  Lane option ID not configured for '$LaneName' — skipping. Run: pwsh -NoProfile -File .github/orchestrator/setup.ps1" -Color Yellow
        return $false
    }
    $itemId    = Get-ProjectItemId -IssueNumber $IssueNumber
    if (-not $itemId -and (Add-IssueToBoard -IssueNumber $IssueNumber)) {
        $itemId = Get-ProjectItemId -IssueNumber $IssueNumber
    }
    $projectId = Get-ProjectId
    if (Test-BoardUnavailable) { return $false }
    if (-not $itemId -or -not $projectId) {
        Write-Log "  Could not resolve project item for issue #$IssueNumber — skipping lane move." -Color Yellow
        return $false
    }

    # Skip the GraphQL write when the lane is already correct — saves one edit
    # per Set-AgentState call in steady state, and avoids pointless mutations
    # during transient GraphQL outages.
    if (Test-LaneCurrent -Status (Get-ProjectStatus -IssueNumber $IssueNumber) -LaneName $LaneName) {
        Write-Log "  Issue #$IssueNumber already in lane $LaneName — skipping." -Color DarkGray
        return $false
    }

    if (Set-BoardFieldValue -ProjectId $projectId -ItemId $itemId -FieldId (Get-BoardSettings).StatusFieldId `
            -Value @{ singleSelectOptionId = $OptionId } -Step 'move the card to its lane' -Failure "Lane move failed for issue #$IssueNumber → $LaneName") {
        Write-Log "  Issue #$IssueNumber → $LaneName" -Color DarkGray
        # Reflect the new lane in the card cache so a subsequent same-pass call sees it.
        $cached = $script:_CachedCards[$IssueNumber]
        if ($cached -and $cached.onBoard) { $cached.status = $LaneName }
        return $true
    }
    return $false
}

# An issue opened in the GitHub UI or through the API (intake, plan's child issues)
# is not on the board: every lane move would skip it and refine could not set its
# estimate. Add it once, and record it in the card cache so the
# same pass sees it (with empty estimate/priority, which refine then fills in).
# It lands in Backlog — not started: being refined, or waiting on the owner — so it
# is never an item without a Status, which board views can hide.

# Decision: the card cache's entry for an issue just added to the board as -ItemId — the
# shape of Select-BoardCard's card, with no status, estimate or priority yet.
function New-BoardItem {
    param($ItemId)
    return [pscustomobject]@{
        onBoard  = $true
        id       = $ItemId
        status   = $null
        estimate = $null
        priority = $null
    }
}

# The card is added by ids alone — the board's and the issue's, from its card read — so a
# token needs no scope beyond the board's (#735). GitHub adds a card and sets its field in two
# calls, and answers the card that is there when the issue is already on the board.
$script:BoardAddMutation = @'
mutation($project: ID!, $content: ID!) {
  addProjectV2ItemById(input: { projectId: $project, contentId: $content }) { item { id } }
}
'@
function Add-IssueToBoard {
    param([int]$IssueNumber)
    $card = Read-BoardCard -IssueNumber $IssueNumber
    if ($card -and $card.onBoard) { return $true }
    # Board unreadable (not configured, or the card read failed) — never read as "not on
    # the board", so nothing is added.
    if (-not $card) { return $false }

    $add = Invoke-BoardQuery -QueryStep 'add the issue to the board' -Query $script:BoardAddMutation `
        -Variables @{ project = (Get-ProjectId); content = $card.issueId }
    if ($add.Unavailable) { return $false }
    $itemId = $add.Data.addProjectV2ItemById.item.id
    if (-not $itemId) {
        Write-Log "  ⚠️ Could not add issue #$IssueNumber to the project board: $($add.Output)" -Color Yellow
        return $false
    }
    $script:_CachedCards[$IssueNumber] = New-BoardItem -ItemId $itemId
    Write-Log "  Issue #$IssueNumber added to the project board." -Color DarkGray
    $null = Move-ToLane -IssueNumber $IssueNumber -OptionId (Get-LaneOptionId -LaneName 'Backlog') -LaneName 'Backlog'
    return $true
}

# ── Project field helpers ─────────────────────────────────────────────────────

function Get-ProjectFieldValues {
    param([int]$IssueNumber)
    $card = Read-BoardCard -IssueNumber $IssueNumber
    if (-not $card -or -not $card.onBoard) { return $null }
    return [pscustomobject]@{ estimate = $card.estimate; priority = $card.priority }
}

# Decision: -Priority as it is written on -Scale (case aside); $null for any value off it
# (an old P0 included).
function Get-PriorityScaleValue {
    param([string]$Priority, [string[]]$Scale = @())
    return $Scale | Where-Object { $_ -ieq $Priority } | Select-Object -First 1
}

# The board option id of a priority on $PriorityScale (Get-PriorityScaleValue); $null for
# any other value, so nothing off the scale is ever set.
function Get-PriorityOptionId {
    param([string]$Priority)
    $value = Get-PriorityScaleValue -Priority $Priority -Scale (Get-PriorityScale)
    if (-not $value) { return $null }
    $id = [System.Environment]::GetEnvironmentVariable("KANBAN_PRIORITY_OPT_$value")
    if ($id) { return $id }
    return $null
}

# Decision: -Estimate is a value on -Scale (the estimate table's points).
function Test-EstimateOnScale {
    param([int]$Estimate, [int[]]$Scale = @())
    return $Estimate -in $Scale
}

function Set-ProjectEstimate {
    param([int]$IssueNumber, [int]$Estimate)
    if (-not (Test-BoardConfigured)) { return }
    if (-not (Test-EstimateOnScale -Estimate $Estimate -Scale (Get-EstimateScale))) {
        Write-Log "  ⚠️ Estimate $Estimate is not on the scale ($($EstimateScale -join ', ')) — not set." -Color Yellow
        return
    }
    $fieldId = (Get-BoardSettings).EstimateFieldId
    if (-not $fieldId) {
        Write-Log "  ⚠️ KANBAN_ESTIMATE_FIELD_ID not configured — run: pwsh -NoProfile -File .github/orchestrator/setup.ps1" -Color Yellow
        return
    }
    $itemId    = Get-ProjectItemId -IssueNumber $IssueNumber
    $projectId = Get-ProjectId
    if (-not $itemId -or -not $projectId) { return }
    if (Set-BoardFieldValue -ProjectId $projectId -ItemId $itemId -FieldId $fieldId -Value @{ number = $Estimate } `
            -Step 'set the Estimate field' -Failure 'Could not set Estimate field' -Attempts 1) {
        Write-Log "  Project field Estimate = $Estimate" -Color DarkGray
    }
}

function Set-ProjectPriority {
    param([int]$IssueNumber, [string]$Priority)
    if (-not (Test-BoardConfigured)) { return }
    $fieldId = (Get-BoardSettings).PriorityFieldId
    if (-not $fieldId) {
        Write-Log "  ⚠️ KANBAN_PRIORITY_FIELD_ID not configured — run: pwsh -NoProfile -File .github/orchestrator/setup.ps1" -Color Yellow
        return
    }
    $optionId = Get-PriorityOptionId -Priority $Priority
    if (-not $optionId) {
        Write-Log "  ⚠️ No option ID for priority '$Priority' — check project options and run: pwsh -NoProfile -File .github/orchestrator/setup.ps1" -Color Yellow
        return
    }
    $itemId    = Get-ProjectItemId -IssueNumber $IssueNumber
    $projectId = Get-ProjectId
    if (-not $itemId -or -not $projectId) { return }
    if (Set-BoardFieldValue -ProjectId $projectId -ItemId $itemId -FieldId $fieldId -Value @{ singleSelectOptionId = $optionId } `
            -Step 'set the Priority field' -Failure 'Could not set Priority field' -Attempts 1) {
        Write-Log "  Project field Priority = $Priority" -Color DarkGray
    }
}

# ── Code owners (written once by setup.ps1, #393) ────────────────────────────
# A project's .github/CODEOWNERS is written from GovernancePaths — the one list of
# governance paths — and never kept as a second hand-written list. Each entry is
# owned by the GitHub login of whoever runs setup. A GovernancePaths entry ending in
# `/*` is written as its folder: in CODEOWNERS `dir/*` covers only the files directly
# in dir, `dir/` covers everything below it. Setup never touches an existing file — the
# project owns it once it exists — except with -Force, which Initialize-Project uses
# to replace the template's own file in a copy it claims. The template update only appends
# to it: a line for each protected path without an owner (Get-MissingCodeOwnersLines, #692).
# Write-CodeOwners returns the path written, or $null when it wrote nothing. The writer
# (Format-CodeOwnersLines), the coverage decision (Get-UncoveredGovernancePaths — read by
# protect.ps1 and .github/checks/check-codeowners.ps1, #615) and the update's lines share the
# one rule that turns an entry into its pattern (ConvertTo-CodeOwnersPattern): branch
# protection requires a code owner's review on exactly the paths this file owns.

# Decision: the CODEOWNERS pattern of one GovernancePaths entry — `dir/*` becomes `dir/`.
function ConvertTo-CodeOwnersPattern {
    param([Parameter(Mandatory)][string]$Entry)
    if ($Entry.EndsWith('/*')) { return $Entry.Substring(0, $Entry.Length - 1) }
    return $Entry
}

# Decision: the lines of a project's .github/CODEOWNERS — each of -Paths (GovernancePaths)
# owned by -Login, a `dir/*` entry written as `dir/`.
function Format-CodeOwnersLines {
    param([string[]]$Paths = @(), [Parameter(Mandatory)][string]$Login)
    $lines = @(
        '# Written by .github/orchestrator/setup.ps1 from GovernancePaths in .github/orchestrator/lib/Config.ps1.'
        '# Edit freely — setup never overwrites this file once the project is its own.'
    )
    foreach ($entry in $Paths) {
        $lines += "$(ConvertTo-CodeOwnersPattern -Entry $entry) @$Login"
    }
    return $lines
}

# Decision: the lines of -Text (a CODEOWNERS file's text) as { Pattern; Owners }, in file
# order. Comment lines and text after ` #` are not read, `\ ` is a space inside a pattern, and
# a line GitHub does not support (a pattern with `!` in front, `[ ]` or `\#`) is skipped.
function ConvertFrom-CodeOwnersText {
    param([string]$Text = '')
    foreach ($line in @($Text -split '\r?\n')) {
        $body = ($line -replace '(^|\s)#.*$', '').Trim()
        if (-not $body) { continue }
        $tokens = @($body -split '(?<!\\)\s+')
        if ($tokens[0] -match '^!|[\[\]]|\\#') { continue }
        [pscustomobject]@{ Pattern = $tokens[0]; Owners = @($tokens | Select-Object -Skip 1) }
    }
}

# Decision: the owners -Text (a CODEOWNERS file's text) gives -Entry, none when it has no
# owner. As GitHub reads the file, the last line whose pattern covers the entry decides it,
# also when that line names no owner. A line covers an entry when its pattern, a leading `/`
# dropped, is the entry's pattern, a folder (`dir/`) above it, or the catch-all `*` / `**`.
function Get-LastMatchOwners {
    param([string]$Text = '', [Parameter(Mandatory)][string]$Entry)
    $want = ConvertTo-CodeOwnersPattern -Entry $Entry
    $owners = @()
    foreach ($line in @(ConvertFrom-CodeOwnersText -Text $Text)) {
        $p = $line.Pattern.TrimStart('/')
        if ($p -in @('*', '**') -or $p -eq $want -or ($p.EndsWith('/') -and $want.StartsWith($p))) { $owners = $line.Owners }
    }
    return $owners
}

# Decision: the regular expression of one CODEOWNERS pattern, by GitHub's rules (gitignore's,
# case-sensitive). A `/` in front or inside anchors it to the root; without one it matches at
# any depth. `dir/` covers everything below the folder and `dir/*` its direct children only;
# any other pattern covers the path it names and, when that is a folder, everything below it.
function ConvertTo-CodeOwnersRegex {
    param([Parameter(Mandatory)][string]$Pattern)
    $body = $Pattern.Trim('/')
    if (-not $body) { return '(?!)' }   # `/` alone matches nothing
    $start = if ($Pattern.TrimEnd('/').Contains('/')) { '^' } else { '^(?:.*/)?' }
    $end   = if ($Pattern.EndsWith('/')) { '/.+$' } elseif (($body -split '/')[-1] -eq '*') { '$' } else { '(?:/.*)?$' }
    $middle = [regex]::Replace($body, '^\*\*/|/\*\*/|/\*\*$|\*\*|\*|\?|\\.|[^*?\\/]+|.', {
        param($token)
        switch -CaseSensitive ($token.Value) {
            '**/'   { '(?:.*/)?' }
            '/**/'  { '/(?:.*/)?' }
            '/**'   { '/.+' }
            '**'    { '.*' }
            '*'     { '[^/]*' }
            '?'     { '[^/]' }
            default { [regex]::Escape(($_ -replace '^\\(.)', '$1')) }
        }
    })
    return "$start$middle$end"
}

# Decision: the owners -Text (a CODEOWNERS file's text) gives the changed file -Path, none
# when it has none. As in Get-LastMatchOwners the last matching line decides, also when it
# names no owner; here each pattern is matched as GitHub matches a real path.
function Get-PathOwners {
    param([string]$Text = '', [Parameter(Mandatory)][string]$Path)
    $owners = @()
    foreach ($line in @(ConvertFrom-CodeOwnersText -Text $Text)) {
        if ($Path -cmatch (ConvertTo-CodeOwnersRegex -Pattern $line.Pattern)) { $owners = $line.Owners }
    }
    return $owners
}

# Decision: the entries of -Paths (default GovernancePaths) that -Text (a CODEOWNERS file's
# text; empty or $null when there is none) leaves without a code owner. Coverage, not exact
# text: a project may add its own lines (Get-LastMatchOwners).
function Get-UncoveredGovernancePaths {
    param([string]$Text = '', [string[]]$Paths = @($OrchestratorConfig.GovernancePaths))
    foreach ($entry in $Paths) {
        if (@(Get-LastMatchOwners -Text $Text -Entry $entry).Count -eq 0) { $entry }
    }
}

# Decision: the lines to append to -Text (a CODEOWNERS file's text) for its -Uncovered
# entries (Get-UncoveredGovernancePaths), each owned by every owner the file gives for
# itself; none when it gives none.
function Get-MissingCodeOwnersLines {
    param([string]$Text = '', [string[]]$Uncovered = @())
    $owners = @(Get-LastMatchOwners -Text $Text -Entry '.github/CODEOWNERS')
    if ($owners.Count -eq 0) { return }
    foreach ($entry in $Uncovered) { "$(ConvertTo-CodeOwnersPattern -Entry $entry) $($owners -join ' ')" }
}

# Your gh login over REST, '' when it cannot be read.
function Read-GhLogin {
    $login = "$(gh api user --jq '.login' 2>$null)".Trim()
    if ($LASTEXITCODE -ne 0) { return '' }
    return $login
}

# -Login: the owner to write, when the caller has read it already; else your gh login.
function Write-CodeOwners {
    param([string]$Root = $_Root, [switch]$Force, [string]$Login = '')
    $path = Join-Path $Root '.github/CODEOWNERS'
    if (-not $Force -and (Test-Path -LiteralPath $path)) {
        Write-Log "  .github/CODEOWNERS exists — left as it is." -Color DarkGray
        return $null
    }
    if (-not $Login) { $Login = Read-GhLogin }
    if (-not $Login) {
        Write-Log "  ⚠️ Could not read your GitHub login (gh api user) — .github/CODEOWNERS not written. Re-run: pwsh -NoProfile -File .github/orchestrator/setup.ps1" -Color Yellow
        return $null
    }
    $lines = Format-CodeOwnersLines -Paths @($OrchestratorConfig.GovernancePaths) -Login $Login
    $null = New-Item -ItemType Directory -Force -Path (Split-Path $path)
    Set-Content -LiteralPath $path -Value $lines -Encoding utf8NoBOM
    Write-Log "  ✅ Wrote .github/CODEOWNERS ($(@($OrchestratorConfig.GovernancePaths).Count) paths, owner @$Login)" -Color Green
    return $path
}

# ── The project's own files (once, by setup.ps1, #472) ───────────────────────
# A project is a repository created from the template on GitHub. Setup makes the copy
# the project's own, with the name and description read from the repository over REST
# (never `gh repo view`), so it asks nothing. It writes only while the copy is still
# the template's: GitHub sets template_repository on a repository created from a
# template (the template itself has none), and the project name in pyproject.toml
# still equals the template's name until the first claim (and the licence line does
# not yet name the project, for a project that keeps the template's name). Then, in one pass, it
# puts the files of the template's newest release into the copy (#690: GitHub copied the
# template's main, which may hold unreleased work) and writes on top the code owners, the
# first template record (.github/template-record.json, #639), the project's README, the
# lock file's root package, the licence line, and the name, description and starting
# version in pyproject.toml. Without a release to take, the copy of main stays as it is.
# Every read comes before the first write: when one fails, nothing is written, the read is
# named, and a later run claims it all. Once claimed, a second run writes nothing — so a
# project set up before #639 gets no record here. Returns $true when it claimed the copy.
#
# Every rewrite below is a decision on the file's text: literal replacements (a `$` in the
# text is not a substitution) and patterns that stop before the line ending, so a CRLF
# checkout is written the same way.

# Decision: the repository (its REST fields) was created from a template.
function Test-TemplateCopy {
    param($Repo)
    return [bool]$Repo.template_repository
}

# Decision: whether the copy is still the template's — 'claim' — or 'already-own': the
# name in -Pyproject is no longer -Template's, or the -Licence line already names -Name.
# A project that keeps the template's name still matches the name marker after its claim;
# its licence line then already names it, which the template's line (a person) never does.
function Get-ProjectClaim {
    param([string]$Pyproject = '', [string]$Licence = '', [string]$Template, [string]$Name)
    $claimed = $Licence -match ('(?m)^Copyright \(c\) \d+ ' + [regex]::Escape($Name) + ' contributors\r?$')
    $current = [regex]::Match($Pyproject, '(?m)^name = "([^"]*)"', 'IgnoreCase')
    if (-not $current.Success -or $current.Groups[1].Value -ne $Template -or $claimed) { return 'already-own' }
    return 'claim'
}

# Whether the copy at -Root is still the template's, by that one decision on its files; a
# missing file reads as empty. Setup claims by it, and start.ps1 stops by it when setup
# claimed nothing (#699).
function Test-UnclaimedProject {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Template, [Parameter(Mandatory)][string]$Name)
    $pyproject, $licence = foreach ($file in 'pyproject.toml', 'LICENSE') {
        $path = Join-Path $Root $file
        if (Test-Path -LiteralPath $path) { [IO.File]::ReadAllText($path) } else { '' }
    }
    return (Get-ProjectClaim -Pyproject $pyproject -Licence $licence -Template $Template -Name $Name) -eq 'claim'
}

# Decision: the project's description — the repository's, or a placeholder when it has none.
function Get-ProjectDescription {
    param($Repo)
    $description = "$($Repo.description)".Trim()
    return $(if ($description) { $description } else { 'Add your description here' })
}

# Decision: the text with the first match of -Pattern replaced by -Text literally.
function Update-FirstMatch {
    param([string]$Value, [string]$Pattern, [string]$Text)
    return ([regex]$Pattern).Replace($Value, [Text.RegularExpressions.MatchEvaluator] { param($m) $Text }, 1)
}

# Decision: pyproject.toml with the project's -Name, -Version and -Description (TOML-escaped).
function Update-PyprojectText {
    param([string]$Text, [string]$Name, [string]$Version, [string]$Description)
    $tomlDescription = $Description.Replace('\', '\\').Replace('"', '\"')
    $Text = Update-FirstMatch -Value $Text -Pattern '(?m)^name = "[^"\r\n]*"' -Text "name = `"$Name`""
    $Text = Update-FirstMatch -Value $Text -Pattern '(?m)^version = "[^"\r\n]*"' -Text "version = `"$Version`""
    return Update-FirstMatch -Value $Text -Pattern '(?m)^description = "(?:[^"\\\r\n]|\\.)*"' -Text "description = `"$tomlDescription`""
}

# Decision: uv.lock with its root package renamed from -Template to -Name and set to
# -Version; every other package is left alone. uv writes the root package under its
# normalised name (PEP 503).
function Update-LockText {
    param([string]$Text, [string]$Template, [string]$Name, [string]$Version)
    $normal = { param($n) ($n.ToLowerInvariant() -replace '[-_.]+', '-') }
    $rootPackage = '(?m)^name = "' + [regex]::Escape((& $normal $Template)) + '"(\r?\n)version = "[^"]*"(?=\r?\nsource = \{ editable = "\." \})'
    return [regex]::Replace($Text, $rootPackage, "name = `"$(& $normal $Name)`"`${1}version = `"$Version`"")
}

# Decision: the licence with its copyright line naming -Name's contributors in -Year; $null
# when there is no licence text to rewrite.
function Update-LicenceText {
    param([string]$Text, [string]$Name, [int]$Year)
    if (-not $Text) { return $null }
    return Update-FirstMatch -Value $Text -Pattern '(?m)^Copyright \(c\) [^\r\n]*' -Text "Copyright (c) $Year $Name contributors"
}

# git in the project at -Root, its paths printed as they are; returns its output lines and
# throws git's own message when it fails. It never prompts: a sign-in git has no answer for
# fails the call.
function Invoke-ProjectGit {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string[]]$GitArgs)
    $prompt = $env:GIT_TERMINAL_PROMPT
    $env:GIT_TERMINAL_PROMPT = '0'
    try {
        $out = @(& git -C $Root -c core.quotePath=false @GitArgs 2>&1)
        if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') failed: $($out -join ' ')" }
        return @($out | Where-Object { $_ -is [string] })
    } finally { $env:GIT_TERMINAL_PROMPT = $prompt }
}

# The template version to take, the one read of it for the template-update Command and
# setup's claim (#690): the releases of -Template (<owner>/<name>, every page) and the push
# runs of its CI workflow on -Branch, asked per commit tried, over REST. The caller's own
# git gives -TagLines (`git ls-remote --tags`) and -BranchCommits (`git rev-list`). Returns
# the answer of Select-TemplateVersion; a read that fails throws (Invoke-GhRead) and is
# never "no release".
function Read-TemplateVersion {
    param([Parameter(Mandatory)][string]$Template, [Parameter(Mandatory)][string]$Branch, [string[]]$TagLines = @(),
        [string[]]$BranchCommits = @(), [AllowEmptyString()][string]$Version = '')
    # One JSON object a line: each page is an array of its own.
    $listed = Invoke-GhRead -Step "read the releases of $Template" -Block {
        gh api --paginate "repos/$Template/releases?per_page=100" --jq '.[] | {tag_name, draft, prerelease, html_url} | @json' 2>&1
    }
    $releases = @($listed | Where-Object { $_ -is [string] -and $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json })
    $runs = "repos/$Template/actions/workflows/$((Get-OrchestratorContext).TemplateCiWorkflow)/runs" +
        "?branch=$([uri]::EscapeDataString($Branch))&event=push&head_sha="
    $passed = {
        param([string]$Sha)
        $answer = Invoke-GhRead -Step "read the CI runs of $Template at $Sha" -Block { gh api "$runs$Sha" 2>&1 }
        $found = @((@($answer | Where-Object { $_ -is [string] }) -join "`n" | ConvertFrom-Json).workflow_runs)
        return [bool]@($found | Where-Object { $_ -and "$($_.head_sha)" -eq $Sha -and "$($_.conclusion)" -eq 'success' }).Count
    }
    $versions = @(Select-ReleasedVersions -Releases $releases -Tags @(ConvertFrom-TagLines -Lines $TagLines))
    return Select-TemplateVersion -Versions $versions -BranchCommits $BranchCommits -Passed $passed -Version $Version
}

# Decision: the files the claim removes from the copy — each of -CopyFiles that the release
# (-ReleaseFiles) does not hold and whose path is in the history of the template's default
# branch (-TemplateHistory): it came from the template's unreleased main. A file the
# template never had is the person's own and is kept.
function Select-UnreleasedFiles {
    param([string[]]$CopyFiles = @(), [string[]]$ReleaseFiles = @(), [string[]]$TemplateHistory = @())
    $release = [System.Collections.Generic.HashSet[string]]::new([string[]]@($ReleaseFiles | Where-Object { $_ }))
    $history = [System.Collections.Generic.HashSet[string]]::new([string[]]@($TemplateHistory | Where-Object { $_ }))
    return @($CopyFiles | Where-Object { $_ -and -not $release.Contains($_) -and $history.Contains($_) })
}

# Decision: the files whose uncommitted work the release's files would overwrite for good —
# those that differ from both the copy's commit (-FromCommit) and the release
# (-FromRelease). What a claim that stopped half way wrote equals the release, so it never
# stops the next run; the files a claim writes anew each time are not counted.
function Select-UnsavedFiles {
    param([string[]]$FromCommit = @(), [string[]]$FromRelease = @())
    $written = @('README.md', 'LICENSE', 'uv.lock', '.github/CODEOWNERS', $MergeModeFile)
    return @($FromCommit | Where-Object { $_ -and $_ -cin $FromRelease -and $_ -cnotin $written })
}

# Decision: the files git does not track (-Untracked, ignored ones included) that taking the
# release would overwrite or delete — each one at a path of the release (-Release: path → blob
# id) whose own blob id (-Blobs, path → id) is another or unknown, each one where the release
# needs a folder, and each one under a path the release holds as a file. A path ending in `/` is
# a repository of its own inside the project. No file is exempt: what a claim that stopped half
# way wrote is in git's index, so an untracked file is the person's own. -Comparer is the
# letter-case rule for paths; -Release and -Blobs are keyed by the same rule.
function Select-UntrackedLosses {
    param([string[]]$Untracked = @(), [Parameter(Mandatory)][hashtable]$Release, [Parameter(Mandatory)][hashtable]$Blobs,
        [Parameter(Mandatory)][StringComparer]$Comparer)
    $parents = { param([string]$Path) for ($at = $Path.LastIndexOf('/'); $at -gt 0; $at = $Path.LastIndexOf('/', $at - 1)) { $Path.Substring(0, $at) } }
    $folders = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Release.Keys | ForEach-Object { & $parents $_ }), $Comparer)
    return @($Untracked | Where-Object { $_ } | Where-Object {
        $path = $_.TrimEnd('/')
        $folders.Contains($path) -or
            ($Release.Contains($path) -and (-not $Blobs[$path] -or $Blobs[$path] -cne $Release[$path])) -or
            @(& $parents $path | Where-Object { $Release.Contains($_) }).Count -gt 0
    })
}

# The files Select-UntrackedLosses names for the project at -Root and the release's files
# (-Release). Git computes the blob ids, so a CRLF checkout compares as git compares it; a link,
# and a name git prints in quotes, gets none. Paths ignore letter case when git's
# core.ignorecase is true for this repository: such a file system holds both spellings as one.
function Read-UntrackedLosses {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][hashtable]$Release)
    $ignoreCase = "$(Invoke-ProjectGit $Root @('config', '--type=bool', '--default', 'false', '--get', 'core.ignorecase'))" -eq 'true'
    $comparer = if ($ignoreCase) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
    $paths = [hashtable]::new($comparer)
    foreach ($path in $Release.Keys) { $paths[$path] = $Release[$path] }
    $untracked = @(Invoke-ProjectGit $Root @('ls-files', '--others'))
    $files = @($untracked | Where-Object { $paths.Contains($_) } | Where-Object {
        $item = Get-Item -LiteralPath (Join-Path $Root $_) -Force -ErrorAction Ignore
        $item -is [IO.FileInfo] -and -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)
    })
    $blobs = [hashtable]::new($comparer)
    if ($files.Count -gt 0) {
        $ids = @(Invoke-ProjectGit $Root (@('hash-object', '--') + $files))
        # Two spellings of one key with other contents (a case-sensitive disk): unknown, so neither hides the other.
        for ($i = 0; $i -lt $files.Count; $i++) {
            $blobs[$files[$i]] = if ($blobs.Contains($files[$i]) -and $blobs[$files[$i]] -cne $ids[$i]) { '' } else { $ids[$i] }
        }
    }
    return @(Select-UntrackedLosses -Untracked $untracked -Release $paths -Blobs $blobs -Comparer $comparer)
}

# What the claim starts from, read before it writes anything: { Sha; Record; Remove } — the
# commit of the template's newest release ('' when it has none to take), the first template
# record, and the copy's files to remove. The template's default branch is fetched, and its
# tags listed but never stored, on the clone's own git sign-in: a project may start from a
# private template. Throws, naming the read, when one fails.
function Read-ClaimSource {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)]$Repo)
    $from = $Repo.template_repository
    $ref  = "refs/remotes/template/$($from.default_branch)"
    $null = Invoke-ProjectGit $Root @('fetch', '--quiet', '--no-tags', "$($from.clone_url)", "+refs/heads/$($from.default_branch):$ref")
    $taken = Read-TemplateVersion -Template "$($from.full_name)" -Branch "$($from.default_branch)" `
        -TagLines @(Invoke-ProjectGit $Root @('ls-remote', '--tags', "$($from.clone_url)")) `
        -BranchCommits @(Invoke-ProjectGit $Root @('rev-list', $ref))
    $sha    = "$($taken.Sha)"
    $record = Read-SetupTemplateRecord -Root $Root -Repo $Repo -ReleaseSha $sha
    if (-not $sha) { return [pscustomobject]@{ Sha = ''; Record = $record; Remove = @() } }

    $changed = @('diff', '--name-only', '--no-renames', '--diff-filter=d')
    $unsaved = @(Select-UnsavedFiles -FromCommit @(Invoke-ProjectGit $Root ($changed + 'HEAD')) -FromRelease @(Invoke-ProjectGit $Root ($changed + $sha)))
    if ($unsaved.Count -gt 0) { throw "Uncommitted changes would be lost, commit or undo them first: $($unsaved -join ', ')" }
    # Path → blob id, every path by exact case (the untracked check applies git's letter-case
    # rule itself); a link or submodule keeps no id, so no file equals it.
    $release = [hashtable]::new([StringComparer]::Ordinal)
    foreach ($line in @(Invoke-ProjectGit $Root @('ls-tree', '-r', $sha))) {
        if ($line -match '^(\d+) \w+ ([0-9a-f]+)\t(.+)$') { $release[$Matches[3]] = $(if ($Matches[1].StartsWith('100')) { $Matches[2] } else { '' }) }
    }
    $lost = @(Read-UntrackedLosses -Root $Root -Release $release)
    if ($lost.Count -gt 0) { throw "Files git does not track would be lost, move or delete them first: $($lost -join ', ')" }
    $remove = @(Select-UnreleasedFiles -CopyFiles @(Invoke-ProjectGit $Root @('ls-files')) `
        -ReleaseFiles @($release.Keys) `
        -TemplateHistory @(Invoke-ProjectGit $Root @('log', '-m', '--no-renames', '--format=', '--name-only', $ref)))
    return [pscustomobject]@{ Sha = $sha; Record = $record; Remove = $remove }
}

function Initialize-Project {
    param([Parameter(Mandatory)][string]$Root)
    $slug = (Get-OrchestratorContext).Repo
    $json = gh api "repos/$slug" 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Log "  ⚠️ Could not read repos/$slug — no project file written: $($json.Trim())" -Color Yellow
        return $false
    }
    $repo = $json | ConvertFrom-Json
    if (-not (Test-TemplateCopy -Repo $repo)) {
        Write-Log "  $slug was not created from a template — no project file written." -Color DarkGray
        return $false
    }
    $pyprojectPath = Join-Path $Root 'pyproject.toml'
    $licencePath   = Join-Path $Root 'LICENSE'
    $lockPath      = Join-Path $Root 'uv.lock'
    $read = { param($Path) if (Test-Path -LiteralPath $Path) { [IO.File]::ReadAllText($Path) } else { '' } }
    $template = $repo.template_repository.name
    $name = $repo.name
    if (-not (Test-UnclaimedProject -Root $Root -Template $template -Name $name)) {
        Write-Log "  The project is already its own — no project file written." -Color DarkGray
        return $false
    }

    # Every read before the first write: when one fails nothing is claimed, so a re-run does it all.
    try {
        $login = Read-GhLogin
        if (-not $login) { throw 'Could not read your GitHub login (gh api user)' }
        $source = Read-ClaimSource -Root $Root -Repo $repo
    } catch {
        Write-Log "  ⚠️ Nothing claimed, no project file written: $($_.Exception.Message)`n  Re-run: pwsh -NoProfile -File .github/orchestrator/setup.ps1" -Color Yellow
        $global:LASTEXITCODE = 0
        return $false
    }

    if ($source.Sha) {
        if ($source.Remove.Count -gt 0) {
            Write-Log "  Removing the template's files that are not in its release: $($source.Remove -join ', ')" -Color Yellow
            $null = Invoke-ProjectGit $Root (@('--literal-pathspecs', 'rm', '--quiet', '--') + $source.Remove)
        }
        $null = Invoke-ProjectGit $Root @('checkout', '--quiet', $source.Sha, '--', '.')
    } else {
        Write-Log "  $name starts from the template's default branch ($($repo.template_repository.default_branch)): the template has no release to take." -Color Yellow
    }

    # The project's own texts on top of the template's files; LICENSE and pyproject.toml,
    # which mark the copy as claimed (Get-ProjectClaim), last.
    $null = Write-CodeOwners -Root $Root -Force -Login $login
    Write-SetupTemplateRecord -Root $Root -Record $source.Record
    $description = Get-ProjectDescription -Repo $repo
    $version     = $OrchestratorConfig.ProjectStartVersion
    Set-ProjectFile -Path (Join-Path $Root 'README.md') -Content (Get-ProjectReadme -Name $name -Description $description)
    if (Test-Path -LiteralPath $lockPath) {
        Set-ProjectFile -Path $lockPath -Content (Update-LockText -Text (& $read $lockPath) -Template $template -Name $name -Version $version)
    }
    $modePath = Join-Path $Root $MergeModeFile
    Set-ProjectFile -Path $modePath -Content (Reset-MergeModeText -Text (& $read $modePath))
    $newLicence = Update-LicenceText -Text (& $read $licencePath) -Name $name -Year (Get-Date).Year
    if ($null -ne $newLicence) { Set-ProjectFile -Path $licencePath -Content $newLicence }
    Set-ProjectFile -Path $pyprojectPath -Content (Update-PyprojectText -Text (& $read $pyprojectPath) -Name $name -Version $version -Description $description)
    Write-Log "  ✅ $name is its own: pyproject.toml, uv.lock, LICENSE, README.md, .github/CODEOWNERS, $MergeModeFile and $TemplateRecordPath written" -Color Green
    return $true
}

# The claim's first template record (#639), read but not written: the commit of the release
# taken (-ReleaseSha), or without one the template default branch's head, read in one REST
# call — with the blob id of every file under the template-owned paths. Those paths are the
# ones that tree's own template-update Command lists — read as data, never run: the
# release's, or without one the copy's committed tree, which is the template's as GitHub
# copied it. The shape is TemplateRecord.ps1's (ConvertTo-TemplateRecord). Throws, naming
# the read, when one fails.
function Read-SetupTemplateRecord {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)]$Repo, [AllowEmptyString()][string]$ReleaseSha = '')
    $template = "$($Repo.template_repository.full_name)"
    $branch   = "$($Repo.template_repository.default_branch)"
    $commit   = $ReleaseSha
    $tree     = $ReleaseSha
    if (-not $ReleaseSha) {
        $tree   = 'HEAD'
        $commit = "$(Invoke-GhRead -Step "read the head of $template's $branch" -Block { gh api "repos/$template/commits/$branch" --jq '.sha' 2>&1 })".Trim()
        if ($commit -notmatch '^[0-9a-f]{40}$') { throw "Could not read the head of $template's ${branch}: GitHub answered '$commit'" }
    }
    $source = @(Invoke-ProjectGit $Root @('show', "${tree}:.github/orchestrator/update.ps1"))
    $owned  = @(Read-TemplateOwnedPaths -Text ($source -join "`n") -Ref $tree)
    $lines  = @(Invoke-ProjectGit $Root (@('ls-tree', '-r', $tree, '--') + $owned))
    return ConvertTo-TemplateRecord -Template $template -Commit $commit -TreeLines $lines
}

# Writes the template record -Record into the project at -Root, in the record's one text
# form (Format-TemplateRecordText).
function Write-SetupTemplateRecord {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][System.Collections.IDictionary]$Record)
    $path = Join-Path $Root $TemplateRecordPath
    $null = New-Item -ItemType Directory -Force -Path (Split-Path $path)
    Set-Content -LiteralPath $path -Value (Format-TemplateRecordText -Record $Record) -Encoding utf8NoBOM -NoNewline
    Write-Log "  ✅ Wrote $TemplateRecordPath ($($Record.template) at $($Record.commit.Substring(0, 7)), $($Record.files.Count) files)" -Color Green
}

function Set-ProjectFile {
    param([string]$Path, [string]$Content)
    [IO.File]::WriteAllText($Path, $Content, [Text.UTF8Encoding]::new($false))
}

# Decision: the project's README, the one copy of its text. The template's own README is the
# template's front door; a project gets this one in its place when setup claims it.
function Get-ProjectReadme {
    param([string]$Name, [string]$Description)
    return @"
# $Name

## Purpose

$Description

## Run it

Install the dependencies, run every test, then start the server:

``````bash
uv sync
pwsh -NoProfile -File .github/orchestrator/test.ps1
uv run python -m src.main
``````

With the server running, open ``http://localhost:8000`` (the project page) and
``curl http://localhost:8000/healthz`` (``ok``).

## How it works

| Path | Holds |
|---|---|
| ``src/`` | Application code: ``src/main.py`` (the server), ``src/config.py`` (the typed settings and their defaults; secrets come from ``.env``), ``src/utils/`` (generic ``m_*.py`` modules) |
| [``tests/README.md``](tests/README.md) | The map of what is tested where and how |
| [``docs/adr/``](docs/adr/ADR-000-template-architecture-decision.md) | This project's Architecture Decision Records — ADR-000 is the blank form; add ADR-001 onwards |
| [``CONTEXT.md``](CONTEXT.md) | This project's own glossary, Module Map and constraints — what the project *is* |
| [``TEMPLATE.md``](TEMPLATE.md) | The template's map of itself — the Module Map of the orchestrator's files and the constraints every project inherits; renewed by every template update |
| [``AGENTS.md``](AGENTS.md) | Standing instructions and skill index for AI agents |
| [``.agents/skills/README.md``](.agents/skills/README.md) | What a skill is and how one is loaded |

Issues become merged pull requests through the agentic orchestrator. How to set it up, run
it and take a newer template is in [the orchestrator guide](.github/orchestrator/README.md).

## Status

Just set up: replace ``HelloHandler`` in ``src/main.py`` with the first feature.

"@
}

# ── Starting a project from the template (start.ps1, #481) ───────────────────
# Every read is REST and every result a field: is_template, template_repository, the
# 200 or 404 of a repository read, the generate answer's full_name, clone_url and
# default_branch, and secret names (never a value).

# Decision: gh's answer to a repository read says it does not exist (HTTP 404).
function Test-RepositoryNotFound {
    param([string]$Output)
    return $Output -match '\(HTTP 404\)'
}

# One repository over REST: { Found; Repo; Error }. A 404 (Test-RepositoryNotFound) is
# Found = $false with no Error; any other failure keeps gh's message in Error.
function Read-RestRepository {
    param([Parameter(Mandatory)][string]$Slug)
    $out = gh api "repos/$Slug" 2>&1 | Out-String
    if ($LASTEXITCODE -eq 0) { return [pscustomobject]@{ Found = $true; Repo = ($out | ConvertFrom-Json); Error = '' } }
    $missing = Test-RepositoryNotFound -Output $out
    return [pscustomobject]@{ Found = $false; Repo = $null; Error = $(if ($missing) { '' } else { $out.Trim() }) }
}

# Decision: why a read of repository -What (Read-RestRepository's answer -Read) stops the
# start; '' when it found it.
function Get-ReadStop {
    param([Parameter(Mandatory)]$Read, [string]$What)
    if ($Read.Found) { return '' }
    return "Could not read ${What}: $(if ($Read.Error) { $Read.Error } else { 'not found' })"
}

# Decision: the template to read next when the run's repository (-Repo, its REST fields)
# is not a template but was created from one — its full name; '' otherwise.
function Get-TemplateHop {
    param($Repo)
    if (-not $Repo.is_template -and $Repo.template_repository) { return "$($Repo.template_repository.full_name)" }
    return ''
}

# Decision: why the template -Template (its REST fields -Repo) stops the start — it is not
# a template repository; '' when it is.
function Get-TemplateStop {
    param($Repo, [string]$Template)
    if (-not $Repo.is_template) { return "$Template is not a template repository" }
    return ''
}

# Decision: the owner of the new repository — -Owner given, or else -Creator (your gh login).
function Get-StartOwner {
    param([string]$Owner = '', [string]$Creator)
    $owner = $Owner.Trim()
    return $(if ($owner) { $owner } else { $Creator })
}

# Decision: why owner -Owner, an account of type -OwnerType (Get-OwnerType), stops the
# start of -Login — its account type could not be read, or it is another person's user
# account; '' for an organization or the login's own account (case aside).
function Get-OwnerStop {
    param([string]$Owner, [string]$Login, [string]$OwnerType)
    if ($OwnerType -notin 'Organization', 'User') { return "Could not read what kind of account $Owner is (gh api users/$Owner)" }
    if ($OwnerType -eq 'User' -and $Owner -ne $Login) {
        return ("$Owner is another person's user account — pass -Owner <organization>, " +
            "or leave -Owner out to start on your own account, $Login")
    }
    return ''
}

# Decision: what the read of the new repository -Slug (-Target, Read-RestRepository's
# answer) means — { Kind; Message }: 'stop' with why, 'go' (a fresh start, the name free)
# or 'resume' (-Resume, and -Slug was created from -Template).
function Get-TargetStop {
    param([Parameter(Mandatory)]$Target, [string]$Slug, [string]$Template, [switch]$Resume)
    $stop = { param($Message) [pscustomobject]@{ Kind = 'stop'; Message = $Message } }
    if ($Target.Error) { return & $stop "Could not read ${Slug}: $($Target.Error)" }
    if (-not $Resume) {
        if ($Target.Found) { return & $stop "$Slug already exists" }
        return [pscustomobject]@{ Kind = 'go'; Message = '' }
    }
    if (-not $Target.Found) { return & $stop "$Slug does not exist — start it without -Resume" }
    if ("$($Target.Repo.template_repository.full_name)" -ne $Template) {
        return & $stop "$Slug was not created from $Template — -Resume finishes only a repository created from that template"
    }
    return [pscustomobject]@{ Kind = 'resume'; Message = '' }
}

# What start.ps1 starts from, read without writing anything: { Stop; Template; Owner;
# Slug; Creator; OwnerType; Repository }. OwnerType is the owner's account type,
# 'Organization' or 'User' (Get-OwnerType). Creator is
# your gh login, read even when -Owner is given: start makes it a direct collaborator of an
# organization's repository (Add-ProjectCollaborator). Stop is '' when the start may go on,
# otherwise why it may not.
# The template is the repository of the run context when it is a template repository,
# otherwise the template it was created from (template_repository), so a project can
# start the next one; either way its is_template must be true. The new repository is
# <Owner>/<Name>, the Owner given or else your gh login, and that owner must be an
# organization or your own account (Get-OwnerStop):
# a fresh start needs the name free (404). -Resume needs it
# taken by a repository created from that same template, and returns it as Repository
# { Slug; CloneUrl; DefaultBranch }, the shape New-ProjectRepository returns.
function Get-ProjectStart {
    param([Parameter(Mandatory)][string]$Name, [string]$Owner = '', [switch]$Resume)
    $result = [pscustomobject]@{ Stop = ''; Template = ''; Owner = ''; Slug = ''; Creator = ''; OwnerType = ''; Repository = $null }
    $stop = { param($Message) $result.Stop = $Message; return $result }

    $template = (Get-OrchestratorContext).Repo
    $read = Read-RestRepository -Slug $template
    $why  = Get-ReadStop -Read $read -What $template
    if ($why) { return & $stop $why }
    $hop = Get-TemplateHop -Repo $read.Repo
    if ($hop) {
        $template = $hop
        $read = Read-RestRepository -Slug $template
        $why  = Get-ReadStop -Read $read -What "the template $template"
        if ($why) { return & $stop $why }
    }
    $result.Template = $template
    $why = Get-TemplateStop -Repo $read.Repo -Template $template
    if ($why) { return & $stop $why }

    $creator = Read-GhLogin
    if (-not $creator) { return & $stop 'Could not read your GitHub login (gh api user) — run gh auth login' }
    $result.Creator = $creator
    $owner = Get-StartOwner -Owner $Owner -Creator $creator
    $result.Owner = $owner
    $result.Slug  = "$owner/$Name"
    $result.OwnerType = Get-OwnerType -Owner $owner
    $why = Get-OwnerStop -Owner $owner -Login $creator -OwnerType $result.OwnerType
    if ($why) { return & $stop $why }

    $target = Read-RestRepository -Slug $result.Slug
    $next   = Get-TargetStop -Target $target -Slug $result.Slug -Template $template -Resume:$Resume
    if ($next.Kind -eq 'stop') { return & $stop $next.Message }
    if ($next.Kind -eq 'go') { return $result }
    # GitHub may still be generating it: the same bounded wait as a fresh start, so a
    # resume run too soon stops at step 1 rather than cloning an empty repository.
    $result.Repository = [pscustomobject]@{
        Slug = $result.Slug; CloneUrl = "$($target.Repo.clone_url)"; DefaultBranch = "$($target.Repo.default_branch)"
        Ready = (Wait-ProjectBranch -Slug $result.Slug -Branch "$($target.Repo.default_branch)")
    }
    return $result
}

# Decision: gh's answer to the collaborator PUT for -Login — { Added; Error }. A failed call
# (-Succeeded false) keeps gh's -Output as Error; an empty answer (GitHub's 204, a member of
# the organization or already a collaborator) is added; an invitation (201, with an id) or
# any other answer is not, with the reason in Error.
function Get-CollaboratorAnswer {
    param([bool]$Succeeded, [string]$Output = '', [string]$Login)
    if (-not $Succeeded) { return [pscustomobject]@{ Added = $false; Error = $Output } }
    if (-not $Output) { return [pscustomobject]@{ Added = $true; Error = '' } }
    $invitation = try { $Output | ConvertFrom-Json } catch { $null }
    $reason = if ($invitation.id) { "GitHub sent $Login an invitation instead ($($invitation.html_url))" } else { "GitHub answered: $Output" }
    return [pscustomobject]@{ Added = $false; Error = $reason }
}

# Makes -Login a direct admin collaborator of -Repo (REST PUT), so GitHub reports their
# issues and comments as COLLABORATOR — one of TrustedAuthors — even when their membership
# of the owning organization is private, which GitHub shows the public as CONTRIBUTOR.
# Safe to repeat. Returns { Added; Error } (Get-CollaboratorAnswer).
function Add-ProjectCollaborator {
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Login)
    $out = (gh api --method PUT "repos/$Repo/collaborators/$Login" -f permission=admin 2>&1 | Out-String).Trim()
    return Get-CollaboratorAnswer -Succeeded ($LASTEXITCODE -eq 0) -Output $out -Login $Login
}

# Waits, NewRepositoryTimeoutSeconds at most, until -Branch of -Slug exists (GitHub
# generates a repository from a template asynchronously). True when it appeared in time.
function Wait-ProjectBranch {
    param([Parameter(Mandatory)][string]$Slug, [Parameter(Mandatory)][string]$Branch)
    $deadline = (Get-Date).AddSeconds($OrchestratorConfig.NewRepositoryTimeoutSeconds)
    while ($true) {
        $null = gh api "repos/$Slug/branches/$Branch" 2>&1
        if ($LASTEXITCODE -eq 0) { return $true }
        if ((Get-Date) -ge $deadline) { return $false }
        Start-Sleep -Seconds $OrchestratorConfig.NewRepositoryPollSeconds
    }
}

# Decision: the body of the REST generate call — <Owner>/<Name> from a template, its
# default branch only.
function New-GenerateBody {
    param([string]$Owner, [string]$Name, [string]$Description = '', [bool]$Private = $false)
    return [ordered]@{ owner = $Owner; name = $Name; description = $Description; private = $Private; include_all_branches = $false }
}

# Creates <Owner>/<Name> from -Template (REST generate: the template's default branch
# only, as one commit) and waits for that branch (Wait-ProjectBranch), since GitHub
# creates it asynchronously. Throws when GitHub refuses the creation;
# returns { Slug; CloneUrl; DefaultBranch; Ready }, Ready $false when the branch never
# appeared in time.
function New-ProjectRepository {
    param(
        [Parameter(Mandatory)][string]$Template,
        [Parameter(Mandatory)][string]$Owner,
        [Parameter(Mandatory)][string]$Name,
        [string]$Description = '',
        [switch]$Private
    )
    $body = New-GenerateBody -Owner $Owner -Name $Name -Description $Description -Private ([bool]$Private)
    $file = New-TemporaryFile
    try {
        $body | ConvertTo-Json | Set-Content -LiteralPath $file.FullName -Encoding utf8NoBOM
        $out = gh api --method POST "repos/$Template/generate" --input $file.FullName 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { throw "Could not create $Owner/$Name from ${Template}: $($out.Trim())" }
    } finally {
        Remove-Item -LiteralPath $file.FullName -ErrorAction SilentlyContinue
    }
    $created = $out | ConvertFrom-Json
    return [pscustomobject]@{
        Slug = "$($created.full_name)"; CloneUrl = "$($created.clone_url)"; DefaultBranch = "$($created.default_branch)"
        Ready = (Wait-ProjectBranch -Slug "$($created.full_name)" -Branch "$($created.default_branch)")
    }
}

# Decision: the setting names in -Names (the lines of every listing GitHub answered),
# trimmed, sorted, each once.
function Select-SettingNames {
    param([object[]]$Names = @())
    return @($Names | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Sort-Object -Unique)
}

# The Actions secrets -Repo can read, by name only: its own and the ones its
# organization shares with it. A listing GitHub refuses (a user's repository has no
# organization) adds no name.
function Get-RepositorySecretNames {
    param([Parameter(Mandatory)][string]$Repo)
    $names = foreach ($listing in 'secrets', 'organization-secrets') {
        $out = @(gh api --paginate "repos/$Repo/actions/$listing" --jq '.secrets[].name' 2>$null)
        if ($LASTEXITCODE -eq 0) { $out }
    }
    return Select-SettingNames -Names @($names)
}

# Decision: the variables { name, value } of a listing's lines (one JSON object each); blank
# lines and gh's error-stream records are none.
function ConvertFrom-VariableListing {
    param([object[]]$Lines = @())
    return @($Lines | Where-Object { $_ -is [string] -and $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json })
}

# Decision: the variables of two listings, name → value: the repository's own (-Own) wins over
# its organization's (-Shared).
function Merge-VariableListings {
    param([object[]]$Own = @(), [object[]]$Shared = @())
    $variables = @{}
    foreach ($variable in @($Shared) + @($Own)) { $variables["$($variable.name)"] = "$($variable.value)" }
    return $variables
}

# -Repo's own Actions variables { name, value }, without its organization's; a listing that
# fails throws (Invoke-GhRead).
function Get-OwnRepositoryVariables {
    param([Parameter(Mandatory)][string]$Repo)
    $lines = Invoke-GhRead -Step "read the Actions variables of $Repo" -Block { gh api --paginate "repos/$Repo/actions/variables" --jq '.variables[] | {name, value} | @json' 2>&1 }
    return ConvertFrom-VariableListing -Lines @($lines)
}

# The Actions variables -Repo can read, name → value: its own and the ones its organization
# shares with it. A name that is not there is not set; a listing that fails throws
# (Invoke-GhRead) and never counts as that. A user's repository has no organization to list.
function Get-RepositoryVariables {
    param([Parameter(Mandatory)][string]$Repo)
    $jq     = '.variables[] | {name, value} | @json'
    $own    = Get-OwnRepositoryVariables -Repo $Repo
    $shared = if ((Get-OwnerType -Owner ($Repo -split '/')[0]) -ne 'User') {
        Invoke-GhRead -Step "read the organization's Actions variables $Repo can use" -Block { gh api --paginate "repos/$Repo/actions/organization-variables" --jq $jq 2>&1 }
    }
    return Merge-VariableListings -Own @($own) -Shared @(ConvertFrom-VariableListing -Lines @($shared))
}

# Sets the Actions variable -Name of -Repo; throws when it was not saved (Invoke-GhWrite).
function Set-RepositoryVariable {
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Value)
    $null = Invoke-GhWrite -Step "set the Actions variable $Name of $Repo" -Block { gh variable set $Name --repo $Repo --body $Value 2>&1 }
}

# Deletes -Repo's own Actions variable -Name; throws when it was not deleted (Invoke-GhWrite).
function Remove-RepositoryVariable {
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Name)
    $null = Invoke-GhWrite -Step "delete the Actions variable $Name of $Repo" -Block { gh variable delete $Name --repo $Repo 2>&1 }
}

# What kind of account -Owner is, as REST says it: 'Organization' or 'User' ('' when unreadable).
function Get-OwnerType {
    param([Parameter(Mandatory)][string]$Owner)
    $type = "$(gh api "users/$Owner" --jq '.type' 2>$null)".Trim()
    if ($LASTEXITCODE -ne 0) { return '' }
    return $type
}
