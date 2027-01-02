#Requires -Version 7.0
<#
    Queue-start journeys (#652) — an issue that others waited on closes, and the waiting issue starts at once.
    A run only takes its issue (agent:backlog → agent:implementing), which keeps the journeys short; the full build of a freed
    issue is in Held.Tests.ps1.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'Journey.ps1')

    # As in the workflow, the queue starts even when clearing the closed issue failed.
    function Invoke-ClosedIssueJob {
        param([int]$Number)
        try { $null = Complete-ClosedIssue -IssueNumber $Number } catch { $script:clearError = $_.Exception.Message }
        return Start-UnblockedQueue -IssueNumber $Number
    }

    function Start-QueuedBuild {
        param([int]$Number)
        $null = Remove-FakeLabel -Number $Number -Label 'agent:backlog'
        Add-FakeLabel -Number $Number -Label 'agent:implementing'
    }

    # The implement run names no issue, so it resolves the queue's pick; 0 is an empty queue.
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
        # One failure is retried and clears (#656), so every attempt fails.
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

        Close-FakeIssue -Number 30
        Invoke-ClosedIssueJob -Number 30 | Should -Be 'started'
        @(Get-FakeRuns | Where-Object Name -eq 'implement #0' | ForEach-Object Status) | Should -Be @('pending')

        # GitHub keeps one pending run per group: the drain's dispatch replaces the waiting run.
        Complete-ImplementRun -ResolvedIssue 11
        Complete-FakeRun -Id $live.Id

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
