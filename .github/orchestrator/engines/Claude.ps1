#Requires -Version 7.0
<#
    Claude.ps1 — the Claude engine adapter. The one file that knows the Claude CLI.

    Invoke-EngineTask is the only function in the orchestrator that starts a model:
    every stage calls it with a task name and a prompt, never with a model or a CLI
    flag. It builds the CLI's arguments, reads its event stream and returns one
    engine-neutral object (see below). The commit-message generator and the
    usage-limit wording — the words and the reset time — also live here, since both
    are about this engine.

    A further engine adds its own adapter in engines/ with the same functions; the
    module loads the adapter the Engine setting names (Orchestrator.psm1).
    Depends only on Write-Log, Get-TaskModel and the engine settings table
    ($EngineConfig.EngineTaskMaxAttempts and .AllowedWebDomains, lib/EngineConfig.ps1).
#>

# How this engine words a spent usage allowance (#229). Spend and session limits
# are how Claude words a spent subscription allowance; "hit your … limit" allows a
# few words between ("hit your org's monthly spend limit", "hit your daily limit")
# but stays inside one sentence, so an unrelated "hit your" and a later "limit" in a
# long error log never pair up. The one definition, read by Invoke-EngineTask alone:
# a run that meets it ends on Outcome 'usage_limit', is not retried, and reports the
# reset time the engine names (Get-EngineResumeAt).
$KanbanUsageLimitPattern = '(?i)usage limit|limit reached|rate_limit_error|hit your\b[^.·\n]{0,40}?\blimit|spend limit|session limit'

# Pure: the UTC time this engine's usage-limit text -Text says work may resume, or
# $null when it names none. Claude reports it as an epoch after '|', or as "resets
# 3pm" / "resets at 15:30", taken as UTC (the runner's clock) — the next such time
# after -Now, which the caller passes in (a decision reads no clock). How long the
# orchestrator waits is its own (Get-PauseUntil, lib/Util.ps1).
function Get-EngineResumeAt {
    param([string]$Text, [Parameter(Mandatory)][datetime]$Now)
    if ($Text -match '\|(\d{10})\b') {
        return [DateTimeOffset]::FromUnixTimeSeconds([long]$Matches[1]).UtcDateTime
    }
    if ($Text -match '(?i)resets?\s+(?:at\s+)?(\d{1,2})(?::(\d{2}))?\s*(am|pm)?') {
        $h  = [int]$Matches[1]
        $m  = if ($Matches[2]) { [int]$Matches[2] } else { 0 }
        $ap = $Matches[3]
        if ($ap -ieq 'pm' -and $h -lt 12) { $h += 12 }
        if ($ap -ieq 'am' -and $h -eq 12) { $h = 0 }
        if ($h -le 23 -and $m -le 59) {
            $at = [datetime]::SpecifyKind($Now.Date, 'Utc').AddHours($h).AddMinutes($m)
            if ($at -le $Now) { $at = $at.AddDays(1) }
            return $at
        }
    }
    return $null
}

# Pure: formats a single tool call for terminal display.
function Format-ToolLine {
    param([string]$Name, $ToolInput)
    switch ($Name) {
        'Read'  { "📖 Read:  $($ToolInput.file_path)" }
        'Write' { "✏️  Write: $($ToolInput.file_path)" }
        'Edit'  { "✏️  Edit:  $($ToolInput.file_path)" }
        'Glob'  { "🔍 Glob:  $($ToolInput.pattern)" }
        'Grep'  { "🔍 Grep:  $($ToolInput.pattern)" }
        'Bash'  { "⚡ Bash:  $([string]$ToolInput.command -replace '\r?\n.*','' -replace '\s+',' ')" }
        default { "🔧 $Name" }
    }
}

