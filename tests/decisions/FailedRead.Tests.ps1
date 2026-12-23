#Requires -Version 7.0
<#
    Decision table — a GitHub read that fails is never taken for an answer (#635). The
    author read (Test-TrustedAuthor), the one issue-body reader (Read-IssueBody), the
    carrier read on top of it (Get-IssueState) and the label read (Get-IssueLabel) each go
    through Invoke-GhRead: Invoke-GhRetry's attempts and back-off, then read_failed when the
    last attempt still exits non-zero — the step in plain words, the attempts made and
    gh's last output verbatim. A read that succeeds decides as before: an untrusted author
    is $false, a body with no AGENT-STATE block the default (unrefined) carrier, a block
    that is not JSON $null, an issue with no labels @().

    Each row runs the read in the module's scope on the one fake gh, its failures scripted
    with Set-FakeGhFailure; the back-off is recorded in Sleeps, never waited.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')

    # The command line of each read, as the fake gh records it, for Set-FakeGhFailure.
    $script:ReadMatch = @{
        author = 'issues/30 --jq .*association'
        body   = 'issue view 30 .*--json body'
        state  = 'issue view 30 .*--json body'
        labels = 'issues/30/labels'
    }

    # Runs read -Read on issue 30 in the module's scope: what it returned, or the error it raised.
    function Invoke-Read {
        param([Parameter(Mandatory)][string]$Read)
        return InModuleScope Orchestrator -Parameters @{ Read = $Read } {
            param($Read)
            try {
                $value = switch ($Read) {
                    'author' { Test-TrustedAuthor -IssueNumber 30 }
                    'body'   { Read-IssueBody -IssueNumber 30 -What 'test' }
                    'state'  { Get-IssueState -IssueNumber 30 }
                    'labels' { , @(Get-IssueLabel -IssueNumber 30) }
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
        @{ Read = 'body' }
        @{ Read = 'state' }
        @{ Read = 'labels' }
    ) {
        Set-FakeGhFailure -Match $script:ReadMatch[$Read] -Times 1

        $result = Invoke-Read -Read $Read

        $result.Ended | Should -BeNullOrEmpty
        switch ($Read) {
            'author' { $result.Value | Should -BeTrue }
            'body'   { $result.Value | Should -Match 'AGENT-STATE:BEGIN' }
            'state'  { $result.Value.readiness.planned.done | Should -BeTrue }
            'labels' { @($result.Value) | Should -Be @('agent:backlog') }
        }
        @($global:FakeGitHub.Sleeps) | Should -Be @(10)
        Assert-JourneyClean
    }

    It 'the <Read> read that fails every attempt throws read_failed, naming "<Step>" with gh''s words verbatim' -ForEach @(
        @{ Read = 'author'; Step = 'read the author of issue #30' }
        @{ Read = 'body';   Step = 'read the body of issue #30' }
        @{ Read = 'state';  Step = 'read the body of issue #30' }
        @{ Read = 'labels'; Step = 'read the labels of issue #30' }
    ) {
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
}
