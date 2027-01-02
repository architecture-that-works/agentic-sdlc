#Requires -Version 7.0
<#
    Engine.ps1 — the one fake engine: it mocks Invoke-EngineTask, the only function that starts a model. Dot-source it.
    A test queues results per Task with Add-EngineResult, and each call takes the next one. A Task with nothing scripted fails the
    test, except EngineCheck, which answers that the engine is ready.
#>

function New-FakeEngine {
    $global:FakeEngine = @{
        Queues  = @{}
        Calls   = [System.Collections.Generic.List[object]]::new()
        Unknown = [System.Collections.Generic.List[string]]::new()
    }
    return $global:FakeEngine
}

function Install-FakeEngine {
    Mock Invoke-EngineTask -ModuleName Orchestrator -MockWith {
        Invoke-FakeEngineTask -Task $Task -Prompt $Prompt -Label $Label -Tools $Tools -MaxTurns $MaxTurns -Schema $Schema -OnToolCall $OnToolCall
    }
}

# -Edits are written to the working tree ($null deletes the file); -During then runs, for what someone else does meanwhile.
# -ResumeAt is the UTC time a usage_limit names; without it the engine named no time.
function Add-EngineResult {
    param(
        [Parameter(Mandatory)][ValidateSet('EngineCheck', 'Refine', 'Architect', 'Plan', 'ImplementLarge', 'ImplementSmall', 'Review')]
        [string]$Task,
        [ValidateSet('finished', 'max_turns', 'usage_limit', 'no_answer', 'failed')][string]$Outcome = 'finished',
        [string]$Reply = '',
        [string]$Output = '',
        $Answer = $null,
        [string[]]$RefusedEdits = @(),
        [hashtable]$Edits = @{},
        [object[]]$ToolCalls = @(),
        [scriptblock]$During = $null,
        $ResumeAt = $null
    )
    if ($null -ne $ResumeAt -and $Outcome -ne 'usage_limit') { throw "Add-EngineResult: -ResumeAt comes with -Outcome usage_limit ($Task)." }
    if (-not $global:FakeEngine.Queues.ContainsKey($Task)) {
        $global:FakeEngine.Queues[$Task] = [System.Collections.Generic.Queue[object]]::new()
    }
    $global:FakeEngine.Queues[$Task].Enqueue([pscustomobject]@{
        Outcome = $Outcome; Reply = $Reply; Output = $Output; Answer = $Answer
        RefusedEdits = $RefusedEdits; Edits = $Edits; ToolCalls = $ToolCalls; During = $During
        ResumeAt = if ($null -ne $ResumeAt) { ([datetime]$ResumeAt).ToUniversalTime() } else { $null }
    })
}

function Get-FakeEngineCalls {
    param([string]$Task = '')
    return @($global:FakeEngine.Calls | Where-Object { -not $Task -or $_.Task -eq $Task })
}

function Assert-FakeEngineClean {
    $problems = @($global:FakeEngine.Unknown)
    foreach ($task in $global:FakeEngine.Queues.Keys) {
        $left = $global:FakeEngine.Queues[$task].Count
        if ($left -gt 0) { $problems += "Task '$task': $left scripted result(s) never used" }
    }
    if ($problems.Count -gt 0) { throw "The fake engine:`n$($problems -join "`n")" }
}

function Invoke-FakeEngineTask {
    param([string]$Task, [string]$Prompt, [string]$Label, [string[]]$Tools, [int]$MaxTurns, [string]$Schema, [scriptblock]$OnToolCall)
    $engine = $global:FakeEngine
    if (-not $engine) { throw "The fake engine is not set up (New-FakeEngine) — Task '$Task'" }
    $engine.Calls.Add([pscustomobject]@{ Task = $Task; Label = $Label; Prompt = $Prompt; Tools = @($Tools | Where-Object { $_ }); MaxTurns = $MaxTurns; Schema = $Schema })

    $queue = $engine.Queues[$Task]
    if ($queue -and $queue.Count -gt 0) {
        $result = $queue.Dequeue()
    } elseif ($Task -eq 'EngineCheck') {
        $result = [pscustomobject]@{ Outcome = 'finished'; Reply = 'pong'; Output = ''; Answer = $null; RefusedEdits = @(); Edits = @{}; ToolCalls = @(); During = $null; ResumeAt = $null }
    } else {
        $message = "The fake engine has nothing scripted for Task '$Task' ($Label)."
        $engine.Unknown.Add($message)
        throw $message
    }

    foreach ($path in $result.Edits.Keys) {
        $full = Join-Path (Get-Location).ProviderPath $path
        if ($null -eq $result.Edits[$path]) { Remove-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue; continue }
        $null = New-Item -ItemType Directory -Force -Path (Split-Path $full)
        Set-Content -LiteralPath $full -Value $result.Edits[$path] -Encoding utf8NoBOM -NoNewline
    }
    if ($result.During) { $null = & $result.During }
    $called = [System.Collections.Generic.List[string]]::new()
    foreach ($call in @($result.ToolCalls | Where-Object { $_ })) {
        $called.Add("$($call.Name)")
        if ($OnToolCall) { $null = & $OnToolCall ([pscustomobject]@{ Name = "$($call.Name)"; Input = [pscustomobject]$call.Input }) }
    }

    # As the engine adapter ends a run whose result holds no checked answer.
    $outcome = $result.Outcome
    $cause   = switch ($outcome) {
        'finished'    { $null }
        'max_turns'   { "$Label ran out of turns" }
        'usage_limit' { "$Label hit the engine's usage limit (scripted)" }
        'no_answer'   { "$Label produced no checked answer (scripted)" }
        default       { "$Label failed (scripted)" }
    }
    if ($Schema -and $outcome -eq 'finished' -and $null -eq $result.Answer) {
        $outcome = 'no_answer'
        $cause   = "$Label produced no checked answer: the result holds no structured_output"
    }
    $finished = $outcome -eq 'finished'
    return [pscustomobject]@{
        Reply        = $result.Reply
        ToolsCalled  = $called.ToArray()
        Outcome      = $outcome
        RefusedEdits = @($result.RefusedEdits)
        Answer       = if ($Schema -and $finished) { $result.Answer } else { $null }
        Output       = $result.Output
        Cause        = $cause
        ResumeAt     = if ($outcome -eq 'usage_limit') { $result.ResumeAt } else { $null }
    }
}
