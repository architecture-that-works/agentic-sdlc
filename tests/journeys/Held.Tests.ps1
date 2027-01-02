#Requires -Version 7.0
<#
    Held journeys — a pull request held for the owner (human:approval), or left by a
    failed issue, and what the owner does with it. Enters as the workflow does: an owner comment through
    Invoke-Orchestration -From comment (a review on the PR with -PRNumber and -ReviewId, as
    the pr-feedback job passes them), then the implement round it queued
    (-From implement); a ship the owner runs by hand through Invoke-Ship and Resolve-PR,
    as the workflow's stage=ship job does; a merge or close of the PR through
    Complete-HeldPR, with the arguments the pull_request-closed step passes. Asserts
    what the owner sees.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'Journey.ps1')

    $script:Row = '| Journey | A test that follows an issue through the orchestrator |'

    # Rewrites the issue's carrier with its held_for_approval record replaced by -Record,
    # or removed when -Record is $null — the carrier a hold left, or one that never had it.
    function Set-HoldRecord {
        param([int]$Number, $Record)
        $state = Get-CarrierState $Number
        $state.PSObject.Properties.Remove('held_for_approval')
        if ($null -ne $Record) { $state | Add-Member -NotePropertyName held_for_approval -NotePropertyValue $Record }
        $block = & (Get-Module Orchestrator) { param($s) Format-CarrierBlock -State $s } $state
        $issue = Get-FakeIssue $Number
        $issue.Body = [regex]::Replace($issue.Body, '(?s)<!-- AGENT-STATE:BEGIN -->.*?<!-- AGENT-STATE:END -->', { param($m) $block })
    }
}

