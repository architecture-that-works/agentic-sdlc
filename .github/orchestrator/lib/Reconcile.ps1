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
    — human:decision, human:approval, agent:failed — is never touched while it really
    waits on the owner, however long it waits. That is the whole point of those states.
    Only an owner reply that nothing answered, quiet past the grace period, is taken up
    again, with the route that reply would have started (Invoke-PickUpRow, #655).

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
    implement job ask it which issue is next. When an issue closes, the issue-closed job
    starts that queue once if the close freed an agent:backlog issue it blocked
    (Start-UnblockedQueue, #652), so a freed issue does not wait for the recovery pass.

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

    # A new round of attempts. The attempt history in the carrier is kept — the
    # next implement prompt reads it, so the retry knows what already failed.
    Reset-AttemptCount -IssueNumber $IssueNumber

    if (Test-Readiness -State $state) { return Restart-ReadyIssue -IssueNumber $IssueNumber -Reason $Reason }
    return Restart-UnreadyIssue -IssueNumber $IssueNumber -Reason $Reason
}

# Decision: the ' (reason)' suffix of a restart or re-dispatch comment — '' with no reason.
function Format-ReasonSuffix {
    param([string]$Reason)
    if ($Reason) { return " ($Reason)" }
    return ''
}

# Decision: how a ready issue re-enters, from its -Labels — { Route; Comment }. Route is
# 'dispatch-implement' when it is already at agent:backlog (setting it again changes
# nothing and so starts nothing), else 'backlog' with the comment that says so.
function Get-RestartRoute {
    param([object[]]$Labels, [string]$Reason)
    if (@($Labels) -contains 'agent:backlog') {
        return [pscustomobject]@{ Route = 'dispatch-implement'; Comment = '' }
    }
    return [pscustomobject]@{ Route = 'backlog'; Comment = "· restarting from implement$(Format-ReasonSuffix -Reason $Reason)" }
}

# Refined, architected and planned. Already at agent:backlog: dispatch its implement
# run, as the hourly check does. Otherwise agent:backlog is accepted, and its label
# event starts implement → review → ship again on top of whatever the feature branch
# already holds. The labels are read only on this path.
function Restart-ReadyIssue {
    param([int]$IssueNumber, [string]$Reason)

    $route = Get-RestartRoute -Labels @(Get-IssueLabel -IssueNumber $IssueNumber) -Reason $Reason
    if ($route.Route -eq 'dispatch-implement') {
        return Start-ImplementRun -IssueNumber $IssueNumber -Reason $Reason
    }
    Set-AgentState -IssueNumber $IssueNumber -Label 'agent:backlog'
    Add-Comment -Number $IssueNumber -Body $route.Comment
    return 'implement'
}

# Not ready: refine → architect → plan has to run before agent:backlog can be
# granted. Clear any stale state label first — a refine run starts only from
# the labels StartsRun allows (Test-RunMayStart), and from none.
function Restart-UnreadyIssue {
    param([int]$IssueNumber, [string]$Reason)

    Clear-StateLabels -IssueNumber $IssueNumber
    $out = gh workflow run $OrchestratorConfig.OrchestratorWorkflow --repo $KanbanRepo `
        --field stage=refine --field issue_number=$IssueNumber 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Log "  ⚠️ Could not dispatch refine for #${IssueNumber}: $($out.Trim())" -Color Yellow
        return ''
    }
    Add-Comment -Number $IssueNumber -Body "· restarting refine$(Format-ReasonSuffix -Reason $Reason)"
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

# Decision: the error notes of a failed run — the carrier's failed_at and failed_reason,
# then each of -Comments (the last 🤖❌ comments) cut to 1500 characters, joined by
# '---'; or '(no error notes recorded)' when there are none.
function Format-ErrorNotes {
    param([object]$State, [object[]]$Comments)
    $notes = @()
    if ($State -and $State.PSObject.Properties['failed_at'] -and $State.failed_at) { $notes += "Failed at: $($State.failed_at)" }
    if ($State -and $State.PSObject.Properties['failed_reason'] -and $State.failed_reason) { $notes += "Reason: $($State.failed_reason)" }
    foreach ($c in $Comments) {
        $notes += $(if ($c.Length -gt 1500) { $c.Substring(0, 1497) + '...' } else { $c })
    }
    if ($notes.Count -gt 0) { return $notes -join "`n---`n" }
    return '(no error notes recorded)'
}

# Decision: -Text as one fenced text block. The notes hold 🤖❌ comments with code
# blocks of their own: the fence is one backtick longer than the longest run of
# backticks inside, and at least three, so the notes stay one block (#430).
function Format-NotesBlock {
    param([string]$Text)
    $longest = (@([regex]::Matches($Text, '`+') | ForEach-Object { $_.Length }) + 2 | Measure-Object -Maximum).Maximum
    $fence   = '`' * ($longest + 1)
    return "${fence}text`n$Text`n$fence"
}

# Decision: whether the carrier already records a 'refine from agent:failed' re-entry.
function Test-EarlierReEntry {
    param([object]$State)
    $earlier = @($State.transitions | Where-Object { $_ -and $_.PSObject.Properties['reason'] -and $_.reason -eq $KanbanFailedReEntry })
    return $earlier.Count -gt 0
}

# Decision: what a refine run that finds agent:failed does — { Route; NotesBlock; Record;
# Transitions }. Route is 'decide' (an earlier re-entry exists: the owner decides) or
# 're-enter'. Record says whether there is a carrier to record the re-entry in;
# Transitions is then its transitions with the new entry, stamped with -Runtime and
# -Timestamp. Lanes as the carrier names them: agent:failed rests in the Backlog lane.
function Get-FailedReEntry {
    param([object]$State, [object[]]$Comments, [string]$Runtime, [string]$Timestamp)

    $notesText  = Format-ErrorNotes -State $State -Comments $Comments
    $notesBlock = Format-NotesBlock -Text $notesText
    if (Test-EarlierReEntry -State $State) {
        return [pscustomobject]@{ Route = 'decide'; NotesBlock = $notesBlock; Record = $false; Transitions = $null }
    }
    if (-not $State) {
        return [pscustomobject]@{ Route = 're-enter'; NotesBlock = $notesBlock; Record = $false; Transitions = $null }
    }
    $entry = [pscustomobject]@{
        from      = 'backlog'
        to        = 'backlog'
        reason    = $KanbanFailedReEntry
        notes     = $notesText
        runtime   = $Runtime
        timestamp = $Timestamp
    }
    return [pscustomobject]@{
        Route       = 're-enter'
        NotesBlock  = $notesBlock
        Record      = $true
        Transitions = @(@($State.transitions | Where-Object { $_ }) + $entry)
    }
}

function Restart-FailedIssue {
    param([Parameter(Mandatory)][int]$IssueNumber)

    $state    = Get-IssueState -IssueNumber $IssueNumber
    $comments = @(Get-SignalComments -IssueNumber $IssueNumber -Prefix '🤖❌' | Select-Object -Last 3)
    $plan     = Get-FailedReEntry -State $state -Comments $comments -Runtime (Get-RuntimeName) `
        -Timestamp ((Get-Date).ToUniversalTime().ToString('o'))
    $notesBlock = $plan.NotesBlock

    if ($plan.Route -eq 'decide') {
        Submit-OwnerHandover -IssueNumber $IssueNumber -Label 'human:decision' -Body ("🤖⏸ Needs your decision — this issue failed again after refine was already triggered from agent:failed, so it is not restarted.`n`n" +
            "Error notes:`n`n$notesBlock`n`nComment on this issue with what should change; your comment starts refine again.")
        Write-Log "⏸ Issue #$IssueNumber failed again after a re-entry from agent:failed — waiting on the owner." -Color Yellow
        return ''
    }

    if ($plan.Record) {
        $state | Add-Member -NotePropertyName transitions -NotePropertyValue $plan.Transitions -Force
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
    Add-Comment -Number $IssueNumber -Body "· re-dispatching implement$(Format-ReasonSuffix -Reason $Reason)"
    return 'implement'
}

# The revise route: the owner's change request on a pull request held at human:approval.
# The comment router calls it for an owner comment, and the recovery pass for a reply
# nothing answered. The pull request is found by the branch rule (Get-IssuePR), not the
# title: a renamed issue still finds the PR that pr-resolve routed its feedback from.
# Queued at agent:backlog: its label event starts the implement run, and the hold moves
# into the carrier (approval_required), so ship holds the PR again. A pending run the
# queue replaces leaves the issue at agent:backlog, where the drain picks it up (#518).
# Returns $true when the revision was queued, $false when the issue has no open PR.
function Start-Revision {
    param([Parameter(Mandatory)][int]$IssueNumber)

    if ((Get-IssuePR -IssueNumber $IssueNumber) -eq 0) {
        Add-Comment -Number $IssueNumber -Body "· no open PR found for this issue — comment noted, but no revision started"
        return $false
    }
    Set-AgentState -IssueNumber $IssueNumber -Label 'agent:backlog'
    Add-Comment -Number $IssueNumber -Body "· revision queued at agent:backlog — the implement run will pick up the owner's change request"
    return $true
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
    if (-not (Test-ClosedIssue -Issue $issue)) { return }
    return Complete-UnmergedClose -IssueNumber $IssueNumber -Issue $issue -MergedIssues $MergedIssues -WhatIf:$WhatIf
}

# Decision: whether the issue read is a closed issue — not open, and not a pull request.
function Test-ClosedIssue {
    param([object]$Issue)
    return $Issue.state -eq 'closed' -and -not $Issue.pull_request
}

# Decision: whether -IssueNumber is among -Merged, the issues whose feature branch merged.
function Test-MergedClose {
    param([int]$IssueNumber, [object]$Merged)
    return @($Merged) -contains $IssueNumber
}

# Decision: GitHub's close reason -StateReason in words ($KanbanCloseReasons), else -Default.
function Get-CloseReasonWords {
    param([string]$StateReason, [string]$Default)
    if ($KanbanCloseReasons.ContainsKey($StateReason)) { return $KanbanCloseReasons[$StateReason] }
    return $Default
}

# Decision: what to read next about a closed issue, given whether it is on the board.
# 'leave' — it never entered the orchestrator's flow (no state label, not on the
# board); 'check-shipped' — on the board, so its lane is read; 'check-note' — only
# whether it has a close note is left to read.
function Get-ClosedIssueRoute {
    param([object]$Issue, [bool]$OnBoard)
    $labels = @(Select-StateLabels -Labels $Issue.labels)
    if ($labels.Count -eq 0 -and -not $OnBoard) { return 'leave' }
    if ($OnBoard) { return 'check-shipped' }
    return 'check-note'
}

# Decision: what to do with a closed issue once everything about it is read —
# { Action; MoveToShipped; PostNote; Note; Row }. Action is 'leave' (already clean: no
# state label, in Shipped or off the board, with a close note), 'would-clear' under
# -WhatIf, or 'clear'. -Status is its board lane, read only when it is on the board.
function Get-ClosedIssuePlan {
    param([int]$IssueNumber, [object]$Issue, [bool]$OnBoard, [object]$Status, [bool]$Noted, [bool]$WhatIf)

    $labels  = @(Select-StateLabels -Labels $Issue.labels)
    $shipped = $OnBoard -and $Status -eq 'Shipped'
    if ($labels.Count -eq 0 -and (-not $OnBoard -or $shipped) -and $Noted) {
        return [pscustomobject]@{ Action = 'leave'; MoveToShipped = $false; PostNote = $false; Note = ''; Row = $null }
    }

    $row = [pscustomobject]@{
        Number      = $IssueNumber
        Label       = if ($labels.Count -gt 0) { $labels -join ', ' } else { '(none)' }
        Holder      = 'none'
        Recovery    = 'none'
        IdleMinutes = '—'
        Verdict     = 'closed'
        Action      = 'would-close-clear'
    }
    $note = if (-not $Noted) {
        Format-CloseNote -Reason (Get-CloseReasonWords -StateReason "$($Issue.state_reason)" -Default 'none given') -ClosedBy "$($Issue.closed_by)"
    } else { '' }
    return [pscustomobject]@{
        Action        = if ($WhatIf) { 'would-clear' } else { 'clear' }
        MoveToShipped = $OnBoard -and -not $shipped
        PostNote      = -not $Noted
        Note          = $note
        Row           = $row
    }
}

# A closed issue's first stage: one whose feature branch merged is the pr-closed job's.
# The merged issues are read only when the caller did not pass them.
function Complete-UnmergedClose {
    param([int]$IssueNumber, [object]$Issue, [object]$MergedIssues, [switch]$WhatIf)

    if ($null -eq $MergedIssues) { $MergedIssues = @(Get-MergedFeatureIssues) }
    if (Test-MergedClose -IssueNumber $IssueNumber -Merged $MergedIssues) {
        Write-Log "  #$IssueNumber closed with a merged pull request — the pr-closed job ships it." -Color DarkGray
        return
    }
    return Complete-TrackedClose -IssueNumber $IssueNumber -Issue $Issue -WhatIf:$WhatIf
}

# A closed issue's second stage: whether it is on the board (no board configured reads
# as off it), and so whether it entered the orchestrator's flow at all.
function Complete-TrackedClose {
    param([int]$IssueNumber, [object]$Issue, [switch]$WhatIf)

    $onBoard = (Get-BoardSettings).ProjectNumber -gt 0 -and [bool](Get-ProjectItemId -IssueNumber $IssueNumber)
    $route   = Get-ClosedIssueRoute -Issue $Issue -OnBoard $onBoard
    if ($route -eq 'leave') { return }
    return Complete-StrayClose -IssueNumber $IssueNumber -Issue $Issue -OnBoard $onBoard -Route $route -WhatIf:$WhatIf
}

# A closed issue's last stage: its lane (only on the board) and its close note are read,
# then it is cleared, moved to Shipped and noted as the plan says.
function Complete-StrayClose {
    param([int]$IssueNumber, [object]$Issue, [bool]$OnBoard, [string]$Route, [switch]$WhatIf)

    $status = if ($Route -eq 'check-shipped') { Get-ProjectStatus -IssueNumber $IssueNumber } else { $null }
    $noted  = Test-CloseNote -IssueNumber $IssueNumber
    $plan   = Get-ClosedIssuePlan -IssueNumber $IssueNumber -Issue $Issue -OnBoard $OnBoard -Status $status -Noted $noted -WhatIf $WhatIf.IsPresent
    if ($plan.Action -eq 'leave') { return }

    $row = $plan.Row
    if ($plan.Action -eq 'would-clear') {
        Write-Log "  [WhatIf] #$IssueNumber closed at $($row.Label) — would clear it and move it to Shipped." -Color DarkGray
        return $row
    }

    Clear-StateLabels -IssueNumber $IssueNumber
    if ($plan.MoveToShipped) {
        Move-ToLane -IssueNumber $IssueNumber -OptionId (Get-LaneOptionId -LaneName 'Shipped') -LaneName 'Shipped'
    }
    if ($plan.PostNote) {
        Add-Comment -Number $IssueNumber -Body $plan.Note
    }
    Write-Log "  ⏹ #$IssueNumber closed without a merge — labels cleared, Shipped lane." -Color Green
    $row.Action = 'closed-cleared'
    return $row
}

# Decision: the `gh issue close` arguments for -CloseReason, a key of $KanbanCloseReasons
# given to gh in its words (`not planned`), with --duplicate-of when -DuplicateOf names an
# issue. Throws on any other reason.
function Get-CloseArguments {
    param([int]$IssueNumber, [string]$Repo, [string]$CloseReason, [int]$DuplicateOf = 0)
    if (-not $KanbanCloseReasons.ContainsKey($CloseReason)) {
        throw "Close-WithoutMerge: '$CloseReason' is not a close reason — the list is `$KanbanCloseReasons in lib/GitHub.ps1."
    }
    $ghArgs = @('issue', 'close', "$IssueNumber", '--repo', $Repo, '--reason', $KanbanCloseReasons[$CloseReason])
    if ($DuplicateOf -gt 0) { $ghArgs += @('--duplicate-of', "$DuplicateOf") }
    return $ghArgs
}

