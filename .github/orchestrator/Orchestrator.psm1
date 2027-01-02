#Requires -Version 7.0
# The public surface is Orchestrator.psd1 FunctionsToExport, so that commands resolve without loading the module.

$ErrorActionPreference = 'Stop'

# lib — dependencies first
. "$PSScriptRoot\lib\EngineConfig.ps1"
. "$PSScriptRoot\lib\Config.ps1"
. "$PSScriptRoot\lib\Util.ps1"
. "$PSScriptRoot\TemplateRecord.ps1"
. "$PSScriptRoot\TemplateVersion.ps1"
. "$PSScriptRoot\lib\GitHub.ps1"
. "$PSScriptRoot\lib\MergeRules.ps1"
. "$PSScriptRoot\lib\ReviewEvidence.ps1"

# engines — the adapter of the engine the Engine setting names

# Matched ignoring case and loaded by its own name: the setting is lowercase, the file PascalCase, and the runners' file system is case-sensitive.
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

# stages
. "$PSScriptRoot\stages\Refine.ps1"
. "$PSScriptRoot\stages\Architect.ps1"
. "$PSScriptRoot\stages\Plan.ps1"
. "$PSScriptRoot\stages\Implement.ps1"
. "$PSScriptRoot\stages\Review.ps1"
. "$PSScriptRoot\stages\Ship.ps1"


# -- The orchestrator ---------------------------------------------------------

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

function Stop-RunAtDoor {
    param([int]$IssueNumber, [string]$Run, [string]$Label, [switch]$Closed)
    $door = Get-DoorDecision -IssueNumber $IssueNumber -Run $Run -Label $Label -Closed $Closed.IsPresent
    Write-Log $door.Message -Color Yellow
    if ($door.CheckShipped -and (Test-IssueShipped -IssueNumber $IssueNumber)) { Add-ShippedStopComment -IssueNumber $IssueNumber }
    return $false
}

function Stop-BlockedAtDoor {
    param([int]$IssueNumber)
    $blockers = @(Get-OpenBlockers -IssueNumber $IssueNumber)
    Write-Log "  ⏸ Issue #$IssueNumber waits on open blockers ($(($blockers | ForEach-Object { "#$($_.Number)" }) -join ', ')) — no build started." -Color Yellow
    if (Test-BlockedNoteDue -SignalComments @(Get-SignalComments -IssueNumber $IssueNumber) -Blockers $blockers) {
        Add-Comment -Number $IssueNumber -Body (Format-BlockedNote -Blockers $blockers)
    }
    return $false
}

function Assert-OrchestrationParameters {
    param([string]$From, [int]$PRNumber, [long]$ReviewId)
    if (($PRNumber -or $ReviewId) -and $From -ne 'comment') { throw "-PRNumber and -ReviewId go with -From comment only." }
    if ($ReviewId -and -not $PRNumber) { throw "-ReviewId needs the -PRNumber it was submitted on." }
}

# Any recorded attempt makes the round a retry, so a revision or a conflict round goes on from the existing branch and PR instead of skipping on the open PR.
function Get-AttemptStart {
    param($State = $null)
    $count = if ($State -and $State.PSObject.Properties['attempt_count']) { [int]$State.attempt_count } else { 0 }
    return [pscustomobject]@{
        Count    = $count
        Retrying = $count -gt 0 -or @($State.attempts | Where-Object { $_ }).Count -gt 0
    }
}

# -SpentBody and -SpentLog are the path's own texts for a spent budget, each given the new attempt count.
function Complete-FailedAttempt {
    param([int]$IssueNumber, [string]$Stage, $Ended, [int]$Attempt, [int]$Max, [scriptblock]$SpentBody, [scriptblock]$SpentLog)
    # Read before this attempt is recorded. A failure before the agent ran that repeats the last one would only repeat again (#565).
    $previous = if ($Ended.BeforeAgent) { Get-PreviousAttemptReason -State (Get-IssueState -IssueNumber $IssueNumber) } else { '' }
    $repeat   = Get-RepeatDecision -BeforeAgent $Ended.BeforeAgent -Reason $Ended.Reason -PreviousReason $previous
    $count    = $Attempt + 1
    # A second entry would duplicate the run number of an attempt the stage recorded itself.
    if (-not $Ended.AttemptRecorded) {
        Add-FailedAttempt -IssueNumber $IssueNumber -Stage $Stage -Reason $Ended.Reason -Attempt $count -Max $Max
    }
    $retry = $false
    if ($repeat -eq 'stop') {
        Stop-RepeatedRound -IssueNumber $IssueNumber -Stage $Stage -Reason $Ended.Reason
    } elseif ($count -ge $Max) {
        Set-AgentFailedState -IssueNumber $IssueNumber -FailedAt $Stage -Reason $Ended.Reason -Body (& $SpentBody $count)
        Write-Log (& $SpentLog $count) -Color Red
    } else {
        $retry = $true
    }
    return [pscustomobject]@{ Attempt = $count; Retry = $retry }
}

