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

        lib/EngineConfig  the engine settings ($EngineConfig): engine, models per
                       tier, task tiers, engine-call attempts, approved sites, refine's
                       budget — the shared eval trigger
        lib/Config     settings, run context (Get-OrchestratorContext), the
                       $StateLabels label table, model selection (Get-TaskModel)
        lib/Util       logging, runtime, lock, issue template reader, engine ping, usage limit
        TemplateRecord the template record's shape, text form and owned-list parser —
                       pure, shared with update.ps1 and test.ps1 — for setup's claim
        TemplateVersion what a template version is and which one a project takes — pure,
                       shared with update.ps1 — for the shared read and setup's claim
        lib/GitHub     labels, lanes, comments, board, issue-body carrier sections
        lib/MergeRules what merges without the owner: the merge mode, and what it makes
                       of a changed path and of a changed project manifest
        lib/ReviewEvidence what the review is given beside the patch: weakened tests, and
                       the changed tests that also pass on the old code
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
. "$PSScriptRoot\lib\EngineConfig.ps1"
. "$PSScriptRoot\lib\Config.ps1"
. "$PSScriptRoot\lib\Util.ps1"
. "$PSScriptRoot\TemplateRecord.ps1"
. "$PSScriptRoot\TemplateVersion.ps1"
. "$PSScriptRoot\lib\GitHub.ps1"
. "$PSScriptRoot\lib\MergeRules.ps1"
. "$PSScriptRoot\lib\ReviewEvidence.ps1"

# engines — the adapter of the engine the Engine setting names. The setting is
# lowercase ('claude') and the file PascalCase (Claude.ps1), and the runners' file
# system is case-sensitive, so the setting is matched to the adapter files by name,
# ignoring case, and the file found is loaded by its own name. No adapter, no module.

# Decision: the one adapter base name the Engine setting names, matched ignoring case.
# Throws when no adapter, or more than one, matches.
function Select-EngineAdapterName {
    param([string[]]$BaseNames, [string]$Engine)
    $match = @($BaseNames | Where-Object { $_ -ieq $Engine })
    if ($match.Count -ne 1) {
        throw "The Engine setting '$Engine' (lib/EngineConfig.ps1) names no engine adapter in .github/orchestrator/engines/ — add engines/<Name>.ps1 or set Engine to an engine that has one."
    }
    return $match[0]
}

$EngineAdapters    = @(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'engines') -Filter '*.ps1' -File)
$EngineAdapterName = Select-EngineAdapterName -BaseNames @($EngineAdapters.BaseName) -Engine "$($EngineConfig.Engine)"
. @($EngineAdapters | Where-Object { $_.BaseName -ceq $EngineAdapterName })[0].FullName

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

# Every function below is a pure decision, a thin edge or a composing edge
# (.agents/skills/implement/REFERENCE.md § Coding Principles 4). A decision's comment
# starts with "Decision:" and it sits above the edge that calls it (the attempt budget,
# shared by both loops, above both); it reaches
# no gh, git, file, clock or environment and logs nothing. Invoke-Orchestration and its
# path edges (Invoke-CommentRoute, Invoke-RefinePath, Invoke-ImplementRound,
# Invoke-ReturnToDefaultBranch) compose: they run edges and decisions in a fixed order
# and branch only on the names a decision returned.

# Decision: what a run the start rule refused logs — { Message; CheckShipped }.
# CheckShipped: an implement run on an open issue also asks whether it shipped.
function Get-DoorDecision {
    param([int]$IssueNumber, [string]$Run, [string]$Label, [bool]$Closed)
    if ($Closed) {
        return [pscustomobject]@{
            Message      = "  ⏹ Issue #$IssueNumber is closed — a $Run run does not start on it."
            CheckShipped = $false
        }
    }
    $which = if ($Label) { $Label } else { 'no state label' }
    return [pscustomobject]@{
        Message      = "  ⏹ Issue #$IssueNumber carries $which — a $Run run does not start from it (StartsRun, lib/Config.ps1)."
        CheckShipped = $Run -eq 'implement'
    }
}

