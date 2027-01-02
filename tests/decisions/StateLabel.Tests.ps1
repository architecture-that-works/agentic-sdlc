#Requires -Version 7.0
<#
    The labels setup creates and keeps, where an issue goes when it is re-entered, and what the hourly check does with a quiet
    one. The rows assert outcomes, never the values of $StateLabels; a row that is the only cause of a designed transition stays,
    because StateMachine.Tests.ps1 needs it.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
}

Describe 'Decision: re-entering an issue' {
    BeforeEach { $script:repo = Start-Journey -Name "Decision: $($____Pester.CurrentTest.Name)" }
    AfterEach { Stop-Journey $script:repo }

    # One row stands for the class; the recovery rows below and the journeys re-enter the other labels.
    It 'a planned issue at a re-enterable label (<From>) re-enters at implement, on agent:backlog' -ForEach @(
        @{ From = 'human:decision' }
    ) {
        Add-FakeIssue -Number 40 -Title 'Name the decisions' -Body (New-PlannedIssueBody -Number 40) -Labels @($From | Where-Object { $_ })

        $stage = Restart-Issue -IssueNumber 40 -Reason 'retry requested'

        $stage | Should -Be 'implement'
        Get-FakeStateLabel 40 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 40)
        @(Get-FakeCommentHeadings 40)[-1] | Should -Be '· restarting from implement (retry requested)'
        Assert-JourneyClean
    }

    It 'keeps the owner''s merge hold in the carrier when a later state replaces human:approval' {
        Add-FakeIssue -Number 41 -Title 'Name the decisions' -Body (New-PlannedIssueBody -Number 41) -Labels @('human:approval')

        $null = Restart-Issue -IssueNumber 41

        Get-FakeStateLabel 41 | Should -Be 'agent:backlog'
        (Get-FakeIssue 41).Body | Should -Match '"approval_required":\s*true'
        Assert-JourneyClean
    }

    It 'sends an issue that is not planned yet back to refine, without a state label' {
        Add-FakeIssue -Number 42 -Title 'Greet the visitor by name' -Body (New-IssueBody) -Labels @('agent:implementing', 'enhancement')

        $stage = Restart-Issue -IssueNumber 42 -Reason 'retry requested'

        $stage | Should -Be 'refine'
        Get-FakeStateLabel 42 | Should -BeNullOrEmpty
        @((Get-FakeIssue 42).Labels) | Should -Be @('enhancement')
        @($global:FakeGitHub.Dispatches | ForEach-Object { "$($_.Workflow) $($_.Fields -join ' ')" }) | Should -Be @('orchestrator.yml stage=refine issue_number=42')
        @(Get-FakeCommentHeadings 42)[-1] | Should -Be '· restarting refine (retry requested)'
        Assert-JourneyClean
    }

    # Setting agent:backlog again would start nothing, so its implement run is dispatched.
    It 'gives a planned issue at agent:backlog its implement run again, and leaves its label' {
        Add-FakeIssue -Number 43 -Title 'Name the decisions' -Body (New-PlannedIssueBody -Number 43) -Labels @('agent:backlog')

        $stage = Restart-Issue -IssueNumber 43 -Reason 'retry requested'

        $stage | Should -Be 'implement'
        Get-FakeStateLabel 43 | Should -Be 'agent:backlog'
        @($global:FakeGitHub.Dispatches | ForEach-Object { "$($_.Workflow) $($_.Fields -join ' ')" }) | Should -Be @('orchestrator.yml stage=implement issue_number=43')
        @(Get-FakeCommentHeadings 43)[-1] | Should -Be '· re-dispatching implement (retry requested)'
        Get-FakeTransitions | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'refuses to re-enter an issue at agent:shipped and leaves its label' {
        Add-FakeIssue -Number 43 -Title 'Name the decisions' -Body (New-PlannedIssueBody -Number 43) -Labels @('agent:shipped')

        { Restart-Issue -IssueNumber 43 } | Should -Throw "*transition from 'agent:shipped' to 'agent:backlog' is not allowed*"

        Get-FakeStateLabel 43 | Should -Be 'agent:shipped'
        Get-FakeTransitions | Should -BeNullOrEmpty
    }

    It 'moves the issue to the lane of its new label on the board it states' {
        Set-JourneyBoard
        Add-FakeIssue -Number 44 -Title 'Name the decisions' -Body (New-PlannedIssueBody -Number 44) -Labels @('human:approval')
        Add-FakeBoardItem -Issue 44 -Status 'Review'

        $null = Restart-Issue -IssueNumber 44

        (Get-FakeBoardItem 44).status | Should -Be 'Backlog'
        Assert-JourneyClean
    }
}

