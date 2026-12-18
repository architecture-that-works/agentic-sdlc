#Requires -Version 7.0
<#
    Decision table — whose issue the orchestrator processes (#312, #508). The door is the
    issue's author as GitHub reports it over REST: a person whose author_association is
    in TrustedAuthors (OWNER, MEMBER, COLLABORATOR), or the orchestrator's own GitHub App
    ('<slug>[bot]' of type Bot). Refused: an author GitHub reports as CONTRIBUTOR or NONE
    — someone without write access, or an organization member whose membership is private
    and who is no direct collaborator — any other bot, whatever its association, and an
    issue whose author cannot be read (fail closed). start.ps1 makes the creator a direct
    collaborator so they read as COLLABORATOR (tests/journeys/Commands.Tests.ps1).

    Each row opens one issue and runs refine on it through Invoke-Orchestration, as the
    workflow's door does; a processed issue is refined, a refused one gets no label, no
    comment and no engine call.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
    $script:Slug = 'acme-orchestrator'
}

Describe 'Decision: whose issue the orchestrator processes' {
    BeforeEach {
        $script:repo = Start-Journey -Name "Decision: $($____Pester.CurrentTest.Name)"
        $env:GH_APP_SLUG = $script:Slug
    }
    AfterEach { Stop-Journey $script:repo }

    It 'an issue by <Case> (<Association>, <Type>) is processed: <Processed>' -ForEach @(
        @{ Case = 'the repository owner';                 Association = 'OWNER';        Login = 'owner';                 Type = 'User'; Processed = $true }
        @{ Case = 'a public organization member';         Association = 'MEMBER';       Login = 'member';                Type = 'User'; Processed = $true }
        @{ Case = 'a direct collaborator';                Association = 'COLLABORATOR'; Login = 'collaborator';          Type = 'User'; Processed = $true }
        @{ Case = 'the orchestrator''s App';              Association = 'NONE';         Login = 'acme-orchestrator[bot]'; Type = 'Bot'; Processed = $true }
        @{ Case = 'a past contributor without write access'; Association = 'CONTRIBUTOR'; Login = 'contributor';         Type = 'User'; Processed = $false }
        @{ Case = 'a stranger without write access';      Association = 'NONE';         Login = 'stranger';              Type = 'User'; Processed = $false }
        @{ Case = 'a private member who is no direct collaborator'; Association = 'CONTRIBUTOR'; Login = 'private-member'; Type = 'User'; Processed = $false }
        @{ Case = 'another bot';                          Association = 'NONE';         Login = 'dependabot[bot]';       Type = 'Bot'; Processed = $false }
        @{ Case = 'another bot GitHub reports as trusted'; Association = 'COLLABORATOR'; Login = 'helper[bot]';          Type = 'Bot'; Processed = $false }
        @{ Case = 'a user account named like the App';    Association = 'NONE';         Login = 'acme-orchestrator[bot]'; Type = 'User'; Processed = $false }
    ) {
        Add-FakeIssue -Number 20 -Title 'Greet the visitor by name' -Body (New-IssueBody) -AuthorAssociation $Association -Login $Login -Type $Type
        if ($Processed) {
            Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
            Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
            Add-EngineResult -Task Plan -Answer (New-PlanAnswer)
        }

        $null = Invoke-Orchestration -IssueNumber 20 -From refine

        if ($Processed) {
            Get-FakeStateLabel 20 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 20)
        } else {
            Get-FakeStateLabel 20 | Should -BeNullOrEmpty
            Get-FakeComments 20 | Should -BeNullOrEmpty
            Get-FakeEngineCalls | Should -BeNullOrEmpty
        }
        Assert-JourneyClean
    }

    It 'an issue whose author cannot be read is not processed' {
        $null = Invoke-Orchestration -IssueNumber 21 -From refine

        @($global:FakeGitHub.Calls | Where-Object { $_ -like '*issues/21 --jq*association*' }) | Should -Not -BeNullOrEmpty
        $global:FakeGitHub.Changes | Should -BeNullOrEmpty
        Get-FakeEngineCalls | Should -BeNullOrEmpty
        Assert-JourneyClean
    }
}
