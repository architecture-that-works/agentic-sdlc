#Requires -Version 7.0
<#
    Decision tables — the save of a build that outlasted its sign-in (#665): whether the
    drain asks GitHub about the first sign-in (Test-SaveProbeDue) and whether it saves
    (Get-SaveVerdict), what follows a save (Get-SaveRestart, the recovery pass's counter
    and MaxReconcile), the two comments (Format-SaveComment, Format-SaveGiveUpComment),
    how GitHub's answer to the first token is read (Get-HttpStatus, Get-SignInProbeVerdict,
    and the probe Test-SignInRefused on the fake gh), and how the run's unpushed work is
    found in git (Format-BranchSwitchStashMessage, Select-BranchSwitchStash,
    Select-IssueBranch, Test-UnsavedWork) and pushed with the second token
    (Get-GitCredentialConfig). One row per input; pure decisions run in the module's scope.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
    $script:module = Get-Module Orchestrator
}

Describe 'Decision: whether the drain saves the build' {
    It '<Outcome> at <Label>, first sign-in refused: <Refused>, unsaved work: <Unsaved> → <Expect>' -ForEach @(
        @{ Outcome = 'failure';   Label = 'agent:implementing'; Refused = $true;  Unsaved = $true;  Expect = 'save' }
        @{ Outcome = 'cancelled'; Label = 'agent:implementing'; Refused = $true;  Unsaved = $true;  Expect = 'save' }
        @{ Outcome = 'skipped';   Label = 'agent:implementing'; Refused = $true;  Unsaved = $true;  Expect = 'save' }
        @{ Outcome = 'success';   Label = 'agent:implementing'; Refused = $true;  Unsaved = $true;  Expect = 'none' }
        @{ Outcome = 'failure';   Label = 'agent:failed';       Refused = $true;  Unsaved = $true;  Expect = 'none' }
        @{ Outcome = 'failure';   Label = 'agent:backlog';      Refused = $true;  Unsaved = $true;  Expect = 'none' }
        @{ Outcome = 'failure';   Label = 'agent:paused';       Refused = $true;  Unsaved = $true;  Expect = 'none' }
        @{ Outcome = 'failure';   Label = 'agent:implementing'; Refused = $false; Unsaved = $true;  Expect = 'none' }
        @{ Outcome = 'failure';   Label = 'agent:implementing'; Refused = $true;  Unsaved = $false; Expect = 'none' }
        @{ Outcome = 'failure';   Label = 'agent:implementing'; Refused = $false; Unsaved = $false; Expect = 'none' }
    ) {
        & $script:module { param($o, $l, $r, $u) Get-SaveVerdict -BuildOutcome $o -Labels @($l) -FirstSignInRefused $r -UnsavedWork $u } $Outcome $Label $Refused $Unsaved |
            Should -Be $Expect
    }

    It 'asks GitHub about the first sign-in only after a build that did not succeed, at agent:implementing: <Outcome> at <Label> → <Expect>' -ForEach @(
        @{ Outcome = 'failure'; Label = 'agent:implementing'; Expect = $true }
        @{ Outcome = 'success'; Label = 'agent:implementing'; Expect = $false }
        @{ Outcome = 'failure'; Label = 'human:approval';     Expect = $false }
        @{ Outcome = 'failure'; Label = '';                   Expect = $false }
    ) {
        & $script:module { param($o, $l) Test-SaveProbeDue -BuildOutcome $o -Labels @($l | Where-Object { $_ }) } $Outcome $Label | Should -Be $Expect
    }
}

Describe 'Decision: what follows a save' {
    It '<Case> → restart <Count>, <Kind>' -ForEach @(
        @{ Case = 'a carrier never reconciled';                 State = @{};                                                         Count = 1; Kind = 're-enter' }
        @{ Case = 'one save at agent:implementing before';      State = @{ reconcile_count = 1; reconciled_from = 'agent:implementing' }; Count = 2; Kind = 're-enter' }
        @{ Case = 'the cap reached at agent:implementing';      State = @{ reconcile_count = 2; reconciled_from = 'agent:implementing' }; Count = 3; Kind = 'give-up' }
        @{ Case = 'a count kept at another label';              State = @{ reconcile_count = 2; reconciled_from = 'agent:backlog' };      Count = 1; Kind = 're-enter' }
    ) {
        $plan = & $script:module { param($s) Get-SaveRestart -State ([pscustomobject]$s) -MaxReconcile 2 } $State
        $plan.Count | Should -Be $Count
        $plan.Kind | Should -Be $Kind
    }

    It 'gives up once the count reaches the recovery pass''s own cap, MaxReconcile' {
        $Max   = Get-OrchestratorSetting -Name MaxReconcile
        $state = [pscustomobject]@{ reconcile_count = $Max; reconciled_from = 'agent:implementing' }
        (& $script:module { param($s, $m) Get-SaveRestart -State $s -MaxReconcile $m } $state $Max).Kind | Should -Be 'give-up'
    }
}

