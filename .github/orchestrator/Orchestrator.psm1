#Requires -Version 7.0
<#
    Orchestrator — the orchestrator module.

    Import-Module exposes the functions declared in Orchestrator.psd1; the private
    $Kanban* variables and module-internal functions stay in module scope, so the
    dot-source scope leak that once ran the orchestrator against issue #0 is impossible
    by construction. The runnables beside it (orchestrator.ps1, setup.ps1, start.ps1,
    protect.ps1, update.ps1) and orchestrator.yml import it and call
    Get-OrchestratorContext and Invoke-Orchestration.

    Load order (dependencies first):

        lib/Config     settings, run context (Get-OrchestratorContext), the
                       $StateLabels label table, model selection (Get-TaskModel)
        lib/Util       logging, runtime, lock, issue template reader, engine ping, usage limit
        lib/GitHub     labels, lanes, comments, board, issue-body carrier sections
        lib/Reconcile  re-entry (Restart-Issue) and the hourly check over stuck states
        engines/       the adapter the Engine setting names (engines/Claude.ps1 for
                       'claude'): Invoke-EngineTask, the one function that starts a
                       model, the commit message and the usage-limit wording. A further
                       engine is added as one adapter file; the import stops when the
                       Engine setting names an engine without one
        stages/        Refine (with refine's questioning), Architect, Plan,
                       Implement, Review, Ship
        this file      Invoke-Orchestration, which runs the stages
#>

$ErrorActionPreference = 'Stop'

# lib — settings, run context, logging, GitHub/board access
. "$PSScriptRoot\lib\Config.ps1"
. "$PSScriptRoot\lib\Util.ps1"
. "$PSScriptRoot\lib\GitHub.ps1"

# engines — the adapter of the engine the Engine setting names. The setting is
# lowercase ('claude') and the file PascalCase (Claude.ps1), and the runners' file
# system is case-sensitive, so the setting is matched to the adapter files by name,
# ignoring case, and the file found is loaded by its own name. No adapter, no module.
$EngineAdapter = @(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'engines') -Filter '*.ps1' -File |
    Where-Object { $_.BaseName -ieq "$($OrchestratorConfig.Engine)" })
if ($EngineAdapter.Count -ne 1) {
    throw "The Engine setting '$($OrchestratorConfig.Engine)' (lib/Config.ps1) names no engine adapter in .github/orchestrator/engines/ — add engines/<Name>.ps1 or set Engine to an engine that has one."
}
. $EngineAdapter[0].FullName

. "$PSScriptRoot\lib\Reconcile.ps1"

# stages — one file per stage, in stage order
. "$PSScriptRoot\stages\Refine.ps1"
. "$PSScriptRoot\stages\Architect.ps1"
. "$PSScriptRoot\stages\Plan.ps1"
. "$PSScriptRoot\stages\Implement.ps1"
. "$PSScriptRoot\stages\Review.ps1"
. "$PSScriptRoot\stages\Ship.ps1"


# -- The orchestrator ---------------------------------------------------------
# Sequences the six stages for one issue and owns every lane transition. This is
# the only component that decides what runs next.
#
#   -From refine     refine -> architect -> plan. Grants agent:backlog when nothing
#                    waits on the owner (the label then starts implement in orchestrator.yml);
#                    otherwise asks in the issue and labels it human:decision. A plan that
#                    split the issue into child issues ends it at agent:split instead
#   -From implement  implement -> review -> ship
#   -From comment    the comment router: an owner comment on the issue, read by the live
#                    state label (OnComment in $StateLabels). -PRNumber: the owner's
#                    feedback on the issue's pull request instead (#537) — the same router,
#                    every record and acknowledgement on the issue, and one line on the PR
#                    linking it. -ReviewId: that feedback is a review, checked over REST
#                    first (Test-PRFeedback); an Approve, a bot's or an outsider's review
#                    starts nothing and posts nothing
#
# A stage tells the orchestrator how it ended in one field — a name from $StageOutcomes
# (lib/Config.ps1), on what it returns or on the error it raises (Stop-Stage) — and
# what follows each name is written there too: the door and both loops read it from
# there, never from the words of an error. A failure is retried up to
# $OrchestratorConfig.MaxRetries attempts per round, each recorded in the issue's
# Attempts section; only an exhausted round lands the issue on agent:failed.
#
# There is no Export-ModuleMember call: the public surface is declared in
# Orchestrator.psd1 FunctionsToExport, which is data rather than logic and lets
# PowerShell resolve commands without loading the module.

