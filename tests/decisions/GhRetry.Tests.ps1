#Requires -Version 7.0
<#
    Decision table — the one retry of a `gh` call (#630). First: whether a call is tried
    again, and after how long (Get-GhRetryDelay) — read from the exit code alone, never
    from gh's wording. Then: Invoke-GhRetry on a scripted call that fails a given number
    of times, with Start-Sleep mocked so the back-off is recorded rather than waited.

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
    It '<Case> → <Calls> call(s), exit <Exit>' -ForEach @(
        @{ Case = 'fails once, then succeeds';          Fails = 1;  Message = 'gh: Service Unavailable (HTTP 503)'; Calls = 2; Exit = 0; Output = 'ok';                                  Sleeps = @(10) }
        @{ Case = 'fails every time';                   Fails = 99; Message = 'gh: Service Unavailable (HTTP 503)'; Calls = 3; Exit = 1; Output = 'gh: Service Unavailable (HTTP 503) #3'; Sleeps = @(10, 30) }
        @{ Case = 'wording no pattern knows, then ok';  Fails = 1;  Message = 'weird: boom';                        Calls = 2; Exit = 0; Output = 'ok';                                  Sleeps = @(10) }
    ) {
        $result = InModuleScope Orchestrator -Parameters @{ Fails = $Fails; Message = $Message } {
            param($Fails, $Message)
            $script:retrySleeps = [System.Collections.Generic.List[int]]::new()
            Mock Start-Sleep { $script:retrySleeps.Add([int]$Seconds) }
            $calls = @{ n = 0 }
            $out = Invoke-GhRetry -Description 'a test call' -Block {
                $calls.n++
                if ($calls.n -le $Fails) { $global:LASTEXITCODE = 1; return "$Message #$($calls.n)" }
                $global:LASTEXITCODE = 0
                return 'ok'
            }
            [pscustomobject]@{ Out = $out; Exit = $LASTEXITCODE; Calls = $calls.n; Sleeps = @($script:retrySleeps) }
        }
        $result.Calls | Should -Be $Calls
        $result.Exit | Should -Be $Exit
        $result.Out | Should -Be $Output
        @($result.Sleeps) | Should -Be $Sleeps
    }
}
