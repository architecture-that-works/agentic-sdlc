#Requires -Version 7.0
<#
    Util.ps1 — cross-cutting local utilities for the Kanban module.

    Logging, runtime detection, the orchestrator lock, the issue template
    reader (Get-IssueTemplate, Get-IssueHeadings) with its heading writers
    (Format-HeadingBlock, Add-MissingIssueHeadings) and the pull request template
    filler (Get-PullRequestTemplate, Format-PullRequestBody). These touch only the local
    filesystem / process environment (no gh); the engine ping goes through the
    engine adapter's Invoke-EngineTask. Loaded after Config.ps1
    (it reads $KanbanLogFile / $_Root from there).

    Every function is a pure decision or an edge (.agents/skills/implement/REFERENCE.md
    § Coding Principles 4). A decision's comment starts with "Decision:" (or "Pure:"),
    and a split one sits directly above the edge that calls it; it reaches no file,
    process, engine, clock or environment and logs nothing. Edges do the I/O and switch
    only on what a decision returned.
#>

# ── Logging ───────────────────────────────────────────────────────────────────

function Write-Log {
    param([string]$Message, [string]$Color = 'White')
    $ts    = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $entry = "[$ts] $Message"
    Write-Host $entry -ForegroundColor $Color
    $null  = New-Item -ItemType Directory -Force -Path (Split-Path $KanbanLogFile)
    Add-Content -Path $KanbanLogFile -Value $entry -ErrorAction SilentlyContinue
}

# ── Runtime detection ─────────────────────────────────────────────────────────
# Records *where* a transition was applied — laptop or GHA runner — for the
# issue-carried audit trail. A fixed label set keeps the schema stable.
# Decision: the runtime name from the GITHUB_ACTIONS environment value.
function Get-RuntimeFromEnv {
    param([string]$Value)
    if ($Value -eq 'true') { return 'github-actions' }
    return 'laptop'
}

function Get-RuntimeName {
    return Get-RuntimeFromEnv -Value $env:GITHUB_ACTIONS
}

# ── Secrets kept from agent-run code (#721) ───────────────────────────────────
# The engine, the full test run and local CI run what an agent chose or wrote, and a child
# process inherits this process's environment. A Withheld secret (lib/Config.ps1) is taken
# out of it while they run.

$script:WithheldSecretValues = @{}    # name → value, only while a block runs without them

# Runs the block with every withheld secret out of the process environment, and puts back
# the ones it took, also after a throw. The block's output and $LASTEXITCODE are kept. The
# block sees the locals here, so their names are its own.
function Invoke-WithoutWithheldSecrets {
    param([Parameter(Mandatory)][scriptblock]$WithheldBlock)
    $withheldTaken = @(Get-OrchestratorSecretNames -Withheld | Where-Object { Test-Path -LiteralPath "Env:$_" })
    try {
        foreach ($withheldName in $withheldTaken) {
            $script:WithheldSecretValues[$withheldName] = [Environment]::GetEnvironmentVariable($withheldName)
            Remove-Item -LiteralPath "Env:$withheldName"
        }
        & $WithheldBlock
    } finally {
        foreach ($withheldName in $withheldTaken) {
            [Environment]::SetEnvironmentVariable($withheldName, $script:WithheldSecretValues[$withheldName])
            $script:WithheldSecretValues.Remove($withheldName)
        }
    }
}

# The value of secret -Name for the orchestrator itself, also while it is withheld (a
# tool-call callback runs during the engine's run); $null when it is not set.
function Get-SecretValue {
    param([Parameter(Mandatory)][string]$Name)
    if ($script:WithheldSecretValues.ContainsKey($Name)) { return $script:WithheldSecretValues[$Name] }
    return [Environment]::GetEnvironmentVariable($Name)
}

# ── Orchestrator lock (prevents concurrent terminal instances) ────────────────

$OrchestratorLockFile = "$_Root\logs\orchestrator.lock"

# Decision: what the lock file says — 'free' (no lock file), 'corrupt' (a file that
# could not be read as a lock record), 'held' (its process still runs) or 'stale'.
function Get-LockStatus {
    param($Record = $null, [bool]$Unreadable, [bool]$Alive)
    if ($Unreadable)       { return 'corrupt' }
    if ($null -eq $Record) { return 'free' }
    if ($Alive)            { return 'held' }
    return 'stale'
}