# The orchestrator's own close of an issue that needs no pull request: the close note
# with its own -Reason, posted before the close so the closed event finds it, then the
# close itself and the same clean-up as any closed issue. A retry after a failed close
# finds the note already there and posts no second one. Once the issue is closed the
# clean-up never fails the caller: the closed event and reconciliation both repair it.
# -CloseReason is GitHub's close reason, a key of $KanbanCloseReasons: completed (the
# default), not_planned or duplicate; -DuplicateOf names the issue a duplicate is folded into.
function Close-WithoutMerge {
    param(
        [Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][string]$Reason,
        [string]$CloseReason = 'completed', [int]$DuplicateOf = 0
    )
    $ghArgs = Get-CloseArguments -IssueNumber $IssueNumber -Repo $KanbanRepo -CloseReason $CloseReason -DuplicateOf $DuplicateOf
    if (-not (Test-CloseNote -IssueNumber $IssueNumber)) {
        Add-Comment -Number $IssueNumber -Body (Format-CloseNote -Reason $Reason -ClosedBy 'the orchestrator')
    }
    $out = gh @ghArgs 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Could not close issue #${IssueNumber}: $($out.Trim())" }
    try { $null = Complete-ClosedIssue -IssueNumber $IssueNumber }
    catch { Write-Log "  ⚠️ #$IssueNumber closed; its clean-up is left to the closed event: $($_.Exception.Message)" -Color Yellow }
}

