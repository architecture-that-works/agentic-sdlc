#Requires -Version 7.0
<#
    Decision table — whether ship re-runs the failed jobs of a commit (#587). A failed
    verdict on the commit whose failure ship last reported (ci_failed_sha), not yet
    re-run (ci_rerun_sha), is re-run once; a first failure, a failure on another commit
    and a failure after the re-run are reported. Then the re-run comment: a signal, never
    an error note. Each row calls the decision in the module's scope with in-memory
    inputs; the Build journeys follow it end to end.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
}

Describe 'Decision: re-run the failed jobs of a commit, or report the failure' {
    It '<Case> → <Expected>' -ForEach @(
        @{ Case = 'a failure on the commit already reported, not yet re-run'; Sha = 'a1'; Reported = 'a1'; Rerun = '';   Expected = 'rerun' }
        @{ Case = 'a first failure (nothing reported)';                       Sha = 'a1'; Reported = '';   Rerun = '';   Expected = 'report' }
        @{ Case = 'a failure on another commit than the reported one';        Sha = 'b2'; Reported = 'a1'; Rerun = '';   Expected = 'report' }
        @{ Case = 'a failure after the re-run of the commit';                 Sha = 'a1'; Reported = 'a1'; Rerun = 'a1'; Expected = 'report' }
        @{ Case = 'a reported commit re-run on an earlier commit';            Sha = 'b2'; Reported = 'b2'; Rerun = 'a1'; Expected = 'rerun' }
        @{ Case = 'no commit';                                                Sha = '';   Reported = '';   Rerun = '';   Expected = 'report' }
    ) {
        $call = @{ Sha = $Sha; Reported = $Reported; Rerun = $Rerun }
        InModuleScope Orchestrator -Parameters $call { param($Sha, $Reported, $Rerun)
            Get-CIRerunDecision -Sha $Sha -ReportedSha $Reported -RerunSha $Rerun } | Should -Be $Expected
    }
}

Describe 'Decision: the re-run comment' {
    It 'is a signal naming the jobs and the commit, not an error note' {
        $body = InModuleScope Orchestrator { Format-CIRerunComment -Jobs @('eval', 'test') -Sha ('c' * 40) }
        $body | Should -BeLike '🤖🔁*'
        $body | Should -Not -BeLike '🤖❌*'
        $body | Should -Match 'eval, test'
        $body | Should -Match ('c' * 40)
    }
}