function Acquire-OrchestratorLock {
    param([int]$IssueNumber)
    $null = New-Item -ItemType Directory -Force -Path (Split-Path $OrchestratorLockFile) -ErrorAction SilentlyContinue

    $record     = $null
    $unreadable = $false
    $alive      = $false
    if (Test-Path $OrchestratorLockFile) {
        try {
            $record = Get-Content $OrchestratorLockFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            $alive  = [bool](Get-Process -Id $record.pid -ErrorAction SilentlyContinue)
        } catch {
            $unreadable = $true
        }
    }

    switch (Get-LockStatus -Record $record -Unreadable $unreadable -Alive $alive) {
        'held' {
            Write-Log "  Lock held by PID $($record.pid) (issue #$($record.issue), started $($record.started))" -Color Yellow
            return $false
        }
        'stale' {
            Write-Log "  Removing stale lock (PID $($record.pid) no longer running)" -Color Yellow
            Remove-Item $OrchestratorLockFile -Force -ErrorAction SilentlyContinue
        }
        'corrupt' {
            Write-Log "  Removing corrupt lock file" -Color Yellow
            Remove-Item $OrchestratorLockFile -Force -ErrorAction SilentlyContinue
        }
    }

    @{ pid = $PID; issue = $IssueNumber; started = (Get-Date -Format 'o') } |
        ConvertTo-Json -Compress | Set-Content $OrchestratorLockFile -Encoding utf8 -NoNewline
    return $true
}

function Release-OrchestratorLock {
    Remove-Item $OrchestratorLockFile -Force -ErrorAction SilentlyContinue
}

# ── The issue template — the one place an issue's headings are written (#369) ──
# Refine's body check and heading gate and the epic child-issue body (Plan.ps1) all
# read the headings from here. A heading is a body line of the form
# `**<Name>**:`. There is no fallback: a missing template stops the run.

$KanbanIssueTemplatePath = '.github/ISSUE_TEMPLATE/issue.md'

# Decision: the headings of a template body in template order: { Name; Style }. Name
# is bare, without the bold markup. Style says how a section is written, read from the
# template itself:
#   inline    text follows the colon on the heading line
#   numbered  the next line starts with `1.`
#   checkbox  the next line starts with `- [ ]`
#   bullet    the next line starts with `-`
# A heading with neither text nor a list under it is inline.
function ConvertFrom-IssueTemplateHeadings {
    param([string]$Body)
    $lines    = @($Body -split "`n")
    $headings = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -notmatch '^\*\*([^*]+)\*\*:(.*)$') { continue }
        $name = $Matches[1].Trim()
        $rest = $Matches[2].Trim()
        $next = if ($i + 1 -lt $lines.Count) { $lines[$i + 1] } else { '' }
        $style = if ($rest)                          { 'inline' }
                 elseif ($next -match '^\s*\d+\.\s') { 'numbered' }
                 elseif ($next -match '^\s*- \[[ xX]\]') { 'checkbox' }
                 elseif ($next -match '^\s*[-*]\s')  { 'bullet' }
                 else                                { 'inline' }
        $headings.Add([pscustomobject]@{ Name = $name; Style = $style })
    }
    return $headings.ToArray()
}

# Decision: the template's body from its raw text — the text below its leading YAML
# front matter, or the whole text when it has none, trimmed. Throws, naming the file,
# when it holds no heading.
function ConvertTo-IssueTemplateBody {
    param([string]$Text)
    $text = $Text -replace "`r`n", "`n"
    if ($text -match '(?s)\A---\n.*?\n---(?:\n|\z)(.*)\z') { $text = $Matches[1] }
    $body = $text.Trim()
    if (-not @(ConvertFrom-IssueTemplateHeadings -Body $body)) {
        throw "The issue template $KanbanIssueTemplatePath holds no heading (a line such as '**<Name>**: ...')."
    }
    return $body
}

# The template's body (ConvertTo-IssueTemplateBody). Throws, naming the file, when it
# is missing or holds no heading. Never returns $null. -Root is the repository whose
# template is read.
function Get-IssueTemplate {
    param([string]$Root = $_Root)
    $path = Join-Path $Root $KanbanIssueTemplatePath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "The issue template $KanbanIssueTemplatePath is missing. It gives every issue its headings; restore it before running the orchestrator."
    }
    return ConvertTo-IssueTemplateBody -Text "$(Get-Content -LiteralPath $path -Raw)"
}