Describe 'Decision: the save''s comments' {
    It 'the save is a 🤖 signal, never 🤖❌, naming the branch, the commit and the restart' {
        $body = & $script:module { Format-SaveComment -Branch 'feature/50-save-long-build' -Commit 'abc1234' -Count 1 -MaxReconcile 2 }
        $body | Should -BeLike '🤖 Build outlasted its sign-in*'
        $body | Should -Not -BeLike '*🤖❌*'
        $body | Should -Match 'one-hour GitHub sign-in'
        $body.Contains('`feature/50-save-long-build`') | Should -BeTrue
        $body.Contains('`abc1234`') | Should -BeTrue
        $body | Should -Match 'goes on from there \(restart 1 of 2\)'
    }

    It 'the give-up is 🤖❌, naming the cap, the branch and the commit' {
        $body = & $script:module { Format-SaveGiveUpComment -Branch 'feature/50-save-long-build' -Commit 'abc1234' -MaxReconcile 2 }
        $body | Should -BeLike '🤖❌ Build outlasted its sign-in again — needs you*'
        $body | Should -Match 'restarted 2 time\(s\)'
        $body.Contains('`feature/50-save-long-build`') | Should -BeTrue
        $body.Contains('`abc1234`') | Should -BeTrue
    }
}

Describe 'Decision: GitHub''s answer to the first sign-in' {
    It 'the status of <Case> is <Status>' -ForEach @(
        @{ Case = 'a refused token';         Output = "HTTP/2.0 401 Unauthorized`nContent-Type: application/json`n`n{`"message`":`"Bad credentials`"}`ngh: Bad credentials (HTTP 401)"; Status = 401 }
        @{ Case = 'an accepted token';       Output = "HTTP/2.0 200 OK`nContent-Type: application/json`n`n{}"; Status = 200 }
        @{ Case = 'HTTP/1.1';                Output = "HTTP/1.1 503 Service Unavailable`n`n"; Status = 503 }
        @{ Case = 'a call that never reached GitHub'; Output = 'error connecting to api.github.com'; Status = 0 }
        @{ Case = 'error text naming 401 without a status line'; Output = 'gh: Bad credentials (HTTP 401)'; Status = 0 }
        @{ Case = 'no output';               Output = '';                                   Status = 0 }
    ) {
        & $script:module { param($o) Get-HttpStatus -Output $o } $Output | Should -Be $Status
    }

    It 'a status of <Status> is <Expect>' -ForEach @(
        @{ Status = 401; Expect = 'refused' }
        @{ Status = 200; Expect = 'accepted' }
        @{ Status = 403; Expect = 'accepted' }
        @{ Status = 404; Expect = 'accepted' }
        @{ Status = 502; Expect = 'unknown' }
        @{ Status = 0;   Expect = 'unknown' }
    ) {
        & $script:module { param($s) Get-SignInProbeVerdict -Status $s } $Status | Should -Be $Expect
    }
}

Describe 'Decision: the probe of the first sign-in' {
    BeforeEach { $script:repo = Start-Journey -Name "Decision: $($____Pester.CurrentTest.Name)" -NoRepo }
    AfterEach { Stop-Journey $script:repo }

    It '<Case> → refused: <Expect>, in <Calls> call(s)' -ForEach @(
        @{ Case = 'a token GitHub refuses, asked once'; Refuse = $true; Failures = 0; Expect = $true; Calls = 1 }
        @{ Case = 'a token GitHub accepts';             Refuse = $false; Failures = 0; Expect = $false; Calls = 1 }
        @{ Case = 'a server error, then a refusal';     Refuse = $true; Failures = 1; Expect = $true; Calls = 2 }
        @{ Case = 'no answer on every attempt';         Refuse = $false; Failures = 3; Expect = $false; Calls = 3 }
    ) {
        if ($Refuse) { $global:FakeGitHub.RefuseTokens.Add('first-token') }
        if ($Failures) { Set-FakeGhFailure -Match '--include' -Times $Failures -Message 'HTTP/2.0 502 Bad Gateway' }
        $env:GH_TOKEN = 'second-token'

        & $script:module { Test-SignInRefused -Token 'first-token' } | Should -Be $Expect

        @($global:FakeGitHub.Calls | Where-Object { $_ -match '--include' }).Count | Should -Be $Calls
        $env:GH_TOKEN | Should -Be 'second-token' -Because 'the probe puts GH_TOKEN back'
        Assert-FakeGitHubClean
    }

    It 'an empty token is never refused, and asks nothing' {
        & $script:module { Test-SignInRefused -Token '' } | Should -BeFalse
        $global:FakeGitHub.Calls | Should -BeNullOrEmpty
    }
}

