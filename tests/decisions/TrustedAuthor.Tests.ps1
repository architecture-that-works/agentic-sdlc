#Requires -Version 7.0
<#
    Decision table — whose issue the orchestrator processes (#312, #508). The door is the
    issue's author as GitHub reports it over REST: a person whose author_association is
    in TrustedAuthors (OWNER, MEMBER, COLLABORATOR), or the orchestrator's own GitHub App
    ('<slug>[bot]' of type Bot). Refused: an author GitHub reports as CONTRIBUTOR or NONE
    — someone without write access, or an organization member whose membership is private
    and who is no direct collaborator — and any other bot, whatever its association. An
    issue whose author cannot be read is neither: the read throws read_failed and the run
    ends red, processing nothing (#635). start.ps1 makes the creator a direct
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
        @{ Case = 'a person with a trusted association';  Association = 'OWNER';        Login = 'owner';                 Type = 'User'; Processed = $true }
        @{ Case = 'the orchestrator''s App';              Association = 'NONE';         Login = 'acme-orchestrator[bot]'; Type = 'Bot'; Processed = $true }
        @{ Case = 'a person without write access';        Association = 'NONE';         Login = 'stranger';              Type = 'User'; Processed = $false }
        @{ Case = 'another bot, even one GitHub reports as trusted'; Association = 'COLLABORATOR'; Login = 'helper[bot]'; Type = 'Bot'; Processed = $false }
        @{ Case = 'a user account named like the App';    Association = 'NONE';         Login = 'acme-orchestrator[bot]'; Type = 'User'; Processed = $false }
    ) {
        Add-FakeIssue -Number 20 -Title 'Greet the visitor by name' -Body (New-IssueBody) -AuthorAssociation $Association -Login $Login -Type $Type
        if ($Processed) {
            Add-RefineEstimate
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

    It 'an issue whose author cannot be read ends the run red and is not processed' {
        Add-FakeIssue -Number 21 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Set-FakeGhFailure -Match 'issues/21 --jq .*association' -Times 3

        $ended = try { $null = Invoke-Orchestration -IssueNumber 21 -From refine; $null } catch { & (Get-Module Orchestrator) { param($e) Get-StageOutcome -ErrorRecord $e } $_ }

        $ended.Outcome | Should -Be 'read_failed'
        $ended.Reason | Should -Match 'Could not read the author of issue #21 after 3 attempts:'
        $ended.Reason | Should -Match ([regex]::Escape('gh: Service Unavailable (HTTP 503)'))
        @($global:FakeGitHub.Calls | Where-Object { $_ -like '*issues/21 --jq*association*' }).Count | Should -Be 3
        Get-FakeComments 21 | Should -BeNullOrEmpty
        Get-FakeStateLabel 21 | Should -BeNullOrEmpty
        $global:FakeGitHub.Changes | Should -BeNullOrEmpty
        Get-FakeEngineCalls | Should -BeNullOrEmpty
        Assert-JourneyClean
    }
}