# The closed issues reconciliation repairs: every closed issue that carries a state
# label (one REST list per label of $StateLabels), and every closed issue of this
# repository whose card rests outside Shipped (one REST listing of the board,
# Get-ClosedStrayBoardItems, its archived cards and non-issues dropped). A board listing
# that fails is skipped (warned) and the label half still stands. Complete-ClosedIssue
# reads each again and decides; an issue it repaired drops out of these lists, so the
# pass converges.
function Get-ClosedStrayIssue {
    $found = [System.Collections.Generic.SortedSet[int]]::new()
    foreach ($label in $StateLabels.Keys) {
        $raw = gh api --paginate "repos/$KanbanRepo/issues?state=closed&labels=$([uri]::EscapeDataString($label))&per_page=100" `
            --jq '.[] | select(.pull_request == null) | .number' 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { throw "Could not list the closed issues at ${label}: $($raw.Trim())" }
        foreach ($n in @($raw -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^\d+$' })) { $null = $found.Add([int]$n) }
    }
    if ((Get-BoardSettings).ProjectNumber -gt 0) {
        $items = Get-ClosedStrayBoardItems
        if ($null -ne $items) {
            foreach ($n in @(Select-ClosedStrayNumber -Items @($items))) { $null = $found.Add([int]$n) }
        }
    }
    return @($found)
}

# The closed-issue half of a reconciliation pass: each stray closed issue through
# Complete-ClosedIssue, never re-entered and never counted against MaxReconcile. The
# issues whose feature branch merged are read once, and only when there is a stray. One
# issue that fails is logged and does not stop the others. Returns the rows it acted on.
function Repair-ClosedIssues {
    param([switch]$WhatIf)

    $stray = @(Get-ClosedStrayIssue)
    if ($stray.Count -eq 0) { return }
    $merged = @(Get-MergedFeatureIssues)
    foreach ($n in @(Select-UnmergedStray -Stray $stray -Merged $merged)) {
        try { Complete-ClosedIssue -IssueNumber $n -MergedIssues $merged -WhatIf:$WhatIf }
        catch { Write-Log "  ⚠️ Closed issue #$n not repaired this pass: $($_.Exception.Message)" -Color Yellow }
    }
}

# Decision: the stray closed issues left to repair — -Stray without the -Merged ones,
# whose merged feature branch the pr-closed job ships.
function Select-UnmergedStray {
    param([object[]]$Stray, [object[]]$Merged)
    return @($Stray | Where-Object { $Merged -notcontains $_ })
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
    $reading = Get-LivenessReading -Raw $raw
    if ($reading -eq 'unreadable') {
        Write-Log "  ⚠️ Unexpected run count '$($raw.Trim())' — assuming the orchestrator is busy." -Color Yellow
        return $true
    }
    return $reading -eq 'busy'
}

# Decision: the live-run count gh printed, read — 'busy' (one or more runs not
# completed), 'idle' (none) or 'unreadable' (not a number).
function Get-LivenessReading {
    param([string]$Raw)
    $count = 0
    if (-not [int]::TryParse($Raw.Trim(), [ref]$count)) { return 'unreadable' }
    if ($count -gt 0) { return 'busy' }
    return 'idle'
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
    ConvertFrom-CancelledRunList -Raw $raw
}

# Decision: the cancelled runs in gh's JSON lines -Raw, each with the issue its name
# gives: { Id; Issue }. A run whose name names no issue (or issue 0, a drain) is left out.
function ConvertFrom-CancelledRunList {
    param([string]$Raw)
    foreach ($line in @($Raw -split '\r?\n' | Where-Object { $_.Trim().StartsWith('{') })) {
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

    $StuckAfterMinutes = $OrchestratorConfig.StuckAfterMinutes
    $open = @{}
    foreach ($r in @($Rows)) { $open[[int]$r.Number] = $r }
    foreach ($run in @(Get-CancelledImplementRuns)) {
        $row = $open[$run.Issue]
        if (-not $row) { continue }
        Send-CancelledRunSignal -Run $run -Row $row -StuckAfterMinutes $StuckAfterMinutes
    }
}

# Decision: the 🤖⏹ comment for cancelled -Run on the issue of open -Row, saying what
# happens next by its label and holder — or nothing when one of -Comments (its 🤖⏹
# comments) already names the run id.
function Get-CancelledRunSignal {
    param([object]$Run, [object]$Row, [object[]]$Comments, $StuckAfterMinutes)

    $named = @($Comments | Where-Object { $_ -match "\b$($Run.Id)\b" })
    if ($named.Count -gt 0) { return $null }

    $next = if ($Row.Label -eq 'agent:backlog') {
        'It is still queued at `agent:backlog`: the drain at the end of the running implement run starts it again.'
    } elseif ($Row.Holder -eq 'human') {
        "It is at ``$($Row.Label)``, which a person holds, so nothing queues it again — it is left to you."
    } else {
        "It is at ``$($Row.Label)``: the recovery pass re-enters it once nothing has worked on it for $StuckAfterMinutes min."
    }
    return "🤖⏹ Implement run $($Run.Id) was cancelled before it started (a newer run replaced it in the queue)`n`n$next"
}

# One cancelled run's signal: its issue's 🤖⏹ comments are read, and the comment
# Get-CancelledRunSignal returns is posted.
function Send-CancelledRunSignal {
    param([object]$Run, [object]$Row, $StuckAfterMinutes)

    $comments = @(Get-SignalComments -IssueNumber $Run.Issue -Prefix '🤖⏹')
    $body     = Get-CancelledRunSignal -Run $Run -Row $Row -Comments $comments -StuckAfterMinutes $StuckAfterMinutes
    if (-not $body) { return }
    Add-Comment -Number $Run.Issue -Body $body
    Write-Log "  ⏹ #$($Run.Issue) — implement run $($Run.Id) was cancelled; signalled." -Color Yellow
}

# ── Survey ────────────────────────────────────────────────────────────────────

# Every open issue with the hourly check's verdict for each. One REST call for the whole
# repository, retried on any failure (Invoke-GhRetry): `gh issue list` goes through GraphQL and the orchestrator is
# GraphQL-bound. The REST /issues collection includes pull requests, so
# anything carrying .pull_request is dropped.
#
# Verdicts:
#   split   a parent tracked by its child issues (Recovery 'children') — never re-entered
#           or counted; Close-SplitParent closes it once every child is closed
#   held    a human owes the next move, touched inside the grace period — not read
#   pickup  a human-held label quiet past the grace period: its comments are read, and
#           only an owner reply nothing answered is taken up again (Invoke-PickUpRow);
#           an issue that really waits on the owner is never touched, however long it waits
#   done    terminal (agent:shipped) — nothing is owed
#   paused  the usage-limit path owns it; Resume-PausedIssues decides when it is due
#   blocked an agent:backlog issue with an open "blocked by" issue — its build waits; never
#           dispatched or counted; judged as before once the last blocker closes
#   fresh   agent-held, but touched inside the grace period — assume a live runner
#   stuck   agent-held and silent past the grace period — no runner is on it
function Get-StuckIssue {
    param([datetime]$Now = (Get-Date).ToUniversalTime())
    $StuckAfterMinutes = $OrchestratorConfig.StuckAfterMinutes

    $raw = Invoke-GhRetry -Description 'listing open issues for the recovery pass' -Block {
        gh api "repos/$KanbanRepo/issues?state=open&per_page=100" `
            --jq '.[] | select(.pull_request == null) | {n: .number, u: .updated_at, l: [.labels[].name], b: (.issue_dependencies_summary.blocked_by // 0)} | @json' 2>&1 | Out-String
    }
    if ($LASTEXITCODE -ne 0) { throw "Could not list open issues: $($raw.Trim())" }

    return ConvertFrom-OpenIssueList -Raw $raw -Now $Now -StuckAfterMinutes $StuckAfterMinutes
}

# Decision: the survey's rows for gh's JSON lines -Raw ({n, u, l} per open issue), one
# verdict each (Get-StuckVerdict) at -Now.
function ConvertFrom-OpenIssueList {
    param([string]$Raw, [datetime]$Now, $StuckAfterMinutes)

    $rows = [System.Collections.Generic.List[pscustomobject]]::new()
    foreach ($line in @($Raw -split '\r?\n' | Where-Object { $_.Trim().StartsWith('{') })) {
        $issue = $line | ConvertFrom-Json
        $rows.Add((Get-StuckVerdict -Number ([int]$issue.n) -Labels $issue.l -UpdatedAt $issue.u -Now $Now -StuckAfterMinutes $StuckAfterMinutes -BlockedBy ([int]$issue.b)))
    }
    return $rows.ToArray()
}

# Decision: the hourly check's verdict for one open issue — { Number; Label; Holder;
# Recovery; IdleMinutes; Verdict } — from its -Labels and -UpdatedAt at -Now, with
# -StuckAfterMinutes as the grace period.
function Get-StuckVerdict {
    param([int]$Number, [object]$Labels, [object]$UpdatedAt, [datetime]$Now, $StuckAfterMinutes, [int]$BlockedBy = 0)

    # An issue carries exactly one state label; take the first in
    # $StateLabels order so a transient double-label is still decided, never skipped.
    $label = @(Select-StateLabels -Labels $Labels)[0]
    $idle  = [int]($Now - ([datetime]$UpdatedAt).ToUniversalTime()).TotalMinutes

    # No state label means refine has not claimed the issue yet. That is the
    # agent's move — a new issue is refined on its `opened` event — so a silent
    # unlabelled issue is a refine job that died before it could label anything.
    $holder   = if ($label) { $StateLabels[$label].Holder   } else { 'agent'   }
    $recovery = if ($label) { $StateLabels[$label].Recovery } else { 'restart' }

    $verdict = if     ($recovery -eq 'children')  { 'split'  }
               elseif ($holder -eq 'human')       { if ($idle -lt $StuckAfterMinutes) { 'held' } else { 'pickup' } }
               elseif ($holder -eq 'none')        { 'done'   }
               elseif ($recovery -eq 'resume')    { 'paused' }
               elseif ($label -eq 'agent:backlog' -and (Test-IssueBlocked -Summary ([pscustomobject]@{ blocked_by = $BlockedBy }))) { 'blocked' }
               elseif ($idle -lt $StuckAfterMinutes) { 'fresh' }
               else                               { 'stuck'  }

    return [pscustomobject]@{
        Number      = $Number
        Label       = if ($label) { $label } else { '(none)' }
        Holder      = $holder
        Recovery    = $recovery
        IdleMinutes = $idle
        Verdict     = $verdict
    }
}

# ── The hourly pass ───────────────────────────────────────────────────────────

# Decision: how many times this issue has been reconciled at its current state. The count
# lives in the carrier beside the attempt history, and resets whenever the issue
# reaches a different state — progress, however small, earns a fresh budget. A pick-up
# counts per owner reply (-Reply, its time): the count starts again for a different
# reply, since an answered reply is progress. A carrier without reconciled_reply (from
# before #655) reads as 0 for any reply.
function Get-ReconcileCount {
    param([pscustomobject]$State, [string]$Label, [object]$Reply = $null)
    if (-not $State) { return 0 }
    if ($Reply) {
        $was = if ($State.PSObject.Properties['reconciled_reply']) { $State.reconciled_reply } else { $null }
        if (-not $was -or (ConvertTo-UtcTime -Value $was) -ne (ConvertTo-UtcTime -Value $Reply)) { return 0 }
    } else {
        $at = if ($State.PSObject.Properties['reconciled_from']) { "$($State.reconciled_from)" } else { '' }
        if ($at -ne $Label) { return 0 }
    }
    if ($State.PSObject.Properties['reconcile_count']) { return [int]$State.reconcile_count }
    return 0
}