Describe 'Decision: the work a run left unpushed' {
    It 'the branch-switch stash message names issue <Issue>' -ForEach @(@{ Issue = 50 }, @{ Issue = 665 }) {
        & $script:module { param($n) Format-BranchSwitchStashMessage -IssueNumber $n } $Issue | Should -Be "auto: pre-branch-switch from issue #$Issue orchestrator"
    }

    It 'the stash of issue 50 among <Case> is "<Expect>"' -ForEach @(
        @{ Case = 'its own stash';  Lines = @("stash@{0}`tOn feature/50-save: auto: pre-branch-switch from issue #50 orchestrator"); Expect = 'stash@{0}' }
        @{ Case = 'another issue''s stash above it'; Lines = @("stash@{0}`tOn feature/51-x: auto: pre-branch-switch from issue #51 orchestrator", "stash@{1}`tOn feature/50-save: auto: pre-branch-switch from issue #50 orchestrator"); Expect = 'stash@{1}' }
        @{ Case = 'issue 500''s stash only';   Lines = @("stash@{0}`tOn feature/500-x: auto: pre-branch-switch from issue #500 orchestrator"); Expect = '' }
        @{ Case = 'a retry''s leftover stash'; Lines = @("stash@{0}`tOn feature/50-save: auto-stash before retry of issue #50"); Expect = '' }
        @{ Case = 'no stash';                  Lines = @(); Expect = '' }
    ) {
        & $script:module { param($l) Select-BranchSwitchStash -Lines $l -IssueNumber 50 } $Lines | Should -Be $Expect
    }

    It 'the branch of issue 50 among <Case> is "<Expect>"' -ForEach @(
        @{ Case = 'its own and another';  Branches = @('feature/49-other', 'feature/50-save-long-build'); Expect = 'feature/50-save-long-build' }
        @{ Case = 'issue 500''s only';    Branches = @('feature/500-save');                               Expect = '' }
        @{ Case = 'no feature branch';    Branches = @();                                                 Expect = '' }
    ) {
        & $script:module { param($b) Select-IssueBranch -Branches $b -IssueNumber 50 } $Branches | Should -Be $Expect
    }

    It 'a stash "<Stash>" and <Ahead> commit(s) ahead is unsaved work: <Expect>' -ForEach @(
        @{ Stash = 'stash@{0}'; Ahead = 0; Expect = $true }
        @{ Stash = '';          Ahead = 2; Expect = $true }
        @{ Stash = 'stash@{0}'; Ahead = 1; Expect = $true }
        @{ Stash = '';          Ahead = 0; Expect = $false }
    ) {
        & $script:module { param($s, $a) Test-UnsavedWork -Stash $s -Ahead $a } $Stash $Ahead | Should -Be $Expect
    }
}

Describe 'Decision: the push with the second sign-in' {
    It 'empties the stored header first, then sends the new token for <Server>' -ForEach @(
        @{ Server = 'https://github.com';  Key = 'http.https://github.com/.extraheader' }
        @{ Server = 'https://ghe.example/'; Key = 'http.https://ghe.example/.extraheader' }
    ) {
        $entries = @(& $script:module { param($s) Get-GitCredentialConfig -Token 'second-token' -ServerUrl $s } $Server)
        $entries.Count | Should -Be 2
        $entries[0].Key | Should -Be $Key
        $entries[0].Value | Should -Be ''
        $entries[1].Key | Should -Be $Key
        $basic = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('x-access-token:second-token'))
        $entries[1].Value | Should -Be "AUTHORIZATION: basic $basic"
    }
}