Describe 'Held journey' {
    BeforeEach { $script:repo = Start-Journey -Name "Held: $($____Pester.CurrentTest.Name)" -Files (Get-JourneyFiles) }
    AfterEach { Stop-Journey $script:repo }

    Context 'a pull request held for the owner' {
        BeforeEach { $script:pr = New-HeldIssue -Number 50 -Title 'Name the journeys in the glossary' -Row $script:Row }

        It 'starts a revision on the same pull request when the owner comments on a held issue' {
            Add-FakeComment -Issue 50 -Body 'Please also say that a journey asserts only what the owner sees.'

            $routed = Invoke-Orchestration -IssueNumber 50 -From comment

            $routed | Should -BeTrue
            # Queued at agent:backlog, whose label event is the implement run; the hold is kept in the carrier.
            Get-FakeStateLabel 50 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 50)
            (Get-CarrierState 50).approval_required | Should -BeTrue
            Get-FakeDispatches | Should -BeNullOrEmpty
            @(Get-FakeRuns | ForEach-Object Name) | Should -Be @('implement #50 Name the journeys in the glossary')
            $pr.IsDraft | Should -BeFalse   # nothing changed the PR yet

            # The queued implement run.
            $revised = Get-GlossaryText -Rows "| Journey | A test that follows an issue through the orchestrator and asserts only what the owner sees |"
            Add-ImplementRun -Edits @{ 'CONTEXT.md' = $revised } -Type docs -Description 'say what a journey asserts'
            Add-ReviewVerdict

            Invoke-Orchestration -IssueNumber 50 -From implement

            Get-FakeStateLabel 50 | Should -Be 'human:approval' -Because (Get-JourneyStory 50)
            @($global:FakeGitHub.PullRequests).Count | Should -Be 1
            # A draft again while the round ran, ready again once held.
            $timeline = @(Get-FakePrTimeline $pr.Number)
            $round = $timeline[$timeline.IndexOf('back to draft')..($timeline.Count - 1)]
            $round | Should -Be @('back to draft', 'description rewritten', 'review comment', 'marked ready')
            $pr.State   | Should -Be 'OPEN'
            $pr.IsDraft | Should -BeFalse
            Get-RemoteCommits $repo -Branch $pr.Head | Should -Be @('docs(#50): say what a journey asserts', 'docs(#50): name the journeys in the glossary')
            # The revision read the owner's request.
            (Get-FakeEngineCalls -Task ImplementSmall)[-1].Prompt | Should -Match 'asserts only what the owner sees'
            $headings = Get-FakeCommentHeadings 50
            @($headings | Where-Object { $_ -eq '🤖⏸ Held for human approval' }).Count | Should -Be 2
            $headings[-1] | Should -Be '🤖⏸ Held for human approval'
            Assert-JourneyClean
        }

        It 'starts a revision on the same pull request when the owner requests changes in a review on it' {
            # The owner reviews the held PR: a body, and one inline comment with a suggestion.
            $suggestion = "``````suggestion`n| Journey | A test that asserts only what the owner sees |`n``````"
            $review = Add-FakeReview -PR $pr.Number -State CHANGES_REQUESTED -Body 'Please also say that a journey asserts only what the owner sees.' `
                -Comments @(@{ Path = 'CONTEXT.md'; Line = 7; Body = $suggestion })

            # The relay's dispatch, as the pr-feedback job routes it.
            $routed = Invoke-Orchestration -IssueNumber 50 -From comment -PRNumber $pr.Number -ReviewId $review

            $routed | Should -BeTrue
            Get-FakeStateLabel 50 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 50)
            (Get-CarrierState 50).approval_required | Should -BeTrue
            (Get-FakeCommentHeadings 50)[-1] | Should -Be "· revision queued at agent:backlog — the implement run will pick up the owner's change request"
            @(Get-FakeCommentHeadings $pr.Number) | Should -Be @('· Feedback routed to #50, see the issue.')
            @(Get-FakeRuns | ForEach-Object Name) | Should -Be @('implement #50 Name the journeys in the glossary')

            # The queued implement run.
            $revised = Get-GlossaryText -Rows "| Journey | A test that follows an issue through the orchestrator and asserts only what the owner sees |"
            Add-ImplementRun -Edits @{ 'CONTEXT.md' = $revised } -Type docs -Description 'say what a journey asserts'
            Add-ReviewVerdict

            Invoke-Orchestration -IssueNumber 50 -From implement

            Get-FakeStateLabel 50 | Should -Be 'human:approval' -Because (Get-JourneyStory 50)
            @($global:FakeGitHub.PullRequests).Count | Should -Be 1
            $pr.State | Should -Be 'OPEN'
            Get-RemoteCommits $repo -Branch $pr.Head | Should -Be @('docs(#50): say what a journey asserts', 'docs(#50): name the journeys in the glossary')
            # The round read the review and its inline comment, the suggestion verbatim.
            $prompt = (Get-FakeEngineCalls -Task ImplementSmall)[-1].Prompt
            $prompt | Should -Match 'Please also say that a journey asserts only what the owner sees\.'
            $prompt | Should -Match ([regex]::Escape("CONTEXT.md:7`n$suggestion"))
            # The record stays on the issue; the PR still has its one line.
            @(Get-FakeCommentHeadings 50 | Where-Object { $_ -eq '🤖⏸ Held for human approval' }).Count | Should -Be 2
            @(Get-FakeCommentHeadings $pr.Number) | Should -Be @('· Feedback routed to #50, see the issue.')
            Assert-JourneyClean
        }

        It 'keeps a queued revision queued when the owner runs ship by hand, and holds the PR again once the revision''s run is lost' {
            Add-FakeComment -Issue 50 -Body 'Please also say that a journey asserts only what the owner sees.'
            $null = Invoke-Orchestration -IssueNumber 50 -From comment
            Get-FakeStateLabel 50 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 50)

            # The owner runs stage=ship, as the workflow's ship job does. The PR is still
            # held (the carrier's approval_required), and a queued issue is not held again
            # in place: the state machine refuses agent:backlog → human:approval. The hold
            # comment goes out before the label (#655), so this refused hold posts it once more.
            { Invoke-Ship -IssueNumber 50 -PRNumber (Resolve-PR -IssueNumber 50) } | Should -Throw '*not allowed*'

            Get-FakeStateLabel 50 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 50)
            (Get-CarrierState 50).approval_required | Should -BeTrue
            @(Get-FakeCommentHeadings 50 | Where-Object { $_ -eq '🤖⏸ Held for human approval' }).Count | Should -Be 2
            $pr.State   | Should -Be 'OPEN'
            Get-RemoteFileContent $repo -Branch main -Path 'CONTEXT.md' | Should -Be (Get-GlossaryText).TrimEnd("`n")

            # The revision's run starts and its runner is lost; the owner runs stage=ship
            # again, and the pull request is held for them again.
            $null = Remove-FakeLabel -Number 50 -Label 'agent:backlog'
            Add-FakeLabel -Number 50 -Label 'agent:implementing'
            $null = Invoke-Ship -IssueNumber 50 -PRNumber (Resolve-PR -IssueNumber 50)

            Get-FakeStateLabel 50 | Should -Be 'human:approval' -Because (Get-JourneyStory 50)
            @(Get-FakeCommentHeadings 50 | Where-Object { $_ -eq '🤖⏸ Held for human approval' }).Count | Should -Be 3
            $pr.State   | Should -Be 'OPEN'
            $pr.IsDraft | Should -BeFalse
            Get-RemoteFileContent $repo -Branch main -Path 'CONTEXT.md' | Should -Be (Get-GlossaryText).TrimEnd("`n")
            Assert-JourneyClean
        }

        It 'records the hold in the carrier, and a ship the owner runs again on the held PR adds nothing' {
            $record = (Get-CarrierState 50).held_for_approval
            $record.pr  | Should -Be $pr.Number
            $record.sha | Should -Match '^[0-9a-f]{40}$'
            ([datetime]$record.at).ToUniversalTime() | Should -BeLessOrEqual (Get-Date).ToUniversalTime()
            $comments = @(Get-FakeComments 50).Count

            $merged = Invoke-Ship -IssueNumber 50 -PRNumber (Resolve-PR -IssueNumber 50)

            $merged | Should -BeFalse
            Get-FakeStateLabel 50 | Should -Be 'human:approval' -Because (Get-JourneyStory 50)
            @(Get-FakeComments 50).Count | Should -Be $comments
            $pr.State | Should -Be 'OPEN'
            Assert-JourneyClean
        }

        # Already held is the label and the carrier's record for this PR — never a comment's
        # text: a hold comment with no record behind it is announced again.
        It 'holds and announces the PR again when the owner runs ship and <Case>' -ForEach @(
            @{ Case = 'the carrier records no hold, though a comment carries the hold heading'; Record = 'none' }
            @{ Case = 'the carrier records the hold of another PR';                             Record = 'other' }
        ) {
            $value = if ($Record -eq 'other') { [pscustomobject]@{ pr = $pr.Number + 100; sha = ('0' * 40); at = '2026-11-01T10:00:00.0000000Z' } } else { $null }
            Set-HoldRecord -Number 50 -Record $value
            Add-FakeComment -Issue 50 -Body "🤖⏸ Held for human approval`n`nAs the orchestrator said above."
            @(Get-FakeComments 50 | Where-Object { $_.Body -like '🤖⏸ Held for human approval*' }).Count | Should -Be 2

            $merged = Invoke-Ship -IssueNumber 50 -PRNumber (Resolve-PR -IssueNumber 50)

            $merged | Should -BeFalse
            Get-FakeStateLabel 50 | Should -Be 'human:approval' -Because (Get-JourneyStory 50)
            @(Get-FakeCommentHeadings 50 | Where-Object { $_ -eq '🤖⏸ Held for human approval' }).Count | Should -Be 3 -Because 'the orchestrator announced it again'
            (Get-FakeComments 50)[-1].Body | Should -Match "PR #$($pr.Number) is green on commit"
            (Get-CarrierState 50).held_for_approval.pr | Should -Be $pr.Number
            $pr.State | Should -Be 'OPEN'
            Assert-JourneyClean
        }

        It 'fails the issue when the owner closes the held pull request without merging it' {
            $closed = Complete-FakePullRequest -Number $pr.Number

            Complete-HeldPR @closed

            Get-FakeStateLabel 50 | Should -Be 'agent:failed' -Because (Get-JourneyStory 50)
            (Get-FakeCommentHeadings 50)[-1] | Should -Be "🤖⏸ PR #$($pr.Number) closed without merging"
            $pr.State | Should -Be 'CLOSED'
            Get-RemoteFileContent $repo -Branch main -Path 'CONTEXT.md' | Should -Be (Get-GlossaryText).TrimEnd("`n")
            Assert-JourneyClean
        }

        It 'ships the issue when the owner merges the held pull request' {
            $merged = Complete-FakePullRequest -Number $pr.Number -Merged

            Complete-HeldPR @merged

            Get-FakeStateLabel 50 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 50)
            $headings = Get-FakeCommentHeadings 50
            $headings[-1] | Should -Be '🤖✅ Merged'
            (Get-FakeComments 50)[-1].Body | Should -Match "PR #$($pr.Number) merged"
            $pr.State | Should -Be 'MERGED'
            Get-RemoteFileContent $repo -Branch main -Path 'CONTEXT.md' | Should -Be (Get-GlossaryText -Rows $Row).TrimEnd("`n")
            # The workflow's closed event for an issue that already shipped changes nothing.
            $count = @(Get-FakeComments 50).Count
            Complete-HeldPR @merged
            @(Get-FakeComments 50).Count | Should -Be $count
            Get-FakeStateLabel 50 | Should -Be 'agent:shipped'
            Assert-JourneyClean
        }

        It 'starts the build of the issue the held pull request blocked when the owner merges it, with no recovery pass' {
            # Planned while #50 was held, so it waits on it; last active minutes ago, which
            # the recovery pass would read as fresh for StuckAfterMinutes (#652).
            Add-FakeIssue -Number 51 -Title 'Name the fakes in the glossary' -Body (New-PlannedIssueBody -Number 51) -Labels @('agent:backlog') -BlockedBy 50 -IdleMinutes 4
            $merged = Complete-FakePullRequest -Number $pr.Number -Merged

            # The pull_request-closed job, then the closed issue's job: clear it, start the queue.
            Complete-HeldPR @merged
            Close-FakeIssue -Number 50
            $null = Complete-ClosedIssue -IssueNumber 50
            Start-UnblockedQueue -IssueNumber 50 | Should -Be 'started'

            @(Get-FakeDispatches | ForEach-Object { "$($_.Stage) $($_.Issue)" }) | Should -Be @('implement 0')
            # The dispatched run resolves issue 0 to the freed issue and passes the door.
            Get-NextQueuedIssue | Should -Be 51
            Add-ImplementRun -Edits @{ 'CONTEXT.md' = (Get-GlossaryText -Rows $Row, '| Fake | A stand-in for GitHub in the journeys |') } -Type docs -Description 'name the fakes in the glossary'
            Add-ReviewVerdict
            $null = Invoke-Orchestration -IssueNumber 51 -From implement

            Get-FakeStateLabel 51 | Should -Be 'human:approval' -Because (Get-JourneyStory 51)
            @(Get-FakeCommentHeadings 51 | Where-Object { $_ -like '· restarting*' -or $_ -like '🤖⏸ Build waits*' }) | Should -BeNullOrEmpty
            Assert-JourneyClean
        }

        Context 'paused by an owner comment while the allowance is spent' {
            BeforeEach {
                Add-FakeComment -Issue 50 -Body 'Please also say that a journey asserts only what the owner sees.'
                Add-EngineResult -Task EngineCheck -Outcome usage_limit
                $null = Invoke-Orchestration -IssueNumber 50 -From comment
                Get-FakeStateLabel 50 | Should -Be 'agent:paused' -Because (Get-JourneyStory 50)
                $pr.State   | Should -Be 'OPEN'
                $pr.IsDraft | Should -BeFalse
            }

            It 'ships the paused issue when the owner merges its pull request' {
                $merged = Complete-FakePullRequest -Number $pr.Number -Merged

                Complete-HeldPR @merged

                Get-FakeStateLabel 50 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 50)
                (Get-FakeCommentHeadings 50)[-1] | Should -Be '🤖✅ Merged'
                (Get-FakeComments 50)[-1].Body | Should -Match "PR #$($pr.Number) merged"
                Get-RemoteFileContent $repo -Branch main -Path 'CONTEXT.md' | Should -Be (Get-GlossaryText -Rows $Row).TrimEnd("`n")
                Assert-JourneyClean
            }

            It 'fails the paused issue when the owner closes its pull request, and does not resume it when the pause is due' {
                $closed = Complete-FakePullRequest -Number $pr.Number

                Complete-HeldPR @closed

                Get-FakeStateLabel 50 | Should -Be 'agent:failed' -Because (Get-JourneyStory 50)
                (Get-FakeCommentHeadings 50)[-1] | Should -Be "🤖⏸ PR #$($pr.Number) closed without merging"

                # The pause falls due; the run that resumes due pauses leaves the issue alone.
                $issue = Get-FakeIssue 50
                $issue.Body = $issue.Body -replace '"paused_until":\s*"[^"]+"', "`"paused_until`": `"$((Get-Date).ToUniversalTime().AddMinutes(-5).ToString('o'))`""
                ([datetime](Get-CarrierState 50).paused_until).ToUniversalTime() | Should -BeLessThan (Get-Date).ToUniversalTime()
                $comments = @(Get-FakeComments 50).Count
                $calls    = @(Get-FakeEngineCalls).Count

                Resume-PausedIssues

                Get-FakeStateLabel 50 | Should -Be 'agent:failed' -Because (Get-JourneyStory 50)
                @(Get-FakeComments 50).Count | Should -Be $comments
                @(Get-FakeEngineCalls).Count | Should -Be $calls
                Get-FakeDispatches | Should -BeNullOrEmpty
                Assert-JourneyClean
            }
        }
    }

    It 'ships an issue the orchestrator failed when the owner fixes its pull request by hand and merges it' {
        $max = Get-OrchestratorSetting -Name MaxRetries
        Add-FakeIssue -Number 51 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 51) -Labels @('agent:backlog')
        Set-FakeChecks -Conclusions @{ test = 'failure' }
        foreach ($n in 1..$max) {
            Add-ImplementRun -Edits @{ 'docs/journeys.md' = "# Journeys`n`nTake $n.`n" } -Type docs -Description "describe the journeys, take $n"
            Add-ReviewVerdict
        }
        Invoke-Orchestration -IssueNumber 51 -From implement
        Get-FakeStateLabel 51 | Should -Be 'agent:failed' -Because (Get-JourneyStory 51)
        $failed = @($global:FakeGitHub.PullRequests)[0]

        # The owner fixes the branch, marks the draft ready and merges it.
        $null = Push-RemoteCommit $repo -Branch $failed.Head -Files @{ 'docs/journeys.md' = "# Journeys`n`nFixed by hand.`n" } -Message 'docs(#51): fix by hand'
        $merged = Complete-FakePullRequest -Number $failed.Number -Merged -Ready
        Complete-HeldPR @merged

        Get-FakeStateLabel 51 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 51)
        (Get-FakeCommentHeadings 51)[-1] | Should -Be '🤖✅ Merged'
        Get-RemoteFileContent $repo -Branch main -Path 'docs/journeys.md' | Should -Be "# Journeys`n`nFixed by hand."
        Assert-JourneyClean
    }
}
