#Requires -Version 7.0
<#
    Decision table — where an issue goes when the pull request on its feature branch
    closes (Complete-HeldPR, the pr-closed job of orchestrator.yml). A merge or a close is the
    owner's act and can come at any label, so there is one row per pipeline label and one
    for no label, each merged and closed. Each row enters through the exported function
    the workflow calls, with the arguments it passes, and asserts what the owner sees: the
    label afterwards and the last comment.

    The labels are read from $PipelineStates (lib/Config.ps1), so a label added there
    gets its rows here without an edit. Every label change a row causes is checked
    against that table by StateMachine.Tests.ps1.
#>

BeforeDiscovery {
    # The labels are read from the syntax of lib/Config.ps1, not by importing the module:
    # an import during discovery runs before Pester's coverage is set up and hides the
    # lines it ran (as StateMachine.Tests.ps1 does).
    $config = Join-Path $PSScriptRoot '../../.github/orchestrator/lib/Config.ps1'
    $ast    = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $config).ProviderPath, [ref]$null, [ref]$null)
    $assign = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and "$($n.Left)" -eq '$PipelineStates' }, $false)
    $labels = @($assign.Right.Expression.Child.SafeGetValue().Keys)
    $script:Rows = foreach ($from in @($null) + $labels) {
        foreach ($merged in $true, $false) {
            @{ From = $from; Label = if ($from) { $from } else { 'no label' }; Merged = $merged; How = if ($merged) { 'merged' } else { 'closed without merging' } }
        }
    }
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
            # Already shipped: nothing to do.
            Get-FakePipelineLabel 80 | Should -Be 'agent:shipped'
            Get-FakeComments 80 | Should -BeNullOrEmpty
            (Get-FakeIssue 80).Body | Should -Be $before
        } elseif ($Merged) {
            Get-FakePipelineLabel 80 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 80)
            @(Get-FakeCommentHeadings 80)[-1] | Should -Be '🤖✅ Merged'
            (Get-FakeComments 80)[-1].Body | Should -Match 'PR #81 merged'
        } else {
            Get-FakePipelineLabel 80 | Should -Be 'agent:failed' -Because (Get-JourneyStory 80)
            @(Get-FakeCommentHeadings 80)[-1] | Should -Be '🤖⏸ PR #81 closed without merging'
            $state = Get-CarrierState 80
            $state.failed_at | Should -Be 'review'
            $state.failed_reason | Should -Match 'PR #81'
        }
        Assert-JourneyClean
    }
}
