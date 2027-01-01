#Requires -Version 7.0
<#
    Outlasted sign-in journeys (#665, #703) — an implement run whose build takes longer than the
    hour its first GitHub sign-in lasts. The build step's agent finishes, and from then on
    GitHub refuses the first token (the fake's RefuseTokens: HTTP 401), so the build step
    ends red at agent:implementing with its work left on the runner. The drain step then
    runs on the job's second sign-in and saves that work: committed and pushed to the
    feature branch, one 🤖 comment, and the issue restarted from that branch, counted
    against MaxReconcile. When the sign-in ends later, at agent:reviewing, the drain step
    puts an approved pull request through the merge step again, or restarts the issue when
    the review had not approved the newest commit.

    Each journey runs the build step as the workflow does (Invoke-Orchestration with the
    first token as GH_TOKEN) and the drain step as the workflow does (Complete-ImplementRun
    -BuildOutcome, with the second token as GH_TOKEN and the first as FIRST_TOKEN). Paths:
    saved and restarted; the restarted build ending in one pull request; a denylisted file
    never saved; saves up to the cap and agent:failed; a push that is rejected while the
    queue still moves; a sign-in that ends in the merge step (merged, held for a protected
    file, a required check that fails, a merge commit that was never pushed) or during the
    review; and runs that end within the hour, which make the calls they made
    before.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'Journey.ps1')

    $script:Title  = 'Save the long build'
    $script:Branch = 'feature/50-save-long-build'

    # The build step of one implement run of issue 50 that outlasts its sign-in: the agent
    # edits -Edits, and from its finish GitHub refuses the run's token (-Token). The step
    # ends red, its label left as it is. Then the drain step's tokens: the second sign-in as
    # GH_TOKEN, the first as FIRST_TOKEN.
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

    # The build step of one implement run of issue 50 whose sign-in ends at agent:reviewing,
    # at the call -End names (Set-FakeSignInEnd's parameters) or while the review runs
    # (-InReview). -InReviewDo is what someone else does during the review. Ends as
    # Invoke-OutlastedBuild does: a red step, then the drain step's tokens.
    function Invoke-OutlastedReview {
        param([hashtable]$Edits = @{ 'docs/long.md' = "# The long build`n" }, [hashtable]$End, [switch]$InReview, [scriptblock]$InReviewDo = $null)
        Add-ImplementRun -Edits $Edits -Message 'docs(#50): describe the long build'
        if ($InReview) { $InReviewDo = { $global:FakeGitHub.RefuseTokens.Add('first-token') } }
        Add-ReviewVerdict -During $InReviewDo
        if ($End) { Set-FakeSignInEnd -Token 'first-token' @End }
        $env:GH_TOKEN = 'first-token'
        { Invoke-Orchestration -IssueNumber 50 -From implement } | Should -Throw '*(HTTP 401)*'
        Get-FakeStateLabel 50 | Should -Be 'agent:reviewing' -Because (Get-JourneyStory 50)
        $env:GH_TOKEN    = 'second-token'
        $env:FIRST_TOKEN = 'first-token'
    }

    # The second read of the required checks: the first one answers.
    $script:InCheckWait = @{ Match = 'actions/runs\?head_sha='; After = 1 }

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
        Remove-Variable -Name OutlastedToken, OutlastedRepo -Scope Global -ErrorAction SilentlyContinue
        Stop-Journey $script:repo
    }

    It 'saves the work to the feature branch, comments once and restarts the issue from it' {
        # Queued behind it: the drain still dispatches the queue.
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
        # The queue's next build is dispatched, and the recovery pass read the open issues.
        @(Get-FakeDispatches | ForEach-Object { "$($_.Stage) $($_.Issue)" }) | Should -Be @('implement 0')
        @($global:FakeGitHub.Calls | Where-Object { $_ -match 'issues\?state=open' }) | Should -Not -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'the restarted build goes on from the saved branch and ends in one pull request holding the saved work' {
        Invoke-OutlastedBuild -Edits @{ 'docs/long.md' = "# The long build`n" }
        Complete-ImplementRun -ResolvedIssue 50 -BuildOutcome failure
        Get-FakeStateLabel 50 | Should -Be 'agent:backlog'

        # The restart's run, on its own sign-in, finishes within the hour.
        $env:GH_TOKEN = 'third-token'
        Add-ImplementRun -Edits @{ 'docs/rest.md' = "# The rest`n" } -Message 'docs(#50): finish the long build'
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

    Context 'at agent:reviewing' {
        BeforeEach {
            # A wait that never sees the refusal ends in seconds, not in 15 minutes.
            Set-OrchestratorSetting -Name RequiredChecksTimeoutSeconds -Value 5
            $script:check = @(Get-OrchestratorSetting -Name RequiredChecks)[0]
            Set-FakeChecks -Conclusions @{ $script:check = $null }
        }

        It 'ends the wait for the checks at the first refused read, and the drain merges the approved pull request' {
            Invoke-OutlastedReview -End $script:InCheckWait
            @($global:FakeGitHub.Calls | Where-Object { $_ -match 'actions/runs\?head_sha=' }).Count | Should -Be 2 -Because 'the second read was refused, and none follows it'
            @(Get-FakeCommentHeadings 50 | Where-Object { $_ -like '🤖❌*' -or $_ -like '🤖⚠️*' }) | Should -BeNullOrEmpty
            $engineCalls = @(Get-FakeEngineCalls).Count
            $pr = Get-FakePullRequest -Head $script:Branch
            Set-FakeChecks

            Complete-ImplementRun -ResolvedIssue 50 -BuildOutcome failure

            Get-FakeStateLabel 50 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 50)
            @($global:FakeGitHub.PullRequests).Count | Should -Be 1
            $pr.State | Should -Be 'MERGED'
            Get-RemoteFileContent $script:repo -Branch main -Path 'docs/long.md' | Should -Be '# The long build'
            $comments = @(Get-SaveComments)
            $comments.Count | Should -Be 1 -Because (Get-JourneyStory 50)
            $comments[0].Body | Should -Match "pull request #$($pr.Number)\b"
            # The owner reads why before the merge step goes on.
            $headings = @(Get-FakeCommentHeadings 50)
            $headings.IndexOf(($comments[0].Body -split "`n")[0]) | Should -BeLessThan $headings.IndexOf('🤖✅ Merged')
            @(Get-FakeEngineCalls).Count | Should -Be $engineCalls -Because 'nothing is built or reviewed again'
            (Get-CarrierState 50).PSObject.Properties['reconcile_count'] | Should -BeNullOrEmpty
            $env:GIT_CONFIG_COUNT | Should -BeNullOrEmpty -Because 'git''s credential is put back'
            Assert-JourneyClean
        }

        It 'holds the approved pull request for the owner when it changes a file that waits' {
            Invoke-OutlastedReview -Edits @{ 'CONTEXT.md' = (Get-GlossaryText -Rows '| Journey | A test that follows an issue |') } -End $script:InCheckWait
            $engineCalls = @(Get-FakeEngineCalls).Count
            Set-FakeChecks

            Complete-ImplementRun -ResolvedIssue 50 -BuildOutcome failure

            Get-FakeStateLabel 50 | Should -Be 'human:approval' -Because (Get-JourneyStory 50)
            $pr = Get-FakePullRequest -Head $script:Branch
            $pr.State | Should -Be 'OPEN'
            $pr.IsDraft | Should -BeFalse
            (Get-FakeCommentHeadings 50)[-1] | Should -Be '🤖⏸ Held for human approval'
            @(Get-SaveComments).Count | Should -Be 1
            @(Get-FakeEngineCalls).Count | Should -Be $engineCalls
            (Get-CarrierState 50).PSObject.Properties['reconcile_count'] | Should -BeNullOrEmpty
            Assert-JourneyClean
        }

        It 'restarts the issue once, counted, when the sign-in ended before the review approved' {
            Invoke-OutlastedReview -InReview
            $engineCalls = @(Get-FakeEngineCalls).Count

            Complete-ImplementRun -ResolvedIssue 50 -BuildOutcome failure

            Get-FakeStateLabel 50 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 50)
            $state = Get-CarrierState 50
            $state.reconcile_count | Should -Be 1
            $state.reconciled_from | Should -Be 'agent:implementing'
            $comments = @(Get-SaveComments)
            $comments.Count | Should -Be 1
            $comments[0].Body | Should -Match "restart 1 of $script:cap"
            (Get-FakePullRequest -Head $script:Branch).State | Should -Be 'OPEN'
            @(Get-FakeRuns | Where-Object { $_.Name -eq "implement #50 $script:Title" }).Count | Should -Be 1
            @(Get-FakeEngineCalls).Count | Should -Be $engineCalls
            Assert-JourneyClean
        }

        It 'records the attempt and restarts the issue, counted, when a required check fails in the second merge step' {
            Invoke-OutlastedReview -End $script:InCheckWait
            Set-FakeChecks -Conclusions @{ $script:check = 'failure' }

            Complete-ImplementRun -ResolvedIssue 50 -BuildOutcome failure

            Get-FakeStateLabel 50 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 50)
            $state = Get-CarrierState 50
            $state.reconcile_count | Should -Be 1
            $state.reconciled_from | Should -Be 'agent:implementing'
            $failed = @($state.attempts)[-1]
            $failed.stage | Should -Be 'ship'
            $failed.reason | Should -Match "CI checks failed.*$script:check"
            @(Get-SaveComments).Count | Should -Be 1 -Because 'the failure and the restart are not a second outlasted build'
            @(Get-FakeCommentHeadings 50) | Should -Contain '🤖❌ CI Failed'
            (Get-FakePullRequest -Head $script:Branch).State | Should -Be 'OPEN'
            Assert-JourneyClean
        }

        It 'ends red with the label as it is, and still moves the queue, when <Read> cannot be read in the second merge step' -ForEach @(
            # The merge step's first read; the drain's own label read answers.
            @{ Read = 'the labels';        Match = 'issues/50/labels --jq';     After = 1 }
            @{ Read = 'the changed files'; Match = '--paginate .*pulls/\d+/files'; After = 0 }
        ) {
            Add-FakeIssue -Number 51 -Title 'Name the queue' -Body (New-PlannedIssueBody -Number 51) -Labels @('agent:backlog')
            Invoke-OutlastedReview -End $script:InCheckWait
            Set-FakeChecks
            Set-FakeGhFailure -Match $Match -After $After -Times 3

            { Complete-ImplementRun -ResolvedIssue 50 -BuildOutcome failure } | Should -Throw '*failed at the second merge step*HTTP 503*'

            Get-FakeStateLabel 50 | Should -Be 'agent:reviewing' -Because (Get-JourneyStory 50)
            (Get-CarrierState 50).PSObject.Properties['reconcile_count'] | Should -BeNullOrEmpty
            @(Get-FakeDispatches | ForEach-Object { "$($_.Stage) $($_.Issue)" }) | Should -Be @('implement 0')
            (Get-FakePullRequest -Head $script:Branch).State | Should -Be 'OPEN'
            Assert-JourneyClean
        }

        It 'makes the merge of the default branch again when the sign-in ended before it was pushed' {
            Set-FakeChecks
            $global:OutlastedRepo = $script:repo
            Invoke-OutlastedReview -End @{ Match = 'issues/50/comments'; Body = 'merging main into' } `
                -InReviewDo { $null = Push-RemoteCommit -Repo $global:OutlastedRepo -Files @{ 'docs/other.md' = "# Other`n" } }
            $pr = Get-FakePullRequest -Head $script:Branch
            @(Get-RemoteCommits $script:repo -Branch $script:Branch) | Should -Not -Contain "chore(#50): merge main into $script:Branch"

            Complete-ImplementRun -ResolvedIssue 50 -BuildOutcome failure

            Get-FakeStateLabel 50 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 50)
            $pr.State | Should -Be 'MERGED'
            @(git --git-dir $script:repo.Remote log --format=%s -1 $pr.HeadSha) | Should -Be "chore(#50): merge main into $script:Branch"
            @(Get-SaveComments).Count | Should -Be 1
            Assert-JourneyClean
        }

        It 'leaves a pull request that closed meanwhile to the closed event' {
            Invoke-OutlastedReview -End $script:InCheckWait
            $null = Complete-FakePullRequest -Number (Get-FakePullRequest -Head $script:Branch).Number -Merged -Ready
            $comments = @(Get-FakeComments 50).Count

            Complete-ImplementRun -ResolvedIssue 50 -BuildOutcome failure

            Get-FakeStateLabel 50 | Should -Be 'agent:reviewing'
            @(Get-FakeComments 50).Count | Should -Be $comments
            Assert-JourneyClean
        }
    }

    Context 'within the hour' {
        It 'a build that succeeded drains with the calls it made before' {
            $env:GH_TOKEN = 'first-token'
            Add-ImplementRun -Edits @{ 'docs/short.md' = "# Short`n" } -Message 'docs(#50): keep it short'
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
            # GitHub fails every read of the issue for the rest of the build, within the hour.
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

        It 'a build that failed on a GitHub outage at agent:reviewing, its sign-in still accepted, is left to the recovery pass' {
            Add-ImplementRun -Edits @{ 'docs/long.md' = "# The long build`n" } -Message 'docs(#50): describe the long build'
            Add-ReviewVerdict -During { Set-FakeGhFailure -Match 'issues/50 --jq' -Times 3 }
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
            Get-FakeStateLabel 50 | Should -Be 'agent:reviewing'
            @(Get-FakeComments 50).Count | Should -Be $comments
            Assert-JourneyClean
        }
    }
}
