#Requires -Version 7.0
<#
    Whether a closed issue starts the implement queue (#652): one dispatch with issue 0, however many issues came free.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
    $script:module = Get-Module Orchestrator

    function New-BlockedRow {
        param([int]$N, [string]$S = 'open', [string[]]$L = @('agent:backlog'), [int]$B = 0)
        return ([ordered]@{ n = $N; s = $S; l = @($L); b = $B } | ConvertTo-Json -Compress)
    }
}

Describe 'Decision: a closed issue starts the queue' {
    It '<Case> → <Expect>' -ForEach @(
        @{ Case = 'one issue came free';                Rows = @(@{ N = 45 });                                  Expect = $true }
        @{ Case = 'several issues came free';           Rows = @(@{ N = 45 }, @{ N = 46 }, @{ N = 47 });        Expect = $true }
        @{ Case = 'another blocker is still open';      Rows = @(@{ N = 45; B = 1 });                           Expect = $false }
        @{ Case = 'the waiting issue is not at agent:backlog'; Rows = @(@{ N = 45; L = @('human:decision') }); Expect = $false }
        @{ Case = 'the waiting issue is closed';        Rows = @(@{ N = 45; S = 'closed' });                    Expect = $false }
        @{ Case = 'nothing waited';                     Rows = @();                                             Expect = $false }
        @{ Case = 'one still blocked, one came free';   Rows = @(@{ N = 45; B = 2 }, @{ N = 46 });              Expect = $true }
    ) {
        $lines = @($Rows | ForEach-Object { New-BlockedRow @_ })
        & $script:module { param($l) Test-QueueStartDue -Lines $l } $lines | Should -Be $Expect
    }
}

Describe 'Decision: starting the queue on the fake GitHub' {
    BeforeEach {
        $script:repo = Start-Journey -Name "Decision: $($____Pester.CurrentTest.Name)" -NoRepo
        Add-FakeIssue -Number 650 -Title 'Read a board card per issue'
    }
    AfterEach { Stop-Journey $script:repo }

    It 'dispatches the queue once with issue 0 when several issues came free' {
        foreach ($n in 645, 646) { Add-FakeIssue -Number $n -Body (New-PlannedIssueBody -Number $n) -Labels @('agent:backlog') -BlockedBy 650 }
        Close-FakeIssue -Number 650

        Start-UnblockedQueue -IssueNumber 650 | Should -Be 'started'

        @(Get-FakeDispatches | ForEach-Object { "$($_.Stage) $($_.Issue)" }) | Should -Be @('implement 0')
        Assert-JourneyClean
    }

    It 'starts nothing when the closed issue blocked nothing' {
        Close-FakeIssue -Number 650

        Start-UnblockedQueue -IssueNumber 650 | Should -Be 'nothing'

        Get-FakeDispatches | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'retries the list when GitHub fails twice, and still starts the queue' {
        Add-FakeIssue -Number 645 -Body (New-PlannedIssueBody -Number 645) -Labels @('agent:backlog') -BlockedBy 650
        Close-FakeIssue -Number 650
        Set-FakeGhFailure -Match 'dependencies/blocking' -Times 2

        Start-UnblockedQueue -IssueNumber 650 | Should -Be 'started'

        @(Get-FakeDispatches).Count | Should -Be 1
        @($global:FakeGitHub.Sleeps) | Should -Be @(10, 30)
        Assert-JourneyClean
    }

    It 'throws with gh''s output when the <Step> runs out of attempts, posting nothing and spending no re-entry' -ForEach @(
        @{ Step = 'list';     Match = 'dependencies/blocking';                Error = '*Could not list the issues #650 blocks*HTTP 503*' }
        @{ Step = 'dispatch'; Match = '^gh workflow run .*issue_number=0';    Error = '*Could not start the implement queue*HTTP 503*' }
    ) {
        Add-FakeIssue -Number 645 -Body (New-PlannedIssueBody -Number 645) -Labels @('agent:backlog') -BlockedBy 650
        Close-FakeIssue -Number 650
        Set-FakeGhFailure -Match $Match -Times 3

        { Start-UnblockedQueue -IssueNumber 650 } | Should -Throw $Error

        Get-FakeDispatches | Should -BeNullOrEmpty
        Get-FakeComments 645 | Should -BeNullOrEmpty
        Get-FakeComments 650 | Should -BeNullOrEmpty
        Get-FakeStateLabel 645 | Should -Be 'agent:backlog'
        (Get-CarrierState 645).PSObject.Properties['reconcile_count'] | Should -BeNullOrEmpty
        Assert-JourneyClean
    }
}