# The template's headings in template order (ConvertFrom-IssueTemplateHeadings).
function Get-IssueHeadings {
    param([string]$Root = $_Root)
    return ConvertFrom-IssueTemplateHeadings -Body (Get-IssueTemplate -Root $Root)
}

# The line written under a heading that has no text yet.
$KanbanHeadingPlaceholder = '_(not yet stated)_'

# Pure: one heading block in the template's style — `**Name**: text` for an inline
# heading, otherwise `**Name**:` and one numbered, `- [ ]` or `-` line per item. A
# heading with no item gets the placeholder line. -Heading is one Get-IssueHeadings
# entry; the lines come back joined with newlines, no trailing newline. Refine's
# heading gate and plan's child issues both write a heading through here.
function Format-HeadingBlock {
    param([Parameter(Mandatory)]$Heading, [string[]]$Items = @())
    $items = @($Items | Where-Object { $null -ne $_ -and "$_".Trim() } | ForEach-Object { "$_".Trim() })
    if ($Heading.Style -eq 'inline') {
        $text = if ($items.Count -gt 0) { $items -join ' ' } else { $KanbanHeadingPlaceholder }
        return "**$($Heading.Name)**: $text"
    }
    if ($items.Count -eq 0) { $items = @($KanbanHeadingPlaceholder) }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("**$($Heading.Name)**:")
    for ($i = 0; $i -lt $items.Count; $i++) {
        $lines.Add($(switch ($Heading.Style) {
            'numbered' { "$($i + 1). $($items[$i])" }
            'checkbox' { "- [ ] $($items[$i])" }
            default    { "- $($items[$i])" }
        }))
    }
    return $lines -join "`n"
}

# Pure: the body with every template heading it lacks added, each as an empty block
# (Format-HeadingBlock, the placeholder line) in template order: before the next
# template heading the body has, or when it has none after it, at the end of the
# owner's text — before the first section the orchestrator writes (a
# `<!-- <NAME>:BEGIN -->` line, such as the carrier), or after the body. A body
# holds a heading when it carries `**<Name>**`, the test refine reads it with. A body
# that already holds every heading comes back unchanged. This is refine's gate for the
# issue format, whatever wrote the body (#539).
function Add-MissingIssueHeadings {
    param([string]$Body = '', [Parameter(Mandatory)][object[]]$Headings)
    $has = { param($name, $text) $text -match [regex]::Escape("**$name**") }
    if (-not @($Headings | Where-Object { -not (& $has $_.Name $Body) })) { return $Body }

    $text = "$Body" -replace "`r`n", "`n"
    for ($h = 0; $h -lt $Headings.Count; $h++) {
        $heading = $Headings[$h]
        if (& $has $heading.Name $text) { continue }
        $block = Format-HeadingBlock -Heading $heading
        # The first later template heading the body already has, at the start of a line.
        $at = -1
        foreach ($later in @($Headings | Select-Object -Skip ($h + 1))) {
            $m = [regex]::Match($text, '(?m)^\*\*' + [regex]::Escape($later.Name) + '\*\*')
            if ($m.Success) { $at = $m.Index; break }
        }
        if ($at -lt 0) {
            $section = [regex]::Match($text, '(?m)^<!-- [A-Z][A-Z-]*:BEGIN -->')
            if ($section.Success) {
                $head = $text.Substring(0, $section.Index).TrimEnd()
                $text = $(if ($head) { "$head`n" } else { '' }) + "$block`n" + $text.Substring($section.Index)
                continue
            }
        }
        $text = if ($at -ge 0) {
            $text.Substring(0, $at) + "$block`n" + $text.Substring($at)
        } elseif ($text.Trim()) {
            "$($text.TrimEnd())`n$block"
        } else {
            $block
        }
    }
    return $text
}

