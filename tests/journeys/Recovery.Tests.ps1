#Requires -Version 7.0
<#
    Recovery journeys — how the workflow gets a stalled, paused, failed or split issue moving again.
    They enter through what the workflow calls: Invoke-Reconciliation (the hourly check, which also resumes due pauses),
    Complete-ImplementRun and Invoke-Orchestration. Time passes through the fakes, and every limit is read from the orchestrator's settings.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'Journey.ps1')

    function Get-HumanHeldStates {
        return & (Get-Module Orchestrator) { @($StateLabels.Keys | Where-Object { $StateLabels[$_].Holder -eq 'human' }) }
    }

    # The orchestrator asks the engine nothing about why the stage stopped, so -LastCall is the last engine call.
    function Assert-Paused {
        param([int]$Number, [string]$LastCall)
        Get-FakeStateLabel $Number | Should -Be 'agent:paused' -Because (Get-JourneyStory $Number)
        @(Get-FakeCommentHeadings $Number)[-1] | Should -BeLike '🤖⏳ Paused — the Claude usage limit is reached. Work resumes after *'
        (Get-CarrierState $Number).paused_until | Should -Not -BeNullOrEmpty
        @(Get-FakeCommentHeadings $Number | Where-Object { $_ -like '🤖🔁*' -or $_ -like '🤖❌*' }) | Should -BeNullOrEmpty -Because 'a pause is not a failure'
        if ($LastCall) { @(Get-FakeEngineCalls)[-1].Task | Should -Be $LastCall }
    }

    function New-WaitingIssueBody {
        param([int]$Number, [hashtable]$State = @{})
        $open = @(
            [ordered]@{ id = 1; text = 'Greet by first name or full name?'; raised_by = 'refine'
                decision = 'First name — because it reads friendlier'; alternatives = @('Full name — formal') }
            [ordered]@{ id = 2; text = 'What does a visitor without a name see?'; raised_by = 'refine'
                decision = 'The greeting of today — nothing changes for them'; alternatives = @('An error — strict') }
        )
        return New-PlannedIssueBody -Number $Number -Unplanned -State (@{ open_questions = $open } + $State)
    }
}