# Records the count in the carrier: the state it was counted at, and the reply it was
# counted for ('' for a stuck state).
function Set-ReconcileCount {
    param([int]$IssueNumber, [pscustomobject]$State, [string]$Label, [int]$Count, [object]$Reply = $null)
    if (-not $State) { return }
    $replyAt = if ($Reply) { (ConvertTo-UtcTime -Value $Reply).ToString('o') } else { '' }
    $State | Add-Member -NotePropertyName reconcile_count  -NotePropertyValue $Count -Force
    $State | Add-Member -NotePropertyName reconciled_from  -NotePropertyValue $Label -Force
    $State | Add-Member -NotePropertyName reconciled_reply -NotePropertyValue $replyAt -Force
    $State | Add-Member -NotePropertyName reconciled_at    -NotePropertyValue ((Get-Date).ToUniversalTime().ToString('o')) -Force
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
# and a failure in it is logged and never fails the run it ends. When its list of open
# issues runs out of attempts it returns one row { Failed = $true; Error } and never
# comments — the drain tells the owner (#630); any later failure returns nothing.
function Invoke-Reconciliation {
    param([switch]$WhatIf, [switch]$AfterRun)

    if ($AfterRun) {
        try { $rows = @(Get-StuckIssue) }
        catch {
            Write-Log "  ⚠️ The recovery pass after this run failed: $($_.Exception.Message)" -Color Yellow
            return [pscustomobject]@{ Failed = $true; Error = $_.Exception.Message }
        }
        try { return Invoke-ReconcilePass -Rows $rows }
        catch {
            Write-Log "  ⚠️ The recovery pass after this run failed: $($_.Exception.Message)" -Color Yellow
            return @()
        }
    }
    return Invoke-ReconcilePass -WhatIf:$WhatIf -ResumePaused
}

# -Rows is the survey (Get-StuckIssue) when the caller read it already.
function Invoke-ReconcilePass {
    param([switch]$WhatIf, [switch]$ResumePaused, [object[]]$Rows)

    $StuckAfterMinutes = $OrchestratorConfig.StuckAfterMinutes
    $MaxReconcile      = $OrchestratorConfig.MaxReconcile

    $rows = @(if ($PSBoundParameters.ContainsKey('Rows')) { $Rows } else { Get-StuckIssue })
    Write-Log "⚖ Reconciliation — $($rows.Count) open issue(s); stuck after ${StuckAfterMinutes}m, cap $MaxReconcile." -Color Cyan

    # A cancelled implement run cannot say so itself: name it on its issue. One failed
    # read of the runs does not stop the re-entries below.
    if (-not $WhatIf) {
        try { Send-CancelledRunSignals -Rows $rows }
        catch { Write-Log "  ⚠️ Could not report cancelled implement runs: $($_.Exception.Message)" -Color Yellow }
    }

    # agent:paused has its own time gate (the engine's reported reset time), which
    # Resume-PausedIssues owns. The hourly check only decides that it should run. A
    # failure there leaves the re-entries below standing.
    try { Invoke-PausedResume -Rows $rows -ResumePaused:$ResumePaused -WhatIf:$WhatIf }
    catch { Write-Log "  ⚠️ Could not resume the paused issues this pass: $($_.Exception.Message)" -Color Yellow }

    $acted = [System.Collections.Generic.List[pscustomobject]]::new()

    # A split parent closes once its last child is closed (#523). One that still waits on
    # a child is not acted on, so a quiet hour installs no engine for it.
    foreach ($row in @($rows | Where-Object { $_.Verdict -eq 'split' })) {
        foreach ($done in @(Invoke-SplitRow -Row $row -WhatIf:$WhatIf)) { $acted.Add($done) }
    }

    $stuck = @($rows | Where-Object { $_.Verdict -eq 'stuck' })
    $busy  = Get-PassBusy -Stuck $stuck

    # The stuck rows, then the held rows quiet past the grace period. Each in its own
    # catch: one issue that fails is logged, recorded on its row, and does not stop the others.
    foreach ($row in @($stuck) + @($rows | Where-Object { $_.Verdict -eq 'pickup' })) {
        $done = try {
            if ($row.Verdict -eq 'stuck') { Invoke-StuckRow -Row $row -Busy $busy -MaxReconcile $MaxReconcile -WhatIf:$WhatIf }
            else { Invoke-PickUpRow -Row $row -MaxReconcile $MaxReconcile -StuckAfterMinutes $StuckAfterMinutes -WhatIf:$WhatIf }
        } catch {
            Write-Log "  ⚠️ #$($row.Number) $($row.Label) — not handled this pass: $($_.Exception.Message)" -Color Yellow
            $row | Add-Member -NotePropertyName Action -NotePropertyValue 'failed' -Force
            $row
        }
        foreach ($d in @($done | Where-Object { $_ })) { $acted.Add($d) }
    }

    # Closed issues still carrying a state label or resting outside Shipped (#522). A
    # failed read here leaves the open issues' work above standing.
    $closed = @()
    try { $closed = @(Repair-ClosedIssues -WhatIf:$WhatIf) }
    catch { Write-Log "  ⚠️ Could not repair the closed issues this pass: $($_.Exception.Message)" -Color Yellow }
    foreach ($row in $closed) { $acted.Add($row) }

    Write-ReconcileSummary -Rows (@($rows) + $closed) -Acted $acted.ToArray() -Mode $(if ($WhatIf) { 'survey' } else { 'actions' })
    return $acted.ToArray()
}

# Decision: whether the pass resumes the paused issues — one of -Rows is paused, the
# pass resumes (-ResumePaused) and changes things (not -WhatIf).
function Test-ResumeDue {
    param([object[]]$Rows, [bool]$ResumePaused, [bool]$WhatIf)
    $paused = @($Rows | Where-Object { $_.Verdict -eq 'paused' })
    return $paused.Count -gt 0 -and $ResumePaused -and -not $WhatIf
}

function Invoke-PausedResume {
    param([object[]]$Rows, [switch]$ResumePaused, [switch]$WhatIf)
    if (Test-ResumeDue -Rows $Rows -ResumePaused $ResumePaused.IsPresent -WhatIf $WhatIf.IsPresent) { Resume-PausedIssues }
}

# Decision: the Action of a split row, from what Close-SplitParent returned — nothing
# while a child is open ('waiting'), else 'would-close-split' under -WhatIf or 'closed-split'.
function Get-SplitRowAction {
    param([string]$Closed, [bool]$WhatIf)
    if ($Closed -eq 'waiting') { return $null }
    if ($WhatIf) { return 'would-close-split' }
    return 'closed-split'
}

# One split row of the pass: its parent closed when every child is, the row returned
# with its Action, or nothing while it waits. A failed read retries next pass.
function Invoke-SplitRow {
    param([object]$Row, [switch]$WhatIf)

    $closed = try { Close-SplitParent -IssueNumber $Row.Number -WhatIf:$WhatIf }
              catch { Write-Log "  ⚠️ #$($Row.Number) agent:split — $($_.Exception.Message); retrying next pass." -Color Yellow; 'waiting' }
    $action = Get-SplitRowAction -Closed $closed -WhatIf $WhatIf.IsPresent
    if (-not $action) { return }
    $Row | Add-Member -NotePropertyName Action -NotePropertyValue $action -Force
    return $Row
}

# Decision: whether the pass needs a liveness check — one of the stuck -Rows is an
# in-flight state (Recovery 'restart' with a real label). agent:backlog and an unlabelled
# issue are dispatched either way, because both entry points queue behind live work
# rather than racing it (the implement-ship group is serial; refine's group is per issue).
function Test-LivenessNeeded {
    param([object[]]$Rows)
    return @($Rows | Where-Object { $_.Recovery -eq 'restart' -and $_.Label -ne '(none)' }).Count -gt 0
}

# One liveness check for the whole pass, and only when an in-flight state is actually
# in question. Returns whether an orchestrator run is live.
function Get-PassBusy {
    param([object[]]$Stuck)

    if (-not (Test-LivenessNeeded -Rows $Stuck)) { return $false }
    $busy = Test-OrchestratorBusy
    if ($busy) { Write-Log "  ⏳ An orchestrator run is live — leaving in-flight states to it this pass." -Color DarkGray }
    return $busy
}

# Decision: whether a stuck row waits for the live run — 'deferred' when a run is live
# (-Busy) and the row is an in-flight state, else ''. A live run owns the in-flight
# states. Deferring costs nothing — the next pass is an hour away — and must not spend
# the issue's re-entry budget, or a long legitimate run would exhaust it and fail a
# healthy issue.
function Get-StuckRowDeferral {
    param([object]$Row, [bool]$Busy)
    if ($Busy -and $Row.Recovery -eq 'restart' -and $Row.Label -ne '(none)') { return 'deferred' }
    return ''
}

# One stuck row of the pass: deferred while a run is live, otherwise re-entered
# (Invoke-StuckRowReEntry). Returns the row with its Action.
function Invoke-StuckRow {
    param([object]$Row, [bool]$Busy, $MaxReconcile, [switch]$WhatIf)

    if ((Get-StuckRowDeferral -Row $Row -Busy $Busy) -eq 'deferred') {
        Write-Log "  ⏸ #$($Row.Number) $($Row.Label) — a run is live; deferred to the next pass." -Color DarkGray
        $Row | Add-Member -NotePropertyName Action -NotePropertyValue 'deferred' -Force
        return $Row
    }
    return Invoke-StuckRowReEntry -Row $Row -MaxReconcile $MaxReconcile -WhatIf:$WhatIf
}

# Decision: what the pass does with a stuck row whose carrier is -State — { Count; Kind;
# Action; Reason }. Count is this attempt (Get-ReconcileCount + 1). Kind is 'report'
# under -WhatIf (Action 'would-give-up' past -MaxReconcile, else 'would-<recovery>'),
# else 'give-up' past the cap (Action 'gave-up') or 're-enter'. The -WhatIf report is
# decided before the cap is applied, so it names the decision the real pass would take —
# including giving up — rather than always predicting a re-entry. -Reply is the time of
# the unanswered owner reply a pick-up row takes up: counted per reply, reported as
# 'would-pick-up'.
function Get-StuckRowAction {
    param([object]$Row, [object]$State, $MaxReconcile, [bool]$WhatIf, [object]$Reply = $null)

    $count  = (Get-ReconcileCount -State $State -Label $Row.Label -Reply $Reply) + 1
    $reason = if ($Reply) { "owner reply" } else { "no activity for $($Row.IdleMinutes) min at $($Row.Label)" }
    if ($WhatIf) {
        $would = if ($count -gt $MaxReconcile) { 'would-give-up' } elseif ($Reply) { 'would-pick-up' } else { "would-$($Row.Recovery)" }
        return [pscustomobject]@{ Count = $count; Kind = 'report'; Action = $would; Reason = $reason }
    }
    if ($count -gt $MaxReconcile) {
        return [pscustomobject]@{ Count = $count; Kind = 'give-up'; Action = 'gave-up'; Reason = $reason }
    }
    return [pscustomobject]@{ Count = $count; Kind = 're-enter'; Action = ''; Reason = $reason }
}

# A stuck row that is not deferred: its carrier is read only now, then it is reported
# (-WhatIf), handed to the owner past the cap, or counted and re-entered.
function Invoke-StuckRowReEntry {
    param([object]$Row, $MaxReconcile, [switch]$WhatIf)

    $state = Get-IssueState -IssueNumber $Row.Number
    $plan  = Get-StuckRowAction -Row $Row -State $state -MaxReconcile $MaxReconcile -WhatIf $WhatIf.IsPresent
    $count = $plan.Count

    if ($plan.Kind -eq 'report') {
        Write-Log "  [WhatIf] #$($Row.Number) $($Row.Label) — $($plan.Action) (attempt $count/$MaxReconcile)." -Color DarkGray
        $Row | Add-Member -NotePropertyName Action -NotePropertyValue $plan.Action -Force
        return $Row
    }

    if ($plan.Kind -eq 'give-up') {
        # Re-entry is not working. Stop, and say exactly what was tried — an issue
        # the orchestrator cannot move is the owner's call, not something to re-queue
        # on the hour forever.
        Set-AgentFailedState -IssueNumber $Row.Number -FailedAt $Row.Label `
            -Reason "Reconciliation gave up after $MaxReconcile attempts at $($Row.Label)." `
            -Body ("🤖❌ Stuck at **$($Row.Label)** and re-entry is not working — needs you`n`n" +
            "The orchestrator found this issue idle at ``$($Row.Label)`` and restarted it $MaxReconcile time(s); " +
            "each time it stalled there again. It has stopped retrying rather than re-queue every hour.`n`n" +
            "The **Attempts** section lists every attempt. Fix what you can hands-on, or comment with what " +
            "should change — your comment starts a fresh round.")
        Write-Log "  ⛔ #$($Row.Number) gave up at $($Row.Label) after $MaxReconcile reconciliation(s)." -Color Red
        $Row | Add-Member -NotePropertyName Action -NotePropertyValue 'gave-up' -Force
        return $Row
    }

    # Record the attempt before acting. Re-entry may crash the same way the run
    # it is replacing did; an uncounted attempt would loop forever.
    Set-ReconcileCount -IssueNumber $Row.Number -State $state -Label $Row.Label -Count $count

    $entered = switch ($Row.Recovery) {
        'implement' { Start-ImplementRun -IssueNumber $Row.Number -Reason $plan.Reason }
        'restart'   { Restart-Issue      -IssueNumber $Row.Number -Reason $plan.Reason }
        default     { '' }
    }

    if ($entered) {
        Write-Log "  ▶ #$($Row.Number) $($Row.Label) → re-entered at $entered (attempt $count/$MaxReconcile)." -Color Green
        $Row | Add-Member -NotePropertyName Action -NotePropertyValue "re-entered:$entered" -Force
    } else {
        Write-Log "  ⚠️ #$($Row.Number) $($Row.Label) — could not re-enter; retrying next pass." -Color Yellow
        $Row | Add-Member -NotePropertyName Action -NotePropertyValue 'dispatch-failed' -Force
    }
    return $Row
}

# ── An owner reply nothing answered (#655) ────────────────────────────────────
# A run that fails on a GitHub call, or a runner that dies, between the owner's reply
# and the orchestrator reading it leaves the issue at a label a person holds. The pass
# reads such an issue once it is quiet past the grace period, and takes the reply up
# with the route that reply would have started — never an issue that waits on the owner.

# Decision: whether the owner's newest reply got no response — { Unanswered; ReplyAt }.
# The newest owner entry is the latest of the owner's issue comments among -Comments
# (Select-OwnerComments) and -Feedback, their feedback on the issue's pull request as
# Select-PRFeedback gives it (an Approve is not feedback). It is unanswered when it is
# older than -StuckAfterMinutes at -Now and no comment by the orchestrator
# (Test-OrchestratorAuthor, with -AppSlug) follows it. An outsider's comment is neither
# a reply nor a response. Read from the REST fields, never from the text. ReplyAt is the
# reply's time, as UTC ISO text; $null with no reply.
function Test-UnansweredReply {
    param([object[]]$Comments = @(), [object[]]$Feedback = @(), [datetime]$Now, $StuckAfterMinutes, [string]$AppSlug = '')
    $none  = [pscustomobject]@{ Unanswered = $false; ReplyAt = $null }
    $owner = @(Join-OwnerFeedback -Owner @(Select-OwnerComments -Comments $Comments -AppSlug $AppSlug) -Feedback @($Feedback))
    if ($owner.Count -eq 0) { return $none }
    $replyAt = @($owner | ForEach-Object { ConvertTo-UtcTime -Value $_.created_at } | Sort-Object)[-1]
    if (($Now.ToUniversalTime() - $replyAt).TotalMinutes -lt $StuckAfterMinutes) { return $none }
    $answered = @($Comments | Where-Object {
        (Test-OrchestratorAuthor -Login "$($_.login)" -Type "$($_.type)" -Association "$($_.association)" -Body "$($_.body)" -AppSlug $AppSlug) -and
            (ConvertTo-UtcTime -Value $_.created_at) -ge $replyAt
    })
    if ($answered.Count -gt 0) { return $none }
    return [pscustomobject]@{ Unanswered = $true; ReplyAt = $replyAt.ToString('o') }
}

# Decision: the route an owner's reply at -Label starts, as the comment router would —
# 'revise' at human:approval (Start-Revision), else 'restart' (Restart-Issue).
function Get-PickUpRoute {
    param([string]$Label)
    if ($Label -eq 'human:approval') { return 'revise' }
    return 'restart'
}

# One held row of the pass, quiet past the grace period: its comments are read (and at
# human:approval the feedback on its pull request). With no unanswered owner reply it is
# left as it is and returns nothing. Otherwise it is reported (-WhatIf), handed to the
# owner on agent:failed past -MaxReconcile tries at that reply, or counted and taken up
# through the reply's route. Returns the row with its Action.
function Invoke-PickUpRow {
    param([object]$Row, $MaxReconcile, $StuckAfterMinutes, [switch]$WhatIf)

    $route    = Get-PickUpRoute -Label $Row.Label
    $comments = @(Read-IssueComments -IssueNumber $Row.Number)
    $feedback = if ($route -eq 'revise') { @(Get-PRFeedback -IssueNumber $Row.Number) } else { @() }
    $reply    = Test-UnansweredReply -Comments $comments -Feedback $feedback -Now ((Get-Date).ToUniversalTime()) `
        -StuckAfterMinutes $StuckAfterMinutes -AppSlug (Get-AppSlug)
    if (-not $reply.Unanswered) { return }

    $state = Get-IssueState -IssueNumber $Row.Number
    $plan  = Get-StuckRowAction -Row $Row -State $state -MaxReconcile $MaxReconcile -WhatIf $WhatIf.IsPresent -Reply $reply.ReplyAt
    $count = $plan.Count

    if ($plan.Kind -eq 'report') {
        Write-Log "  [WhatIf] #$($Row.Number) $($Row.Label) — $($plan.Action): the owner's reply of $($reply.ReplyAt) is unanswered (attempt $count/$MaxReconcile)." -Color DarkGray
        $Row | Add-Member -NotePropertyName Action -NotePropertyValue $plan.Action -Force
        return $Row
    }

    if ($plan.Kind -eq 'give-up') {
        Set-AgentFailedState -IssueNumber $Row.Number -FailedAt $Row.Label `
            -Reason "Reconciliation gave up after $MaxReconcile attempts at the owner's reply at $($Row.Label)." `
            -Body ("🤖❌ Your reply at **$($Row.Label)** could not be taken up — needs you`n`n" +
                "The orchestrator found your comment of $($reply.ReplyAt) unanswered and started its route $MaxReconcile time(s); " +
                "each time nothing came of it. It has stopped retrying rather than re-queue every hour.`n`n" +
                "Fix what you can hands-on, or comment again — your comment starts a fresh round.")
        Write-Log "  ⛔ #$($Row.Number) gave up on the owner's reply at $($Row.Label) after $MaxReconcile pick-up(s)." -Color Red
        $Row | Add-Member -NotePropertyName Action -NotePropertyValue 'gave-up' -Force
        return $Row
    }

    # Counted before acting, as a stuck row is: the route may fail the way the run did.
    Set-ReconcileCount -IssueNumber $Row.Number -State $state -Label $Row.Label -Reply $reply.ReplyAt -Count $count
    $entered = switch ($route) {
        'revise'  { Start-Revision -IssueNumber $Row.Number }
        'restart' { [bool](Restart-Issue -IssueNumber $Row.Number -Reason $plan.Reason) }
    }
    if ($entered) {
        Write-Log "  ▶ #$($Row.Number) $($Row.Label) → the owner's unanswered reply taken up ($route, attempt $count/$MaxReconcile)." -Color Green
        $Row | Add-Member -NotePropertyName Action -NotePropertyValue "picked-up:$route" -Force
    } else {
        Write-Log "  ⚠️ #$($Row.Number) $($Row.Label) — could not take the owner's reply up; retrying next pass." -Color Yellow
        $Row | Add-Member -NotePropertyName Action -NotePropertyValue 'dispatch-failed' -Force
    }
    return $Row
}

# ── The queue ─────────────────────────────────────────────────────────────────

# The issue the implement queue takes next: the lowest-numbered open issue labelled
# agent:backlog, or nothing. The one pick — orchestrator.yml's implement job resolves an
# unnamed run (issue 0) with it, and the drain asks it whether anything is left. A parent
# split into child issues rests at agent:split, never agent:backlog, so the queue never
# returns an issue whose children are still open (#523). One REST call, retried on any
# failure (Invoke-GhRetry): the collection includes pull requests, which are dropped.
# Throws when the list cannot be read, with gh's last output verbatim.
function Get-NextQueuedIssue {
    $raw = Invoke-GhRetry -Description 'listing the agent:backlog queue' -Block {
        gh api "repos/$KanbanRepo/issues?labels=agent:backlog&state=open&per_page=100" `
            --jq '.[] | select(.pull_request == null) | {n: .number, b: (.issue_dependencies_summary.blocked_by // 0)} | @json' 2>&1
    }
    if ($LASTEXITCODE -ne 0) { throw "Could not list the agent:backlog issues: $(($raw | Out-String).Trim())" }
    return Select-LowestIssue -Lines (Select-BuildableIssues -Lines $raw)
}

