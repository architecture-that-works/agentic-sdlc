#Requires -Version 7.0
<#
    Where an issue goes when the pull request on its feature branch closes, at every state label, merged and unmerged.
    On an issue the owner already closed, an unmerged close adds no agent:failed and no retry comment (#522).
#>

BeforeDiscovery {
    # Read from the syntax of lib/Config.ps1: an import during discovery runs before Pester's coverage is set up and hides the
    # lines it ran.
    $config = Join-Path $PSScriptRoot '../../.github/orchestrator/lib/Config.ps1'
    $ast    = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $config).ProviderPath, [ref]$null, [ref]$null)
    $assign = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and "$($n.Left)" -eq '$StateLabels' }, $false)
    $labels = @($assign.Right.Expression.Child.SafeGetValue().Keys)
    $script:Rows = foreach ($from in @($null) + $labels) {
        foreach ($merged in $true, $false) {
            @{ From = $from; Label = if ($from) { $from } else { 'no label' }; Merged = $merged; How = if ($merged) { 'merged' } else { 'closed without merging' } }
        }
    }
    # A closed issue is cleared the same way at every state label: one row for the class, one for no label.
    $script:ClosedRows = @(
        @{ From = $null; Label = 'no label' }
        @{ From = 'human:approval'; Label = 'a state label (human:approval)' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
}

Describe 'Decision: a pull request closes' {
    BeforeEach { $script:repo = Start-Journey -Name "Decision: $($____Pester.CurrentTest.Name)" }
    AfterEach { Stop-Journey $script:repo }

    It 'an issue at <Label> whose pull request is <How>' -ForEach $script:Rows {
        Add-FakeIssue -Number 80 -Title 'Name the decisions' -Body (New-PlannedIssueBody -Number 80) -Labels @($From | Where-Object { $_ })
        $before = (Get-FakeIssue 80).Body

        { Complete-HeldPR -PRNumber 81 -Branch 'feature/80-name-the-decisions' -Merged $Merged } | Should -Not -Throw

        if ($From -eq 'agent:shipped') {
            Get-FakeStateLabel 80 | Should -Be 'agent:shipped'
            Get-FakeComments 80 | Should -BeNullOrEmpty
            (Get-FakeIssue 80).Body | Should -Be $before
        } elseif ($Merged) {
            Get-FakeStateLabel 80 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 80)
            @(Get-FakeCommentHeadings 80)[-1] | Should -Be '🤖✅ Merged'
            (Get-FakeComments 80)[-1].Body | Should -Match 'PR #81 merged'
        } else {
            Get-FakeStateLabel 80 | Should -Be 'agent:failed' -Because (Get-JourneyStory 80)
            @(Get-FakeCommentHeadings 80)[-1] | Should -Be '🤖⏸ PR #81 closed without merging'
            $state = Get-CarrierState 80
            $state.failed_at | Should -Be 'review'
            $state.failed_reason | Should -Match 'PR #81'
        }
        Assert-JourneyClean
    }

    It 'a closed issue at <Label> whose pull request is closed without merging' -ForEach $script:ClosedRows {
        Set-JourneyBoard
        Add-FakeIssue -Number 80 -Title 'Name the decisions' -Body (New-PlannedIssueBody -Number 80) -Labels @($From | Where-Object { $_ })
        Add-FakeBoardItem -Issue 80 -Status 'Backlog'
        Close-FakeIssue -Number 80 -Reason not_planned

        { Complete-HeldPR -PRNumber 81 -Branch 'feature/80-name-the-decisions' -Merged $false } | Should -Not -Throw

        Get-FakeStateLabel 80 | Should -BeNullOrEmpty -Because (Get-JourneyStory 80)
        (Get-FakeIssue 80).State | Should -Be 'CLOSED'
        (Get-FakeBoardItem 80).status | Should -Be 'Shipped'
        @(Get-FakeCommentHeadings 80) | Should -Be @('🤖⏹ Closed without a merge')
        (Get-CarrierState 80).failed_at | Should -BeNullOrEmpty
        Assert-JourneyClean
    }
}

Describe 'Decision: the issue a branch names' {
    It '<Branch> names issue <Issue>' -ForEach @(
        @{ Branch = 'feature/80-name-the-decisions'; Issue = 80 }
        @{ Branch = 'feature/80-';                   Issue = 80 }
        @{ Branch = 'feature/80';                    Issue = 0 }
        @{ Branch = 'feature/name-the-decisions';    Issue = 0 }
        @{ Branch = 'dependabot/pip/ruff-0.9.0';     Issue = 0 }
        @{ Branch = 'template-update';               Issue = 0 }
        @{ Branch = 'main';                          Issue = 0 }
        @{ Branch = 'fix/feature/80-name';           Issue = 0 }
        @{ Branch = '';                              Issue = 0 }
    ) {
        Get-BranchIssue -Branch $Branch | Should -Be $Issue
    }
}
