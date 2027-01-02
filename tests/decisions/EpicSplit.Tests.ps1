#Requires -Version 7.0
<#
    Decision table — an epic is always split, or held for the owner, never built (#564).
    Pure decisions of the plan stage, one row per input class, each called in the
    module's scope on values held in memory:
      Test-IsEpic          the estimate the carrier records against DecomposeThreshold
      Test-ChildNeedsOwner the synthesised PRD's needs_owner for one child
    The Refine journeys carry each one end to end.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
}

Describe 'Decision: the epic test, by the carrier''s estimate' {
    It 'an estimate <Case> is an epic: <Epic>' -ForEach @(
        @{ Case = 'not recorded (0)';            Offset = $null; Epic = $false }
        @{ Case = 'one below DecomposeThreshold'; Offset = -1;   Epic = $false }
        @{ Case = 'of DecomposeThreshold';        Offset = 0;    Epic = $true }
        @{ Case = 'above DecomposeThreshold';     Offset = 8;    Epic = $true }
    ) {
        $threshold = Get-OrchestratorSetting -Name DecomposeThreshold
        $estimate  = if ($null -ne $Offset) { $threshold + $Offset } else { 0 }
        InModuleScope Orchestrator -Parameters @{ E = $estimate; T = $threshold } { param($E, $T) Test-IsEpic -Estimate $E -Threshold $T } |
            Should -Be $Epic -Because "the estimate was $estimate"
    }

    It 'the one estimate reader reads <Case> as <Expected>, never the board' -ForEach @(
        @{ Case = 'a carrier estimate of 13';  State = @{ estimate = 13 };    Expected = 13 }
        @{ Case = 'a carrier with none';       State = @{};                   Expected = 0 }
        @{ Case = 'an estimate that is no number'; State = @{ estimate = 'big' }; Expected = 0 }
    ) {
        $repo = Start-Journey -NoRepo
        try {
            # The board says otherwise: it is never read for the estimate.
            Add-FakeIssue -Number 5 -Title 'An epic' -Body (New-PlannedIssueBody -Number 5 -State $State) -Estimate 2
            InModuleScope Orchestrator { Get-IssueEstimate -IssueNumber 5 } | Should -Be $Expected
        } finally { Stop-Journey $repo }
    }
}

Describe 'Decision: whether a child of a split needs the owner' {
    It 'needs_owner <Case>: <Expect>' -ForEach @(
        @{ Case = 'true';   Child = @{ needs_owner = $true };  Expect = $true }
        @{ Case = 'false';  Child = @{ needs_owner = $false }; Expect = $false }
        @{ Case = 'absent'; Child = @{ title = 'Home page' };  Expect = $false }
    ) {
        InModuleScope Orchestrator -Parameters @{ C = [pscustomobject]$Child } { param($C) Test-ChildNeedsOwner -Child $C } | Should -Be $Expect
    }
}