# Decision: whether an issue is blocked, from its -Summary (REST's issue_dependencies_summary):
# $true while it has at least one open "blocked by" issue. A missing summary or field records
# none, so the issue is buildable. Only the relationship counts; body text is never read.
# The one blocked test — the queue, the door, the drain and the survey all call it.
function Test-IssueBlocked {
    param($Summary = $null)
    if ($null -eq $Summary -or -not $Summary.PSObject.Properties['blocked_by']) { return $false }
    return ([int]$Summary.blocked_by) -ge 1
}

# Decision: the numbers of the buildable issues among gh's JSON lines -Lines ({n, b} each:
# number and open-blocker count), dropping every blocked one.
function Select-BuildableIssues {
    param([object]$Lines)
    return @(@($Lines) -split '\r?\n' | Where-Object { "$_".Trim().StartsWith('{') } | ForEach-Object {
        $row = $_ | ConvertFrom-Json
        if (-not (Test-IssueBlocked -Summary ([pscustomobject]@{ blocked_by = $row.b }))) { "$($row.n)" }
    })
}

# Decision: the lowest issue number among gh's output lines -Lines, or nothing.
function Select-LowestIssue {
    param([object]$Lines)
    $numbers = @($Lines | ForEach-Object { "$_".Trim() } | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ })
    if ($numbers.Count -eq 0) { return }
    return [int]($numbers | Measure-Object -Minimum).Minimum
}

