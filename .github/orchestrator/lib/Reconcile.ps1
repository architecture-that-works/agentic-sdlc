#Requires -Version 7.0
<#
    Reconcile.ps1 — recovery of the orchestrator's own stuck states (#278).

    Every other recovery path in the orchestrator runs inside the orchestrator's
    try/catch: a failed stage is retried, a spent usage allowance pauses the issue,
    a rejected review re-implements. A killed process runs no catch. A lost runner,
    a cancelled job, an Actions timeout, or a drain step whose `gh workflow run`
    re-dispatch failed all leave an issue holding a label that claims work nobody
    is doing — and until this file, nothing noticed. Recovery was a human running
    `orchestrator.ps1 retry` after spotting it.

    What counts as stuck is read from $StateLabels (lib/Config.ps1), not decided
    here: a label whose Holder is 'agent' means the orchestrator owes progress, so an
    issue sitting on one with nothing happening is stale. A label held by a human
    — human:decision, human:approval, agent:failed — is never touched, however long
    it waits. That is the whole point of those states.

    Liveness is judged from the issue, not from the Actions API. A live run posts
    `·` progress comments as it works (branch checked out, exploring, writing,
    running tests), and each one moves the issue's updated_at. An agent-held label
    with no activity for StuckAfterMinutes therefore means no runner is on it. This
    needs no run-to-issue mapping — the Actions API has none that is reliable — and
    costs one REST call for the whole repository.

    Re-entry is bounded. Each reconciliation of an issue increments a counter in
    the carrier, reset whenever the issue reaches a different state. Past
    MaxReconcile the hourly check stops re-dispatching and hands the issue to the owner
    on agent:failed with the history named, so a permanently broken issue cannot be
    re-queued every hour forever.

    The pass runs hourly, and also at the end of every drain and every closed
    feature-branch PR (-AfterRun, #518): GitHub drops or delays scheduled runs, so
    recovery does not wait on the schedule alone. The same pass reports each implement
    run that was cancelled while it waited in the queue, on its issue, and closes each
    parent split into child issues (agent:split) once its last child is closed (#523).

    The implement queue's pick, Get-NextQueuedIssue, lives here too: the drain and the
    implement job ask it which issue is next.

    A closed issue is never re-entered. One closed without a merged pull request ends
    with no state label, in the Shipped lane, with one close note (Complete-ClosedIssue,
    #522): orchestrator.yml's issue-closed job calls it on the close, and the same pass
    repairs any closed issue that event missed.

    Loaded after lib/GitHub.ps1 — it needs the carrier, labels, comments and
    Resume-PausedIssues.
#>

# ── Re-entry ──────────────────────────────────────────────────────────────────

# The one implementation of "start this issue again from where it got to".
# `orchestrator.ps1 retry` calls it, the owner's comment on an agent:failed issue
# reaches it through Restart-FailedIssue, and the hourly check calls it for a state that stalled.
#
# Readiness decides the entry point, not failed_at. A runner killed mid-stage
# never records failed_at, and the old rule ("failed_at is refine/architect/plan →
# refine, else → agent:backlog") then sent an unrefined issue to agent:backlog,
# where the readiness gate in Set-AgentState silently refuses it — leaving the
# issue exactly as stuck as before, with a comment claiming it had been retried.
#
# Returns the stage it re-entered — 'refine' or 'implement' — or '' when it could
# not dispatch, so the caller can report that honestly rather than assume success.
function Restart-Issue {
    param([Parameter(Mandatory)][int]$IssueNumber, [string]$Reason = '')

    $state = Get-IssueState -IssueNumber $IssueNumber
    $why   = if ($Reason) { " ($Reason)" } else { '' }

    # A new round of attempts. The attempt history in the carrier is kept — the
    # next implement prompt reads it, so the retry knows what already failed.
    Reset-AttemptCount -IssueNumber $IssueNumber

    if (Test-Readiness -State $state) {
        # Already at agent:backlog: setting it again changes nothing and so starts
        # nothing — dispatch its implement run, as the hourly check does.
        if (@(Get-IssueLabel -IssueNumber $IssueNumber) -contains 'agent:backlog') {
            return Start-ImplementRun -IssueNumber $IssueNumber -Reason $Reason
        }
        # Refined, architected and planned: agent:backlog is accepted, and its label
        # event starts implement → review → ship again on top of whatever the
        # feature branch already holds.
        Set-AgentState -IssueNumber $IssueNumber -Label 'agent:backlog'
        Add-Comment -Number $IssueNumber -Body "· restarting from implement$why"
        return 'implement'
    }

    # Not ready: refine → architect → plan has to run before agent:backlog can be
    # granted. Clear any stale state label first — a refine run starts only from
    # the labels StartsRun allows (Test-RunMayStart), and from none.
    Clear-StateLabels -IssueNumber $IssueNumber
    $out = gh workflow run $OrchestratorConfig.OrchestratorWorkflow --repo $KanbanRepo `
        --field stage=refine --field issue_number=$IssueNumber 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Log "  ⚠️ Could not dispatch refine for #${IssueNumber}: $($out.Trim())" -Color Yellow
        return ''
    }
    Add-Comment -Number $IssueNumber -Body "· restarting refine$why"
    return 'refine'
}

# A refine run that finds agent:failed (StartsRun 'restart') re-enters the issue
# through Restart-Issue instead of refining it in place — once. The re-entry is
# recorded in the carrier as a transition marked 'refine from agent:failed', with the
# failed run's error notes beside it, so the new refine reads them in the issue body,
# and as a signal comment. An issue that fails again after one such re-entry is not
# restarted: it goes to human:decision with the notes, and the owner decides.
# Returns the stage Restart-Issue re-entered, or '' when it did not restart.
$KanbanFailedReEntry = 'refine from agent:failed'

function Restart-FailedIssue {
    param([Parameter(Mandatory)][int]$IssueNumber)

    $state = Get-IssueState -IssueNumber $IssueNumber
    $notes = @()
    if ($state -and $state.PSObject.Properties['failed_at'] -and $state.failed_at) { $notes += "Failed at: $($state.failed_at)" }
    if ($state -and $state.PSObject.Properties['failed_reason'] -and $state.failed_reason) { $notes += "Reason: $($state.failed_reason)" }
    foreach ($c in @(Get-SignalComments -IssueNumber $IssueNumber -Prefix '🤖❌' | Select-Object -Last 3)) {
        $notes += $(if ($c.Length -gt 1500) { $c.Substring(0, 1497) + '...' } else { $c })
    }
    $notesText  = if ($notes.Count -gt 0) { $notes -join "`n---`n" } else { '(no error notes recorded)' }
    # The notes hold 🤖❌ comments with code blocks of their own: the fence is one
    # backtick longer than the longest run of backticks inside, and at least three, so
    # the notes stay one block (#430).
    $longest    = (@([regex]::Matches($notesText, '`+') | ForEach-Object { $_.Length }) + 2 | Measure-Object -Maximum).Maximum
    $fence      = '`' * ($longest + 1)
    $notesBlock = "${fence}text`n$notesText`n$fence"

    $earlier = @($state.transitions | Where-Object { $_ -and $_.PSObject.Properties['reason'] -and $_.reason -eq $KanbanFailedReEntry })
    if ($earlier.Count -gt 0) {
        Set-AgentState -IssueNumber $IssueNumber -Label 'human:decision'
        Add-Comment -Number $IssueNumber -Body ("🤖⏸ Needs your decision — this issue failed again after refine was already triggered from agent:failed, so it is not restarted.`n`n" +
            "Error notes:`n`n$notesBlock`n`nComment on this issue with what should change; your comment starts refine again.")
        Write-Log "⏸ Issue #$IssueNumber failed again after a re-entry from agent:failed — waiting on the owner." -Color Yellow
        return ''
    }

    if ($state) {
        # Lanes as the carrier names them: agent:failed rests in the Backlog lane.
        $entry = [pscustomobject]@{
            from      = 'backlog'
            to        = 'backlog'
            reason    = $KanbanFailedReEntry
            notes     = $notesText
            runtime   = Get-RuntimeName
            timestamp = (Get-Date).ToUniversalTime().ToString('o')
        }
        $state | Add-Member -NotePropertyName transitions -NotePropertyValue @(@($state.transitions | Where-Object { $_ }) + $entry) -Force
        Set-PlanningState -IssueNumber $IssueNumber -State $state
    }
    Add-Comment -Number $IssueNumber -Body ("🤖🔁 Refine triggered from agent:failed — the issue is re-entered once, with the error notes of the failed run (kept in its carrier for the new refine). " +
        "If it fails again, it waits for your decision instead.`n`n$notesBlock")
    return Restart-Issue -IssueNumber $IssueNumber -Reason $KanbanFailedReEntry
}

# agent:backlog is already the go signal — the label is right and nothing is wrong
# with the issue; the implement job simply never ran, or its re-dispatch from the
# drain step failed. Dispatch it rather than re-setting a label the issue already
# carries, which would produce no `labeled` event and so start nothing.
function Start-ImplementRun {
    param([Parameter(Mandatory)][int]$IssueNumber, [string]$Reason = '')

    $out = gh workflow run $OrchestratorConfig.OrchestratorWorkflow --repo $KanbanRepo `
        --field stage=implement --field issue_number=$IssueNumber 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Log "  ⚠️ Could not dispatch implement for #${IssueNumber}: $($out.Trim())" -Color Yellow
        return ''
    }
    $why = if ($Reason) { " ($Reason)" } else { '' }
    Add-Comment -Number $IssueNumber -Body "· re-dispatching implement$why"
    return 'implement'
}

# ── A closed issue (#522) ─────────────────────────────────────────────────────

# The one handler for a closed issue: orchestrator.yml's issue-closed job, the
# reconciliation pass, a pull request closed unmerged on a closed issue and the
# orchestrator's own close all reach it. An issue closed without a merged pull request
# loses every state label and gets none, moves to the Shipped lane, and gets one close
# note (Format-CloseNote) unless it has one since its last reopen. Left alone: an open
# issue, a pull request, an issue whose feature/<n>-* pull request merged (the pr-closed
# job ships it), an issue that never entered the orchestrator's flow (no state label,
# not on the board), and one that is already clean. Idempotent.
#
# -MergedIssues is Get-MergedFeatureIssues when the caller read it already (one read per
# reconciliation pass). -WhatIf changes nothing. Returns a reconciliation row (Action
# closed-cleared, or would-close-clear with -WhatIf), or nothing when it left the issue alone.
function Complete-ClosedIssue {
    param([Parameter(Mandatory)][int]$IssueNumber, [object]$MergedIssues = $null, [switch]$WhatIf)

    $issue = Get-IssueClose -IssueNumber $IssueNumber
    if ($issue.state -ne 'closed' -or $issue.pull_request) { return }
    if ($null -eq $MergedIssues) { $MergedIssues = @(Get-MergedFeatureIssues) }
    if (@($MergedIssues) -contains $IssueNumber) {
        Write-Log "  #$IssueNumber closed with a merged pull request — the pr-closed job ships it." -Color DarkGray
        return
    }

    $labels  = @($issue.labels | Where-Object { $StateLabels.Contains($_) })
    $onBoard = (Get-BoardSettings).ProjectNumber -gt 0 -and [bool](Get-ProjectItemId -IssueNumber $IssueNumber)
    if ($labels.Count -eq 0 -and -not $onBoard) { return }
    $shipped = $onBoard -and (Get-ProjectStatus -IssueNumber $IssueNumber) -eq 'Shipped'
    $noted   = Test-CloseNote -IssueNumber $IssueNumber
    if ($labels.Count -eq 0 -and (-not $onBoard -or $shipped) -and $noted) { return }

    $row = [pscustomobject]@{
        Number      = $IssueNumber
        Label       = if ($labels.Count -gt 0) { $labels -join ', ' } else { '(none)' }
        Holder      = 'none'
        Recovery    = 'none'
        IdleMinutes = '—'
        Verdict     = 'closed'
        Action      = 'would-close-clear'
    }
    if ($WhatIf) {
        Write-Log "  [WhatIf] #$IssueNumber closed at $($row.Label) — would clear it and move it to Shipped." -Color DarkGray
        return $row
    }

    Clear-StateLabels -IssueNumber $IssueNumber
    if ($onBoard -and -not $shipped) {
        Move-ToLane -IssueNumber $IssueNumber -OptionId (Get-LaneOptionId -LaneName 'Shipped') -LaneName 'Shipped'
    }
    if (-not $noted) {
        $reason = "$($issue.state_reason)"
        $words  = if ($KanbanCloseReasons.ContainsKey($reason)) { $KanbanCloseReasons[$reason] } else { 'none given' }
        Add-Comment -Number $IssueNumber -Body (Format-CloseNote -Reason $words -ClosedBy "$($issue.closed_by)")
    }
    Write-Log "  ⏹ #$IssueNumber closed without a merge — labels cleared, Shipped lane." -Color Green
    $row.Action = 'closed-cleared'
    return $row
}

# The orchestrator's own close of an issue that needs no pull request: the close note
# with its own -Reason, posted before the close so the closed event finds it, then the
# close itself and the same clean-up as any closed issue. A retry after a failed close
# finds the note already there and posts no second one. Once the issue is closed the
# clean-up never fails the caller: the closed event and reconciliation both repair it.
function Close-WithoutMerge {
    param([Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][string]$Reason)
    if (-not (Test-CloseNote -IssueNumber $IssueNumber)) {
        Add-Comment -Number $IssueNumber -Body (Format-CloseNote -Reason $Reason -ClosedBy 'the orchestrator')
    }
    $out = gh issue close $IssueNumber --repo $KanbanRepo --reason completed 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Could not close issue #${IssueNumber}: $($out.Trim())" }
    try { $null = Complete-ClosedIssue -IssueNumber $IssueNumber }
    catch { Write-Log "  ⚠️ #$IssueNumber closed; its clean-up is left to the closed event: $($_.Exception.Message)" -Color Yellow }
}

# The closed issues reconciliation repairs: every closed issue that carries a state
# label (one REST list per label of $StateLabels), and every issue on the board outside
# Shipped that is not among -OpenNumbers. Complete-ClosedIssue reads each again and
# decides; an issue it repaired drops out of these lists, so the pass converges.
function Get-ClosedStrayIssue {
    param([int[]]$OpenNumbers = @())

    $found = [System.Collections.Generic.SortedSet[int]]::new()
    foreach ($label in $StateLabels.Keys) {
        $raw = gh api --paginate "repos/$KanbanRepo/issues?state=closed&labels=$([uri]::EscapeDataString($label))&per_page=100" `
            --jq '.[] | select(.pull_request == null) | .number' 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { throw "Could not list the closed issues at ${label}: $($raw.Trim())" }
        foreach ($n in @($raw -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^\d+$' })) { $null = $found.Add([int]$n) }
    }
    if ((Get-BoardSettings).ProjectNumber -gt 0) {
        foreach ($item in @(Get-AllProjectItems | Where-Object { $_ })) {
            $content = $item.content
            if (-not $content -or $content.repository -ne $KanbanRepo -or -not $content.number) { continue }
            if ($content.PSObject.Properties['type'] -and "$($content.type)" -ne 'Issue') { continue }
            if ($item.PSObject.Properties['status'] -and "$($item.status)" -eq 'Shipped') { continue }
            if ($OpenNumbers -contains [int]$content.number) { continue }
            $null = $found.Add([int]$content.number)
        }
    }
    return @($found)
}

# The closed-issue half of a reconciliation pass: each stray closed issue through
# Complete-ClosedIssue, never re-entered and never counted against MaxReconcile. The
# issues whose feature branch merged are read once, and only when there is a stray. One
# issue that fails is logged and does not stop the others. Returns the rows it acted on.
function Repair-ClosedIssues {
    param([object[]]$OpenRows = @(), [switch]$WhatIf)

    $stray = @(Get-ClosedStrayIssue -OpenNumbers @($OpenRows | ForEach-Object { [int]$_.Number }))
    if ($stray.Count -eq 0) { return }
    $merged = @(Get-MergedFeatureIssues)
    foreach ($n in @($stray | Where-Object { $merged -notcontains $_ })) {
        try { Complete-ClosedIssue -IssueNumber $n -MergedIssues $merged -WhatIf:$WhatIf }
        catch { Write-Log "  ⚠️ Closed issue #$n not repaired this pass: $($_.Exception.Message)" -Color Yellow }
    }
}

# ── Liveness ──────────────────────────────────────────────────────────────────

# Is any orchestrator run live right now? One global question, and it is enough.
#
# The implement job is a single serial concurrency group (implement-ship), so
# at most one issue in the whole repository can be mid-implement or mid-review at
# a time. That makes "is anything running" equivalent to "might this in-flight
# state have a runner on it", with no per-issue correlation — which the Actions
# API cannot give: a run exposes no issue number, so correlating would mean
# reading every run's logs (#278, refine's question 2).
#
# The grace period alone would be probabilistic: a run can be genuinely alive yet
# silent between progress comments, and re-entering it would queue a second
# orchestrator run behind live work. This check makes the in-flight states safe outright.
#
# Every run that has not completed counts as live: queued, in progress, and a run
# that waits on a concurrency group (pending, waiting, requested). The pass also runs
# at the end of a drain and of a closed PR's run (#518), where the next implement run
# is often still waiting in the implement-ship group; missing it would re-enter work
# that is queued.
#
# Self is excluded — the reconciliation pass is itself an orchestrator.yml run (the
# hourly job, the drain, the closed PR's job) and would otherwise always see the
# orchestrator as busy. A failed check reads as busy: never re-enter work that might
# be live.
function Test-OrchestratorBusy {
    $self = if ($env:GITHUB_RUN_ID) { [long]$env:GITHUB_RUN_ID } else { 0 }
    $raw  = gh api "repos/$KanbanRepo/actions/workflows/$($OrchestratorConfig.OrchestratorWorkflow)/runs?per_page=50" `
        --jq "[.workflow_runs[] | select(.status != `"completed`" and .id != $self)] | length" 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Log "  ⚠️ Could not check for live orchestrator runs — assuming the orchestrator is busy." -Color Yellow
        return $true
    }
    $count = 0
    if (-not [int]::TryParse($raw.Trim(), [ref]$count)) {
        Write-Log "  ⚠️ Unexpected run count '$($raw.Trim())' — assuming the orchestrator is busy." -Color Yellow
        return $true
    }
    return $count -gt 0
}

# ── Cancelled runs ────────────────────────────────────────────────────────────

# GitHub keeps one pending run per concurrency group: a newer implement run queued
# behind the running one cancels the one already waiting. A run cancelled while it
# waits never starts its job, so no step of it can say so — the signal comes from the
# next run that is sure to happen, the recovery pass (#518).
#
# The orchestrator names every implement run for its issue (orchestrator.yml run-name:
# `implement #<n> <title>` for a label event, `implement #<n>` for a dispatch), and the
# run's name is its display_title in the Actions API. This is the one place that name
# is read back. `implement #0` is a drain run, which names no issue.
$KanbanImplementRunName = '^implement #(\d+)\b'

# The recently completed orchestrator runs whose conclusion is cancelled, each with the
# issue its name gives: { Id; Issue }. Runs that name no issue are left out.
function Get-CancelledImplementRuns {
    $raw = gh api "repos/$KanbanRepo/actions/workflows/$($OrchestratorConfig.OrchestratorWorkflow)/runs?status=completed&per_page=50" `
        --jq '.workflow_runs[] | select(.conclusion == "cancelled") | {id, display_title} | @json' 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Could not list the cancelled orchestrator runs: $($raw.Trim())" }
    foreach ($line in @($raw -split '\r?\n' | Where-Object { $_.Trim().StartsWith('{') })) {
        $run = $line | ConvertFrom-Json
        if ("$($run.display_title)" -notmatch $KanbanImplementRunName) { continue }
        $issue = [int]$Matches[1]
        if ($issue -le 0) { continue }
        [pscustomobject]@{ Id = [long]$run.id; Issue = $issue }
    }
}

# One 🤖⏹ signal comment on the issue of each cancelled implement run, saying what
# happens next. -Rows are the survey's open issues: a closed issue gets no signal. The
# run id is the de-duplication key — a run already named in a 🤖⏹ comment on its
# issue is not reported again. Re-entry is not done here; it stays with the drain and
# the stuck-state loop.
function Send-CancelledRunSignals {
    param([object[]]$Rows)

    $open = @{}
    foreach ($r in @($Rows)) { $open[[int]$r.Number] = $r }
    foreach ($run in @(Get-CancelledImplementRuns)) {
        $row = $open[$run.Issue]
        if (-not $row) { continue }
        $named = @(Get-SignalComments -IssueNumber $run.Issue -Prefix '🤖⏹' | Where-Object { $_ -match "\b$($run.Id)\b" })
        if ($named.Count -gt 0) { continue }

        $next = if ($row.Label -eq 'agent:backlog') {
            'It is still queued at `agent:backlog`: the drain at the end of the running implement run starts it again.'
        } elseif ($row.Holder -eq 'human') {
            "It is at ``$($row.Label)``, which a person holds, so nothing queues it again — it is left to you."
        } else {
            "It is at ``$($row.Label)``: the recovery pass re-enters it once nothing has worked on it for $($OrchestratorConfig.StuckAfterMinutes) min."
        }
        Add-Comment -Number $run.Issue -Body ("🤖⏹ Implement run $($run.Id) was cancelled before it started (a newer run replaced it in the queue)`n`n$next")
        Write-Log "  ⏹ #$($run.Issue) — implement run $($run.Id) was cancelled; signalled." -Color Yellow
    }
}

# ── Survey ────────────────────────────────────────────────────────────────────

# Every open issue with the hourly check's verdict for each. One REST call for the whole
# repository: `gh issue list` goes through GraphQL and the orchestrator is
# GraphQL-bound. The REST /issues collection includes pull requests, so
# anything carrying .pull_request is dropped.
#
# Verdicts:
#   split   a parent tracked by its child issues (Recovery 'children') — never re-entered
#           or counted; Close-SplitParent closes it once every child is closed
#   held    a human owes the next move — never touched, however long it waits
#   done    terminal (agent:shipped) — nothing is owed
#   paused  the usage-limit path owns it; Resume-PausedIssues decides when it is due
#   fresh   agent-held, but touched inside the grace period — assume a live runner
#   stuck   agent-held and silent past the grace period — no runner is on it
function Get-StuckIssue {
    param([datetime]$Now = (Get-Date).ToUniversalTime())
    $StuckAfterMinutes = $OrchestratorConfig.StuckAfterMinutes

    $raw = gh api "repos/$KanbanRepo/issues?state=open&per_page=100" `
        --jq '.[] | select(.pull_request == null) | {n: .number, u: .updated_at, l: [.labels[].name]} | @json' 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Could not list open issues: $($raw.Trim())" }

    $rows = [System.Collections.Generic.List[pscustomobject]]::new()
    foreach ($line in @($raw -split '\r?\n' | Where-Object { $_.Trim().StartsWith('{') })) {
        $issue  = $line | ConvertFrom-Json
        # An issue carries exactly one state label; take the first in
        # $StateLabels order so a transient double-label is still decided, never skipped.
        $label  = @(@($issue.l) | Where-Object { $StateLabels.Contains($_) })[0]
        $idle   = [int]($Now - ([datetime]$issue.u).ToUniversalTime()).TotalMinutes

        # No state label means refine has not claimed the issue yet. That is the
        # agent's move — a new issue is refined on its `opened` event — so a silent
        # unlabelled issue is a refine job that died before it could label anything.
        $holder   = if ($label) { $StateLabels[$label].Holder   } else { 'agent'   }
        $recovery = if ($label) { $StateLabels[$label].Recovery } else { 'restart' }

        $verdict = if     ($recovery -eq 'children')  { 'split'  }
                   elseif ($holder -eq 'human')       { 'held'   }
                   elseif ($holder -eq 'none')        { 'done'   }
                   elseif ($recovery -eq 'resume')    { 'paused' }
                   elseif ($idle -lt $StuckAfterMinutes) { 'fresh' }
                   else                               { 'stuck'  }

        $rows.Add([pscustomobject]@{
            Number      = [int]$issue.n
            Label       = if ($label) { $label } else { '(none)' }
            Holder      = $holder
            Recovery    = $recovery
            IdleMinutes = $idle
            Verdict     = $verdict
        })
    }
    return $rows.ToArray()
}

# ── The hourly pass ───────────────────────────────────────────────────────────

# How many times this issue has been reconciled at its current state. The count
# lives in the carrier beside the attempt history, and resets whenever the issue
# reaches a different state — progress, however small, earns a fresh budget.
function Get-ReconcileCount {
    param([pscustomobject]$State, [string]$Label)
    if (-not $State) { return 0 }
    $at = if ($State.PSObject.Properties['reconciled_from']) { "$($State.reconciled_from)" } else { '' }
    if ($at -ne $Label) { return 0 }
    if ($State.PSObject.Properties['reconcile_count']) { return [int]$State.reconcile_count }
    return 0
}

function Set-ReconcileCount {
    param([int]$IssueNumber, [pscustomobject]$State, [string]$Label, [int]$Count)
    if (-not $State) { return }
    $State | Add-Member -NotePropertyName reconcile_count -NotePropertyValue $Count -Force
    $State | Add-Member -NotePropertyName reconciled_from -NotePropertyValue $Label -Force
    $State | Add-Member -NotePropertyName reconciled_at   -NotePropertyValue ((Get-Date).ToUniversalTime().ToString('o')) -Force
    Set-PlanningState -IssueNumber $IssueNumber -State $State
}

# The hourly check's pass over the whole repository. Called hourly by orchestrator.yml's schedule
# job, and runnable by hand (`orchestrator.ps1 reconcile`) to see the verdicts without waiting.
#
# -WhatIf reports what it would do and changes nothing — the intended way to check
# the grace period against real activity before trusting it unattended.
#
# -AfterRun is the same pass at the end of another run — every drain
# (Complete-ImplementRun) and every closed feature-branch PR (orchestrator.yml
# pr-closed) — so recovery does not wait on a schedule GitHub may drop (#518). The
# grace period, the cap and the liveness check are the hourly pass's. It leaves
# agent:paused alone (resuming probes the engine, which those jobs do not install),
# and a failure in it is logged and never fails the run it ends.
function Invoke-Reconciliation {
    param([switch]$WhatIf, [switch]$AfterRun)

    if ($AfterRun) {
        try { return Invoke-ReconcilePass }
        catch {
            Write-Log "  ⚠️ The recovery pass after this run failed: $($_.Exception.Message)" -Color Yellow
            return @()
        }
    }
    return Invoke-ReconcilePass -WhatIf:$WhatIf -ResumePaused
}

function Invoke-ReconcilePass {
    param([switch]$WhatIf, [switch]$ResumePaused)

    $StuckAfterMinutes = $OrchestratorConfig.StuckAfterMinutes
    $MaxReconcile      = $OrchestratorConfig.MaxReconcile

    $rows = @(Get-StuckIssue)
    Write-Log "⚖ Reconciliation — $($rows.Count) open issue(s); stuck after ${StuckAfterMinutes}m, cap $MaxReconcile." -Color Cyan

    # A cancelled implement run cannot say so itself: name it on its issue. One failed
    # read of the runs does not stop the re-entries below.
    if (-not $WhatIf) {
        try { Send-CancelledRunSignals -Rows $rows }
        catch { Write-Log "  ⚠️ Could not report cancelled implement runs: $($_.Exception.Message)" -Color Yellow }
    }

    # agent:paused has its own time gate (the engine's reported reset time), which
    # Resume-PausedIssues owns. The hourly check only decides that it should run.
    $paused = @($rows | Where-Object { $_.Verdict -eq 'paused' })
    if ($paused.Count -gt 0 -and $ResumePaused -and -not $WhatIf) { Resume-PausedIssues }

    $acted = [System.Collections.Generic.List[pscustomobject]]::new()

    # A split parent closes once its last child is closed (#523). One that still waits on
    # a child is not acted on, so a quiet hour installs no engine for it.
    foreach ($row in @($rows | Where-Object { $_.Verdict -eq 'split' })) {
        $closed = try { Close-SplitParent -IssueNumber $row.Number -WhatIf:$WhatIf }
                  catch { Write-Log "  ⚠️ #$($row.Number) agent:split — $($_.Exception.Message); retrying next pass." -Color Yellow; 'waiting' }
        if ($closed -eq 'waiting') { continue }
        $row | Add-Member -NotePropertyName Action -NotePropertyValue $(if ($WhatIf) { 'would-close-split' } else { 'closed-split' }) -Force
        $acted.Add($row)
    }

    $stuck = @($rows | Where-Object { $_.Verdict -eq 'stuck' })

    # One liveness check for the whole pass, and only when an in-flight state is
    # actually in question — agent:backlog and an unlabelled issue are dispatched
    # either way, because both entry points queue behind live work rather than
    # racing it (the implement-ship group is serial; refine's group is per issue).
    $busy = $false
    if (@($stuck | Where-Object { $_.Recovery -eq 'restart' -and $_.Label -ne '(none)' }).Count -gt 0) {
        $busy = Test-OrchestratorBusy
        if ($busy) { Write-Log "  ⏳ An orchestrator run is live — leaving in-flight states to it this pass." -Color DarkGray }
    }

    foreach ($row in $stuck) {
        $reason = "no activity for $($row.IdleMinutes) min at $($row.Label)"

        # A live run owns the in-flight states. Deferring costs nothing — the next
        # pass is an hour away — and must not spend the issue's re-entry budget,
        # or a long legitimate run would exhaust it and fail a healthy issue.
        if ($busy -and $row.Recovery -eq 'restart' -and $row.Label -ne '(none)') {
            Write-Log "  ⏸ #$($row.Number) $($row.Label) — a run is live; deferred to the next pass." -Color DarkGray
            $row | Add-Member -NotePropertyName Action -NotePropertyValue 'deferred' -Force
            $acted.Add($row)
            continue
        }

        $state  = Get-IssueState -IssueNumber $row.Number
        $count  = (Get-ReconcileCount -State $state -Label $row.Label) + 1

        # Reported before the cap is applied below, so -WhatIf names the decision the
        # real pass would take — including giving up — rather than always predicting
        # a re-entry.
        if ($WhatIf) {
            $would = if ($count -gt $MaxReconcile) { 'would-give-up' } else { "would-$($row.Recovery)" }
            Write-Log "  [WhatIf] #$($row.Number) $($row.Label) — $would (attempt $count/$MaxReconcile)." -Color DarkGray
            $row | Add-Member -NotePropertyName Action -NotePropertyValue $would -Force
            $acted.Add($row)
            continue
        }

        if ($count -gt $MaxReconcile) {
            # Re-entry is not working. Stop, and say exactly what was tried — an issue
            # the orchestrator cannot move is the owner's call, not something to re-queue
            # on the hour forever.
            Set-AgentFailedState -IssueNumber $row.Number -FailedAt $row.Label `
                -Reason "Reconciliation gave up after $MaxReconcile attempts at $($row.Label)."
            Add-Comment -Number $row.Number -Body ("🤖❌ Stuck at **$($row.Label)** and re-entry is not working — needs you`n`n" +
                "The orchestrator found this issue idle at ``$($row.Label)`` and restarted it $MaxReconcile time(s); " +
                "each time it stalled there again. It has stopped retrying rather than re-queue every hour.`n`n" +
                "The **Attempts** section lists every attempt. Fix what you can hands-on, or comment with what " +
                "should change — your comment starts a fresh round.")
            Write-Log "  ⛔ #$($row.Number) gave up at $($row.Label) after $MaxReconcile reconciliation(s)." -Color Red
            $row | Add-Member -NotePropertyName Action -NotePropertyValue 'gave-up' -Force
            $acted.Add($row)
            continue
        }

        # Record the attempt before acting. Re-entry may crash the same way the run
        # it is replacing did; an uncounted attempt would loop forever.
        Set-ReconcileCount -IssueNumber $row.Number -State $state -Label $row.Label -Count $count

        $entered = switch ($row.Recovery) {
            'implement' { Start-ImplementRun -IssueNumber $row.Number -Reason $reason }
            'restart'   { Restart-Issue      -IssueNumber $row.Number -Reason $reason }
            default     { '' }
        }

        if ($entered) {
            Write-Log "  ▶ #$($row.Number) $($row.Label) → re-entered at $entered (attempt $count/$MaxReconcile)." -Color Green
            $row | Add-Member -NotePropertyName Action -NotePropertyValue "re-entered:$entered" -Force
        } else {
            Write-Log "  ⚠️ #$($row.Number) $($row.Label) — could not re-enter; retrying next pass." -Color Yellow
            $row | Add-Member -NotePropertyName Action -NotePropertyValue 'dispatch-failed' -Force
        }
        $acted.Add($row)
    }

    # Closed issues still carrying a state label or resting outside Shipped (#522). A
    # failed read here leaves the open issues' work above standing.
    $closed = @()
    try { $closed = @(Repair-ClosedIssues -OpenRows $rows -WhatIf:$WhatIf) }
    catch { Write-Log "  ⚠️ Could not repair the closed issues this pass: $($_.Exception.Message)" -Color Yellow }
    foreach ($row in $closed) { $acted.Add($row) }

    Write-ReconcileSummary -Rows (@($rows) + $closed) -Acted $acted.ToArray() -Mode $(if ($WhatIf) { 'survey' } else { 'actions' })
    return $acted.ToArray()
}

# ── The queue ─────────────────────────────────────────────────────────────────

# The issue the implement queue takes next: the lowest-numbered open issue labelled
# agent:backlog, or nothing. The one pick — orchestrator.yml's implement job resolves an
# unnamed run (issue 0) with it, and the drain asks it whether anything is left. A parent
# split into child issues rests at agent:split, never agent:backlog, so the queue never
# returns an issue whose children are still open (#523). One REST call: the collection
# includes pull requests, which are dropped. Throws when the list cannot be read.
function Get-NextQueuedIssue {
    $raw = gh api "repos/$KanbanRepo/issues?labels=agent:backlog&state=open&per_page=100" `
        --jq '.[] | select(.pull_request == null) | .number' 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Could not list the agent:backlog issues: $raw" }
    $numbers = @($raw | ForEach-Object { "$_".Trim() } | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ })
    if ($numbers.Count -eq 0) { return }
    return [int]($numbers | Measure-Object -Minimum).Minimum
}

# ── A split parent ────────────────────────────────────────────────────────────

# A parent the plan split into child issues (agent:split, Recovery 'children') closes
# when its last child closes (#523). Reads the children from the carrier's `children` and
# each child's state over REST. While any child is open nothing changes — no comment, no
# reconcile count. Once all are closed: agent:shipped, closed as completed, and one signal
# comment naming every child with its close reason. Returns 'closed', 'waiting' (a child is
# open), or under -WhatIf 'would-close' / 'waiting'. Throws when a child cannot be read.
function Close-SplitParent {
    param([Parameter(Mandatory)][int]$IssueNumber, [switch]$WhatIf)

    $state    = Get-IssueState -IssueNumber $IssueNumber
    $children = @(if ($state -and $state.PSObject.Properties['children']) { $state.children | Where-Object { $_ } | ForEach-Object { [int]$_ } })
    if ($children.Count -eq 0) {
        Write-Log "  ⚠️ #$IssueNumber is at agent:split but its carrier records no children — left as it is." -Color Yellow
        return 'waiting'
    }

    $read = foreach ($n in $children) {
        $raw = gh api "repos/$KanbanRepo/issues/$n" --jq '{state, state_reason, title}' 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { throw "Could not read child issue #$n of #${IssueNumber}: $($raw.Trim())" }
        $child = $raw | ConvertFrom-Json
        [pscustomobject]@{ Number = $n; State = "$($child.state)"; Reason = "$($child.state_reason)"; Title = "$($child.title)" }
    }
    if (@($read | Where-Object { $_.State -ne 'closed' }).Count -gt 0) { return 'waiting' }
    if ($WhatIf) { return 'would-close' }

    $lines = foreach ($c in $read) {
        $reason = if ($c.Reason -eq 'not_planned') { 'not planned' } else { 'completed' }
        "- #$($c.Number) — $($c.Title) ($reason)"
    }
    # Closed first: a close that fails leaves the parent at agent:split, so the next pass tries again.
    $out = gh issue close $IssueNumber --repo $KanbanRepo --reason completed 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Could not close split parent #${IssueNumber}: $($out.Trim())" }
    Set-AgentState -IssueNumber $IssueNumber -Label 'agent:shipped'
    Add-Comment -Number $IssueNumber -Body ("🤖✅ Done — every child issue of this split is closed, so this issue is closed too.`n`n" + ($lines -join "`n"))
    Write-Log "  ✅ #$IssueNumber — every child closed; split parent closed." -Color Green
    return 'closed'
}

# ── The end of an implement run ───────────────────────────────────────────────

# The drain: orchestrator.yml's last step of every implement run, whatever the run's
# outcome. A pending run in the one implement queue can be replaced by a newer one, so
# while open agent:backlog issues remain it dispatches the next implement run (issue 0
# — the oldest queued issue). A conflict or revision round whose run was replaced is
# still at agent:backlog, so it is picked up here (#518). It always ends with the
# recovery pass (Invoke-Reconciliation -AfterRun).
#
# -ResolvedIssue is the issue this run worked on. Paused on the usage limit: the drain
# stops quietly — the pause resumes later. Still at agent:backlog: the run made no
# progress, and dispatching again could loop forever, so it throws.
function Complete-ImplementRun {
    param([Parameter(Mandatory)][int]$ResolvedIssue)

    try {
        $labels = @(Get-IssueLabel -IssueNumber $ResolvedIssue)
        if ($labels -contains 'agent:paused') {
            Write-Log ("Paused on the Claude usage limit — resumes on the next orchestrator run or the hourly check; " +
                "pwsh -NoProfile -File .github/orchestrator/orchestrator.ps1 reconcile resumes it now.") -Color Yellow
            return
        }
        if ($labels -contains 'agent:backlog') {
            throw "Issue #$ResolvedIssue is still agent:backlog after the orchestrator — no progress; halting drain to avoid an infinite loop."
        }

        $next = Get-NextQueuedIssue
        if (-not $next) {
            Write-Log 'Backlog fully drained.' -Color Green
            return
        }
        Write-Log "#$next is next at agent:backlog — dispatching next drain run." -Color Cyan
        $out = gh workflow run $OrchestratorConfig.OrchestratorWorkflow --repo $KanbanRepo `
            --field stage=implement --field issue_number=0 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { throw "Could not dispatch the next drain run: $($out.Trim())" }
    } finally {
        $null = Invoke-Reconciliation -AfterRun
    }
}

# A table of every issue inspected and the verdict for each, in the GHA job
# summary. A quiet hour must be observably quiet: without this, "nothing was
# stuck" and "the job never ran" look identical in the Actions UI.
function Write-ReconcileSummary {
    param([object[]]$Rows, [object[]]$Acted, [string]$Mode = 'actions')

    $sb = [System.Text.StringBuilder]::new()
    # The hourly job surveys first (to decide whether to install the engine) and
    # then acts, so the summary carries two tables. Naming the pass keeps them from
    # reading as a contradiction.
    $null = $sb.AppendLine($(if ($Mode -eq 'survey') { '## Reconciliation — survey' } else { '## Reconciliation — actions taken' }))
    $null = $sb.AppendLine()
    if (@($Rows).Count -eq 0) {
        $null = $sb.AppendLine('No open issues.')
    } else {
        $null = $sb.AppendLine("$(@($Acted).Count) of $(@($Rows).Count) issue(s) needed reconciling (the open issues, and the closed ones repaired).")
        $null = $sb.AppendLine()
        $null = $sb.AppendLine('| Issue | State | Holder | Idle (min) | Verdict | Action |')
        $null = $sb.AppendLine('|---|---|---|---|---|---|')
        foreach ($r in $Rows) {
            $action = if ($r.PSObject.Properties['Action']) { $r.Action } else { '—' }
            $null = $sb.AppendLine("| #$($r.Number) | ``$($r.Label)`` | $($r.Holder) | $($r.IdleMinutes) | $($r.Verdict) | $action |")
        }
    }
    if ($env:GITHUB_STEP_SUMMARY) {
        $sb.ToString() | Out-File -FilePath $env:GITHUB_STEP_SUMMARY -Append -Encoding utf8
    }
    Write-Host $sb.ToString()
}
