#Requires -Version 7.0
<#
    The comment a failing verification run posts: its full output, trimmed and verbatim, in one fenced block (#467).
    Each row runs one implement round whose first verification run fails and whose second passes.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
    $script:Docs = @{ 'docs/errors.md' = "# Errors`n`nA failing run is posted in full.`n" }
}

Describe 'Decision: the comment for a failing verification run' {
    BeforeEach { $script:repo = Start-Journey -Name "Decision: $($____Pester.CurrentTest.Name)" -Files (Get-JourneyFiles) -TestExit 1, 0 }
    AfterEach { Stop-Journey $script:repo }

    It 'a failing run is posted as "<Heading>" with its full output in one fenced block' -ForEach @(
        @{
            Heading = '🤖⚠️ Tests Failing'
            # What the journey repository's stand-in test command prints (tests/fakes/Repo.ps1).
            Output  = @(
                'pytest  failed  0.1s'
                'FAILED tests/app/test_main.py::test_greeting - AssertionError: the greeting names nobody'
                'Pester  passed  0.1s  line coverage 0.0% of .github/orchestrator/'
            ) -join "`n"
        }
    ) {
        Add-FakeIssue -Number 80 -Title 'Describe the errors' -Body (New-PlannedIssueBody -Number 80) -Labels @('agent:backlog')
        Add-ImplementRun -Edits $script:Docs
        Add-ImplementRun -Edits @{ 'docs/errors.md' = "# Errors`n`nA failing run is posted whole.`n" } -Type docs -Description 'describe the errors'
        Add-ReviewVerdict

        Invoke-Orchestration -IssueNumber 80 -From implement

        $failing = @(Get-FakeComments -Issue 80 | Where-Object { $_.Body -like "$Heading*" })
        $failing.Count | Should -Be 1 -Because (Get-JourneyStory 80)
        $body = $failing[0].Body -replace "`r`n", "`n"
        $body | Should -BeExactly "$Heading`n`n``````text`n$Output`n``````"
        Assert-JourneyClean
    }
}
