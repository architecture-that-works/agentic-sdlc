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
#>

# ── Label helpers ─────────────────────────────────────────────────────────────
# Base labels (agent:*, HITL, etc.) are provisioned once by setup.ps1. The
# orchestrator assumes a configured project and never re-creates them per issue.

function Set-IssueLabel {
    param([int]$Number, [string]$Add = '', [string]$Remove = '')
    # Route label add/remove through REST (issues/{n}/labels), NOT `gh issue edit`
    # which is GraphQL. This runs on every state transition — the single most
    # frequent gh call in a drain — so moving it onto the near-idle REST budget is
    # the biggest GraphQL lever. A swap is two REST calls (DELETE then POST) rather
    # than one GraphQL edit; REST capacity is plentiful, so that trade is worth it.
    if ($Remove) {
        # URL-encode the label name — it is a path segment. agent:* labels work
        # unencoded, but a future label with a space or slash would not; gh api
        # passes the path through without re-encoding (%3A stays %3A).
        $removeEnc = [uri]::EscapeDataString($Remove)
        $out = gh api --method DELETE "repos/$KanbanRepo/issues/$Number/labels/$removeEnc" 2>&1 | Out-String
        # 404 just means the label was already absent — not worth surfacing.
        if ($LASTEXITCODE -ne 0 -and $out -notmatch 'HTTP 404|Not Found') {
            Write-Log "  ⚠️ Failed to remove label '$Remove' on #${Number}: $($out.Trim())" -Color Yellow
        }
    }
    if ($Add) {
        $out = gh api --method POST "repos/$KanbanRepo/issues/$Number/labels" -f "labels[]=$Add" 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            Write-Log "  ⚠️ Failed to add label '$Add' on #${Number}: $($out.Trim())" -Color Yellow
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

# ATTEMPTS is the failure history: every failed attempt (stage, what failed, when)
# and the current status, so the next attempt — agent or human — sees what was tried.
$KanbanAttemptsBeginMarker = '<!-- ATTEMPTS:BEGIN -->'
$KanbanAttemptsEndMarker   = '<!-- ATTEMPTS:END -->'

function Get-IssueState {
    param([int]$IssueNumber)

    $body = gh issue view $IssueNumber --repo $KanbanRepo --json body --jq '.body' 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0 -or -not $body) { return $null }

    $pattern = [regex]::Escape($KanbanStateBeginMarker) +
               '\s*```json\s*\r?\n(?<json>.+?)\r?\n```\s*' +
               [regex]::Escape($KanbanStateEndMarker)
    $match = [regex]::Match($body, $pattern, [System.Text.RegularExpressions.RegexOptions]::Singleline)
    if (-not $match.Success) {
        return [pscustomobject]@{
            issue_number       = $IssueNumber
            lane               = 'backlog'
            readiness          = [pscustomobject]@{
                refined     = [pscustomobject]@{ done = $false; populated_by = $null; timestamp = $null }
                architected = [pscustomobject]@{ done = $false; populated_by = $null; timestamp = $null }
                planned     = [pscustomobject]@{ done = $false; populated_by = $null; timestamp = $null }
            }
            open_questions    = @()
            decided_questions = @()
            transitions       = @()
        }
    }

    try {
        return $match.Groups['json'].Value | ConvertFrom-Json -ErrorAction Stop
    } catch {
        Write-Log "  ⚠️ Could not parse AGENT-STATE block on #${IssueNumber}: $_" -Color Yellow
        return $null
    }
}

function Set-PlanningState {
    param([int]$IssueNumber, [pscustomobject]$State)

    $body = gh issue view $IssueNumber --repo $KanbanRepo --json body --jq '.body' 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Log "  ⚠️ Could not read issue body for #${IssueNumber} — skipping state write." -Color Yellow
        return
    }
    $body = $body.TrimEnd("`r", "`n")

    $json  = $State | ConvertTo-Json -Depth 10
    $block = "$KanbanStateBeginMarker`n``````json`n$json`n```````n$KanbanStateEndMarker"

    $pattern = [regex]::Escape($KanbanStateBeginMarker) +
               '.*?' +
               [regex]::Escape($KanbanStateEndMarker)
    $opts    = [System.Text.RegularExpressions.RegexOptions]::Singleline
    if ([regex]::IsMatch($body, $pattern, $opts)) {
        # Callback-based Replace sidesteps $1/$& substitution in the replacement string.
        $newBody = [regex]::Replace($body, $pattern, { param($m) $block }, $opts)
    } else {
        $newBody = "$body`n`n$block"
    }

    $tmp = New-TemporaryFile
    try {
        $newBody | Out-File $tmp.FullName -Encoding utf8
        $out = gh issue edit $IssueNumber --repo $KanbanRepo --body-file $tmp.FullName 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            Write-Log "  ⚠️ Failed to write planning state on #${IssueNumber}: $($out.Trim())" -Color Yellow
        }
    } finally {
        Remove-Item $tmp.FullName -ErrorAction SilentlyContinue
    }
}

# Is the issue ready to be built — refined, architected and planned, with nothing open?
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

# Marks a pre-backlog stage (refine|architect|plan) complete in the issue-carried
# state. Used by Invoke-Refine and the architect/plan stubs.
function Set-PlanningReadiness {
    param(
        [Parameter(Mandatory)][int]$IssueNumber,
        [Parameter(Mandatory)][ValidateSet('refined','architected','planned')][string]$Stage,
        [string]$StageLabel,
        [string]$PopulatedBy
    )
    if (-not $StageLabel) {
        $StageLabel = switch ($Stage) {
            'refined'     { 'refine' }
            'architected' { 'architect' }
            'planned'     { 'plan' }
        }
    }
    # `(phase-1 stub)` remains the default provenance for the architect/plan stubs
    # that have not yet been replaced. Refine's questioning (issue #85) passes
    # -PopulatedBy 'refine' so audit trails distinguish the real
    # alignment phase from the stub copies.
    if (-not $PopulatedBy) {
        $PopulatedBy = "$StageLabel (phase-1 stub)"
    }

    $state = Get-IssueState -IssueNumber $IssueNumber
    if ($null -eq $state) {
        Write-Log "  ⚠️ Could not load planning state for #${IssueNumber} — skipping readiness update." -Color Yellow
        return
    }

    $ts = (Get-Date).ToUniversalTime().ToString('o')

    if ($null -eq $state.readiness) {
        $state | Add-Member -NotePropertyName readiness -NotePropertyValue ([pscustomobject]@{
            refined     = [pscustomobject]@{ done = $false; populated_by = $null; timestamp = $null }
            architected = [pscustomobject]@{ done = $false; populated_by = $null; timestamp = $null }
            planned     = [pscustomobject]@{ done = $false; populated_by = $null; timestamp = $null }
        }) -Force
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
            runtime   = (Get-RuntimeName)
            timestamp = $ts
        })
    }

    Set-PlanningState -IssueNumber $IssueNumber -State $state
}

# Merges refine's questioning's open_questions[] and decided_questions[] into
# the issue-carried planning state. Open questions are REPLACED on each refine run
# (the latest questioning is authoritative); decided questions are APPENDED.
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

    if ($null -eq $state.open_questions)    { $state | Add-Member -NotePropertyName open_questions    -NotePropertyValue @() -Force }
    if ($null -eq $state.decided_questions) { $state | Add-Member -NotePropertyName decided_questions -NotePropertyValue @() -Force }

    $state.open_questions    = @($Open)
    $state.decided_questions = @(@($state.decided_questions) + @($Decided))

    Set-PlanningState -IssueNumber $IssueNumber -State $state
}

# ── Agent Brief writer (refine's questioning output → issue body) ────────────
function Set-AgentBrief {
    param(
        [Parameter(Mandatory)][int]$IssueNumber,
        [Parameter(Mandatory)][pscustomobject]$Brief,
        [string]$PopulatedBy = 'refine'
    )

    $body = gh issue view $IssueNumber --repo $KanbanRepo --json body --jq '.body' 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Log "  ⚠️ Could not read issue body for #${IssueNumber} — skipping Agent Brief write." -Color Yellow
        return
    }
    $body = $body.TrimEnd("`r", "`n")

    $ts = (Get-Date).ToUniversalTime().ToString('o')

    $interfaces  = if ($Brief.interfaces)  { ($Brief.interfaces  | ForEach-Object { "- $_" }) -join "`n" } else { '- _(none stated)_' }
    $constraints = if ($Brief.constraints) { ($Brief.constraints | ForEach-Object { "- $_" }) -join "`n" } else { '- _(none stated)_' }
    $outOfScope  = if ($Brief.out_of_scope){ ($Brief.out_of_scope| ForEach-Object { "- $_" }) -join "`n" } else { '- _(none stated)_' }
    $tracer      = if ($Brief.tracer_bullet) { $Brief.tracer_bullet } else { '_(not yet identified)_' }

    $section = @"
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

    $pattern = [regex]::Escape($KanbanBriefBeginMarker) + '.*?' + [regex]::Escape($KanbanBriefEndMarker)
    $opts    = [System.Text.RegularExpressions.RegexOptions]::Singleline
    if ([regex]::IsMatch($body, $pattern, $opts)) {
        $newBody = [regex]::Replace($body, $pattern, { param($m) $section }, $opts)
    } else {
        $newBody = "$body`n`n$section"
    }

    $tmp = New-TemporaryFile
    try {
        $newBody | Out-File $tmp.FullName -Encoding utf8
        $out = gh issue edit $IssueNumber --repo $KanbanRepo --body-file $tmp.FullName 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            Write-Log "  ⚠️ Failed to write Agent Brief on #${IssueNumber}: $($out.Trim())" -Color Yellow
        }
    } finally {
        Remove-Item $tmp.FullName -ErrorAction SilentlyContinue
    }
}