Describe 'Decision: the hourly check' {
    BeforeEach {
        $script:repo = Start-Journey -Name "Decision: $($____Pester.CurrentTest.Name)"
        $script:stale = (Get-OrchestratorSetting -Name StuckAfterMinutes) + 30
    }
    AfterEach { Stop-Journey $script:repo }

    It 'an issue quiet at <Class> (<Label>) is <Outcome>' -ForEach @(
        @{ Class = 'no state label';           Label = $null;             Outcome = 're-entered at implement' }
        @{ Class = 'an in-flight label';       Label = 'agent:reviewing'; Outcome = 're-entered at implement' }
        @{ Class = 'the queued label';         Label = 'agent:backlog';   Outcome = 'given its implement run again' }
        @{ Class = 'the paused label';         Label = 'agent:paused';    Outcome = 'resumed at implement' }
        @{ Class = 'a held or terminal label'; Label = 'human:approval';  Outcome = 'left alone' }
        # The split parent's own check, with no children recorded.
        @{ Class = 'a split parent with no children recorded'; Label = 'agent:split'; Outcome = 'left alone' }
    ) {
        Add-FakeIssue -Number 45 -Title 'Name the decisions' -Body (New-PlannedIssueBody -Number 45) `
            -Labels @($Label | Where-Object { $_ }) -IdleMinutes $script:stale

        $null = Invoke-Reconciliation

        $dispatched = @($global:FakeGitHub.Dispatches | ForEach-Object { "$($_.Workflow) $($_.Fields -join ' ')" })
        $headings   = @(Get-FakeCommentHeadings 45)
        switch ($Outcome) {
            'left alone' {
                Get-FakeStateLabel 45 | Should -Be $Label
                $headings | Should -BeNullOrEmpty
                $dispatched | Should -BeNullOrEmpty
            }
            'given its implement run again' {
                Get-FakeStateLabel 45 | Should -Be 'agent:backlog'
                $dispatched | Should -Be @('orchestrator.yml stage=implement issue_number=45')
                $headings[-1] | Should -BeLike '· re-dispatching implement (no activity for * min at agent:backlog)'
            }
            'resumed at implement' {
                Get-FakeStateLabel 45 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 45)
                $headings[-1] | Should -Be '· restarting from implement (usage limit lifted)'
            }
            default {
                Get-FakeStateLabel 45 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 45)
                $headings[-1] | Should -BeLike '· restarting from implement (no activity for * min at *)'
            }
        }
        Assert-JourneyClean
    }

    It 'leaves an issue touched inside the grace period to the run that is on it' {
        Add-FakeIssue -Number 46 -Title 'Name the decisions' -Body (New-PlannedIssueBody -Number 46) -Labels @('agent:implementing') -IdleMinutes 5

        $null = Invoke-Reconciliation

        Get-FakeStateLabel 46 | Should -Be 'agent:implementing'
        Get-FakeCommentHeadings 46 | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    # The liveness check counts every run not completed.
    It 'defers an in-flight state while an orchestrator run is not completed' {
        Add-FakeIssue -Number 47 -Title 'Name the decisions' -Body (New-PlannedIssueBody -Number 47) -Labels @('agent:reviewing') -IdleMinutes $script:stale
        (Start-FakeRun -Name 'implement #9 Another issue').Status = 'queued'

        $null = Invoke-Reconciliation

        Get-FakeStateLabel 47 | Should -Be 'agent:reviewing'
        Get-FakeCommentHeadings 47 | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'hands an issue to the owner once re-entry at the same label stops working' {
        $max  = Get-OrchestratorSetting -Name MaxReconcile
        $body = (New-PlannedIssueBody -Number 48) -replace '"open_questions"', "`"reconcile_count`": $max, `"reconciled_from`": `"agent:implementing`", `"open_questions`""
        Add-FakeIssue -Number 48 -Title 'Name the decisions' -Body $body -Labels @('agent:implementing') -IdleMinutes $script:stale

        $null = Invoke-Reconciliation

        Get-FakeStateLabel 48 | Should -Be 'agent:failed' -Because (Get-JourneyStory 48)
        @(Get-FakeCommentHeadings 48)[-1] | Should -Be '🤖❌ Stuck at **agent:implementing** and re-entry is not working — needs you'
        Assert-JourneyClean
    }
}

