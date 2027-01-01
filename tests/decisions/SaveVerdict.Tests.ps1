#Requires -Version 7.0
<#
    Decision tables — a build that outlasted its sign-in (#665, #703): whether the
    drain asks GitHub about the first sign-in (Test-SaveProbeDue) and whether it saves the
    work, merges the approved pull request or restarts the issue (Get-SaveVerdict, on the
    review's approval record: New-ApprovalRecordState, Get-ApprovalRemoval,
    Test-ApprovalRecorded, Get-ApprovalNeedsOwner, Get-ApprovalFollowUps), what follows a save (Get-SaveRestart, the recovery pass's counter
    and MaxReconcile), the save's two comments (Format-SaveComment, Format-SaveGiveUpComment)
    and those of a build with nothing to save (Format-OutlastedMergeComment,
    Format-OutlastedRestartComment, Format-OutlastedGiveUpComment), how ship's wait for the
    required checks takes a failed read (Get-ShipCheckVerdict on the fake gh),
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

    It 'at agent:reviewing: <Case> → <Expect>' -ForEach @(
        @{ Case = 'the approved commit is the newest';              Expect = 'merge' }
        @{ Case = 'another commit was approved';                    Sha = 'b' * 40; Expect = 'restart' }
        @{ Case = 'the approval names another pull request';        PR = 61; Expect = 'restart' }
        @{ Case = 'no approval is recorded';                        State = @{}; Expect = 'restart' }
        @{ Case = 'only the extra round is recorded';               State = @{ review_extra_round = @{ pr = 60; at = '2026-11-01T10:10:00Z'; attempt_count = 1; attempts = 1 } }; Expect = 'restart' }
        @{ Case = 'the carrier cannot be read';                     State = $null; Expect = 'restart' }
        @{ Case = 'the pull request is no longer open';             PR = 0; Expect = 'none' }
        @{ Case = 'GitHub still accepts the first sign-in';         Refused = $false; Expect = 'none' }
        @{ Case = 'the build succeeded';                            Outcome = 'success'; Expect = 'none' }
        @{ Case = 'the build was cancelled, its commit approved';   Outcome = 'cancelled'; Expect = 'merge' }
    ) {
        $row = @{ Outcome = 'failure'; Refused = $true; PR = 60; Sha = 'a' * 40; State = @{ review_approval = @{ pr = 60; sha = 'a' * 40; at = '2026-11-01T10:10:00Z' } } }
        foreach ($k in @($row.Keys)) { if ($____Pester.CurrentTest.Data.ContainsKey($k)) { $row[$k] = $____Pester.CurrentTest.Data[$k] } }
        & $script:module {
            param($r)
            $state = if ($null -ne $r.State) { $r.State | ConvertTo-Json -Depth 4 | ConvertFrom-Json } else { $null }
            Get-SaveVerdict -BuildOutcome $r.Outcome -Labels @('agent:reviewing') -FirstSignInRefused $r.Refused -UnsavedWork $true `
                -PRNumber $r.PR -HeadSha $r.Sha -State $state
        } $row | Should -Be $Expect
    }

    It 'asks GitHub about the first sign-in only after a build that did not succeed, at agent:implementing or agent:reviewing: <Outcome> at <Label> → <Expect>' -ForEach @(
        @{ Outcome = 'failure'; Label = 'agent:implementing'; Expect = $true }
        @{ Outcome = 'success'; Label = 'agent:implementing'; Expect = $false }
        @{ Outcome = 'failure'; Label = 'agent:reviewing';    Expect = $true }
        @{ Outcome = 'success'; Label = 'agent:reviewing';    Expect = $false }
        @{ Outcome = 'failure'; Label = 'human:approval';     Expect = $false }
        @{ Outcome = 'failure'; Label = '';                   Expect = $false }
    ) {
        & $script:module { param($o, $l) Test-SaveProbeDue -BuildOutcome $o -Labels @($l | Where-Object { $_ }) } $Outcome $Label | Should -Be $Expect
    }
}

Describe 'Decision: the approval record' {
    It 'records the pull request and the commit in a copy, and removes it again' {
        & $script:module {
            $state    = [pscustomobject]@{ issue_number = 50 }
            $approved = New-ApprovalRecordState -State $state -PRNumber 60 -Sha ('a' * 40) -Now ([datetime]::new(2026, 11, 1, 10, 0, 0, [DateTimeKind]::Utc))
            $state.PSObject.Properties['review_approval'] | Should -BeNullOrEmpty -Because 'the carrier given is not changed'
            $approved.review_approval | ConvertTo-Json -Compress | Should -Be "{`"pr`":60,`"sha`":`"$('a' * 40)`",`"at`":`"2026-11-01T10:00:00.0000000Z`",`"needs_owner`":[],`"follow_ups`":[]}"
            $removed = Get-ApprovalRemoval -State $approved
            $removed.PSObject.Properties.Name | Should -Be 'issue_number'
            $approved.review_approval | Should -Not -BeNullOrEmpty
        }
    }

    It 'the needs_owner entries and follow-ups of <Case>: <Expect>' -ForEach @(
        @{ Case = 'the record they were saved in';     PR = 60; Expect = @('Old orders are dropped.') }
        @{ Case = 'a record moved to another commit';  PR = 60; Moved = $true; Expect = @('Old orders are dropped.') }
        @{ Case = 'another pull request''s record';    PR = 61; Expect = @() }
        @{ Case = 'a removed record';                  PR = 60; Removed = $true; Expect = @() }
        @{ Case = 'a record without the field';        PR = 60; State = [pscustomobject]@{ review_approval = [pscustomobject]@{ pr = 60; sha = 'a' * 40 } }; Expect = @() }
        @{ Case = 'no carrier';                        PR = 60; State = $null; Expect = @() }
    ) {
        $entries = & $script:module { param($r)
            $record = @{ PRNumber = 60; Now = [datetime]::UtcNow }
            $state  = if ($r.ContainsKey('State')) { $r.State } else {
                New-ApprovalRecordState @record -State ([pscustomobject]@{ issue_number = 50 }) -Sha ('a' * 40) `
                    -NeedsOwner @(@{ kind = 'stored data is deleted or can no longer be read'; description = 'Old orders are dropped.' }) `
                    -FollowUps @(@{ title = ' Old orders are dropped. '; why = 'Say so.'; waits_on_owner = $true }) |
                    ConvertTo-Json -Depth 6 | ConvertFrom-Json
            }
            if ($r.Moved)   { $state = New-ApprovalRecordState @record -State $state -Sha ('b' * 40) -NeedsOwner @(Get-ApprovalNeedsOwner -State $state -PRNumber 60) -FollowUps @(Get-ApprovalFollowUps -State $state -PRNumber 60) }
            if ($r.Removed) { $state = Get-ApprovalRemoval -State $state }
            @{ Owner = @(Get-ApprovalNeedsOwner -State $state -PRNumber $r.PR); FollowUps = @(Get-ApprovalFollowUps -State $state -PRNumber $r.PR) }
        } $____Pester.CurrentTest.Data
        @($entries.Owner | ForEach-Object { $_.description }) | Should -Be $Expect
        @($entries.FollowUps | ForEach-Object { $_.title }) | Should -Be $Expect
        @($entries.FollowUps | Where-Object { -not $_.waits_on_owner -or $_.why -ne 'Say so.' }) | Should -BeNullOrEmpty
    }

    It 'has nothing to remove from <Case>' -ForEach @(
        @{ Case = 'a carrier without a record'; State = [pscustomobject]@{ issue_number = 50 } }
        @{ Case = 'no carrier'; State = $null }
    ) {
        & $script:module { param($s) Get-ApprovalRemoval -State $s } $State | Should -BeNullOrEmpty
    }

    It 'a record without a commit never matches a head that could not be read' {
        & $script:module { Test-ApprovalRecorded -State ([pscustomobject]@{ review_approval = [pscustomobject]@{ pr = 60; sha = '' } }) -PRNumber 60 -Sha '' } | Should -BeFalse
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

Describe 'Decision: the comments of a build with nothing to save' {
    It 'the <Case> is a 🤖 signal, never 🤖❌, and says <Says>' -ForEach @(
        @{ Case = 'merge';   Says = 'approved pull request #60 \(commit abc1234\)'; Make = { Format-OutlastedMergeComment -PRNumber 60 -Sha 'abc1234' } }
        @{ Case = 'restart'; Says = 'had not approved the newest commit[\s\S]*restart 1 of 2'; Make = { Format-OutlastedRestartComment -Count 1 -MaxReconcile 2 } }
    ) {
        $body = & $script:module $Make
        $body | Should -BeLike '🤖 Build outlasted its sign-in*'
        $body | Should -Not -BeLike '*🤖❌*'
        $body | Should -Match 'one-hour GitHub sign-in'
        $body | Should -Match $Says
    }

    It 'the give-up is 🤖❌ and names the cap' {
        $body = & $script:module { Format-OutlastedGiveUpComment -MaxReconcile 2 }
        $body | Should -BeLike '🤖❌ Build outlasted its sign-in again — needs you*'
        $body | Should -Match 'restarted 2 time\(s\)'
    }
}

Describe 'Decision: a restart with nothing saved' {
    BeforeEach { $script:repo = Start-Journey -Name "Decision: $($____Pester.CurrentTest.Name)" -NoRepo }
    AfterEach { Stop-Journey $script:repo }

    It 'hands the issue to the owner past MaxReconcile, with one message' {
        $max = Get-OrchestratorSetting -Name MaxReconcile
        Add-FakeIssue -Number 50 -Title 'Save the long build' -Labels @('agent:reviewing') `
            -Body (New-PlannedIssueBody -Number 50 -State @{ reconcile_count = $max; reconciled_from = 'agent:implementing' })

        & $script:module { Invoke-SaveRestart -IssueNumber 50 } | Should -BeFalse

        Get-FakeStateLabel 50 | Should -Be 'agent:failed'
        @(Get-FakeCommentHeadings 50) | Should -Be @('🤖❌ Build outlasted its sign-in again — needs you')
        Assert-FakeGitHubClean
    }
}

Describe 'Decision: a failed read during ship''s wait for the required checks' {
    BeforeEach {
        $script:repo = Start-Journey -Name "Decision: $($____Pester.CurrentTest.Name)" -NoRepo -ChecksTimeoutSeconds 5
        $env:GH_TOKEN = 'first-token'
    }
    AfterEach { Stop-Journey $script:repo }

    It 'a server error on <Case> is asked again, and the wait ends green' -ForEach @(
        @{ Case = 'the runs of the commit'; Match = 'actions/runs\?head_sha=' }
        @{ Case = 'the jobs of a run';      Match = 'actions/runs/\d+/jobs' }
    ) {
        Set-FakeGhFailure -Match $Match -Message 'gh: Bad Gateway (HTTP 502)'
        (& $script:module { Get-ShipCheckVerdict -PRNumber 60 -Sha ('a' * 40) }).State | Should -Be 'green'
        @($global:FakeGitHub.Calls | Where-Object { $_ -match 'head_sha=' }).Count | Should -Be 2
        Assert-FakeGitHubClean
    }

    It 'a refused sign-in ends the wait at once on read_failed' {
        $global:FakeGitHub.RefuseTokens.Add('first-token')
        & $script:module {
            try { $null = Get-ShipCheckVerdict -PRNumber 60 -Sha ('a' * 40); 'no error' } catch { (Get-StageOutcome -ErrorRecord $_).Outcome }
        } | Should -Be 'read_failed'
        @($global:FakeGitHub.Calls | Where-Object { $_ -match 'head_sha=' }).Count | Should -Be 1
        $global:FakeGitHub.Sleeps | Should -BeNullOrEmpty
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
