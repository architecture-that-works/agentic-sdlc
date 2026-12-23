#Requires -Version 7.0
<#
    Run-start journeys — the orchestrator's door (#424). Whether a refine or an implement run
    may start is read from StartsRun in $StateLabels, before the engine is asked, the
    lock is taken or a label is set. A run that may not start stops there and changes
    nothing; a refine run that finds agent:failed re-enters the issue once instead.

    Each journey enters through Invoke-Orchestration the way the real run enters it: an
    implement run with -From implement (the agent:backlog label event, a stage=implement
    dispatch, a run on a person's machine), a refine run with -From refine (an issue
    event, a stage=refine dispatch, the backfill).
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'Journey.ps1')

    # What the owner can see of an issue, and what the run did: its label, body and
    # comments, the label transitions and dispatches, and the engine calls.
    function Get-IssueSnapshot {
        param([int]$Number)
        return [pscustomobject]@{
            Label       = Get-FakeStateLabel $Number
            Body        = (Get-FakeIssue $Number).Body
            Comments    = @(Get-FakeComments $Number).Count
            Transitions = @(Get-FakeTransitions).Count
            Dispatches  = @(Get-FakeDispatches).Count
            EngineCalls = @(Get-FakeEngineCalls).Count
        }
    }

    # Asserts the run changed nothing on issue -Number since -Before, and called no model.
    function Assert-Unchanged {
        param([int]$Number, $Before, [int]$NewComments = 0)
        $after = Get-IssueSnapshot $Number
        $after.Label       | Should -Be $Before.Label -Because (Get-JourneyStory $Number)
        $after.Body        | Should -Be $Before.Body
        $after.Comments    | Should -Be ($Before.Comments + $NewComments)
        $after.Transitions | Should -Be $Before.Transitions
        $after.Dispatches  | Should -Be $Before.Dispatches
        $after.EngineCalls | Should -Be $Before.EngineCalls -Because 'a run that may not start calls no model, not even the readiness check'
        @(Get-FakeCommentHeadings $Number | Where-Object { $_ -like '🤖❌*' }) | Should -BeNullOrEmpty
    }
}