# The one dispatch of the implement queue: an implement run naming no issue (issue 0),
# which the implement job resolves to the queue's pick (Get-NextQueuedIssue). Retried on
# any failure (Invoke-GhRetry, logged as -Description); returns gh's output and leaves its
# exit code in $LASTEXITCODE for the caller. The drain and the closed-issue queue start
# (Start-UnblockedQueue) both call it.
function Start-QueueRun {
    param([string]$Description = 'dispatching the implement queue')
    return Invoke-GhRetry -Description $Description -Block {
        gh workflow run $OrchestratorConfig.OrchestratorWorkflow --repo $KanbanRepo `
            --field stage=implement --field issue_number=0 2>&1 | Out-String
    }
}

# ── A blocker closes ──────────────────────────────────────────────────────────

# orchestrator.yml's issue-closed job, after clearing the closed issue and whatever that
# step's outcome (#652): every blocker ends in a close — merged by hand or by the
# orchestrator, closed by hand, or a split parent the recovery pass closed. When an open
# agent:backlog issue that -IssueNumber blocked has no open blocker left, it starts the
# implement queue once (Start-QueueRun, issue 0), however many issues came free: the
# queue's pick takes the lowest-numbered one and the drain the rest. Returns 'started' or
# 'nothing'. The read and the dispatch are each retried (Invoke-GhRetry); when one still
# fails it throws with gh's last output verbatim, so the job ends red and the recovery
# pass stays the fallback. It posts no comment, changes no label and spends none of any
# issue's MaxReconcile budget.
function Start-UnblockedQueue {
    param([Parameter(Mandatory)][int]$IssueNumber)

    $raw = Invoke-GhRetry -Description "listing the issues #$IssueNumber blocks" -Block { Get-BlockedIssueLines -IssueNumber $IssueNumber }
    if ($LASTEXITCODE -ne 0) { throw "Could not list the issues #$IssueNumber blocks: $(($raw | Out-String).Trim())" }
    if (-not (Test-QueueStartDue -Lines $raw)) {
        Write-Log "#$IssueNumber freed no agent:backlog issue — nothing to start." -Color DarkGray
        return 'nothing'
    }

    $out = Start-QueueRun
    if ($LASTEXITCODE -ne 0) { throw "Could not start the implement queue: $(($out | Out-String).Trim())" }
    Write-Log "#$IssueNumber closed and freed an agent:backlog issue — implement queue started." -Color Green
    return 'started'
}

# Decision: whether the issues a closed issue blocked start the queue, from gh's JSON lines
# -Lines ({n, s, l, b} each: number, state, label names, open-blocker count): $true when at
# least one is open, at agent:backlog and has no open blocker (Test-IssueBlocked). One
# answer however many came free — the queue is started once.
function Test-QueueStartDue {
    param([object]$Lines)
    $rows = @(@($Lines) -split '\r?\n' | Where-Object { "$_".Trim().StartsWith('{') } | ForEach-Object { $_ | ConvertFrom-Json })
    foreach ($row in $rows) {
        if ("$($row.s)" -ne 'open' -or @($row.l) -notcontains 'agent:backlog') { continue }
        if (-not (Test-IssueBlocked -Summary ([pscustomobject]@{ blocked_by = $row.b }))) { return $true }
    }
    return $false
}

# ── A split parent ────────────────────────────────────────────────────────────

# A parent the plan split into child issues (agent:split, Recovery 'children') closes
# when its last child closes (#523). Reads the children from the carrier's `children` and
# each child's state over REST. While any child is open nothing changes — no comment, no
# reconcile count. Once all are closed it is closed as completed through Close-WithoutMerge
# (#522): no pull request of its own merged, so it ends with no state label, in the Shipped
# lane, with one close note whose reason names every child and how it closed. The note goes
# out before the close and a retry posts no second one. Returns 'closed', 'waiting' (a child
# is open), or under -WhatIf 'would-close' / 'waiting'. A child read that still fails after
# its retries throws read_failed (Get-SplitChild, #656).
function Close-SplitParent {
    param([Parameter(Mandatory)][int]$IssueNumber, [switch]$WhatIf)

    $state    = Get-IssueState -IssueNumber $IssueNumber
    $children = @(Get-SplitChildren -State $state)
    if ($children.Count -eq 0) {
        Write-Log "  ⚠️ #$IssueNumber is at agent:split but its carrier records no children — left as it is." -Color Yellow
        return 'waiting'
    }
    return Close-SplitWhenDone -IssueNumber $IssueNumber -Children $children -WhatIf:$WhatIf
}

# Decision: the child issue numbers the carrier -State records, or none.
function Get-SplitChildren {
    param([object]$State)
    return @(if ($State -and $State.PSObject.Properties['children']) { $State.children | Where-Object { $_ } | ForEach-Object { [int]$_ } })
}

# Decision: what a split parent does once its -Children are read — { Action; Reason }.
# Action is 'waiting' (a child is open), 'would-close' under -WhatIf, or 'close' with
# the close note's reason, naming every child and how it closed.
function Get-SplitClose {
    param([object[]]$Children, [bool]$WhatIf)
    if (@($Children | Where-Object { $_.State -ne 'closed' }).Count -gt 0) { return [pscustomobject]@{ Action = 'waiting'; Reason = '' } }
    if ($WhatIf) { return [pscustomobject]@{ Action = 'would-close'; Reason = '' } }

    $lines = foreach ($c in $Children) {
        "  - #$($c.Number) — $($c.Title) ($(Get-CloseReasonWords -StateReason $c.Reason -Default 'completed'))"
    }
    return [pscustomobject]@{ Action = 'close'; Reason = ("split into child issues, and every child is now closed:`n" + ($lines -join "`n")) }
}

# A split parent with children: each child is read over REST (Get-SplitChild), and the
# parent closed through Close-WithoutMerge once every one is closed. A child read that
# still fails after its retries throws read_failed.
function Close-SplitWhenDone {
    param([int]$IssueNumber, [int[]]$Children, [switch]$WhatIf)

    $read = foreach ($n in $Children) { Get-SplitChild -IssueNumber $n -ParentNumber $IssueNumber }
    $plan = Get-SplitClose -Children @($read) -WhatIf $WhatIf.IsPresent
    if ($plan.Action -eq 'waiting') { return 'waiting' }
    if ($plan.Action -eq 'would-close') { return 'would-close' }

    Close-WithoutMerge -IssueNumber $IssueNumber -Reason $plan.Reason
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
#
# -BuildOutcome is the build step's outcome (orchestrator.yml steps.build.outcome). The
# drain runs on the job's second sign-in, so it first goes on with a build that outlasted
# the first one, by Get-SaveVerdict: 'save' commits and pushes the work to the feature
# branch (Save-OutlastedRound, #665) and restarts the issue from it; 'merge' puts a pull
# request the review approved through the merge step again (Invoke-OutlastedShip, #703);
# 'restart' restarts an issue whose review had not approved. A restart past MaxReconcile
# hands the issue to the owner instead (Invoke-SaveRestart). A restarted issue is back at
# agent:backlog and drains on. A part that fails on GitHub or git leaves the issue as it
# is: the queue and the recovery pass still run, and the run then ends red naming it.
#
# Its three GitHub calls — the queue's list, the dispatch and the recovery pass's list of
# open issues — are each retried on any failure (Invoke-GhRetry, #630). When the queue's
# list or the dispatch runs out of attempts, the drain comments on -ResolvedIssue
# (Format-DrainFailureComment, best effort) and throws, so the run ends red. When only the
# recovery pass's list runs out, it posts the same comment and the run stays green (#518).
# A run posts at most one such comment.
function Complete-ImplementRun {
    param(
        [Parameter(Mandatory)][int]$ResolvedIssue,
        [ValidateSet('success', 'failure', 'cancelled', 'skipped')][string]$BuildOutcome = 'success'
    )

    $commented = $false
    $saveError = ''
    $drainError = $null
    try {
        $labels = @(Get-IssueLabel -IssueNumber $ResolvedIssue)
        $restarted = $false
        try { $restarted = Invoke-OutlastedSave -IssueNumber $ResolvedIssue -BuildOutcome $BuildOutcome -Labels $labels }
        catch {
            $saveError = $_.Exception.Message
            Write-Log "  ❌ $saveError" -Color Red
        }
        # Only an issue still at agent:backlog can be blocked-and-waiting: read its summary then.
        $blocked = $labels -contains 'agent:backlog' -and (Test-IssueBlocked -Summary (Get-IssueDependencySummary -IssueNumber $ResolvedIssue))
        $branch = Get-DrainBranch -Labels $labels -Blocked $blocked -Restarted $restarted
        if ($branch -eq 'paused') {
            Write-Log ("Paused on the Claude usage limit — resumes on the next orchestrator run or the hourly check; " +
                "pwsh -NoProfile -File .github/orchestrator/orchestrator.ps1 reconcile resumes it now.") -Color Yellow
            return
        }
        if ($branch -eq 'blocked') {
            Write-Log "Issue #$ResolvedIssue waits on open blockers — its build starts when the last one closes; going on to the next pick." -Color Yellow
        }
        if ($branch -eq 'no-progress') {
            throw "Issue #$ResolvedIssue is still agent:backlog after the orchestrator — no progress; halting drain to avoid an infinite loop."
        }

        $next = try { Get-NextQueuedIssue }
                catch { $commented = Send-DrainFailure -IssueNumber $ResolvedIssue -Step queue -ErrorText $_.Exception.Message; throw }
        if (-not $next) {
            Write-Log 'Backlog fully drained.' -Color Green
            return
        }
        Write-Log "#$next is next at agent:backlog — dispatching next drain run." -Color Cyan
        $out = Start-QueueRun -Description 'dispatching the next implement run'
        if ($LASTEXITCODE -ne 0) {
            $commented = Send-DrainFailure -IssueNumber $ResolvedIssue -Step dispatch -ErrorText ($out | Out-String)
            throw "Could not dispatch the next drain run: $(($out | Out-String).Trim())"
        }
    } catch {
        $drainError = $_
        throw
    } finally {
        $failed = @(Invoke-Reconciliation -AfterRun | Where-Object { $_.PSObject.Properties['Failed'] -and $_.Failed })
        if ($failed.Count -gt 0 -and -not $commented) {
            $null = Send-DrainFailure -IssueNumber $ResolvedIssue -Step survey -ErrorText $failed[0].Error
        }
        # The queue and the recovery pass ran: now the failed save ends the run red, unless
        # another failure of the drain already does.
        if ($saveError -and -not $drainError) { throw $saveError }
    }
}

# ── A build that outlasted its sign-in (#665, #703) ───────────────────────────

# Decision: whether the drain asks GitHub about the first sign-in at all — the build step
# did not succeed (-BuildOutcome) and the issue still carries agent:implementing or
# agent:reviewing (-Labels): a run that failed on a GitHub call leaves its label as it is,
# while any other ending moved it. Otherwise nothing more is read.
function Test-SaveProbeDue {
    param([string]$BuildOutcome, [object[]]$Labels = @())
    return $BuildOutcome -ne 'success' -and
        (@($Labels) -contains 'agent:implementing' -or @($Labels) -contains 'agent:reviewing')
}

# Decision: how the drain goes on with the build — 'none' unless the probe is due
# (Test-SaveProbeDue) and GitHub refused the first sign-in with HTTP 401
# (-FirstSignInRefused). At agent:implementing 'save' when git holds work no push saved
# (-UnsavedWork). At agent:reviewing, with an open pull request -PRNumber (0: none; the
# closed event owns a closed one), 'merge' when the carrier -State records the review's
# approval of its head commit -HeadSha (Test-ApprovalRecorded), else 'restart'. A GitHub
# outage within the hour leaves the same labels, but GitHub still accepts the first token,
# so that run is left to the recovery pass.
function Get-SaveVerdict {
    param([string]$BuildOutcome, [object[]]$Labels = @(), [bool]$FirstSignInRefused, [bool]$UnsavedWork,
          [int]$PRNumber = 0, [string]$HeadSha = '', [object]$State = $null)
    if (-not $FirstSignInRefused -or -not (Test-SaveProbeDue -BuildOutcome $BuildOutcome -Labels $Labels)) { return 'none' }
    if (@($Labels) -contains 'agent:implementing') { if ($UnsavedWork) { return 'save' } return 'none' }
    if ($PRNumber -eq 0) { return 'none' }
    if (Test-ApprovalRecorded -State $State -PRNumber $PRNumber -Sha $HeadSha) { return 'merge' }
    return 'restart'
}

# Decision: what follows a save, or a build that restarts with nothing saved, from the issue's carrier -State — { Count; Kind }. Count is
# this restart (Get-ReconcileCount at agent:implementing + 1), the recovery pass's own
# counter, so a save and a stuck re-entry share one budget. Kind is 're-enter' while Count
# is within -MaxReconcile, 'give-up' past it.
function Get-SaveRestart {
    param([object]$State, [int]$MaxReconcile)
    $count = (Get-ReconcileCount -State $State -Label 'agent:implementing') + 1
    $kind  = if ($count -gt $MaxReconcile) { 'give-up' } else { 're-enter' }
    return [pscustomobject]@{ Count = $count; Kind = $kind }
}

# Decision: the signal on an issue whose build was saved and goes on — 🤖, never 🤖❌
# (Restart-FailedIssue reads those as a failed build's notes, and this is no failure). It
# names the -Branch, the -Commit and restart -Count of -MaxReconcile.
function Format-SaveComment {
    param([string]$Branch, [string]$Commit, [int]$Count, [int]$MaxReconcile)
    return ("🤖 Build outlasted its sign-in — work saved, the build goes on`n`n" +
        "The build ran longer than its one-hour GitHub sign-in, so its last GitHub calls failed before its work was pushed. " +
        "The run signed in again and saved that work on ``$Branch`` (commit ``$Commit``). " +
        "The build goes on from there (restart $Count of $MaxReconcile).")
}

# Decision: the owner's message when the saves reached the cap — 🤖❌, naming -MaxReconcile,
# the -Branch and the -Commit the work is on.
function Format-SaveGiveUpComment {
    param([string]$Branch, [string]$Commit, [int]$MaxReconcile)
    return ("🤖❌ Build outlasted its sign-in again — needs you`n`n" +
        "The build ran longer than its one-hour GitHub sign-in, and was saved and restarted $MaxReconcile time(s); " +
        "each time it ran out of time again. Its work is on ``$Branch`` (commit ``$Commit``). " +
        "It has stopped restarting rather than run out of time forever.`n`n" +
        "Split the issue into smaller ones, or comment with what should change — your comment starts a fresh round from that branch.")
}

# Decision: the signal on an issue whose approved pull request -PRNumber, at commit -Sha,
# goes through the merge step again (#703) — 🤖, never 🤖❌, as the save's.
function Format-OutlastedMergeComment {
    param([int]$PRNumber, [string]$Sha)
    return ("🤖 Build outlasted its sign-in — the approved pull request goes on`n`n" +
        "The build ran longer than its one-hour GitHub sign-in, after its review had approved pull request #$PRNumber (commit $Sha). " +
        "The run signed in again and now puts that pull request through the merge step once more, " +
        "with the same required checks and the same hold for your approval. Nothing is built again for this.")
}

# Decision: the signal on an issue that restarts because the review had not approved its
# pull request's newest commit when the sign-in ended (#703): restart -Count of -MaxReconcile.
function Format-OutlastedRestartComment {
    param([int]$Count, [int]$MaxReconcile)
    return ("🤖 Build outlasted its sign-in — the issue restarts`n`n" +
        "The build ran longer than its one-hour GitHub sign-in, and its review had not approved the newest commit of the pull request yet, " +
        "so nothing was merged. The next build goes on from the work already on the branch (restart $Count of $MaxReconcile).")
}

# Decision: the owner's message when the restarts reached the cap and nothing had to be
# saved (#703) — 🤖❌, naming -MaxReconcile.
function Format-OutlastedGiveUpComment {
    param([int]$MaxReconcile)
    return ("🤖❌ Build outlasted its sign-in again — needs you`n`n" +
        "The build ran longer than its one-hour GitHub sign-in before its pull request was merged, " +
        "and the issue was already restarted $MaxReconcile time(s) for that. Its work is on the open pull request. " +
        "It has stopped restarting rather than run out of time forever.`n`n" +
        "Split the issue into smaller ones, or comment with what should change — your comment starts a fresh round from that branch.")
}

# A build that outlasted its sign-in, at the start of the drain: decides (Get-SaveVerdict)
# from -BuildOutcome, -Labels, GitHub's answer to the first token (FIRST_TOKEN,
# Test-SignInRefused) and, at agent:implementing, git (Get-UnsavedWork) — then saves
# (Save-OutlastedRound, with GH_TOKEN, the second sign-in) and restarts or gives up
# (Invoke-SaveRestart); at agent:reviewing the pull request decides
# (Invoke-OutlastedReviewing). Returns $true when the issue was restarted at agent:backlog.
# Throws, naming the part that failed and quoting its output verbatim (Format-ErrorBlock).
function Invoke-OutlastedSave {
    param([int]$IssueNumber, [string]$BuildOutcome, [object[]]$Labels)

    if (-not (Test-SaveProbeDue -BuildOutcome $BuildOutcome -Labels $Labels)) { return $false }
    $refused = Test-SignInRefused -Token "$env:FIRST_TOKEN"
    if (@($Labels) -notcontains 'agent:implementing') {
        return Invoke-OutlastedReviewing -IssueNumber $IssueNumber -BuildOutcome $BuildOutcome -Labels $Labels -FirstSignInRefused $refused
    }
    $work    = Get-UnsavedWork -IssueNumber $IssueNumber
    if ((Get-SaveVerdict -BuildOutcome $BuildOutcome -Labels $Labels -FirstSignInRefused $refused -UnsavedWork $work.Unsaved) -ne 'save') {
        Write-Log "#$IssueNumber's build ended $BuildOutcome at agent:implementing — nothing to save (first sign-in refused: $refused; unsaved work: $($work.Unsaved)); left to the recovery pass." -Color DarkGray
        return $false
    }

    Write-Log "#$IssueNumber's build outlasted its sign-in — saving its work with the second sign-in." -Color Yellow
    $saved = Invoke-SavePart -IssueNumber $IssueNumber -Part 'saving the work to the feature branch' -Block {
        Save-OutlastedRound -IssueNumber $IssueNumber -Token "$env:GH_TOKEN"
    }
    if (-not $saved.Pushed) {
        Write-Log "  #$IssueNumber — the save found nothing to commit or push; left to the recovery pass." -Color DarkGray
        return $false
    }
    return Invoke-SavePart -IssueNumber $IssueNumber -Part 'restarting the issue' -Block {
        Invoke-SaveRestart -IssueNumber $IssueNumber -Saved $saved
    }
}

# The same at agent:reviewing (#703). Only once GitHub refused the first sign-in are the
# issue's open pull request, its head commit and the carrier read. 'merge' posts its comment,
# then runs the merge step again; one that failed for a reason of its own restarts the
# issue without a second comment. 'restart' restarts it with one.
function Invoke-OutlastedReviewing {
    param([int]$IssueNumber, [string]$BuildOutcome, [object[]]$Labels, [bool]$FirstSignInRefused)

    $pr = [pscustomobject]@{ Number = 0; Branch = ''; Sha = ''; State = $null }
    if ($FirstSignInRefused) {
        $pr = Invoke-SavePart -IssueNumber $IssueNumber -Part 'reading its pull request' -Block {
            $number = Get-IssuePR -IssueNumber $IssueNumber
            $head   = if ($number) { Read-PRHead -PRNumber $number } else { $null }
            if (-not $head -or $head.State -ne 'open') { return $pr }
            [pscustomobject]@{ Number = $number; Branch = $head.Branch; Sha = $head.Sha; State = (Get-IssueState -IssueNumber $IssueNumber) }
        }
    }
    $verdict = Get-SaveVerdict -BuildOutcome $BuildOutcome -Labels $Labels -FirstSignInRefused $FirstSignInRefused `
        -PRNumber $pr.Number -HeadSha $pr.Sha -State $pr.State
    if ($verdict -eq 'none') {
        Write-Log "#$IssueNumber's build ended $BuildOutcome at agent:reviewing — nothing to go on with (first sign-in refused: $FirstSignInRefused; open pull request: $($pr.Number)); left as it is." -Color DarkGray
        return $false
    }

    if ($verdict -eq 'merge') {
        Write-Log "#$IssueNumber's build outlasted its sign-in after the review approved PR #$($pr.Number) — the merge step again, with the second sign-in." -Color Yellow
        Add-Comment -Number $IssueNumber -Body (Format-OutlastedMergeComment -PRNumber $pr.Number -Sha $pr.Sha)
        $settled = Invoke-SavePart -IssueNumber $IssueNumber -Part 'the second merge step' -Block {
            Complete-OutlastedMerge -IssueNumber $IssueNumber -PRNumber $pr.Number -Branch $pr.Branch -Sha $pr.Sha
        }
        if ($settled) { return $false }
    }
    return Invoke-SavePart -IssueNumber $IssueNumber -Part 'restarting the issue' -Block {
        Invoke-SaveRestart -IssueNumber $IssueNumber -NoComment:($verdict -eq 'merge')
    }
}

# Runs the second merge step (Invoke-OutlastedShip) and settles its ending as an implement
# round does, by its stage outcome: merged or held starts a new count of attempts; a failed
# GitHub read or write is thrown on, no label changed; an issue that shipped meanwhile gets
# the shipped line. Any other failure is recorded as a failed attempt at ship. Returns $true
# when the issue is settled, $false when that failure leaves it to be restarted.
function Complete-OutlastedMerge {
    param([int]$IssueNumber, [int]$PRNumber, [string]$Branch, [string]$Sha)
    try {
        $merged = Invoke-OutlastedShip -IssueNumber $IssueNumber -PRNumber $PRNumber -Branch $Branch -Sha $Sha -Token "$env:GH_TOKEN"
        Reset-AttemptCount -IssueNumber $IssueNumber
        Write-Log "  #$IssueNumber — PR #$PRNumber $(if ($merged) { 'merged' } else { 'held for the owner' }) with the second sign-in." -Color Green
        return $true
    } catch {
        $ended = Get-StageOutcome -ErrorRecord $_
        if ($ended.Follows -eq 'rethrow') { throw }
        if ($ended.Follows -eq 'stop' -or (Test-IssueShipped -IssueNumber $IssueNumber)) {
            Add-ShippedStopComment -IssueNumber $IssueNumber
            return $true
        }
        Write-Log "  ❌ #$IssueNumber — the second merge step failed: $($ended.Reason)" -Color Red
        Add-FailedAttempt -IssueNumber $IssueNumber -Stage 'ship' -Reason $ended.Reason `
            -Attempt (Get-NextAttempt -State (Get-IssueState -IssueNumber $IssueNumber)) -Max $OrchestratorConfig.MaxRetries
        return $false
    }
}

# Runs -Block, one part of going on with an outlasted build; a failure throws naming -Part,
# with the error verbatim.
function Invoke-SavePart {
    param([int]$IssueNumber, [string]$Part, [scriptblock]$Block)
    try { return (& $Block) }
    catch {
        throw "Going on with #$IssueNumber's build that outlasted its sign-in failed at ${Part}:`n$(Format-ErrorBlock -Raw $_.Exception.Message)"
    }
}

# After a save (-Saved, Save-OutlastedRound's result), or with nothing saved ($null, #703):
# counted and restarted through Restart-Issue (→ agent:backlog) with one 🤖 signal, or past
# MaxReconcile handed to the owner on agent:failed. Every such restart is counted at
# agent:implementing, whichever label the build ended at, so they share one limit. The
# count is recorded before the restart, so a restart that crashes still spends it.
# -NoComment leaves the signal out: this build has had its one. Returns $true when restarted.
function Invoke-SaveRestart {
    param([int]$IssueNumber, [object]$Saved = $null, [switch]$NoComment)

    $max   = $OrchestratorConfig.MaxReconcile
    $state = Get-IssueState -IssueNumber $IssueNumber
    $plan  = Get-SaveRestart -State $state -MaxReconcile $max
    if ($plan.Kind -eq 'give-up') {
        $where = if ($Saved) { $Saved.Branch } else { 'its open pull request' }
        $body  = if ($Saved) { Format-SaveGiveUpComment -Branch $Saved.Branch -Commit $Saved.Commit -MaxReconcile $max }
                 else { Format-OutlastedGiveUpComment -MaxReconcile $max }
        Set-AgentFailedState -IssueNumber $IssueNumber -FailedAt 'implement' `
            -Reason "The build outlasted its sign-in $max time(s); its work is on $where." -Body $body
        Write-Log "  ⛔ #$IssueNumber outlasted its sign-in past the cap of $max — handed to the owner." -Color Red
        return $false
    }

    Set-ReconcileCount -IssueNumber $IssueNumber -State $state -Label 'agent:implementing' -Count $plan.Count
    $entered = Restart-Issue -IssueNumber $IssueNumber -Reason 'the build outlasted its sign-in'
    if (-not $entered) { throw "Restart-Issue could not re-enter issue #$IssueNumber." }
    if (-not $NoComment) {
        $body = if ($Saved) { Format-SaveComment -Branch $Saved.Branch -Commit $Saved.Commit -Count $plan.Count -MaxReconcile $max }
                else { Format-OutlastedRestartComment -Count $plan.Count -MaxReconcile $max }
        Add-Comment -Number $IssueNumber -Body $body
    }
    Write-Log "  ▶ #$IssueNumber $(if ($Saved) { "saved on $($Saved.Branch) and " })restarted ($($plan.Count)/$max)." -Color Green
    return ($entered -eq 'implement')
}

# The drain's failure comment on -IssueNumber, best effort (Add-Comment logs a failed
# post and never throws). Returns $true: the run has commented.
function Send-DrainFailure {
    param([int]$IssueNumber, [string]$Step, [string]$ErrorText)
    Add-Comment -Number $IssueNumber -Body (Format-DrainFailureComment -Step $Step -Attempts $script:GhRetryMaxAttempts -ErrorText $ErrorText)
    return $true
}

# Decision: the drain's failure comment — 🤖⚠️, the -Step that ran out of attempts in plain
# words, the -Attempts made, and gh's last output -ErrorText verbatim (Format-ErrorBlock, #467).
# Not 🤖❌: Restart-FailedIssue reads those as a failed build's notes, and this is not one.
function Format-DrainFailureComment {
    param(
        [Parameter(Mandatory)][ValidateSet('queue', 'dispatch', 'survey')][string]$Step,
        [Parameter(Mandatory)][int]$Attempts,
        [string]$ErrorText
    )
    $words = @{
        queue    = 'listing the agent:backlog queue'
        dispatch = 'dispatching the next implement run'
        survey   = 'listing open issues for the recovery pass'
    }[$Step]
    return "🤖⚠️ The drain after this run failed at $words, after $Attempts attempts.`n`n$(Format-ErrorBlock -Raw $ErrorText)"
}

# Decision: what the drain does after a run, from the resolved issue's -Labels —
# 'paused' (on the usage limit: stop quietly), 'no-progress' (still at agent:backlog),
# 'blocked' (still at agent:backlog, waiting on open blockers: go on to the next pick) or 'drain'.
# An issue the drain's save just put back at agent:backlog (-Restarted, #665) drains on.
function Get-DrainBranch {
    param([object[]]$Labels, [bool]$Blocked = $false, [bool]$Restarted = $false)
    if (@($Labels) -contains 'agent:paused') { return 'paused' }
    if ($Restarted) { return 'drain' }
    if (@($Labels) -contains 'agent:backlog') { if ($Blocked) { return 'blocked' } return 'no-progress' }
    return 'drain'
}

# A table of every issue inspected and the verdict for each, in the GHA job
# summary. A quiet hour must be observably quiet: without this, "nothing was
# stuck" and "the job never ran" look identical in the Actions UI.
function Write-ReconcileSummary {
    param([object[]]$Rows, [object[]]$Acted, [string]$Mode = 'actions')

    $text = Format-ReconcileSummary -Rows $Rows -Acted $Acted -Mode $Mode
    if ($env:GITHUB_STEP_SUMMARY) {
        $text | Out-File -FilePath $env:GITHUB_STEP_SUMMARY -Append -Encoding utf8
    }
    Write-Host $text
}

# Decision: the summary's markdown — the pass named by -Mode ('survey' or 'actions'),
# then how many of -Rows were -Acted on and a table of every row's verdict and action.
function Format-ReconcileSummary {
    param([object[]]$Rows, [object[]]$Acted, [string]$Mode)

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
    return $sb.ToString()
}
