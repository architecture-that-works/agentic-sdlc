#Requires -Version 7.0
<#
    Build journeys — a queued issue (agent:backlog) through implement, review and ship.
    Enters through Invoke-Orchestration -From implement, as the workflow's implement job
    does, and asserts what the owner sees: the label, the comments, the pull request,
    and what was pushed to the remote.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'Journey.ps1')

    # A page under docs/: inside WritablePaths and on no list that waits, so with no merge
    # mode set a change to it alone is merged by the workflow without the owner.
    function Get-DocsEdit {
        param([string]$Line = 'A journey follows an issue through the orchestrator.')
        return @{ 'docs/journeys.md' = "# Journeys`n`n$Line`n" }
    }

    function Get-PullRequests { return @($global:FakeGitHub.PullRequests) }
}

Describe 'Build journey' {
    BeforeEach { $script:repo = Start-Journey -Name "Build: $($____Pester.CurrentTest.Name)" -Files (Get-JourneyFiles) }
    AfterEach {
        Remove-Variable -Name ApprovalAfterRejection, BuildRepo, InExtraRound, CountAtReview -Scope Global -ErrorAction SilentlyContinue
        Stop-Journey $script:repo
    }

    It 'implements and reviews a change to a file that waits, then holds it ready for the owner' {
        Add-FakeIssue -Number 12 -Title 'Name the journeys in the glossary' -Body (New-PlannedIssueBody -Number 12) -Labels @('agent:backlog')
        Add-ImplementRun -Edits @{ 'CONTEXT.md' = (Get-GlossaryText -Rows '| Journey | A test that follows an issue through the orchestrator |') } `
            -Type docs -Description 'name the journeys in the glossary'
        Add-ReviewVerdict

        Invoke-Orchestration -IssueNumber 12 -From implement

        Get-FakeStateLabel 12 | Should -Be 'human:approval' -Because (Get-JourneyStory 12)
        $branch = 'feature/12-name-journeys-glossary'
        $pr = Get-FakePullRequest -Head $branch
        $pr.State   | Should -Be 'OPEN'
        $pr.IsDraft | Should -BeFalse
        $pr.Body    | Should -Match 'Closes #12'
        # A draft while the round ran — reviewed as a draft — and ready once held.
        Get-FakePrTimeline $pr.Number | Should -Be @("opened as draft from $branch", 'review comment', 'marked ready')
        Get-RemoteBranches $repo | Should -Contain $branch
        Get-RemoteCommits $repo -Branch $branch | Should -Be @('docs(#12): name the journeys in the glossary')
        Get-RemoteFiles $repo -Branch $branch | Should -Be @('CONTEXT.md')
        # The implementing agent is told to read both context documents.
        (Get-FakeEngineCalls -Task ImplementSmall)[0].Prompt | Should -Match 'Read AGENTS\.md, CONTEXT\.md and TEMPLATE\.md first'

        $headings = Get-FakeCommentHeadings 12
        $headings | Should -Contain '🤖✅ Tests Passing'
        $headings | Should -Contain '🤖 Implementation'
        $headings | Should -Contain '🤖✅ Review Approved'
        $headings[-1] | Should -Be '🤖⏸ Held for human approval'
        $held = (Get-FakeComments 12)[-1].Body
        $held | Should -Match 'It changes files that wait for you'
        $held | Should -Match '(?m)^- `CONTEXT.md` — \+1 -0 — waits in `controlled`, outside the paths that merge in `controlled`$'
        # The carrier names the pull request the review approved.
        (Get-CarrierState 12).review_approval.pr | Should -Be $pr.Number
        @($headings | Where-Object { $_ -like '🤖❌*' }) | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'sets uncommitted work aside before the build and on the return to the default branch' {
        Add-FakeIssue -Number 48 -Title 'Name the journeys in the glossary' -Body (New-PlannedIssueBody -Number 48) -Labels @('agent:backlog')
        Add-Content -LiteralPath (Join-Path $repo.Work 'README.md') -Value 'A line nobody committed.'
        Set-Content -LiteralPath (Join-Path $repo.Work 'notes.txt') -Value 'A file nobody added.'
        Add-ImplementRun -Edits @{ 'CONTEXT.md' = (Get-GlossaryText -Rows '| Journey | A test |') } -Description 'name the journeys in the glossary'
        Add-ReviewVerdict

        Invoke-Orchestration -IssueNumber 48 -From implement

        Get-FakeStateLabel 48 | Should -Be 'human:approval' -Because (Get-JourneyStory 48)
        Get-RemoteFiles $repo -Branch 'feature/48-name-journeys-glossary' | Should -Be @('CONTEXT.md')
        # The round's own stash (README.md) came back although the untracked file's lay on top of it.
        $stashes = @(git -C $repo.Work stash list --format='%s')
        $stashes.Count | Should -Be 2 -Because ($stashes -join ' / ')
        $stashes[0] | Should -BeLike '*: auto: pre-branch-switch from issue #48 orchestrator'
        $stashes[1] | Should -BeLike '*: auto-stash before retry of issue #48'
        git -C $repo.Work stash show --name-only 'stash@{0}' | Should -Be 'README.md'
        git -C $repo.Work ls-tree --name-only 'stash@{1}^3' | Should -Be 'notes.txt'
        Assert-JourneyClean
    }

    It 'starts a second attempt after a review rejection, which is approved and held' {
        Add-FakeIssue -Number 13 -Title 'Name the journeys in the glossary' -Labels @('agent:backlog') `
            -Body (New-PlannedIssueBody -Number 13 -State @{ review_approval = @{ pr = 14; sha = 'a' * 40; at = '2026-11-01T10:10:00Z' } })
        Add-ImplementRun -Edits @{ 'CONTEXT.md' = (Get-GlossaryText -Rows '| Journey | A test |') } -Type docs -Description 'name the journeys in the glossary'
        Add-ReviewVerdict -Verdict rejected -Report 'Fix 1. The definition does not say what a journey follows.'
        # An approval of an earlier round is gone while a new review judges, and a rejection leaves none.
        Add-ImplementRun -Edits @{ 'CONTEXT.md' = (Get-GlossaryText -Rows '| Journey | A test that follows an issue through the orchestrator |') } `
            -Type docs -Description 'say what a journey follows' -During { $global:ApprovalAfterRejection = (Get-CarrierState 13).review_approval }
        Add-ReviewVerdict -Report 'Fix 1 is done; every criterion is met.'

        Invoke-Orchestration -IssueNumber 13 -From implement

        Get-FakeStateLabel 13 | Should -Be 'human:approval' -Because (Get-JourneyStory 13)
        $branch = 'feature/13-name-journeys-glossary'
        $pr = Get-FakePullRequest -Head $branch
        $pr.State   | Should -Be 'OPEN'
        $pr.IsDraft | Should -BeFalse
        $global:ApprovalAfterRejection | Should -BeNullOrEmpty
        (Get-CarrierState 13).review_approval.pr | Should -Be $pr.Number
        @(Get-PullRequests).Count | Should -Be 1
        Get-RemoteCommits $repo -Branch $branch | Should -Be @('docs(#13): say what a journey follows', 'docs(#13): name the journeys in the glossary')

        $headings = Get-FakeCommentHeadings 13
        $headings | Should -Contain '🤖❌ Review Rejected'
        $max = Get-OrchestratorSetting -Name MaxRetries
        $headings | Should -Contain "🤖🔁 Attempt 1/$max failed at **review** — Review rejected the implementation — the latest 🤖❌ Review Rejected comment lists what to fix."
        $headings | Should -Contain '🤖✅ Review Approved'
        @($headings | Where-Object { $_ -eq '🤖 Implementation' }).Count | Should -Be 2
        $headings[-1] | Should -Be '🤖⏸ Held for human approval'
        # The second attempt saw the rejection: it is in the signal history of its prompt.
        (Get-FakeEngineCalls -Task ImplementSmall)[1].Prompt | Should -Match 'Fix 1\. The definition does not say what a journey follows\.'
        Assert-JourneyClean
    }

    It 'sends an approval with a small finding back once, counts no attempt, and merges the next approval with its follow-ups opened' {
        Add-FakeIssue -Number 44 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 44) -Labels @('agent:backlog')
        $fix   = @{ title = 'Say what a table tests'; why = 'docs/journeys.md names the tables and not what they test.' }
        $later = @{ title = 'Link the journeys page'; why = 'No index links the page.'; waits_on_owner = $false }
        $again = @{ title = 'Date the journeys page'; why = 'The page has no date.' }
        Add-ImplementRun -Edits (Get-DocsEdit) -Type docs -Description 'describe the journeys'
        Add-ReviewVerdict -FixNow $fix -Report 'The first report.'
        Add-ImplementRun -Edits (Get-DocsEdit -Line 'A table tests a decision.') -Type docs -Description 'say what a table tests' `
            -During { $global:InExtraRound = Get-CarrierState 44 }
        # The second approval still names a small finding: no second round, it becomes an issue.
        Add-ReviewVerdict -FixNow $again -FollowUps $later -During { $global:CountAtReview = (Get-CarrierState 44).attempt_count }

        Invoke-Orchestration -IssueNumber 44 -From implement

        Get-FakeStateLabel 44 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 44)
        $runs    = @(Get-FakeEngineCalls -Task ImplementSmall)
        $reviews = @(Get-FakeEngineCalls -Task Review)
        $runs.Count    | Should -Be 2
        $reviews.Count | Should -Be 2
        @(Get-PullRequests).Count | Should -Be 1
        # While the extra round runs, the round is recorded and no approval is.
        $global:InExtraRound.review_extra_round.pr | Should -Be (Get-PullRequests)[0].Number
        $global:InExtraRound.review_approval | Should -BeNullOrEmpty
        $global:InExtraRound.attempt_count | Should -Be 1
        $global:CountAtReview | Should -Be 1
        @((Get-CarrierState 44).attempts | ForEach-Object { $_.attempt }) | Should -Be @(1, 1)
        $runs[1].Prompt    | Should -Match ([regex]::Escape("**$($fix.title)** — $($fix.why)"))
        $reviews[0].Prompt | Should -Not -Match 'must be an empty list'
        $reviews[1].Prompt | Should -Match 'must be an empty list'
        $headings = Get-FakeCommentHeadings 44
        @($headings | Where-Object { $_ -eq '🤖 One extra round before the merge' }).Count | Should -Be 1
        @($headings | Where-Object { $_ -match '^🤖(❌|🔁)' }) | Should -BeNullOrEmpty
        $opened = @($global:FakeGitHub.Issues.Values | Where-Object { $_.Number -ne 44 } | Sort-Object Number)
        @($opened.Title) | Should -Be @($later.title, $again.title)
        foreach ($issue in $opened) { $issue.Body | Should -Match '(?m)^Parent: #44$' }
        Assert-JourneyClean
    }

    It 'keeps the approval when the default branch moved during the review and merges in cleanly' {
        Add-FakeIssue -Number 14 -Title 'Name the journeys in the glossary' -Body (New-PlannedIssueBody -Number 14) -Labels @('agent:backlog')
        Add-ImplementRun -Edits @{ 'CONTEXT.md' = (Get-GlossaryText -Rows '| Journey | A test |') } -Type docs -Description 'name the journeys in the glossary'
        $global:BuildRepo = $repo
        $entry = @{ kind = 'a feature is removed that no criterion asks to remove'; description = 'The old glossary row is gone.' }
        Add-ReviewVerdict -NeedsOwner $entry -During { $null = Push-RemoteCommit -Repo $global:BuildRepo -Files @{ 'docs/other.md' = "# Other`n" } }

        Invoke-Orchestration -IssueNumber 14 -From implement

        Get-FakeStateLabel 14 | Should -Be 'human:approval' -Because (Get-JourneyStory 14)
        $branch = 'feature/14-name-journeys-glossary'
        @(Get-RemoteCommits $repo -Branch $branch)[0] | Should -Be "chore(#14): merge main into $branch"
        @((Get-CarrierState 14).review_approval.needs_owner.description) | Should -Be @($entry.description)
        # One hold comment gives every reason.
        $held = (Get-FakeComments 14)[-1].Body
        $held | Should -Match 'It changes files that wait for you'
        $held | Should -Match ([regex]::Escape("**$($entry.kind)** — $($entry.description)"))
        Assert-JourneyClean
    }

    It 'sends back a change whose new test also passes on the old code, naming the test, and merges the attempt that proves it' {
        # The one journey that runs the changed tests on the old code for real. uv takes this
        # repository's environment, so none is built.
        Stop-Journey $script:repo
        $files = (Get-JourneyFiles) + @{ 'src/greeting.py' = "def greet():`n    return 'Hello'`n"; 'tests/app/test_greeting.py' = "def test_old():`n    assert True`n" }
        $script:repo = Start-Journey -Name "Build: $($____Pester.CurrentTest.Name)" -Files $files -RealOldCodeRun
        $project = $env:UV_PROJECT
        $env:UV_PROJECT = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
        try {
            Add-FakeIssue -Number 43 -Title 'Greet the visitor by name' -Body (New-PlannedIssueBody -Number 43) -Labels @('agent:backlog')
            $named = "from src.naming import greet_by_name`n`n`ndef test_named():`n    assert greet_by_name('Ada') == 'Hello Ada'`n"
            $source = "def greet_by_name(name):`n    return f'Hello {name}'`n"
            Add-ImplementRun -Type feat -Description 'greet by name' -Edits @{
                'src/naming.py' = $source
                'tests/app/test_greeting.py' = "from src.greeting import greet`n`n`ndef test_greets():`n    assert greet()`n`n`ndef test_old():`n    assert True`n"
            }
            $weak = 'tests/app/test_greeting.py::test_greets'
            Add-ReviewVerdict -Proof @{ test = $weak }
            # A module only the branch has: it must not be found on the old code.
            Add-ImplementRun -Type test -Description 'prove the name' -Edits @{ 'tests/app/test_naming.py' = $named }
            Add-ReviewVerdict -Proof @{ test = 'tests/app/test_naming.py::test_named' }

            Invoke-Orchestration -IssueNumber 43 -From implement
        } finally { $env:UV_PROJECT = $project }

        Get-FakeStateLabel 43 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 43)
        $prompts = @(Get-FakeEngineCalls -Task Review | ForEach-Object Prompt)
        # test_old was not touched, so it is not run; the branch's own module is not on the old code.
        foreach ($prompt in $prompts) {
            $prompt | Should -Match "ALSO PASS ON THE OLD CODE.*\n- $([regex]::Escape($weak))\n\n"
        }
        $back = @(Get-FakeComments 43 | Where-Object { $_.Body.StartsWith('🤖❌ Review Not Proven') })
        $back.Count | Should -Be 1
        $back[0].Body | Should -Match ([regex]::Escape($weak))
        (Get-FakeEngineCalls -Task ImplementSmall)[1].Prompt | Should -Match 'Review Not Proven'
        $max = Get-OrchestratorSetting -Name MaxRetries
        @(Get-FakeCommentHeadings 43 | Where-Object { $_ -like "🤖🔁 Attempt 1/$max failed at **review***" }).Count | Should -Be 1
        # The comparison leaves no worktree behind.
        @(git -C $repo.Work worktree list).Count | Should -Be 1
        Assert-JourneyClean
    }

    It 'sends back a change that removes a test without a reason, and merges it with one' {
        Stop-Journey $script:repo
        $script:repo = Start-Journey -Name "Build: $($____Pester.CurrentTest.Name)" -Files ((Get-JourneyFiles) + @{ 'tests/app/test_page.py' = "def test_page():`n    pass`n`n`ndef test_stays():`n    pass`n" })
        Add-FakeIssue -Number 44 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 44) -Labels @('agent:backlog')
        Add-ImplementRun -Edits @{ 'tests/app/test_page.py' = "def test_stays():`n    pass`n" } -Type test -Description 'drop the page test'
        Add-ReviewVerdict
        Add-ImplementRun -Edits (Get-DocsEdit) -Type docs -Description 'say why the page test is gone'
        Add-ReviewVerdict -Accounted @{ id = 'W1'; reason = 'The page it tested is gone.' }

        Invoke-Orchestration -IssueNumber 44 -From implement

        Get-FakeStateLabel 44 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 44)
        (Get-FakeEngineCalls -Task Review)[0].Prompt | Should -Match 'W1 — removed test `test_page` \(tests/app/test_page\.py:1\)'
        $back = @(Get-FakeComments 44 | Where-Object { $_.Body.StartsWith('🤖❌ Review Not Proven') })
        $back.Count | Should -Be 1
        $back[0].Body | Should -Match 'W1 has no accepted reason: removed test `test_page`'
        Assert-JourneyClean
    }

    It 'holds a change that deletes stored data, saying why' {
        Add-FakeIssue -Number 45 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 45) -Labels @('agent:backlog')
        Add-ImplementRun -Edits (Get-DocsEdit) -Type docs -Description 'describe the journeys'
        $entry = @{ kind = 'stored data is deleted or can no longer be read'; description = 'Orders older than a year are dropped.' }
        Add-ReviewVerdict -NeedsOwner $entry

        Invoke-Orchestration -IssueNumber 45 -From implement

        Get-FakeStateLabel 45 | Should -Be 'human:approval' -Because (Get-JourneyStory 45)
        (Get-PullRequests)[0].State | Should -Be 'OPEN'
        $line = [regex]::Escape("**$($entry.kind)** — $($entry.description)")
        (Get-FakeComments 45)[-1].Body | Should -Match "it makes a change that is hard to undo[\s\S]*$line"
        $approved = @(Get-FakeComments 45 | Where-Object { $_.Body.StartsWith('🤖✅ Review Approved') })[0].Body
        $approved | Should -Match 'held for the owner'
        $approved | Should -Not -Match 'Proceeding to merge'
        Assert-JourneyClean
    }

    It 'gives the review what the owner decided, and merges a refactor that adds no test' {
        Add-FakeIssue -Number 46 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 46 -Goal 'An agent goal.') -Labels @('agent:backlog')
        Add-FakeComment -Issue 46 -Body 'Yes, delete the old orders.' -AuthorAssociation OWNER
        Add-ImplementRun -Edits (Get-DocsEdit) -Type refactor -Description 'describe the journeys'
        Add-ReviewVerdict -AsksUnchanged

        Invoke-Orchestration -IssueNumber 46 -From implement

        Get-FakeStateLabel 46 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 46)
        $prompt  = (Get-FakeEngineCalls -Task Review)[0].Prompt
        $prompt | Should -Match 'C1 — A request with a name gets a greeting with that name\.'
        $decided = ($prompt -split 'WHAT THE OWNER DECIDED', 2)[1]
        $decided | Should -Match 'Yes, delete the old orders\.'
        $decided | Should -Match 'The greeting names the visitor'
        $decided | Should -Not -Match 'An agent goal'
        $prompt | Should -Match 'ADDED SILENCED CHECKS.*\nnone\n'
        $prompt | Should -Match 'ALSO PASS ON THE OLD CODE.*\nnone\n'
        Assert-JourneyClean
    }

    It 'reviews a commit someone else pushed, which this clone has not fetched' {
        $pr = Add-HeldPullRequest -Repo $repo -Number 48 -Title 'Name the journeys in the glossary' -Row '| Journey | A test |'
        (Get-FakeIssueRecord -Number 48).Labels = [System.Collections.Generic.List[string]]@('agent:implementing')
        git -C $repo.Work cat-file -e "$($pr.HeadSha)^{commit}" 2>&1 | Out-Null
        $LASTEXITCODE | Should -Not -Be 0 -Because 'the commit must be missing for this case'
        Add-ReviewVerdict

        & (Get-Module Orchestrator) { param($n) Invoke-Review -IssueNumber 48 -PRNumber $n } $pr.Number

        (Get-CarrierState 48).review_approval.pr | Should -Be $pr.Number
        Assert-JourneyClean
    }

    It 'reads the pull request description without what gh prints on standard error' {
        $pr = Add-HeldPullRequest -Repo $repo -Number 48 -Title 'Name the journeys in the glossary' -Row '| Journey | A test |'
        (Get-FakeIssueRecord -Number 48).Labels = [System.Collections.Generic.List[string]]@('agent:implementing')
        $global:FakeGitHub.PrViewWarning = 'A new release of gh is available. Closes #999'
        Add-ReviewVerdict

        & (Get-Module Orchestrator) { param($n) Invoke-Review -PRNumber $n } $pr.Number

        # The issue is looked up in the description too.
        (Get-CarrierState 48).review_approval.pr | Should -Be $pr.Number
        $prompt = (Get-FakeEngineCalls -Task Review)[-1].Prompt
        $prompt | Should -Match ([regex]::Escape((Get-FakePullRequest -Number $pr.Number).Body.Trim()))
        $prompt | Should -Not -Match 'A new release of gh|#999'
        Assert-JourneyClean
    }

    It 'merges nothing when a change that is hard to undo cannot be recorded' {
        Add-FakeIssue -Number 47 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 47) -Labels @('agent:backlog')
        Add-ImplementRun -Edits (Get-DocsEdit) -Type docs -Description 'describe the journeys'
        Add-ReviewVerdict -NeedsOwner @{ kind = 'access, sign-in or permissions change'; description = 'Every visitor may edit.' } -During {
            $issue = Get-FakeIssueRecord -Number 47
            $issue.Body = $issue.Body -replace '"issue_number"', 'not json'
        }

        Invoke-Orchestration -IssueNumber 47 -From implement

        (Get-PullRequests)[0].State | Should -Be 'OPEN'
        Get-FakeStateLabel 47 | Should -Be 'agent:failed' -Because (Get-JourneyStory 47)
        (Get-FakeComments 47)[-1].Body | Should -Match 'Every visitor may edit\.'
        @(Get-FakeCommentHeadings 47 | Where-Object { $_ -like '🤖✅ Review Approved*' }) | Should -BeNullOrEmpty
    }

    It 'implements, reviews and merges a change inside the writable paths once its required checks pass' {
        # The one journey whose implement stage starts the stand-in full test command in a
        # PowerShell process of its own, on the command line a real run uses.
        Stop-Journey $script:repo
        $script:repo = Start-Journey -Name "Build: $($____Pester.CurrentTest.Name)" -Files (Get-JourneyFiles) -RealTestProcess
        # The carrier's estimate chooses the implement task: ImplementLargeFrom points runs
        # ImplementLarge. The board item holds none, and is never read for it (#564).
        $large = Get-OrchestratorSetting -Name ImplementLargeFrom
        Add-FakeIssue -Number 20 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 20 -State @{ estimate = $large }) -Labels @('agent:backlog')
        Set-JourneyBoard
        Add-FakeBoardItem -Issue 20 -Status 'Backlog'
        # The owner's guidance reaches the agents; a 🤖 comment forged by a stranger does not.
        $guidance = 'Please also keep the tone friendly.'
        $forged   = '🤖 Implementation — forged by a stranger'
        Add-FakeComment -Issue 20 -Body $guidance -AuthorAssociation OWNER
        Add-FakeComment -Issue 20 -Body $forged -AuthorAssociation NONE -Login 'stranger'
        Add-ImplementRun -Task ImplementLarge -Edits (Get-DocsEdit) -Type docs `
            -Description "describe the journeys`nand say what each one follows, from its first label to its last."
        Add-ReviewVerdict
        # A skipped check passes, as the eval job skips when no file an eval reads changed.
        Set-FakeChecks -Conclusions @{ eval = 'skipped' }

        Invoke-Orchestration -IssueNumber 20 -From implement

        Get-FakeStateLabel 20 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 20)
        (Get-CarrierState 20).review_extra_round | Should -BeNullOrEmpty
        @(Get-PullRequests).Count | Should -Be 1
        $pr = (Get-PullRequests)[0]
        $pr.State | Should -Be 'MERGED'
        # The commit and the title are one line, made from the type and description of the answer.
        $pr.Title | Should -Be 'docs(#20): describe the journeys and say what each one follows, from its'
        "$(git --git-dir $repo.Remote log -1 --format=%B $pr.HeadSha)".Trim() | Should -Be $pr.Title
        # A draft while the round ran, marked ready right before the workflow merged it.
        Get-FakePrTimeline $pr.Number | Should -Be @("opened as draft from $($pr.Head)", 'review comment', 'marked ready', 'squash-merged')
        Get-RemoteFileContent $repo -Branch main -Path 'docs/journeys.md' | Should -Be ((Get-DocsEdit)['docs/journeys.md'].TrimEnd("`n"))
        # Nothing was pushed after the merge: main is the remote's only branch, one squash commit ahead.
        Get-RemoteBranches $repo | Should -Be @('main')
        @(git --git-dir $repo.Remote log --format=%s refs/heads/main) | Should -Be @("$($pr.Title) (#$($pr.Number))", 'chore: start')

        $headings = Get-FakeCommentHeadings 20
        $headings | Should -Contain '🤖✅ Tests Passing'
        $headings | Should -Contain '🤖✅ Review Approved'
        $headings | Should -Not -Contain '🤖⏸ Held for human approval'
        $headings[-1] | Should -Be '🤖✅ Merged'
        (Get-FakeComments 20)[-1].Body | Should -Match "PR #$($pr.Number) squash-merged"
        (Get-FakeBoardItem 20).status | Should -Be 'Shipped'

        @(Get-FakeEngineCalls | Where-Object { $_.Task -ne 'EngineCheck' } | ForEach-Object Task) | Should -Be @('ImplementLarge', 'Review')
        $review = @(Get-FakeEngineCalls -Task Review)[0].Prompt
        $review | Should -Match "OWNER COMMENTS[\s\S]*$([regex]::Escape($guidance))"
        $review | Should -Not -Match ([regex]::Escape($forged))
        # Every comment the orchestrator posted (after the two seeded above) starts with 🤖 or ·.
        $posted = @(Get-FakeComments 20 | Select-Object -Skip 2 | ForEach-Object { $_.Body.TrimStart() })
        $posted.Count | Should -BeGreaterThan 3
        @($posted | Where-Object { -not ($_.StartsWith('🤖') -or $_.StartsWith('·')) }) | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'carries every item of the closing note to the issue, the attempt record and the pull request' {
        Add-FakeIssue -Number 25 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 25) -Labels @('agent:backlog')
        $index = @{ title = 'Link the journeys page from a docs index'; why = 'docs/ has no index page.'; waits_on_owner = $false }
        $found = @(
            [ordered]@{ item = 'docs/journeys.md named a stage that is gone'; ending = 'fixed'; outcome = 'the sentence names the stage of today' }
            [ordered]@{ item = 'docs/ has no index'; ending = 'follow_up'; outcome = $index.title }
            [ordered]@{ item = 'the page is the first under docs/'; ending = 'note'; outcome = 'nothing reads the folder as a list' }
        )
        $shown = ($found | ForEach-Object { "- **$($_.ending)** — $($_.item): $($_.outcome)" }) -join "`n"
        Add-ImplementRun -Edits (Get-DocsEdit) -Type docs -Description 'describe the journeys' `
            -Implemented 'Described the journeys in docs/journeys.md' -IssuesDiscovered $found -FollowUps @($index)
        Add-ReviewVerdict

        Invoke-Orchestration -IssueNumber 25 -From implement

        Get-FakeStateLabel 25 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 25)
        # The engine was asked for the checked answer the implement skill's schema defines.
        $schema = Get-Content -Raw (Join-Path $PSScriptRoot '../../.agents/skills/implement/answer.schema.json') | ConvertFrom-Json | ConvertTo-Json -Depth 20 -Compress
        (Get-FakeEngineCalls -Task ImplementSmall)[0].Schema | Should -Be $schema
        $record = @(Get-FakeComments 25 | Where-Object { $_.Body.StartsWith('🤖 Implementation') })[0].Body
        $record | Should -Match '(?m)^Implemented:\n- Described the journeys in docs/journeys\.md$'
        $record | Should -Match '(?m)^Left undone: none$'
        $record | Should -Match ([regex]::Escape("Issues discovered:`n$shown`nFollow-ups:`n- $($index.title)`nCommands:"))
        $pr = (Get-PullRequests)[0]
        $pr.Body | Should -Match ([regex]::Escape("## Issues discovered`n`n$shown`n"))
        $pr.Body | Should -Match '(?m)^## Left undone\n\nnone$'
        $pr.Body | Should -Match '(?m)^## Summary\n\n- Described the journeys in docs/journeys\.md$'
        # A closing note without placement deviations: every piece of logic sits where placed.
        $pr.Body | Should -Not -Match 'Placement deviation:'
        $entry = @((Get-CarrierState 25).attempts)[-1]
        @($entry.implemented)       | Should -Be @('Described the journeys in docs/journeys.md')
        @($entry.left_undone).Count | Should -Be 0
        @($entry.issues_discovered | ForEach-Object { $_ | ConvertTo-Json -Compress }) | Should -Be @($found | ForEach-Object { $_ | ConvertTo-Json -Compress })
        # Review reads each item with its ending, and the follow-up it names is open after the merge.
        (Get-FakeEngineCalls -Task Review)[0].Prompt | Should -Match ([regex]::Escape($shown))
        @($global:FakeGitHub.Issues.Values | Where-Object { $_.Number -ne 25 }).Title | Should -Be $index.title
        Assert-JourneyClean
    }

    It 'opens the proposed follow-ups only once the pull request merges, unlabelled, and refine stops the one that waits on the owner at human:decision' {
        Add-FakeIssue -Number 40 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 40) -Labels @('agent:backlog')
        $fonts = @{ title = 'Set the journeys page in the brand fonts'; why = 'The page should use the brand fonts, and only the owner can supply the font files.'; waits_on_owner = $true }
        $index = @{ title = 'Link the journeys page from a docs index'; why = 'docs/ has no index page that links the new journeys page.'; waits_on_owner = $false }
        Add-ImplementRun -Edits (Get-DocsEdit) -Type docs -Description 'describe the journeys' -FollowUps @($fonts, $index)
        # The review names one of its own, and one of implement's in other letters.
        $date   = @{ title = 'Date the journeys page'; why = 'The page does not say when it was written.'; waits_on_owner = $false }
        $shared = @{ title = $fonts.title.ToUpper(); why = 'Seen by the review too.'; waits_on_owner = $true }
        # While the round runs — implement done, review under way — no issue has been opened.
        Add-ReviewVerdict -FollowUps $shared, $date -During { $global:IssuesAtReview = @($global:FakeGitHub.Issues.Keys).Count }

        Invoke-Orchestration -IssueNumber 40 -From implement

        Get-FakeStateLabel 40 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 40)
        $global:IssuesAtReview | Should -Be 1
        $record = @(Get-FakeComments 40 | Where-Object { $_.Body.StartsWith('🤖 Implementation') })[0].Body
        $record | Should -Match ([regex]::Escape("Follow-ups:`n- $($fonts.title) — waits on the owner`n- $($index.title)`nCommands:"))
        @(@((Get-CarrierState 40).attempts)[-1].follow_ups).Count | Should -Be 2

        # After the merge: one issue per follow-up, opened over REST with a title and a body only.
        $opened = @($global:FakeGitHub.Issues.Values | Where-Object { $_.Number -ne 40 } | Sort-Object Number)
        @($opened.Title) | Should -Be @($fonts.title, $index.title, $date.title)
        foreach ($issue in $opened) {
            Get-FakeStateLabel $issue.Number | Should -BeNullOrEmpty
            @($issue.Labels) | Should -BeNullOrEmpty
            $issue.Body | Should -Match '(?m)^Parent: #40$'
        }
        $opened[0].Body | Should -Match ([regex]::Escape($fonts.why))
        $opened[0].Body | Should -Match ([regex]::Escape("<!-- OWNER-WAIT -->`n**Waits on the owner:** $($fonts.why)"))
        $opened[1].Body | Should -Match ([regex]::Escape($index.why))
        $opened[1].Body | Should -Not -Match 'OWNER-WAIT'
        $opened[2].Body | Should -Match ([regex]::Escape($date.why))
        $note = @(Get-FakeComments 40 | Where-Object { $_.Body.StartsWith('🤖 Follow-ups opened') })
        $note.Count | Should -Be 1
        $note[0].Body | Should -Match ([regex]::Escape("- #$($opened[0].Number) — $($fonts.title) (waits on the owner)"))
        $note[0].Body | Should -Match ([regex]::Escape("- #$($opened[1].Number) — $($index.title)"))
        @((Get-CarrierState 40).follow_ups_opened.number) | Should -Be @($opened.Number)

        # The after-merge step run again (the workflow's own merge and the closed event) opens none twice.
        & (Get-Module Orchestrator) { param($n) Complete-Ship -IssueNumber 40 -PRNumber $n -How 'merged' } (Get-PullRequests)[0].Number
        @($global:FakeGitHub.Issues.Keys).Count | Should -Be 4
        @(Get-FakeComments 40 | Where-Object { $_.Body.StartsWith('🤖 Follow-ups opened') }).Count | Should -Be 1

        # Each follow-up is refined on open like any issue: the one that waits on the owner
        # stops at human:decision, with nothing else open; the other is queued.
        foreach ($issue in $opened[0, 1]) {
            Add-EngineResult -Task Refine -Answer (New-StructureAnswer -Body (New-TemplateBody -Text $issue.Title))
            Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
            Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
            Add-EngineResult -Task Plan -Answer (New-PlanAnswer)
            $null = Invoke-Orchestration -IssueNumber $issue.Number -From refine
        }
        Get-FakeStateLabel $opened[0].Number | Should -Be 'human:decision' -Because (Get-JourneyStory $opened[0].Number)
        (Get-FakeCommentHeadings $opened[0].Number)[-1] | Should -Be '🤖⏸ Needs your decision — 1 question(s) before this can be built:'
        $asked = @((Get-CarrierState $opened[0].Number).open_questions)
        $asked.Count | Should -Be 1
        $asked[0].text | Should -Match ([regex]::Escape($fonts.why.TrimEnd('.')))
        $asked[0].decision | Should -Match '^Wait until the owner confirms it is met'
        # The body refine's rewrite keeps the note.
        (Get-FakeIssue $opened[0].Number).Body | Should -Match 'OWNER-WAIT'
        Get-FakeStateLabel $opened[1].Number | Should -Be 'agent:backlog' -Because (Get-JourneyStory $opened[1].Number)
        @((Get-CarrierState $opened[1].Number).open_questions).Count | Should -Be 0
        Assert-JourneyClean
    }

    It 'opens the follow-ups of a held pull request once the owner merges it by hand' {
        Add-FakeIssue -Number 41 -Title 'Name the journeys in the glossary' -Body (New-PlannedIssueBody -Number 41) -Labels @('agent:backlog')
        $follow = @{ title = 'Name the decision tables in the glossary'; why = 'The glossary names the journeys but not the decision tables.'; waits_on_owner = $false }
        Add-ImplementRun -Edits @{ 'CONTEXT.md' = (Get-GlossaryText -Rows '| Journey | A test that follows an issue |') } `
            -Type docs -Description 'name the journeys in the glossary' -FollowUps @($follow)
        $found = @{ title = 'Name the evals in the glossary'; why = 'The glossary does not name the evals.'; waits_on_owner = $false }
        # Implement's entry wins a shared title, and it waits on the owner when either says so.
        Add-ReviewVerdict -FollowUps $found, @{ title = $follow.title.ToUpper(); why = 'Seen by the review too.'; waits_on_owner = $true }
        Invoke-Orchestration -IssueNumber 41 -From implement
        Get-FakeStateLabel 41 | Should -Be 'human:approval' -Because (Get-JourneyStory 41)
        @($global:FakeGitHub.Issues.Keys).Count | Should -Be 1 -Because 'a held pull request has not merged'

        $merged = Complete-FakePullRequest -Number (Get-PullRequests)[0].Number -Merged
        Complete-HeldPR @merged

        Get-FakeStateLabel 41 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 41)
        $opened = @($global:FakeGitHub.Issues.Values | Where-Object { $_.Number -ne 41 })
        @($opened.Title) | Should -Be @($follow.title, $found.title)
        $opened[0].Body | Should -Match ([regex]::Escape("<!-- OWNER-WAIT -->`n**Waits on the owner:** $($follow.why)"))
        $opened[0].Body | Should -Match '(?m)^Parent: #41$'
        (Get-FakeCommentHeadings 41)[-1] | Should -Be '🤖 Follow-ups opened'
        # The closed event again, for an issue that already shipped, opens nothing.
        Complete-HeldPR @merged
        @($global:FakeGitHub.Issues.Keys).Count | Should -Be 3
        Assert-JourneyClean
    }

    It 'reverts an implement run''s change to ISSUES.md before the commit, <Case>' -ForEach @(
        @{ Case = 'a block added to the existing file'; Before = "# Issues`n" }
        @{ Case = 'a file the run created';             Before = $null }
    ) {
        Stop-Journey $script:repo
        $files = Get-JourneyFiles
        if ($Before) { $files['ISSUES.md'] = $Before }
        $script:repo = Start-Journey -Name "Build: ISSUES.md — $Case" -Files $files
        Add-FakeIssue -Number 42 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 42) -Labels @('agent:backlog')
        $edits = Get-DocsEdit
        $edits['ISSUES.md'] = "# Issues`n`nISSUE: Link the journeys page`nEND_ISSUE`n"
        Add-ImplementRun -Edits $edits -Type docs -Description 'describe the journeys'
        Add-ReviewVerdict

        Invoke-Orchestration -IssueNumber 42 -From implement

        Get-FakeStateLabel 42 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 42)
        # The squash commit on main holds the docs page only.
        @(git --git-dir $repo.Remote show --name-only --format= refs/heads/main | Where-Object { $_ }) | Should -Be @('docs/journeys.md')
        $reverted = @(Get-FakeComments 42 | Where-Object { $_.Body.StartsWith('🤖 ISSUES.md change reverted') })
        $reverted.Count | Should -Be 1
        $reverted[0].Body | Should -Match 'follow_ups'
        if ($Before) { Get-RemoteFileContent $repo -Branch main -Path 'ISSUES.md' | Should -Be $Before.TrimEnd("`n") }
        else { Get-RemoteFileContent $repo -Branch main -Path 'ISSUES.md' | Should -BeNullOrEmpty }
    }

    It 'writes each placement deviation of the closing note into the pull request, where review reads it' {
        Add-FakeIssue -Number 27 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 27) -Labels @('agent:backlog')
        $deviation = [pscustomobject]@{
            logic = 'The journey index'; module_map_row = 'contributor docs'; file = 'docs/journeys.md'
            reason = 'The README the placement named is the front door; an index of journeys does not belong there.'
        }
        Add-ImplementRun -Edits (Get-DocsEdit) -Type docs -Description 'describe the journeys' -PlacementDeviations @($deviation)
        Add-ReviewVerdict

        Invoke-Orchestration -IssueNumber 27 -From implement

        Get-FakeStateLabel 27 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 27)
        $line = "- Placement deviation: The journey index → ``docs/journeys.md`` (contributor docs): $($deviation.reason)"
        $pr = (Get-PullRequests)[0]
        # An Issues discovered item, not a section of its own: the template is unchanged,
        # so an orchestrator that predates the deviation can still fill it.
        $pr.Body | Should -Match ([regex]::Escape("## Issues discovered`n`n$line`n"))
        # Review gets the PR description, deviation included, and is told to judge placement.
        $review = (Get-FakeEngineCalls -Task Review)[0].Prompt
        $review | Should -Match ([regex]::Escape("PR DESCRIPTION:"))
        $review | Should -Match ([regex]::Escape($line))
        $review | Should -Match 'Architecture Impact § Placement'
        Assert-JourneyClean
    }

    It 'fails the attempt of an implement run that gives no checked answer, and records no note for it' {
        Add-FakeIssue -Number 26 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 26) -Labels @('agent:backlog')
        # The first run ends without an answer; the second gives a discovered item no ending.
        Add-EngineResult -Task ImplementSmall -Edits (Get-DocsEdit)
        Add-ImplementRun -Edits (Get-DocsEdit) -IssuesDiscovered @{ item = 'docs/ has no index'; outcome = 'a page is missing' }
        Add-ImplementRun -Edits (Get-DocsEdit -Line 'A journey follows one issue.') -Type docs -Description 'describe the journeys' `
            -LeftUndone 'the index of docs/'
        Add-ReviewVerdict

        Invoke-Orchestration -IssueNumber 26 -From implement

        Get-FakeStateLabel 26 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 26)
        $max = Get-OrchestratorSetting -Name MaxRetries
        $headings = Get-FakeCommentHeadings 26
        $headings | Should -Contain "🤖🔁 Attempt 1/$max failed at **implement** — Implement produced no checked answer: the result holds no structured_output"
        $headings | Should -Contain "🤖🔁 Attempt 2/$max failed at **implement** — Implement produced no checked answer: the discovered item 'docs/ has no index' has no ending (fixed, follow_up or note)"
        @($headings | Where-Object { $_ -eq '🤖❌ Implement Failed' }).Count | Should -Be 2
        # Only the run that answered posted a record.
        @($headings | Where-Object { $_ -eq '🤖 Implementation' }).Count | Should -Be 1
        $attempts = @((Get-CarrierState 26).attempts)
        $attempts.Count | Should -Be 3
        foreach ($failed in $attempts[0..1]) {
            $failed.reason | Should -Match 'produced no checked answer'
            foreach ($field in 'implemented', 'left_undone', 'issues_discovered') {
                $failed.PSObject.Properties[$field] | Should -BeNullOrEmpty -Because "a run without a checked answer said nothing ($field)"
            }
        }
        @($attempts[2].left_undone) | Should -Be @('the index of docs/')
        @($attempts[2].issues_discovered).Count | Should -Be 0
        Assert-JourneyClean
    }

    It 'retries an implement run that used its whole turn budget, and the next attempt goes on from the branch' {
        Add-FakeIssue -Number 28 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 28) -Labels @('agent:backlog')
        Add-EngineResult -Task ImplementSmall -Outcome max_turns -Edits (Get-DocsEdit)
        Add-ImplementRun -Edits (Get-DocsEdit -Line 'A journey follows one issue.') -Type docs -Description 'describe the journeys'
        Add-ReviewVerdict

        Invoke-Orchestration -IssueNumber 28 -From implement

        Get-FakeStateLabel 28 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 28)
        $max = Get-OrchestratorSetting -Name MaxRetries
        $headings = Get-FakeCommentHeadings 28
        @($headings | Where-Object { $_ -like "🤖🔁 Attempt 1/$max failed at **implement** — Implement used its whole turn budget (*) before it finished." }).Count | Should -Be 1
        $headings | Should -Not -Contain '🤖❌ Failed — needs you'
        @(Get-FakeEngineCalls -Task ImplementSmall).Count | Should -Be 2
        @((Get-CarrierState 28).attempts).Count | Should -Be 2
        Assert-JourneyClean
    }

    It 'ends the round at once when the review used its whole turn budget' {
        Add-FakeIssue -Number 29 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 29) -Labels @('agent:backlog')
        Add-ImplementRun -Edits (Get-DocsEdit) -Type docs -Description 'describe the journeys'
        Add-EngineResult -Task Review -Outcome max_turns

        Invoke-Orchestration -IssueNumber 29 -From implement

        Get-FakeStateLabel 29 | Should -Be 'agent:failed' -Because (Get-JourneyStory 29)
        @(Get-FakeEngineCalls -Task Review).Count | Should -Be 1 -Because 'the same review on the same budget would end the same way'
        @(Get-FakeEngineCalls -Task ImplementSmall).Count | Should -Be 1
        $headings = Get-FakeCommentHeadings 29
        $headings[-1] | Should -Be '🤖❌ Failed — needs you'
        (Get-FakeComments 29)[-1].Body | Should -Match 'MaxTurns_Review_Cap'
        @($headings | Where-Object { $_ -like '🤖🔁*' }) | Should -BeNullOrEmpty
        (Get-CarrierState 29).failed_at | Should -Be 'review'
        Assert-JourneyClean
    }

    It 'gives the next attempt the failing verification run, and that attempt goes on' {
        Stop-Journey $script:repo
        $script:repo = Start-Journey -Name 'Build: verification fails, then passes' -Files (Get-JourneyFiles) -TestExit 1, 0
        Add-FakeIssue -Number 21 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 21) -Labels @('agent:backlog')
        Add-ImplementRun -Edits (Get-DocsEdit)
        Add-ImplementRun -Edits (Get-DocsEdit -Line 'A journey follows one issue.') -Type docs -Description 'describe the journeys'
        Add-ReviewVerdict

        Invoke-Orchestration -IssueNumber 21 -From implement

        Get-FakeStateLabel 21 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 21)
        $headings = Get-FakeCommentHeadings 21
        $headings | Should -Contain '🤖⚠️ Tests Failing'
        $max = Get-OrchestratorSetting -Name MaxRetries
        $headings | Should -Contain "🤖🔁 Attempt 1/$max failed at **implement** — Test suite failed after implementation for issue #21"
        $headings.IndexOf('🤖⚠️ Tests Failing') | Should -BeLessThan $headings.IndexOf('🤖✅ Tests Passing')
        $headings[-1] | Should -Be '🤖✅ Merged'
        # The second attempt got the failure: the failing run's output is in its prompt.
        $second = (Get-FakeEngineCalls -Task ImplementSmall)[1].Prompt
        $second | Should -Match '🤖⚠️ Tests Failing'
        $second | Should -Match 'the greeting names nobody'
        @(Get-PullRequests).Count | Should -Be 1
        Assert-JourneyClean
    }

    It 'fails an attempt with the failed job''s log when a required check fails, and fails the issue when the attempts are used up' {
        $max = Get-OrchestratorSetting -Name MaxRetries
        Add-FakeIssue -Number 22 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 22) -Labels @('agent:backlog')
        Set-FakeChecks -Conclusions @{ test = 'failure' } -Logs @{ test = "collected 12 items`nFAILED tests/app/test_main.py::test_greeting - AssertionError: no name`n1 failed, 11 passed" }
        foreach ($n in 1..$max) {
            Add-ImplementRun -Edits (Get-DocsEdit -Line "Attempt ${n}: a journey follows an issue.") -Type docs -Description "describe the journeys, take $n"
            Add-ReviewVerdict
        }

        Invoke-Orchestration -IssueNumber 22 -From implement

        Get-FakeStateLabel 22 | Should -Be 'agent:failed' -Because (Get-JourneyStory 22)
        $failed = @(Get-FakeComments 22 | Where-Object { $_.Body.StartsWith('🤖❌ CI Failed') })
        $failed.Count | Should -Be $max
        foreach ($c in $failed) {
            $c.Body | Should -Match 'Failed checks: test — on commit [0-9a-f]{40}\.'
            $c.Body | Should -Match '\*\*test\*\* \(job \d+\) — last 3 log lines:'
            $c.Body | Should -Match 'FAILED tests/app/test_main.py::test_greeting - AssertionError: no name'
        }
        # Every attempt after the first got the failed job's log in its prompt.
        (Get-FakeEngineCalls -Task ImplementSmall)[1].Prompt | Should -Match 'AssertionError: no name'
        $headings = Get-FakeCommentHeadings 22
        $headings[-1] | Should -Be "🤖❌ Failed after $max attempts — needs you"
        $headings | Should -Not -Contain '🤖✅ Merged'
        $pr = (Get-PullRequests)[0]
        @(Get-PullRequests).Count | Should -Be 1
        $pr.State   | Should -Be 'OPEN'
        $pr.IsDraft | Should -BeTrue
        Get-RemoteFileContent $repo -Branch main -Path 'docs/journeys.md' | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 're-runs a failed job once when the retry pushed nothing, and merges when it passes' {
        Add-FakeIssue -Number 23 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 23) -Labels @('agent:backlog')
        Set-FakeChecks -Conclusions @{ eval = 'failure' }
        $edit = Get-DocsEdit -Line 'A journey follows an issue.'
        # The retry builds the same change: nothing new to commit, nothing pushed.
        Add-ImplementRun -Edits $edit -Type docs -Description 'describe the journeys' -Implemented @('Changed docs/journeys.md')
        Add-ReviewVerdict
        Add-ImplementRun -Edits $edit -Implemented @('Changed docs/journeys.md')
        Add-ReviewVerdict

        Invoke-Orchestration -IssueNumber 23 -From implement

        Get-FakeStateLabel 23 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 23)
        $rerun = @(Get-FakeComments 23 | Where-Object { $_.Body.StartsWith('🤖🔁 Re-running') })
        $rerun.Count | Should -Be 1
        $rerun[0].Body | Should -Match 'Jobs: eval — on commit [0-9a-f]{40}\.'
        @(Get-FakeComments 23 | Where-Object { $_.Body.StartsWith('🤖❌ CI Failed') }).Count | Should -Be 1
        $global:FakeGitHub.Rerun.Requests.Count | Should -Be 1
        $state = Get-CarrierState 23
        $state.ci_rerun_sha | Should -Be $state.ci_failed_sha
        Get-RemoteFileContent $repo -Branch main -Path 'docs/journeys.md' | Should -Not -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'fails the attempt with CI Failed when the re-run fails too, and never re-runs the commit again' {
        Add-FakeIssue -Number 24 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 24) -Labels @('agent:backlog')
        Set-FakeChecks -Conclusions @{ eval = 'failure' }
        Set-FakeRerun -Conclusions @{ eval = 'failure' }
        $edit = Get-DocsEdit -Line 'A journey follows an issue.'
        Add-ImplementRun -Edits $edit -Type docs -Description 'describe the journeys' -Implemented @('Changed docs/journeys.md')
        Add-ReviewVerdict
        foreach ($n in 2..(Get-OrchestratorSetting -Name MaxRetries)) {
            Add-ImplementRun -Edits $edit -Implemented @('Changed docs/journeys.md')
            Add-ReviewVerdict
        }

        Invoke-Orchestration -IssueNumber 24 -From implement

        Get-FakeStateLabel 24 | Should -Be 'agent:failed' -Because (Get-JourneyStory 24)
        @(Get-FakeComments 24 | Where-Object { $_.Body.StartsWith('🤖🔁 Re-running') }).Count | Should -Be 1
        @(Get-FakeComments 24 | Where-Object { $_.Body.StartsWith('🤖❌ CI Failed') }).Count | Should -BeGreaterThan 1
        $global:FakeGitHub.Rerun.Requests.Count | Should -Be 1
    }

    It 'falls back to CI Failed when the re-run request itself fails, and does not retry it' {
        Add-FakeIssue -Number 25 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 25) -Labels @('agent:backlog')
        Set-FakeChecks -Conclusions @{ eval = 'failure' }
        Set-FakeRerun -Fail
        $edit = Get-DocsEdit -Line 'A journey follows an issue.'
        Add-ImplementRun -Edits $edit -Type docs -Description 'describe the journeys' -Implemented @('Changed docs/journeys.md')
        Add-ReviewVerdict
        foreach ($n in 2..(Get-OrchestratorSetting -Name MaxRetries)) {
            Add-ImplementRun -Edits $edit -Implemented @('Changed docs/journeys.md')
            Add-ReviewVerdict
        }

        Invoke-Orchestration -IssueNumber 25 -From implement

        Get-FakeStateLabel 25 | Should -Be 'agent:failed' -Because (Get-JourneyStory 25)
        @(Get-FakeComments 25 | Where-Object { $_.Body.StartsWith('🤖❌ CI Failed') }).Count | Should -BeGreaterThan 1
        $global:FakeGitHub.Rerun.Requests.Count | Should -Be 1
    }

    It 'merges nothing when a required check is missing or has not passed at the ceiling' {
        Stop-Journey $script:repo
        $script:repo = Start-Journey -Name 'Build: checks missing at the ceiling' -Files (Get-JourneyFiles) -ChecksTimeoutSeconds 0
        $max = Get-OrchestratorSetting -Name MaxRetries
        Add-FakeIssue -Number 23 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 23) -Labels @('agent:backlog')
        Set-FakeChecks -Missing 'eval' -Conclusions @{ audit = $null; typecheck = 'neutral' }
        foreach ($n in 1..$max) {
            Add-ImplementRun -Edits (Get-DocsEdit -Line "Attempt $n.") -Type docs -Description "describe the journeys, take $n"
            Add-ReviewVerdict
        }

        Invoke-Orchestration -IssueNumber 23 -From implement

        Get-FakeStateLabel 23 | Should -Be 'agent:failed' -Because (Get-JourneyStory 23)
        $waited = @(Get-FakeComments 23 | Where-Object { $_.Body.StartsWith('🤖⚠️ CI did not pass within 0s') })
        $waited.Count | Should -Be $max
        foreach ($c in $waited) {
            $c.Body | Should -Match '- `eval \(not reported\)`'
            $c.Body | Should -Match '- `audit \(not passed\)`'
            $c.Body | Should -Match '- `typecheck \(not passed\)`'
            $c.Body | Should -Match 'Nothing was merged'
        }
        $headings = Get-FakeCommentHeadings 23
        $headings | Should -Not -Contain '🤖✅ Merged'
        $headings | Should -Not -Contain '🤖❌ CI Failed'
        $pr = (Get-PullRequests)[0]
        $pr.State | Should -Be 'OPEN'
        Get-FakePrTimeline $pr.Number | Should -Not -Contain 'squash-merged'
        Get-RemoteFileContent $repo -Branch main -Path 'docs/journeys.md' | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'holds a change outside the writable paths as a proposal, and flags a change to the agent''s own boundary' {
        Add-FakeIssue -Number 27 -Title 'Run the journeys in CI' -Body (New-PlannedIssueBody -Number 27) -Labels @('agent:backlog')
        Add-ImplementRun -Edits @{
            'Makefile'                  = "all:`n"
            '.github/workflows/ci.yml'  = "name: ci`n"
            'docs/journeys.md'          = "# Journeys`n"
        } -Type ci -Description 'run the journeys in CI'
        Add-ReviewVerdict

        Invoke-Orchestration -IssueNumber 27 -From implement

        Get-FakeStateLabel 27 | Should -Be 'human:approval' -Because (Get-JourneyStory 27)
        (Get-FakeCommentHeadings 27)[-1] | Should -Be '🤖⏸ Held for human approval'
        $held = (Get-FakeComments 27)[-1].Body
        $held | Should -Match '(?m)^- `Makefile` — \+1 -0 — outside the paths that merge in `controlled`$'
        $held | Should -Match ([regex]::Escape("- ``.github/workflows/ci.yml`` — +1 -0 — protected in every mode, outside the paths that merge in ``controlled``  ⚠️ **changes the agent's own boundary**"))
        $held | Should -Not -Match '`docs/journeys\.md`'
        $pr = (Get-PullRequests)[0]
        $pr.State   | Should -Be 'OPEN'
        $pr.IsDraft | Should -BeFalse
        Assert-JourneyClean
    }

    It 'merges in the mode auto a change to the code, the README and the context document, and holds it with <Case>' -ForEach @(
        @{ Case = 'nothing more';         Merged = $true }
        @{ Case = 'a fixed-list file';    More = @{ '.github/checks/check-new.ps1' = "exit 0`n" }; Says = '- `.github/checks/check-new.ps1` — +1 -0 — protected in every mode' }
        @{ Case = 'a new package';        More = @{ 'pyproject.toml' = "[project]`nname = `"sandbox`"`ndependencies = [`"httpx>=0.28`", `"Left_Pad`"]`n" }; Says = "It adds packages, declared or brought in by another one:`n`n- ``left-pad```n`n" }
        # GitHub would refuse this merge: held before it is tried, so never agent:failed.
        # The value on the default branch decides, never the pull request's own.
        @{ Case = 'the mode set by the change itself, on a default branch at manual'; Mode = 'manual'; More = @{ '.github/orchestrator.conf' = "MERGE_MODE=auto`n" }; Says = '`MERGE_MODE` is `manual`' }
        @{ Case = 'a path the project gave a code owner'; More = @{ 'src/db/001.sql' = "select 1;`n" }; Says = '- `src/db/001.sql` — +1 -0 — has a code owner' }
    ) {
        Stop-Journey $script:repo
        $files = (Get-JourneyFiles) + @{
            '.github/CODEOWNERS' = "AGENTS.md @owner`n*.sql @owner`n"
            'pyproject.toml'     = "[project]`nname = `"sandbox`"`ndependencies = [`"httpx`"]`n"
            '.github/orchestrator.conf' = "MERGE_MODE=$(if ($Mode) { $Mode } else { 'auto' })`n"
        }
        $script:repo = Start-Journey -Name "Build: auto, $Case" -Files $files
        $edits = @{ 'src/greeting.py' = "GREETING = `"Hello`"`n"; 'README.md' = "# Sandbox`n`nIt greets.`n"; 'CONTEXT.md' = (Get-GlossaryText -Rows '| Greeting | Hello |') }
        if ($More) { $edits += $More }

        $pr = Invoke-BuildRound -Number 28 -Title 'Greet the visitor' -Edits $edits

        $expected = if ($Merged) { 'agent:shipped', 'MERGED' } else { 'human:approval', 'OPEN' }
        Get-FakeStateLabel 28 | Should -Be $expected[0] -Because (Get-JourneyStory 28)
        $pr.State | Should -Be $expected[1]
        if ($Merged) {
            Get-RemoteFileContent $repo -Branch main -Path 'README.md' | Should -Match 'It greets\.'
        } else {
            $held = (Get-FakeComments 28)[-1].Body
            $held.Contains($Says) | Should -BeTrue -Because $held
            if (-not $Mode) { $held | Should -Not -Match '`(README|CONTEXT)\.md`' }
        }
        Assert-JourneyClean
    }

    It 'ends the round at once and names the files when the engine refuses an edit' {
        Add-FakeIssue -Number 24 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 24) -Labels @('agent:backlog')
        Add-ImplementRun -Edits (Get-DocsEdit) -Type docs -Description 'describe the journeys' `
            -RefusedEdits '.devcontainer/devcontainer.json', '.claude/settings.json'

        Invoke-Orchestration -IssueNumber 24 -From implement

        Get-FakeStateLabel 24 | Should -Be 'agent:failed' -Because (Get-JourneyStory 24)
        @(Get-FakeEngineCalls -Task ImplementSmall).Count | Should -Be 1
        @(Get-FakeEngineCalls -Task Review).Count | Should -Be 0
        @(Get-PullRequests).Count | Should -Be 0
        $headings = Get-FakeCommentHeadings 24
        $headings[-1] | Should -Be '🤖❌ Engine refused an edit — needs you'
        $refusal = (Get-FakeComments 24)[-1].Body
        $refusal | Should -Match '- `\.devcontainer/devcontainer\.json` — the engine protects this path'
        $refusal | Should -Match '- `\.claude/settings\.json` — the engine protects this path'
        @($headings | Where-Object { $_ -like '🤖🔁*' -or $_ -like '🤖❌ Implement Failed*' }) | Should -BeNullOrEmpty
        # The rest of the attempt's work is on the branch for the owner, without a PR.
        $branch = @(Get-RemoteBranches $repo | Where-Object { $_ -like 'feature/24-*' })
        $branch.Count | Should -Be 1
        $refusal | Should -Match ([regex]::Escape("branch ``$($branch[0])``"))
        Get-RemoteFiles $repo -Branch $branch[0] | Should -Be @('docs/journeys.md')
        Get-RemoteCommits $repo -Branch $branch[0] | Should -Be @('docs(#24): describe the journeys')
        Assert-JourneyClean
    }

    It 'holds an issue the implement run built nothing for, with what it left undone, and never closes it' {
        Add-FakeIssue -Number 30 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 30) -Labels @('agent:backlog')
        Add-ImplementRun -Edits @{} -LeftUndone 'needs #11 first'

        Invoke-Orchestration -IssueNumber 30 -From implement

        Get-FakeStateLabel 30 | Should -Be 'agent:failed' -Because (Get-JourneyStory 30)
        (Get-FakeIssue 30).State | Should -Be 'OPEN'
        @(Get-FakeTransitions | Where-Object { $_.Issue -eq 30 -and $_.To -eq 'agent:shipped' }) | Should -BeNullOrEmpty
        @(Get-PullRequests).Count | Should -Be 0
        @(Get-FakeEngineCalls -Task Review).Count | Should -Be 0
        @(Get-FakeEngineCalls -Task ImplementSmall).Count | Should -Be 1 -Because 'a retry of the same input would build nothing again'
        $state = Get-CarrierState 30
        $state.failed_at | Should -Be 'implement'
        @($state.attempts).Count | Should -Be 1
        @($state.attempts)[0].reason | Should -Be 'Nothing was built'
        @(@($state.attempts)[0].left_undone) | Should -Be @('needs #11 first')
        $headings = Get-FakeCommentHeadings 30
        $headings | Should -Contain '🤖 Implementation'
        $headings | Should -Not -Contain '🤖✅ Already Implemented'
        $headings[-1] | Should -Be '🤖❌ Nothing was built — needs you'
        @($headings | Where-Object { $_ -like '🤖❌*' }).Count | Should -Be 1
        (Get-FakeComments 30)[-1].Body | Should -Match '(?m)^- needs #11 first$'
        Assert-JourneyClean
    }

    It 'holds an issue whose closing note states its criteria are met but leaves work undone' {
        Add-FakeIssue -Number 31 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 31) -Labels @('agent:backlog')
        Add-ImplementRun -Edits @{} -AlreadyMet -LeftUndone 'the index of docs/'

        Invoke-Orchestration -IssueNumber 31 -From implement

        Get-FakeStateLabel 31 | Should -Be 'agent:failed' -Because (Get-JourneyStory 31)
        (Get-FakeIssue 31).State | Should -Be 'OPEN'
        (Get-FakeCommentHeadings 31) | Should -Not -Contain '🤖✅ Already Implemented'
        (Get-FakeComments 31)[-1].Body | Should -Match '(?m)^- the index of docs/$'
        Assert-JourneyClean
    }

    It 'closes an issue whose closing note states existing code already meets its criteria, without a pull request' {
        Add-FakeIssue -Number 32 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 32) -Labels @('agent:backlog')
        Set-JourneyBoard
        Add-FakeBoardItem -Issue 32 -Status 'Backlog'
        $index = @{ title = 'Link the journeys page from a docs index'; why = 'docs/ has no index page.'; waits_on_owner = $false }
        Add-ImplementRun -Edits @{} -AlreadyMet -FollowUps @($index) `
            -IssuesDiscovered @{ item = 'docs/ has no index'; ending = 'follow_up'; outcome = $index.title }

        Invoke-Orchestration -IssueNumber 32 -From implement

        # Nothing merged, so no agent:shipped: closed without a merge, with the orchestrator's own reason (#522).
        Get-FakeStateLabel 32 | Should -BeNullOrEmpty -Because (Get-JourneyStory 32)
        (Get-FakeIssue 32).State | Should -Be 'CLOSED'
        (Get-FakeBoardItem 32).status | Should -Be 'Shipped'
        @(Get-PullRequests).Count | Should -Be 0
        @(Get-FakeEngineCalls -Task Review).Count | Should -Be 0
        $headings = Get-FakeCommentHeadings 32
        @($headings | Where-Object { $_ -eq '🤖✅ Already Implemented' }).Count | Should -Be 1
        $notes = @(Get-FakeComments 32 | Where-Object { $_.Body.StartsWith('🤖⏹ Closed without a merge') })
        $notes.Count | Should -Be 1
        $notes[0].Body | Should -Match '(?m)^- Reason: already implemented'
        # The closed event's job that follows the close adds nothing.
        Complete-ClosedIssue -IssueNumber 32 | Should -BeNullOrEmpty
        @(Get-FakeComments 32 | Where-Object { $_.Body.StartsWith('🤖⏹ Closed without a merge') }).Count | Should -Be 1
        @($headings | Where-Object { $_ -like '🤖❌*' -or $_ -like '🤖🔁*' }) | Should -BeNullOrEmpty
        # The proposed follow-up is open, once.
        $opened = @($global:FakeGitHub.Issues.Values | Where-Object { $_.Number -ne 32 })
        @($opened.Title) | Should -Be @($index.title)
        $opened[0].Body | Should -Match '(?m)^Parent: #32$'
        Assert-JourneyClean
    }

    It 'moves an issue past the 200th board item to its lane by editing its own item, never adding it again' {
        Add-FakeIssue -Number 35 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 35) -Labels @('agent:backlog')
        Set-JourneyBoard
        foreach ($i in 1..200) { Add-FakeBoardItem -Issue (1000 + $i) -Status 'Shipped' }
        Add-FakeBoardItem -Issue 35 -Status 'Review'
        Add-ImplementRun -Edits @{} -AlreadyMet

        Invoke-Orchestration -IssueNumber 35 -From implement

        (Get-FakeIssue 35).State | Should -Be 'CLOSED' -Because (Get-JourneyStory 35)
        (Get-FakeBoardItem 35).status | Should -Be 'Shipped'
        $global:FakeGitHub.Board.Count | Should -Be 201
        # Read as on the board: never added again, nor moved to Backlog as a newly added item is.
        @($global:FakeGitHub.CardAdds) | Should -BeNullOrEmpty
        @($global:FakeGitHub.Changes | Where-Object { $_ -eq 'board item ITEM_35 Status = Backlog' }) | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'takes an issue behind the 200th item of a 250-item board from refine to shipped, reading only its own card' {
        Set-JourneyBoard
        foreach ($i in 1..200) { Add-FakeBoardItem -Issue (1000 + $i) -Status 'Shipped' }
        Add-FakeIssue -Number 21 -Title 'Describe the journeys in the docs' -Body (New-IssueBody)
        Add-FakeBoardItem -Issue 21 -NoStatus
        foreach ($i in 201..249) { Add-FakeBoardItem -Issue (1000 + $i) }
        Add-EngineResult -Task Refine -Answer (New-StructureAnswer -Body (New-IssueBody) -Estimate 3 -Priority 'P2')
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 21 -From refine

        Get-FakeStateLabel 21 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 21)
        (Get-FakeBoardItem 21).status | Should -Be 'Backlog'

        # The implement job is a process of its own: it reads the card again, once. Its
        # estimate of 3 chooses the implement task (ImplementLargeFrom).
        Reset-JourneyBoardCache
        $task = if (3 -ge (Get-OrchestratorSetting -Name ImplementLargeFrom)) { 'ImplementLarge' } else { 'ImplementSmall' }
        Add-ImplementRun -Task $task -Edits (Get-DocsEdit) -Type docs -Description 'describe the journeys'
        Add-ReviewVerdict
        Set-FakeChecks -Conclusions @{ eval = 'skipped' }

        Invoke-Orchestration -IssueNumber 21 -From implement

        Get-FakeStateLabel 21 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 21)
        (Get-PullRequests)[0].State | Should -Be 'MERGED'
        $item = Get-FakeBoardItem 21
        $item.status   | Should -Be 'Shipped'
        $item.estimate | Should -Be 3
        $item.priority | Should -Be 'P2'
        @($global:FakeGitHub.Changes | Where-Object { $_ -like 'board item ITEM_21 Status = *' }) |
            Should -Be @('board item ITEM_21 Status = Backlog', 'board item ITEM_21 Status = Implementing', 'board item ITEM_21 Status = Review', 'board item ITEM_21 Status = Shipped')
        # Only its own card is read, once per process; no call lists the board, and it is never added.
        @($global:FakeGitHub.CardReads) | Should -Be @(21, 21)
        @($global:FakeGitHub.Calls | Where-Object { $_ -like 'gh project item-list*' -or $_ -match 'projectsV2/\d+/items' }) | Should -BeNullOrEmpty
        @($global:FakeGitHub.CardAdds) | Should -BeNullOrEmpty
        $global:FakeGitHub.Board.Count | Should -Be 250
        Assert-JourneyClean
    }

    It 'takes an issue on a user''s board from agent:backlog to shipped, the board token on every board call and nowhere else' {
        Set-JourneyUserBoard
        Add-FakeIssue -Number 23 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 23) -Labels @('agent:backlog')
        Add-FakeBoardItem -Issue 23 -Status 'Backlog'
        Add-ImplementRun -Edits (Get-DocsEdit) -Type docs -Description 'describe the journeys'
        Add-ReviewVerdict
        Set-FakeChecks -Conclusions @{ eval = 'skipped' }
        # An agent can write a git hook: the commit's one says whether it finds the board token.
        $hookLog = Join-Path $script:repo.Root 'pre-commit.log'
        $hook    = Join-Path $script:repo.Work '.git/hooks/pre-commit'
        $null = New-Item -ItemType Directory -Force -Path (Split-Path $hook)
        Set-Content -LiteralPath $hook -Value "#!/bin/sh`necho `"token:`${GH_BOARD_TOKEN-none}`" >> '$hookLog'`n" -NoNewline
        & chmod +x $hook

        Invoke-Orchestration -IssueNumber 23 -From implement

        Get-FakeStateLabel 23 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 23)
        (Get-PullRequests)[0].State | Should -Be 'MERGED'
        @($global:FakeGitHub.Changes | Where-Object { $_ -like 'board item ITEM_23 Status = *' }) |
            Should -Be @('board item ITEM_23 Status = Implementing', 'board item ITEM_23 Status = Review', 'board item ITEM_23 Status = Shipped')
        @($global:FakeGitHub.SignIns | Where-Object Board).Count | Should -BeGreaterThan 3
        Get-JourneyWrongSignIns | Should -BeNullOrEmpty
        # The full test run executes what the agent wrote: it finds no board token.
        $global:FakeTestCommandWithheld | Should -BeNullOrEmpty
        @(Get-Content -LiteralPath $hookLog | Select-Object -Unique) | Should -Be @('token:none')
        $env:GH_BOARD_TOKEN | Should -Be 'board-token'
        $env:GH_TOKEN | Should -Be 'app-token'
        Get-JourneyBoardWarnings | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'ships an issue on a user''s board by its labels, with one warning, when the board token <Case>' -ForEach @(
        @{ Case = 'is missing';            NoToken = $true;  Break = { };                                                       BoardCalls = 0 }
        @{ Case = 'has expired';           NoToken = $false; Break = { $global:FakeGitHub.RefuseTokens.Add('board-token') };    BoardCalls = 1 }
        @{ Case = 'lacks a needed scope';  NoToken = $false; BoardCalls = 1
           Break = { $global:FakeGitHub.BoardTokenScopes = @('repo'); $global:FakeGitHub.RefuseBoard = $true } }
        @{ Case = 'expires during the run'; NoToken = $false; BoardCalls = 3
           Break = { Set-FakeSignInEnd -Token 'board-token' -Match 'api graphql' -After 2 } }
    ) {
        Set-JourneyUserBoard -NoToken:$NoToken
        Add-FakeIssue -Number 24 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 24) -Labels @('agent:backlog')
        Add-FakeBoardItem -Issue 24 -Status 'Backlog'
        & $Break
        Add-ImplementRun -Edits (Get-DocsEdit) -Type docs -Description 'describe the journeys'
        Add-ReviewVerdict
        Set-FakeChecks -Conclusions @{ eval = 'skipped' }

        Invoke-Orchestration -IssueNumber 24 -From implement
        # The recovery pass at the end of the same process lists the board: no second warning.
        $null = Invoke-Reconciliation -AfterRun

        Get-FakeStateLabel 24 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 24)
        (Get-PullRequests)[0].State | Should -Be 'MERGED'
        @(Get-JourneyBoardWarnings) | Should -HaveCount 1
        @(Get-JourneyBoardWarnings)[0] | Should -Match 'SECURITY\.md § Board token'
        @($global:FakeGitHub.SignIns | Where-Object Board) | Should -HaveCount $BoardCalls -Because 'a refused sign-in is not tried again'
        $global:FakeGitHub.Sleeps | Should -BeNullOrEmpty
        @(Get-FakeCommentHeadings 24 | Where-Object { $_ -match '❌|🔁|(?i)board' }) | Should -BeNullOrEmpty
        @((Get-CarrierState 24).attempts | Where-Object { $_.reason }) | Should -BeNullOrEmpty -Because 'no attempt failed'
        $log = Get-Content -Raw -LiteralPath (& (Get-Module Orchestrator) { $KanbanLogFile })
        $log | Should -Not -Match 'Could not resolve project item|Could not read the board card|Lane move failed|Could not list the board|board-token'
        Assert-JourneyClean
    }

    It 'keeps the retry and today''s warning, and asks for no new token, when a user''s board fails for a while' {
        Set-JourneyUserBoard
        $global:FakeGitHub.RefuseBoard = $true
        Add-FakeIssue -Number 25 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 25) -Labels @('agent:backlog')
        Add-ImplementRun -Edits (Get-DocsEdit) -Type docs -Description 'describe the journeys'
        Add-ReviewVerdict
        Set-FakeChecks -Conclusions @{ eval = 'skipped' }

        Invoke-Orchestration -IssueNumber 25 -From implement

        Get-FakeStateLabel 25 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 25)
        Get-JourneyBoardWarnings | Should -BeNullOrEmpty
        @($global:FakeGitHub.Sleeps) | Should -Be @(10, 30)
        Get-Content -Raw -LiteralPath (& (Get-Module Orchestrator) { $KanbanLogFile }) | Should -Match 'Could not read the board card of issue #25'
        Assert-JourneyClean
    }

    It 'takes an issue from refine to shipped with no board configured, and its log says nothing about one' {
        Add-FakeIssue -Number 22 -Title 'Describe the journeys in the docs' -Body (New-IssueBody)
        Add-EngineResult -Task Refine -Answer (New-StructureAnswer -Body (New-IssueBody) -Estimate 3)
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 22 -From refine

        Get-FakeStateLabel 22 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 22)
        (Get-CarrierState 22).estimate | Should -Be 3
        @(Get-FakeEngineCalls -Task Refine | Where-Object Label -eq 'Refine body')[0].Prompt | Should -Not -Match 'ASSIGN priority'

        $task = if (3 -ge (Get-OrchestratorSetting -Name ImplementLargeFrom)) { 'ImplementLarge' } else { 'ImplementSmall' }
        Add-ImplementRun -Task $task -Edits (Get-DocsEdit) -Type docs -Description 'describe the journeys'
        Add-ReviewVerdict
        Set-FakeChecks -Conclusions @{ eval = 'skipped' }

        Invoke-Orchestration -IssueNumber 22 -From implement

        Get-FakeStateLabel 22 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 22)
        (Get-PullRequests)[0].State | Should -Be 'MERGED'
        @($global:FakeGitHub.Calls | Where-Object { $_ -like 'gh project *' }) | Should -BeNullOrEmpty
        @($global:FakeGitHub.CardReads) | Should -BeNullOrEmpty
        $log = Get-Content -Raw -LiteralPath (& (Get-Module Orchestrator) { $KanbanLogFile })
        $log | Should -Match 'Issue #22 refined'
        $log | Should -Not -Match '(?i)\bboard\b|\blane\b|project (field|item)|KANBAN_|setup\.ps1'
        Assert-JourneyClean
    }

    It 'keeps an already-implemented issue closed when the clean-up after its close or a follow-up fails, and leaves the repair to the closed event' {
        Add-FakeIssue -Number 34 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 34) -Labels @('agent:backlog')
        Set-JourneyBoard
        Add-FakeBoardItem -Issue 34 -Status 'Backlog'
        Add-ImplementRun -Edits @{} -AlreadyMet `
            -FollowUps @(@{ title = 'Link the journeys page'; why = 'No page links it.'; waits_on_owner = $false })
        # The merged pull requests listing fails just after the close (#522 review), and the follow-up opened
        # after it cannot be recorded.
        $global:FakeGitHub.RefuseMergedList = $true
        Set-FakeGhFailure -Match 'PATCH' -Body '"follow_ups_opened"' -Times 99 -Message 'gh: Server Error (HTTP 502)'

        Invoke-Orchestration -IssueNumber 34 -From implement

        # No retry, no failure: the round ends with the issue closed and one note.
        (Get-FakeIssue 34).State | Should -Be 'CLOSED' -Because (Get-JourneyStory 34)
        $headings = Get-FakeCommentHeadings 34
        @($headings | Where-Object { $_ -like '🤖❌*' -or $_ -like '🤖🔁*' }) | Should -BeNullOrEmpty
        @(Get-FakeComments 34 | Where-Object { $_.Body.StartsWith('🤖⏹ Closed without a merge') }).Count | Should -Be 1
        Get-FakeStateLabel 34 | Should -Not -BeIn @('agent:failed', 'agent:shipped')

        # The closed event's job repairs it and adds no second note.
        $global:FakeGitHub.RefuseMergedList = $false
        Complete-ClosedIssue -IssueNumber 34 | Should -Not -BeNullOrEmpty
        Get-FakeStateLabel 34 | Should -BeNullOrEmpty
        (Get-FakeBoardItem 34).status | Should -Be 'Shipped'
        @(Get-FakeComments 34 | Where-Object { $_.Body.StartsWith('🤖⏹ Closed without a merge') }).Count | Should -Be 1
        Assert-JourneyClean
    }

    It 'fails the attempt of an implement run whose closing note lacks <Field>' -ForEach @(
        @{ Field = 'already_met'; Reason = 'is not a boolean' }
        @{ Field = 'change_type'; Reason = 'is missing or blank' }
    ) {
        Add-FakeIssue -Number 33 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 33) -Labels @('agent:backlog')
        $answer = New-ClosingNote -Implemented 'Described the journeys'
        $answer.Remove($Field)
        Add-EngineResult -Task ImplementSmall -Edits (Get-DocsEdit) -Answer $answer
        Add-ImplementRun -Edits (Get-DocsEdit -Line 'A journey follows one issue.') -Type docs -Description 'describe the journeys'
        Add-ReviewVerdict

        Invoke-Orchestration -IssueNumber 33 -From implement

        Get-FakeStateLabel 33 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 33)
        $max = Get-OrchestratorSetting -Name MaxRetries
        (Get-FakeCommentHeadings 33) | Should -Contain "🤖🔁 Attempt 1/$max failed at **implement** — Implement produced no checked answer: '$Field' $Reason"
        Assert-JourneyClean
    }

    It 'leaves a file on the secrets denylist out of the commit and reports it' {
        Stop-Journey $script:repo
        $files = Get-JourneyFiles
        $files['config/old_secret.txt'] = "retired`n"
        $script:repo = Start-Journey -Name 'Build: secrets denylist' -Files $files
        Add-FakeIssue -Number 25 -Title 'Name the journeys in the glossary' -Body (New-PlannedIssueBody -Number 25) -Labels @('agent:backlog')
        Add-ImplementRun -Edits @{
            'CONTEXT.md'                 = (Get-GlossaryText -Rows '| Journey | A test that follows an issue |')
            'docs/secrets-management.md' = "# Secrets`n`nEvery secret comes from the environment.`n"
            '.env'                       = "API_TOKEN=not-for-git`n"
            'config/deploy.key'          = "-----BEGIN KEY-----`n"
            'config/db_credentials.json' = "{ ""user"": ""app"" }`n"
            'config/secrets.json'        = "{ ""token"": ""x"" }`n"
            'certs/site.pem'             = "-----BEGIN CERTIFICATE-----`n"
            'certs/site.pfx'             = "binary`n"
            'config/old_secret.txt'      = $null   # a deletion is never held back
        } -Type docs -Description 'name the journeys in the glossary'
        Add-ReviewVerdict

        Invoke-Orchestration -IssueNumber 25 -From implement

        Get-FakeStateLabel 25 | Should -Be 'human:approval' -Because (Get-JourneyStory 25)
        $denied = @(Get-FakeComments 25 | Where-Object { $_.Body.StartsWith('🤖 Secrets Denylist') })
        $denied.Count | Should -Be 1
        $lines = @($denied[0].Body -split '\r?\n' | Where-Object { $_ -like 'Unstaged by the secrets denylist: *' })
        $lines | Sort-Object | Should -Be @(
            'Unstaged by the secrets denylist: .env'
            'Unstaged by the secrets denylist: certs/site.pem'
            'Unstaged by the secrets denylist: certs/site.pfx'
            'Unstaged by the secrets denylist: config/db_credentials.json'
            'Unstaged by the secrets denylist: config/deploy.key'
            'Unstaged by the secrets denylist: config/secrets.json'
        )
        $pr = (Get-PullRequests)[0]
        Get-RemoteFiles $repo -Branch $pr.Head | Sort-Object | Should -Be @('config/old_secret.txt', 'CONTEXT.md', 'docs/secrets-management.md')
        Get-RemoteFileContent $repo -Branch $pr.Head -Path 'config/old_secret.txt' | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'ends the round after the second attempt when it fails before the agent runs the same way twice' {
        $max = Get-OrchestratorSetting -Name MaxRetries
        $pr  = New-HeldIssue -Number 31 -Title 'Name the journeys in the glossary' -Row '| Journey | A test that follows an issue through the orchestrator |'
        $implemented = @(Get-FakeEngineCalls -Task ImplementSmall).Count
        # A new round is queued for the held pull request, and GitHub refuses to take it
        # back to draft: every attempt fails there, before the agent runs.
        $null = Remove-FakeLabel -Number 31 -Label 'human:approval'
        Add-FakeLabel -Number 31 -Label 'agent:backlog'
        $global:FakeGitHub.RefusePrReady = $true

        Invoke-Orchestration -IssueNumber 31 -From implement

        Get-FakeStateLabel 31 | Should -Be 'agent:failed' -Because (Get-JourneyStory 31)
        @(Get-FakeEngineCalls -Task ImplementSmall).Count | Should -Be $implemented -Because 'the agent never ran'
        $carrier = Get-CarrierState 31
        $carrier.attempt_count | Should -Be 2
        $carrier.failed_at | Should -Be 'implement'
        @($carrier.attempts | Where-Object { $_.reason -like "gh pr ready $($pr.Number)*" }).Count | Should -Be 2
        $headings = Get-FakeCommentHeadings 31
        @($headings | Where-Object { $_ -like "🤖🔁 Attempt 1/$max failed at **implement** — gh pr ready $($pr.Number)*" }).Count | Should -Be 1
        @($headings | Where-Object { $_ -like '🤖🔁 Attempt 2/*' }) | Should -BeNullOrEmpty
        $headings | Should -Not -Contain "🤖❌ Failed after $max attempts — needs you"
        $headings[-1] | Should -Be '🤖❌ Stopped — the same failure happened twice before the agent ran at **implement**'
        $stop = (Get-FakeComments 31)[-1].Body
        $stop | Should -Match "(?s)``````text\s+gh pr ready $($pr.Number) .*HTTP 502"
        $stop | Should -Match 'comment on this issue — that starts a new round'
        Assert-JourneyClean
    }

    It 'gives an agent that fails the same way every time every attempt of the round' {
        $max = Get-OrchestratorSetting -Name MaxRetries
        Add-FakeIssue -Number 32 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 32) -Labels @('agent:backlog')
        foreach ($n in 1..$max) { Add-EngineResult -Task ImplementSmall -Outcome failed }

        Invoke-Orchestration -IssueNumber 32 -From implement

        Get-FakeStateLabel 32 | Should -Be 'agent:failed' -Because (Get-JourneyStory 32)
        @(Get-FakeEngineCalls -Task ImplementSmall).Count | Should -Be $max
        $carrier = Get-CarrierState 32
        $carrier.attempt_count | Should -Be $max
        @($carrier.attempts | Select-Object -ExpandProperty reason -Unique) | Should -Be @('The engine failed to implement: Implement failed (scripted)')
        $headings = Get-FakeCommentHeadings 32
        $headings[-1] | Should -Be "🤖❌ Failed after $max attempts — needs you"
        @($headings | Where-Object { $_ -like '🤖❌ Stopped*' }) | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'ends an implement run red with the label as it was, and no error comment, when the issue cannot be read on any attempt' {
        Add-FakeIssue -Number 36 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 36) -Labels @('agent:backlog')
        Set-FakeGhFailure -Match 'issues/36 --jq .*title' -Times 3 -Message 'gh: Bad Gateway (HTTP 502)'

        { Invoke-Orchestration -IssueNumber 36 -From implement } | Should -Throw '*Could not read issue #36 (run start) after 3 attempts:*HTTP 502*'

        Get-FakeStateLabel 36 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 36)
        Get-FakeTransitions | Should -BeNullOrEmpty
        @(Get-FakeEngineCalls | Where-Object { $_.Task -like 'Implement*' }) | Should -BeNullOrEmpty
        Get-RemoteBranches $repo | Should -Be @('main') -Because 'no branch is named from a title that was not read'
        @(Get-PullRequests).Count | Should -Be 0
        @(Get-FakeCommentHeadings 36 | Where-Object { $_ -like '🤖❌*' }) | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'ends a round red before ship merges, with the label as it was, and no error comment, when the issue cannot be read after the review' {
        Add-FakeIssue -Number 37 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 37) -Labels @('agent:backlog')
        Add-ImplementRun -Edits (Get-DocsEdit) -Type docs -Description 'describe the journeys'
        # GitHub stops answering the issue read while the review runs, on every attempt.
        $script:labelAtFailure = $null
        Add-ReviewVerdict -During {
            $script:labelAtFailure = Get-FakeStateLabel 37
            Set-FakeGhFailure -Match 'issues/37 --jq .*title' -Times 99 -Message 'gh: Bad Gateway (HTTP 502)'
        }

        { Invoke-Orchestration -IssueNumber 37 -From implement } | Should -Throw '*Could not read issue #37*after 3 attempts:*HTTP 502*'

        $script:labelAtFailure | Should -Be 'agent:reviewing'
        Get-FakeStateLabel 37 | Should -Be $script:labelAtFailure -Because (Get-JourneyStory 37)
        $pr = (Get-PullRequests)[0]
        $pr.State | Should -Be 'OPEN' -Because 'nothing is merged after a read that failed'
        $headings = @(Get-FakeCommentHeadings 37)
        @($headings | Where-Object { $_ -like '🤖❌*' -or $_ -like '🤖✅ Merged*' -or $_ -like '🤖🔁*' }) | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'merges nothing when the changed files of a pull request that changes a file that waits cannot be read' {
        Add-FakeIssue -Number 38 -Title 'Name the journeys in the glossary' -Body (New-PlannedIssueBody -Number 38) -Labels @('agent:backlog')
        Add-ImplementRun -Edits @{ 'CONTEXT.md' = (Get-GlossaryText -Rows '| Journey | A test that follows an issue |') } `
            -Type docs -Description 'name the journeys in the glossary'
        Add-ReviewVerdict
        # Only the names read: the review's read of the patch answers.
        Set-FakeGhFailure -Match '--paginate .*pulls/\d+/files' -Times 3 -Message 'gh: Bad Gateway (HTTP 502)'

        { Invoke-Orchestration -IssueNumber 38 -From implement } | Should -Throw '*Could not read the changed files of pull request #*after 3 attempts:*HTTP 502*'

        Get-FakeStateLabel 38 | Should -Be 'agent:reviewing' -Because (Get-JourneyStory 38)
        $pr = (Get-PullRequests)[0]
        $pr.State   | Should -Be 'OPEN' -Because 'nothing is merged after a read that failed'
        $pr.IsDraft | Should -BeTrue
        @(Get-FakeCommentHeadings 38 | Where-Object { $_ -like '🤖❌*' -or $_ -like '🤖⏸*' -or $_ -like '🤖✅ Merged*' }) | Should -BeNullOrEmpty
        @((Get-CarrierState 38).attempts | Where-Object { $_.reason }) | Should -BeNullOrEmpty -Because 'no attempt is counted as failed'
        Assert-JourneyClean
    }

    It 'judges nothing when the patch of the pull request cannot be read' {
        Add-FakeIssue -Number 39 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 39) -Labels @('agent:backlog')
        Add-ImplementRun -Edits (Get-DocsEdit) -Type docs -Description 'describe the journeys'
        # Only the patch read: the names read answers.
        Set-FakeGhFailure -Match 'pr diff \d+' -Times 3 -Message 'gh: Bad Gateway (HTTP 502)'

        { Invoke-Orchestration -IssueNumber 39 -From implement } | Should -Throw '*Could not read the patch of pull request #*after 3 attempts:*HTTP 502*'

        @(Get-FakeEngineCalls -Task Review) | Should -BeNullOrEmpty
        Get-FakeStateLabel 39 | Should -Be 'agent:reviewing' -Because (Get-JourneyStory 39)
        $pr = (Get-PullRequests)[0]
        $pr.State   | Should -Be 'OPEN'
        $pr.IsDraft | Should -BeTrue
        @($pr.Reviews) | Should -BeNullOrEmpty
        (Get-CarrierState 39).review_approval | Should -BeNullOrEmpty
        @((Get-CarrierState 39).attempts | Where-Object { $_.reason }) | Should -BeNullOrEmpty -Because 'no attempt is counted as failed'
        @(Get-FakeCommentHeadings 39 | Where-Object { $_ -like '🤖✅ Review Approved*' -or $_ -like '🤖❌*' -or $_ -like '🤖🔁*' -or $_ -like '🤖✅ Merged*' }) | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'stops a round whose issue the owner shipped meanwhile, and never opens a second pull request' {
        Add-FakeIssue -Number 26 -Title 'Describe the journeys in the docs' -Body (New-PlannedIssueBody -Number 26) -Labels @('agent:backlog')
        # The first attempt opens the PR; its CI fails.
        Set-FakeChecks -Conclusions @{ lint = 'failure' }
        Add-ImplementRun -Edits (Get-DocsEdit) -Type docs -Description 'describe the journeys'
        Add-ReviewVerdict
        # While the second attempt's agent runs, the owner merges the PR by hand, and the
        # workflow's pull_request-closed step reconciles the issue.
        Add-ImplementRun -Edits (Get-DocsEdit -Line 'Take two.') -Type docs -Description 'describe the journeys again' -During {
            $closed = Complete-FakePullRequest -Number $global:FakeGitHub.PullRequests[0].Number -Merged -Ready
            Complete-HeldPR @closed
        }

        Invoke-Orchestration -IssueNumber 26 -From implement

        Get-FakeStateLabel 26 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 26)
        @(Get-PullRequests).Count | Should -Be 1
        $pr = (Get-PullRequests)[0]
        $pr.State | Should -Be 'MERGED'
        # Nothing was pushed after the merge: GitHub deleted the branch, and it stays gone.
        Get-RemoteBranches $repo | Should -Not -Contain $pr.Head
        Get-RemoteFileContent $repo -Branch main -Path 'docs/journeys.md' | Should -Be ((Get-DocsEdit)['docs/journeys.md'].TrimEnd("`n"))
        @(Get-FakeEngineCalls -Task Review).Count | Should -Be 1
        $headings = Get-FakeCommentHeadings 26
        $headings | Should -Contain '🤖✅ Merged'
        $headings[-1] | Should -Be "🤖⏹ Stopped — issue already shipped (PR #$($pr.Number) merged); this round pushes nothing more and opens no pull request."
        @($headings | Where-Object { $_ -like '🤖⏹*' }).Count | Should -Be 1
        @($headings | Where-Object { $_ -like '🤖❌ Failed*' -or $_ -like '🤖❌ Implement Failed*' }) | Should -BeNullOrEmpty
        Assert-JourneyClean
    }
}