# A run the start rule refused: one log line naming the label, and nothing else —
# no label, no attempt, no carrier write, no engine call, no error. An implement run
# on a shipped issue also posts the shipped stop line. Returns $false.
function Stop-RunAtDoor {
    param([int]$IssueNumber, [string]$Run, [string]$Label, [switch]$Closed)
    if ($Closed) {
        Write-Log "  ⏹ Issue #$IssueNumber is closed — a $Run run does not start on it." -Color Yellow
        return $false
    }
    $which = if ($Label) { $Label } else { 'no state label' }
    Write-Log "  ⏹ Issue #$IssueNumber carries $which — a $Run run does not start from it (StartsRun, lib/Config.ps1)." -Color Yellow
    if ($Run -eq 'implement' -and (Test-IssueShipped -IssueNumber $IssueNumber)) { Add-ShippedStopComment -IssueNumber $IssueNumber }
    return $false
}

function Invoke-Orchestration {
    param([int]$IssueNumber, [ValidateSet('refine','implement','comment')] [string]$From = 'implement', [switch]$Force,
          [int]$PRNumber = 0, [long]$ReviewId = 0)

    $ctx = Get-OrchestratorContext               # run context: repo, default branch
    $MaxRetries = $OrchestratorConfig.MaxRetries # attempts per round — the settings table, lib/Config.ps1

    # Feedback on a pull request (#537) is an owner comment: only the comment router takes it.
    if (($PRNumber -or $ReviewId) -and $From -ne 'comment') { throw "-PRNumber and -ReviewId go with -From comment only." }
    if ($ReviewId -and -not $PRNumber) { throw "-ReviewId needs the -PRNumber it was submitted on." }
    if ($ReviewId -and -not (Test-PRFeedback -PRNumber $PRNumber -ReviewId $ReviewId)) {
        Write-Log "  Review $ReviewId on PR #$PRNumber is an Approve, empty, or not the owner's — nothing to route." -Color DarkGray
        return $false
    }
    # The one line the pull request gets: the record and acknowledgement stay on the issue.
    $linkPR = { if ($PRNumber) { Add-Comment -Number $PRNumber -PullRequest -Body "· Feedback routed to #$IssueNumber, see the issue." } }

    # Trusted authors only (#312) — before the engine is touched. Covers what the
    # workflow's own author check cannot: the refine backfill and an owner comment on
    # an outsider's issue.
    if (-not (Test-TrustedAuthor -IssueNumber $IssueNumber)) {
        Write-Log "  ⛔ Issue #$IssueNumber was opened by an outside contributor — not processed." -Color Yellow
        if ($From -eq 'comment') {
            Add-Comment -Number $IssueNumber -Body '· not processed — opened by an outside contributor; open your own issue to adopt it'
        }
        return $false
    }

    # The start rule (#424) — StartsRun in $StateLabels, the one place that says from
    # which label a refine or an implement run may start. Asked before the engine, the
    # lock or any label: a run that may not start changes nothing and ends in no error.
    # A comment's run is known only once the router reads the label; it asks below.
    if ($From -ne 'comment') {
        $start = Test-RunMayStart -IssueNumber $IssueNumber -Run $From
        if ($start.ReEntry) {
            # A failed issue re-enters through Restart-Issue, once (the owner's decision on #424).
            Write-Log "  ↩ Issue #$IssueNumber carries $($start.Label) — refine re-enters it instead." -Color Yellow
            $null = Restart-FailedIssue -IssueNumber $IssueNumber
            return $false
        }
        if (-not $start.Allowed) { return (Stop-RunAtDoor -IssueNumber $IssueNumber -Run $From -Label $start.Label -Closed:$start.Closed) }
    }

    # Fail-fast engine validation, one engine call. A spent usage allowance pauses the
    # issue instead of failing it (its outcome's Follows); the next run resumes it.
    try {
        Assert-EngineReady
    } catch {
        $ended = Get-StageOutcome -ErrorRecord $_
        if ($ended.Follows -eq 'pause') {
            Suspend-ForUsageLimit -IssueNumber $IssueNumber -Until (Get-PauseUntil -ResumeAt $ended.ResumeAt)
            return $false
        }
        throw
    }

    # Every run resumes due pauses first (#306): GitHub skips hourly schedules, so the
    # queue must not wait on the reconcile job. Never fails the run that called it.
    try { Resume-PausedIssues } catch { Write-Log "  ⚠️ Resume-PausedIssues failed: $_" -Color Yellow }

    # Prevent two concurrent instances from processing the same issue.
    if (-not (Acquire-OrchestratorLock -IssueNumber $IssueNumber)) {
        Write-Log "  ⏳ Issue #$IssueNumber is locked by another process — skipping." -Color Yellow
        return
    }

    $stashed = $false
    $currentStage = $From

    try {
        $meta = gh issue view $IssueNumber --repo $ctx.Repo --json title,labels,state | ConvertFrom-Json

        # ── comment router — central dispatch for every owner comment ─────────
        # Reads the live state label and routes via OnComment in $StateLabels.
        # Runs before refine/implement so the comment job in orchestrator.yml has one entry point.
        if ($From -eq 'comment') {
            $liveLabels   = @(Get-IssueLabel -IssueNumber $IssueNumber)
            $currentLabel = @($liveLabels | Where-Object { $StateLabels.Contains($_) }) | Select-Object -First 1
            $onComment    = if ($currentLabel -and $StateLabels.Contains($currentLabel)) {
                $StateLabels[$currentLabel].OnComment
            } else {
                'refine'
            }
            Write-Log "  Comment router: label='$currentLabel' → OnComment='$onComment'" -Color DarkGray

            switch ($onComment) {
                'refine' {
                    $start = Test-RunMayStart -IssueNumber $IssueNumber -Run refine
                    if (-not $start.Allowed) { return (Stop-RunAtDoor -IssueNumber $IssueNumber -Run refine -Label $start.Label -Closed:$start.Closed) }
                    $From = 'refine'
                    & $linkPR
                    # fall through to the refine block below
                }
                'retry' {
                    $stage = Restart-Issue -IssueNumber $IssueNumber -Reason 'owner comment'
                    if (-not $stage) {
                        Add-Comment -Number $IssueNumber -Body "🤖⚠️ Could not restart issue #$IssueNumber — see the warning above."
                    }
                    & $linkPR
                    return $stage
                }
                'revise' {
                    # Found by the branch rule (Get-IssuePR), not the title: a renamed issue
                    # still finds the PR that pr-resolve routed its feedback from.
                    if ((Get-IssuePR -IssueNumber $IssueNumber) -eq 0) {
                        Add-Comment -Number $IssueNumber -Body "· no open PR found for this issue — comment noted, but no revision started"
                        & $linkPR
                        return $false
                    }
                    # Queued at agent:backlog: its label event starts the implement run, and
                    # the hold moves into the carrier (approval_required), so ship holds the
                    # PR again. A pending run the queue replaces leaves the issue at
                    # agent:backlog, where the drain picks it up (#518).
                    Set-AgentState -IssueNumber $IssueNumber -Label 'agent:backlog'
                    Add-Comment -Number $IssueNumber -Body "· revision queued at agent:backlog — the implement run will pick up the owner's change request"
                    & $linkPR
                    return $true
                }
                'ack' {
                    Add-Comment -Number $IssueNumber -Body "· comment noted"
                    & $linkPR
                    return $true
                }
                default {
                    Write-Log "  Comment on #$IssueNumber in state '$currentLabel' — skipped (OnComment='')." -Color DarkGray
                    return $true
                }
            }
        }

        if ($From -eq 'refine') {
            Write-Log "━━━ Orchestrator (Refine): issue #$IssueNumber — $($meta.title)" -Color Cyan
            $labels = @($meta.labels.name)
            if ($meta.state -ne 'OPEN') {
                Write-Log "  Issue #$IssueNumber is $($meta.state) — skipping alignment." -Color DarkGray
                return $false
            }

            # A planned issue on human:approval is a PR held for the owner's merge: it
            # carries no agent:* label (#225), and a comment on it must not re-plan it.
            # An owner's human:approval on a new, unplanned issue is a hold request and
            # is refined as usual (Set-AgentState keeps the request in the carrier).
            if ($labels -contains 'human:approval') {
                $held = Get-IssueState -IssueNumber $IssueNumber
                if ($held -and $held.readiness.planned.done) {
                    Write-Log "  Issue #$IssueNumber is held for the owner's merge — skipping alignment." -Color DarkGray
                    return $false
                }
            }

            $null = Add-IssueToBoard -IssueNumber $IssueNumber

            # The owner's reply first. An issue that is refined and waiting on decisions
            # only needs its new comments judged against the open questions. With no new
            # owner comment no model is called, but the issue is left at human:decision:
            # a pause or a retry may have cleared the label, or stopped the run between
            # recording the questions and asking them. Whether they were asked is read
            # from the carrier's questions_asked_at — never asked: the first ask posts
            # them; already asked: the label only, so no second copy is posted.
            $state   = Get-IssueState -IssueNumber $IssueNumber
            $waiting = $state -and $state.readiness.refined.done -and
                       @($state.open_questions | Where-Object { $_ }).Count -gt 0
            if ($waiting) {
                $check = Invoke-AnswerCheck -IssueNumber $IssueNumber
                $ended = Get-StageOutcome -Outcome $check.Outcome
                if ($ended.Follows -eq 'pause') {
                    Suspend-ForUsageLimit -IssueNumber $IssueNumber -Until (Get-PauseUntil -ResumeAt $check.ResumeAt)
                    return $false
                }
                if ($check.Error) {
                    Add-Comment -Number $IssueNumber -Body "🤖⚠️ Could not check your reply — comment again to retry.`n``````text`n$($check.Error)`n``````"
                    return $false
                }
                if (-not $check.Evaluated) {
                    Write-Log "⏸ Issue #$IssueNumber waits on $($check.Open) decision(s); no new reply from the owner." -Color Yellow
                    if ($state.PSObject.Properties['questions_asked_at'] -and $state.questions_asked_at) {
                        Set-AgentState -IssueNumber $IssueNumber -Label 'human:decision'
                    } else {
                        Request-Decisions -IssueNumber $IssueNumber -Answered 0
                    }
                    return $false
                }
                if ($check.Open -gt 0) {
                    Request-Decisions -IssueNumber $IssueNumber -Answered $check.Answered
                    return $false
                }
                # Every question answered: fall through, so architect and plan re-run with
                # the decisions (refine itself short-circuits — the Agent Brief exists).
            }

            # Mark the issue as being actively refined so the board shows work in
            # progress. Set only here — after all early returns — so a no-op pass
            # (no new reply, partial answers) leaves the label unchanged.
            Set-AgentState -IssueNumber $IssueNumber -Label 'agent:refining'

            # Refine failures (model or tool errors) get the same attempt budget as
            # implementation, recorded in the issue the same way.
            $attempt = if ($state -and $state.PSObject.Properties['attempt_count']) { [int]$state.attempt_count } else { 0 }
            $planned = $null
            while ($true) {
                try {
                    $currentStage = 'refine'
                    Invoke-Refine    -Number      $IssueNumber
                    $currentStage = 'architect'
                    Invoke-Architect -IssueNumber $IssueNumber
                    $currentStage = 'plan'
                    $planned = @(Invoke-Plan -Number $IssueNumber) |
                        Where-Object { $_ -and $_.PSObject.Properties['Outcome'] } | Select-Object -Last 1
                    break
                } catch {
                    # How the stage ended, and what follows, from $StageOutcomes.
                    $ended  = Get-StageOutcome -ErrorRecord $_
                    $reason = $ended.Reason
                    if ($ended.Follows -eq 'pause') {
                        Suspend-ForUsageLimit -IssueNumber $IssueNumber -Until (Get-PauseUntil -ResumeAt $ended.ResumeAt)
                        return $false
                    }
                    if ($ended.Follows -ne 'retry') {
                        # No refine, architect or plan step ends any other way; one that
                        # does is the orchestrator's error, below.
                        throw
                    }
                    # A failure before the agent ran, the same as the attempt before it,
                    # would only repeat: the round ends at once (#565).
                    $prev   = if ($ended.BeforeAgent) { Get-PreviousAttemptReason -State (Get-IssueState -IssueNumber $IssueNumber) } else { '' }
                    $repeat = Get-RepeatDecision -BeforeAgent $ended.BeforeAgent -Reason $reason -PreviousReason $prev
                    $attempt++
                    if (-not $ended.AttemptRecorded) {
                        Add-FailedAttempt -IssueNumber $IssueNumber -Stage $currentStage -Reason $reason -Attempt $attempt -Max $MaxRetries
                    }
                    if ($repeat -eq 'stop') {
                        Stop-RepeatedRound -IssueNumber $IssueNumber -Stage $currentStage -Reason $reason
                        return $false
                    }
                    if ($attempt -ge $MaxRetries) {
                        Set-AgentFailedState -IssueNumber $IssueNumber -FailedAt $currentStage -Reason $reason
                        Add-Comment -Number $IssueNumber -Body "🤖❌ Refine failed after $attempt attempts at $currentStage — needs you. Every attempt is listed in the issue's **Attempts** section; comment on this issue to retry.`n``````text`n$reason`n``````"
                        Write-Log "❌ Alignment error for issue #$IssueNumber : $reason" -Color Red
                        return $false
                    }
                    Write-Log "  🔁 Refine attempt $attempt/$MaxRetries failed at $currentStage — retrying." -Color Yellow
                }
            }
            Reset-AttemptCount -IssueNumber $IssueNumber

            $state = Get-IssueState -IssueNumber $IssueNumber

            # Split into child issues (#523): the children are refined and built, the
            # parent never is — it ends at agent:split, never agent:backlog, and the
            # recovery pass closes it once its last child closes.
            $outcome = if ($planned) { "$($planned.Outcome)" } else { 'done' }
            if ((Get-StageOutcome -Outcome $outcome).Follows -eq 'split') {
                Set-DecisionSection -IssueNumber $IssueNumber -State $state
                Set-AgentState -IssueNumber $IssueNumber -Label 'agent:split'
                $list = (@($planned.Children) | ForEach-Object { "- #$_" }) -join "`n"
                Add-Comment -Number $IssueNumber -Body ("🤖🧩 Split — this issue is tracked by its child issues and is never built itself.`n`n$list`n`n" +
                    "Each child is refined, answered and built on its own. This issue closes when its last child closes (``agent:split``).")
                Write-Log "🧩 Issue #$IssueNumber split into $(@($planned.Children).Count) child issue(s) — agent:split." -Color Green
                return $true
            }

            if (Test-Readiness -State $state) {
                Set-DecisionSection -IssueNumber $IssueNumber -State $state
                Set-AgentState -IssueNumber $IssueNumber -Label 'agent:backlog'   # replaces human:decision
                Add-Comment -Number $IssueNumber -Body "🤖✅ Ready — refined, architected and planned, with nothing waiting on you. Implementation starts automatically (agent:backlog)."
                Write-Log "✅ Issue #$IssueNumber aligned — agent:backlog granted." -Color Green
                return $true
            }

            Request-Decisions -IssueNumber $IssueNumber
            Write-Log "⏸ Issue #$IssueNumber NOT aligned — waiting on the owner's decision(s)." -Color Yellow
            return $false
        }

        Write-Log "━━━ Orchestrator (Implement): issue #$IssueNumber — $($meta.title)" -Color Cyan

        # ── backlog → implementing ────────────────────────────────────────────
        Set-AgentState -IssueNumber $IssueNumber -Label 'agent:implementing'

        $stashOut = git stash 2>&1
        $stashed  = $stashOut -notmatch 'No local changes'

        # One budget of $MaxRetries attempts per round covers every failure after
        # agent:backlog — an implement error, failing tests, a review rejection, red CI
        # on the PR, a merge conflict found in ship. A failed attempt is recorded in the issue
        # (Add-FailedAttempt) and the next one re-implements on top of the existing
        # branch with that history in its prompt. The count lives in the issue, so a
        # lost runner resumes the round rather than restarting it.
        $state    = Get-IssueState -IssueNumber $IssueNumber
        $attempt  = if ($state -and $state.PSObject.Properties['attempt_count']) { [int]$state.attempt_count } else { 0 }
        # Any recorded attempt forces the round: a revision an owner's comment started, a
        # conflict round and a retry all re-implement on the existing branch and PR, with
        # the owner's comments in the prompt, instead of skipping on the open PR.
        $retrying = $attempt -gt 0 -or @($state.attempts | Where-Object { $_ }).Count -gt 0

        while ($true) {
            $currentStage = 'implement'
            try {
                $implemented = @(Invoke-Implement -IssueNumber $IssueNumber -Force:($Force -or $retrying)) |
                    Where-Object { $_ -and $_.PSObject.Properties['Outcome'] } | Select-Object -Last 1
                $ended = Get-StageOutcome -Outcome $implemented.Outcome

                if ($ended.Follows -eq 'close') {
                    # No diff against the default branch: the work already landed, and no
                    # pull request merged — so no agent:shipped, which means a merge (#522).
                    Reset-AttemptCount -IssueNumber $IssueNumber
                    Close-WithoutMerge -IssueNumber $IssueNumber -Reason ('already implemented — existing code already meets ' +
                        'every acceptance criterion, so no pull request was needed')
                    Write-Log "🎉 Issue #$IssueNumber complete — already implemented; closed without PR." -Color Green
                    return
                }

                $branch = Get-BranchName -Number $IssueNumber -Title $meta.title
                Assert-NotShipped -IssueNumber $IssueNumber
                $prList = gh pr list --head $branch --json number --limit 1 | ConvertFrom-Json
                if ($prList.Count -eq 0) { throw "No PR found for branch $branch after implement stage." }
                $prNum = $prList[0].number

                # A rejected review ends the stage on 'failed' (Stop-Stage): the catch
                # below counts the attempt and retries.
                $currentStage = 'review'
                $null = Invoke-Review -IssueNumber $IssueNumber -PRNumber $prNum

                $currentStage = 'ship'
                $merged = Invoke-Ship -IssueNumber $IssueNumber -PRNumber $prNum
                Reset-AttemptCount -IssueNumber $IssueNumber

                # Invoke-Ship returns $false when it holds the issue at human:approval
                # rather than merging — report that honestly.
                if ($false -eq $merged) {
                    Write-Log "⏸ Issue #$IssueNumber implemented and held at review — merge PR #$prNum to complete." -Color Yellow
                } else {
                    Write-Log "🎉 Issue #$IssueNumber complete." -Color Green
                }
                return
            } catch {
                # How the stage ended, and what follows, from $StageOutcomes alone.
                $ended  = Get-StageOutcome -ErrorRecord $_
                $reason = $ended.Reason
                # A spent usage allowance is not the agent's failure: pause, count
                # nothing, ask the engine nothing more.
                if ($ended.Follows -eq 'pause') {
                    Suspend-ForUsageLimit -IssueNumber $IssueNumber -Until (Get-PauseUntil -ResumeAt $ended.ResumeAt)
                    return
                }
                # The issue shipped — its PR was merged by hand mid-round (#377). Not a
                # failure: say so once and stop. No label (agent:shipped is terminal and
                # no state allows a move from it), no attempt, no retry, nothing pushed.
                # The label is also read after any other failure, so a retry never
                # starts for it.
                if ($ended.Follows -eq 'stop' -or (Test-IssueShipped -IssueNumber $IssueNumber)) {
                    Add-ShippedStopComment -IssueNumber $IssueNumber
                    Write-Log "⏹ Issue #$IssueNumber already shipped — round stopped." -Color Yellow
                    return
                }
                # The round ends at once: a review that used its turn budget would end the
                # same way on the same budget; an edit the engine refuses (#346) or conflict
                # markers left in a merged file (#367) are not changed by a retry either —
                # the owner's comment starts a new round that carries their guidance. A
                # stage that already told the owner posted its own comment (no Advice).
                if ($ended.Follows -eq 'fail') {
                    Set-AgentFailedState -IssueNumber $IssueNumber -FailedAt $currentStage -Reason $reason
                    if ($ended.Advice) {
                        $errBlock = Format-ErrorBlock -Raw $reason
                        Add-Comment -Number $IssueNumber -Body "🤖❌ Failed — needs you`n`n$errBlock`n`n$($ended.Advice)"
                    }
                    Write-Log "⛔ Issue #$IssueNumber — $reason" -Color Red
                    return
                }
                if ($ended.Follows -ne 'retry') { throw }
                # A failure before the implementing agent ran, the same as the attempt
                # before it in this round, would only repeat: the round ends at once
                # (#565). A failure after the agent keeps every attempt.
                $prev   = if ($ended.BeforeAgent) { Get-PreviousAttemptReason -State (Get-IssueState -IssueNumber $IssueNumber) } else { '' }
                $repeat = Get-RepeatDecision -BeforeAgent $ended.BeforeAgent -Reason $reason -PreviousReason $prev
                $attempt++
                # A stage that recorded the attempt itself (the five-field record) is not
                # recorded again: a second entry would duplicate the same run number.
                if (-not $ended.AttemptRecorded) {
                    Add-FailedAttempt -IssueNumber $IssueNumber -Stage $currentStage -Reason $reason -Attempt $attempt -Max $MaxRetries
                }
                if ($repeat -eq 'stop') {
                    Stop-RepeatedRound -IssueNumber $IssueNumber -Stage $currentStage -Reason $reason
                    return
                }
                if ($attempt -ge $MaxRetries) {
                    Set-AgentFailedState -IssueNumber $IssueNumber -FailedAt $currentStage -Reason $reason
                    $errBlock = Format-ErrorBlock -Raw $reason
                    Add-Comment -Number $IssueNumber -Body ("🤖❌ Failed after $attempt attempts — needs you`n`n" +
                        "The last attempt failed at **$currentStage**:`n`n$errBlock`n`n" +
                        "Every attempt is listed in the issue's **Attempts** section. Fix it hands-on, or explain what " +
                        "should change, then comment on this issue (for example ""retry"", or your guidance) — that " +
                        "starts a new round of $MaxRetries attempts with your comment in the agent's instructions.")
                    Write-Log "⛔ Issue #$IssueNumber failed after $attempt attempts at $currentStage." -Color Red
                    return
                }
                $first = ("$reason" -split '\r?\n' | Where-Object { $_.Trim() } | Select-Object -First 1)
                Add-Comment -Number $IssueNumber -Body "🤖🔁 Attempt $attempt/$MaxRetries failed at **$currentStage** — $first`n`nRetrying: the next attempt re-implements with this failure in context."
                Write-Log "  🔁 Attempt $attempt/$MaxRetries failed at $currentStage — retrying." -Color Yellow
                $retrying = $true
                Set-AgentState -IssueNumber $IssueNumber -Label 'agent:implementing'
            }
        }

    } catch {
        # ── any error → failed ────────────────────────────────────────────────
        $failReason = $_.Exception.Message
        $errBlock = Format-ErrorBlock -Raw "$_"
        Add-Comment -Number $IssueNumber -Body "🤖❌ Orchestrator Error`n`n$errBlock"
        Write-Log "❌ Orchestrator error for issue #$IssueNumber : $_" -Color Red
        # The single owner-approved try/catch (decision on #480): the error comment above is always posted.
        try {
            Set-AgentFailedState -IssueNumber $IssueNumber -FailedAt $currentStage -Reason $failReason
        } catch {
            Write-Log "  ⚠️ Could not set agent:failed for issue #$IssueNumber : $_" -Color Yellow
        }
    } finally {
        Release-OrchestratorLock
        if ($stashed) { git stash pop 2>&1 | Out-Null }

        # Always return to a clean, origin-synced default branch so the next issue starts fresh.
        $default = $ctx.DefaultBranch
        $curr    = git rev-parse --abbrev-ref HEAD 2>$null

        if ($curr -and $curr -ne $default) {
            $dirty = git status --porcelain 2>$null
            if ($dirty) {
                git stash push --include-untracked --quiet `
                    -m "auto: pre-branch-switch from issue #$IssueNumber orchestrator" 2>$null
            }
            Write-Log "  ↩ Returning to $default (feature branch '$curr' preserved for human review)." -Color DarkGray
            git checkout --quiet $default 2>$null
        }
        git fetch --quiet origin $default 2>$null
        git reset --hard --quiet "origin/$default" 2>$null
    }
}