# Upserts a marker-bounded Markdown section into the issue body. The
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

    $body = gh issue view $IssueNumber --repo $KanbanRepo --json body --jq '.body' 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Log "  ⚠️ Could not read issue body for #${IssueNumber} — skipping body-section write." -Color Yellow
        return $false
    }
    $body    = $body.TrimEnd("`r", "`n")
    $section = "$BeginMarker`n$Markdown`n$EndMarker"

    $pattern = [regex]::Escape($BeginMarker) + '.*?' + [regex]::Escape($EndMarker)
    $opts    = [System.Text.RegularExpressions.RegexOptions]::Singleline
    if ([regex]::IsMatch($body, $pattern, $opts)) {
        $newBody = [regex]::Replace($body, $pattern, { param($m) $section }, $opts)
    } else {
        $newBody = "$body`n`n$section"
    }

    $tmp = New-TemporaryFile
    try {
        $newBody | Out-File $tmp.FullName -Encoding utf8
        $out = gh issue edit $IssueNumber --repo $KanbanRepo --body-file $tmp.FullName 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            Write-Log "  ⚠️ Failed to write body section on #${IssueNumber}: $($out.Trim())" -Color Yellow
            return $false
        }
    } finally {
        Remove-Item $tmp.FullName -ErrorAction SilentlyContinue
    }
    return $true
}

# ── Decisions in the issue (the carrier) ─────────────────────────────────────
# Open questions are asked IN the issue they block: a "## Decisions" body section
# rendered from the AGENT-STATE block, plus a 🤖⏸ comment. The owner answers with a
# plain comment; Invoke-AnswerCheck (Refine.ps1) reads it back.
# Open questions as multiple choice: A is the recommendation, B and C the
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

function Set-DecisionSection {
    param([Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)]$State)

    $open    = @($State.open_questions    | Where-Object { $_ })
    $decided = @($State.decided_questions | Where-Object { $_ })
    if ($open.Count -eq 0 -and $decided.Count -eq 0) { return }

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
    $null = Set-IssueBodySection -IssueNumber $IssueNumber `
        -BeginMarker $KanbanDecisionsBeginMarker -EndMarker $KanbanDecisionsEndMarker `
        -Markdown $sb.ToString().TrimEnd()
}

# The one answer to "did the orchestrator write this?", for a comment or an issue, from
# the author's REST fields (login, type, association) — never GraphQL, which gives no
# account type. The orchestrator is
#   - its GitHub App: the bot account '<slug>[bot]' of type Bot, where <slug> is what the
#     token step passed in GH_APP_SLUG (a person running it by hand may set it
#     in .env). A user account named like the slug is not the App; or
#   - a person with write access running it by hand on their own gh login, who posts
#     with the 🤖 / · prefix Add-Comment enforces: a trusted author, not a bot, whose
#     -Body starts with that prefix.
# Anyone else — any other bot, any author outside TrustedAuthors — never is, whatever the
# text starts with: identity is read from the author's fields, never from the text alone.
function Test-OrchestratorAuthor {
    param([string]$Login = '', [string]$Type = '', [string]$Association = '', [string]$Body = '')
    $slug = "$env:GH_APP_SLUG".Trim()
    if ($slug -and $Type -eq 'Bot' -and $Login -eq "$slug[bot]") { return $true }
    if ($Type -eq 'Bot' -or $Association -notin $OrchestratorConfig.TrustedAuthors) { return $false }
    $lead = "$Body".TrimStart()
    return $lead.StartsWith('🤖') -or $lead.StartsWith('·')
}

# Every comment on an issue over REST, oldest first, across every page — an issue that
# went through the orchestrator carries many comments, so the one wanted can sit beyond
# the first hundred. Each is { login; type; association; created_at; body }: the author's
# fields Test-OrchestratorAuthor reads. -Since limits to comments created or edited after
# that moment; it takes a string or a [datetime], because ConvertFrom-Json turns the
# carrier's ISO timestamps into [datetime], which interpolates as "09/23/2026 23:05:54" —
# a format the API rejects (HTTP 422). A failed read throws.
function Read-IssueComments {
    param([Parameter(Mandatory)][int]$IssueNumber, [object]$Since = $null)

    $path = "repos/$KanbanRepo/issues/$IssueNumber/comments?per_page=100"
    if ($Since) {
        $at = if ($Since -is [datetime]) { $Since.ToUniversalTime() }
              else { [datetimeoffset]::Parse("$Since", [cultureinfo]::InvariantCulture).UtcDateTime }
        $path += "&since=$($at.ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture))"
    }
    # One JSON object per line (@json), across every page.
    $jq = '.[] | {login: .user.login, type: .user.type, association: .author_association, created_at: .created_at, body: .body} | @json'
    $out = gh api --paginate $path --jq $jq 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Could not read comments on #${IssueNumber}: $(($out | Out-String).Trim())" }
    return @($out | Where-Object { "$_".Trim() } | ForEach-Object {
        try { "$_" | ConvertFrom-Json } catch { $null }
    } | Where-Object { $_ })
}

# The one answer to "is this the owner's text?", for an issue comment, a pull request
# comment, a review or an inline review comment, from the author's REST fields: a person
# (not a bot) in TrustedAuthors, and not the orchestrator itself (Test-OrchestratorAuthor).
# Anything else — any bot, anyone without write access — never reaches an agent prompt.
function Test-OwnerAuthor {
    param([Parameter(Mandatory)]$Comment)
    return "$($Comment.type)" -ne 'Bot' -and "$($Comment.association)" -in $OrchestratorConfig.TrustedAuthors -and
        -not (Test-OrchestratorAuthor -Login "$($Comment.login)" -Type "$($Comment.type)" -Association "$($Comment.association)" -Body "$($Comment.body)")
}

# Comments written by a person with write access — the owner's answers and
# guidance (Test-OwnerAuthor). -Since as Read-IssueComments. -Strict throws on a failed
# read instead of returning nothing, for callers that must not mistake "could not read"
# for "no comments". -WithPR adds the owner's feedback on the issue's open feature pull
# request (Get-PRFeedback), merged oldest first; each entry is { login; created_at; body },
# and an inline review comment also carries path and line.
function Get-OwnerComments {
    param([Parameter(Mandatory)][int]$IssueNumber, [object]$Since = $null, [switch]$Strict, [switch]$WithPR)

    try { $comments = Read-IssueComments -IssueNumber $IssueNumber -Since $Since }
    catch {
        if ($Strict) { throw }
        Write-Log "  ⚠️ $($_.Exception.Message)" -Color Yellow
        return @()
    }
    $owner = @($comments | Where-Object { Test-OwnerAuthor -Comment $_ } |
        ForEach-Object { [pscustomobject]@{ login = $_.login; created_at = $_.created_at; body = $_.body } })
    if (-not $WithPR) { return $owner }
    $feedback = @(Get-PRFeedback -IssueNumber $IssueNumber)
    if ($feedback.Count -eq 0) { return $owner }
    return @(@($owner) + $feedback | Sort-Object { [datetime]$_.created_at })
}

# The owner's comments, and their feedback on the issue's open pull request, as a prompt
# block ('' when there are none). Every stage that writes or judges the work reads it, so
# context or guidance written in a comment, a review or on a line of the diff reaches the
# agent without editing the issue body. An inline comment is headed by its path:line, and
# every body is copied verbatim, so a suggestion block arrives unchanged.
function Format-OwnerComments {
    param([Parameter(Mandatory)][int]$IssueNumber)
    $comments = @(Get-OwnerComments -IssueNumber $IssueNumber -WithPR)
    if ($comments.Count -eq 0) { return '' }
    $lines = $comments | ForEach-Object {
        "[$($_.login), $($_.created_at)]$(Format-FeedbackWhere -Entry $_)`n$($_.body)"
    }
    return "`nOWNER COMMENTS (oldest first — the issue owner's decisions, context and instructions; " +
           "they take precedence over earlier agent output):`n" + ($lines -join "`n---`n") + "`n"
}

# ── Feedback on a pull request (#537) ─────────────────────────────────────────
# The owner reviews a held pull request where it lives. Its conversation comments, its
# reviews and the inline comments on its diff are owner comments on its issue: routed by
# the comment router (Invoke-Orchestration -From comment -PRNumber) and read into the
# owner-comments block. Every result comes from REST fields, never from the text.