Describe 'Run-start journey' {
    BeforeEach { $script:repo = Start-Journey -Name "RunStart: $($____Pester.CurrentTest.Name)" -Files (Get-JourneyFiles) }
    AfterEach { Stop-Journey $script:repo }

    It 'ends a comment run red with the labels as they were, and no error comment, when the issue cannot be read on any attempt' {
        $open = @([ordered]@{ id = 1; text = 'Greet by first name or full name?'; raised_by = 'refine'
                decision = 'First name — because it reads friendlier'; alternatives = @('Full name — formal') })
        Add-FakeIssue -Number 83 -Title 'Greet the visitor by name' -Body (New-PlannedIssueBody -Number 83 -Unplanned -State @{ open_questions = $open }) -Labels @('human:decision')
        Add-FakeComment -Issue 83 -Body '1A'
        $before = Get-IssueSnapshot 83
        # The owner's reply reaches the comment router; GitHub fails the issue read every time.
        Set-FakeGhFailure -Match 'issues/83 --jq .*title' -Times 3 -Message 'gh: Bad Gateway (HTTP 502)'

        { Invoke-Orchestration -IssueNumber 83 -From comment } | Should -Throw '*Could not read issue #83 (run start) after 3 attempts:*HTTP 502*'

        $after = Get-IssueSnapshot 83
        $after.Label | Should -Be 'human:decision' -Because (Get-JourneyStory 83)
        $after.Body | Should -Be $before.Body
        $after.Comments | Should -Be $before.Comments
        $after.Transitions | Should -Be $before.Transitions
        @(Get-FakeEngineCalls | Where-Object Task -ne 'EngineCheck') | Should -BeNullOrEmpty -Because 'nothing is judged from an issue that was not read'
        @(Get-FakeCommentHeadings 83 | Where-Object { $_ -like '🤖❌*' }) | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'stops an implement run on a shipped issue with the stopped line, and without an error' {
        $pr = Invoke-BuildRound -Number 80 -Edits @{ 'docs/decisions.md' = "# Decisions`n" }
        Get-FakeStateLabel 80 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 80)
        $before = Get-IssueSnapshot 80

        # A stage=implement dispatch by hand, or a run on a person's machine.
        $started = Invoke-Orchestration -IssueNumber 80 -From implement

        $started | Should -BeFalse
        Assert-Unchanged -Number 80 -Before $before -NewComments 1
        @(Get-FakeCommentHeadings 80)[-1] | Should -Be "🤖⏹ Stopped — issue already shipped (PR #$($pr.Number) merged); this round pushes nothing more and opens no pull request."
        Assert-JourneyClean
    }

    It 'starts no round for an implement run on an issue held for the owner''s merge' {
        $null = New-HeldIssue -Number 81 -Title 'Name the journeys in the glossary' -Row '| Journey | A test that follows an issue through the orchestrator |'
        $before = Get-IssueSnapshot 81

        $started = Invoke-Orchestration -IssueNumber 81 -From implement

        $started | Should -BeFalse
        Assert-Unchanged -Number 81 -Before $before
        Assert-JourneyClean
    }

    It 'starts no round for an implement run on an issue waiting on the owner''s decision' {
        $open = @([ordered]@{ id = 1; text = 'Greet by first name or full name?'; raised_by = 'refine'
                decision = 'First name — because it reads friendlier'; alternatives = @('Full name — formal') })
        Add-FakeIssue -Number 82 -Title 'Greet the visitor by name' -Body (New-PlannedIssueBody -Number 82 -Unplanned -State @{ open_questions = $open }) -Labels @('human:decision')
        $before = Get-IssueSnapshot 82

        $started = Invoke-Orchestration -IssueNumber 82 -From implement

        $started | Should -BeFalse
        Assert-Unchanged -Number 82 -Before $before
        Assert-JourneyClean
    }

    It 'starts no <Run> run on a parent split into child issues' -ForEach @(
        @{ Run = 'refine' }
        @{ Run = 'implement' }
    ) {
        Add-FakeIssue -Number 86 -Title 'Greet visitors on every page' -Body (New-PlannedIssueBody -Number 86 -State @{ children = @(87, 88, 89) }) -Labels @('agent:split')
        $before = Get-IssueSnapshot 86

        $started = Invoke-Orchestration -IssueNumber 86 -From $Run

        $started | Should -BeFalse
        Assert-Unchanged -Number 86 -Before $before
        Get-FakeRuns | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 're-enters a failed issue once when a refine run finds it, with the failed run''s error notes' {
        $failed = @{ failed_at = 'plan'; failed_reason = 'Plan returned no paths to modify.' }
        Add-FakeIssue -Number 83 -Title 'Greet the visitor by name' -Body (New-PlannedIssueBody -Number 83 -Unplanned -State $failed) -Labels @('agent:failed')
        Add-FakeComment -Issue 83 -Body "🤖❌ Refine failed after 3 attempts at plan — needs you.`n``````text`nPlan returned no paths to modify.`n``````"

        # A stage=refine dispatch by hand on the failed issue.
        $null = Invoke-Orchestration -IssueNumber 83 -From refine

        # Re-entered through Restart-Issue: the label is cleared and refine is dispatched.
        Get-FakeStateLabel 83 | Should -BeNullOrEmpty -Because (Get-JourneyStory 83)
        $dispatch = @(Get-FakeDispatches)
        $dispatch.Count | Should -Be 1
        $dispatch[0].Stage | Should -Be 'refine'
        $dispatch[0].Issue | Should -Be 83
        # Recorded as a re-entry from agent:failed, in the carrier and in a signal comment,
        # with the error notes the new refine reads in the issue body.
        $reentry = @((Get-CarrierState 83).transitions | Where-Object { $_.PSObject.Properties['reason'] -and $_.reason -eq 'refine from agent:failed' })
        $reentry.Count | Should -Be 1
        $reentry[0].notes | Should -Match 'Plan returned no paths to modify\.'
        $reentry[0].notes | Should -Match 'Refine failed after 3 attempts at plan'
        $headings = @(Get-FakeCommentHeadings 83)
        $headings[-2] | Should -BeLike '🤖🔁 Refine triggered from agent:failed*'
        $headings[-1] | Should -Be '· restarting refine (refine from agent:failed)'
        # The notes hold the 🤖❌ comment's own code block, so the notes' block is fenced
        # with more backticks than any run inside it, and stays one block to its end.
        $reentryBody = @(Get-FakeComments 83)[-2].Body
        $reentryBody -match '(?s)(?<fence>`{3,})text\n(?<notes>.*)\n\k<fence>$' | Should -BeTrue -Because $reentryBody
        $fence = $Matches['fence']
        $inner = @([regex]::Matches($Matches['notes'], '`+') | ForEach-Object { $_.Length } | Measure-Object -Maximum).Maximum
        $inner | Should -BeGreaterOrEqual 3 -Because 'the notes hold a code block of their own'
        $fence.Length | Should -BeGreaterThan $inner
        $Matches['notes'] | Should -Match 'Refine failed after 3 attempts at plan'
        Get-FakeEngineCalls | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'changes nothing for a refine run on a closed issue at agent:failed' {
        $failed = @{ failed_at = 'implement'; failed_reason = 'Tests failed.' }
        Add-FakeIssue -Number 85 -Title 'Greet the visitor by name' -Body (New-PlannedIssueBody -Number 85 -State $failed) -Labels @('agent:failed') -State 'CLOSED'
        $before = Get-IssueSnapshot 85

        # A stage=refine dispatch by hand on the closed, failed issue.
        $started = Invoke-Orchestration -IssueNumber 85 -From refine

        $started | Should -BeFalse
        Assert-Unchanged -Number 85 -Before $before
        (Get-FakeIssue 85).State | Should -Be 'CLOSED'
        Assert-JourneyClean
    }

    It 'hands a failed issue to the owner when it failed again after a re-entry from agent:failed' {
        $earlier = @(
            @{ from = $null; to = 'backlog'; runtime = 'laptop'; timestamp = '2026-11-01T10:00:00Z' }
            @{ from = 'backlog'; to = 'backlog'; reason = 'refine from agent:failed'; notes = 'Reason: Plan returned no paths to modify.'; runtime = 'github-actions'; timestamp = '2026-11-02T10:00:00Z' }
        )
        $failed = @{ failed_at = 'plan'; failed_reason = 'Plan returned no paths to modify, again.'; transitions = $earlier }
        Add-FakeIssue -Number 84 -Title 'Greet the visitor by name' -Body (New-PlannedIssueBody -Number 84 -Unplanned -State $failed) -Labels @('agent:failed')

        $null = Invoke-Orchestration -IssueNumber 84 -From refine

        Get-FakeStateLabel 84 | Should -Be 'human:decision' -Because (Get-JourneyStory 84)
        $last = @(Get-FakeComments 84)[-1].Body
        ($last -split '\r?\n')[0] | Should -BeLike '🤖⏸ Needs your decision — this issue failed again after refine was already triggered from agent:failed*'
        $last | Should -Match 'Plan returned no paths to modify, again\.'
        Get-FakeDispatches | Should -BeNullOrEmpty
        Get-FakeEngineCalls | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'stops an implement run on a blocked issue with no branch and no attempt, and posts one note a repeat start does not repeat' {
        Add-FakeIssue -Number 30 -Title 'Build the shared fake'
        Add-FakeIssue -Number 90 -Title 'Name the journeys' -Body (New-PlannedIssueBody -Number 90) -Labels @('agent:backlog') -BlockedBy 30
        $before = Get-IssueSnapshot 90

        $started = Invoke-Orchestration -IssueNumber 90 -From implement

        $started | Should -BeFalse
        Assert-Unchanged -Number 90 -Before $before -NewComments 1
        @(Get-FakeComments 90)[-1].Body | Should -BeLike '🤖⏸ Build waits on open blockers*- #30 — Build the shared fake*'
        @((Get-CarrierState 90).attempts | Where-Object { $_ }) | Should -BeNullOrEmpty
        git -C $script:repo.Work branch --list 'feature/90-*' | Should -BeNullOrEmpty

        $again = Get-IssueSnapshot 90
        $null = Invoke-Orchestration -IssueNumber 90 -From implement
        Assert-Unchanged -Number 90 -Before $again
        Assert-JourneyClean
    }
}
