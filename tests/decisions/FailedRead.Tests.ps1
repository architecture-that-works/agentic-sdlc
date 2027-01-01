#Requires -Version 7.0
<#
    Decision table — a GitHub read that fails is never taken for an answer (#635), and a
    write that fails never passes as saved (#645). The author read (Test-TrustedAuthor),
    the one issue reader every stage shares (Read-Issue, over REST), the body reader on top
    of it (Read-IssueBody), the carrier read on top of that (Get-IssueState), the start
    rule's state read (Test-RunMayStart), the comment-list read (Read-IssueComments), the label read (Get-IssueLabel),
    the close read (Get-IssueClose), the dependency-summary read (Get-IssueDependencySummary)
    a split parent's child read (Get-SplitChild, through Close-SplitParent, #656), ship's
    changed-files read (Get-PRPath, #708), its read of a file at a ref (Read-RepositoryFile, #743,
    where a 404 is an absent file) and the review's patch read (Read-PRPatch, #713)
    each go through Invoke-GhRead: Invoke-GhRetry's attempts and back-off, then read_failed when the
    last attempt still exits non-zero — the step in plain words, the attempts made and
    gh's last output verbatim. A read that succeeds decides as before: an untrusted author
    is $false, a body with no AGENT-STATE block the default (unrefined) carrier, a block
    that is not JSON $null, an issue with no labels @(), an issue that serves no dependency summary $null. The body write (Write-IssueBody)
    a required comment (Add-Comment -Required) and a label added or removed (Set-IssueLabel)
    go through Invoke-GhWrite: the same retries, then write_failed — a removal answered 404
    is done; any other comment is retried and then only logged. A hand-over to the owner
    (Submit-OwnerHandover, #655) whose message cannot be posted leaves the label where it was.

    Each row runs the read in the module's scope on the one fake gh, its failures scripted
    with Set-FakeGhFailure; the back-off is recorded in Sleeps, never waited.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')

    # The command line of each read, as the fake gh records it, for Set-FakeGhFailure.
    $script:ReadMatch = @{
        author   = 'issues/30 --jq .*association'
        issue    = 'issues/30 --jq .*title'
        body     = 'issues/30 --jq .*title'
        state    = 'issues/30 --jq .*title'
        start    = 'issues/30 --jq .*title'
        comments = 'issues/30/comments'
        labels   = 'issues/30/labels'
        close    = 'issues/30 --jq .*closed_by'
        dependencies = 'issues/30 --jq \.issue_dependencies_summary'
        child    = 'issues/31 --jq \{state, state_reason, title\}'
        files    = '--paginate .*pulls/34/files'
        patch    = 'pr diff 34'
        file     = 'contents/docs/greet\.md\?ref=feature'
    }

    # Split issue 30 into child 31, still open: the carrier records the child (#523).
    function Add-SplitChild {
        (Get-FakeIssue 30).Body = New-PlannedIssueBody -Number 30 -State @{ children = @(31) }
        Add-FakeIssue -Number 31 -Title 'Greet in Welsh' -Body (New-PlannedIssueBody -Number 31)
    }

    # Pull request 34, whose branch changes two files.
    function Add-ChangedFiles {
        $null = Push-RemoteCommit -Repo $script:repo -Branch 'feature/30-greet-visitor' -Files @{ 'docs/greet.md' = "# Greet`n"; 'CONTEXT.md' = "# Greet`n" }
        Add-FakePullRequest -Number 34 -Head 'feature/30-greet-visitor'
    }

    # Runs read -Read on issue 30 in the module's scope: what it returned, or the error it raised.
    function Invoke-Read {
        param([Parameter(Mandatory)][string]$Read)
        return InModuleScope Orchestrator -Parameters @{ Read = $Read } {
            param($Read)
            try {
                $value = switch ($Read) {
                    'author' { Test-TrustedAuthor -IssueNumber 30 }
                    'issue'  { Read-Issue -IssueNumber 30 }
                    'body'   { Read-IssueBody -IssueNumber 30 -What 'test' }
                    'comments' { , @(Read-IssueComments -IssueNumber 30) }
                    'state'  { Get-IssueState -IssueNumber 30 }
                    'start'  { Test-RunMayStart -IssueNumber 30 -Run refine }
                    'labels' { , @(Get-IssueLabel -IssueNumber 30) }
                    'close'  { Get-IssueClose -IssueNumber 30 }
                    'dependencies' { Get-IssueDependencySummary -IssueNumber 30 }
                    'child'  { Close-SplitParent -IssueNumber 30 }
                    'files'  { , @(Get-PRPath -PRNumber 34) }
                    'patch'  { Read-PRPatch -PRNumber 34 }
                    'file'   { Read-RepositoryFile -Path 'docs/greet.md' -Ref 'feature/30-greet-visitor' }
                }
                [pscustomobject]@{ Value = $value; Ended = $null }
            } catch {
                [pscustomobject]@{ Value = $null; Ended = (Get-StageOutcome -ErrorRecord $_) }
            }
        }
    }
}

Describe 'Decision: a GitHub read that fails' {
    BeforeEach {
        $script:repo = Start-Journey -Name "Decision: $($____Pester.CurrentTest.Name)"
        $body = New-PlannedIssueBody -Number 30
        Add-FakeIssue -Number 30 -Title 'Greet the visitor by name' -Body $body -Labels @('agent:backlog')
    }
    AfterEach { Stop-Journey $script:repo }

    It 'the <Read> read that fails once, then succeeds, returns the real value' -ForEach @(
        @{ Read = 'author' }
        @{ Read = 'issue' }
        @{ Read = 'body' }
        @{ Read = 'state' }
        @{ Read = 'start' }
        @{ Read = 'comments' }
        @{ Read = 'labels' }
        @{ Read = 'close' }
        @{ Read = 'dependencies' }
        @{ Read = 'child' }
        @{ Read = 'files' }
        @{ Read = 'patch' }
        @{ Read = 'file' }
    ) {
        Add-FakeComment -Issue 30 -Body 'First name, please.'
        if ($Read -eq 'child') { Add-SplitChild }
        if ($Read -in 'files', 'patch', 'file') { Add-ChangedFiles }
        Set-FakeGhFailure -Match $script:ReadMatch[$Read] -Times 1

        $result = Invoke-Read -Read $Read

        $result.Ended | Should -BeNullOrEmpty
        switch ($Read) {
            'author' { $result.Value | Should -BeTrue }
            'issue'  {
                $result.Value.title | Should -Be 'Greet the visitor by name'
                $result.Value.state | Should -Be 'open'
                @($result.Value.labels) | Should -Be @('agent:backlog')
                $result.Value.body | Should -Match 'AGENT-STATE:BEGIN'
            }
            'body'   { $result.Value | Should -Match 'AGENT-STATE:BEGIN' }
            'comments' { @($result.Value).body | Should -Be @('First name, please.') }
            'state'  { $result.Value.readiness.planned.done | Should -BeTrue }
            'start'  {
                $result.Value.Label  | Should -Be 'agent:backlog'
                $result.Value.Closed | Should -BeFalse
            }
            'labels' { @($result.Value) | Should -Be @('agent:backlog') }
            'close'  {
                $result.Value.state | Should -Be 'open'
                $result.Value.pull_request | Should -BeFalse
                @($result.Value.labels) | Should -Be @('agent:backlog')
            }
            'dependencies' { $result.Value.blocked_by | Should -Be 0 }
            'child'  { $result.Value | Should -Be 'waiting' -Because 'child #31 is still open' }
            'files'  { @($result.Value) | Sort-Object | Should -Be @('CONTEXT.md', 'docs/greet.md') }
            'file'   { $result.Value | Should -BeExactly '# Greet' }
            'patch'  {
                $result.Value | Should -BeOfType [string]
                $result.Value | Should -Match '(?m)^diff --git .*CONTEXT\.md'
                $result.Value | Should -Match '(?m)^diff --git .*docs/greet\.md'
            }
        }
        @($global:FakeGitHub.Sleeps) | Should -Be @(10)
        Assert-JourneyClean
    }

    It 'the <Read> read that fails every attempt throws read_failed, naming "<Step>" with gh''s words verbatim' -ForEach @(
        @{ Read = 'author'; Step = 'read the author of issue #30' }
        @{ Read = 'issue';  Step = 'read issue #30' }
        @{ Read = 'body';   Step = 'read issue #30 (body: test)' }
        @{ Read = 'state';  Step = 'read issue #30 (body: state)' }
        # The start rule's state read: a failed read never passes a closed issue as open (#645).
        @{ Read = 'start';  Step = 'read issue #30 (start rule)' }
        @{ Read = 'comments'; Step = 'read the comments on issue #30' }
        @{ Read = 'labels'; Step = 'read the labels of issue #30' }
        @{ Read = 'close';  Step = 'read issue #30 (close)' }
        @{ Read = 'dependencies'; Step = 'read issue #30 (dependencies)' }
        @{ Read = 'child';  Step = 'read child issue #31 of #30' }
        @{ Read = 'files';  Step = 'read the changed files of pull request #34' }
        @{ Read = 'patch';  Step = 'read the patch of pull request #34' }
        @{ Read = 'file';   Step = 'read docs/greet.md at feature/30-greet-visitor' }
    ) {
        if ($Read -eq 'child') { Add-SplitChild }
        if ($Read -in 'files', 'patch', 'file') { Add-ChangedFiles }
        Set-FakeGhFailure -Match $script:ReadMatch[$Read] -Times 3 -Message 'gh: Service Unavailable (HTTP 503) — try again later'

        $result = Invoke-Read -Read $Read

        $result.Value | Should -BeNullOrEmpty
        $result.Ended.Outcome | Should -Be 'read_failed'
        $result.Ended.Follows | Should -Be 'rethrow'
        $result.Ended.Reason | Should -BeLike "Could not $Step* after 3 attempts:*"
        $result.Ended.Reason | Should -Match ([regex]::Escape('gh: Service Unavailable (HTTP 503) — try again later'))
        @($global:FakeGitHub.Sleeps) | Should -Be @(10, 30)
        $global:FakeGitHub.Changes | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'a clean read of <Case> → <Expected>' -ForEach @(
        @{ Case = 'an untrusted author';           Read = 'author'; Expected = 'false' }
        @{ Case = 'a body with no state block';    Read = 'state';  Expected = 'unrefined' }
        @{ Case = 'a state block that is not JSON'; Read = 'state'; Expected = 'null' }
        @{ Case = 'an issue with no labels';       Read = 'labels'; Expected = 'none' }
    ) {
        $issue = Get-FakeIssue 30
        switch ($Case) {
            'an untrusted author'            { $issue.AuthorAssociation = 'NONE'; $issue.Login = 'stranger' }
            'a body with no state block'     { $issue.Body = New-IssueBody }
            'a state block that is not JSON' { $issue.Body = "$(New-IssueBody)`n`n<!-- AGENT-STATE:BEGIN -->`n``````json`n{ not json`n```````n<!-- AGENT-STATE:END -->" }
            'an issue with no labels'        { $issue.Labels.Clear() }
        }

        $result = Invoke-Read -Read $Read

        $result.Ended | Should -BeNullOrEmpty
        switch ($Expected) {
            'false'     { $result.Value | Should -BeFalse }
            'unrefined' {
                $result.Value.lane | Should -Be 'backlog'
                & (Get-Module Orchestrator) { param($s) Test-Readiness -State $s } $result.Value | Should -BeFalse
            }
            'null'      { $result.Value | Should -BeNullOrEmpty }
            'none'      { @($result.Value).Count | Should -Be 0 }
        }
        Assert-JourneyClean
    }

    It 'a changed-files read that exits 0 with <Case> returns <Expected>' -ForEach @(
        @{ Case = 'no output';                              Lines = @();                            Expected = @() }
        @{ Case = 'a path, blank lines and an error line';  Lines = @('', '{"filename":"docs/greet.md","previous_filename":null}', '  '); Expected = @('docs/greet.md') }
        @{ Case = 'a moved file, under both names'; Lines = @('{"filename":"docs/a.md","previous_filename":"AGENTS.md"}'); Expected = @('docs/a.md', 'AGENTS.md') }
    ) {
        $result = InModuleScope Orchestrator -Parameters @{ Lines = $Lines } {
            param($Lines)
            Mock gh {
                $global:LASTEXITCODE = 0
                $Lines
                if ($Lines) { [System.Management.Automation.ErrorRecord]::new([Exception]::new('warning: slow'), 'gh', 'NotSpecified', $null) }
            }
            , @(Get-PRPath -PRNumber 34)
        }

        @($result) | Should -Be $Expected
    }

    It 'a changed-files read that reaches GitHub''s limit of 3,000 files ends on read_failed, never on a partial list' {
        $ended = InModuleScope Orchestrator {
            Mock gh { $global:LASTEXITCODE = 0; 1..3000 | ForEach-Object { "{`"filename`":`"docs/$_.md`"}" } }
            try { Get-PRPath -PRNumber 34 } catch { Get-StageOutcome -ErrorRecord $_ }
        }

        $ended.Outcome | Should -Be 'read_failed'
    }

    It 'a file that is not there at the ref is $null, read once; an answer without a 200 status is no file' {
        Add-ChangedFiles
        InModuleScope Orchestrator { Read-RepositoryFile -Path 'docs/none.md' -Ref 'main' } | Should -BeNullOrEmpty
        @($global:FakeGitHub.Sleeps) | Should -BeNullOrEmpty -Because 'a 404 is an answer, never asked again'
        Assert-JourneyClean

        $ended = InModuleScope Orchestrator {
            Mock gh { $global:LASTEXITCODE = 0; '* @owner' }
            try { Read-RepositoryFile -Path '.github/CODEOWNERS' -Ref 'main' } catch { Get-StageOutcome -ErrorRecord $_ }
        }
        $ended.Outcome | Should -Be 'read_failed'
    }

    It 'a patch read that exits 0 keeps blank and indented lines and drops the error line' {
        $result = InModuleScope Orchestrator {
            Mock gh {
                $global:LASTEXITCODE = 0
                'diff --git a/docs/greet.md b/docs/greet.md'
                ''
                [System.Management.Automation.ErrorRecord]::new([Exception]::new('warning: slow'), 'gh', 'NotSpecified', $null)
                '    indented  '
            }
            Read-PRPatch -PRNumber 34
        }

        $result | Should -BeExactly "diff --git a/docs/greet.md b/docs/greet.md`n`n    indented  "
    }

    It 'a dependency-summary read that exits 0 with <Case> is no summary — $null, nothing thrown' -ForEach @(
        @{ Case = 'no output'; Output = '' }
        @{ Case = 'null';      Output = 'null' }
    ) {
        $result = InModuleScope Orchestrator -Parameters @{ Output = $Output } {
            param($Output)
            Mock gh { $global:LASTEXITCODE = 0; $Output }
            try { [pscustomobject]@{ Value = (Get-IssueDependencySummary -IssueNumber 30); Ended = $null } }
            catch { [pscustomobject]@{ Value = $null; Ended = (Get-StageOutcome -ErrorRecord $_) } }
        }

        $result.Ended | Should -BeNullOrEmpty
        $result.Value | Should -BeNullOrEmpty
    }

    It 'an author read that exits 0 with <Case> throws read_failed' -ForEach @(
        @{ Case = 'no output';       Output = '' }
        @{ Case = 'output not JSON'; Output = '<html>Unicorn!</html>' }
    ) {
        $result = InModuleScope Orchestrator -Parameters @{ Output = $Output } {
            param($Output)
            Mock gh { $global:LASTEXITCODE = 0; $Output }
            try { Test-TrustedAuthor -IssueNumber 30; $null } catch { Get-StageOutcome -ErrorRecord $_ }
        }

        $result.Outcome | Should -Be 'read_failed'
        $result.Reason | Should -BeLike 'Could not read the author of issue #30*'
        if ($Output) { $result.Reason | Should -Match ([regex]::Escape($Output)) }
    }

    It 'an issue read that exits 0 with <Case> throws read_failed — never an empty issue' -ForEach @(
        @{ Case = 'no output';       Output = '' }
        @{ Case = 'output not JSON'; Output = '<html>Unicorn!</html>' }
        @{ Case = 'no title';        Output = '{"title":null,"body":"","state":"open","labels":[]}' }
        @{ Case = 'no state';        Output = '{"title":"Greet","body":"","state":"","labels":[]}' }
    ) {
        $result = InModuleScope Orchestrator -Parameters @{ Output = $Output } {
            param($Output)
            Mock gh { $global:LASTEXITCODE = 0; $Output }
            try { Read-Issue -IssueNumber 30; $null } catch { Get-StageOutcome -ErrorRecord $_ }
        }

        $result.Outcome | Should -Be 'read_failed'
        $result.Follows | Should -Be 'rethrow'
        $result.Reason | Should -BeLike 'Could not read issue #30*no title or state*'
    }

    It 'a closed issue reads as REST words it — state closed, so the open test is false' {
        Close-FakeIssue -Number 30

        $open = InModuleScope Orchestrator { Test-IssueOpen -State (Read-Issue -IssueNumber 30).state }

        $open | Should -BeFalse
        (Invoke-Read -Read 'start').Value.Closed | Should -BeTrue -Because 'the start rule reads the state through the same reader'
        Assert-JourneyClean
    }

    It 'the <Write> that fails once, then succeeds, is saved' -ForEach @(
        @{ Write = 'body write';       Match = 'PATCH repos/.*/issues/30 ' }
        @{ Write = 'required comment'; Match = 'POST repos/.*/issues/30/comments' }
        @{ Write = 'plain comment';    Match = 'POST repos/.*/issues/30/comments' }
    ) {
        Set-FakeGhFailure -Match $Match -Times 1

        $ended = InModuleScope Orchestrator -Parameters @{ Write = $Write } {
            param($Write)
            try {
                switch ($Write) {
                    'body write'       { Write-IssueBody -IssueNumber 30 -Body 'New body' -What 'test' }
                    'required comment' { Add-Comment -Number 30 -Required -Body '🤖⏸ Needs your decision' }
                    'plain comment'    { Add-Comment -Number 30 -Body '· noted' }
                }
                $null
            } catch { Get-StageOutcome -ErrorRecord $_ }
        }

        $ended | Should -BeNullOrEmpty
        if ($Write -eq 'body write') { (Get-FakeIssue 30).Body | Should -Be 'New body' }
        else { @(Get-FakeComments -Issue 30).Count | Should -Be 1 }
        @($global:FakeGitHub.Sleeps) | Should -Be @(10)
        Assert-JourneyClean
    }

    It 'the <Write> that fails every attempt <Ends>' -ForEach @(
        @{ Write = 'body write';       Match = 'PATCH repos/.*/issues/30 ';           Ends = 'throws write_failed'; Step = 'write the test of issue #30' }
        @{ Write = 'required comment'; Match = 'POST repos/.*/issues/30/comments';    Ends = 'throws write_failed'; Step = 'post a comment on #30' }
        @{ Write = 'plain comment';    Match = 'POST repos/.*/issues/30/comments';    Ends = 'is logged only';      Step = '' }
        @{ Write = 'label add';        Match = 'POST repos/.*/issues/30/labels';      Ends = 'throws write_failed'; Step = 'add the label agent:refining to #30' }
        @{ Write = 'label remove';     Match = 'DELETE repos/.*/issues/30/labels';    Ends = 'throws write_failed'; Step = 'remove the label agent:backlog from #30' }
    ) {
        Set-FakeGhFailure -Match $Match -Times 3 -Message 'gh: Bad Gateway (HTTP 502)'
        $before = (Get-FakeIssue 30).Body

        $ended = InModuleScope Orchestrator -Parameters @{ Write = $Write } {
            param($Write)
            try {
                switch ($Write) {
                    'body write'       { Write-IssueBody -IssueNumber 30 -Body 'New body' -What 'test' }
                    'required comment' { Add-Comment -Number 30 -Required -Body '🤖⏸ Needs your decision' }
                    'plain comment'    { Add-Comment -Number 30 -Body '· noted' }
                    'label add'        { Set-IssueLabel -Number 30 -Add 'agent:refining' }
                    'label remove'     { Set-IssueLabel -Number 30 -Remove 'agent:backlog' }
                }
                $null
            } catch { Get-StageOutcome -ErrorRecord $_ }
        }

        if ($Step) {
            $ended.Outcome | Should -Be 'write_failed'
            $ended.Follows | Should -Be 'rethrow'
            $ended.Reason | Should -BeLike "Could not $Step after 3 attempts:*"
            $ended.Reason | Should -Match ([regex]::Escape('gh: Bad Gateway (HTTP 502)'))
        } else {
            $ended | Should -BeNullOrEmpty
        }
        (Get-FakeIssue 30).Body | Should -Be $before
        Get-FakeComments -Issue 30 | Should -BeNullOrEmpty
        @($global:FakeGitHub.Sleeps) | Should -Be @(10, 30)
        Assert-JourneyClean
    }

    It 'a label removal answered 404 — the label already absent — is done, not retried' {
        $ended = InModuleScope Orchestrator {
            try { Set-IssueLabel -Number 30 -Remove 'human:decision'; $null } catch { Get-StageOutcome -ErrorRecord $_ }
        }

        $ended | Should -BeNullOrEmpty
        Get-FakeStateLabel 30 | Should -Be 'agent:backlog'
        $global:FakeGitHub.Sleeps | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'the hand-over to <Label> whose message fails every attempt throws write_failed, the label not moved to the owner' -ForEach @(
        @{ Label = 'human:decision' }
        @{ Label = 'human:approval' }
        @{ Label = 'agent:failed' }
    ) {
        Set-FakeGhFailure -Match 'POST repos/.*/issues/30/comments' -Times 3 -Message 'gh: Bad Gateway (HTTP 502)'
        $before = (Get-FakeIssue 30).Body

        $ended = InModuleScope Orchestrator -Parameters @{ Label = $Label } {
            param($Label)
            try { Submit-OwnerHandover -IssueNumber 30 -Label $Label -Body '🤖⏸ Your turn' -State (Get-IssueState -IssueNumber 30); $null }
            catch { Get-StageOutcome -ErrorRecord $_ }
        }

        $ended.Outcome | Should -Be 'write_failed'
        Get-FakeStateLabel 30 | Should -Be 'agent:backlog'
        (Get-FakeIssue 30).Body | Should -Be $before
        @($global:FakeGitHub.Calls | Where-Object { $_ -match '--method (POST|DELETE) \S+/issues/30/labels' }) | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'read_failed and write_failed both end the run as it is — <Outcome>' -ForEach @(
        @{ Outcome = 'read_failed' }
        @{ Outcome = 'write_failed' }
    ) {
        $ended = InModuleScope Orchestrator -Parameters @{ Outcome = $Outcome } {
            param($Outcome)
            Get-StageOutcome -Outcome $Outcome
        }

        $ended.Follows | Should -Be 'rethrow'
        $ended.Advice | Should -BeNullOrEmpty
    }
}