# A run the start rule refused: one log line naming the label, and nothing else —
# no label, no attempt, no carrier write, no engine call, no error. An implement run
# on a shipped issue also posts the shipped stop line. Returns $false.
function Stop-RunAtDoor {
    param([int]$IssueNumber, [string]$Run, [string]$Label, [switch]$Closed)
    $door = Get-DoorDecision -IssueNumber $IssueNumber -Run $Run -Label $Label -Closed $Closed.IsPresent
    Write-Log $door.Message -Color Yellow
    if ($door.CheckShipped -and (Test-IssueShipped -IssueNumber $IssueNumber)) { Add-ShippedStopComment -IssueNumber $IssueNumber }
    return $false
}

# An implement run for a blocked issue ends here: no label, attempt, carrier write, lock or
# engine call, and no error. One blocked note names the open blockers; a repeat start with the
# same blockers posts none. Returns $false.
function Stop-BlockedAtDoor {
    param([int]$IssueNumber)
    $blockers = @(Get-OpenBlockers -IssueNumber $IssueNumber)
    Write-Log "  ⏸ Issue #$IssueNumber waits on open blockers ($(($blockers | ForEach-Object { "#$($_.Number)" }) -join ', ')) — no build started." -Color Yellow
    if (Test-BlockedNoteDue -SignalComments @(Get-SignalComments -IssueNumber $IssueNumber) -Blockers $blockers) {
        Add-Comment -Number $IssueNumber -Body (Format-BlockedNote -Blockers $blockers)
    }
    return $false
}

# Decision: throws when the parameters do not go together. Feedback on a pull request
# (#537) is an owner comment: only the comment router takes it.
function Assert-OrchestrationParameters {
    param([string]$From, [int]$PRNumber, [long]$ReviewId)
    if (($PRNumber -or $ReviewId) -and $From -ne 'comment') { throw "-PRNumber and -ReviewId go with -From comment only." }
    if ($ReviewId -and -not $PRNumber) { throw "-ReviewId needs the -PRNumber it was submitted on." }
}

# Decision: the first round attempt and whether the round is a retry — { Count; Retrying },
# read from the carrier. Any recorded attempt makes it a retry: a revision an owner's
# comment started, a conflict round and a retry all re-implement on the existing branch
# and PR, with the owner's comments in the prompt, instead of skipping on the open PR.
function Get-AttemptStart {
    param($State = $null)
    $count = if ($State -and $State.PSObject.Properties['attempt_count']) { [int]$State.attempt_count } else { 0 }
    return [pscustomobject]@{
        Count    = $count
        Retrying = $count -gt 0 -or @($State.attempts | Where-Object { $_ }).Count -gt 0
    }
}

# Decision: what a failed attempt leaves of the round's budget — 'exhausted' or 'retry'.
function Get-AttemptVerdict {
    param([int]$Attempt, [int]$MaxRetries)
    if ($Attempt -ge $MaxRetries) { return 'exhausted' }
    return 'retry'
}

# ── comment router — central dispatch for every owner comment ─────────────────

# Decision: the live state label among -Labels and its route — { Label; OnComment }:
# the first $StateLabels key the issue carries, and its OnComment; 'refine' when it
# carries none.
function Get-CommentRoute {
    param($Labels = @())
    $label     = @($Labels | Where-Object { $StateLabels.Contains($_) }) | Select-Object -First 1
    $onComment = if ($label -and $StateLabels.Contains($label)) { $StateLabels[$label].OnComment } else { 'refine' }
    return [pscustomobject]@{ Label = $label; OnComment = $onComment }
}