# The CLI prints a workspace-trust warning to stderr when .claude/settings.json
# carries permissions.allow entries on an untrusted runner. Captured via 2>&1 it
# leaks into the output — and as the first line of a commit message it once became
# the squash-merge title on main. These known non-content lines are dropped; real
# errors are kept. Pure.
function Test-EngineNoiseLine {
    param([string]$Line)
    return ($Line -match 'permissions\.allow entries' -or $Line -match 'hasTrustDialogAccepted')
}

# Pure: the repo-relative paths of the file edits the engine refused (#346), unique
# and in order. Read only from what the engine reports — the permission_denials[] of
# its result event — never from the agent's prose. A denied tool that edits no file
# (a Bash command) is not an edit refusal. Claude Code refuses writes to its
# protected paths (.devcontainer/, .claude/, ...) in an unattended run whatever the
# allow rules say, so a retry cannot help.
function Get-RefusedEdits {
    param($ResultEvent, [string]$RepoRoot = '')
    if (-not $ResultEvent -or -not $ResultEvent.PSObject.Properties['permission_denials']) { return @() }

    $root  = "$RepoRoot".Replace('\', '/').TrimEnd('/')
    $paths = [System.Collections.Generic.List[string]]::new()
    foreach ($d in @($ResultEvent.permission_denials | Where-Object { $_ })) {
        if ("$($d.tool_name)" -notin @('Write', 'Edit', 'NotebookEdit')) { continue }
        $fp = "$($d.tool_input.file_path)"
        if (-not $fp) { $fp = "$($d.tool_input.notebook_path)" }
        if (-not $fp) { continue }
        $fp = $fp.Replace('\', '/')
        if ($root -and [System.IO.Path]::IsPathRooted($fp)) {
            $rel = [System.IO.Path]::GetRelativePath($root, $fp).Replace('\', '/')
            if (-not $rel.StartsWith('..')) { $fp = $rel }
        }
        $fp = $fp -replace '^\./', ''
        if (-not $paths.Contains($fp)) { $paths.Add($fp) }
    }
    return $paths.ToArray()
}

# Pure: the CLI's arguments for one call, and the budget text of its start log line.
# -Call is { Model; Tools; MaxTurns; Schema; AllowedWebDomains } — the settings are the
# caller's to read. MaxTurns is $null for a one-shot call, which runs with no tools.
# Returns { Args; Budget }.
#
# An agentic call can read the approved documentation sites (#432): WebFetch joins
# the tools that exist, and each host of the AllowedWebDomains setting is
# pre-approved as one WebFetch(domain:<host>) rule. No bare WebFetch is approved, so
# a fetch of any other site is refused (a permission denial, not a refused edit),
# and the run goes on. WebSearch is never given.
function Get-EngineCliArgs {
    param([Parameter(Mandatory)]$Call)

    $agentic     = $null -ne $Call.MaxTurns
    $callerTools = @($Call.Tools | Where-Object { $_ })
    $toolList    = ($callerTools -join ',')
    $allowList   = $toolList
    if ($agentic) {
        $toolList  = (@($callerTools) + 'WebFetch') -join ','
        $siteRules = @($Call.AllowedWebDomains | Where-Object { $_ } | ForEach-Object { "WebFetch(domain:$_)" })
        $allowList = (@($callerTools) + $siteRules) -join ','
    }

    # Every flag the CLI is started with is written here, and only here.
    $cliArgs = @('-p', '--model', $Call.Model, '--tools', $toolList)
    if ($agentic)      { $cliArgs += @('--allowedTools', $allowList, '--max-turns', "$($Call.MaxTurns)") }
    if ($Call.Schema)  { $cliArgs += @('--json-schema', $Call.Schema) }
    $cliArgs += @('--output-format', 'stream-json', '--verbose')

    $budget = if ($agentic) { "turns=$($Call.MaxTurns) tools=$(if ($toolList) { $toolList } else { 'none' })" } else { 'one-shot' }
    return [pscustomobject]@{ Args = $cliArgs; Budget = $budget }
}

# Pure: how to read one raw line of the CLI's output. Returns
# { Kind; Text; Blocks; IsResult; Event }:
#   Kind 'noise'   a blank line or a known non-content line — dropped
#        'output'  plain text, not an event — Text is the line
#        'event'   a JSON event — Blocks are its text and tool items in order:
#                  { Type 'text'; Text } or { Type 'tool'; Name; Input; Line }, Line
#                  being the display line, $null when the call has no input to show.
#                  The engine's StructuredOutput is how it returns a checked answer,
#                  not a tool the agent chose: it is no block. IsResult marks the
#                  result event.
function Get-EngineLineReading {
    param([string]$Line)

    $reading = @{ Kind = 'noise'; Text = $null; Blocks = @(); IsResult = $false; Event = $null }
    if (Test-EngineNoiseLine -Line $Line) { return [pscustomobject]$reading }

    $ev = $null
    if ($Line -match '^\s*\{') {
        try { $ev = $Line | ConvertFrom-Json -ErrorAction Stop } catch { $ev = $null }
    }
    if ($null -eq $ev) {
        if ($Line.Trim()) { $reading.Kind = 'output'; $reading.Text = $Line }
        return [pscustomobject]$reading
    }

    $raw = if ($ev.PSObject.Properties['message'] -and $ev.message.content) { $ev.message.content }
           elseif ($ev.PSObject.Properties['content'] -and $ev.content) { $ev.content }
           else { @() }
    $blocks = [System.Collections.Generic.List[object]]::new()
    foreach ($block in @($raw | Where-Object { $_ })) {
        switch ($block.type) {
            'text' { $blocks.Add([pscustomobject]@{ Type = 'text'; Text = $block.text }) }
            'tool_use' {
                if ($block.name -eq 'StructuredOutput') { break }
                $shown = $null
                if ($block.input -and ($block.input.PSObject.Properties | Measure-Object).Count -gt 0) {
                    $shown = Format-ToolLine -Name $block.name -ToolInput $block.input
                }
                $blocks.Add([pscustomobject]@{ Type = 'tool'; Name = [string]$block.name; Input = $block.input; Line = $shown })
            }
        }
    }
    $reading.Kind     = 'event'
    $reading.Blocks   = $blocks.ToArray()
    $reading.IsResult = ($ev.type -eq 'result')
    $reading.Event    = $ev
    return [pscustomobject]$reading
}

# Edge: one run of the CLI — starts it, reads its event stream line by line, renders
# the tool calls and text as Get-EngineLineReading reads them, and calls -OnToolCall
# for each tool call as it streams. The CLI starts without the withheld secrets
# (Invoke-WithoutWithheldSecrets, lib/Util.ps1), so the agent never holds the board token.
function Invoke-EngineRun {
    param([string]$Prompt, [string[]]$CliArgs, [scriptblock]$OnToolCall)

    $tools  = [System.Collections.Generic.List[string]]::new()
    $output = [System.Collections.Generic.List[string]]::new()
    $state  = @{ Result = $null; Exit = 0; Thrown = $null }

    try {
        $global:LASTEXITCODE = 0
        Invoke-WithoutWithheldSecrets { $Prompt | claude @CliArgs 2>&1 | ForEach-Object {
            $reading = Get-EngineLineReading -Line ([string]$_)
            switch ($reading.Kind) {
                'noise'  { return }
                'output' {
                    Write-Host $reading.Text -ForegroundColor DarkGray
                    $output.Add($reading.Text)
                }
                'event' {
                    foreach ($block in $reading.Blocks) {
                        if ($block.Type -eq 'text') { Write-Host $block.Text -NoNewline; continue }
                        $tools.Add($block.Name)
                        if ($block.Line) { Write-Host "`n  $($block.Line)" -ForegroundColor DarkCyan }
                        if ($OnToolCall) {
                            # Whatever the callback writes is not the run's output.
                            $null = & $OnToolCall ([pscustomobject]@{ Name = $block.Name; Input = $block.Input })
                        }
                    }
                    if ($reading.IsResult) {
                        $state.Result = $reading.Event
                        Write-Host ''
                    }
                }
            }
        } | Out-Null }
        $state.Exit = $LASTEXITCODE
    } catch {
        # A CLI that cannot start at all (not installed, crashed in the shell).
        $state.Thrown = "$($_.Exception.Message)"
        $state.Exit   = if ($LASTEXITCODE) { $LASTEXITCODE } else { 1 }
    }

    return [pscustomobject]@{
        Result = $state.Result
        Exit   = $state.Exit
        Thrown = $state.Thrown
        Tools  = $tools.ToArray()
        Output = ($output -join "`n")
    }
}

# Pure: how one attempt ended. -Attempt is { Result; Exit; Thrown; Output; SchemaAsked;
# Label; MaxTurns; Number; MaxAttempts; Now } — the run's result event, exit code,
# thrown message and output text, and the call's own facts. Returns
# { Outcome; Cause; ResumeAt; Retry; BackoffSeconds }. A run that ends on its turn
# budget, a run without a checked answer, a CLI that cannot start and a spent usage
# allowance are not retried; any other non-zero exit is, up to MaxAttempts, 20s ×
# attempt apart. The usage-limit wording is read only from a run that neither
# succeeded, nor ended on its turn budget or without its checked answer.
function Get-EngineAttemptEnding {
    param([Parameter(Mandatory)]$Attempt)

    $result = $Attempt.Result
    $label  = $Attempt.Label
    $text   = "$($Attempt.Output)`n$(if ($result) { $result.result })"
    $end    = @{ Outcome = 'failed'; Cause = $null; ResumeAt = $null; Retry = $false; BackoffSeconds = 0 }

    if ($Attempt.Thrown) {
        $end.Cause = "the engine CLI could not run: $($Attempt.Thrown)"
        return [pscustomobject]$end
    }
    if ($result -and $result.subtype -eq 'error_max_turns') {
        $end.Outcome = 'max_turns'; $end.Cause = "$label ran out of turns ($($Attempt.MaxTurns))"
        return [pscustomobject]$end
    }
    if ($Attempt.SchemaAsked -and $result -and $result.subtype -eq 'error_max_structured_output_retries') {
        $end.Outcome = 'no_answer'; $end.Cause = "$label produced no checked answer: error_max_structured_output_retries"
        return [pscustomobject]$end
    }
    $succeeded = $result -and $result.subtype -eq 'success' -and -not $result.is_error
    if ($succeeded) {
        if ($Attempt.SchemaAsked -and $null -eq $result.structured_output) {
            $end.Outcome = 'no_answer'; $end.Cause = "$label produced no checked answer: the result holds no structured_output"
        } else {
            $end.Outcome = 'finished'
        }
        return [pscustomobject]$end
    }
    if ($text -match $KanbanUsageLimitPattern) {
        $end.Outcome  = 'usage_limit'
        $end.Cause    = "$label hit the engine's usage limit: $($text.Trim())"
        $end.ResumeAt = Get-EngineResumeAt -Text $text -Now $Attempt.Now
        return [pscustomobject]$end
    }
    if ($Attempt.Exit -eq 0) {
        $why = if ($result) { "the run ended with '$($result.subtype)'" } else { 'the engine gave no result' }
        $end.Cause = "${label}: $why"
        return [pscustomobject]$end
    }

    $end.Cause = "$label exited $($Attempt.Exit) after $($Attempt.Number) attempt(s)."
    if ($Attempt.Number -lt $Attempt.MaxAttempts) {
        $end.Retry          = $true
        $end.BackoffSeconds = 20 * $Attempt.Number
    }
    return [pscustomobject]$end
}

# Edge: runs the CLI up to -MaxAttempts times, as Get-EngineAttemptEnding says — logs
# a retry and sleeps the backoff, or stops. Returns { Run; Ending } of the last attempt.
function Invoke-EngineAttempts {
    param(
        [string]$Prompt, [string[]]$CliArgs, [scriptblock]$OnToolCall,
        [string]$Label, [int]$MaxTurns, [bool]$SchemaAsked, [int]$MaxAttempts
    )

    $run    = $null
    $ending = [pscustomobject]@{ Outcome = 'failed'; Cause = $null; ResumeAt = $null; Retry = $false; BackoffSeconds = 0 }
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $run    = Invoke-EngineRun -Prompt $Prompt -CliArgs $CliArgs -OnToolCall $OnToolCall
        $ending = Get-EngineAttemptEnding -Attempt ([pscustomobject]@{
            Result = $run.Result; Exit = $run.Exit; Thrown = $run.Thrown; Output = $run.Output
            SchemaAsked = $SchemaAsked; Label = $Label; MaxTurns = $MaxTurns
            Number = $attempt; MaxAttempts = $MaxAttempts; Now = (Get-Date).ToUniversalTime()
        })
        if (-not $ending.Retry) { break }
        Write-Log "  ⚠️ $Label exited $($run.Exit) (attempt $attempt/$MaxAttempts) — retrying in $($ending.BackoffSeconds)s (transient API error?)." -Color Yellow
        Start-Sleep -Seconds $ending.BackoffSeconds
    }
    return [pscustomobject]@{ Run = $run; Ending = $ending }
}

# Pure: the object Invoke-EngineTask returns, and the line it logs when it is done.
# -Done is { Run; Ending; SchemaAsked; Label; RepoRoot }. Returns
# { Value; LogText; LogColor }.
function Get-EngineTaskResult {
    param([Parameter(Mandatory)]$Done)

    $run         = $Done.Run
    $result      = $run.Result
    $outcome     = $Done.Ending.Outcome
    $cause       = $Done.Ending.Cause
    $toolsCalled = @($run.Tools)
    $value = [pscustomobject]@{
        Reply        = if ($result -and $null -ne $result.result) { "$($result.result)" } else { '' }
        ToolsCalled  = $toolsCalled
        Outcome      = $outcome
        RefusedEdits = @(Get-RefusedEdits -ResultEvent $result -RepoRoot $Done.RepoRoot)
        Answer       = if ($Done.SchemaAsked -and $outcome -eq 'finished') { $result.structured_output } else { $null }
        Output       = $run.Output
        Cause        = $cause
        ResumeAt     = $Done.Ending.ResumeAt
    }
    if ($outcome -eq 'finished') {
        return [pscustomobject]@{ Value = $value; LogText = "  ✓ $($Done.Label) — $($toolsCalled.Count) tool call(s)."; LogColor = 'DarkGray' }
    }
    return [pscustomobject]@{
        Value    = $value
        LogText  = "  ✗ $($Done.Label) — $outcome$(if ($cause) { ": $cause" })"
        LogColor = 'Yellow'
    }
}

# Edge: runs the attempts, then logs how the call ended and returns the task's object.
function Invoke-EngineCall {
    param(
        [string]$Prompt, [string[]]$CliArgs, [scriptblock]$OnToolCall,
        [string]$Label, [int]$MaxTurns, [bool]$SchemaAsked
    )

    $repoRoot = "$((Get-Location).ProviderPath)"
    $attempts = Invoke-EngineAttempts -Prompt $Prompt -CliArgs $CliArgs -OnToolCall $OnToolCall `
        -Label $Label -MaxTurns $MaxTurns -SchemaAsked $SchemaAsked -MaxAttempts $EngineConfig.EngineTaskMaxAttempts
    $done = Get-EngineTaskResult -Done ([pscustomobject]@{
        Run = $attempts.Run; Ending = $attempts.Ending; SchemaAsked = $SchemaAsked; Label = $Label; RepoRoot = $repoRoot
    })
    Write-Log $done.LogText -Color $done.LogColor
    return $done.Value
}

# Invoke-EngineTask — the one function that starts a model. An edge: it guards its
# arguments, reads the model and the web-domains setting, and hands the rest to the
# decisions above (Get-EngineCliArgs) and Invoke-EngineCall.
#
#   -Task      a TaskTiers key; the model is Get-TaskModel's answer for it, on the
#              Engine setting. A caller never passes a model or a CLI flag.
#   -Prompt    the prompt, piped to the CLI.
#   -Label     the name the run is logged under.
#   -Tools     agentic work: the tool set, used both as the tools that exist and as
#              the tools that are pre-approved; the adapter adds the web tool, bounded
#              to the AllowedWebDomains setting. Comes with -MaxTurns; a one-shot call
#              passes neither and runs with no tools at all.
#   -MaxTurns  agentic work: the turn budget.
#   -Schema    a checked answer: JSON Schema draft-07 text; the answer comes back in
#              Answer.
#   -OnToolCall  called once per tool call as it streams, with { Name; Input }.
#
# Returns { Reply; ToolsCalled; Outcome; RefusedEdits; Answer; Output; Cause; ResumeAt }:
#   Reply         the result event's final text
#   ToolsCalled   tool names in call order, without the engine's StructuredOutput
#   Outcome       how the run ended — every ending a caller treats differently:
#                   finished     the run succeeded (with its checked answer, if asked)
#                   max_turns    the run used its whole turn budget
#                   usage_limit  the engine's usage allowance is spent
#                   no_answer    a call for a checked answer ended without one
#                   failed       anything else
#   RefusedEdits  repo-relative paths of the Write/Edit/NotebookEdit calls refused
#   Answer        the checked answer when -Schema was passed, else $null
#   Output        the non-event text the CLI printed, noise stripped
#   Cause         why a run did not finish, for people, else $null — no caller
#                 decides anything from it
#   ResumeAt      on usage_limit, the UTC time the engine says work may resume
#                 ($null when it names none); else $null
#
# It never throws for a failed run; each caller decides what each Outcome means for
# its stage. Retries: see Get-EngineAttemptEnding; the attempts are the
# EngineTaskMaxAttempts setting (lib/EngineConfig.ps1).
function Invoke-EngineTask {
    param(
        [Parameter(Mandatory)][string]$Task,
        [Parameter(Mandatory)][string]$Prompt,
        [Parameter(Mandatory)][string]$Label,
        [string[]]$Tools,
        [int]$MaxTurns,
        [string]$Schema,
        [scriptblock]$OnToolCall
    )

    $agentic = $PSBoundParameters.ContainsKey('Tools')
    if ($agentic -ne $PSBoundParameters.ContainsKey('MaxTurns')) {
        throw "Invoke-EngineTask ($Label): -Tools and -MaxTurns come together — an agentic call passes both, a one-shot call neither."
    }
    if ($agentic -and $MaxTurns -le 0) {
        throw "Invoke-EngineTask ($Label): -MaxTurns must be a positive turn budget, got $MaxTurns."
    }

    $model = Get-TaskModel -Task $Task
    $cli   = Get-EngineCliArgs -Call ([pscustomobject]@{
        Model = $model; Tools = $Tools; Schema = $Schema
        MaxTurns = if ($agentic) { $MaxTurns } else { $null }
        AllowedWebDomains = $EngineConfig.AllowedWebDomains
    })
    Write-Log "  ▶ $Label — model=$model $($cli.Budget)" -Color DarkGray

    return Invoke-EngineCall -Prompt $Prompt -CliArgs $cli.Args -OnToolCall $OnToolCall `
        -Label $Label -MaxTurns $MaxTurns -SchemaAsked ([bool]$Schema)
}

# ── Commit message ────────────────────────────────────────────────────────────
#
# The rules of a commit message, written once (#417). The generator's prompt states
# them, every reply is checked against them, and the fallback meets them too. A pull
# request's title is the first line of the message, and a squash merge puts it on the
# default branch with " (#<pr>)" behind it; the limit is on the title.
#   Name   what a broken rule is called in a log
#   Text   the rule as the prompt states it; {0} is the caller's issue number
#   Broken { param($FirstLine, $Message, $Number) } — $true when the rule is broken
$CommitMessageTypes   = @('feat', 'fix', 'refactor', 'test', 'docs', 'chore', 'perf', 'ci', 'build', 'revert')
$CommitFirstLineLimit = 72
$CommitTrailerPattern = '(?im)^\s*(Co-Authored-By|Signed-off-by)\s*:'
$CommitMessageRules   = @(
    @{ Name = 'format'
       Text = "The first line is ``<type>(#{0}): <description>`` — <type> is one of $($CommitMessageTypes -join ', '); the scope is the issue number #{0}; the description is in the imperative mood."
       Broken = { param($FirstLine, $Message, $Number) $FirstLine -cnotmatch "^($($CommitMessageTypes -join '|'))\(#$Number\): \S" } }
    @{ Name = 'length'
       Text = "The whole first line is at most $CommitFirstLineLimit characters."
       Broken = { param($FirstLine, $Message, $Number) $FirstLine.Length -gt $CommitFirstLineLimit } }
    @{ Name = 'period'
       Text = 'The first line does not end with a period.'
       Broken = { param($FirstLine, $Message, $Number) $FirstLine.EndsWith('.') } }
    @{ Name = 'fence'
       Text = 'The message holds no markdown fence (```) — it is the message alone, with no explanation around it.'
       Broken = { param($FirstLine, $Message, $Number) $Message.Contains('```') } }
    @{ Name = 'trailer'
       Text = 'The message holds no Co-Authored-By or Signed-off-by trailer.'
       Broken = { param($FirstLine, $Message, $Number) $Message -match $CommitTrailerPattern } }
)

# Pure: the first rule -Message breaks, as { Name; Text } with the number filled in,
# or $null when it meets every rule.
function Get-CommitRuleBroken {
    param([AllowEmptyString()][string]$Message, [Parameter(Mandatory)][int]$Number)
    $first = @("$Message" -split '\r?\n')[0]
    foreach ($rule in $CommitMessageRules) {
        if (& $rule.Broken $first "$Message" $Number) {
            return [pscustomobject]@{ Name = $rule.Name; Text = ($rule.Text -f $Number) }
        }
    }
    return $null
}

# Pure: -Message without its Co-Authored-By and Signed-off-by lines, trimmed.
function Remove-CommitTrailers {
    param([AllowEmptyString()][string]$Message)
    $lines = @("$Message" -split '\r?\n' | Where-Object { $_ -notmatch $CommitTrailerPattern })
    return ($lines -join "`n").Trim()
}

# Pure: the message used when the engine gives none — `feat(#<Number>): <Title>`,
# the title cut at the last word boundary that keeps the line within the limit, with
# trailing spaces and periods removed. It meets every rule.
function Get-CommitFallback {
    param([Parameter(Mandatory)][int]$Number, [AllowEmptyString()][string]$Title)
    $prefix = "feat(#${Number}): "
    $room   = $CommitFirstLineLimit - $prefix.Length
    $text   = (("$Title" -replace '```', '') -replace '\s+', ' ').Trim().TrimEnd('.', ' ')
    if ($text.Length -gt $room) {
        $cut  = $text.Substring(0, $room + 1)
        $last = $cut.LastIndexOf(' ')
        $text = if ($last -gt 0) { $cut.Substring(0, $last) } else { $text.Substring(0, $room) }
        $text = $text.TrimEnd('.', ' ')
    }
    if (-not $text) { $text = "implement issue #$Number" }
    return "$prefix$text"
}

# Pure: the first prompt of the commit-message generator, stating every rule.
function Get-CommitPrompt {
    param([AllowEmptyString()][string]$Diff, [Parameter(Mandatory)][int]$Number)

    $rules = ($CommitMessageRules | ForEach-Object { "- $($_.Text -f $Number)" }) -join "`n"
    return @"
Generate a conventional commit message for the following staged diff of issue #$Number.

Rules:
$rules
- Add a blank line + body only if the change is complex or non-obvious.
- Return ONLY the commit message.

DIFF:
$Diff
"@
}

# Pure: the prompt that asks again — -Prompt, the -Broken rule ({ Name; Text }) and
# the -Message that broke it.
function Get-CommitReask {
    param([string]$Prompt, [Parameter(Mandatory)]$Broken, [string]$Message)
    return @"
$Prompt

Your previous reply broke this rule: $($Broken.Text)
Your previous reply was:
$Message

Write the commit message again, meeting every rule.
"@
}

# Pure: the verdict on one engine reply. -Reply is { Outcome; Reply; Number; Round;
# Prompt; Title }. Returns { Name; Message; Broken; NextAsk; Fallback }:
#   Name 'none'      the engine gave no message
#        'accepted'  Message meets every rule
#        'broken'    Message breaks the rule Broken; NextAsk asks again
# Fallback is the message to use when the engine's replies are spent.
function Get-CommitReplyVerdict {
    param([Parameter(Mandatory)]$Reply)

    $verdict = @{
        Name = 'none'; Message = $null; Broken = $null; NextAsk = $null
        Fallback = (Get-CommitFallback -Number $Reply.Number -Title $Reply.Title)
    }
    if ($Reply.Outcome -ne 'finished' -or -not "$($Reply.Reply)".Trim()) { return [pscustomobject]$verdict }

    $verdict.Message = Remove-CommitTrailers -Message $Reply.Reply
    $verdict.Broken  = Get-CommitRuleBroken -Message $verdict.Message -Number $Reply.Number
    if (-not $verdict.Broken) {
        $verdict.Name = 'accepted'
        return [pscustomobject]$verdict
    }
    $verdict.Name    = 'broken'
    $verdict.NextAsk = Get-CommitReask -Prompt $Reply.Prompt -Broken $verdict.Broken -Message $verdict.Message
    return [pscustomobject]$verdict
}

# Edge: asks the engine for the message up to twice, as Get-CommitReplyVerdict says.
function Invoke-CommitRounds {
    param([string]$Prompt, [int]$Number, [AllowEmptyString()][string]$Title)

    $ask = $Prompt
    for ($round = 1; $round -le 2; $round++) {
        $run = Invoke-EngineTask -Task 'CommitMessage' -Prompt $ask -Label 'Commit message'
        $verdict = Get-CommitReplyVerdict -Reply ([pscustomobject]@{
            Outcome = $run.Outcome; Reply = $run.Reply; Number = $Number; Round = $round; Prompt = $Prompt; Title = $Title
        })
        if ($verdict.Name -eq 'none') {
            Write-Log "  Engine gave no commit message — using the issue title fallback." -Color Yellow
            break
        }
        if ($verdict.Name -eq 'accepted') {
            Write-Log "  Commit message via the engine." -Color DarkGray
            return [pscustomobject]@{ Message = $verdict.Message; FromEngine = $true }
        }
        Write-Log "  Commit message breaks the rule '$($verdict.Broken.Name)' (reply $round of 2)." -Color Yellow
        $ask = $verdict.NextAsk
    }
    return [pscustomobject]@{ Message = $verdict.Fallback; FromEngine = $false }
}

# Commit message — the engine first, checked against the rules; asked once more,
# naming the broken rule, when a reply breaks one; the fallback otherwise.
# Returns { Message; FromEngine } — FromEngine says whether the engine wrote it.
# An edge: Get-CommitPrompt's text goes to Invoke-CommitRounds.
function Get-CommitMessage {
    param(
        [AllowEmptyString()][string]$Diff,
        [Parameter(Mandatory)][int]$Number,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Title
    )
    return Invoke-CommitRounds -Prompt (Get-CommitPrompt -Diff $Diff -Number $Number) -Number $Number -Title $Title
}