# Pure: where each list section of a body sits — one { Name; Start; End } per template
# heading whose style is numbered, checkbox or bullet and that the body holds as a
# `**<Name>**:` line. Start and End are 0-based indexes into the body's lines (split on
# LF; a trailing CR stays on its line) and bound the section's item lines inclusively:
# from the line after the heading to the line before the next template heading or the
# first section the orchestrator writes (a `<!-- <NAME>:BEGIN -->` line), whichever
# comes first. An empty section has End = Start - 1. Inline headings (text on the
# heading line) never get a range.
function Get-IssueSectionLines {
    param([string]$Body = '', [Parameter(Mandatory)][object[]]$Headings)
    $lines   = @("$Body" -split "`n" | ForEach-Object { $_.TrimEnd("`r") })
    $names   = @($Headings | ForEach-Object { [regex]::Escape($_.Name) })
    $anyHead = '^\*\*(?:' + ($names -join '|') + ')\*\*:'
    $ranges  = [System.Collections.Generic.List[object]]::new()
    foreach ($heading in @($Headings | Where-Object { $_.Style -in 'numbered', 'checkbox', 'bullet' })) {
        $own = '^\*\*' + [regex]::Escape($heading.Name) + '\*\*:\s*$'
        $at  = -1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^<!-- [A-Z][A-Z-]*:BEGIN -->') { break }
            if ($lines[$i] -match $own) { $at = $i; break }
        }
        if ($at -lt 0) { continue }
        $end = $at
        for ($i = $at + 1; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match $anyHead -or $lines[$i] -match '^<!-- [A-Z][A-Z-]*:BEGIN -->') { break }
            $end = $i
        }
        $ranges.Add([pscustomobject]@{ Name = $heading.Name; Start = $at + 1; End = $end })
    }
    return $ranges.ToArray()
}

# Pure: the acceptance criteria of a body as text, one per checkbox item in order — the
# items of the template's checkbox section, a wrapped item joined into one line, the
# placeholder left out. Empty when the body has no such section or no checkbox in it.
function Get-IssueCriteria {
    param([string]$Body = '', [Parameter(Mandatory)][object[]]$Headings)
    $lines    = @("$Body" -split "`n" | ForEach-Object { $_.TrimEnd("`r") })
    $checkbox = @($Headings | Where-Object { $_.Style -eq 'checkbox' } | ForEach-Object { $_.Name })
    $items    = [System.Collections.Generic.List[string]]::new()
    foreach ($range in @(Get-IssueSectionLines -Body $Body -Headings $Headings | Where-Object { $_.Name -in $checkbox })) {
        $open = $false
        for ($i = $range.Start; $i -le $range.End; $i++) {
            if ($lines[$i] -match '^\s*[-*] \[[ xX]\]\s+(.+)$') { $items.Add($Matches[1].Trim()); $open = $true }
            elseif ($open -and $lines[$i] -match '^\s+(\S.*)$') { $items[$items.Count - 1] += " $($Matches[1].Trim())" }
            else { $open = $false }
        }
    }
    return @($items | Where-Object { $_ -ne $KanbanHeadingPlaceholder })
}

# ── The pull request template — the one place a PR's sections are written (#375) ──
# Invoke-CommitAndPR fills it from the round's facts on every round. A section is a
# `## <Name>` line; the names below say which fact goes under which section, and are
# never written here as headings. Every HTML comment is guidance for a person and is
# left out. There is no fallback: a missing or unfillable template stops the round.

$KanbanPullRequestTemplatePath = '.github/PULL_REQUEST_TEMPLATE.md'
$KanbanPullRequestSections     = [ordered]@{
    'Summary'           = 'Implemented'
    'Left undone'       = 'LeftUndone'
    'Issues discovered' = 'IssuesDiscovered'
    'Validation'        = 'Commands'
}

# The template's text. Throws, naming the file, when it is missing.
function Get-PullRequestTemplate {
    param([string]$Root = $_Root)
    $path = Join-Path $Root $KanbanPullRequestTemplatePath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "The pull request template $KanbanPullRequestTemplatePath is missing. It gives every pull request its sections; restore it before running the orchestrator."
    }
    return "$(Get-Content -LiteralPath $path -Raw)"
}

# Pure: one list of the implementing agent's closing note as `- <item>` lines, in
# order, every item kept; '' for an empty list. Shared by the 🤖 Implementation record
# and the pull request description (#418).
function Format-NoteItems {
    param([string[]]$Items)
    return (@($Items | Where-Object { "$_".Trim() }) | ForEach-Object { "- $("$_".Trim())" }) -join "`n"
}

# Pure: the discovered items of the closing note ({ item; ending; outcome }) as the texts
# Format-NoteItems lists, the ending in front: `**<ending>** — <item>: <outcome>`. Shared by
# the 🤖 Implementation record and the pull request description (#751).
function Format-DiscoveredItems {
    param([object[]]$Items = @())
    return @($Items | Where-Object { $_ } | ForEach-Object { "**$($_.ending)** — $($_.item): $($_.outcome)" })
}