# Reads the live state label and routes via OnComment in $StateLabels. A comment that
# goes on to refine sets $Run.Path to 'refine'; every other route ends the run here.
function Invoke-CommentRoute {
    param([int]$IssueNumber, [int]$PRNumber, [hashtable]$Run)
    # The one line the pull request gets: the record and acknowledgement stay on the issue.
    $linkPR = { if ($PRNumber) { Add-Comment -Number $PRNumber -Body "· Feedback routed to #$IssueNumber, see the issue." } }

    $route = Get-CommentRoute -Labels @(Get-IssueLabel -IssueNumber $IssueNumber)
    Write-Log "  Comment router: label='$($route.Label)' → OnComment='$($route.OnComment)'" -Color DarkGray

    switch ($route.OnComment) {
        'refine' {
            $start = Test-RunMayStart -IssueNumber $IssueNumber -Run refine
            if (-not $start.Allowed) { return (Stop-RunAtDoor -IssueNumber $IssueNumber -Run refine -Label $start.Label -Closed:$start.Closed) }
            $Run.Path = 'refine'
            & $linkPR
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
            $queued = Start-Revision -IssueNumber $IssueNumber
            & $linkPR
            return $queued
        }
        'ack' {
            Add-Comment -Number $IssueNumber -Body "· comment noted"
            & $linkPR
            return $true
        }
        default {
            Write-Log "  Comment on #$IssueNumber in state '$($route.Label)' — skipped (OnComment='')." -Color DarkGray
            return $true
        }
    }
}

# ── refine path — refine -> architect -> plan ─────────────────────────────────

# Decision: the issue is open — its REST state (Read-Issue), lowercase 'open' or 'closed'.
function Test-IssueOpen {
    param([string]$State)
    return $State -ceq 'open'
}

# Decision: the issue carries the owner's human:approval label.
function Test-ApprovalLabel {
    param($Labels = @())
    return @($Labels) -contains 'human:approval'
}

# Decision: a planned issue — on human:approval, that is a PR held for the owner's merge.
function Test-HeldForMerge {
    param($State = $null)
    return [bool]($State -and $State.readiness.planned.done)
}

# Decision: the issue is refined and still has open questions.
function Test-WaitsOnDecisions {
    param($State = $null)
    return [bool]($State -and $State.readiness.refined.done -and
                  @($State.open_questions | Where-Object { $_ }).Count -gt 0)
}

# Decision: what the answer check found — 'pause' (its outcome's Follows), 'error' (the
# engine gave no checked answer on the reply), 'no-reply' (no new owner comment to
# judge), 'open' (questions remain) or 'answered'.
function Get-AnswerCheckVerdict {
    param($Check, [string]$Follows)
    if ($Follows -eq 'pause')     { return 'pause' }
    if ($Check.Error)             { return 'error' }
    if (-not $Check.Evaluated)    { return 'no-reply' }
    if ($Check.Open -gt 0)        { return 'open' }
    return 'answered'
}

# Decision: the outcome plan ended on — the one it returned, or 'done' when it returned none.
function Get-PlanOutcome {
    param($Planned = $null)
    if ($Planned) { return "$($Planned.Outcome)" }
    return 'done'
}

