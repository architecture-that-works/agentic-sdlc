#Requires -Version 7.0
<#
    Cli.ps1 — a stand-in for the Claude CLI, for the tables of the engine adapter (engines/Claude.ps1). Dot-source it.
    The adapter runs for real here and starts a global `claude` function, which replays the scripted attempts; the last attempt
    repeats, and a retry's back-off is recorded rather than waited.
#>

# An attempt is @{ Lines; Result; Exit; Throw }; Result is the fields of the result event, printed after the Lines.
function New-FakeCli {
    param([object[]]$Attempts = @(@{ Lines = @(); Exit = 0 }))
    $replay = @(foreach ($a in $Attempts) {
        $lines = @($a.Lines) + @(if ($a.Result) { New-CliResult $a.Result })
        @{ Lines = @($lines | Where-Object { $null -ne $_ }); Exit = [int]$a.Exit; Throw = "$($a.Throw)" }
    })
    $global:FakeCli = @{
        Attempts = $replay
        Calls    = [System.Collections.Generic.List[object]]::new()
        Sleeps   = [System.Collections.Generic.List[int]]::new()
    }
    return $global:FakeCli
}

# What a child process started here would inherit.
function Get-WithheldInEnvironment {
    return @(Get-OrchestratorSecretNames -Withheld | Where-Object { Test-Path -LiteralPath "Env:$_" })
}

function Install-FakeCli {
    function global:claude {
        $prompt = @($input) -join "`n"
        $cli = $global:FakeCli
        $n = $cli.Calls.Count
        $cli.Calls.Add([pscustomobject]@{ Argv = @($args | ForEach-Object { "$_" }); Prompt = $prompt; Withheld = @(Get-WithheldInEnvironment) })
        $attempt = $cli.Attempts[[Math]::Min($n, $cli.Attempts.Count - 1)]
        if ($attempt.Throw) { throw $attempt.Throw }
        foreach ($line in @($attempt.Lines)) { $line }
        $global:LASTEXITCODE = [int]$attempt.Exit
    }
    Mock Start-Sleep -ModuleName Orchestrator -MockWith { $global:FakeCli.Sleeps.Add([int]$Seconds) }
}

function Remove-FakeCli {
    Remove-Item -LiteralPath function:global:claude -ErrorAction SilentlyContinue
}

function Get-FakeCliCalls { return @($global:FakeCli.Calls) }

function Get-FakeCliSleeps { return @($global:FakeCli.Sleeps) }

function Get-FakeCliFlag {
    param([Parameter(Mandatory)]$Call, [Parameter(Mandatory)][string]$Flag)
    $i = [array]::IndexOf([string[]]$Call.Argv, $Flag)
    if ($i -lt 0) { return $null }
    return $Call.Argv[$i + 1]
}

function Invoke-EngineAtSeam {
    param([Parameter(Mandatory)][hashtable]$Arguments)
    return & (Get-Module Orchestrator) { param($a) Invoke-EngineTask @a } $Arguments
}

# ── Event-stream lines, as the CLI prints them ───────────────────────────────

# Taken from the pattern the engine adapter recognises, never restated here. The CLI gives a reset time as an epoch after '|'.
function Get-CliUsageLimitText {
    param([datetime]$ResetsAt)
    $pattern = & (Get-Module Orchestrator) { $KanbanUsageLimitPattern }
    $wording = (($pattern -replace '^\(\?i\)', '') -split '\|')[0]
    if ($wording -notmatch $pattern -or $wording -match '[\\\[\](){}?*+^$]') {
        throw "Get-CliUsageLimitText: the adapter's first usage-limit wording '$wording' is not plain text."
    }
    $text = "Claude $wording"
    if ($PSBoundParameters.ContainsKey('ResetsAt')) {
        $text += "|$([DateTimeOffset]::new($ResetsAt.ToUniversalTime()).ToUnixTimeSeconds())"
    }
    return $text
}

function New-CliResult {
    param([hashtable]$Fields = @{})
    return (@{ type = 'result' } + $Fields | ConvertTo-Json -Depth 8 -Compress)
}

function New-CliAssistant {
    param([object[]]$Blocks)
    return (@{ type = 'assistant'; message = @{ content = @($Blocks) } } | ConvertTo-Json -Depth 8 -Compress)
}

function New-CliToolUse {
    param([Parameter(Mandatory)][string]$Name, [hashtable]$ToolInput = @{})
    return @{ type = 'tool_use'; id = $Name; name = $Name; input = $ToolInput }
}
