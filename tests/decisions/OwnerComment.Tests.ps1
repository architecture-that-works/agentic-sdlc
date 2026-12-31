#Requires -Version 7.0
<#
    Decision table — what an owner's comment leads to, by the state label the issue
    is in. One row per class of state; each row enters through Invoke-Orchestration -From comment
    and asserts what the owner sees: the comment the orchestrator answers with, whether the
    label stays, and that no model was called. Then the states whose comment starts
    something: a retry of a failed issue, and a revision of a held pull request.

    The table asserts outcomes, never the OnComment values of $StateLabels
    (lib/Config.ps1): those are written once, there (TEMPLATE.md, "One definition").
    A comment that starts refine (human:decision, an unlabelled issue) is the Refine
    journey's.

    Then the owner's feedback on the issue's pull request (#537), entering as the
    pr-feedback job does: Invoke-Orchestration -From comment -PRNumber, with -ReviewId for
    a review. A conversation comment, a Comment review and a Request changes review on a
    held PR each queue a revision; an inline comment reaches the owner-comments block under
    its path:line, its suggestion verbatim; an Approve, a bot's review and an outsider's
    review start nothing and post nothing. On the other labels the outcome is the issue
    comment's. Every row's record stays on the issue, and the PR gets at most one line.
    Then which pull request's feedback belongs to an issue at all (Resolve-PRIssue). Last,
    what counts as the owner's decision when the review judges a change that is hard to undo
    (Format-OwnerDecisionRule, #742): by who opened the issue and under whose name an answer is.

    A held pull request is starting material, written straight into the fake GitHub and
    the remote (Add-HeldPullRequest): no row runs an implement, review or ship round. The
    rows still keep a temporary repository, since Invoke-Orchestration resets the working
    tree it runs in. A whole revision after an owner's comment or review is the Held journey's.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
    # The engine calls of an implement → review → ship round, which no row makes.
    function Get-BuildRoundCalls {
        return @(Get-FakeEngineCalls | Where-Object { $_.Task -in @('ImplementSmall', 'ImplementLarge', 'CommitMessage', 'Review') })
    }
}

Describe 'Decision: an owner comment' {
    BeforeEach { $script:repo = Start-Journey -Name "Decision: $($____Pester.CurrentTest.Name)" }
    AfterEach { Stop-Journey $script:repo }

    It 'on <Class> (<Label>) is answered with <Answer>' -ForEach @(
        @{ Class = 'a label whose run is queued or under way'; Label = 'agent:implementing'; Answer = '· comment noted' }
        # A parent split into child issues: the comment never starts a run of it (#523).
        @{ Class = 'a split parent';                           Label = 'agent:split';        Answer = '· comment noted' }
        @{ Class = 'the terminal label';                       Label = 'agent:shipped';      Answer = 'nothing' }
        @{ Class = 'a held pull request that is gone';         Label = 'human:approval';     Answer = '· no open PR found for this issue — comment noted, but no revision started' }
    ) {
        Add-FakeIssue -Number 30 -Title 'Name the decisions' -Body (New-PlannedIssueBody -Number 30) -Labels @($Label)
        Add-FakeComment -Issue 30 -Body 'How is this going?'

        $null = Invoke-Orchestration -IssueNumber 30 -From comment

        $expected = if ($Answer -eq 'nothing') { @() } else { @($Answer) }
        @(Get-FakeCommentHeadings 30 | Where-Object { $_ -ne 'How is this going?' }) | Should -Be $expected -Because (Get-JourneyStory 30)
        Get-FakeStateLabel 30 | Should -Be $Label
        # Every run pings the engine first (EngineCheck); no stage's model runs.
        @(Get-FakeEngineCalls | Where-Object Task -ne 'EngineCheck') | Should -BeNullOrEmpty
        Get-FakeTransitions | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'on agent:failed restarts a planned issue at implement' {
        Add-FakeIssue -Number 31 -Title 'Name the decisions' -Body (New-PlannedIssueBody -Number 31) -Labels @('agent:failed')
        Add-FakeComment -Issue 31 -Body 'I fixed the token; try again.'

        $stage = Invoke-Orchestration -IssueNumber 31 -From comment

        $stage | Should -Be 'implement'
        Get-FakeStateLabel 31 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 31)
        @(Get-FakeCommentHeadings 31)[-1] | Should -Be '· restarting from implement (owner comment)'
        @(Get-FakeEngineCalls | Where-Object Task -ne 'EngineCheck') | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'on agent:failed sends an issue that is not planned back to refine' {
        Add-FakeIssue -Number 32 -Title 'Greet the visitor by name' -Body (New-IssueBody) -Labels @('agent:failed')
        Add-FakeComment -Issue 32 -Body 'The goal is clearer now.'

        $stage = Invoke-Orchestration -IssueNumber 32 -From comment

        $stage | Should -Be 'refine'
        Get-FakeStateLabel 32 | Should -BeNullOrEmpty
        @($global:FakeGitHub.Dispatches | ForEach-Object { "$($_.Workflow) $($_.Fields -join ' ')" }) | Should -Be @('orchestrator.yml stage=refine issue_number=32')
        Assert-JourneyClean
    }

    It 'on human:approval with an open pull request queues a revision, keeping the hold' {
        Stop-Journey $script:repo
        $script:repo = Start-Journey -Name 'Decision: a revision of a held pull request' -Files (Get-JourneyFiles)
        $null = Add-HeldPullRequest -Repo $script:repo -Number 33 -Title 'Name the decisions' -Row '| Decision | A table of outcomes |'
        Add-FakeComment -Issue 33 -Body 'Call it a decision table.'
        $runs = @(Get-FakeRuns).Count

        $null = Invoke-Orchestration -IssueNumber 33 -From comment

        Get-FakeStateLabel 33 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 33)
        (Get-CarrierState 33).approval_required | Should -BeTrue
        @(Get-FakeCommentHeadings 33)[-1] | Should -Be "· revision queued at agent:backlog — the implement run will pick up the owner's change request"
        # The label event is the implement run; no dispatch is made beside it.
        Get-FakeDispatches | Should -BeNullOrEmpty
        @(Get-FakeRuns | Select-Object -Skip $runs | ForEach-Object Name) | Should -Be @('implement #33 Name the decisions')
        Get-BuildRoundCalls | Should -BeNullOrEmpty
        Assert-JourneyClean
    }
}

Describe 'Decision: owner feedback on a pull request' {
    BeforeAll {
        $script:Link = '· Feedback routed to #33, see the issue.'
        $script:Revision = "· revision queued at agent:backlog — the implement run will pick up the owner's change request"
        # The owner-comments block every stage prompt reads.
        function Get-OwnerBlock { param([int]$Issue) & (Get-Module Orchestrator) { param($n) Format-OwnerComments -IssueNumber $n } $Issue }
    }
    BeforeEach {
        $script:repo = Start-Journey -Name "Decision: $($____Pester.CurrentTest.Name)" -Files (Get-JourneyFiles)
    }
    AfterEach { Stop-Journey $script:repo }

    Context 'on a held pull request' {
        BeforeEach { $script:pr = Add-HeldPullRequest -Repo $script:repo -Number 33 -Title 'Name the decisions' -Row '| Decision | A table of outcomes |' }
        # The held pull request is seeded: no row runs an implement, review or ship round.
        AfterEach { Get-BuildRoundCalls | Should -BeNullOrEmpty }

        It 'a <Kind> queues a revision, keeping the hold, and links the issue on the PR' -ForEach @(
            @{ Kind = 'conversation comment' }
            @{ Kind = 'Comment review';          State = 'COMMENTED' }
            @{ Kind = 'Request changes review';  State = 'CHANGES_REQUESTED' }
        ) {
            $route = @{ IssueNumber = 33; From = 'comment'; PRNumber = $pr.Number }
            if ($State) { $route.ReviewId = Add-FakeReview -PR $pr.Number -State $State -Body 'Call it a decision table.' }
            else { Add-FakePrComment -PR $pr.Number -Body 'Call it a decision table.' }
            $calls = @(Get-FakeEngineCalls).Count

            Invoke-Orchestration @route | Should -BeTrue

            Get-FakeStateLabel 33 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 33)
            (Get-CarrierState 33).approval_required | Should -BeTrue
            @(Get-FakeCommentHeadings 33)[-1] | Should -Be $Revision
            @(Get-FakeCommentHeadings $pr.Number) | Should -Be @($Link)
            @(Get-FakeEngineCalls | Select-Object -Skip $calls | Where-Object Task -ne 'EngineCheck') | Should -BeNullOrEmpty
            Get-OwnerBlock 33 | Should -Match 'Call it a decision table\.'
            Assert-JourneyClean
        }

        It 'an inline comment reaches the owner-comments block under its path:line, its suggestion verbatim' {
            $suggestion = "Plural, please.`n``````suggestion`n| Decisions | A table of outcomes |`n``````"
            $id = Add-FakeReview -PR $pr.Number -State COMMENTED -Comments @(
                @{ Path = 'CONTEXT.md'; Line = 7; Body = $suggestion }
                @{ Path = 'README.md'; Line = $null; OriginalLine = 1; Body = 'Name the sandbox.' }
            )

            Invoke-Orchestration -IssueNumber 33 -From comment -PRNumber $pr.Number -ReviewId $id | Should -BeTrue

            Get-FakeStateLabel 33 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 33)
            $block = Get-OwnerBlock 33
            $block | Should -Match ([regex]::Escape("CONTEXT.md:7`n$suggestion"))
            # A line the diff no longer shows falls back to the line it was written on.
            $block | Should -Match ([regex]::Escape("README.md:1`nName the sandbox."))
            Assert-JourneyClean
        }

        It 'a comment on a whole file is headed by its path alone' {
            $id = Add-FakeReview -PR $pr.Number -State COMMENTED -Comments @(
                @{ Path = 'README.md'; Line = $null; OriginalLine = $null; Body = 'Name the sandbox.' }
            )

            Invoke-Orchestration -IssueNumber 33 -From comment -PRNumber $pr.Number -ReviewId $id | Should -BeTrue

            $block = Get-OwnerBlock 33
            $block | Should -Match ([regex]::Escape("]`nREADME.md`nName the sandbox."))
            $block | Should -Not -Match ([regex]::Escape('README.md:'))
            Assert-JourneyClean
        }

        It 'a review on an issue renamed since its branch was made still queues a revision' {
            (Get-FakeIssueRecord -Number 33).Title = 'Name every decision'
            $id = Add-FakeReview -PR $pr.Number -State CHANGES_REQUESTED -Body 'Call it a decision table.'

            Invoke-Orchestration -IssueNumber 33 -From comment -PRNumber $pr.Number -ReviewId $id | Should -BeTrue

            Get-FakeStateLabel 33 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 33)
            @(Get-FakeCommentHeadings 33)[-1] | Should -Be $Revision
            Assert-JourneyClean
        }

        It 'an Approve review''s inline comments never reach the prompt' {
            $null = Add-FakeReview -PR $pr.Number -State APPROVED -Comments @(@{ Path = 'CONTEXT.md'; Line = 7; Body = 'Nice wording.' })

            Get-OwnerBlock 33 | Should -Not -Match 'Nice wording'
            Assert-JourneyClean
        }

        It '<Kind> starts nothing, posts nothing and never reaches the prompt' -ForEach @(
            @{ Kind = 'an Approve review';      State = 'APPROVED';          Login = 'owner';     Type = 'User'; Association = 'OWNER' }
            @{ Kind = 'a bot''s review';         State = 'CHANGES_REQUESTED'; Login = 'lint[bot]'; Type = 'Bot';  Association = 'NONE' }
            @{ Kind = 'an outsider''s review';   State = 'CHANGES_REQUESTED'; Login = 'stranger';  Type = 'User'; Association = 'CONTRIBUTOR' }
        ) {
            $id = Add-FakeReview -PR $pr.Number -State $State -Body 'Ship my change too.' -Login $Login -Type $Type -AuthorAssociation $Association
            $comments = @(Get-FakeComments 33).Count
            $calls = @(Get-FakeEngineCalls).Count

            Invoke-Orchestration -IssueNumber 33 -From comment -PRNumber $pr.Number -ReviewId $id | Should -BeFalse

            Get-FakeStateLabel 33 | Should -Be 'human:approval' -Because (Get-JourneyStory 33)
            @(Get-FakeComments 33).Count | Should -Be $comments
            Get-FakeComments $pr.Number | Should -BeNullOrEmpty
            @(Get-FakeEngineCalls).Count | Should -Be $calls
            Get-OwnerBlock 33 | Should -Not -Match 'Ship my change too'
            Assert-JourneyClean
        }

        It 'an outsider''s or a bot''s PR comment never reaches the prompt' {
            Add-FakePrComment -PR $pr.Number -Body 'Add my feature too.' -AuthorAssociation CONTRIBUTOR -Login 'stranger'
            Add-FakePrComment -PR $pr.Number -Body 'Coverage dropped.' -AuthorAssociation NONE -Login 'cov[bot]' -Type Bot
            Add-FakePrComment -PR $pr.Number -Body 'Keep the table short.'

            $block = Get-OwnerBlock 33

            $block | Should -Match 'Keep the table short\.'
            $block | Should -Not -Match 'Add my feature too|Coverage dropped'
            Assert-JourneyClean
        }
    }

    It 'a PR comment on <Label> is answered on the issue with <Answer>' -ForEach @(
        @{ Label = 'agent:backlog';      Answer = '· comment noted' }
        @{ Label = 'agent:implementing'; Answer = '· comment noted' }
        @{ Label = 'agent:reviewing';    Answer = '· comment noted' }
        @{ Label = 'agent:shipped';      Answer = 'nothing' }
    ) {
        Add-FakeIssue -Number 33 -Title 'Name the decisions' -Body (New-PlannedIssueBody -Number 33) -Labels @($Label)
        $pr = Add-FakePullRequest -Number 34 -Head 'feature/33-name-decisions'
        Add-FakePrComment -PR 34 -Body 'How is this going?'

        $null = Invoke-Orchestration -IssueNumber 33 -From comment -PRNumber 34

        $quiet = $Answer -eq 'nothing'
        @(Get-FakeCommentHeadings 33) | Should -Be @(if (-not $quiet) { $Answer }) -Because (Get-JourneyStory 33)
        @(Get-FakeCommentHeadings 34) | Should -Be @(if (-not $quiet) { $Link })
        Get-FakeStateLabel 33 | Should -Be $Label
        @(Get-FakeEngineCalls | Where-Object Task -ne 'EngineCheck') | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'a pull request from <Head> (<Why>) belongs to issue <Issue>' -ForEach @(
        @{ Head = 'feature/33-name-decisions';     State = 'OPEN';   HeadRepo = '';               Why = 'open, this repository'; Issue = 33 }
        @{ Head = 'dependabot/pip/ruff-0.9.0';     State = 'OPEN';   HeadRepo = '';               Why = 'Dependabot';            Issue = 0 }
        @{ Head = 'template-update';               State = 'OPEN';   HeadRepo = '';               Why = 'the template update';   Issue = 0 }
        @{ Head = 'feature/33-name-decisions';     State = 'OPEN';   HeadRepo = 'stranger/sandbox'; Why = 'a fork';              Issue = 0 }
        @{ Head = 'feature/33-name-decisions';     State = 'CLOSED'; HeadRepo = '';               Why = 'closed';                Issue = 0 }
        @{ Head = 'feature/33-name-decisions';     State = 'MERGED'; HeadRepo = '';               Why = 'merged';                Issue = 0 }
    ) {
        $fork = @{}
        if ($HeadRepo) { $fork.HeadRepo = $HeadRepo }
        $null = Add-FakePullRequest -Number 34 -Head $Head -State $State @fork

        Resolve-PRIssue -PRNumber 34 | Should -Be $Issue
        Assert-JourneyClean
    }
}