# -From refine: refine -> architect -> plan. Grants agent:backlog when nothing waits on
# the owner, asks in the issue otherwise, and ends a split issue at agent:split.
function Invoke-RefinePath {
    param([int]$IssueNumber, $Meta, [hashtable]$Run)
    $MaxRetries = $OrchestratorConfig.MaxRetries # attempts per round — the settings table, lib/Config.ps1

    Write-Log "━━━ Orchestrator (Refine): issue #$IssueNumber — $($Meta.title)" -Color Cyan
    $labels = @($Meta.labels)
    if (-not (Test-IssueOpen -State $Meta.state)) {
        Write-Log "  Issue #$IssueNumber is $($Meta.state) — skipping alignment." -Color DarkGray
        return $false
    }

    # A planned issue on human:approval is a PR held for the owner's merge: it
    # carries no agent:* label (#225), and a comment on it must not re-plan it.
    # An owner's human:approval on a new, unplanned issue is a hold request and
    # is refined as usual (Set-AgentState keeps the request in the carrier).
    if (Test-ApprovalLabel -Labels $labels) {
        if (Test-HeldForMerge -State (Get-IssueState -IssueNumber $IssueNumber)) {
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
    # them; already asked: the hand-over without a message, so no second copy is posted.
    $state = Get-IssueState -IssueNumber $IssueNumber
    if (Test-WaitsOnDecisions -State $state) {
        $check   = Invoke-AnswerCheck -IssueNumber $IssueNumber
        $verdict = Get-AnswerCheckVerdict -Check $check -Follows (Get-StageOutcome -Outcome $check.Outcome).Follows
        switch ($verdict) {
            'pause' {
                Suspend-ForUsageLimit -IssueNumber $IssueNumber -Until (Get-PauseUntil -ResumeAt $check.ResumeAt)
                return $false
            }
            'error' {
                # Nothing judged: the run ends red at agent:refining, and the recovery pass
                # restarts it — the owner never has to comment twice (#655).
                Stop-Stage -Outcome $check.Outcome -Message $check.Error
            }
            'no-reply' {
                Write-Log "⏸ Issue #$IssueNumber waits on $($check.Open) decision(s); no new reply from the owner." -Color Yellow
                if (Test-QuestionsAsked -State $state) {
                    Submit-OwnerHandover -IssueNumber $IssueNumber -Label 'human:decision'
                } else {
                    Request-Decisions -IssueNumber $IssueNumber -Answered 0
                }
                return $false
            }
            'open' {
                Request-Decisions -IssueNumber $IssueNumber -Answered $check.Answered -ReadAt $check.ReadAt -State $check.State
                return $false
            }
        }
        # Every question answered: go on, so architect and plan re-run with the
        # decisions (refine itself short-circuits — the Agent Brief exists).
    }

    # Mark the issue as being actively refined so the board shows work in
    # progress. Set only here — after all early returns — so a no-op pass
    # (no new reply, partial answers) leaves the label unchanged.
    Set-AgentState -IssueNumber $IssueNumber -Label 'agent:refining'

    # Refine failures (model or tool errors) get the same attempt budget as
    # implementation, recorded in the issue the same way.
    $attempt = (Get-AttemptStart -State $state).Count
    $planned = $null
    while ($true) {
        try {
            $Run.Stage = 'refine'
            Invoke-Refine    -Number      $IssueNumber
            $Run.Stage = 'architect'
            Invoke-Architect -IssueNumber $IssueNumber
            $Run.Stage = 'plan'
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
                # does is the orchestrator's error, in Invoke-Orchestration.
                throw
            }
            # A failure before the agent ran, the same as the attempt before it,
            # would only repeat: the round ends at once (#565).
            $prev   = if ($ended.BeforeAgent) { Get-PreviousAttemptReason -State (Get-IssueState -IssueNumber $IssueNumber) } else { '' }
            $repeat = Get-RepeatDecision -BeforeAgent $ended.BeforeAgent -Reason $reason -PreviousReason $prev
            $attempt++
            if (-not $ended.AttemptRecorded) {
                Add-FailedAttempt -IssueNumber $IssueNumber -Stage $Run.Stage -Reason $reason -Attempt $attempt -Max $MaxRetries
            }
            if ($repeat -eq 'stop') {
                Stop-RepeatedRound -IssueNumber $IssueNumber -Stage $Run.Stage -Reason $reason
                return $false
            }
            if ((Get-AttemptVerdict -Attempt $attempt -MaxRetries $MaxRetries) -eq 'exhausted') {
                Set-AgentFailedState -IssueNumber $IssueNumber -FailedAt $Run.Stage -Reason $reason `
                    -Body "🤖❌ Refine failed after $attempt attempts at $($Run.Stage) — needs you. Every attempt is listed in the issue's **Attempts** section; comment on this issue to retry.`n``````text`n$reason`n``````"
                Write-Log "❌ Alignment error for issue #$IssueNumber : $reason" -Color Red
                return $false
            }
            Write-Log "  🔁 Refine attempt $attempt/$MaxRetries failed at $($Run.Stage) — retrying." -Color Yellow
        }
    }
    Reset-AttemptCount -IssueNumber $IssueNumber

    $state   = Get-IssueState -IssueNumber $IssueNumber
    $follows = (Get-StageOutcome -Outcome (Get-PlanOutcome -Planned $planned)).Follows

    # Split into child issues (#523): the children are refined and built, the
    # parent never is — it ends at agent:split, never agent:backlog, and the
    # recovery pass closes it once its last child closes.
    if ($follows -eq 'split') {
        Set-DecisionSection -IssueNumber $IssueNumber -State $state
        Set-AgentState -IssueNumber $IssueNumber -Label 'agent:split'
        $list = (@($planned.Children) | ForEach-Object { "- #$_" }) -join "`n"
        Add-Comment -Number $IssueNumber -Body ("🤖🧩 Split — this issue is tracked by its child issues and is never built itself.`n`n$list`n`n" +
            "Each child is refined, answered and built on its own. This issue closes when its last child closes (``agent:split``).")
        Write-Log "🧩 Issue #$IssueNumber split into $(@($planned.Children).Count) child issue(s) — agent:split." -Color Green
        return $true
    }

    # The owner chose fold or drop for an epic's dedupe question (#564): closed without a
    # pull request, with plan's close reason and note — neither agent:backlog nor
    # human:decision. A dedupe hold ('held') goes on to the readiness gate below, which
    # fails on its open question and asks the owner.
    if ($follows -eq 'close') {
        Set-DecisionSection -IssueNumber $IssueNumber -State $state
        Close-WithoutMerge -IssueNumber $IssueNumber -Reason $planned.Note -CloseReason $planned.CloseReason -DuplicateOf ([int]$planned.DuplicateOf)
        Write-Log "⏹ Issue #$IssueNumber closed as $($planned.CloseReason) — the owner's choice on its dedupe question." -Color Green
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

# ── implement round — implement -> review -> ship ─────────────────────────────

# Decision: git stash's output says it saved the working tree (anything but 'No local changes').
function Test-StashSaved {
    param($Output)
    return [bool]($Output -notmatch 'No local changes')
}

# Decision: the first non-blank line of a failure reason ($null when it has none).
function Get-FirstReasonLine {
    param([string]$Reason)
    return ($Reason -split '\r?\n' | Where-Object { $_.Trim() } | Select-Object -First 1)
}

# Decision: the owner's message for a round that ends on 'fail' — the stage's own
# (-OwnerMessage) when it wrote one, else the 🤖❌ comment with the error block of
# -Reason and the outcome's -Advice when it has one.
function Format-FailComment {
    param([string]$Reason = '', [string]$Advice = '', [string]$OwnerMessage = '')
    if ($OwnerMessage) { return $OwnerMessage }
    $body = "🤖❌ Failed — needs you`n`n$(Format-ErrorBlock -Raw $Reason)"
    if ($Advice) { $body += "`n`n$Advice" }
    return $body
}

# Decision: what ship did — 'held' when it held the issue at human:approval rather than
# merging (Invoke-Ship returned $false), otherwise 'merged'.
function Get-ShipReport {
    param($Merged)
    if ($false -eq $Merged) { return 'held' }
    return 'merged'
}

# -From implement: one round of implement -> review -> ship. One budget of $MaxRetries
# attempts per round covers every failure after agent:backlog — an implement error,
# failing tests, a review rejection, red CI on the PR, a merge conflict found in ship.
# A failed attempt is recorded in the issue (Add-FailedAttempt) and the next one
# re-implements on top of the existing branch with that history in its prompt. The
# count lives in the issue, so a lost runner resumes the round rather than restarting it.
function Invoke-ImplementRound {
    param([int]$IssueNumber, $Meta, [switch]$Force, [hashtable]$Run)
    $MaxRetries = $OrchestratorConfig.MaxRetries # attempts per round — the settings table, lib/Config.ps1

    Write-Log "━━━ Orchestrator (Implement): issue #$IssueNumber — $($Meta.title)" -Color Cyan

    # ── backlog → implementing ────────────────────────────────────────────
    Set-AgentState -IssueNumber $IssueNumber -Label 'agent:implementing'

    $stashOut    = git stash 2>&1
    $Run.Stashed = Test-StashSaved -Output $stashOut

    $start    = Get-AttemptStart -State (Get-IssueState -IssueNumber $IssueNumber)
    $attempt  = $start.Count
    $retrying = $start.Retrying

    while ($true) {
        $Run.Stage = 'implement'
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
                # Caught here: the round's own catch would retry or fail an issue that is closed.
                try { $null = Open-FollowUps -IssueNumber $IssueNumber }
                catch { Write-Log "  ⚠️ Could not open the follow-ups of #${IssueNumber}: $_" -Color Yellow }
                Write-Log "🎉 Issue #$IssueNumber complete — already implemented; closed without PR." -Color Green
                return
            }

            $branch = Get-BranchName -Number $IssueNumber -Title $Meta.title
            Assert-NotShipped -IssueNumber $IssueNumber
            $prList = gh pr list --head $branch --json number --limit 1 | ConvertFrom-Json
            if ($prList.Count -eq 0) { throw "No PR found for branch $branch after implement stage." }
            $prNum = $prList[0].number

            # A rejected review ends the stage on 'failed' (Stop-Stage): the catch
            # below counts the attempt and retries. One that sends small findings back
            # ends on 'extra_round', which counts none.
            $Run.Stage = 'review'
            $null = Invoke-Review -IssueNumber $IssueNumber -PRNumber $prNum

            $Run.Stage = 'ship'
            $merged = Invoke-Ship -IssueNumber $IssueNumber -PRNumber $prNum
            Reset-AttemptCount -IssueNumber $IssueNumber

            # Report a hold at human:approval honestly.
            switch (Get-ShipReport -Merged $merged) {
                'held'   { Write-Log "⏸ Issue #$IssueNumber implemented and held at review — merge PR #$prNum to complete." -Color Yellow }
                'merged' { Write-Log "🎉 Issue #$IssueNumber complete." -Color Green }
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
            # A GitHub read or write that failed after its retries (read_failed, #635;
            # write_failed, #645): nothing more is read or written — the run ends red and
            # the issue is re-entered later.
            if ($ended.Follows -eq 'rethrow') { throw }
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
            # The stage sent the change back without a failure and moved the label itself.
            if ($ended.Follows -eq 'again') {
                $retrying = $true
                continue
            }
            # The round ends at once: a review that used its turn budget would end the
            # same way on the same budget; an edit the engine refuses (#346) or conflict
            # markers left in a merged file (#367) are not changed by a retry either —
            # the owner's comment starts a new round that carries their guidance. A
            # stage that wrote its own message to the owner passes it on the stop.
            if ($ended.Follows -eq 'fail') {
                Set-AgentFailedState -IssueNumber $IssueNumber -FailedAt $Run.Stage -Reason $reason `
                    -Body (Format-FailComment -Reason $reason -Advice "$($ended.Advice)" -OwnerMessage $ended.OwnerMessage)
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
                Add-FailedAttempt -IssueNumber $IssueNumber -Stage $Run.Stage -Reason $reason -Attempt $attempt -Max $MaxRetries
            }
            if ($repeat -eq 'stop') {
                Stop-RepeatedRound -IssueNumber $IssueNumber -Stage $Run.Stage -Reason $reason
                return
            }
            if ((Get-AttemptVerdict -Attempt $attempt -MaxRetries $MaxRetries) -eq 'exhausted') {
                $errBlock = Format-ErrorBlock -Raw $reason
                Set-AgentFailedState -IssueNumber $IssueNumber -FailedAt $Run.Stage -Reason $reason -Body ("🤖❌ Failed after $attempt attempts — needs you`n`n" +
                    "The last attempt failed at **$($Run.Stage)**:`n`n$errBlock`n`n" +
                    "Every attempt is listed in the issue's **Attempts** section. Fix it hands-on, or explain what " +
                    "should change, then comment on this issue (for example ""retry"", or your guidance) — that " +
                    "starts a new round of $MaxRetries attempts with your comment in the agent's instructions.")
                Write-Log "⛔ Issue #$IssueNumber failed after $attempt attempts at $($Run.Stage)." -Color Red
                return
            }
            $first = Get-FirstReasonLine -Reason "$reason"
            Add-Comment -Number $IssueNumber -Body "🤖🔁 Attempt $attempt/$MaxRetries failed at **$($Run.Stage)** — $first`n`nRetrying: the next attempt re-implements with this failure in context."
            Write-Log "  🔁 Attempt $attempt/$MaxRetries failed at $($Run.Stage) — retrying." -Color Yellow
            $retrying = $true
            Set-AgentState -IssueNumber $IssueNumber -Label 'agent:implementing'
        }
    }
}

# ── return to the default branch ──────────────────────────────────────────────

# Decision: the run ended on a branch other than the default one.
function Test-MustLeaveBranch {
    param($Current, $Default)
    return [bool]($Current -and $Current -ne $Default)
}

# Decision: git status --porcelain listed a change.
function Test-WorktreeDirty {
    param($Status)
    return [bool]$Status
}

# Decision: the message of the stash the return to the default branch makes for issue
# -IssueNumber's work left on its feature branch — the one copy: the save of a build that
# outlasted its sign-in finds that stash by it (Select-BranchSwitchStash, #665).
function Format-BranchSwitchStashMessage {
    param([Parameter(Mandatory)][int]$IssueNumber)
    return "auto: pre-branch-switch from issue #$IssueNumber orchestrator"
}

# Always return to a clean, origin-synced default branch so the next issue starts fresh.
# The stash the implement round saved comes back first. Work left on the feature branch is
# stashed (Format-BranchSwitchStashMessage); the branch and its local commits are kept.
function Invoke-ReturnToDefaultBranch {
    param([int]$IssueNumber, $DefaultBranch, [bool]$Stashed)
    if ($Stashed) { git stash pop 2>&1 | Out-Null }

    $curr = git rev-parse --abbrev-ref HEAD 2>$null
    if (Test-MustLeaveBranch -Current $curr -Default $DefaultBranch) {
        if (Test-WorktreeDirty -Status (git status --porcelain 2>$null)) {
            git stash push --include-untracked --quiet `
                -m (Format-BranchSwitchStashMessage -IssueNumber $IssueNumber) 2>$null
        }
        Write-Log "  ↩ Returning to $DefaultBranch (feature branch '$curr' preserved for human review)." -Color DarkGray
        git checkout --quiet $DefaultBranch 2>$null
    }
    git fetch --quiet origin $DefaultBranch 2>$null
    git reset --hard --quiet "origin/$DefaultBranch" 2>$null
}

# ── the orchestrator ──────────────────────────────────────────────────────────

function Invoke-Orchestration {
    param([int]$IssueNumber, [ValidateSet('refine','implement','comment')] [string]$From = 'implement', [switch]$Force,
          [int]$PRNumber = 0, [long]$ReviewId = 0)

    $ctx = Get-OrchestratorContext               # run context: repo, default branch

    Assert-OrchestrationParameters -From $From -PRNumber $PRNumber -ReviewId $ReviewId
    if ($ReviewId -and -not (Test-PRFeedback -PRNumber $PRNumber -ReviewId $ReviewId)) {
        Write-Log "  Review $ReviewId on PR #$PRNumber is an Approve, empty, or not the owner's — nothing to route." -Color DarkGray
        return $false
    }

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
    # A comment's run is known only once the router reads the label; it asks there.
    if ($From -ne 'comment') {
        $start = Test-RunMayStart -IssueNumber $IssueNumber -Run $From
        if ($start.ReEntry) {
            # A failed issue re-enters through Restart-Issue, once (the owner's decision on #424).
            Write-Log "  ↩ Issue #$IssueNumber carries $($start.Label) — refine re-enters it instead." -Color Yellow
            $null = Restart-FailedIssue -IssueNumber $IssueNumber
            return $false
        }
        if (-not $start.Allowed) { return (Stop-RunAtDoor -IssueNumber $IssueNumber -Run $From -Label $start.Label -Closed:$start.Closed) }
        # An implement run waits while the issue has an open blocker: the label stays as it is.
        if ($From -eq 'implement' -and (Test-IssueBlocked -Summary (Get-IssueDependencySummary -IssueNumber $IssueNumber))) {
            return (Stop-BlockedAtDoor -IssueNumber $IssueNumber)
        }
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

    # Shared with the path edges: the path taken, the stage running (the error below
    # names it) and whether the implement round stashed the working tree.
    $run = @{ Path = $From; Stage = $From; Stashed = $false }

    try {
        # Over REST (Read-Issue): a failed read ends the run red, never with an empty title,
        # label list or state (#645).
        $meta = Read-Issue -IssueNumber $IssueNumber -What 'run start'

        # Each path's output is the run's output; a path that ends the run ends it here.
        # The comment router runs first, so the comment job in orchestrator.yml has one entry point.
        if ($run.Path -eq 'comment') {
            Invoke-CommentRoute -IssueNumber $IssueNumber -PRNumber $PRNumber -Run $run
            if ($run.Path -ne 'refine') { return }
        }
        if ($run.Path -eq 'refine') {
            Invoke-RefinePath -IssueNumber $IssueNumber -Meta $meta -Run $run
            return
        }
        Invoke-ImplementRound -IssueNumber $IssueNumber -Meta $meta -Force:$Force -Run $run

    } catch {
        # A GitHub read or write that failed after its retries (read_failed, the owner's
        # decision on #635; write_failed, #645), or a reply the engine gave no checked
        # answer on (unchecked_reply, #655), is not the issue's failure: logged and
        # rethrown, so the run ends red with no 🤖❌ comment and no agent:failed; the hourly
        # pass or the next event re-enters it.
        $ended = Get-StageOutcome -ErrorRecord $_
        if ($ended.Follows -eq 'rethrow') {
            Write-Log "❌ Issue #$IssueNumber ended on $($ended.Outcome) — the run ends red, its label left as it is:`n$(Format-ErrorBlock -Raw $ended.Reason)" -Color Red
            throw
        }
        # ── any error → failed ────────────────────────────────────────────────
        # Through the agent:failed hand-over: the error comment is posted first, so it is
        # there even when the label cannot move (#480); a label that cannot move ends the run red.
        Write-Log "❌ Orchestrator error for issue #$IssueNumber : $_" -Color Red
        Set-AgentFailedState -IssueNumber $IssueNumber -FailedAt $run.Stage -Reason $_.Exception.Message `
            -Body "🤖❌ Orchestrator Error`n`n$(Format-ErrorBlock -Raw "$_")"
    } finally {
        Release-OrchestratorLock
        Invoke-ReturnToDefaultBranch -IssueNumber $IssueNumber -DefaultBranch $ctx.DefaultBranch -Stashed $run.Stashed
    }
}