# Pure: the pull request description built from the template. The template's sections
# keep their order; under each goes its fact (a closing-note list as one `- <item>`
# line per item, a discovered item with its ending in front; an empty one becomes `none`), and under the Validation section one
# line per command, in the order run. Each deviation from Architecture Impact
# § Placement is one more Issues discovered item,
# `- Placement deviation: <logic> → `<file>` (<row>): <reason>`, which review judges.
# It is an item, not a section, so a template the running orchestrator cannot fill is
# never needed to carry it (#535). The template's
# `Closes #` line becomes `Closes #<Number>`, the last line. Throws on a level-2
# heading it cannot fill, naming it, and on a template without a `Closes #` line.
function Format-PullRequestBody {
    param(
        [string]$Template,
        [int]$Number,
        [string[]]$Implemented = @(),
        [string[]]$LeftUndone = @(),
        [object[]]$IssuesDiscovered = @(),
        [array]$PlacementDeviations = @(),
        [array]$Commands = @()
    )
    $commandLines = @($Commands | Where-Object { $_ } | ForEach-Object { "- ``$($_.Name)`` → $($_.Exit)" })
    $deviations   = @($PlacementDeviations | Where-Object { $_ } | ForEach-Object {
        "Placement deviation: $($_.logic) → ``$($_.file)`` ($($_.module_map_row)): $($_.reason)"
    })
    $facts = @{
        Implemented      = Format-NoteItems -Items $Implemented
        LeftUndone       = Format-NoteItems -Items $LeftUndone
        IssuesDiscovered = Format-NoteItems -Items (@(Format-DiscoveredItems -Items $IssuesDiscovered) + $deviations)
        Commands         = ($commandLines -join "`n")
    }

    $text   = ("$Template" -replace "`r`n", "`n") -replace '(?s)<!--.*?-->', ''
    $out    = [System.Collections.Generic.List[string]]::new()
    $inside = $false
    $closes = $false
    foreach ($line in ($text -split "`n")) {
        if ($line -match '^##\s+(.+?)[\s#]*$') {
            $name = $Matches[1]
            if (-not $KanbanPullRequestSections.Contains($name)) {
                throw "The pull request template $KanbanPullRequestTemplatePath has a section the orchestrator cannot fill: '$name'. Its sections are $(($KanbanPullRequestSections.Keys | ForEach-Object { "'$_'" }) -join ', ')."
            }
            $value = "$($facts[$KanbanPullRequestSections[$name]])".Trim()
            if (-not $value) { $value = 'none' }
            $out.Add($line.TrimEnd()); $out.Add(''); $out.Add($value); $out.Add('')
            $inside = $true
            continue
        }
        if ($line -match '^\s*Closes\s+#') { $closes = $true; break }
        # The template's own text under a section is replaced by the fact; text above
        # the first section is kept.
        if (-not $inside) { $out.Add($line.TrimEnd()) }
    }
    if (-not $closes) {
        throw "The pull request template $KanbanPullRequestTemplatePath has no 'Closes #' line; it must end with one."
    }

    $body = ($out -join "`n") -replace "\n{3,}", "`n`n"
    return "$($body.Trim())`n`nCloses #$Number".TrimStart()
}

# ── Procedure-derivation from the agent's tool calls ─────────────────────────
# Pure function: inspects the tool calls the engine reported ({ Name; Input }, as
# Invoke-EngineTask hands them to its -OnToolCall callback) and returns four
# booleans that describe what the agent did (read which files, ran pytest).
# Used by Invoke-Develop to build the Procedure: line in the Implementation comment.
function Get-ProcedureRecord {
    param([array]$ToolCalls)
    $agentsMdRead  = $false
    $contextMdRead = $false
    $skillRead     = $false
    $pytestRun     = $false

    foreach ($call in @($ToolCalls | Where-Object { $_ })) {
        if ($call.Name -eq 'Read') {
            $fp = "$($call.Input.file_path)"
            if ($fp -match '(^|[/\\])AGENTS\.md$')                      { $agentsMdRead  = $true }
            if ($fp -match '(^|[/\\])CONTEXT\.md$')                     { $contextMdRead = $true }
            if ($fp -match '(^|[/\\])\.agents[/\\]skills[/\\]')          { $skillRead     = $true }
        }
        if ($call.Name -eq 'Bash' -and "$($call.Input.command)" -match 'pytest') {
            $pytestRun = $true
        }
    }

    return [pscustomobject]@{
        agentsMdRead  = $agentsMdRead
        contextMdRead = $contextMdRead
        skillRead     = $skillRead
        pytestRun     = $pytestRun
    }
}

