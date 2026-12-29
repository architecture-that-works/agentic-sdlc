#Requires -Version 7.0
<#
    Decision table — the one retry of a `gh` call (#630). First: whether a call is tried
    again, and after how long (Get-GhRetryDelay) — read from the exit code alone, never
    from gh's wording. Then: Invoke-GhRetry on a scripted call that fails a given number
    of times, with Start-Sleep mocked so the back-off is recorded rather than waited,
    and Write-Log mocked so the retry line is checked: it ends with the last line the
    failed attempt printed.

    Each row runs in the module's scope with in-memory inputs; the Recovery journey
    follows the drain's calls through the same helper on the one fake gh.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
}

Describe 'Decision: a gh call is tried again, or returned' {
    It '<Case> → <Expected>' -ForEach @(
        @{ Case = 'a call that succeeded';          Attempt = 1; Exit = 0; Expected = $null }
        @{ Case = 'the first attempt failed';       Attempt = 1; Exit = 1; Expected = 10 }
        @{ Case = 'the second attempt failed';      Attempt = 2; Exit = 1; Expected = 30 }
        @{ Case = 'the last attempt failed';        Attempt = 3; Exit = 1; Expected = $null }
        @{ Case = 'a failure with any exit code';   Attempt = 1; Exit = 4; Expected = 10 }
    ) {
        InModuleScope Orchestrator -Parameters @{ Attempt = $Attempt; Exit = $Exit } {
            param($Attempt, $Exit)
            Get-GhRetryDelay -Attempt $Attempt -MaxAttempts 3 -ExitCode $Exit
        } | Should -Be $Expected
    }
}

Describe 'Decision: Invoke-GhRetry on a call that fails' {
    BeforeDiscovery {
        $unavailable = 'gh: Service Unavailable (HTTP 503)'
        $first  = '  ⚠️ a test call failed (attempt 1/3) — retrying in 10s'
        $second = '  ⚠️ a test call failed (attempt 2/3) — retrying in 30s'
        $record = [System.Management.Automation.ErrorRecord]::new(
            [System.Exception]::new('gh: Not Found (HTTP 404)'), 'gh', 'NotSpecified', $null)
    }

    # {n} in a string -Message is the attempt's number.
    It '<Case> → <Calls> call(s), exit <Exit>' -ForEach @(
        @{ Case = 'fails once, then succeeds';          Fails = 1;  Message = $unavailable;  Calls = 2; Exit = 0; Output = 'ok'; Sleeps = @(10); Logs = @("${first}: $unavailable") }
        @{ Case = 'fails every time';                   Fails = 99; Message = "$unavailable #{n}"; Calls = 3; Exit = 1; Output = "$unavailable #3"; Sleeps = @(10, 30); Logs = @("${first}: $unavailable #1", "${second}: $unavailable #2") }
        @{ Case = 'wording no pattern knows, then ok';  Fails = 1;  Message = 'weird: boom'; Calls = 2; Exit = 0; Output = 'ok'; Sleeps = @(10); Logs = @("${first}: weird: boom") }
        @{ Case = 'several lines in one string';        Fails = 1;  Message = "{`"message`":`"Not Found`"}`r`n  gh: Not Found (HTTP 404)  `r`n`r`n"; Calls = 2; Exit = 0; Output = 'ok'; Sleeps = @(10); Logs = @("${first}: gh: Not Found (HTTP 404)") }
        @{ Case = 'a list ending in an error record';   Fails = 1;  Message = @('{"message":"Not Found"}', $record); Calls = 2; Exit = 0; Output = 'ok'; Sleeps = @(10); Logs = @("${first}: gh: Not Found (HTTP 404)") }
        @{ Case = 'a call that prints nothing';         Fails = 1;  Message = $null;         Calls = 2; Exit = 0; Output = 'ok'; Sleeps = @(10); Logs = @($first) }
        @{ Case = 'a call that prints only blank lines'; Fails = 1; Message = "`r`n   `n";   Calls = 2; Exit = 0; Output = 'ok'; Sleeps = @(10); Logs = @($first) }
        @{ Case = 'a stop condition that holds after the second failure'; Fails = 99; Message = $unavailable; StopAt = 2; Calls = 2; Exit = 1; Output = $unavailable; Sleeps = @(10); Logs = @("${first}: $unavailable") }
        @{ Case = 'a stop condition on a call that succeeds';             Fails = 0;  Message = $unavailable; StopAt = 1; Calls = 1; Exit = 0; Output = 'ok'; Sleeps = @(); Logs = @() }
    ) {
        $result = InModuleScope Orchestrator -Parameters @{ Fails = $Fails; Message = $Message; StopAt = [int]$StopAt } {
            param($Fails, $Message, $StopAt)
            $script:retrySleeps = [System.Collections.Generic.List[int]]::new()
            $script:retryLogs   = [System.Collections.Generic.List[string]]::new()
            Mock Start-Sleep { $script:retrySleeps.Add([int]$Seconds) }
            Mock Write-Log { $script:retryLogs.Add($Message) }
            # Write-Log's own -Message hides the row's inside the mock, not inside the block.
            $printed = $Message
            $calls = @{ n = 0 }
            # The condition makes a call of its own, whose exit code must not become the result's.
            $stop = if ($StopAt) { @{ StopWhen = { $global:LASTEXITCODE = 0; $calls.n -ge $StopAt } } } else { @{} }
            $out = Invoke-GhRetry @stop -Description 'a test call' -Block {
                $calls.n++
                if ($calls.n -le $Fails) {
                    $global:LASTEXITCODE = 1
                    if ($printed -is [string]) { return $printed.Replace('{n}', "$($calls.n)") }
                    return $printed
                }
                $global:LASTEXITCODE = 0
                return 'ok'
            }
            [pscustomobject]@{ Out = $out; Exit = $LASTEXITCODE; Calls = $calls.n; Sleeps = @($script:retrySleeps); Logs = @($script:retryLogs) }
        }
        $result.Calls | Should -Be $Calls
        $result.Exit | Should -Be $Exit
        $result.Out | Should -Be $Output
        @($result.Sleeps) | Should -Be $Sleeps
        @($result.Logs) | Should -BeExactly $Logs
    }
}
