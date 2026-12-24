#Requires -Version 7.0
<#
    Decision tables — whether an issue's build waits on open "blocked by" issues: the one
    blocked test (Test-IssueBlocked), the drain's branch for a resolved issue still at
    agent:backlog, or put back there by the drain's save (Get-DrainBranch), the blocked
    note and when a repeat start posts it again (Format-BlockedNote, Test-BlockedNoteDue).
    Pure decisions: no GitHub, no clock.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
    $script:module = Get-Module Orchestrator
}

Describe 'Decision: blocked or buildable' {
    It 'an issue with <Case> is <Expect>' -ForEach @(
        @{ Case = 'no open blocker';   Summary = [pscustomobject]@{ blocked_by = 0 };  Expect = $false }
        @{ Case = 'one open blocker';  Summary = [pscustomobject]@{ blocked_by = 1 };  Expect = $true }
        @{ Case = 'many open blockers'; Summary = [pscustomobject]@{ blocked_by = 4 }; Expect = $true }
        @{ Case = 'no dependency summary'; Summary = $null;                           Expect = $false }
        @{ Case = 'a summary without the field'; Summary = [pscustomobject]@{ };      Expect = $false }
    ) {
        & $script:module { param($s) Test-IssueBlocked -Summary $s } $Summary | Should -Be $Expect
    }
}

Describe 'Decision: the drain after a run' {
    It 'an issue at <Labels> (blocked: <Blocked>, restarted: <Restarted>) is <Expect>' -ForEach @(
        @{ Labels = @('agent:backlog'); Blocked = $true;  Restarted = $false; Expect = 'blocked' }
        @{ Labels = @('agent:backlog'); Blocked = $false; Restarted = $false; Expect = 'no-progress' }
        @{ Labels = @('agent:paused');  Blocked = $false; Restarted = $false; Expect = 'paused' }
        @{ Labels = @('agent:shipped'); Blocked = $false; Restarted = $false; Expect = 'drain' }
        # The drain's save put it back at agent:backlog (#665): that is progress, not a loop.
        @{ Labels = @('agent:backlog'); Blocked = $false; Restarted = $true;  Expect = 'drain' }
    ) {
        & $script:module { param($l, $b, $r) Get-DrainBranch -Labels $l -Blocked $b -Restarted $r } $Labels $Blocked $Restarted | Should -Be $Expect
    }
}

Describe 'Decision: the blocked note' {
    BeforeAll {
        $script:blockers = @([pscustomobject]@{ Number = 30; Title = 'Build the fake' }, [pscustomobject]@{ Number = 31; Title = 'Name the map' })
        $script:note = & $script:module { param($b) Format-BlockedNote -Blockers $b } $script:blockers
    }

    It 'leads with the signal, lists each blocker and says when the build starts' {
        $script:note | Should -BeLike '🤖⏸ Build waits on open blockers*'
        $script:note | Should -Match '(?m)^- #30 — Build the fake$'
        $script:note | Should -Match '(?m)^- #31 — Name the map$'
        $script:note | Should -Match 'starts on its own when the last one closes'
    }

    It 'is due when <Case>' -ForEach @(
        @{ Case = 'no note was posted';          Comments = @();                      Open = @(30, 31); Expect = $true }
        @{ Case = 'the newest note names the same set'; Comments = @('PLACEHOLDER');   Open = @(31, 30); Expect = $false }
        @{ Case = 'the newest note names another set';  Comments = @('PLACEHOLDER');   Open = @(30);     Expect = $true }
        @{ Case = 'only other signals were posted';     Comments = @('🤖✅ Ready');    Open = @(30);     Expect = $true }
    ) {
        $comments = @($Comments | ForEach-Object { if ($_ -eq 'PLACEHOLDER') { $script:note } else { $_ } })
        $open = @($Open | ForEach-Object { [pscustomobject]@{ Number = $_; Title = "t$_" } })
        & $script:module { param($c, $b) Test-BlockedNoteDue -SignalComments $c -Blockers $b } $comments $open | Should -Be $Expect
    }
}
