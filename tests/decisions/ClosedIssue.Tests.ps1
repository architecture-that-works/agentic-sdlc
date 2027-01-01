#Requires -Version 7.0
<#
    Decision table — what an issue looks like once it is closed (#522). A person closes an
    issue by hand at any label, for any of GitHub's close reasons; orchestrator.yml's
    issue-closed job then calls Complete-ClosedIssue, and the reconciliation pass
    (Invoke-Reconciliation, hourly and -AfterRun) repairs a close that event missed.

    Closed without a merged pull request, the issue ends closed, with no agent:* or
    human:* label, its board item in the Shipped lane, and exactly one
    `🤖⏹ Closed without a merge` note naming GitHub's close reason and who closed it. No
    run starts. Closed with a merged pull request on its feature branch, it is left to the
    pr-closed job: it keeps agent:shipped and gets no close note. An issue that never
    entered the flow (no state label, not on the board) is left alone.

    One row per close reason and per boundary (agent:shipped without a merge, no state
    label); any other state label and lane is the same class. Each row enters through the
    exported function the workflow calls.
#>

BeforeDiscovery {
    # The state label and lane are one class (any of them is cleared the same way); the
    # rows vary GitHub's close reason, and add the boundaries of agent:shipped without a
    # merge and of no state label.
    $script:Rows = @(
        @{ Label = 'human:decision';     Lane = 'Backlog';      Reason = 'not_planned'; Words = 'not planned' }
        @{ Label = 'agent:failed';       Lane = 'Backlog';      Reason = 'duplicate';   Words = 'duplicate' }
        @{ Label = 'human:approval';     Lane = 'Review';       Reason = 'completed';   Words = 'completed' }
        # agent:shipped with no merged pull request: the orchestrator's old close of an issue it found already built.
        @{ Label = 'agent:shipped';      Lane = 'Shipped';      Reason = 'completed';   Words = 'completed' }
        @{ Label = '';                   Lane = 'Backlog';      Reason = 'duplicate';   Words = 'duplicate' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')

    $script:Heading = '🤖⏹ Closed without a merge'

    # The issue's labels that are the orchestrator's: every agent:* and human:* label.
    function Get-OrchestratorLabels {
        param([int]$Number)
        return @((Get-FakeIssue $Number).Labels | Where-Object { $_ -like 'agent:*' -or $_ -like 'human:*' })
    }

    function Get-CloseNotes {
        param([int]$Number)
        return @(Get-FakeComments $Number | Where-Object { $_.Body.StartsWith($script:Heading) })
    }

    # Closed without a merge, as the owner sees it, and nothing started.
    function Assert-ClosedWithoutMerge {
        param([int]$Number, [string]$Words, [string]$By)
        (Get-FakeIssue $Number).State | Should -Be 'CLOSED'
        Get-OrchestratorLabels $Number | Should -BeNullOrEmpty -Because (Get-JourneyStory $Number)
        (Get-FakeBoardItem $Number).status | Should -Be 'Shipped'
        $notes = @(Get-CloseNotes $Number)
        $notes.Count | Should -Be 1 -Because (Get-JourneyStory $Number)
        $notes[0].Body | Should -Match "(?m)^- Reason: $([regex]::Escape($Words))$"
        $notes[0].Body | Should -Match "(?m)^- Closed by: ``$([regex]::Escape($By))``$"
        $notes[0].Body | Should -Match 'No pull request was merged'
        Get-FakeDispatches | Should -BeNullOrEmpty -Because 'the clean-up starts no run'
        Get-FakeRuns | Should -BeNullOrEmpty -Because 'the clean-up starts no run'
    }
}

Describe 'Decision: an issue is closed' {
    BeforeEach {
        $script:repo = Start-Journey -Name "Decision: $($____Pester.CurrentTest.Name)"
        Set-JourneyBoard
    }
    AfterEach { Stop-Journey $script:repo }

    Context 'by hand, without a merge, on the closed event' {
        It 'an issue at <Label> in <Lane>, closed as <Words>' -ForEach $script:Rows {
            Add-FakeIssue -Number 90 -Title 'Name the closes' -Body (New-PlannedIssueBody -Number 90) -Labels @(@($Label, 'enhancement') | Where-Object { $_ })
            Add-FakeBoardItem -Issue 90 -Status $Lane
            Close-FakeIssue -Number 90 -Reason $Reason -By 'board-keeper'

            $row = Complete-ClosedIssue -IssueNumber 90

            $row | Should -HaveCount 1 -Because 'the lane move''s result is no part of the answer'
            $row.Action | Should -Be 'closed-cleared'
            $moved = if ($Lane -eq 'Shipped') { '' } else { ', Shipped lane' }
            Get-Content -Raw -LiteralPath (& (Get-Module Orchestrator) { $KanbanLogFile }) |
                Should -Match "#90 closed without a merge — labels cleared$moved\." -Because 'the line names the lane only when this run moved the card'
            Assert-ClosedWithoutMerge -Number 90 -Words $Words -By 'board-keeper'
            (Get-FakeIssue 90).Labels | Should -Contain 'enhancement' -Because 'only the state labels are the orchestrator''s'

            # The same event again, or the next pass: nothing more.
            $changes = $global:FakeGitHub.Changes.Count
            Complete-ClosedIssue -IssueNumber 90 | Should -BeNullOrEmpty
            @(Invoke-Reconciliation -AfterRun | Where-Object Number -eq 90) | Should -BeNullOrEmpty
            $global:FakeGitHub.Changes.Count | Should -Be $changes
            Assert-ClosedWithoutMerge -Number 90 -Words $Words -By 'board-keeper'
            Assert-JourneyClean
        }
    }

    Context 'by hand, without a merge, missed by the closed event' {
        It 'reconciliation clears an issue at <Label> in <Lane>, closed as <Words>' -ForEach $script:Rows {
            Add-FakeIssue -Number 90 -Title 'Name the closes' -Body (New-PlannedIssueBody -Number 90) -Labels @($Label | Where-Object { $_ })
            Add-FakeBoardItem -Issue 90 -Status $Lane
            Close-FakeIssue -Number 90 -Reason $Reason -By 'board-keeper'
            $before = @($Label | Where-Object { $_ })

            # The survey changes nothing and counts the issue as work to do.
            $survey = @(Invoke-Reconciliation -WhatIf | Where-Object Number -eq 90)
            "$($survey.Action)" | Should -Be 'would-close-clear'
            @(Get-OrchestratorLabels 90) | Should -Be $before
            Get-FakeComments 90 | Should -BeNullOrEmpty

            $acted = @(Invoke-Reconciliation | Where-Object Number -eq 90)

            "$($acted.Action)" | Should -Be 'closed-cleared'
            Assert-ClosedWithoutMerge -Number 90 -Words $Words -By 'board-keeper'
            @(Invoke-Reconciliation -WhatIf | Where-Object Number -eq 90) | Should -BeNullOrEmpty -Because 'a repaired issue drops out of the pass'
            Assert-JourneyClean
        }

        It 'reconciliation leaves a closed issue alone once it is clean' {
            Add-FakeIssue -Number 90 -Title 'Name the closes' -Labels @() -State 'CLOSED'
            Add-FakeBoardItem -Issue 90 -Status 'Shipped'

            @(Invoke-Reconciliation -WhatIf) | Should -BeNullOrEmpty
            Get-FakeComments 90 | Should -BeNullOrEmpty
            Assert-JourneyClean
        }
    }

    Context 'by a merged pull request' {
        It 'keeps agent:shipped and gets no close note, whichever event comes first' {
            Add-FakeIssue -Number 90 -Title 'Name the closes' -Body (New-PlannedIssueBody -Number 90) -Labels @('human:approval')
            Add-FakeBoardItem -Issue 90 -Status 'Review'
            Add-FakeMergedPullRequest -Number 91 -Head 'feature/90-name-closes'
            Close-FakeIssue -Number 90 -Reason completed

            # The closed event's job before the pr-closed job: left to the pr-closed job.
            Complete-ClosedIssue -IssueNumber 90 | Should -BeNullOrEmpty
            Get-FakeStateLabel 90 | Should -Be 'human:approval'
            Complete-HeldPR -PRNumber 91 -Branch 'feature/90-name-closes' -Merged $true
            Complete-ClosedIssue -IssueNumber 90 | Should -BeNullOrEmpty
            @(Invoke-Reconciliation | Where-Object Number -eq 90) | Should -BeNullOrEmpty

            Get-FakeStateLabel 90 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 90)
            (Get-FakeBoardItem 90).status | Should -Be 'Shipped'
            @(Get-FakeCommentHeadings 90) | Should -Be @('🤖✅ Merged')
            Get-CloseNotes 90 | Should -BeNullOrEmpty
            Assert-JourneyClean
        }
    }

    It 'leaves alone a closed issue that never entered the flow' {
        Add-FakeIssue -Number 90 -Title 'A stranger''s idea' -Labels @('question')
        Close-FakeIssue -Number 90 -Reason not_planned

        Complete-ClosedIssue -IssueNumber 90 | Should -BeNullOrEmpty
        @(Invoke-Reconciliation | Where-Object Number -eq 90) | Should -BeNullOrEmpty

        Get-FakeComments 90 | Should -BeNullOrEmpty
        Get-FakeBoardItem 90 | Should -BeNullOrEmpty -Because 'an issue that was never on the board is not added to it'
        (Get-FakeIssue 90).Labels | Should -Be @('question')
        Assert-JourneyClean
    }

    It 'leaves an open issue alone' {
        Add-FakeIssue -Number 90 -Title 'Name the closes' -Labels @('human:decision')
        Add-FakeBoardItem -Issue 90 -Status 'Backlog'

        Complete-ClosedIssue -IssueNumber 90 | Should -BeNullOrEmpty

        Get-FakeStateLabel 90 | Should -Be 'human:decision'
        Get-FakeComments 90 | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'writes a new note when an issue is reopened and closed again' {
        Add-FakeIssue -Number 90 -Title 'Name the closes' -Body (New-PlannedIssueBody -Number 90) -Labels @('human:decision')
        Add-FakeBoardItem -Issue 90 -Status 'Backlog'
        Close-FakeIssue -Number 90 -Reason not_planned
        $null = Complete-ClosedIssue -IssueNumber 90
        Open-FakeIssue -Number 90
        Close-FakeIssue -Number 90 -Reason duplicate

        $row = Complete-ClosedIssue -IssueNumber 90

        $row.Action | Should -Be 'closed-cleared'
        $notes = @(Get-CloseNotes 90)
        $notes.Count | Should -Be 2
        $notes[-1].Body | Should -Match '(?m)^- Reason: duplicate$'
        Assert-JourneyClean
    }
}