# The pure rules behind the rows above, without the fake GitHub.
Describe 'Decision: which pull request feedback counts' {
    BeforeAll {
        $script:Mod = Get-Module Orchestrator
        $script:Repo = 'owner/sandbox'
    }

    It 'a pull request in state <State> from <HeadRepo> on <Ref> belongs to issue <Issue>' -ForEach @(
        @{ State = 'open';   HeadRepo = 'owner/sandbox';    Ref = 'feature/33-name';  Issue = 33 }
        @{ State = 'closed'; HeadRepo = 'owner/sandbox';    Ref = 'feature/33-name';  Issue = 0 }
        @{ State = 'open';   HeadRepo = 'stranger/sandbox'; Ref = 'feature/33-name';  Issue = 0 }
        @{ State = 'open';   HeadRepo = '';                 Ref = 'feature/33-name';  Issue = 0 }
        @{ State = 'open';   HeadRepo = 'owner/sandbox';    Ref = 'dependabot/pip/x'; Issue = 0 }
    ) {
        & $Mod { param($s, $h, $r, $repo) Get-PRHeadIssue -State $s -HeadRepo $h -Ref $r -Repo $repo } $State $HeadRepo $Ref $Repo | Should -Be $Issue
    }

    It 'a <State> review by <Association> with body ''<Body>'' and <Inline> inline comments counts: <Counts>' -ForEach @(
        @{ State = 'CHANGES_REQUESTED'; Association = 'OWNER';       Type = 'User'; Body = 'Fix it.'; Inline = 0; Counts = $true }
        @{ State = 'COMMENTED';         Association = 'COLLABORATOR'; Type = 'User'; Body = '';        Inline = 1; Counts = $true }
        @{ State = 'COMMENTED';         Association = 'OWNER';       Type = 'User'; Body = '  ';      Inline = 0; Counts = $false }
        @{ State = 'APPROVED';          Association = 'OWNER';       Type = 'User'; Body = 'LGTM';    Inline = 1; Counts = $false }
        @{ State = 'DISMISSED';         Association = 'OWNER';       Type = 'User'; Body = 'Fix it.'; Inline = 0; Counts = $false }
        @{ State = 'PENDING';           Association = 'OWNER';       Type = 'User'; Body = 'Fix it.'; Inline = 0; Counts = $false }
        @{ State = 'CHANGES_REQUESTED'; Association = 'CONTRIBUTOR'; Type = 'User'; Body = 'Fix it.'; Inline = 0; Counts = $false }
        @{ State = 'CHANGES_REQUESTED'; Association = 'NONE';        Type = 'Bot';  Body = 'Fix it.'; Inline = 0; Counts = $false }
    ) {
        $review = [pscustomobject]@{ id = 1; state = $State; login = 'someone'; type = $Type; association = $Association; created_at = '2026-12-18T10:00:00Z'; body = $Body }
        & $Mod { param($r, $n) Test-ReviewFeedback -Review $r -InlineCount $n } $review $Inline | Should -Be $Counts
    }

    It 'a missing review does not count' {
        & $Mod { Test-ReviewFeedback -Review $null -InlineCount 3 } | Should -BeFalse
    }

    It 'the feedback entries keep only counting reviews, and an inline comment''s line falls back to original_line' {
        $who = @{ login = 'someone'; type = 'User'; association = 'OWNER'; created_at = '2026-12-18T10:00:00Z' }
        $reviews = @(
            [pscustomobject](@{ id = 1; state = 'CHANGES_REQUESTED'; body = 'Rename it.' } + $who)
            [pscustomobject](@{ id = 2; state = 'DISMISSED';         body = 'Old ask.' } + $who)
            [pscustomobject](@{ id = 3; state = 'APPROVED';          body = 'LGTM' } + $who)
        )
        $inline = @(
            [pscustomobject](@{ review_id = 1; body = 'Here.';   path = 'a.md'; line = $null; original_line = 4 } + $who)
            [pscustomobject](@{ review_id = 3; body = 'Nice.';   path = 'b.md'; line = 2;     original_line = 2 } + $who)
        )
        $entries = & $Mod { param($r, $i) Select-PRFeedback -Talk @() -Reviews $r -Inline $i } $reviews $inline

        @($entries.body) | Should -Be @('Rename it.', 'Here.')
        @($entries)[1].line | Should -Be 4
    }

    It 'an entry is headed by <Header>' -ForEach @(
        @{ Entry = [pscustomobject]@{ body = 'x' };                             Header = '' }
        @{ Entry = [pscustomobject]@{ body = 'x'; path = 'a.md'; line = 7 };     Header = "`na.md:7" }
        @{ Entry = [pscustomobject]@{ body = 'x'; path = 'a.md'; line = $null }; Header = "`na.md" }
    ) {
        & $Mod { param($e) Format-FeedbackWhere -Entry $e } $Entry | Should -Be $Header
    }
}

