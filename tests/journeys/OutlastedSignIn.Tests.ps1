#Requires -Version 7.0
<#
    Outlasted sign-in journeys (#665) — a build that takes longer than the hour its first GitHub sign-in lasts.
    The build step ends red with its work left on the runner; the drain step runs on a second sign-in (Complete-ImplementRun
    -BuildOutcome, the first token as FIRST_TOKEN) and saves that work.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'Journey.ps1')

    $script:Title  = 'Save the long build'
    $script:Branch = 'feature/50-save-long-build'

    # GitHub refuses -Token from the agent's finish on; then the environment holds the drain step's two tokens.
    function Invoke-OutlastedBuild {
        param([Parameter(Mandatory)][hashtable]$Edits, [string]$Token = 'first-token')
        $global:OutlastedToken = $Token
        Add-ImplementRun -Edits $Edits -During { $global:FakeGitHub.RefuseTokens.Add($global:OutlastedToken) }
        $env:GH_TOKEN = $Token
        { Invoke-Orchestration -IssueNumber 50 -From implement } | Should -Throw '*Bad credentials (HTTP 401)*'
        Get-FakeStateLabel 50 | Should -Be 'agent:implementing'
        $env:GH_TOKEN    = "second-$Token"
        $env:FIRST_TOKEN = $Token
    }

    function Get-SaveComments {
        return @(Get-FakeComments 50 | Where-Object { $_.Body.StartsWith('🤖 Build outlasted its sign-in') })
    }
}