Describe 'Recovery journey' {
    BeforeEach { $script:repo = Start-Journey -Name "Recovery: $($____Pester.CurrentTest.Name)" }
    AfterEach { Stop-Journey $script:repo }

    It 're-enters an issue nobody is working on after the stuck time, and hands it to the owner after the allowed re-entries' {
        $stuckAfter = Get-OrchestratorSetting -Name StuckAfterMinutes
        $cap        = Get-OrchestratorSetting -Name MaxReconcile
        Add-FakeIssue -Number 40 -Title 'Name the hourly check' -Body (New-PlannedIssueBody -Number 40) -Labels @('agent:implementing')

        # Inside the stuck time a run may still be on it.
        $null = Invoke-Reconciliation
        Get-FakeStateLabel 40 | Should -Be 'agent:implementing'
        Get-FakeComments 40 | Should -BeNullOrEmpty

        # A planned issue goes back to agent:backlog, whose label event starts implement.
        Set-FakeIssueIdle -Number 40 -Minutes ($stuckAfter + 1)
        $null = Invoke-Reconciliation
        Get-FakeStateLabel 40 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 40)
        @(Get-FakeCommentHeadings 40)[-1] | Should -BeLike '· restarting from implement (no activity for * min at agent:implementing)'
        Get-FakeDispatches | Should -BeNullOrEmpty

        # agent:backlog is already the go signal, so the hourly check dispatches the implement job.
        foreach ($pass in 1..$cap) {
            Set-FakeIssueIdle -Number 40 -Minutes ($stuckAfter + 1)
            $null = Invoke-Reconciliation
            Get-FakeStateLabel 40 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 40)
            @(Get-FakeCommentHeadings 40)[-1] | Should -BeLike '· re-dispatching implement (no activity for * min at agent:backlog)'
            $dispatches = @(Get-FakeDispatches)
            $dispatches.Count | Should -Be $pass
            $dispatches[-1].Stage | Should -Be 'implement'
            $dispatches[-1].Issue | Should -Be 40
        }

        Set-FakeIssueIdle -Number 40 -Minutes ($stuckAfter + 1)
        $null = Invoke-Reconciliation
        Get-FakeStateLabel 40 | Should -Be 'agent:failed' -Because (Get-JourneyStory 40)
        @(Get-FakeCommentHeadings 40)[-1] | Should -BeLike '🤖❌ Stuck at **agent:backlog** and re-entry is not working — needs you'
        (Get-FakeComments 40)[-1].Body | Should -Match "restarted it $cap time\(s\)"
        @(Get-FakeDispatches).Count | Should -Be $cap

        $comments = @(Get-FakeComments 40).Count
        Set-FakeIssueIdle -Number 40 -Minutes ($stuckAfter * 10)
        $null = Invoke-Reconciliation
        Get-FakeStateLabel 40 | Should -Be 'agent:failed'
        @(Get-FakeComments 40).Count | Should -Be $comments
        Get-FakeEngineCalls | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    Context 'with no schedule event' {
        BeforeEach {
            $script:stuckAfter = Get-OrchestratorSetting -Name StuckAfterMinutes
            Add-FakeIssue -Number 40 -Title 'Name the hourly check' -Body (New-PlannedIssueBody -Number 40) -Labels @('agent:implementing') -IdleMinutes ($stuckAfter + 1)
        }

        It 're-enters an issue nothing works on at the end of the next drain' {
            Add-FakeIssue -Number 41 -Title 'Name the fakes' -Body (New-PlannedIssueBody -Number 41) -Labels @('human:approval')

            Complete-ImplementRun -ResolvedIssue 41

            Get-FakeStateLabel 40 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 40)
            @(Get-FakeCommentHeadings 40)[-1] | Should -BeLike '· restarting from implement (no activity for * min at agent:implementing)'
            Get-FakeDispatches | Should -BeNullOrEmpty
            @(Get-FakeRuns | ForEach-Object Name) | Should -Be @('implement #40 Name the hourly check')
            Get-FakeStateLabel 41 | Should -Be 'human:approval'
            Assert-JourneyClean
        }

        It 're-enters an issue nothing works on at the end of a closed pull request''s run' {
            $acted = @(Invoke-Reconciliation -AfterRun)

            "$($acted.Number) $($acted.Action)" | Should -Be '40 re-entered:implement'
            Get-FakeStateLabel 40 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 40)
            Assert-JourneyClean
        }

        It 'leaves the issue to a run that is still waiting in the queue' {
            (Start-FakeRun -Name 'implement #0').Status = 'pending'

            $null = Invoke-Reconciliation -AfterRun

            Get-FakeStateLabel 40 | Should -Be 'agent:implementing'
            Get-FakeComments 40 | Should -BeNullOrEmpty
            Assert-JourneyClean
        }

        It 'stops a drain that made no progress, and still runs the pass' {
            Add-FakeIssue -Number 41 -Title 'Name the fakes' -Body (New-PlannedIssueBody -Number 41) -Labels @('agent:backlog')

            { Complete-ImplementRun -ResolvedIssue 41 } | Should -Throw '*still agent:backlog*no progress*'

            Get-FakeDispatches | Should -BeNullOrEmpty
            Get-FakeStateLabel 40 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 40)
            Assert-JourneyClean
        }

        It 'ends a drain quietly when its issue paused, and the pass resumes no pause' {
            $past = @{ paused_until = (Get-Date).ToUniversalTime().AddMinutes(-5).ToString('o') }
            Add-FakeIssue -Number 41 -Title 'Name the fakes' -Body (New-PlannedIssueBody -Number 41 -State $past) -Labels @('agent:paused')
            Add-FakeIssue -Number 42 -Title 'Name the decisions' -Body (New-PlannedIssueBody -Number 42) -Labels @('agent:backlog')

            Complete-ImplementRun -ResolvedIssue 41

            # Resuming probes the engine, so the hourly pass does it.
            Get-FakeStateLabel 41 | Should -Be 'agent:paused'
            Get-FakeComments 41 | Should -BeNullOrEmpty
            Get-FakeEngineCalls | Should -BeNullOrEmpty
            Get-FakeDispatches | Should -BeNullOrEmpty
            Get-FakeStateLabel 40 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 40)
            Assert-JourneyClean
        }

        It 'logs a pass that cannot read the open issues, and fails no run' {
            $global:FakeGitHub.RefuseSurvey = $true

            { $script:acted = @(Invoke-Reconciliation -AfterRun) } | Should -Not -Throw

            $script:acted.Count | Should -Be 1
            $script:acted[0].Failed | Should -BeTrue
            $script:acted[0].Error | Should -BeLike '*Could not list open issues*HTTP 502*'
            Get-FakeStateLabel 40 | Should -Be 'agent:implementing'
            Get-FakeComments 40 | Should -BeNullOrEmpty -Because 'the pass itself never comments'
            Assert-JourneyClean
        }

        It 'retries the queue''s list when GitHub fails once, and still dispatches the next build' {
            Add-FakeIssue -Number 41 -Title 'Name the fakes' -Body (New-PlannedIssueBody -Number 41) -Labels @('human:approval')
            Add-FakeIssue -Number 42 -Title 'Name the decisions' -Body (New-PlannedIssueBody -Number 42) -Labels @('agent:backlog')
            Set-FakeGhFailure -Match 'labels=agent:backlog' -Times 1

            { Complete-ImplementRun -ResolvedIssue 41 } | Should -Not -Throw

            @(Get-FakeDispatches | ForEach-Object { "$($_.Stage) $($_.Issue)" }) | Should -Be @('implement 0')
            @(Get-FakeCommentHeadings 41 | Where-Object { $_ -like '🤖⚠️*' }) | Should -BeNullOrEmpty
            @($global:FakeGitHub.Sleeps) | Should -Be @(10)
            Assert-JourneyClean
        }

        It 'comments once on the built issue when every attempt at the queue''s list fails, and ends the run red' {
            Add-FakeIssue -Number 41 -Title 'Name the fakes' -Body (New-PlannedIssueBody -Number 41) -Labels @('human:approval')
            Add-FakeIssue -Number 42 -Title 'Name the decisions' -Body (New-PlannedIssueBody -Number 42) -Labels @('agent:backlog')
            Set-FakeGhFailure -Match 'labels=agent:backlog' -Times 3

            { Complete-ImplementRun -ResolvedIssue 41 } | Should -Throw '*Could not list the agent:backlog issues*HTTP 503*'

            Get-FakeDispatches | Should -BeNullOrEmpty
            $warnings = @(Get-FakeComments 41 | Where-Object { $_.Body.StartsWith('🤖⚠️') })
            $warnings.Count | Should -Be 1
            $warnings[0].Body | Should -BeLike '*listing the agent:backlog queue*3 attempts*'
            $warnings[0].Body.Contains('gh: Service Unavailable (HTTP 503)') | Should -BeTrue
            Get-FakeStateLabel 40 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 40)
            Assert-JourneyClean
        }

        It 'comments once on the built issue when every attempt at the dispatch fails, and ends the run red' {
            Add-FakeIssue -Number 41 -Title 'Name the fakes' -Body (New-PlannedIssueBody -Number 41) -Labels @('human:approval')
            Add-FakeIssue -Number 42 -Title 'Name the decisions' -Body (New-PlannedIssueBody -Number 42) -Labels @('agent:backlog')
            Set-FakeGhFailure -Match '^gh workflow run .*issue_number=0' -Times 3

            { Complete-ImplementRun -ResolvedIssue 41 } | Should -Throw '*Could not dispatch the next drain run*HTTP 503*'

            $warnings = @(Get-FakeComments 41 | Where-Object { $_.Body.StartsWith('🤖⚠️') })
            $warnings.Count | Should -Be 1
            $warnings[0].Body | Should -BeLike '*dispatching the next implement run*3 attempts*HTTP 503*'
            Assert-JourneyClean
        }

        It 'retries the recovery pass''s list of open issues when GitHub fails once, and still acts' {
            Set-FakeGhFailure -Match 'issues\?state=open' -Times 1

            $acted = @(Invoke-Reconciliation -AfterRun)

            "$($acted.Number) $($acted.Action)" | Should -Be '40 re-entered:implement'
            Assert-JourneyClean
        }

        It 'comments once and keeps the run green when only the recovery pass''s list runs out of attempts' {
            Add-FakeIssue -Number 41 -Title 'Name the fakes' -Body (New-PlannedIssueBody -Number 41) -Labels @('human:approval')
            Add-FakeIssue -Number 42 -Title 'Name the decisions' -Body (New-PlannedIssueBody -Number 42) -Labels @('agent:backlog')
            Set-FakeGhFailure -Match 'issues\?state=open' -Times 3

            { Complete-ImplementRun -ResolvedIssue 41 } | Should -Not -Throw

            @(Get-FakeDispatches | ForEach-Object { "$($_.Stage) $($_.Issue)" }) | Should -Be @('implement 0')
            $warnings = @(Get-FakeComments 41 | Where-Object { $_.Body.StartsWith('🤖⚠️') })
            $warnings.Count | Should -Be 1
            $warnings[0].Body | Should -BeLike '*listing open issues for the recovery pass*3 attempts*Could not list open issues*HTTP 503*'
            Get-FakeStateLabel 40 | Should -Be 'agent:implementing'
            Assert-JourneyClean
        }

        It 'reads an unreadable run listing as live work, and fails no run' {
            $global:FakeGitHub.RefuseRuns = $true

            { $null = Invoke-Reconciliation -AfterRun } | Should -Not -Throw

            Get-FakeStateLabel 40 | Should -Be 'agent:implementing'
            Get-FakeComments 40 | Should -BeNullOrEmpty
            Assert-JourneyClean
        }
    }

    It 'leaves no comment about a cancelled implement run on its issue at <_>' -ForEach 'agent:backlog', 'human:approval', 'agent:implementing' {
        Add-FakeIssue -Number 41 -Title 'Name the fakes' -Body (New-PlannedIssueBody -Number 41) -Labels @($_)
        $null = Start-FakeRun -Name 'implement #42 Name the decisions'
        $cancelled = Add-FakeRun -Name 'implement #41 Name the fakes' -Group 'implement-ship'
        $null = Add-FakeRun -Name 'implement #0' -Group 'implement-ship'
        $cancelled.Conclusion | Should -Be 'cancelled'

        $null = Invoke-Reconciliation -AfterRun

        Get-FakeComments 41 | Should -BeNullOrEmpty
        Get-FakeStateLabel 41 | Should -Be $_
        Assert-JourneyClean
    }

    Context 'a parent split into child issues' {
        BeforeEach {
            $script:stuckAfter = Get-OrchestratorSetting -Name StuckAfterMinutes
            $body = New-PlannedIssueBody -Number 90 -State @{ children = @(91, 92, 93) }
            Add-FakeIssue -Number 90 -Title 'Greet visitors on every page' -Body $body -Labels @('agent:split') -IdleMinutes ($stuckAfter * 10)
            Add-FakeIssue -Number 91 -Title 'Greet on the home page' -Body 'Parent: #90' -Labels @('agent:backlog')
            Add-FakeIssue -Number 92 -Title 'Greet on the about page' -Body 'Parent: #90' -Labels @('human:decision')
            Add-FakeIssue -Number 93 -Title 'Greet on the contact page' -Body 'Parent: #90' -Labels @('agent:backlog')
            $script:parentBody = (Get-FakeIssue 90).Body
        }

        It 'is left as it is while a child is open: never stuck, counted or commented on' {
            Close-FakeIssue -Number 91
            Set-FakeIssueIdle -Number 90 -Minutes ($stuckAfter * 10)

            # The closed child is the closed-issue repair's (#522); only the parent is asserted.
            $survey = @(Invoke-Reconciliation -WhatIf | Where-Object Number -eq 90)
            $acted  = @(Invoke-Reconciliation | Where-Object Number -eq 90)

            $survey | Should -BeNullOrEmpty -Because 'a parent that waits on its children installs no engine in the hourly job'
            $acted | Should -BeNullOrEmpty
            Get-FakeStateLabel 90 | Should -Be 'agent:split' -Because (Get-JourneyStory 90)
            Get-FakeComments 90 | Should -BeNullOrEmpty
            (Get-FakeIssue 90).Body | Should -Be $parentBody
            Get-FakeDispatches | Should -BeNullOrEmpty
            Assert-JourneyClean
        }

        It 'takes the lowest queued child, past a sibling that waits on the owner, and never the parent' {
            Close-FakeIssue -Number 91

            Get-NextQueuedIssue | Should -Be 93
            Get-FakeStateLabel 92 | Should -Be 'human:decision'
            Assert-JourneyClean
        }

        It 'resolves an unnamed implement run to the lowest queued child in the workflow''s own resolve step' {
            # Import-Module is shadowed: the module is loaded already, on the fake GitHub.
            # Get-NextQueuedIssue answers an [int], where the named issue is a string; both must reach the step's output.
            $yml   = Get-Content (Join-Path $PSScriptRoot '../../.github/workflows/orchestrator.yml')
            $at    = [array]::FindIndex($yml, [Predicate[string]] { param($l) $l -match '^\s+- name: Resolve backlog issue$' })
            $at | Should -BeGreaterThan -1
            $run   = [array]::FindIndex($yml, $at, [Predicate[string]] { param($l) $l -match '^\s+run: \|$' })
            $lines = @($yml[($run + 1)..($yml.Count - 1)] | ForEach-Object { $_ } | Select-Object -First 200)
            $end   = [array]::FindIndex([string[]]$lines, [Predicate[string]] { param($l) $l.Trim() -and $l -notmatch '^ {10}' })
            $stepCode = ($lines[0..($end - 1)] | ForEach-Object { $_ -replace '^ {10}', '' }) -join "`n"
            Close-FakeIssue -Number 91

            $saved = @{ TRIGGERED_ISSUE = $env:TRIGGERED_ISSUE; GITHUB_OUTPUT = $env:GITHUB_OUTPUT; GITHUB_WORKSPACE = $env:GITHUB_WORKSPACE }
            $out   = Join-Path ([IO.Path]::GetTempPath()) "resolve-$([guid]::NewGuid()).txt"
            try {
                $env:GITHUB_OUTPUT = $out; $env:GITHUB_WORKSPACE = [IO.Path]::GetTempPath()
                $resolved = foreach ($triggered in '0', '91') {
                    $env:TRIGGERED_ISSUE = $triggered
                    Remove-Item $out -ErrorAction Ignore
                    & ([scriptblock]::Create("`$ErrorActionPreference = 'Stop'; function Import-Module {}`n$stepCode")) | Out-Null
                    (Get-Content $out -Raw).Trim()
                }
            } finally {
                foreach ($name in $saved.Keys) { if ($null -eq $saved[$name]) { Remove-Item "env:$name" -ErrorAction Ignore } else { Set-Item "env:$name" -Value $saved[$name] } }
                Remove-Item $out -ErrorAction Ignore
            }

            $resolved | Should -Be @('issue_number=93', 'issue_number=91')
            Assert-JourneyClean
        }

        It 'closes the parent once its last child closes, with one note naming every child and how it closed' {
            Set-JourneyBoard
            Add-FakeBoardItem -Issue 90 -Status 'Backlog'
            Close-FakeIssue -Number 91
            Close-FakeIssue -Number 92 -Reason not_planned
            $null = Invoke-Reconciliation -AfterRun
            Get-FakeStateLabel 90 | Should -Be 'agent:split' -Because 'one child is still open'

            Close-FakeIssue -Number 93 -Reason duplicate
            $survey = @(Invoke-Reconciliation -WhatIf | Where-Object Number -eq 90)
            "$($survey.Number) $($survey.Action)" | Should -Be '90 would-close-split'
            (Get-FakeIssue 90).State | Should -Be 'OPEN' -Because 'the survey changes nothing'

            $acted = @(Invoke-Reconciliation | Where-Object Number -eq 90)
            $null  = Invoke-Reconciliation

            # No pull request of its own merged, so it closes without a merge (#522).
            "$($acted.Number) $($acted.Action)" | Should -Be '90 closed-split'
            Get-FakeStateLabel 90 | Should -BeNullOrEmpty -Because (Get-JourneyStory 90)
            (Get-FakeIssue 90).State | Should -Be 'CLOSED'
            (Get-FakeIssue 90).StateReason | Should -Be 'completed'
            (Get-FakeBoardItem 90).status | Should -Be 'Shipped'
            @(Get-FakeCommentHeadings 90) | Should -Be @('🤖⏹ Closed without a merge')
            $note = (Get-FakeComments 90)[0].Body
            $note | Should -Match 'split into child issues, and every child is now closed'
            $note | Should -Match ([regex]::Escape('#91 — Greet on the home page (completed)'))
            $note | Should -Match ([regex]::Escape('#92 — Greet on the about page (not planned)'))
            $note | Should -Match ([regex]::Escape('#93 — Greet on the contact page (duplicate)'))
            Assert-JourneyClean
        }
    }

    Context 'a closed issue left off the designed path' {
        It 'moves a closed issue left in another lane to Shipped, found by the board''s REST listing alone' {
            Set-JourneyBoard
            Add-FakeIssue -Number 60 -Title 'Greet the visitor by name'
            Add-FakeBoardItem -Issue 60 -Status 'Review'
            Close-FakeIssue -Number 60
            Add-FakeIssue -Number 61 -Title 'Greet the visitor by first name'
            Add-FakeBoardItem -Issue 61 -Status 'Review'
            Add-FakeIssue -Number 62 -Title 'Greet the visitor in French'
            Add-FakeBoardItem -Issue 62 -Status 'Shipped'
            Close-FakeIssue -Number 62

            $null = Invoke-Reconciliation

            (Get-FakeBoardItem 60).status | Should -Be 'Shipped' -Because (Get-JourneyStory 60)
            @(Get-FakeCommentHeadings 60) | Should -Be @('🤖⏹ Closed without a merge')
            (Get-FakeBoardItem 61).status | Should -Be 'Review'
            @(Get-FakeComments 62) | Should -BeNullOrEmpty
            $listing = @($global:FakeGitHub.Calls | Where-Object { $_ -match 'projectsV2/\d+/items' })
            $listing.Count | Should -Be 1
            [uri]::UnescapeDataString($listing[0]) | Should -Match 'q=repo:octo/sandbox is:issue is:closed -status:Shipped'
            @($global:FakeGitHub.CardReads) | Should -Be @(60)
            Assert-JourneyClean
        }

        It 'moves a closed issue left in another lane of a user''s board to Shipped, with the board token' {
            Set-JourneyUserBoard
            Add-FakeIssue -Number 67 -Title 'Greet the visitor by name'
            Add-FakeBoardItem -Issue 67 -Status 'Review'
            Close-FakeIssue -Number 67

            $null = Invoke-Reconciliation

            (Get-FakeBoardItem 67).status | Should -Be 'Shipped' -Because (Get-JourneyStory 67)
            @($global:FakeGitHub.Calls | Where-Object { $_ -match ' users/octo/projectsV2/5/items' }) | Should -HaveCount 1
            @($global:FakeGitHub.Calls | Where-Object { $_ -like 'gh api users/octo *' }) | Should -HaveCount 1 -Because 'the owner''s account type is read once'
            Get-JourneyWrongSignIns | Should -BeNullOrEmpty
            Assert-JourneyClean
        }

        It 'completes the hourly check with no open issue, says so, and still moves a closed stray to Shipped' {
            Set-JourneyBoard
            $summaryFile = Join-Path $TestDrive 'step-summary.md'
            $oldSummary = $env:GITHUB_STEP_SUMMARY
            $oldPref = $global:ErrorActionPreference
            try {
                $env:GITHUB_STEP_SUMMARY = $summaryFile
                # The Actions runner stops on the first error; the harness would only log it.
                $global:ErrorActionPreference = 'Stop'

                { $script:survey = @(Invoke-Reconciliation -WhatIf) } | Should -Not -Throw
                $text = Get-Content -Raw $summaryFile
                $text | Should -Match '## Reconciliation — survey'
                $text | Should -Match 'No open issues\.'
                $text | Should -Not -Match '\| # \|'
                $script:survey.Count | Should -Be 0

                Add-FakeIssue -Number 66 -Title 'Greet the visitor by name'
                Add-FakeBoardItem -Issue 66 -Status 'Review'
                Close-FakeIssue -Number 66

                Remove-Item $summaryFile -ErrorAction SilentlyContinue
                { $null = Invoke-Reconciliation -WhatIf } | Should -Not -Throw
                { $null = Invoke-Reconciliation } | Should -Not -Throw
                { $script:after = @(Invoke-Reconciliation -AfterRun) } | Should -Not -Throw
                @($script:after | Where-Object { $_.Action -eq 'Failed' }).Count | Should -Be 0

                (Get-FakeBoardItem 66).status | Should -Be 'Shipped' -Because (Get-JourneyStory 66)
                $text = Get-Content -Raw $summaryFile
                $text | Should -Match '1 of 1 issue\(s\) needed reconciling'
                $text | Should -Match '\| #66 \|'
                $text | Should -Not -Match '\| # \|'
                Assert-JourneyClean
            }
            finally {
                $global:ErrorActionPreference = $oldPref
                $env:GITHUB_STEP_SUMMARY = $oldSummary
            }
        }

        It 'does nothing on the board for a closed issue whose card is archived' {
            Set-JourneyBoard
            Add-FakeIssue -Number 63 -Title 'Greet the visitor by name' -Labels @('agent:reviewing')
            Add-FakeBoardItem -Issue 63 -Status 'Review' -Archived
            Close-FakeIssue -Number 63
            Add-FakeIssue -Number 64 -Title 'Greet the visitor in French'
            Add-FakeBoardItem -Issue 64 -Status 'Review' -Archived
            Close-FakeIssue -Number 64

            $null = Invoke-Reconciliation

            Get-FakeStateLabel 63 | Should -BeNullOrEmpty -Because (Get-JourneyStory 63)
            @(Get-FakeCommentHeadings 63) | Should -Be @('🤖⏹ Closed without a merge')
            @(Get-FakeComments 64) | Should -BeNullOrEmpty -Because (Get-JourneyStory 64)
            foreach ($n in 63, 64) {
                $item = Get-FakeBoardItem $n
                $item.status | Should -Be 'Review' -Because 'an archived card is never moved'
                $item.archived_at | Should -Not -BeNullOrEmpty -Because 'an archived card is never restored'
            }
            @($global:FakeGitHub.CardEdits) + @($global:FakeGitHub.CardAdds) | Should -BeNullOrEmpty
            Assert-JourneyClean
        }

        It 'repairs a labelled closed issue and completes the pass when every board read fails' {
            Set-JourneyBoard
            Add-FakeIssue -Number 65 -Title 'Greet the visitor by name' -Labels @('agent:reviewing')
            Add-FakeBoardItem -Issue 65 -Status 'Review'
            Close-FakeIssue -Number 65
            $global:FakeGitHub.RefuseBoard = $true

            { $null = Invoke-Reconciliation } | Should -Not -Throw

            # The label half still clears it though the board cannot be read.
            Get-FakeStateLabel 65 | Should -BeNullOrEmpty -Because (Get-JourneyStory 65)
            @(Get-FakeCommentHeadings 65) | Should -Be @('🤖⏹ Closed without a merge')
            (Get-FakeBoardItem 65).status | Should -Be 'Review'
            @($global:FakeGitHub.CardEdits) + @($global:FakeGitHub.CardAdds) | Should -BeNullOrEmpty
            Get-Content -Raw -LiteralPath (& (Get-Module Orchestrator) { $KanbanLogFile }) | Should -Match '#65 closed without a merge — labels cleared\.'
            Assert-JourneyClean
        }
    }

    It 'restarts refine, never implement, for a split parent a run left at agent:refining' {
        $stuckAfter = Get-OrchestratorSetting -Name StuckAfterMinutes
        $body = New-PlannedIssueBody -Number 94 -State @{ children = @(95, 96, 97) }
        Add-FakeIssue -Number 94 -Title 'Greet visitors on every page' -Body $body -Labels @('agent:refining') -IdleMinutes ($stuckAfter + 1)

        $null = Invoke-Reconciliation

        Get-FakeStateLabel 94 | Should -BeNullOrEmpty -Because (Get-JourneyStory 94)
        @(Get-FakeDispatches | ForEach-Object { "$($_.Stage) $($_.Issue)" }) | Should -Be @('refine 94')
        @(Get-FakeTransitions | Where-Object { $_.To -eq 'agent:backlog' }) | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'restarts refine for a stalled issue that was never planned' {
        $stuckAfter = Get-OrchestratorSetting -Name StuckAfterMinutes
        Add-FakeIssue -Number 41 -Title 'Name the hourly check' -Body (New-PlannedIssueBody -Number 41 -Unplanned) -Labels @('agent:refining') -IdleMinutes ($stuckAfter + 1)

        $null = Invoke-Reconciliation

        # The readiness gate would refuse it at agent:backlog.
        Get-FakeStateLabel 41 | Should -BeNullOrEmpty -Because (Get-JourneyStory 41)
        @(Get-FakeCommentHeadings 41) | Should -Be @('· restarting refine (no activity for ' + "$($stuckAfter + 1)" + ' min at agent:refining)')
        $dispatch = @(Get-FakeDispatches)
        $dispatch.Count | Should -Be 1
        $dispatch[0].Stage | Should -Be 'refine'
        $dispatch[0].Issue | Should -Be 41
        Assert-JourneyClean
    }

    It 'caps the re-entries of an issue refine never claimed, though it had no carrier yet' {
        $stuckAfter = Get-OrchestratorSetting -Name StuckAfterMinutes
        $cap        = Get-OrchestratorSetting -Name MaxReconcile
        Add-FakeIssue -Number 62 -Title 'Greet the visitor by name' -Body (New-IssueBody)

        # No label: the refine run its `opened` event started died before it labelled anything.
        foreach ($pass in 1..$cap) {
            Set-FakeIssueIdle -Number 62 -Minutes ($stuckAfter + 1)
            $null = Invoke-Reconciliation
            Get-FakeStateLabel 62 | Should -BeNullOrEmpty -Because (Get-JourneyStory 62)
            @(Get-FakeCommentHeadings 62)[-1] | Should -BeLike '· restarting refine (no activity for * min at (none))'
            @(Get-FakeDispatches | Where-Object { $_.Stage -eq 'refine' -and $_.Issue -eq 62 }).Count | Should -Be $pass
        }

        Set-FakeIssueIdle -Number 62 -Minutes ($stuckAfter + 1)
        $null = Invoke-Reconciliation
        Get-FakeStateLabel 62 | Should -Be 'agent:failed' -Because (Get-JourneyStory 62)
        @(Get-FakeCommentHeadings 62)[-1] | Should -BeLike '🤖❌ Stuck at **(none)** and re-entry is not working — needs you'
        @(Get-FakeDispatches).Count | Should -Be $cap
        Assert-JourneyClean
    }

    It 'never touches a state a person holds, however long it waits' {
        $stuckAfter = Get-OrchestratorSetting -Name StuckAfterMinutes
        $held = @(Get-HumanHeldStates)
        $held.Count | Should -BeGreaterThan 0
        $number = 50
        $bodies = @{}
        foreach ($label in $held) {
            Add-FakeIssue -Number $number -Title "Held at $label" -Body (New-PlannedIssueBody -Number $number) -Labels @($label) -IdleMinutes ($stuckAfter * 100)
            $bodies[$number] = (Get-FakeIssue $number).Body
            $number++
        }

        $null = Invoke-Reconciliation

        $number = 50
        foreach ($label in $held) {
            Get-FakeStateLabel $number | Should -Be $label -Because (Get-JourneyStory $number)
            Get-FakeComments $number | Should -BeNullOrEmpty
            (Get-FakeIssue $number).Body | Should -Be $bodies[$number]
            $number++
        }
        Get-FakeTransitions | Should -BeNullOrEmpty
        Get-FakeDispatches | Should -BeNullOrEmpty
        Get-FakeEngineCalls | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'takes up an owner reply at <Label> whose run failed before it was read: <Ends>' -ForEach @(
        @{ Label = 'human:decision'; Ends = 'refine restarts'; Asked = '🤖⏸ Needs your decision — 2 question(s) before this can be built:'
           Reply = '1A'; Route = 'restart'; After = $null; Last = '· restarting refine (owner reply)' }
        @{ Label = 'agent:failed'; Ends = 'implement restarts'; Asked = '🤖❌ Failed — needs you'
           Reply = 'I fixed the fixture — try again.'; Route = 'restart'; After = 'agent:backlog'; Last = '· restarting from implement (owner reply)' }
        @{ Label = 'human:approval'; Ends = 'a revision is queued'; Asked = '🤖⏸ Held for your approval'
           Reply = 'Rename the row.'; Route = 'revise'; After = 'agent:backlog'; Last = '· revision queued at agent:backlog — the implement run will pick up the owner''s change request' }
    ) {
        $stuckAfter = Get-OrchestratorSetting -Name StuckAfterMinutes
        $n  = 70
        $pr = 0
        switch ($Label) {
            'human:decision' { Add-FakeIssue -Number $n -Body (New-WaitingIssueBody -Number $n -State @{ questions_asked_at = (Get-Date).ToUniversalTime().AddHours(-3).ToString('o') }) -Labels @($Label) }
            'agent:failed'   { Add-FakeIssue -Number $n -Body (New-PlannedIssueBody -Number $n) -Labels @($Label) }
            'human:approval' { $pr = (Add-HeldPullRequest -Repo $script:repo -Number $n -Title 'Name the journeys' -Row '| Journey | A test that follows an issue |').Number }
        }
        Add-FakeComment -Issue $n -Body $Asked
        if ($pr) { Add-FakePrComment -PR $pr -Body $Reply } else { Add-FakeComment -Issue $n -Body $Reply }
        Set-FakeGhFailure -Match "issues/$n --jq .*association" -Times 3
        { Invoke-Orchestration -IssueNumber $n -From comment -PRNumber $pr } | Should -Throw '*Could not read the author*'
        Get-FakeStateLabel $n | Should -Be $Label

        Set-FakeCommentsIdle -Number $n -Minutes ($stuckAfter + 5)
        if ($pr) { Set-FakeCommentsIdle -Number $pr -Minutes ($stuckAfter + 1) }
        $acted = @(Invoke-Reconciliation)

        @($acted | Where-Object Number -eq $n).Action | Should -Be "picked-up:$Route" -Because (Get-JourneyStory $n)
        if ($After) { Get-FakeStateLabel $n | Should -Be $After } else { Get-FakeStateLabel $n | Should -BeNullOrEmpty }
        @(Get-FakeCommentHeadings $n)[-1] | Should -Be $Last
        @(Get-FakeDispatches | Where-Object { $_.Stage -eq 'refine' -and $_.Issue -eq $n }).Count | Should -Be $(if ($Label -eq 'human:decision') { 1 } else { 0 })
        Assert-JourneyClean
    }

    It 'hands an owner reply it took up the allowed number of times to the owner on agent:failed, with a message' {
        $stuckAfter = Get-OrchestratorSetting -Name StuckAfterMinutes
        $cap        = Get-OrchestratorSetting -Name MaxReconcile
        Add-FakeIssue -Number 73 -Body (New-WaitingIssueBody -Number 73) -Labels @('human:decision')
        Add-FakeComment -Issue 73 -Body '🤖⏸ Needs your decision — 2 question(s) before this can be built:'
        Add-FakeComment -Issue 73 -Body '1A'
        Set-FakeCommentsIdle -Number 73 -Minutes ($stuckAfter + 1)
        $replyAt = (Get-FakeComments 73)[-1].CreatedAt
        (Get-FakeIssue 73).Body = New-WaitingIssueBody -Number 73 -State @{ reconcile_count = $cap; reconciled_from = 'human:decision'; reconciled_reply = $replyAt }

        $acted = @(Invoke-Reconciliation)

        $acted.Action | Should -Be @('gave-up') -Because (Get-JourneyStory 73)
        Get-FakeStateLabel 73 | Should -Be 'agent:failed'
        @(Get-FakeCommentHeadings 73)[-1] | Should -Be '🤖❌ Your reply at **human:decision** could not be taken up — needs you'
        (Get-FakeComments 73)[-1].Body | Should -Match "started its route $cap time\(s\)"
        Get-FakeDispatches | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'goes on to the next issue when one issue of the pass fails' {
        $stuckAfter = Get-OrchestratorSetting -Name StuckAfterMinutes
        foreach ($n in 41, 42) {
            Add-FakeIssue -Number $n -Body (New-PlannedIssueBody -Number $n -Unplanned) -Labels @('agent:refining') -IdleMinutes ($stuckAfter + 1)
        }
        Set-FakeGhFailure -Match 'PATCH repos/.*/issues/41 ' -Times 3

        $acted = @(Invoke-Reconciliation)

        @($acted | Where-Object Number -eq 41).Action | Should -Be 'failed' -Because (Get-JourneyStory 41)
        Get-FakeStateLabel 41 | Should -Be 'agent:refining'
        @($acted | Where-Object Number -eq 42).Action | Should -Be 're-entered:refine' -Because (Get-JourneyStory 42)
        @(Get-FakeDispatches | ForEach-Object { "$($_.Stage) $($_.Issue)" }) | Should -Be @('refine 42')
        Assert-JourneyClean
    }

    It 'goes on with the pass when a paused issue fails to resume' {
        $stuckAfter = Get-OrchestratorSetting -Name StuckAfterMinutes
        $past = @{ paused_until = (Get-Date).ToUniversalTime().AddMinutes(-5).ToString('o') }
        foreach ($n in 44, 45) {
            Add-FakeIssue -Number $n -Body (New-PlannedIssueBody -Number $n -State $past) -Labels @('agent:paused')
        }
        Add-FakeIssue -Number 46 -Body (New-PlannedIssueBody -Number 46 -Unplanned) -Labels @('agent:refining') -IdleMinutes ($stuckAfter + 1)
        Set-FakeGhFailure -Match 'DELETE repos/.*/issues/44/labels' -Times 3

        $acted = @(Invoke-Reconciliation)

        Get-FakeStateLabel 44 | Should -Be 'agent:paused' -Because (Get-JourneyStory 44)
        Get-FakeStateLabel 45 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 45)
        # #45's resume queued an implement run, so the in-flight #46 waits for it.
        @($acted | Where-Object Number -eq 46).Action | Should -Be 'deferred' -Because (Get-JourneyStory 46)
        Assert-JourneyClean
    }

    It 'pauses an issue on a spent usage allowance until the time the engine names, never longer than the longest pause' {
        $longest = Get-OrchestratorSetting -Name MaxPauseHours
        $before  = (Get-Date).ToUniversalTime()
        $soon    = $before.AddHours(1).AddMinutes(17)
        $late    = $before.AddHours($longest + 24)
        Add-FakeIssue -Number 42 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-FakeIssue -Number 43 -Title 'Greet the visitor by title' -Body (New-IssueBody)

        Add-EngineResult -Task EngineCheck -Outcome usage_limit -ResumeAt $soon
        $null = Invoke-Orchestration -IssueNumber 42 -From refine
        Add-EngineResult -Task EngineCheck -Outcome usage_limit -ResumeAt $late
        $null = Invoke-Orchestration -IssueNumber 43 -From refine
        $after = (Get-Date).ToUniversalTime()

        foreach ($n in 42, 43) {
            Get-FakeStateLabel $n | Should -Be 'agent:paused' -Because (Get-JourneyStory $n)
            $until = ([datetime](Get-CarrierState $n).paused_until).ToUniversalTime()
            @(Get-FakeCommentHeadings $n) | Should -HaveCount 1
            @(Get-FakeCommentHeadings $n)[0] | Should -BeLike "🤖⏳ Paused*resumes after $($until.ToString('yyyy-MM-dd HH:mm')) UTC*"
            # A pause is not a failure.
            (Get-CarrierState $n).PSObject.Properties['attempts'] | Should -BeNullOrEmpty
            (Get-FakeIssue $n).Body | Should -Not -Match '## Attempts'
            $until | Should -BeLessOrEqual $after.AddHours($longest)
        }
        ([datetime](Get-CarrierState 42).paused_until).ToUniversalTime().ToString('s') | Should -Be $soon.ToString('s')
        ([datetime](Get-CarrierState 43).paused_until).ToUniversalTime() | Should -BeGreaterOrEqual $before.AddHours($longest).AddSeconds(-1)
        @(Get-FakeEngineCalls | Where-Object Task -ne 'EngineCheck') | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'resumes a paused issue once its time has passed, and leaves one that is not due' {
        $now = (Get-Date).ToUniversalTime()
        $past   = @{ paused_until = $now.AddMinutes(-5).ToString('o') }
        $future = @{ paused_until = $now.AddHours(1).ToString('o') }
        Add-FakeIssue -Number 44 -Title 'Greet the visitor by name' -Body (New-PlannedIssueBody -Number 44 -State $past) -Labels @('agent:paused')
        Add-FakeIssue -Number 45 -Title 'Greet the visitor by title' -Body (New-PlannedIssueBody -Number 45 -Unplanned -State $past) -Labels @('agent:paused')
        Add-FakeIssue -Number 46 -Title 'Greet the visitor in Dutch' -Body (New-PlannedIssueBody -Number 46 -State $future) -Labels @('agent:paused')

        $null = Invoke-Reconciliation

        # Planned: the agent:backlog label event starts implement.
        Get-FakeStateLabel 44 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 44)
        @(Get-FakeCommentHeadings 44) | Should -Be @('· restarting from implement (usage limit lifted)')
        (Get-CarrierState 44).PSObject.Properties['paused_until'] | Should -BeNullOrEmpty
        # Not planned: refine runs again, and reads any answer that came during the pause.
        Get-FakeStateLabel 45 | Should -BeNullOrEmpty -Because (Get-JourneyStory 45)
        @(Get-FakeCommentHeadings 45) | Should -Be @('· restarting refine (usage limit lifted)')
        $dispatch = @(Get-FakeDispatches)
        $dispatch.Count | Should -Be 1
        $dispatch[0].Stage | Should -Be 'refine'
        $dispatch[0].Issue | Should -Be 45
        Get-FakeStateLabel 46 | Should -Be 'agent:paused'
        Get-FakeComments 46 | Should -BeNullOrEmpty
        (Get-CarrierState 46).paused_until | Should -Not -BeNullOrEmpty
        @(Get-FakeEngineCalls).Task | Should -Be @('EngineCheck')
        Assert-JourneyClean
    }

    It 'resumes a due pause at the start of any run, through the orchestrator' {
        $past = @{ paused_until = (Get-Date).ToUniversalTime().AddMinutes(-5).ToString('o') }
        Add-FakeIssue -Number 47 -Title 'Greet the visitor by name' -Body (New-PlannedIssueBody -Number 47 -State $past) -Labels @('agent:paused')
        Add-FakeIssue -Number 48 -Title 'Name the hourly check' -Body (New-PlannedIssueBody -Number 48) -Labels @('agent:implementing')
        Add-FakeComment -Issue 48 -Body 'How is this going?'

        $null = Invoke-Orchestration -IssueNumber 48 -From comment

        Get-FakeStateLabel 47 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 47)
        @(Get-FakeCommentHeadings 47) | Should -Be @('· restarting from implement (usage limit lifted)')
        Assert-JourneyClean
    }

    It 'pauses an issue the owner holds, one that waits on decisions, or one that failed, when a comment comes in while the allowance is spent' {
        Add-FakeIssue -Number 70 -Title 'Greet the visitor by name' -Body (New-PlannedIssueBody -Number 70) -Labels @('human:approval')
        Add-FakeComment -Issue 70 -Body 'Please also greet by title.'
        Add-FakeIssue -Number 71 -Title 'Greet the visitor by title' -Body (New-PlannedIssueBody -Number 71) -Labels @('agent:failed')
        Add-FakeComment -Issue 71 -Body 'Try again.'
        Add-FakeIssue -Number 72 -Title 'Greet the visitor in Dutch' -Body (New-WaitingIssueBody -Number 72) -Labels @('human:decision')
        Add-FakeComment -Issue 72 -Body 'ok'

        foreach ($n in 70, 71, 72) {
            Add-EngineResult -Task EngineCheck -Outcome usage_limit
            $null = Invoke-Orchestration -IssueNumber $n -From comment
            Assert-Paused $n -LastCall EngineCheck
        }
        (Get-CarrierState 70).approval_required | Should -BeTrue
        @(Get-FakeEngineCalls).Task | Should -Be @('EngineCheck', 'EngineCheck', 'EngineCheck')
        Get-FakeDispatches | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'pauses at architect when its placement call meets the usage limit, and writes no unknown placement' {
        Add-FakeIssue -Number 73 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Outcome usage_limit

        $null = Invoke-Orchestration -IssueNumber 73 -From refine

        Assert-Paused 73 -LastCall Architect
        (Get-FakeIssue 73).Body | Should -Not -Match '## Architecture Impact'
        @(Get-FakeCommentHeadings 73 | Where-Object { $_ -like '🤖⚠️*' }) | Should -BeNullOrEmpty -Because 'a pause is not an unknown placement'
        (Get-CarrierState 73).readiness.architected.done | Should -Not -BeTrue
        Get-FakeEngineCalls -Task Plan | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'pauses a refine whose questioning stopped while the allowance was spent' {
        Add-FakeIssue -Number 72 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-EngineResult -Task Refine -Outcome usage_limit

        $null = Invoke-Orchestration -IssueNumber 72 -From refine

        Assert-Paused 72 -LastCall Refine
        (Get-FakeIssue 72).Body | Should -Not -Match '## Attempts'
        Assert-JourneyClean
    }

    It 'pauses an implement run that meets a spent allowance, with the pause as its only signal' {
        Add-FakeIssue -Number 77 -Title 'Describe the decisions' -Body (New-PlannedIssueBody -Number 77) -Labels @('agent:backlog')
        $resumeAt = (Get-Date).ToUniversalTime().AddHours(2)
        Add-EngineResult -Task ImplementSmall -Outcome usage_limit -ResumeAt $resumeAt
        $before = @(Get-FakeComments 77).Count

        $null = Invoke-Orchestration -IssueNumber 77 -From implement

        Assert-Paused 77 -LastCall ImplementSmall
        $signals = @(Get-FakeComments 77 | Select-Object -Skip $before | Where-Object { $_.Body.StartsWith('🤖') })
        $signals.Count | Should -Be 1 -Because (Get-JourneyStory 77)
        $signals[0].Body | Should -BeLike '🤖⏳ Paused*'
        ([datetime](Get-CarrierState 77).paused_until).ToUniversalTime().ToString('s') | Should -Be $resumeAt.ToString('s')
        (Get-CarrierState 77).PSObject.Properties['attempts'] | Should -BeNullOrEmpty
        (Get-FakeIssue 77).Body | Should -Not -Match '## Attempts'
        @(Get-FakeEngineCalls).Task | Should -Be @('EngineCheck', 'ImplementSmall')
        Assert-JourneyClean
    }

    It 'pauses an implement round whose review stopped while the allowance was spent' {
        Add-FakeIssue -Number 73 -Title 'Describe the decisions' -Body (New-PlannedIssueBody -Number 73) -Labels @('agent:backlog')
        Add-ImplementRun -Edits @{ 'docs/decisions.md' = "# Decisions`n" } -Type docs -Description 'describe the decisions'
        Add-EngineResult -Task Review -Outcome usage_limit

        Invoke-Orchestration -IssueNumber 73 -From implement

        Assert-Paused 73 -LastCall Review
        @($global:FakeGitHub.PullRequests | Where-Object { $_.Head -like 'feature/73-*' -and $_.State -eq 'OPEN' }).Count | Should -Be 1
        Assert-JourneyClean
    }

    It 'pauses an issue waiting on decisions when checking the owner''s reply stopped on a spent allowance' {
        Add-FakeIssue -Number 74 -Title 'Greet the visitor by name' -Body (New-WaitingIssueBody -Number 74) -Labels @('human:decision')
        Add-FakeComment -Issue 74 -Body 'ok'
        Add-EngineResult -Task Refine -Outcome usage_limit

        $null = Invoke-Orchestration -IssueNumber 74 -From comment

        Assert-Paused 74 -LastCall Refine
        # The questions stay open, so the resumed refine reads the reply again.
        @((Get-CarrierState 74).open_questions).Count | Should -Be 2
        Assert-JourneyClean
    }

    It 'asks again for what is still open when a paused issue that waits on answers resumes' {
        $past = @{ paused_until = (Get-Date).ToUniversalTime().AddMinutes(-5).ToString('o') }
        Add-FakeIssue -Number 75 -Title 'Greet the visitor by name' -Body (New-WaitingIssueBody -Number 75 -State $past) -Labels @('agent:paused')
        Add-FakeComment -Issue 75 -Body '1A. Not sure about the second one yet.'

        $null = Invoke-Reconciliation
        Get-FakeStateLabel 75 | Should -BeNullOrEmpty -Because (Get-JourneyStory 75)
        @(Get-FakeDispatches | Where-Object { $_.Stage -eq 'refine' -and $_.Issue -eq 75 }).Count | Should -Be 1

        Add-EngineResult -Task Refine -Answer (New-AnswerCheckAnswer -Answers @(
            [ordered]@{ id = 1; status = 'answered'; decision = 'Greet by first name.' }
            [ordered]@{ id = 2; status = 'open'; follow_up = 'Pick A (the greeting of today) or B (an error).' }
        ))
        $null = Invoke-Orchestration -IssueNumber 75 -From refine

        Get-FakeStateLabel 75 | Should -Be 'human:decision' -Because (Get-JourneyStory 75)
        @(Get-FakeCommentHeadings 75)[-1] | Should -Be '🤖⏸ Thanks — 1 answer(s) recorded. Still needed:'
        (Get-FakeIssue 75).Body | Should -Match 'Greet by first name or full name\? → Greet by first name\.'
        Assert-JourneyClean
    }

    It 'asks the questions a pause stopped refine from asking, once, when the issue resumes' {
        # The allowance ran out before the questions were asked: no questions_asked_at and no comment.
        $past = @{ paused_until = (Get-Date).ToUniversalTime().AddMinutes(-5).ToString('o') }
        Add-FakeIssue -Number 78 -Title 'Greet the visitor by name' -Body (New-WaitingIssueBody -Number 78 -State $past) -Labels @('agent:paused')
        (Get-CarrierState 78).PSObject.Properties['questions_asked_at'] | Should -BeNullOrEmpty

        $null = Invoke-Reconciliation
        Get-FakeStateLabel 78 | Should -BeNullOrEmpty -Because (Get-JourneyStory 78)
        @(Get-FakeDispatches | Where-Object { $_.Stage -eq 'refine' -and $_.Issue -eq 78 }).Count | Should -Be 1

        $calls = @(Get-FakeEngineCalls).Count
        $null = Invoke-Orchestration -IssueNumber 78 -From refine

        Get-FakeStateLabel 78 | Should -Be 'human:decision' -Because (Get-JourneyStory 78)
        $asks = @(Get-FakeComments 78 | Where-Object { $_.Body.StartsWith('🤖⏸') })
        $asks.Count | Should -Be 1
        $asks[0].Body | Should -BeLike '🤖⏸ Needs your decision — 2 question(s) before this can be built:*'
        $asks[0].Body | Should -Match 'Greet by first name or full name\?'
        $asks[0].Body | Should -Match 'What does a visitor without a name see\?'
        $asked = (Get-CarrierState 78).questions_asked_at
        $asked | Should -Not -BeNullOrEmpty
        (Get-FakeIssue 78).Body | Should -Match '## Decisions'
        @(Get-FakeEngineCalls | Select-Object -Skip $calls | Where-Object Task -ne 'EngineCheck') | Should -BeNullOrEmpty

        $null = Restart-Issue -IssueNumber 78 -Reason 'retry requested'
        $null = Invoke-Orchestration -IssueNumber 78 -From refine

        Get-FakeStateLabel 78 | Should -Be 'human:decision' -Because (Get-JourneyStory 78)
        @(Get-FakeComments 78 | Where-Object { $_.Body.StartsWith('🤖⏸') }).Count | Should -Be 1
        (Get-CarrierState 78).questions_asked_at | Should -Be $asked
        Assert-JourneyClean
    }

    It 'never sends a planned issue back to refine when its body cannot be read during a restart' {
        Add-FakeIssue -Number 81 -Title 'Describe the decisions' -Body (New-PlannedIssueBody -Number 81) -Labels @('agent:failed')
        Set-FakeGhFailure -Match 'issues/81 --jq .*title' -Times 3
        $body = (Get-FakeIssue 81).Body

        # orchestrator.ps1 retry calls Restart-Issue.
        { Restart-Issue -IssueNumber 81 -Reason 'retry requested' } | Should -Throw '*Could not read issue #81 (body:*after 3 attempts:*HTTP 503*'

        Get-FakeStateLabel 81 | Should -Be 'agent:failed' -Because (Get-JourneyStory 81)
        (Get-FakeIssue 81).Body | Should -Be $body
        Get-FakeComments 81 | Should -BeNullOrEmpty
        Get-FakeDispatches | Should -BeNullOrEmpty
        $global:FakeGitHub.Changes | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'asks the questions a pause stopped refine from asking when the owner retries the issue by hand' {
        $past = @{ paused_until = (Get-Date).ToUniversalTime().AddMinutes(-5).ToString('o') }
        Add-FakeIssue -Number 79 -Title 'Greet the visitor by name' -Body (New-WaitingIssueBody -Number 79 -State $past) -Labels @('agent:paused')

        # orchestrator.ps1 retry calls Restart-Issue.
        $stage = Restart-Issue -IssueNumber 79 -Reason 'retry requested'
        $stage | Should -Be 'refine'
        Get-FakeStateLabel 79 | Should -BeNullOrEmpty -Because (Get-JourneyStory 79)

        $null = Invoke-Orchestration -IssueNumber 79 -From refine

        Get-FakeStateLabel 79 | Should -Be 'human:decision' -Because (Get-JourneyStory 79)
        $asks = @(Get-FakeComments 79 | Where-Object { $_.Body.StartsWith('🤖⏸') })
        $asks.Count | Should -Be 1
        $asks[0].Body | Should -BeLike '🤖⏸ Needs your decision — 2 question(s) before this can be built:*'
        $asks[0].Body | Should -Match 'Greet by first name or full name\?'
        $asks[0].Body | Should -Match 'What does a visitor without a name see\?'
        (Get-CarrierState 79).questions_asked_at | Should -Not -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'puts an issue whose questions were already asked back on human:decision after a restart, without asking again' {
        $asked = (Get-Date).ToUniversalTime().AddHours(-2).ToString('o')
        Add-FakeIssue -Number 80 -Title 'Greet the visitor by name' -Body (New-WaitingIssueBody -Number 80 -State @{ questions_asked_at = $asked }) -Labels @('agent:failed')

        $null = Restart-Issue -IssueNumber 80 -Reason 'retry requested'
        $null = Invoke-Orchestration -IssueNumber 80 -From refine

        Get-FakeStateLabel 80 | Should -Be 'human:decision' -Because (Get-JourneyStory 80)
        @(Get-FakeCommentHeadings 80) | Should -Be @('· restarting refine (retry requested)')
        ([datetime](Get-CarrierState 80).questions_asked_at).ToUniversalTime() | Should -Be ([datetime]$asked).ToUniversalTime()
        (Get-FakeIssue 80).Body | Should -Not -Match '## Decisions'
        Assert-JourneyClean
    }

    It 'leaves the pause and the label as they are when a refine starts while the pause is not due yet' {
        # agent:paused starts no run; the pause resumes when it is due.
        $future = @{ paused_until = (Get-Date).ToUniversalTime().AddHours(1).ToString('o') }
        Add-FakeIssue -Number 76 -Title 'Greet the visitor by name' -Body (New-PlannedIssueBody -Number 76 -Unplanned -State $future) -Labels @('agent:paused')
        $body = (Get-FakeIssue 76).Body

        $started = Invoke-Orchestration -IssueNumber 76 -From refine

        $started | Should -BeFalse
        Get-FakeStateLabel 76 | Should -Be 'agent:paused' -Because (Get-JourneyStory 76)
        (Get-FakeIssue 76).Body | Should -Be $body
        Get-FakeComments 76 | Should -BeNullOrEmpty
        Get-FakeTransitions | Should -BeNullOrEmpty
        Get-FakeEngineCalls | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'retries a failed issue on the owner''s comment' {
        Add-FakeIssue -Number 49 -Title 'Greet the visitor by name' -Body (New-PlannedIssueBody -Number 49) -Labels @('agent:failed')
        Add-FakeComment -Issue 49 -Body 'I fixed the fixture by hand — try again.'
        Add-FakeIssue -Number 60 -Title 'Greet the visitor by title' -Body (New-PlannedIssueBody -Number 60 -Unplanned) -Labels @('agent:failed')
        Add-FakeComment -Issue 60 -Body 'The question is settled in the body now — try again.'

        $null = Invoke-Orchestration -IssueNumber 49 -From comment
        $null = Invoke-Orchestration -IssueNumber 60 -From comment

        Get-FakeStateLabel 49 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 49)
        @(Get-FakeCommentHeadings 49) | Should -Be @('· restarting from implement (owner comment)')
        Get-FakeStateLabel 60 | Should -BeNullOrEmpty -Because (Get-JourneyStory 60)
        @(Get-FakeCommentHeadings 60) | Should -Be @('· restarting refine (owner comment)')
        $dispatch = @(Get-FakeDispatches)
        $dispatch.Count | Should -Be 1
        $dispatch[0].Stage | Should -Be 'refine'
        $dispatch[0].Issue | Should -Be 60
        @(Get-FakeEngineCalls | Where-Object Task -ne 'EngineCheck') | Should -BeNullOrEmpty
        Assert-JourneyClean
    }
}

Describe 'Blocked-issue journey' {
    BeforeEach {
        $script:repo = Start-Journey -Name "Blocked: $($____Pester.CurrentTest.Name)"
        Add-FakeIssue -Number 30 -Title 'Build the shared fake'
    }
    AfterEach { Stop-Journey $script:repo }

    It 'picks the buildable issue when the lower one is blocked, and the lower one once its blocker closes' {
        Add-FakeIssue -Number 10 -Title 'Name the journeys' -Body (New-PlannedIssueBody -Number 10) -Labels @('agent:backlog') -BlockedBy 30
        Add-FakeIssue -Number 11 -Title 'Name the fakes' -Body (New-PlannedIssueBody -Number 11) -Labels @('agent:backlog')

        (& (Get-Module Orchestrator) { Get-NextQueuedIssue }) | Should -Be 11

        Close-FakeIssue -Number 30
        (& (Get-Module Orchestrator) { Get-NextQueuedIssue }) | Should -Be 10
        Assert-JourneyClean
    }

    It 'picks nothing when every queued issue is blocked' {
        Add-FakeIssue -Number 10 -Title 'Name the journeys' -Body (New-PlannedIssueBody -Number 10) -Labels @('agent:backlog') -BlockedBy 30
        (& (Get-Module Orchestrator) { Get-NextQueuedIssue }) | Should -BeNullOrEmpty
    }

    It 'leaves an idle, blocked agent:backlog issue alone, and starts it on the pass after its blocker closes' {
        $stuckAfter = Get-OrchestratorSetting -Name StuckAfterMinutes
        Add-FakeIssue -Number 10 -Title 'Name the journeys' -Body (New-PlannedIssueBody -Number 10) -Labels @('agent:backlog') -BlockedBy 30 -IdleMinutes ($stuckAfter + 1)

        $acted = @(Invoke-Reconciliation)

        $acted | Should -BeNullOrEmpty
        Get-FakeStateLabel 10 | Should -Be 'agent:backlog'
        Get-FakeComments 10 | Should -BeNullOrEmpty
        Get-FakeRuns | Should -BeNullOrEmpty
        Get-FakeDispatches | Should -BeNullOrEmpty

        Close-FakeIssue -Number 30
        Set-FakeIssueIdle -Number 10 -Minutes ($stuckAfter + 1)
        $acted = @(Invoke-Reconciliation)

        "$($acted.Number) $($acted.Action)" | Should -Be '10 re-entered:implement'
        @(Get-FakeRuns | ForEach-Object Name) | Should -Be @('implement #10')
        Assert-JourneyClean
    }

    It 'goes on to the next pick when the drain''s issue is blocked, without the no-progress stop' {
        Add-FakeIssue -Number 10 -Title 'Name the journeys' -Body (New-PlannedIssueBody -Number 10) -Labels @('agent:backlog') -BlockedBy 30
        Add-FakeIssue -Number 11 -Title 'Name the fakes' -Body (New-PlannedIssueBody -Number 11) -Labels @('agent:backlog')

        Complete-ImplementRun -ResolvedIssue 10

        @(Get-FakeDispatches).Count | Should -Be 1
        Assert-JourneyClean
    }
}