# ── The error block of a failure comment ─────────────────────────────────────
# Every failure comment (Tests Failing, Implement Failed, Failed — needs you, Failed
# after N attempts, Orchestrator Error) carries the raw failure output trimmed, verbatim
# and in full, in one fenced block — so the next attempt and the owner read the whole
# run. Starts no process; blank output gives no block (#467).
function Format-ErrorBlock {
    param([string]$Raw)
    if (-not $Raw.Trim()) { return '' }
    return "``````text`n$($Raw.Trim())`n``````"
}

# ── Engine readiness and the usage limit ─────────────────────────────────────
# When the engine refuses because the subscription's usage allowance is spent, the
# work is paused (agent:paused) and resumed by orchestrator.yml's hourly resume job — never
# counted as a failed attempt. The engine adapter alone reads the engine's wording
# and reports it as Outcome 'usage_limit' with the time it says work may resume
# (ResumeAt); a stage raises that outcome (Stop-StageOnUsageLimit, lib/Config.ps1).
# How long to wait is the orchestrator's: Get-PauseUntil.

# Decision: the UTC time a paused issue resumes, from the engine's -ResumeAt ($null
# when the engine named none): one hour from -Now when there is none, and never later
# than -MaxPauseHours from -Now.
function Get-PauseTime {
    param($ResumeAt = $null, [datetime]$Now, $MaxPauseHours)
    $until = if ($ResumeAt) { ([datetime]$ResumeAt).ToUniversalTime() } else { $Now.AddHours(1) }
    $cap   = $Now.AddHours($MaxPauseHours)
    if ($until -gt $cap) { $until = $cap }
    return $until
}

# Get-PauseTime from now (unless -Now is given) and $OrchestratorConfig.MaxPauseHours.
function Get-PauseUntil {
    param($ResumeAt = $null, [datetime]$Now = (Get-Date).ToUniversalTime())
    return Get-PauseTime -ResumeAt $ResumeAt -Now $Now -MaxPauseHours $OrchestratorConfig.MaxPauseHours
}

# One tiny call to the configured engine (the EngineCheck task): { Outcome; ResumeAt;
# Output } — the engine's Outcome, the resume time on 'usage_limit', and the text it
# gave back. A CLI that cannot run reads as 'failed', never a throw.
function Invoke-EngineCheck {
    try {
        $run = Invoke-EngineTask -Task 'EngineCheck' -Prompt 'ping' -Label 'Engine check'
        $out = (@($run.Output, $run.Reply, $run.Cause) | Where-Object { "$_".Trim() }) -join "`n"
        return [pscustomobject]@{ Outcome = "$($run.Outcome)"; ResumeAt = $run.ResumeAt; Output = $out }
    } catch {
        return [pscustomobject]@{ Outcome = 'failed'; ResumeAt = $null; Output = "$_" }
    }
}

# Decision: what the engine check's Outcome means for the run — 'ready' (finished),
# 'paused' (usage_limit) or 'failed' (any other ending).
function Get-EngineReadiness {
    param([string]$Outcome)
    if ($Outcome -eq 'usage_limit') { return 'paused' }
    if ($Outcome -eq 'finished')    { return 'ready' }
    return 'failed'
}

# Fails fast before any stage runs, with one engine call. A spent allowance ends the
# check on the stage outcome usage_limit (Stop-Stage), so the orchestrator pauses the
# issue; any other ending but 'finished' stops the run.
function Assert-EngineReady {
    $engine = (Get-OrchestratorContext).Engine
    Write-Log "  Verifying $engine authentication..." -Color DarkGray
    $check = Invoke-EngineCheck
    switch (Get-EngineReadiness -Outcome $check.Outcome) {
        'paused' { Stop-Stage -Outcome usage_limit -ResumeAt $check.ResumeAt -Message "The $engine usage limit is reached:`n$($check.Output)" }
        'failed' { throw "$engine authentication or execution failed:`n$($check.Output)" }
    }
}