Describe 'Outlasted sign-in journey' {
    BeforeEach {
        $script:repo = Start-Journey -Name "Outlasted sign-in: $($____Pester.CurrentTest.Name)"
        $script:cap  = Get-OrchestratorSetting -Name MaxReconcile
        Add-FakeIssue -Number 50 -Title $script:Title -Body (New-PlannedIssueBody -Number 50) -Labels @('agent:backlog')
    }
    AfterEach {
        Remove-Variable -Name OutlastedToken -Scope Global -ErrorAction SilentlyContinue
        Stop-Journey $script:repo
    }

    It 'saves the work to the feature branch, comments once and restarts the issue from it' {
        Add-FakeIssue -Number 51 -Title 'Name the queue' -Body (New-PlannedIssueBody -Number 51) -Labels @('agent:backlog')
        Invoke-OutlastedBuild -Edits @{ 'docs/long.md' = "# The long build`n" }
        Get-RemoteBranches $script:repo | Should -Not -Contain $script:Branch -Because 'nothing was pushed in the build step'
        $engineCalls = @(Get-FakeEngineCalls).Count

        Complete-ImplementRun -ResolvedIssue 50 -BuildOutcome failure

        Get-RemoteFiles $script:repo -Branch $script:Branch | Should -Be @('docs/long.md')
        Get-RemoteCommits $script:repo -Branch $script:Branch | Should -Be @("feat(#50): $script:Title")
        $saved = @(Get-SaveComments)
        $saved.Count | Should -Be 1 -Because (Get-JourneyStory 50)
        $commit = "$(git --git-dir $script:repo.Remote rev-parse --short "refs/heads/$script:Branch")".Trim()
        $saved[0].Body.Contains("``$script:Branch``") | Should -BeTrue
        $saved[0].Body.Contains("``$commit``") | Should -BeTrue
        $saved[0].Body | Should -Match "restart 1 of $script:cap"
        @(Get-FakeCommentHeadings 50) | Should -Contain '· restarting from implement (the build outlasted its sign-in)'
        @(Get-FakeCommentHeadings 50 | Where-Object { $_ -like '🤖❌*' }) | Should -BeNullOrEmpty
        Get-FakeStateLabel 50 | Should -Be 'agent:backlog'
        $state = Get-CarrierState 50
        $state.reconcile_count | Should -Be 1
        $state.reconciled_from | Should -Be 'agent:implementing'
        @(Get-FakeRuns | ForEach-Object Name) | Should -Contain "implement #50 $script:Title"
        Get-FakePullRequest -Head $script:Branch | Should -BeNullOrEmpty
        @(Get-FakeEngineCalls).Count | Should -Be $engineCalls -Because 'the save starts no model'
        @(Get-FakeDispatches | ForEach-Object { "$($_.Stage) $($_.Issue)" }) | Should -Be @('implement 0')
        @($global:FakeGitHub.Calls | Where-Object { $_ -match 'issues\?state=open' }) | Should -Not -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'the restarted build goes on from the saved branch and ends in one pull request holding the saved work' {
        Invoke-OutlastedBuild -Edits @{ 'docs/long.md' = "# The long build`n" }
        Complete-ImplementRun -ResolvedIssue 50 -BuildOutcome failure
        Get-FakeStateLabel 50 | Should -Be 'agent:backlog'

        $env:GH_TOKEN = 'third-token'
        Add-ImplementRun -Edits @{ 'docs/rest.md' = "# The rest`n" } -Type docs -Description 'finish the long build'
        Add-ReviewVerdict
        Invoke-Orchestration -IssueNumber 50 -From implement

        $prs = @($global:FakeGitHub.PullRequests | Where-Object { $_.Head -eq $script:Branch })
        $prs.Count | Should -Be 1 -Because (Get-JourneyStory 50)
        @(Get-FakePrDiff -PR $prs[0] -Shape names) | Sort-Object | Should -Be @('docs/long.md', 'docs/rest.md')
        @(git --git-dir $script:repo.Remote log --format=%s "$($prs[0].HeadSha)" -2) | Should -Be @('docs(#50): finish the long build', "feat(#50): $script:Title")
        Assert-JourneyClean
    }

    It 'never saves a file on the secrets denylist' {
        Invoke-OutlastedBuild -Edits @{ 'docs/long.md' = "# The long build`n"; 'config/app.key' = "not for git`n" }

        Complete-ImplementRun -ResolvedIssue 50 -BuildOutcome failure

        Get-RemoteFiles $script:repo -Branch $script:Branch | Should -Be @('docs/long.md')
        (Get-FakeComments 50 | Where-Object { $_.Body.StartsWith('🤖 Secrets Denylist') }).Body | Should -Match 'config/app\.key'
        @(Get-SaveComments).Count | Should -Be 1
        Assert-JourneyClean
    }

    It 'hands the issue to the owner once the saves reach MaxReconcile' {
        foreach ($round in 1..$script:cap) {
            Invoke-OutlastedBuild -Edits @{ "docs/part$round.md" = "# Part $round`n" } -Token "first-$round"
            Complete-ImplementRun -ResolvedIssue 50 -BuildOutcome failure
            Get-FakeStateLabel 50 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 50)
            (Get-CarrierState 50).reconcile_count | Should -Be $round
        }

        $last = $script:cap + 1
        Invoke-OutlastedBuild -Edits @{ "docs/part$last.md" = "# Part $last`n" } -Token "first-$last"
        Complete-ImplementRun -ResolvedIssue 50 -BuildOutcome failure

        Get-FakeStateLabel 50 | Should -Be 'agent:failed' -Because (Get-JourneyStory 50)
        $giveUp = @(Get-FakeComments 50)[-1].Body
        $giveUp | Should -BeLike '🤖❌ Build outlasted its sign-in again — needs you*'
        $giveUp | Should -Match "restarted $script:cap time\(s\)"
        $giveUp.Contains("``$script:Branch``") | Should -BeTrue
        @(Get-SaveComments).Count | Should -Be $script:cap
        Get-RemoteFiles $script:repo -Branch $script:Branch | Should -Contain "docs/part$last.md" -Because 'the last build''s work is saved too'
        (Get-CarrierState 50).failed_at | Should -Be 'implement'
        Assert-JourneyClean
    }

    It 'ends red naming the rejected push, leaves the issue as it is and still moves the queue' {
        Add-FakeIssue -Number 51 -Title 'Name the queue' -Body (New-PlannedIssueBody -Number 51) -Labels @('agent:backlog')
        Invoke-OutlastedBuild -Edits @{ 'docs/long.md' = "# The long build`n" }
        $hook = Join-Path $script:repo.Remote 'hooks/pre-receive'
        Set-Content -LiteralPath $hook -Value "#!/bin/sh`necho 'refused by the branch rules of this test' >&2`nexit 1`n" -NoNewline
        & chmod +x $hook

        { Complete-ImplementRun -ResolvedIssue 50 -BuildOutcome failure } |
            Should -Throw '*failed at saving the work to the feature branch*git push failed*refused by the branch rules of this test*'

        Get-FakeStateLabel 50 | Should -Be 'agent:implementing'
        @(Get-SaveComments) | Should -BeNullOrEmpty
        Get-RemoteBranches $script:repo | Should -Not -Contain $script:Branch
        @(Get-FakeDispatches | ForEach-Object { "$($_.Stage) $($_.Issue)" }) | Should -Be @('implement 0')
        Assert-JourneyClean
    }

    It 'leaves a build whose sign-in ended at agent:reviewing to the recovery pass, and merges only after a new approval' {
        # A wait that never sees the refusal ends in seconds, not in 15 minutes.
        Set-OrchestratorSetting -Name RequiredChecksTimeoutSeconds -Value 5
        Set-FakeChecks -Conclusions @{ @(Get-OrchestratorSetting -Name RequiredChecks)[0] = $null }
        Add-ImplementRun -Edits @{ 'docs/long.md' = "# The long build`n" } -Type docs -Description 'describe the long build'
        Add-ReviewVerdict
        Set-FakeSignInEnd -Token 'first-token' -Match 'actions/runs\?head_sha=' -After 1
        $env:GH_TOKEN = 'first-token'
        { Invoke-Orchestration -IssueNumber 50 -From implement } | Should -Throw '*(HTTP 401)*'
        Get-FakeStateLabel 50 | Should -Be 'agent:reviewing' -Because (Get-JourneyStory 50)
        @($global:FakeGitHub.Calls | Where-Object { $_ -match 'actions/runs\?head_sha=' }).Count | Should -Be 2 -Because 'the second read was refused, and none follows it'
        $env:GH_TOKEN = 'second-token'; $env:FIRST_TOKEN = 'first-token'
        Set-FakeChecks
        $pr       = Get-FakePullRequest -Head $script:Branch
        $comments = @(Get-FakeComments 50).Count

        Complete-ImplementRun -ResolvedIssue 50 -BuildOutcome failure

        Get-FakeStateLabel 50 | Should -Be 'agent:reviewing'
        @(Get-FakeComments 50).Count | Should -Be $comments
        $pr.State | Should -Be 'OPEN'

        # The recovery pass restarts it on its own counter.
        Set-FakeIssueIdle -Number 50 -Minutes ((Get-OrchestratorSetting -Name StuckAfterMinutes) + 1)
        $null = Invoke-Reconciliation -AfterRun
        Get-FakeStateLabel 50 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 50)
        (Get-CarrierState 50).reconciled_from | Should -Be 'agent:reviewing'
        $pr.State | Should -Be 'OPEN'

        Add-ImplementRun -Edits @{ 'docs/rest.md' = "# The rest`n" } -Type docs -Description 'finish the long build'
        Add-ReviewVerdict
        Invoke-Orchestration -IssueNumber 50 -From implement

        Get-FakeStateLabel 50 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 50)
        $pr.State | Should -Be 'MERGED'
        @(Get-FakeEngineCalls -Task Review).Count | Should -Be 2
        Assert-JourneyClean
    }

    Context 'within the hour' {
        It 'a build that succeeded drains with the calls it made before' {
            $env:GH_TOKEN = 'first-token'
            Add-ImplementRun -Edits @{ 'docs/short.md' = "# Short`n" } -Type docs -Description 'keep it short'
            Add-ReviewVerdict
            Invoke-Orchestration -IssueNumber 50 -From implement
            $env:GH_TOKEN = 'second-token'; $env:FIRST_TOKEN = 'first-token'
            $comments = @(Get-FakeComments 50).Count

            $global:FakeGitHub.Calls.Clear()
            Complete-ImplementRun -ResolvedIssue 50 -BuildOutcome success
            $now = @($global:FakeGitHub.Calls)
            $global:FakeGitHub.Calls.Clear()
            Complete-ImplementRun -ResolvedIssue 50
            $before = @($global:FakeGitHub.Calls)

            $now | Should -Be $before
            @($now | Where-Object { $_ -match '--include' }) | Should -BeNullOrEmpty
            @(Get-FakeComments 50).Count | Should -Be $comments
            Assert-JourneyClean
        }

        It 'a build that failed on a GitHub outage, its sign-in still accepted, is left to the recovery pass' {
            Add-ImplementRun -Edits @{ 'docs/long.md' = "# The long build`n" } -During { Set-FakeGhFailure -Match 'issues/50 --jq' -Times 3 }
            $env:GH_TOKEN = 'first-token'
            { Invoke-Orchestration -IssueNumber 50 -From implement } | Should -Throw '*HTTP 503*'
            $env:GH_TOKEN = 'second-token'; $env:FIRST_TOKEN = 'first-token'
            $comments = @(Get-FakeComments 50).Count

            $global:FakeGitHub.Calls.Clear()
            Complete-ImplementRun -ResolvedIssue 50 -BuildOutcome failure
            $now = @($global:FakeGitHub.Calls)
            $global:FakeGitHub.Calls.Clear()
            Complete-ImplementRun -ResolvedIssue 50
            $before = @($global:FakeGitHub.Calls)

            @($now | Where-Object { $_ -match '--include' }).Count | Should -Be 1 -Because 'one probe asks whether GitHub still accepts the first token'
            @($now | Where-Object { $_ -notmatch '--include' }) | Should -Be $before
            Get-FakeStateLabel 50 | Should -Be 'agent:implementing'
            @(Get-FakeComments 50).Count | Should -Be $comments
            Get-RemoteBranches $script:repo | Should -Not -Contain $script:Branch
            Assert-JourneyClean
        }
    }
}