Describe 'Decision: what the owner decided in an issue' {
    BeforeAll {
        $script:Body = "**Goal**: Tidy the shop.`n**Requirements**:`n1. Drop the old orders.`n**Acceptance Criteria**:`n- [ ] The old orders are gone.`n`n<!-- AGENT-BRIEF:BEGIN -->`nThe brief drops the carts.`n<!-- AGENT-BRIEF:END -->"
    }
    It '<Case> → <Counts>' -ForEach @(
        @{ Case = 'an issue a person opened';                     Counts = 'Drop the old orders', 'The old orders are gone'; Not = 'drops the carts', 'Tidy the shop' }
        @{ Case = 'an issue the App opened';                      Login = 'agent[bot]'; Type = 'Bot'; Association = 'NONE'; Counts = 'none' }
        @{ Case = 'an issue a hand-run orchestrator opened';      Tail = "`n`nParent: #7"; Counts = 'none' }
        @{ Case = 'an issue an outsider opened';                  Association = 'CONTRIBUTOR'; Counts = 'none' }
        @{ Case = 'an answer under the owner''s name';            Type = 'Bot'; Decided = 'octo'; Counts = 'Which orders? → The old ones' }
        @{ Case = 'an answer refine gave itself';                 Type = 'Bot'; Decided = 'refine'; Counts = 'none' }
        @{ Case = 'an owner answer inherited from the parent';    Type = 'Bot'; Inherited = '- Which orders? → The old ones (#7)'; Counts = 'The old ones (#7)' }
        @{ Case = 'a comment of the owner';                       Type = 'Bot'; Comment = 'Delete them all.'; Counts = 'Delete them all.' }
    ) {
        $text = & (Get-Module Orchestrator) { param($r, $body)
            $issue = [pscustomobject]@{ body = "$body$($r.Tail)"; login = "$(if ($r.Login) { $r.Login } else { 'octo' })"
                type = "$(if ($r.Type) { $r.Type } else { 'User' })"; association = "$(if ($r.Association) { $r.Association } else { 'OWNER' })" }
            Format-OwnerDecisionRule -Body $issue.body -Headings (Get-IssueHeadings) -PersonOpened (Test-PersonOpenedIssue -Issue $issue -AppSlug 'agent') `
                -Decided @(if ($r.Decided) { [pscustomobject]@{ text = 'Which orders?'; decision = 'The old ones'; decided_by = $r.Decided } }) `
                -Inherited "$($r.Inherited)" -Comments @(if ($r.Comment) { [pscustomobject]@{ login = 'octo'; body = $r.Comment } })
        } $____Pester.CurrentTest.Data $script:Body
        if ($Counts -eq 'none') { $text | Should -Be 'none' }
        foreach ($part in @($Counts)) { $text.Contains($part) | Should -BeTrue -Because $text }
        foreach ($part in @($Not | Where-Object { $_ })) { $text.Contains($part) | Should -BeFalse -Because $text }
    }
}