# The one copy of the branch rule: feature/<n>-… is issue n's branch (Get-BranchName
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
    param($Review, [int]$InlineCount = 0)
    if (-not $Review) { return $false }
    if (-not (Test-FeedbackReviewState -State "$($Review.state)")) { return $false }
    if (-not (Test-OwnerAuthor -Comment $Review)) { return $false }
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
    param([object[]]$Talk = @(), [object[]]$Reviews = @(), [object[]]$Inline = @())
    $silent = @($Reviews | Where-Object { -not (Test-FeedbackReviewState -State "$($_.state)") } | ForEach-Object { [long]$_.id })
    $entries = [System.Collections.Generic.List[object]]::new()
    foreach ($c in $Talk) {
        if (Test-OwnerAuthor -Comment $c) { $entries.Add([pscustomobject]@{ login = $c.login; created_at = $c.created_at; body = $c.body }) }
    }
    foreach ($r in $Reviews) {
        if ((Test-FeedbackReviewState -State "$($r.state)") -and "$($r.body)".Trim() -and (Test-OwnerAuthor -Comment $r)) {
            $entries.Add([pscustomobject]@{ login = $r.login; created_at = $r.created_at; body = $r.body })
        }
    }
    foreach ($c in $Inline) {
        if ($null -ne $c.review_id -and [long]$c.review_id -in $silent) { continue }
        if (-not (Test-OwnerAuthor -Comment $c)) { continue }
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
$KanbanPRHeadJq = '{state: .state, ref: .head.ref, repo: .head.repo.full_name}'

function Resolve-PRIssue {
    param([Parameter(Mandatory)][int]$PRNumber)
    $raw = gh api "repos/$KanbanRepo/pulls/$PRNumber" --jq $KanbanPRHeadJq 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Could not read pull request #${PRNumber}: $($raw.Trim())" }
    $pr = $raw | ConvertFrom-Json
    return Get-PRHeadIssue -State "$($pr.state)" -HeadRepo "$($pr.repo)" -Ref "$($pr.ref)" -Repo $KanbanRepo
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

# True when review -ReviewId on pull request -PRNumber is feedback the router acts on
# (Test-ReviewFeedback). The dispatched run checks again what the relay's gate checked,
# from REST: the relay ran a workflow the pull request may have changed.
function Test-PRFeedback {
    param([Parameter(Mandatory)][int]$PRNumber, [Parameter(Mandatory)][long]$ReviewId)
    $review = @(Read-PRList -Path "pulls/$PRNumber/reviews" -Jq $KanbanReviewsJq | Where-Object { [long]$_.id -eq $ReviewId }) | Select-Object -First 1
    $inline = @(Read-PRList -Path "pulls/$PRNumber/comments" -Jq $KanbanReviewCommentsJq | Where-Object { [long]$_.review_id -eq $ReviewId })
    return Test-ReviewFeedback -Review $review -InlineCount $inline.Count
}

# The number of issue -IssueNumber's open feature pull request in this repository; 0 when
# it has none. Found by the branch rule (Get-BranchIssue), not by the title.
function Get-IssuePR {
    param([Parameter(Mandatory)][int]$IssueNumber)
    $raw = gh pr list --repo $KanbanRepo --state open --limit 200 --json number,headRefName,isCrossRepository 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Could not list the open pull requests:`n$($raw.Trim())" }
    $pr = @($raw | ConvertFrom-Json | Where-Object { -not $_.isCrossRepository -and (Get-BranchIssue -Branch $_.headRefName) -eq $IssueNumber }) | Select-Object -First 1
    return $(if ($pr) { [int]$pr.number } else { 0 })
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
    return @(Select-PRFeedback -Talk $talk -Reviews $reviews -Inline $inline)
}

# The orchestrator's own signal comments on an issue, oldest first: comments that start with
# -Prefix AND were written by the orchestrator (Test-OrchestratorAuthor). The prefix alone
# is not proof of origin — anyone who can comment can type it — so a comment from any
# other author is never orchestrator history, whatever it starts with. Read over REST
# (Read-IssueComments), every page, for the author's type; an unreadable issue gives none.
function Get-SignalComments {
    param([Parameter(Mandatory)][int]$IssueNumber, [string]$Prefix = '🤖')

    try { $comments = Read-IssueComments -IssueNumber $IssueNumber } catch { return @() }
    return @($comments |
        Where-Object {
            "$($_.body)".StartsWith($Prefix) -and
                (Test-OrchestratorAuthor -Login "$($_.login)" -Type "$($_.type)" -Association "$($_.association)" -Body "$($_.body)")
        } |
        ForEach-Object { "$($_.body)" })
}

# ── Attempts (run history in the carrier) ────────────────────────────────────
# Every implement run is recorded in attempts[] in AGENT-STATE — both successes
# and failures — with the five optional fields (implemented, left_undone,
# issues_discovered, follow_ups, commands, procedure) populated on runs that gave a
# closing note. The three note lists are arrays holding every item of the note;
# follow_ups holds the proposed follow-ups ({ title, why, waits_on_owner }), which
# Open-FollowUps opens from the last attempt after the merge.
# The "## Attempts" body section is re-rendered after each write.
function Add-ImplementAttempt {
    param(
        [Parameter(Mandatory)][int]$IssueNumber,
        [Parameter(Mandatory)][string]$Stage,
        [string]$Reason           = '',
        [Parameter(Mandatory)][int]$Attempt,
        [Parameter(Mandatory)][int]$Max,
        [string[]]$Implemented      = @(),
        [string[]]$LeftUndone       = @(),
        [string[]]$IssuesDiscovered = @(),
        [object[]]$FollowUps        = @(),
        [string]$Commands         = '',
        [string]$Procedure        = ''
    )
    $state = Get-IssueState -IssueNumber $IssueNumber
    if ($null -eq $state) { return }
    $short = ("$Reason" -replace '\s+', ' ').Trim()
    if ($short.Length -gt 400) { $short = $short.Substring(0, 397) + '...' }
    $entry = [pscustomobject]@{
        attempt   = $Attempt
        of        = $Max
        stage     = $Stage
        reason    = $short
        timestamp = (Get-Date).ToUniversalTime().ToString('o')
    }
    # The closing note's lists, every item kept; an empty list is the agent's "none".
    # A failed run passes no note, and its entry gets no note fields (#418).
    $noteFields = [ordered]@{ Implemented = 'implemented'; LeftUndone = 'left_undone'; IssuesDiscovered = 'issues_discovered' }
    foreach ($param in $noteFields.Keys) {
        if ($PSBoundParameters.ContainsKey($param)) {
            $items = @($PSBoundParameters[$param] | Where-Object { "$_".Trim() })
            $entry | Add-Member -NotePropertyName $noteFields[$param] -NotePropertyValue $items -Force
        }
    }
    if ($PSBoundParameters.ContainsKey('FollowUps')) {
        $entry | Add-Member -NotePropertyName follow_ups -NotePropertyValue @($FollowUps | Where-Object { $_ }) -Force
    }
    if ($Commands)         { $entry | Add-Member -NotePropertyName commands            -NotePropertyValue $Commands         -Force }
    if ($Procedure)        { $entry | Add-Member -NotePropertyName procedure           -NotePropertyValue $Procedure        -Force }
    $history = @($state.attempts | Where-Object { $_ }) + $entry
    $state | Add-Member -NotePropertyName attempts      -NotePropertyValue @($history) -Force
    $state | Add-Member -NotePropertyName attempt_count -NotePropertyValue $Attempt    -Force
    Set-PlanningState -IssueNumber $IssueNumber -State $state
    Set-AttemptsSection -IssueNumber $IssueNumber -State $state -Max $Max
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

# Starts a new round: after success, or when the owner asks for a retry.
function Reset-AttemptCount {
    param([Parameter(Mandatory)][int]$IssueNumber)
    $state = Get-IssueState -IssueNumber $IssueNumber
    if ($null -eq $state -or -not $state.PSObject.Properties['attempt_count'] -or -not $state.attempt_count) { return }
    $state | Add-Member -NotePropertyName attempt_count -NotePropertyValue 0 -Force
    Set-PlanningState -IssueNumber $IssueNumber -State $state
    Set-AttemptsSection -IssueNumber $IssueNumber -State $state
}

function Set-AttemptsSection {
    param([Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)]$State, [int]$Max = 0)
    $history = @($State.attempts | Where-Object { $_ })
    if ($history.Count -eq 0) { return }
    $count  = if ($State.PSObject.Properties['attempt_count']) { [int]$State.attempt_count } else { 0 }
    $status = if ($count -eq 0)                    { 'no failure in the current round' }
              elseif ($Max -gt 0 -and $count -ge $Max) { "failed $count/$Max — waiting on you: fix it hands-on or comment with guidance, then comment to retry" }
              elseif ($Max -gt 0)                  { "retrying — $count/$Max attempts used" }
              else                                 { "$count failed attempt(s) this round" }

    $sb = [System.Text.StringBuilder]::new()
    $null = $sb.AppendLine('## Attempts')
    $null = $sb.AppendLine()
    $null = $sb.AppendLine("**Status:** $status")
    $null = $sb.AppendLine()
    foreach ($a in $history) {
        $null = $sb.AppendLine("- **Attempt $($a.attempt)/$($a.of)** · $($a.stage) · $($a.timestamp) — $($a.reason)")
    }
    $null = Set-IssueBodySection -IssueNumber $IssueNumber `
        -BeginMarker $KanbanAttemptsBeginMarker -EndMarker $KanbanAttemptsEndMarker `
        -Markdown $sb.ToString().TrimEnd()
}

# ── Usage-limit pause and resume ──────────────────────────────────────────────
# A spent usage allowance parks the issue on agent:paused with the resume time in
# the carrier; no attempt is counted and no stage is stored — where the issue goes
# on is decided at the resume, from its readiness (#380). Every orchestrator run calls
# Resume-PausedIssues before its own stage (#306); orchestrator.yml's hourly reconcile is the
# fallback for a quiet repo.
function Suspend-ForUsageLimit {
    param([Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][datetime]$Until)
    $state = Get-IssueState -IssueNumber $IssueNumber
    if ($state) {
        $state | Add-Member -NotePropertyName paused_until -NotePropertyValue $Until.ToUniversalTime().ToString('o') -Force
        Set-PlanningState -IssueNumber $IssueNumber -State $state
    }
    Set-AgentState -IssueNumber $IssueNumber -Label 'agent:paused'
    Add-Comment -Number $IssueNumber -Body ("🤖⏳ Paused — the Claude usage limit is reached. Work resumes " +
        "after $($Until.ToUniversalTime().ToString('yyyy-MM-dd HH:mm')) UTC, on the next orchestrator run or the hourly check " +
        "(``pwsh -NoProfile -File .github/orchestrator/orchestrator.ps1 reconcile`` resumes it now). No attempt was counted; nothing for you to do.")
    Write-Log "⏳ Issue #$IssueNumber paused until $($Until.ToString('o'))." -Color Yellow
}

# Resumes every agent:paused issue whose resume time has passed — after one probe
# (Invoke-EngineCheck) confirms the engine answers again; if its Outcome is still
# usage_limit, the resume times move to the new reset time (Get-PauseUntil) without a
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

    $now = (Get-Date).ToUniversalTime()
    $due = foreach ($n in $numbers) {
        $st = Get-IssueState -IssueNumber $n
        $until = if ($st -and $st.PSObject.Properties['paused_until'] -and $st.paused_until) {
            ([datetime]$st.paused_until).ToUniversalTime()
        } else { $now }
        if ($until -le $now) { [pscustomobject]@{ Number = $n; State = $st } }
    }
    $due = @($due | Where-Object { $_ })
    if ($due.Count -eq 0) { Write-Log "$($numbers.Count) paused issue(s); none due yet." -Color DarkGray; return }

    $probe = Invoke-EngineCheck
    $still = if ($probe.Outcome -eq 'usage_limit') { Get-PauseUntil -ResumeAt $probe.ResumeAt } else { $null }
    if ($still) {
        foreach ($d in $due) {
            if ($d.State) {
                $d.State | Add-Member -NotePropertyName paused_until -NotePropertyValue $still.ToString('o') -Force
                Set-PlanningState -IssueNumber $d.Number -State $d.State
            }
        }
        Write-Log "⏳ Usage limit still in effect — $($due.Count) issue(s) now resume after $($still.ToString('o'))." -Color Yellow
        return
    }

    foreach ($d in $due) {
        # Clear the pause first: Restart-Issue re-reads the carrier, so writing this
        # older state object after it would undo its attempt reset.
        if ($d.State -and $d.State.PSObject.Properties['paused_until']) {
            $d.State.PSObject.Properties.Remove('paused_until')
            Set-PlanningState -IssueNumber $d.Number -State $d.State
        }
        $went = Restart-Issue -IssueNumber $d.Number -Reason 'usage limit lifted'
        if ($went) {
            Write-Log "▶ Issue #$($d.Number) resumed ($went)." -Color Green
        } else {
            Write-Log "  ⚠️ Issue #$($d.Number) could not be restarted after the pause — the hourly check retries it." -Color Yellow
        }
    }
}

# ── Atomic state transition (label + lane in one call) ───────────────────────

function Set-AgentFailedState {
    param([int]$IssueNumber, [string]$FailedAt, [string]$Reason)
    
    $state = Get-IssueState -IssueNumber $IssueNumber
    if ($state) {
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
        Set-PlanningState -IssueNumber $IssueNumber -State $state
    }
    
    Set-AgentState -IssueNumber $IssueNumber -Label 'agent:failed'
}

# The one setter for every state label: the agent:* states and the two human:*
# holds. An issue carries exactly one of them (#225) — setting one replaces whichever
# the issue has, other labels are untouched, and the board lane follows. An owner's
# human:approval is a merge-hold request: when a later state replaces the label, the
# request moves into the carrier (approval_required) so ship still holds the PR.
function Set-AgentState {
    param([int]$IssueNumber, [string]$Label)

    # The lane comes from $StateLabels (lib/Config.ps1) — the one table that says
    # what each state label means. This used to be two parallel switch statements
    # over the same label set, i.e. two copies of one mapping that could disagree.
    #
    # The board option id is resolved here, not stored in the table: the KANBAN_OPT_*
    # ids are repository variables, and freezing them into the table at load time made
    # every lane move a no-op whenever they were set after the module loaded.
    $spec     = $StateLabels[$Label]
    $laneName = if ($spec) { $spec.LaneName } else { '' }
    $laneId   = if ($laneName) { Get-LaneOptionId -LaneName $laneName } else { '' }

    # Readiness gate: backlog entry requires refined + architected + planned and zero open questions.
    if ($Label -eq 'agent:backlog') {
        $state = Get-IssueState -IssueNumber $IssueNumber
        if (-not (Test-Readiness -State $state)) {
            Write-Log "  ⚠️ Readiness gate FAILED for #${IssueNumber} — refusing entry to Backlog. Run refine/architect/plan first." -Color Yellow
            return
        }
    }

    # Read the labels via REST (Get-IssueLabel), not the GraphQL `gh issue view`.
    # Hot path — runs on every transition. "Which labels are the orchestrator's" is the
    # key set of $StateLabels, so a new state is recognised here by adding its row.
    $current = @(Get-IssueLabel -IssueNumber $IssueNumber |
        Where-Object { $StateLabels.Contains($_) })
    $replace = @($current | Where-Object { $_ -ne $Label })

    # The label the issue already carries is no transition: nothing on the issue
    # changes, so AllowedFrom is not asked. The lane still follows the label.
    if ($current.Count -eq 1 -and $current[0] -eq $Label) {
        if ($laneId -and $laneName) { Move-ToLane -IssueNumber $IssueNumber -OptionId $laneId -LaneName $laneName }
        return
    }

    # AllowedFrom enforcement — strict transition gate so invalid paths surface
    # immediately rather than silently reaching the wrong state. A refused
    # transition means the issue left the designed path somewhere: the entry point
    # that brought it here is what to close; the table is never widened to accept it
    # (TEMPLATE.md, "The state machine is rigid").
    if ($spec -and $spec.ContainsKey('AllowedFrom') -and $null -ne $spec.AllowedFrom -and @($spec.AllowedFrom).Count -gt 0) {
        $currentLabel = if ($current.Count -gt 0) { $current[0] } else { $null }
        if (-not (@($spec.AllowedFrom) -contains $currentLabel)) {
            throw "Set-AgentState: transition from '$currentLabel' to '$Label' is not allowed — the issue left the designed path; close the entry point that brought it to '$currentLabel', never widen the label table."
        }
    }

    if ($replace -contains 'human:approval' -and $Label -ne 'agent:shipped') {
        $state = Get-IssueState -IssueNumber $IssueNumber
        if ($state) {
            $state | Add-Member -NotePropertyName approval_required -NotePropertyValue $true -Force
            Set-PlanningState -IssueNumber $IssueNumber -State $state
        }
    }
    foreach ($old in $replace) { Set-IssueLabel -Number $IssueNumber -Remove $old }
    if ($current -notcontains $Label) { Set-IssueLabel -Number $IssueNumber -Add $Label }

    if ($laneId -and $laneName) {
        Move-ToLane -IssueNumber $IssueNumber -OptionId $laneId -LaneName $laneName
    }
}

# True when the issue was opened by a person in TrustedAuthors or by the orchestrator's
# own GitHub App (an epic's child issue, Test-OrchestratorAuthor), whatever association
# GitHub reports for the App (#312). An outsider's issue on a public repo, and any other
# bot's, is never processed: the workflow's refine gate admits every bot, so this door
# is what turns a foreign one away. One REST call — never GraphQL: it runs on every
# Invoke-Orchestration. Fail-closed: an unreadable author is untrusted.
function Test-TrustedAuthor {
    param([Parameter(Mandatory)][int]$IssueNumber)
    $raw = "$(gh api "repos/$KanbanRepo/issues/$IssueNumber" --jq '{association: .author_association, login: .user.login, type: .user.type}' 2>$null)".Trim()
    if ($LASTEXITCODE -ne 0 -or -not $raw) { return $false }
    try { $author = $raw | ConvertFrom-Json } catch { return $false }
    if (Test-OrchestratorAuthor -Login "$($author.login)" -Type "$($author.type)") { return $true }
    return "$($author.type)" -ne 'Bot' -and "$($author.association)" -in $OrchestratorConfig.TrustedAuthors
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

    $out = gh api "repos/$KanbanRepo/issues/$IssueNumber/labels" --jq 'map(.name) | .[]' 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Log "  ⚠️ Could not read labels on #${IssueNumber}: $($out.Trim())" -Color Yellow
        return @()
    }
    return @($out.Trim() -split '
?
' | Where-Object { $_ })
}

# The single definition of "this issue's own merge/close event was already
# processed" (#275). agent:shipped is the only terminal label for this question —
# agent:failed is NOT: a human fixing a failed issue by hand and merging is exactly
# the case that must still transition to agent:shipped (#266). Exported so both the
# cheap pre-check in orchestrator.yml's pr-closed job and Complete-HeldPR's own guard call the
# same rule instead of each re-typing it — orchestrator.yml's bash check re-typing this exact
# rule, and drifting from it, is what left #268 stuck at agent:failed after #267.
function Test-IssueShipped {
    param([int]$IssueNumber)
    return (@(Get-IssueLabel -IssueNumber $IssueNumber) -contains 'agent:shipped')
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

# The one line an implement run posts when its issue already shipped: a round stopped
# mid-way by a merge, or a run the start rule refused at agent:shipped. Names the
# merged pull request when there is one.
function Add-ShippedStopComment {
    param([Parameter(Mandatory)][int]$IssueNumber)
    $title    = (gh issue view $IssueNumber --repo $KanbanRepo --json title | ConvertFrom-Json).title
    $branch   = Get-BranchName -Number $IssueNumber -Title $title
    $mergedPR = @(gh pr list --head $branch --state merged --json number --limit 1 2>$null | ConvertFrom-Json)
    $which    = if ($mergedPR.Count -gt 0) { " (PR #$($mergedPR[0].number) merged)" } else { '' }
    Add-Comment -Number $IssueNumber -Body "🤖⏹ Stopped — issue already shipped$which; this round pushes nothing more and opens no pull request."
}

# ── A closed issue without a merge (#522) ─────────────────────────────────────
# An issue closed with no merged pull request carries no state label, rests in the
# Shipped lane and has one close note. agent:shipped alone means a merged PR.

# Removes every state label the issue carries and sets none. Not a transition into a
# state (Set-AgentState): a closed issue, or one refine is about to claim again, is in
# no state. Which labels are the orchestrator's is the key set of $StateLabels.
function Clear-StateLabels {
    param([Parameter(Mandatory)][int]$IssueNumber)
    foreach ($stale in @(Get-IssueLabel -IssueNumber $IssueNumber | Where-Object { $StateLabels.Contains($_) })) {
        Set-IssueLabel -Number $IssueNumber -Remove $stale
    }
}

# The issue's close as REST gives it: state (open | closed), state_reason (completed |
# not_planned | duplicate | null), closed_by (the closer's login), pull_request (true
# for a pull request) and labels. Read from the fields, never from text. Throws on a
# failed read.
$KanbanIssueCloseJq = '{state: .state, state_reason: .state_reason, closed_by: .closed_by.login, pull_request: (.pull_request != null), labels: [.labels[].name]}'

function Get-IssueClose {
    param([Parameter(Mandatory)][int]$IssueNumber)
    $raw = gh api "repos/$KanbanRepo/issues/$IssueNumber" --jq $KanbanIssueCloseJq 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Could not read issue #${IssueNumber}: $($raw.Trim())" }
    return $raw | ConvertFrom-Json
}

# The issues that have a merged pull request on their feature/<n>-* branch, as Complete-HeldPR
# names an issue's branch: the numbers, from one REST listing of the closed pull requests
# of this repository (a fork's branch is not the issue's). Throws on a failed read — a
# closed issue must never lose agent:shipped because its merge could not be read.
function Get-MergedFeatureIssues {
    $raw = gh api --paginate "repos/$KanbanRepo/pulls?state=closed&per_page=100" `
        --jq '.[] | select(.merged_at != null and .head.repo.full_name == .base.repo.full_name) | .head.ref' 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Could not list the merged pull requests: $($raw.Trim())" }
    return @($raw -split '\r?\n' | ForEach-Object { Get-BranchIssue -Branch $_.Trim() } | Where-Object { $_ -gt 0 } | Sort-Object -Unique)
}

# The one heading of the close note — how the handler, reconciliation and the
# orchestrator's own close recognise a note already posted.
$KanbanCloseNoteHeading = '🤖⏹ Closed without a merge'

# GitHub's close reasons (state_reason) in words.
$KanbanCloseReasons = @{ completed = 'completed'; not_planned = 'not planned'; duplicate = 'duplicate' }

# The close note: why the issue closed (-Reason: GitHub's close reason in words, or the
# orchestrator's own), who closed it, and that no pull request was merged.
function Format-CloseNote {
    param([Parameter(Mandatory)][string]$Reason, [string]$ClosedBy = '')
    $by = if ($ClosedBy) { "``$ClosedBy``" } else { 'unknown' }
    return ("$KanbanCloseNoteHeading`n`n- Reason: $Reason`n- Closed by: $by`n" +
        "- No pull request was merged, so this issue carries no ``agent:*`` or ``human:*`` label and rests in the Shipped lane.")
}

# True when the orchestrator already posted the close note since the issue was last
# reopened (or ever, when it never was). The orchestrator's own close posts the note just
# before it closes the issue, so the window opens at the reopen, not at the close. A
# failed read throws: better no repair this pass than a second note.
function Test-CloseNote {
    param([Parameter(Mandatory)][int]$IssueNumber)
    $raw = gh api --paginate "repos/$KanbanRepo/issues/$IssueNumber/events?per_page=100" `
        --jq '.[] | select(.event == "reopened") | .created_at' 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Could not read the events of #${IssueNumber}: $($raw.Trim())" }
    $reopened = @($raw -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Sort-Object) | Select-Object -Last 1
    $since = if ($reopened) { [datetimeoffset]::Parse($reopened, [cultureinfo]::InvariantCulture).UtcDateTime } else { [datetime]::MinValue }
    return @(Read-IssueComments -IssueNumber $IssueNumber | Where-Object {
        # ConvertFrom-Json turns the timestamp into a [datetime] already.
        $at = if ($_.created_at -is [datetime]) { $_.created_at.ToUniversalTime() }
              else { [datetimeoffset]::Parse("$($_.created_at)", [cultureinfo]::InvariantCulture).UtcDateTime }
        "$($_.body)".StartsWith($KanbanCloseNoteHeading) -and $at -ge $since -and
            (Test-OrchestratorAuthor -Login "$($_.login)" -Type "$($_.type)" -Association "$($_.association)" -Body "$($_.body)")
    }).Count -gt 0
}

# ── Draft until released (#377) ───────────────────────────────────────────────
# GitHub refuses to merge a draft, so a draft is the workflow's work in progress and
# a PR marked ready is the one to merge. A private repository on a plan without
# drafts refuses them; only that refusal is tolerated — any other failure is real.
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

# -PullRequest posts on pull request -Number's conversation instead of an issue's.
function Add-Comment {
    param([int]$Number, [string]$Body, [switch]$PullRequest)
    # Every orchestrator comment starts with 🤖 (signal) or · (noise). In a workflow the
    # orchestrator posts as its GitHub App and is recognised by that author; run by hand it
    # posts on the person's own gh login, and then this prefix is what tells its comments
    # apart from that person's (Test-OrchestratorAuthor) — orchestrator.yml ignores a
    # trusted author's prefixed comment, and a missing prefix would make the orchestrator
    # react to its own output.
    $lead = $Body.TrimStart()
    if (-not ($lead.StartsWith('🤖') -or $lead.StartsWith('·'))) { $Body = "· $Body" }
    foreach ($name in Get-OrchestratorSecretNames) {
        $val = [System.Environment]::GetEnvironmentVariable($name)
        if ($val) { $Body = $Body.Replace($val, '***') }
    }
    $tmp = New-TemporaryFile
    try {
        $Body | Out-File $tmp.FullName -Encoding utf8
        $kind = if ($PullRequest) { 'pr' } else { 'issue' }
        $out = gh $kind comment $Number --repo $KanbanRepo --body-file $tmp.FullName 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            Write-Log "  ⚠️ Failed to post comment on #${Number}: $($out.Trim())" -Color Yellow
        }
    } finally {
        Remove-Item $tmp.FullName -ErrorAction SilentlyContinue
    }
}

# ── Opening an issue (#536) ───────────────────────────────────────────────────
# Every issue an agent's work leads to — plan's child issues and implement's follow-ups —
# is opened here, by the orchestrator, never by an agent. One REST call with a title and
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

# The follow-ups still to open for a parent, from its carrier: those of the last attempt
# that recorded follow-ups, minus every title already in `follow_ups_opened`.
function Get-PendingFollowUps {
    param($State)
    if ($null -eq $State) { return @() }
    $last = @($State.attempts | Where-Object { $_ -and $_.PSObject.Properties['follow_ups'] }) | Select-Object -Last 1
    if (-not $last) { return @() }
    $done = if ($State.PSObject.Properties['follow_ups_opened']) { @($State.follow_ups_opened | Where-Object { $_ } | ForEach-Object { "$($_.title)" }) } else { @() }
    return @($last.follow_ups | Where-Object { $_ -and "$($_.title)".Trim() -and $done -notcontains "$($_.title)".Trim() })
}

# After the merge (Complete-Ship): opens the follow-ups the last implement attempt proposed.
# Each opened number is recorded in the parent's carrier straight after its POST, so a
# second run opens none twice; one 🤖 note on the parent names every follow-up as
# `#<n> — <title>`. Returns the opened follow-ups ({ title, number }).
function Open-FollowUps {
    param([Parameter(Mandatory)][int]$IssueNumber)
    $state = Get-IssueState -IssueNumber $IssueNumber
    if ($null -eq $state) {
        Write-Log "  ⚠️ Could not read the carrier of #$IssueNumber — no follow-up opened." -Color Yellow
        return @()
    }
    $pending = @(Get-PendingFollowUps -State $state)
    if ($pending.Count -eq 0) { return @() }

    $recorded = [System.Collections.Generic.List[object]]::new()
    if ($state.PSObject.Properties['follow_ups_opened']) { foreach ($o in @($state.follow_ups_opened | Where-Object { $_ })) { $recorded.Add($o) } }
    $opened = [System.Collections.Generic.List[object]]::new()
    $lines  = [System.Collections.Generic.List[string]]::new()
    foreach ($f in $pending) {
        $title  = "$($f.title)".Trim()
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

function Get-BranchName {
    param([int]$Number, [string]$Title)
    $words = ($Title -replace '[^a-zA-Z0-9\s]', '' -split '\s+') |
        Where-Object { $_ -and $KanbanStopWords -notcontains $_.ToLower() } |
        Select-Object -First 3 |
        ForEach-Object { $_.ToLower() }
    "feature/$Number-$($words -join '-')"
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

function New-FeatureBranch {
    param([int]$Number, [string]$Title)
    $branch  = Get-BranchName -Number $Number -Title $Title
    $default = $KanbanDefaultBranch
    $current = git rev-parse --abbrev-ref HEAD

    if (git branch --list $branch) {
        if ($current -ne $branch) { git checkout --quiet $branch }
    } elseif (Test-RemoteBranch -Branch $branch) {
        # Remote carries prior work for this issue but this clone has no local branch.
        # That is the NORMAL state on a hosted runner, which checks out only the
        # default branch. Falling through to the creation path below would cut a new
        # branch from the default, orphaning the pushed commits and guaranteeing a
        # non-fast-forward rejection at push time. Observed on issue #154: the agent
        # re-implemented the work, the suite passed (251 tests), then the push was
        # refused and everything died with the runner.
        #
        # Fetch with an explicit refspec so refs/remotes/origin/<branch> definitely
        # exists — HEAD then descends from the pushed tip, so the later plain push
        # fast-forwards, and Update-Branch can compare against it.
        git fetch --quiet origin "+refs/heads/${branch}:refs/remotes/origin/${branch}" 2>$null
        if ($LASTEXITCODE -ne 0) { throw "Could not fetch existing remote branch $branch" }
        git checkout --quiet -B $branch "origin/$branch"
        if ($LASTEXITCODE -ne 0) { throw "Could not check out existing branch $branch from origin" }
        Write-Log "  Resumed branch $branch from origin (prior work preserved)." -Color DarkGray
    } else {
        if ($current -ne $default) {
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
    if ($dirty) {
        git stash push --include-untracked -m "auto-stash before retry of issue #$Number" 2>&1 | Out-Null
        Write-Log "  Stashed leftover changes on $branch before retry." -Color DarkGray
    }

    $assignee = if ($env:GITHUB_ACTOR) { $env:GITHUB_ACTOR } else { '@me' }
    gh issue edit $Number --repo $KanbanRepo --add-assignee $assignee 2>&1 | Out-Null
    Write-Log "  Branch $branch — ready." -Color DarkGray
    return $branch
}

# ── Project board helpers ─────────────────────────────────────────────────────

$script:_CachedProjectId  = $null
$script:_CachedItems      = $null
$script:_ProjectIdFailed  = $false
$script:_ItemsFailed      = $false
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

# Retries transient GraphQL/5xx failures from `gh project ...` calls. GitHub's
# Projects v2 GraphQL endpoint occasionally returns "Something went wrong" — these
# clear within seconds.
function Invoke-GhProjectRetry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][scriptblock]$Block,
        [string]$Description = 'gh project',
        [int]$MaxAttempts = 3
    )
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $out = & $Block
        if ($LASTEXITCODE -eq 0) { return $out }
        $text = ($out | Out-String)
        $isTransient = $text -match 'GraphQL: Something went wrong|HTTP 5\d\d|Bad gateway|service unavailable|timeout|i/o timeout'
        if (-not $isTransient -or $attempt -eq $MaxAttempts) { return $out }
        $delayMs = [int](500 * [Math]::Pow(2, $attempt - 1))
        Write-Log "  ⚠️ $Description transient failure (attempt $attempt/$MaxAttempts) — retrying in ${delayMs}ms" -Color DarkYellow
        Start-Sleep -Milliseconds $delayMs
    }
}

function Get-ProjectId {
    if ($script:_CachedProjectId) { return $script:_CachedProjectId }
    if ($script:_ProjectIdFailed) { return $null }

    if ($env:KANBAN_PROJECT_ID) {
        # Use the setup-time resolved node ID — avoids a gh project list call every run.
        $script:_CachedProjectId = $env:KANBAN_PROJECT_ID
        return $script:_CachedProjectId
    }
    $owner = Get-ResolvedOwner
    if (-not $owner) { $script:_ProjectIdFailed = $true; return $null }
    $out = Invoke-GhProjectRetry -Description 'gh project list' -Block {
        gh project list --owner $owner --format json --jq `
            ".projects[] | select(.number == $((Get-BoardSettings).ProjectNumber)) | .id" 2>&1 | Out-String
    }
    if ($LASTEXITCODE -ne 0) {
        Write-Log "  ⚠️ gh project list failed: $($out.Trim())" -Color Yellow
        $script:_ProjectIdFailed = $true
        return $null
    }
    $script:_CachedProjectId = $out.Trim()
    return $script:_CachedProjectId
}

# Fetches all project items once per process and caches the result — one fetch
# serves every downstream lookup. $script:_CachedItems = $null means "not yet
# fetched"; an empty array means "fetched but board is empty". On failure the
# $script:_ItemsFailed flag short-circuits subsequent calls so one outage does
# not retrigger the 3-attempt retry per issue.
function Get-AllProjectItems {
    if ($null -ne $script:_CachedItems) { return $script:_CachedItems }
    if ($script:_ItemsFailed) { return $null }

    $owner = Get-ResolvedOwner
    if (-not $owner) { $script:_ItemsFailed = $true; return $null }
    $out = Invoke-GhProjectRetry -Description 'gh project item-list' -Block {
        gh project item-list (Get-BoardSettings).ProjectNumber --owner $owner --format json --limit 200 2>&1 | Out-String
    }
    if ($LASTEXITCODE -ne 0) {
        Write-Log "  ⚠️ gh project item-list failed: $($out.Trim())" -Color Yellow
        $script:_ItemsFailed = $true
        return $null
    }
    $parsed = $null
    try { $parsed = $out | ConvertFrom-Json } catch {
        Write-Log "  ⚠️ gh project item-list returned malformed JSON — skipping project-board ops this pass." -Color Yellow
        $script:_ItemsFailed = $true
        return $null
    }
    $script:_CachedItems = @($parsed.items)
    return $script:_CachedItems
}

function Get-ProjectStatus {
    param([int]$IssueNumber)
    $items = Get-AllProjectItems
    if ($null -eq $items) { return $null }
    $match = $items | Where-Object {
        $_.content.number -eq $IssueNumber -and $_.content.repository -eq $KanbanRepo
    } | Select-Object -First 1
    if (-not $match) { return $null }
    return $match.status
}

function Get-ProjectItemId {
    param([int]$IssueNumber)
    $items = Get-AllProjectItems
    if ($null -eq $items) { return $null }
    $match = $items | Where-Object {
        $_.content.number -eq $IssueNumber -and $_.content.repository -eq $KanbanRepo
    } | Select-Object -First 1
    if (-not $match) { return $null }
    return $match.id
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

function Move-ToLane {
    param([int]$IssueNumber, [string]$OptionId, [string]$LaneName)
    if (-not $OptionId) {
        Write-Log "  Lane option ID not configured for '$LaneName' — skipping. Run: pwsh -NoProfile -File .github/orchestrator/setup.ps1" -Color Yellow
        return
    }
    $itemId    = Get-ProjectItemId -IssueNumber $IssueNumber
    if (-not $itemId -and (Add-IssueToBoard -IssueNumber $IssueNumber)) {
        $itemId = Get-ProjectItemId -IssueNumber $IssueNumber
    }
    $projectId = Get-ProjectId
    if (-not $itemId -or -not $projectId) {
        Write-Log "  Could not resolve project item for issue #$IssueNumber — skipping lane move." -Color Yellow
        return
    }

    # Skip the GraphQL write when the lane is already correct — saves one item-edit
    # per Set-AgentState call in steady state, and avoids pointless mutations
    # during transient GraphQL outages.
    $current = Get-ProjectStatus -IssueNumber $IssueNumber
    if ($current -eq $LaneName) {
        Write-Log "  Issue #$IssueNumber already in lane $LaneName — skipping." -Color DarkGray
        return
    }

    $ghArgs = @('project','item-edit','--id',$itemId,'--field-id',(Get-BoardSettings).StatusFieldId,'--project-id',$projectId,'--single-select-option-id',$OptionId)
    $out = Invoke-GhProjectRetry -Description 'gh project item-edit' -Block {
        gh @ghArgs 2>&1 | Out-String
    }
    if ($LASTEXITCODE -ne 0) {
        Write-Log "  ⚠️ Lane move failed for issue #$IssueNumber → $LaneName : $($out.Trim())" -Color Yellow
    } else {
        Write-Log "  Issue #$IssueNumber → $LaneName" -Color DarkGray
        # Reflect the new lane in the cache so a subsequent same-pass call sees it.
        if ($null -ne $script:_CachedItems) {
            $cached = $script:_CachedItems | Where-Object {
                $_.content.number -eq $IssueNumber -and $_.content.repository -eq $KanbanRepo
            } | Select-Object -First 1
            # gh leaves `status` out of an item that has no Status yet, so add the key when missing.
            if ($cached) { $cached | Add-Member -NotePropertyName status -NotePropertyValue $LaneName -Force }
        }
    }
}

# An issue opened in the GitHub UI or through the API (intake, plan's child issues)
# is not on the board: every lane move would skip it and refine could not set its
# estimate. Add it once, and record it in the item cache so the
# same pass sees it (with empty estimate/priority, which refine then fills in).
# It lands in Backlog — not started: being refined, or waiting on the owner — so it
# is never an item without a Status, which board views can hide.
function Add-IssueToBoard {
    param([int]$IssueNumber)
    if (Get-ProjectItemId -IssueNumber $IssueNumber) { return $true }
    # Board unreadable (not configured, or item-list failed) — nothing to add to.
    $number = (Get-BoardSettings).ProjectNumber
    if ($number -le 0 -or $null -eq $script:_CachedItems) { return $false }
    $owner = Get-ResolvedOwner
    if (-not $owner) { return $false }

    $url = "https://github.com/$KanbanRepo/issues/$IssueNumber"
    $out = Invoke-GhProjectRetry -Description 'gh project item-add' -Block {
        gh project item-add $number --owner $owner --url $url --format json 2>&1 | Out-String
    }
    $itemId = $null
    if ($LASTEXITCODE -eq 0) { try { $itemId = ($out.Trim() | ConvertFrom-Json).id } catch {} }
    if (-not $itemId) {
        Write-Log "  ⚠️ Could not add issue #$IssueNumber to the project board: $($out.Trim())" -Color Yellow
        return $false
    }
    $script:_CachedItems = @($script:_CachedItems) + [pscustomobject]@{
        id       = $itemId
        content  = [pscustomobject]@{ number = $IssueNumber; repository = $KanbanRepo }
        status   = $null
        estimate = $null
        priority = $null
    }
    Write-Log "  Issue #$IssueNumber added to the project board." -Color DarkGray
    Move-ToLane -IssueNumber $IssueNumber -OptionId (Get-LaneOptionId -LaneName 'Backlog') -LaneName 'Backlog'
    return $true
}

# ── Project field helpers ─────────────────────────────────────────────────────

function Get-ProjectFieldValues {
    param([int]$IssueNumber)
    $items = Get-AllProjectItems
    if ($null -eq $items) { return $null }
    $match = $items | Where-Object {
        $_.content.number -eq $IssueNumber -and $_.content.repository -eq $KanbanRepo
    } | Select-Object -First 1
    if (-not $match) { return $null }
    return [pscustomobject]@{ estimate = $match.estimate; priority = $match.priority }
}

# The board option id of a priority on $PriorityScale; $null for any other value
# (an old P0 included), so nothing off the scale is ever set.
function Get-PriorityOptionId {
    param([string]$Priority)
    $value = $PriorityScale | Where-Object { $_ -ieq $Priority } | Select-Object -First 1
    if (-not $value) { return $null }
    $id = [System.Environment]::GetEnvironmentVariable("KANBAN_PRIORITY_OPT_$value")
    if ($id) { return $id }
    return $null
}

function Set-ProjectEstimate {
    param([int]$IssueNumber, [int]$Estimate)
    if ($Estimate -notin $EstimateScale) {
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
    $out = gh project item-edit --id $itemId --field-id $fieldId --project-id $projectId --number $Estimate 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Log "  ⚠️ Could not set Estimate field: $($out.Trim())" -Color Yellow
    } else {
        Write-Log "  Project field Estimate = $Estimate" -Color DarkGray
    }
}

function Set-ProjectPriority {
    param([int]$IssueNumber, [string]$Priority)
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
    $out = gh project item-edit --id $itemId --field-id $fieldId --project-id $projectId --single-select-option-id $optionId 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Log "  ⚠️ Could not set Priority field: $($out.Trim())" -Color Yellow
    } else {
        Write-Log "  Project field Priority = $Priority" -Color DarkGray
    }
}

# ── Code owners (written once by setup.ps1, #393) ────────────────────────────
# A project's .github/CODEOWNERS is written from GovernancePaths — the one list of
# governance paths — and never kept as a second hand-written list. Each entry is
# owned by the GitHub login of whoever runs setup. A GovernancePaths entry ending in
# `/*` is written as its folder: in CODEOWNERS `dir/*` covers only the files directly
# in dir, `dir/` covers everything below it. An existing file is never touched — the
# project owns it once it exists — except with -Force, which Initialize-Project uses
# to replace the template's own file in a copy it claims. Returns the path written,
# or $null when it wrote nothing.
function Write-CodeOwners {
    param([string]$Root = $_Root, [switch]$Force)
    $path = Join-Path $Root '.github/CODEOWNERS'
    if (-not $Force -and (Test-Path -LiteralPath $path)) {
        Write-Log "  .github/CODEOWNERS exists — left as it is." -Color DarkGray
        return $null
    }
    $login = "$(gh api user --jq '.login' 2>$null)".Trim()
    if ($LASTEXITCODE -ne 0 -or -not $login) {
        Write-Log "  ⚠️ Could not read your GitHub login (gh api user) — .github/CODEOWNERS not written. Re-run: pwsh -NoProfile -File .github/orchestrator/setup.ps1" -Color Yellow
        return $null
    }
    $lines = @(
        '# Written by .github/orchestrator/setup.ps1 from GovernancePaths in .github/orchestrator/lib/Config.ps1.'
        '# Edit freely — setup never overwrites this file once the project is its own.'
    )
    foreach ($entry in @($OrchestratorConfig.GovernancePaths)) {
        $pattern = if ($entry.EndsWith('/*')) { $entry.Substring(0, $entry.Length - 1) } else { $entry }
        $lines += "$pattern @$login"
    }
    $null = New-Item -ItemType Directory -Force -Path (Split-Path $path)
    Set-Content -LiteralPath $path -Value $lines -Encoding utf8NoBOM
    Write-Log "  ✅ Wrote .github/CODEOWNERS ($(@($OrchestratorConfig.GovernancePaths).Count) paths, owner @$login)" -Color Green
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
# writes the code owners, the name and description in pyproject.toml, the lock file's
# root package, the licence line and the project's README. Once claimed, a second run
# writes nothing. Returns $true when it claimed the copy.
function Initialize-Project {
    param([Parameter(Mandatory)][string]$Root)
    $slug = (Get-OrchestratorContext).Repo
    $json = gh api "repos/$slug" 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Log "  ⚠️ Could not read repos/$slug — no project file written: $($json.Trim())" -Color Yellow
        return $false
    }
    $repo = $json | ConvertFrom-Json
    if (-not $repo.template_repository) {
        Write-Log "  $slug was not created from a template — no project file written." -Color DarkGray
        return $false
    }
    $pyprojectPath = Join-Path $Root 'pyproject.toml'
    $pyproject = if (Test-Path -LiteralPath $pyprojectPath) { [IO.File]::ReadAllText($pyprojectPath) } else { '' }
    $template = $repo.template_repository.name
    $name = $repo.name
    $licencePath = Join-Path $Root 'LICENSE'
    $licence = if (Test-Path -LiteralPath $licencePath) { [IO.File]::ReadAllText($licencePath) } else { '' }
    # A project that keeps the template's name still matches the name marker after its
    # claim; its licence line then already names it, which the template's line (a
    # person) never does.
    $claimed = $licence -match ('(?m)^Copyright \(c\) \d+ ' + [regex]::Escape($name) + ' contributors\r?$')
    if ($pyproject -notmatch '(?m)^name = "([^"]*)"' -or $Matches[1] -ne $template -or $claimed) {
        Write-Log "  The project is already its own — no project file written." -Color DarkGray
        return $false
    }

    # The code owners first: without a login nothing is claimed, so a re-run does it all.
    if (-not (Write-CodeOwners -Root $Root -Force)) { return $false }

    $description = if ("$($repo.description)".Trim()) { "$($repo.description)".Trim() } else { 'Add your description here' }
    $tomlDescription = $description.Replace('\', '\\').Replace('"', '\"')
    # Literal replacements (a `$` in the text is not a substitution) and patterns that
    # stop before the line ending, so a CRLF checkout is written the same way.
    $literal = { param($text) [Text.RegularExpressions.MatchEvaluator] { param($m) $text }.GetNewClosure() }
    $pyproject = ([regex]'(?m)^name = "[^"\r\n]*"').Replace($pyproject, (& $literal "name = `"$name`""), 1)
    $pyproject = ([regex]'(?m)^description = "(?:[^"\\\r\n]|\\.)*"').Replace($pyproject, (& $literal "description = `"$tomlDescription`""), 1)
    Set-ProjectFile -Path $pyprojectPath -Content $pyproject

    # uv writes the root package under its normalised name (PEP 503).
    $lockPath = Join-Path $Root 'uv.lock'
    if (Test-Path -LiteralPath $lockPath) {
        $normal = { param($n) ($n.ToLowerInvariant() -replace '[-_.]+', '-') }
        $rootPackage = '(?m)^name = "' + [regex]::Escape((& $normal $template)) + '"(?=\r?\nversion = "[^"]*"\r?\nsource = \{ editable = "\." \})'
        Set-ProjectFile -Path $lockPath -Content ([regex]::Replace([IO.File]::ReadAllText($lockPath), $rootPackage, "name = `"$(& $normal $name)`""))
    }

    if ($licence) {
        $licence = ([regex]'(?m)^Copyright \(c\) [^\r\n]*').Replace($licence, (& $literal "Copyright (c) $((Get-Date).Year) $name contributors"), 1)
        Set-ProjectFile -Path $licencePath -Content $licence
    }

    Set-ProjectFile -Path (Join-Path $Root 'README.md') -Content (Get-ProjectReadme -Name $name -Description $description)
    Write-Log "  ✅ $name is its own: pyproject.toml, uv.lock, LICENSE, README.md and .github/CODEOWNERS written" -Color Green
    return $true
}

function Set-ProjectFile {
    param([string]$Path, [string]$Content)
    [IO.File]::WriteAllText($Path, $Content, [Text.UTF8Encoding]::new($false))
}

# The project's README: the one copy of its text. The template's own README is the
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
| ``src/`` | Application code: ``src/main.py`` (the server), ``src/config.py`` (typed settings from ``.env``), ``src/utils/`` (generic ``m_*.py`` modules) |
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

# One repository over REST: { Found; Repo; Error }. A 404 is Found = $false with no
# Error; any other failure keeps gh's message in Error.
function Read-RestRepository {
    param([Parameter(Mandatory)][string]$Slug)
    $out = gh api "repos/$Slug" 2>&1 | Out-String
    if ($LASTEXITCODE -eq 0) { return [pscustomobject]@{ Found = $true; Repo = ($out | ConvertFrom-Json); Error = '' } }
    $missing = $out -match '\(HTTP 404\)'
    return [pscustomobject]@{ Found = $false; Repo = $null; Error = $(if ($missing) { '' } else { $out.Trim() }) }
}

# What start.ps1 starts from, read without writing anything: { Stop; Template; Owner;
# Slug; Creator; Repository }. Creator is your gh login, read even when -Owner is given:
# start makes it a direct collaborator of the new repository (Add-ProjectCollaborator). Stop is '' when the start may go on, otherwise why it may not.
# The template is the repository of the run context when it is a template repository,
# otherwise the template it was created from (template_repository), so a project can
# start the next one; either way its is_template must be true. The new repository is
# <Owner>/<Name>, the Owner given or else your gh login, and that owner must be an
# organization (the orchestrator's GitHub App reaches no board on a user account):
# a fresh start needs the name free (404). -Resume needs it
# taken by a repository created from that same template, and returns it as Repository
# { Slug; CloneUrl; DefaultBranch }, the shape New-ProjectRepository returns.
function Get-ProjectStart {
    param([Parameter(Mandatory)][string]$Name, [string]$Owner = '', [switch]$Resume)
    $result = [pscustomobject]@{ Stop = ''; Template = ''; Owner = ''; Slug = ''; Creator = ''; Repository = $null }
    $stop = { param($Message) $result.Stop = $Message; return $result }

    $template = (Get-OrchestratorContext).Repo
    $read = Read-RestRepository -Slug $template
    if (-not $read.Found) { return & $stop "Could not read ${template}: $(if ($read.Error) { $read.Error } else { 'not found' })" }
    if (-not $read.Repo.is_template -and $read.Repo.template_repository) {
        $template = "$($read.Repo.template_repository.full_name)"
        $read = Read-RestRepository -Slug $template
        if (-not $read.Found) { return & $stop "Could not read the template ${template}: $(if ($read.Error) { $read.Error } else { 'not found' })" }
    }
    $result.Template = $template
    if (-not $read.Repo.is_template) { return & $stop "$template is not a template repository" }

    $creator = "$(gh api user --jq '.login' 2>$null)".Trim()
    if ($LASTEXITCODE -ne 0 -or -not $creator) { return & $stop 'Could not read your GitHub login (gh api user) — run gh auth login' }
    $result.Creator = $creator
    $owner = $Owner.Trim()
    if (-not $owner) { $owner = $creator }
    $result.Owner = $owner
    $result.Slug  = "$owner/$Name"
    # The orchestrator signs in as a GitHub App, which reaches only an organization's board.
    $type = Get-OwnerType -Owner $owner
    if ($type -ne 'Organization') {
        $what = if ($type) { "a $($type.ToLowerInvariant()) account" } else { 'not readable (gh api users/' + $owner + ')' }
        return & $stop ("$owner is $what — the orchestrator signs in as a GitHub App, which needs a repository " +
            "owned by an organization: pass -Owner <organization> (SECURITY.md § GitHub App)")
    }
    $target = Read-RestRepository -Slug $result.Slug
    if ($target.Error) { return & $stop "Could not read $($result.Slug): $($target.Error)" }
    if (-not $Resume) {
        if ($target.Found) { return & $stop "$($result.Slug) already exists" }
        return $result
    }
    if (-not $target.Found) { return & $stop "$($result.Slug) does not exist — start it without -Resume" }
    if ("$($target.Repo.template_repository.full_name)" -ne $template) {
        return & $stop "$($result.Slug) was not created from $template — -Resume finishes only a project this Command started"
    }
    # GitHub may still be generating it: the same bounded wait as a fresh start, so a
    # resume run too soon stops at step 1 rather than cloning an empty repository.
    $result.Repository = [pscustomobject]@{
        Slug = $result.Slug; CloneUrl = "$($target.Repo.clone_url)"; DefaultBranch = "$($target.Repo.default_branch)"
        Ready = (Wait-ProjectBranch -Slug $result.Slug -Branch "$($target.Repo.default_branch)")
    }
    return $result
}

# Makes -Login a direct admin collaborator of -Repo (REST PUT), so GitHub reports their
# issues and comments as COLLABORATOR — one of TrustedAuthors — even when their membership
# of the owning organization is private, which GitHub shows the public as CONTRIBUTOR.
# Safe to repeat. Returns { Added; Error }: an empty answer (GitHub's 204, a member of the
# organization or already a collaborator) is added; an invitation (201) or a refusal is
# not, with the reason in Error.
function Add-ProjectCollaborator {
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Login)
    $out = (gh api --method PUT "repos/$Repo/collaborators/$Login" -f permission=admin 2>&1 | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { return [pscustomobject]@{ Added = $false; Error = $out } }
    if (-not $out) { return [pscustomobject]@{ Added = $true; Error = '' } }
    $invitation = try { $out | ConvertFrom-Json } catch { $null }
    $reason = if ($invitation.id) { "GitHub sent $Login an invitation instead ($($invitation.html_url))" } else { "GitHub answered: $out" }
    return [pscustomobject]@{ Added = $false; Error = $reason }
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
    $body = [ordered]@{ owner = $Owner; name = $Name; description = $Description; private = [bool]$Private; include_all_branches = $false }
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

# The Actions secrets -Repo can read, by name only: its own and the ones its
# organization shares with it. A listing GitHub refuses (a user's repository has no
# organization) adds no name.
function Get-RepositorySecretNames {
    param([Parameter(Mandatory)][string]$Repo)
    $names = foreach ($listing in 'secrets', 'organization-secrets') {
        $out = @(gh api --paginate "repos/$Repo/actions/$listing" --jq '.secrets[].name' 2>$null)
        if ($LASTEXITCODE -eq 0) { $out }
    }
    return @($names | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Sort-Object -Unique)
}

# The Actions variables -Repo can read, by name only: its own and the ones its
# organization shares with it. A listing GitHub refuses adds no name.
function Get-RepositoryVariableNames {
    param([Parameter(Mandatory)][string]$Repo)
    $names = foreach ($listing in 'variables', 'organization-variables') {
        $out = @(gh api --paginate "repos/$Repo/actions/$listing" --jq '.variables[].name' 2>$null)
        if ($LASTEXITCODE -eq 0) { $out }
    }
    return @($names | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Sort-Object -Unique)
}

# What kind of account -Owner is, as REST says it: 'Organization' or 'User' ('' when unreadable).
function Get-OwnerType {
    param([Parameter(Mandatory)][string]$Owner)
    $type = "$(gh api "users/$Owner" --jq '.type' 2>$null)".Trim()
    if ($LASTEXITCODE -ne 0) { return '' }
    return $type
}