Describe 'Decision: the state labels setup creates' {
    BeforeAll {
        $script:repo = Start-Journey -Name 'Decision: the state labels setup creates'
        Set-FakeBoardVariables
        foreach ($name in 'planning', 'enhancement', 'bug') { $global:FakeGitHub.RepoLabels[$name] = @{ Color = 'ededed'; Description = '' } }
        $script:setup = (Resolve-Path (Join-Path $PSScriptRoot '../../.github/orchestrator/setup.ps1')).ProviderPath
        $null = & $script:setup -Root $script:repo.Work *>&1
        $script:table = @(Get-StateLabelTable)
    }
    AfterAll { Stop-Journey $script:repo }

    It 'setup creates every state label with its colour and description' {
        $script:table | Should -Not -BeNullOrEmpty
        foreach ($row in $script:table) {
            $created = $global:FakeGitHub.RepoLabels[$row.Name]
            $created | Should -Not -BeNullOrEmpty -Because "$($row.Name) is a state label"
            $created.Color | Should -MatchExactly '^[0-9a-f]{6}$' -Because $row.Name
            $created.Color | Should -Be $row.Color -Because $row.Name
            $created.Description | Should -Not -BeNullOrEmpty -Because $row.Name
            $created.Description | Should -Be $row.Description -Because $row.Name
        }
    }

    It 'setup leaves only the state labels, deleting <Name>' -ForEach @(
        @{ Name = 'planning' }, @{ Name = 'enhancement' }, @{ Name = 'bug' }
    ) {
        @($global:FakeGitHub.RepoLabels.Keys) | Sort-Object | Should -Be (@($script:table.Name) | Sort-Object)
        $global:FakeGitHub.RepoLabels.Contains($Name) | Should -BeFalse
    }

    It 'no state label''s name is written in setup.ps1' {
        $source = Get-Content -LiteralPath $script:setup -Raw
        @($script:table.Name | Where-Object { $source.Contains($_) }) | Should -BeNullOrEmpty
        $source | Should -Not -Match '\b(agent|human):\w'
    }
}

Describe 'Decision: the labels setup keeps for Dependabot' {
    BeforeEach {
        $script:repo = Start-Journey -Name "Decision: $($____Pester.CurrentTest.Name)"
        Set-FakeBoardVariables
        $script:setup = (Resolve-Path (Join-Path $PSScriptRoot '../../.github/orchestrator/setup.ps1')).ProviderPath
    }
    AfterEach { Stop-Journey $script:repo }

    It 'setup keeps <Name> (<Why>) and deletes planning' -ForEach @(
        @{ Name = 'dependencies';   Why = 'Dependabot''s own label, on no pull request' }
        @{ Name = 'github_actions'; Why = 'a label a Dependabot pull request carries' }
    ) {
        foreach ($label in 'dependencies', 'github_actions', 'planning') { $global:FakeGitHub.RepoLabels[$label] = @{ Color = 'ededed'; Description = '' } }
        $null = Add-FakePullRequest -Number 80 -Head 'dependabot/github_actions/checkout-5' -Author 'dependabot[bot]' -Labels @('github_actions')

        $null = & $script:setup -Root $script:repo.Work *>&1

        $global:FakeGitHub.RepoLabels.Contains($Name) | Should -BeTrue
        $global:FakeGitHub.RepoLabels.Contains('planning') | Should -BeFalse
        foreach ($row in Get-StateLabelTable) { $global:FakeGitHub.RepoLabels.Contains($row.Name) | Should -BeTrue -Because "$($row.Name) is a state label" }
    }
}