# ── comment router — central dispatch for every owner comment ─────────────────

function Get-CommentRoute {
    param($Labels = @())
    $label     = @($Labels | Where-Object { $StateLabels.Contains($_) }) | Select-Object -First 1
    $onComment = if ($label -and $StateLabels.Contains($label)) { $StateLabels[$label].OnComment } else { 'refine' }
    return [pscustomobject]@{ Label = $label; OnComment = $onComment }
}

# A comment that goes on to refine sets $Run.Path to 'refine'; every other route ends the run here.
function Invoke-CommentRoute {
    param([int]$IssueNumber, [int]$PRNumber, [hashtable]$Run)
    # The one line the pull request gets: the record and acknowledgement stay on the issue (#537).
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

function Test-IssueOpen {
    param([string]$State)
    return $State -ceq 'open'
}

function Test-WaitsOnDecisions {
    param($State = $null)
    return [bool]($State -and $State.readiness.refined.done -and
                  @($State.open_questions | Where-Object { $_ }).Count -gt 0)
}

function Get-AnswerCheckVerdict {
    param($Check, [string]$Follows)
    if ($Follows -eq 'pause')     { return 'pause' }
    if ($Check.Error)             { return 'error' }
    if (-not $Check.Evaluated)    { return 'no-reply' }
    if ($Check.Open -gt 0)        { return 'open' }
    return 'answered'
}

# Returns whether the run goes on to refine, architect and plan.
function Resolve-OwnerReply {
    param([int]$IssueNumber, $State)
    if (-not (Test-WaitsOnDecisions -State $State)) { return $true }

    $check   = Invoke-AnswerCheck -IssueNumber $IssueNumber
    $verdict = Get-AnswerCheckVerdict -Check $check -Follows (Get-StageOutcome -Outcome $check.Outcome).Follows
    switch ($verdict) {
        'pause' {
            Suspend-ForUsageLimit -IssueNumber $IssueNumber -Until (Get-PauseUntil -ResumeAt $check.ResumeAt)
        }
        'error' {
            # Ends red at agent:refining, where the recovery pass restarts it: the owner never has to comment twice (#655).
            Stop-Stage -Outcome $check.Outcome -Message $check.Error
        }
        'no-reply' {
            # A pause, a retry or a stopped run may have cleared human:decision, so it is set again; questions already asked are not posted twice.
            Write-Log "⏸ Issue #$IssueNumber waits on $($check.Open) decision(s); no new reply from the owner." -Color Yellow
            if (Test-QuestionsAsked -State $State) {
                Submit-OwnerHandover -IssueNumber $IssueNumber -Label 'human:decision'
            } else {
                Request-Decisions -IssueNumber $IssueNumber -Answered 0
            }
        }
        'open' {
            Request-Decisions -IssueNumber $IssueNumber -Answered $check.Answered -ReadAt $check.ReadAt -State $check.State
        }
    }
    return $verdict -eq 'answered'
}

# Returns how plan ended, or $null when the round ended before that.
function Invoke-PlanningStages {
    param([int]$IssueNumber, $State, [hashtable]$Run)
    $MaxRetries = $OrchestratorConfig.MaxRetries
    Set-AgentState -IssueNumber $IssueNumber -Label 'agent:refining'

    $attempt = (Get-AttemptStart -State $State).Count
    while ($true) {
        try {
            $Run.Stage = 'refine'
            Invoke-Refine    -Number      $IssueNumber
            $Run.Stage = 'architect'
            Invoke-Architect -IssueNumber $IssueNumber
            $Run.Stage = 'plan'
            $planned = @(Invoke-Plan -Number $IssueNumber) |
                Where-Object { $_ -and $_.PSObject.Properties['Outcome'] } | Select-Object -Last 1
            if ($planned) { return $planned }
            return [pscustomobject]@{ Outcome = 'done' }
        } catch {
            $ended = Get-StageOutcome -ErrorRecord $_
            if ($ended.Follows -eq 'pause') {
                Suspend-ForUsageLimit -IssueNumber $IssueNumber -Until (Get-PauseUntil -ResumeAt $ended.ResumeAt)
                return $null
            }
            if ($ended.Follows -ne 'retry') { throw }

            $failed = Complete-FailedAttempt -IssueNumber $IssueNumber -Stage $Run.Stage -Ended $ended -Attempt $attempt -Max $MaxRetries -SpentBody {
                param($Count)
                "🤖❌ Refine failed after $Count attempts at $($Run.Stage) — needs you. Every attempt is listed in the issue's **Attempts** section; comment on this issue to retry.`n``````text`n$($ended.Reason)`n``````"
            } -SpentLog { "❌ Alignment error for issue #$IssueNumber : $($ended.Reason)" }
            if (-not $failed.Retry) { return $null }
            $attempt = $failed.Attempt
            Write-Log "  🔁 Refine attempt $attempt/$MaxRetries failed at $($Run.Stage) — retrying." -Color Yellow
        }
    }
}

# Returns whether nothing waits on the owner.
function Complete-Planning {
    param([int]$IssueNumber, $Planned)
    Reset-AttemptCount -IssueNumber $IssueNumber
    $state = Get-IssueState -IssueNumber $IssueNumber

    # The children are built, never the parent; the recovery pass closes it after its last child (#523).
    if ((Get-StageOutcome -Outcome "$($Planned.Outcome)").Follows -eq 'split') {
        Set-DecisionSection -IssueNumber $IssueNumber -State $state
        Set-AgentState -IssueNumber $IssueNumber -Label 'agent:split'
        $list = (@($Planned.Children) | ForEach-Object { "- #$_" }) -join "`n"
        Add-Comment -Number $IssueNumber -Body ("🤖🧩 Split — this issue is tracked by its child issues and is never built itself.`n`n$list`n`n" +
            "Each child is refined, answered and built on its own. This issue closes when its last child closes (``agent:split``).")
        Write-Log "🧩 Issue #$IssueNumber split into $(@($Planned.Children).Count) child issue(s) — agent:split." -Color Green
        return $true
    }

    if (Test-Readiness -State $state) {
        Set-DecisionSection -IssueNumber $IssueNumber -State $state
        Set-AgentState -IssueNumber $IssueNumber -Label 'agent:backlog'
        Add-Comment -Number $IssueNumber -Body "🤖✅ Ready — refined, architected and planned, with nothing waiting on you. Implementation starts automatically (agent:backlog)."
        Write-Log "✅ Issue #$IssueNumber aligned — agent:backlog granted." -Color Green
        return $true
    }

    Request-Decisions -IssueNumber $IssueNumber
    Write-Log "⏸ Issue #$IssueNumber NOT aligned — waiting on the owner's decision(s)." -Color Yellow
    return $false
}

function Invoke-RefinePath {
    param([int]$IssueNumber, $Meta, [hashtable]$Run)
    Write-Log "━━━ Orchestrator (Refine): issue #$IssueNumber — $($Meta.title)" -Color Cyan
    if (-not (Test-IssueOpen -State $Meta.state)) {
        Write-Log "  Issue #$IssueNumber is $($Meta.state) — skipping alignment." -Color DarkGray
        return $false
    }
    # On a planned issue human:approval is a PR held for the owner's merge (#225); on an unplanned one it asks for a hold, and refine goes on.
    if (@($Meta.labels) -contains 'human:approval' -and (Get-IssueState -IssueNumber $IssueNumber).readiness.planned.done) {
        Write-Log "  Issue #$IssueNumber is held for the owner's merge — skipping alignment." -Color DarkGray
        return $false
    }
    $null = Add-IssueToBoard -IssueNumber $IssueNumber

    $state = Get-IssueState -IssueNumber $IssueNumber
    if (-not (Resolve-OwnerReply -IssueNumber $IssueNumber -State $state)) { return $false }
    $planned = Invoke-PlanningStages -IssueNumber $IssueNumber -State $state -Run $Run
    if (-not $planned) { return $false }
    return Complete-Planning -IssueNumber $IssueNumber -Planned $planned
}

# ── implement round — implement -> review -> ship ─────────────────────────────

function Format-FailComment {
    param([string]$Reason = '', [string]$Advice = '', [string]$OwnerMessage = '')
    if ($OwnerMessage) { return $OwnerMessage }
    $body = "🤖❌ Failed — needs you`n`n$(Format-ErrorBlock -Raw $Reason)"
    if ($Advice) { $body += "`n`n$Advice" }
    return $body
}

# One budget of attempts covers every failure after agent:backlog. The count lives in the issue, so a lost runner resumes the round rather than restarting it.
function Invoke-ImplementRound {
    param([int]$IssueNumber, $Meta, [switch]$Force, [hashtable]$Run)
    $MaxRetries = $OrchestratorConfig.MaxRetries

    Write-Log "━━━ Orchestrator (Implement): issue #$IssueNumber — $($Meta.title)" -Color Cyan

    Set-AgentState -IssueNumber $IssueNumber -Label 'agent:implementing'

    $before = git rev-parse --verify --quiet refs/stash
    git stash 2>&1 | Out-Null
    $saved  = git rev-parse --verify --quiet refs/stash
    if ($saved -ne $before) { $Run.Stash = $saved }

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
                # No pull request merged, so no agent:shipped, which means a merge (#522).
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

            $Run.Stage = 'review'
            $null = Invoke-Review -IssueNumber $IssueNumber -PRNumber $prNum

            $Run.Stage = 'ship'
            $merged = Invoke-Ship -IssueNumber $IssueNumber -PRNumber $prNum
            Reset-AttemptCount -IssueNumber $IssueNumber

            # An empty result counts as merged, so this is no plain -not.
            if ($false -eq $merged) {
                Write-Log "⏸ Issue #$IssueNumber implemented and held at review — merge PR #$prNum to complete." -Color Yellow
            } else {
                Write-Log "🎉 Issue #$IssueNumber complete." -Color Green
            }
            return
        } catch {
            $ended  = Get-StageOutcome -ErrorRecord $_
            $reason = $ended.Reason
            if ($ended.Follows -eq 'pause') {
                Suspend-ForUsageLimit -IssueNumber $IssueNumber -Until (Get-PauseUntil -ResumeAt $ended.ResumeAt)
                return
            }
            # A failed GitHub read or write (#635, #645): nothing more is read or written, and the issue is re-entered later.
            if ($ended.Follows -eq 'rethrow') { throw }
            # Merged by hand mid-round (#377): not a failure. The label is read after any other failure too, so no retry starts for it.
            if ($ended.Follows -eq 'stop' -or (Test-IssueShipped -IssueNumber $IssueNumber)) {
                Add-ShippedStopComment -IssueNumber $IssueNumber
                Write-Log "⏹ Issue #$IssueNumber already shipped — round stopped." -Color Yellow
                return
            }
            # The stage moved the label itself, and no attempt is counted.
            if ($ended.Follows -eq 'again') {
                $retrying = $true
                continue
            }
            # A retry would end the same way: a used-up review budget, a refused edit (#346), conflict markers left in a file (#367).
            if ($ended.Follows -eq 'fail') {
                Set-AgentFailedState -IssueNumber $IssueNumber -FailedAt $Run.Stage -Reason $reason `
                    -Body (Format-FailComment -Reason $reason -Advice "$($ended.Advice)" -OwnerMessage $ended.OwnerMessage)
                Write-Log "⛔ Issue #$IssueNumber — $reason" -Color Red
                return
            }
            if ($ended.Follows -ne 'retry') { throw }

            $failed = Complete-FailedAttempt -IssueNumber $IssueNumber -Stage $Run.Stage -Ended $ended -Attempt $attempt -Max $MaxRetries -SpentBody {
                param($Count)
                "🤖❌ Failed after $Count attempts — needs you`n`n" +
                "The last attempt failed at **$($Run.Stage)**:`n`n$(Format-ErrorBlock -Raw $reason)`n`n" +
                "Every attempt is listed in the issue's **Attempts** section. Fix it hands-on, or explain what " +
                "should change, then comment on this issue (for example ""retry"", or your guidance) — that " +
                "starts a new round of $MaxRetries attempts with your comment in the agent's instructions."
            } -SpentLog { param($Count) "⛔ Issue #$IssueNumber failed after $Count attempts at $($Run.Stage)." }
            if (-not $failed.Retry) { return }
            $attempt = $failed.Attempt

            $first = $reason -split '\r?\n' | Where-Object { $_.Trim() } | Select-Object -First 1
            Add-Comment -Number $IssueNumber -Body "🤖🔁 Attempt $attempt/$MaxRetries failed at **$($Run.Stage)** — $first`n`nRetrying: the next attempt re-implements with this failure in context."
            Write-Log "  🔁 Attempt $attempt/$MaxRetries failed at $($Run.Stage) — retrying." -Color Yellow
            $retrying = $true
            Set-AgentState -IssueNumber $IssueNumber -Label 'agent:implementing'
        }
    }
}

# ── return to the default branch ──────────────────────────────────────────────

# The save of a build that outlasted its sign-in finds the stash by this message (Select-BranchSwitchStash, #665).
function Format-BranchSwitchStashMessage {
    param([Parameter(Mandatory)][int]$IssueNumber)
    return "auto: pre-branch-switch from issue #$IssueNumber orchestrator"
}

function Invoke-ReturnToDefaultBranch {
    param([int]$IssueNumber, $DefaultBranch, [string]$Stash)
    # By commit id: the build may have put a newer stash on top of the round's own (#774).
    $ref = if ($Stash) { git stash list --format='%H %gd' | Where-Object { $_.StartsWith("$Stash ") } | ForEach-Object { $_.Split(' ')[1] } }
    if ($ref) { git stash pop $ref 2>&1 | Out-Null }

    $curr = git rev-parse --abbrev-ref HEAD 2>$null
    if ($curr -and $curr -ne $DefaultBranch) {
        if (git status --porcelain 2>$null) {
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
    # -PRNumber and -ReviewId: the owner's feedback on the issue's pull request (#537).
    param([int]$IssueNumber, [ValidateSet('refine','implement','comment')] [string]$From = 'implement', [switch]$Force,
          [int]$PRNumber = 0, [long]$ReviewId = 0)

    $ctx = Get-OrchestratorContext

    Assert-OrchestrationParameters -From $From -PRNumber $PRNumber -ReviewId $ReviewId
    if ($ReviewId -and -not (Test-PRFeedback -PRNumber $PRNumber -ReviewId $ReviewId)) {
        Write-Log "  Review $ReviewId on PR #$PRNumber is an Approve, empty, or not the owner's — nothing to route." -Color DarkGray
        return $false
    }

    # The workflow's own author check misses the refine backfill and an owner comment on an outsider's issue (#312).
    if (-not (Test-TrustedAuthor -IssueNumber $IssueNumber)) {
        Write-Log "  ⛔ Issue #$IssueNumber was opened by an outside contributor — not processed." -Color Yellow
        if ($From -eq 'comment') {
            Add-Comment -Number $IssueNumber -Body '· not processed — opened by an outside contributor; open your own issue to adopt it'
        }
        return $false
    }

    # A comment's run is known only once the router reads the label; the start rule is asked there (#424).
    if ($From -ne 'comment') {
        $start = Test-RunMayStart -IssueNumber $IssueNumber -Run $From
        if ($start.ReEntry) {
            Write-Log "  ↩ Issue #$IssueNumber carries $($start.Label) — refine re-enters it instead." -Color Yellow
            $null = Restart-FailedIssue -IssueNumber $IssueNumber
            return $false
        }
        if (-not $start.Allowed) { return (Stop-RunAtDoor -IssueNumber $IssueNumber -Run $From -Label $start.Label -Closed:$start.Closed) }
        if ($From -eq 'implement' -and (Test-IssueBlocked -Summary (Get-IssueDependencySummary -IssueNumber $IssueNumber))) {
            return (Stop-BlockedAtDoor -IssueNumber $IssueNumber)
        }
    }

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

    # GitHub skips hourly schedules, so the queue must not wait on the reconcile job (#306).
    try { Resume-PausedIssues } catch { Write-Log "  ⚠️ Resume-PausedIssues failed: $_" -Color Yellow }

    if (-not (Acquire-OrchestratorLock -IssueNumber $IssueNumber)) {
        Write-Log "  ⏳ Issue #$IssueNumber is locked by another process — skipping." -Color Yellow
        return
    }

    $run = @{ Path = $From; Stage = $From; Stash = '' }

    try {
        $meta = Read-Issue -IssueNumber $IssueNumber -What 'run start'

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
        # A failed GitHub read or write (#635, #645) or an unchecked reply (#655) is not the issue's failure:
        # the run ends red, and the hourly pass or the next event re-enters it.
        $ended = Get-StageOutcome -ErrorRecord $_
        if ($ended.Follows -eq 'rethrow') {
            Write-Log "❌ Issue #$IssueNumber ended on $($ended.Outcome) — the run ends red, its label left as it is:`n$(Format-ErrorBlock -Raw $ended.Reason)" -Color Red
            throw
        }
        Write-Log "❌ Orchestrator error for issue #$IssueNumber : $_" -Color Red
        # The error comment is posted before the label, so it is there even when the label cannot move (#480).
        Set-AgentFailedState -IssueNumber $IssueNumber -FailedAt $run.Stage -Reason $_.Exception.Message `
            -Body "🤖❌ Orchestrator Error`n`n$(Format-ErrorBlock -Raw "$_")"
    } finally {
        Release-OrchestratorLock
        Invoke-ReturnToDefaultBranch -IssueNumber $IssueNumber -DefaultBranch $ctx.DefaultBranch -Stash $run.Stash
    }
}
