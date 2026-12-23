#Requires -Version 7.0
<#
    Queue-start journeys — an issue that others waited on closes, and the waiting issue
    starts building at once, with nobody starting it by hand (#652). Enters as the
    workflow's issue-closed job does: Complete-ClosedIssue, then Start-UnblockedQueue for
    the closed issue, whatever the first step did. The dispatched implement run names no
    issue, so it resolves through the queue's pick (Get-NextQueuedIssue); the drain is
    Complete-ImplementRun. No recovery pass runs. Asserts what the owner sees: which issues
    are taken from the queue, and how often. These journeys are about the queue, not the
    build: a run takes its issue as the implement stage does first (agent:backlog →
    agent:implementing). The full build of an issue a close freed is the held-merge
    journey in Held.Tests.ps1, so each journey here stays within its time budget.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'Journey.ps1')

    # The workflow's issue-closed job for -Number: clear the closed issue, then start the
    # queue, the second step running even when the first failed. Returns the start's answer.
    function Invoke-ClosedIssueJob {
        param([int]$Number)
        try { $null = Complete-ClosedIssue -IssueNumber $Number } catch { $script:clearError = $_.Exception.Message }
        return Start-UnblockedQueue -IssueNumber $Number
    }

    # An implement run takes -Number from the queue, as the implement stage does first.
    function Start-QueuedBuild {
        param([int]$Number)
        $null = Remove-FakeLabel -Number $Number -Label 'agent:backlog'
        Add-FakeLabel -Number $Number -Label 'agent:implementing'
    }

    # One implement run naming no issue, as the implement job runs it: resolve the queue's
    # pick, take it, then drain. Returns the issue it took, or 0 when the queue was empty.
    function Invoke-QueueRun {
        $next = Get-NextQueuedIssue
        if (-not $next) { return 0 }
        Start-QueuedBuild -Number $next
        Complete-ImplementRun -ResolvedIssue $next
        return $next
    }
}

Describe 'Queue-start journey' {
    BeforeEach {
        $script:repo = Start-Journey -Name "Queue start: $($____Pester.CurrentTest.Name)" -Files (Get-JourneyFiles)
        $script:clearError = $null
        Add-FakeIssue -Number 30 -Title 'Build the shared fake'
    }
    AfterEach { Stop-Journey $script:repo }

    It 'starts the build of the waiting issue when its blocker is closed by hand without a pull request' {
        Add-FakeIssue -Number 10 -Title 'Name the journeys' -Body (New-PlannedIssueBody -Number 10) -Labels @('agent:backlog') -BlockedBy 30 -IdleMinutes 4

        Close-FakeIssue -Number 30 -Reason not_planned
        Invoke-ClosedIssueJob -Number 30 | Should -Be 'started'

        @(Get-FakeDispatches | ForEach-Object { "$($_.Stage) $($_.Issue)" }) | Should -Be @('implement 0')
        @(Get-FakeRuns | ForEach-Object Name) | Should -Be @('implement #0')
        Get-NextQueuedIssue | Should -Be 10 -Because 'the issue-0 run resolves to the freed issue'
        Assert-JourneyClean
    }

    It 'still starts the queue when clearing the closed issue failed' {
        Add-FakeIssue -Number 10 -Title 'Name the journeys' -Body (New-PlannedIssueBody -Number 10) -Labels @('agent:backlog') -BlockedBy 30 -IdleMinutes 4
        Close-FakeIssue -Number 30
        # The close read fails on every attempt (#656: one failure is retried and clears).
        Set-FakeGhFailure -Match 'issues/30 ' -Times 3

        Invoke-ClosedIssueJob -Number 30 | Should -Be 'started'

        $script:clearError | Should -BeLike '*Could not read issue #30 (close) after 3 attempts*'
        @(Get-FakeDispatches).Count | Should -Be 1
        Assert-JourneyClean
    }

    It 'starts nothing when the waiting issue has another open blocker' {
        Add-FakeIssue -Number 31 -Title 'Name the map'
        Add-FakeIssue -Number 10 -Title 'Name the journeys' -Body (New-PlannedIssueBody -Number 10) -Labels @('agent:backlog') -BlockedBy 30, 31 -IdleMinutes 4

        Close-FakeIssue -Number 30
        Invoke-ClosedIssueJob -Number 30 | Should -Be 'nothing'

        Get-FakeDispatches | Should -BeNullOrEmpty
        Get-FakeRuns | Should -BeNullOrEmpty
        Get-FakeComments 10 | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'takes each issue from the queue once and drops none when the blocker closes while another implement run is live' {
        Add-FakeIssue -Number 10 -Title 'Name the journeys' -Body (New-PlannedIssueBody -Number 10) -Labels @('agent:backlog') -BlockedBy 30 -IdleMinutes 4
        Add-FakeIssue -Number 11 -Title 'Name the fakes' -Body (New-PlannedIssueBody -Number 11) -Labels @('agent:backlog')
        Add-FakeIssue -Number 12 -Title 'Name the decisions' -Body (New-PlannedIssueBody -Number 12) -Labels @('agent:backlog')
        $live = Start-FakeRun -Name 'implement #11 Name the fakes'
        Start-QueuedBuild -Number 11

        # The blocker closes mid-build: the issue-0 run waits behind the live one.
        Close-FakeIssue -Number 30
        Invoke-ClosedIssueJob -Number 30 | Should -Be 'started'
        @(Get-FakeRuns | Where-Object Name -eq 'implement #0' | ForEach-Object Status) | Should -Be @('pending')

        # The live run drains; its dispatch replaces the waiting issue-0 run.
        Complete-ImplementRun -ResolvedIssue 11
        Complete-FakeRun -Id $live.Id

        # Every issue-0 run that was not replaced resolves the queue's pick, then drains.
        $built = [System.Collections.Generic.List[int]]::new()
        $built.Add(11)
        for ($i = 0; $i -lt 5; $i++) {
            $run = @(Get-FakeRuns | Where-Object { $_.Name -eq 'implement #0' -and $_.Status -in 'queued', 'pending' })[0]
            if (-not $run) { break }
            Start-FakeRun -Id $run.Id | Out-Null
            $n = Invoke-QueueRun
            Complete-FakeRun -Id $run.Id
            if ($n) { $built.Add($n) }
        }

        @($built | Sort-Object) | Should -Be @(10, 11, 12)
        foreach ($n in 10, 11, 12) { Get-FakeStateLabel $n | Should -Be 'agent:implementing' -Because (Get-JourneyStory $n) }
        Get-NextQueuedIssue | Should -BeNullOrEmpty
        Assert-JourneyClean
    }
}
