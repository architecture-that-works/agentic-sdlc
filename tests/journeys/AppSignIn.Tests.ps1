#Requires -Version 7.0
<#
    App sign-in journey — in a workflow the orchestrator signs in as its GitHub App (SECURITY.md § GitHub App), and everything it
    writes is the App's bot account. An issue the App opened goes from refine to a merge.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'Journey.ps1')
    $script:Slug = 'acme-orchestrator'
}

Describe 'App sign-in journey' {
    BeforeEach {
        $script:repo = Start-Journey -Name "AppSignIn: $($____Pester.CurrentTest.Name)" -Files (Get-JourneyFiles)
        # What the token step gives every later step of a job.
        $env:GH_APP_SLUG = $script:Slug
        Set-FakeAppIdentity -Slug $script:Slug
    }
    AfterEach { Stop-Journey $script:repo }

    It 'refines an issue the App opened and merges it, the App writing every comment, the pull request and the merge' {
        $bot = "$($script:Slug)[bot]"
        Add-FakeIssue -Number 90 -Title 'Describe the decisions' -Body (New-IssueBody -Goal 'The docs describe the decisions.') `
            -AuthorAssociation 'NONE' -Login $bot -Type 'Bot'
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer -Paths @('docs/decisions.md'))

        # The App's own issue passes the door, whatever its association.
        $null = Invoke-Orchestration -IssueNumber 90 -From refine

        Get-FakeStateLabel 90 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 90)

        Add-ImplementRun -Edits @{ 'docs/decisions.md' = "# Decisions`n`nA table holds one decision.`n" } -Type docs -Description 'describe the decisions'
        Add-ReviewVerdict
        $null = Invoke-Orchestration -IssueNumber 90 -From implement

        Get-FakeStateLabel 90 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 90)
        $comments = @(Get-FakeComments 90)
        $comments.Count | Should -BeGreaterThan 5
        @($comments | Where-Object { $_.Login -ne $bot -or $_.Type -ne 'Bot' }) | Should -BeNullOrEmpty -Because 'the App writes every comment'
        $pr = Get-FakePullRequest -Head (@($global:FakeGitHub.PullRequests)[0].Head)
        $pr.State | Should -Be 'MERGED'
        $pr.Author | Should -Be $bot
        $pr.MergedBy | Should -Be $bot

        $prompt = @(Get-FakeEngineCalls -Task Review)[0].Prompt
        $prompt | Should -Match 'SIGNAL HISTORY'
        $history = $prompt.Substring($prompt.IndexOf('SIGNAL HISTORY'))
        $history | Should -Match ([regex]::Escape('🤖 Implementation'))
        $prompt | Should -Not -Match 'OWNER COMMENTS'
        Assert-JourneyClean
    }

    It 'turns away an issue another bot opened, before any model is called' {
        Add-FakeIssue -Number 91 -Title 'Bump a dependency' -Body (New-IssueBody) -AuthorAssociation 'NONE' -Login 'dependabot[bot]' -Type 'Bot'

        $null = Invoke-Orchestration -IssueNumber 91 -From refine

        Get-FakeStateLabel 91 | Should -BeNullOrEmpty
        Get-FakeComments 91 | Should -BeNullOrEmpty
        Get-FakeEngineCalls | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'turns away a bot that carries a trusted association but is not the App' {
        Add-FakeIssue -Number 92 -Title 'Bump a dependency' -Body (New-IssueBody) -AuthorAssociation 'MEMBER' -Login 'other-app[bot]' -Type 'Bot'

        $null = Invoke-Orchestration -IssueNumber 92 -From refine

        Get-FakeStateLabel 92 | Should -BeNullOrEmpty
        Get-FakeEngineCalls | Should -BeNullOrEmpty
        Assert-JourneyClean
    }
}
