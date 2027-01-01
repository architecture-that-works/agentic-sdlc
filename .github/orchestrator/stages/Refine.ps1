#Requires -Version 7.0
<#
.SYNOPSIS
    Refine stage — structure the issue, question it, and ask the owner the
    choices that are theirs (Rule 1 of the refine skill).

.DESCRIPTION
    Orchestrator library — loaded by Orchestrator.psm1, whose orchestrator runs
    refine → architect → plan (Invoke-Orchestration -From refine) and grants
    agent:backlog when the readiness gate clears (refined + architected + planned,
    zero open questions).

        Invoke-Refine        structure the body, estimate and priority, then the
                             questioning: Agent Brief plus open / decided questions
        Request-Decisions    ask the open questions in the issue (human:decision)
        Invoke-AnswerCheck   read the owner's reply back into decided_questions, and
                             rewrite the Requirements / Acceptance Criteria lines a
                             decision changes (body_changes)
        Invoke-Questioning   refine's questioning: the checked answer for the issue

    Every model answer here is checked by the engine against a schema beside the
    refine skill: structure.schema.json (the body rewrite, estimate and priority),
    answer.schema.json (the questioning) and answer-check.schema.json.

    Every artefact lives in the issue body, the only cross-runtime state; there are no local planning files.
#>

$ErrorActionPreference = 'Stop'
# Module-internal library -- loaded by Orchestrator.psm1 (which loads Config.ps1 first).
# Not dot-sourced individually; declares no top-level param(): dot-sourcing runs it in the caller's scope.

# -- Refine (Backlog toll-gate) ------------------------------------------------
# Every function below is a pure decision (inputs in, a value out: no gh, engine, file,
# clock or log call) or a thin edge that does its effects and switches only on the value
# a decision returned. The decisions are private and sit directly above their edge.

# The body is missing a heading when it lacks **<Name>**.
function Get-MissingIssueHeadings {
    param($Body, $HeadingNames)
    @($HeadingNames | Where-Object { $Body -notmatch [regex]::Escape("**$_**") })
}

# Short-circuit: a prior pass that completed refinement posts a "· refined —" comment
# AND injects the AGENT-BRIEF marker via refine's questioning. Both must be present —
# the marker proves the questioning ran on the current carrier, the comment proves
# estimate/priority were addressed. Returns 'skip' or 'proceed'.
function Get-RefineShortCircuit {
    param($Missing, $CommentBodies, $Body, [string]$BriefBeginMarker)
    $hasRefinedMarker = @($CommentBodies | Where-Object { $_ -like '* refined*' }).Count -gt 0
    $hasBriefMarker   = $Body -like "*$BriefBeginMarker*"
    if (@($Missing).Count -eq 0 -and $hasRefinedMarker -and $hasBriefMarker) { 'skip' } else { 'proceed' }
}

# The estimate -Value holds when it is on -EstimateScale, as an integer; else $null.
function Get-EstimateOnScale {
    param($Value, $EstimateScale)
    if ("$Value" -in @($EstimateScale | ForEach-Object { "$_" })) { return [int]"$Value" }
    return $null
}

# What the structure call must do. Fields is the project's field values, or $null when
# there are none to read (no board, gh failed, or the issue is not on it): then the board is
# left alone, so known-good manual values are never overwritten and nothing is written to
# a board the issue is not on. The estimate is still asked for when the carrier records
# none (CarrierEstimate), and recorded in the carrier only (#564): plan's epic test reads
# the carrier. A value off its scale (an old P0, an estimate of 4) counts as unset.
# boardEstimate is the on-scale estimate the board holds, which refine records too.
function Get-RefineFieldNeeds {
    param($Missing, $Fields, $EstimateScale, $PriorityScale, $CarrierEstimate = $null)
    $needsBody = @($Missing).Count -gt 0
    if ($null -eq $Fields) {
        $boardEstimate    = $null
        $needsEstimate    = $null -eq (Get-EstimateOnScale -Value $CarrierEstimate -EstimateScale $EstimateScale)
        $needsPriority    = $false
        $fieldsUnreadable = $true
    } else {
        $boardEstimate    = Get-EstimateOnScale -Value $Fields.estimate -EstimateScale $EstimateScale
        $needsEstimate    = $null -eq $boardEstimate
        $needsPriority    = "$($Fields.priority)" -cnotin $PriorityScale
        $fieldsUnreadable = $false
    }
    [pscustomobject]@{
        needsBody          = $needsBody
        needsEstimate      = $needsEstimate
        needsPriority      = $needsPriority
        # Body, estimate and priority all set: no structure call, the questioning still runs.
        needsStructureCall = $needsBody -or $needsEstimate -or $needsPriority
        fieldsUnreadable   = $fieldsUnreadable
        boardEstimate      = $boardEstimate
    }
}

# The estimate refine records in the carrier, or $null for no write: the one the engine
# just set (NewEstimate), else the on-scale one found on the board (BoardEstimate) —
# never a write that changes nothing (CarrierEstimate).
function Get-RefineCarrierEstimate {
    param($NewEstimate, $BoardEstimate, $CarrierEstimate)
    $value = if ($null -ne $NewEstimate) { $NewEstimate } else { $BoardEstimate }
    if ($null -eq $value -or "$value" -eq "$CarrierEstimate") { return $null }
    return [int]$value
}

# The carrier's recorded estimate, or $null when it records none.
function Get-CarrierEstimateValue {
    param($State)
    if ($State -and $State.PSObject.Properties['estimate']) { return $State.estimate }
    return $null
}

# Records -Estimate in the issue's carrier (`estimate`), the one record plan's epic test
# reads. A carrier that cannot be read is logged and left alone.
function Save-RefineEstimate {
    param([int]$IssueNumber, [int]$Estimate)
    $state = Get-IssueState -IssueNumber $IssueNumber
    if ($null -eq $state) {
        Write-Log "  ⚠️ Could not load planning state for #${IssueNumber} — estimate $Estimate not recorded." -Color Yellow
        return
    }
    $state | Add-Member -NotePropertyName estimate -NotePropertyValue $Estimate -Force
    Set-PlanningState -IssueNumber $IssueNumber -State $state
}

# The already-refined pass records the estimate when the carrier has none: the board's
# on-scale value, else one estimate-only engine call, written to the carrier only.
function Complete-RefinedEstimate {
    param([int]$IssueNumber, $Issue)
    $state = Get-IssueState -IssueNumber $IssueNumber
    if ($null -eq $state -or $null -ne (Get-EstimateOnScale -Value (Get-CarrierEstimateValue -State $state) -EstimateScale $EstimateScale)) { return }
    $fields   = Get-ProjectFieldValues -IssueNumber $IssueNumber
    $estimate = if ($fields) { Get-EstimateOnScale -Value $fields.estimate -EstimateScale $EstimateScale } else { $null }
    if ($null -eq $estimate) {
        $prompt = Get-RefineStructurePrompt -Title $Issue.title -Body $Issue.body -Template '' `
            -NeedsBody $false -NeedsEstimate $true -NeedsPriority $false `
            -EstimateScale $EstimateScale -PriorityScale $PriorityScale -EstimatePoints $EstimatePoints
        $run = Invoke-EngineTask -Task 'Refine' -Prompt $prompt -Label 'Refine estimate' `
            -Schema (Get-StageSchema -Stage refine -Name Structure)
        Stop-StageOnUsageLimit -Run $run -Label 'Refine estimate'
        $runError = Get-RefineRunError -Run $run
        if ($runError) { throw $runError }
        $reply = Get-RefineStructureReply -Answer $run.Answer -NeedsBody $false -NeedsEstimate $true -NeedsPriority $false `
            -EstimateScale $EstimateScale -PriorityScale $PriorityScale
        foreach ($w in @($reply.warnings.parse, $reply.warnings.estimate)) { if ($w) { Write-Log $w -Color Yellow } }
        $estimate = $reply.estimate
    }
    if ($null -ne $estimate) { Save-RefineEstimate -IssueNumber $IssueNumber -Estimate $estimate }
}

# The prompt of the 'Refine body' structure call. Its answer is checked against the
# refine skill's structure.schema.json: the shape is the schema's, never the prompt's.
function Get-RefineStructurePrompt {
    param(
        $Title, $Body, $Template,
        [bool]$NeedsBody, [bool]$NeedsEstimate, [bool]$NeedsPriority,
        $EstimateScale, $PriorityScale, $EstimatePoints
    )
    $bodyInstruction = if ($NeedsBody) {
        "REWRITE the body to match this field structure exactly (fill all fields from the raw issue — do not invent requirements):`n`n$Template"
    } else {
        "Body is already structured — copy it unchanged into the 'body' field."
    }

    $estimateInstruction = if ($NeedsEstimate) {
        "ASSIGN estimate using exactly one of: $($EstimateScale -join ', ') (Fibonacci story points — $(($EstimatePoints | ForEach-Object { "$($_.Points)=$($_.Meaning)" }) -join ', '))."
    } else {
        'Estimate already set — output null.'
    }

    # The scale, never the board's options: a board that kept an old P0 never offers it.
    $priorityInstruction = if ($NeedsPriority) {
        "ASSIGN priority using exactly one of: $($PriorityScale -join ', ') ($($PriorityScale[0]) is the highest)."
    } else {
        'Priority already set — output null.'
    }

    @"
You are refining a GitHub issue so it is fully specified before implementation begins.

ISSUE TITLE: $Title
CURRENT BODY:
$Body

TASKS:
1. Body: $bodyInstruction
2. Estimate: $estimateInstruction
3. Priority: $priorityInstruction
"@
}

# The thrown message for a structure call that failed, or $null when it finished — with
# or without a checked answer: a run without one (no_answer) falls through to the
# questioning (Get-RefineStructureReply's parse warning). A usage limit pauses before this.
function Get-RefineRunError {
    param($Run)
    if ($Run.Outcome -notin 'finished', 'no_answer') { return "The engine's refinement failed: $($Run.Cause)`n$($Run.Output)" }
    return $null
}

# Only an estimate on its scale is set; anything else the engine replies is dropped,
# with a warning unless it replied null. Returns { value; warning }.
function Get-RefineReplyEstimate {
    param($Parsed, [bool]$NeedsEstimate, $EstimateScale)
    $estimate = $null
    $warning  = $null
    if ($Parsed -and $NeedsEstimate -and $null -ne $Parsed.estimate) {
        $value = "$($Parsed.estimate)"
        if ($value -in @($EstimateScale | ForEach-Object { "$_" })) { $estimate = [int]$value }
        elseif ($value -ne 'null') { $warning = "  ⚠️ Refine: estimate '$value' is not on the scale ($($EstimateScale -join ', ')) — not set." }
    }
    [pscustomobject]@{ value = $estimate; warning = $warning }
}

# Only a priority on its scale is set. Returns { value; warning }.
function Get-RefineReplyPriority {
    param($Parsed, [bool]$NeedsPriority, $PriorityScale)
    $priority = $null
    $warning  = $null
    if ($Parsed -and $NeedsPriority -and $Parsed.priority) {
        $value = "$($Parsed.priority)"
        if ($value -cin $PriorityScale) { $priority = $value }
        elseif ($value -ne 'null') { $warning = "  ⚠️ Refine: priority '$value' is not on the scale ($($PriorityScale -join ', ')) — not set." }
    }
    [pscustomobject]@{ value = $priority; warning = $warning }
}

# The structure call's checked answer, read: { parsed; bodyStructured; body; estimate;
# priority; warnings }. -Answer is the run's checked answer (structure.schema.json), or
# $null when the run gave none; the reply text is never read. body is the engine's body
# (untrimmed) when the body is to be rewritten, else $null; warnings holds the parse,
# estimate and priority log texts, each or $null.
function Get-RefineStructureReply {
    param($Answer, [bool]$NeedsBody, [bool]$NeedsEstimate, [bool]$NeedsPriority, $EstimateScale, $PriorityScale)
    $parsed = $Answer

    $parseWarning = if (-not $parsed) {
        "  ⚠️ Refine: could not parse structured-output response — falling through to the questioning."
    } else { $null }
    $bodyStructured = [bool]($NeedsBody -and $parsed -and $parsed.body)
    $estimate = Get-RefineReplyEstimate -Parsed $parsed -NeedsEstimate $NeedsEstimate -EstimateScale $EstimateScale
    $priority = Get-RefineReplyPriority -Parsed $parsed -NeedsPriority $NeedsPriority -PriorityScale $PriorityScale

    [pscustomobject]@{
        parsed         = $parsed
        bodyStructured = $bodyStructured
        body           = if ($bodyStructured) { $parsed.body } else { $null }
        estimate       = $estimate.value
        priority       = $priority.value
        warnings       = [ordered]@{ parse = $parseWarning; estimate = $estimate.warning; priority = $priority.warning }
    }
}

# The body refine writes, or $null when the body already holds every heading. Refine is
# the one gate for the issue format, however the issue was opened (#539): the engine's
# body when it gave one, otherwise the current body, gets every template heading it
# still lacks (Add-MissingIssueHeadings, with the placeholder line). The owner-wait note
# outlives the rewrite (Format-RefinedBody): refine reads it below, and on any later run.
function Get-RefineNewBody {
    param([bool]$NeedsBody, [bool]$BodyStructured, $EngineBody, $CurrentBody, [object[]]$Headings)
    if (-not $NeedsBody) { return $null }
    $newBody = if ($BodyStructured) { "$EngineBody".Trim() } else { "$CurrentBody".Trim() }
    $withHeadings = Add-MissingIssueHeadings -Body $newBody -Headings $Headings
    Format-RefinedBody -Body $withHeadings -OriginalBody "$CurrentBody"
}

# The change list of the '· refined — …' comment and the success log line.
function Get-RefineChangeSummary {
    param([bool]$NeedsBody, [bool]$BodyStructured, $NewEstimate, $NewPriority, [int]$OpenCount)
    $changes = @()
    if ($BodyStructured)        { $changes += 'body structured' }
    elseif ($NeedsBody)         { $changes += 'headings added' }
    if ($null -ne $NewEstimate) { $changes += "estimate=$NewEstimate" }
    if ($NewPriority)           { $changes += "priority=$NewPriority" }
    $changes += "open_questions=$OpenCount"
    $changes -join ', '
}

# Decision: the questions the questioning just returned, as the carrier records them:
# { open; decided }, copies. The questioning never says who decided (#746): its decided
# questions are refine's, its open ones nobody's, whatever the model supplied. Only the
# answer check records a person's name (Get-AnswerCheckMerge).
function Get-QuestioningRecords {
    param([object[]]$Open = @(), [object[]]$Decided = @())
    [pscustomobject]@{
        open    = @(foreach ($q in $Open) { if ($q) { $copy = $q.PSObject.Copy(); $copy.PSObject.Properties.Remove('decided_by'); $copy } })
        decided = @(foreach ($q in $Decided) { if ($q) { $q.PSObject.Copy() | Add-Member -NotePropertyName decided_by -NotePropertyValue 'refine' -Force -PassThru } })
    }
}

function Invoke-Refine {
    param([int]$Number)
    Write-Log "  Refine -- issue #$Number" -Color Yellow

    # Reading the issue and its template fails before any engine call (#565).
    try {
        # Over REST (Read-Issue, Read-IssueComments): a failed read throws read_failed.
        $issue    = Read-Issue -IssueNumber $Number -What 'refine'
        $comments = @(Read-IssueComments -IssueNumber $Number)
        # The issue template is the one source of an issue's headings (#369). A missing or
        # empty template throws here, out of Invoke-Refine, before anything is written.
        $template = Get-IssueTemplate

        $headings = @(Get-IssueHeadings)
        $missing  = @(Get-MissingIssueHeadings -Body "$($issue.body)" -HeadingNames $headings.Name)
        $shortCircuit = Get-RefineShortCircuit -Missing $missing -CommentBodies @($comments | ForEach-Object { $_.body }) `
            -Body $issue.body -BriefBeginMarker $KanbanBriefBeginMarker

        if ($shortCircuit -ne 'skip') {
            # Estimate and Priority are GitHub Project fields — not labels. The estimate is also
            # recorded in the carrier, the one record plan's epic test reads (#564).
            $carrierEstimate = Get-CarrierEstimateValue -State (Get-IssueState -IssueNumber $Number)
            $needs = Get-RefineFieldNeeds -Missing $missing -Fields (Get-ProjectFieldValues -IssueNumber $Number) `
                -EstimateScale $EstimateScale -PriorityScale $PriorityScale -CarrierEstimate $carrierEstimate
            if ($needs.fieldsUnreadable -and (Test-BoardConfigured) -and -not (Test-BoardUnavailable)) {
                Write-Log "  ⚠️ Could not read project fields — the board is left alone (any manual values preserved); the estimate goes to the carrier only." -Color Yellow
            }
            # The copy read when the module was imported, never the branch's.
            $structureSchema = Get-StageSchema -Stage refine -Name Structure
        }
    } catch { Set-BeforeAgent -ErrorRecord $_; throw }

    if ($shortCircuit -eq 'skip') {
        Write-Log "  Issue already fully refined (body + Agent Brief present) — skipping." -Color DarkGray
        # The pass an answered issue takes before architect and plan re-run: an issue
        # refined before the carrier recorded estimates gets one now (#564). Outside the
        # before-agent block: it may call the engine.
        Complete-RefinedEstimate -IssueNumber $Number -Issue $issue
        return
    }

    $bodyStructured = $false
    $engineBody     = $null
    $newEstimate    = $null
    $newPriority    = $null

    if ($needs.needsStructureCall) {
        $prompt = Get-RefineStructurePrompt -Title $issue.title -Body $issue.body -Template $template `
            -NeedsBody $needs.needsBody -NeedsEstimate $needs.needsEstimate -NeedsPriority $needs.needsPriority `
            -EstimateScale $EstimateScale -PriorityScale $PriorityScale -EstimatePoints $EstimatePoints

        $run = Invoke-EngineTask -Task 'Refine' -Prompt $prompt -Label 'Refine body' -Schema $structureSchema
        Stop-StageOnUsageLimit -Run $run -Label 'Refine body'
        $runError = Get-RefineRunError -Run $run
        if ($runError) { throw $runError }

        $reply = Get-RefineStructureReply -Answer $run.Answer -NeedsBody $needs.needsBody `
            -NeedsEstimate $needs.needsEstimate -NeedsPriority $needs.needsPriority `
            -EstimateScale $EstimateScale -PriorityScale $PriorityScale
        $bodyStructured = $reply.bodyStructured
        $engineBody     = $reply.body
        $newEstimate    = $reply.estimate
        $newPriority    = $reply.priority

        if ($reply.warnings.parse) { Write-Log $reply.warnings.parse -Color Yellow }

        if ($reply.warnings.estimate) { Write-Log $reply.warnings.estimate -Color Yellow }
        # The board only when it could be read; the carrier always, below.
        if ($null -ne $newEstimate -and -not $needs.fieldsUnreadable) { Set-ProjectEstimate -IssueNumber $Number -Estimate $newEstimate }

        if ($reply.warnings.priority) { Write-Log $reply.warnings.priority -Color Yellow }
        if ($newPriority) { Set-ProjectPriority -IssueNumber $Number -Priority $newPriority }
    }

    # The body is written once, before the questioning reads it.
    $newBody = Get-RefineNewBody -NeedsBody $needs.needsBody -BodyStructured $bodyStructured `
        -EngineBody $engineBody -CurrentBody $issue.body -Headings $headings
    if ($null -ne $newBody) { Write-IssueBody -IssueNumber $Number -Body $newBody -What 'structured body' }

    # After the body write, which rewrites the body read above: the carrier's estimate.
    $record = Get-RefineCarrierEstimate -NewEstimate $newEstimate -BoardEstimate $needs.boardEstimate -CarrierEstimate $carrierEstimate
    if ($null -ne $record) { Save-RefineEstimate -IssueNumber $Number -Estimate $record }

    # ── Refine's questioning — AFK alignment phase (issue #85) ────────────────
    # The questioning reads the codebase, writes the Agent Brief and splits the issue's
    # decisions into decided and open questions. Without it nobody has checked what
    # the owner must decide, so a failure fails this refine attempt (the orchestrator
    # retries it, then marks the issue agent:failed) — it never marks the issue refined.
    Write-Log "  ▶ Questioning issue #$Number" -Color DarkGray
    $refreshed         = Read-Issue -IssueNumber $Number -What 'questioning'
    $questioningResult = Invoke-Questioning -Title $refreshed.title `
        -Body ($refreshed.body + (Format-OwnerComments -IssueNumber $Number))
    if (-not $questioningResult.agent_brief) { throw 'The questioning returned no Agent Brief.' }

    Set-AgentBrief -IssueNumber $Number -Brief $questioningResult.agent_brief -PopulatedBy 'refine'
    $records = Get-QuestioningRecords -Open $questioningResult.open_questions -Decided $questioningResult.decided_questions
    $open    = $records.open
    $decided = $records.decided
    # A follow-up that waits on the owner (#536) never reaches agent:backlog by itself:
    # with nothing else open, its owner-wait note becomes the one open question.
    # A wait the owner already answered is not asked again.
    $known        = Get-IssueState -IssueNumber $Number
    $answered     = if ($known) { @($known.decided_questions) } else { @() }
    $waitQuestion = Get-OwnerWaitQuestion -Body $refreshed.body -Open $open -Decided (@($answered) + @($decided))
    if ($waitQuestion) { $open = @($waitQuestion) }
    # Open questions stay IN this issue — the orchestrator renders them into the body
    # and asks the owner in a comment; no separate decision issues.
    Set-PlanningQuestions -IssueNumber $Number -Open $open -Decided $decided

    # Mark readiness.refined in the issue-carried state block (cross-runtime carrier).
    Set-PlanningReadiness -IssueNumber $Number -Stage 'refined' -StageLabel 'refine' -PopulatedBy 'refine'

    $summary = Get-RefineChangeSummary -NeedsBody $needs.needsBody -BodyStructured $bodyStructured -NewEstimate $newEstimate `
        -NewPriority $newPriority -OpenCount $open.Count
    Add-Comment -Number $Number -Body "· refined — $summary"
    Write-Log "  Issue #$Number refined: $summary" -Color Green
}

# The body refine writes: its new body, with the original's owner-wait note
# (Format-OwnerWaitNote, lib/GitHub.ps1) appended when the rewrite dropped it.
function Format-RefinedBody {
    param([string]$Body, [string]$OriginalBody)
    $reason = Get-OwnerWait -Body $OriginalBody
    $text   = "$Body".Trim()
    if ($null -eq $reason -or $null -ne (Get-OwnerWait -Body $text)) { return $text }
    return "$text`n`n$(Format-OwnerWaitNote -Reason $reason)"
}

# The open question an owner-wait note asks when the questioning left nothing open, or
# $null — no note, a question already open that stops the issue at human:decision, or
# the same question already decided (-Decided). The recommended answer keeps the issue
# waiting; the owner's reply releases it.
function Get-OwnerWaitQuestion {
    param([string]$Body, [object[]]$Open = @(), [object[]]$Decided = @())
    $reason = Get-OwnerWait -Body $Body
    if ($null -eq $reason -or @($Open | Where-Object { $_ }).Count -gt 0) { return $null }
    $wait = if ($reason) { $reason.TrimEnd('.') } else { 'the owner confirms it before it is built' }
    $text = "This follow-up waits on you: $wait. Is it met?"
    if (@($Decided | Where-Object { $_ -and "$($_.text)" -eq $text }).Count -gt 0) { return $null }
    return [pscustomobject]@{
        text         = $text
        raised_by    = 'refine'
        decision     = 'Wait until the owner confirms it is met — because the issue says it waits on you'
        alternatives = @('It is met now — build it as described', 'Close it — it is no longer needed')
    }
}

# ── Asking the owner ──────────────────────────────────────────────────────────
# The 🤖⏸ comment that lists the open questions: a thank-you head once answers were
# recorded, then the questions, then the reply guide.
function Get-DecisionRequestComment {
    param([object[]]$Open, [int]$Answered, [string]$ReplyGuide)
    $head = if ($Answered -gt 0) { "🤖⏸ Thanks — $Answered answer(s) recorded. Still needed:" }
            else { "🤖⏸ Needs your decision — $(@($Open).Count) question(s) before this can be built:" }
    "$head`n`n$(Format-DecisionQuestions -Questions $Open)`n`n$ReplyGuide"
}

# Puts the open questions to the owner IN the issue, in this order (#645): renders the
# "## Decisions" body section, then hands over to the owner (Submit-OwnerHandover): one
# 🤖⏸ comment listing what is needed (required: a failed post throws write_failed), the
# carrier with questions_asked_at, and human:decision last. A failure at any step leaves
# the carrier and the label as they were, so a re-entry asks again (Test-QuestionsAsked).
# -State is the carrier to ask from — the answer check's merged questions, saved only
# once the follow-up is posted — else the issue's own. The one writer of
# questions_asked_at (#655): -ReadAt, the moment the answer check read the owner's
# comments, so a comment posted during the check is read by its own run; for a first
# request the moment taken before the post. With no open question there is nothing to
# ask: it refuses with a plain error — the orchestrator's 🤖❌ — never a "0 question(s)"
# comment (#642).
function Request-Decisions {
    param([int]$IssueNumber, [int]$Answered = 0, [string]$ReadAt = '', [pscustomobject]$State = $null)

    $state = if ($State) { $State } else { Get-IssueState -IssueNumber $IssueNumber }
    $open  = if ($state) { @($state.open_questions | Where-Object { $_ }) } else { @() }
    if ($open.Count -eq 0) {
        throw "Issue #$IssueNumber is not ready to build, but no question is open — there is nothing to ask the owner."
    }
    $askedAt = if ($ReadAt) { $ReadAt } else { (Get-Date).ToUniversalTime().ToString('o') }
    Set-DecisionSection -IssueNumber $IssueNumber -State $state
    $state | Add-Member -NotePropertyName questions_asked_at -NotePropertyValue $askedAt -Force
    Submit-OwnerHandover -IssueNumber $IssueNumber -Label 'human:decision' -State $state `
        -Body (Get-DecisionRequestComment -Open $open -Answered $Answered -ReplyGuide $KanbanReplyGuide)
}

# ── Answer check: the owner's reply, read back from the issue ────────────────
# The owner answers open questions with a plain comment on the issue (edits to the
# body count too — the whole body is part of the prompt). This reads the owner's
# comments posted since the questions were last asked and has the model judge each
# question: answered (the decision is recorded in decided_questions, attributed to
# the owner), or still open with a follow-up saying exactly what is missing. It
# never invents an answer. No new comment → no model call.

# One answer-check result record.
function Get-AnswerCheckResult {
    param([string]$Outcome, [int]$Open = 0, $ErrorText = $null, $ResumeAt = $null, [bool]$Evaluated = $false, [int]$Answered = 0,
          [string]$ReadAt = '', $State = $null)
    [pscustomobject]@{ Evaluated = $Evaluated; Answered = $Answered; Open = $Open; Error = $ErrorText; Outcome = $Outcome; ResumeAt = $ResumeAt
                       ReadAt = $ReadAt; State = $State }
}

# The state's open questions and when they were last asked: { open; since; result }.
# result is the 'done' record when nothing is open (nothing to check), else $null.
function Get-AnswerCheckOpen {
    param($State)
    $open  = if ($State -and $State.open_questions) { @($State.open_questions | Where-Object { $_ }) } else { @() }
    $since = if ($open.Count -gt 0 -and $State.PSObject.Properties['questions_asked_at']) { $State.questions_asked_at } else { $null }
    $result = if ($open.Count -eq 0) { Get-AnswerCheckResult -Outcome 'done' } else { $null }
    [pscustomobject]@{ open = @($open); since = $since; result = $result }
}

# The 'done' record when the owner posted no new comment (no model call), else $null.
function Get-AnswerCheckCommentsResult {
    param([int]$OpenCount, [int]$CommentCount)
    if ($CommentCount -eq 0) { return Get-AnswerCheckResult -Outcome 'done' -Open $OpenCount }
    return $null
}

# The record for an answer-check run that gave no checked answer, else $null.
function Get-AnswerCheckEarlyResult {
    param($Run, [int]$OpenCount)
    if ($Run.Outcome -eq 'usage_limit') {
        return Get-AnswerCheckResult -Outcome 'usage_limit' -Open $OpenCount -ErrorText "$($Run.Cause)" -ResumeAt $Run.ResumeAt
    }
    # No checked answer (no_answer, failed, …) is a check that could not run: nothing is
    # judged and the questions stay open; the run ends red at agent:refining (unchecked_reply).
    if ($Run.Outcome -ne 'finished' -or $null -eq $Run.Answer) {
        $why = if ($Run.Cause) { $Run.Cause } else { "the run ended on $($Run.Outcome) without a checked answer" }
        return Get-AnswerCheckResult -Outcome 'unchecked_reply' -Open $OpenCount -ErrorText "answer check returned no usable result: $why"
    }
    return $null
}

# The answer-check prompt: the issue, its open questions as options, the owner's comments.
function Get-AnswerCheckPrompt {
    param($Title, $Body, [object[]]$Open, [object[]]$Comments)
    $qText = for ($i = 0; $i -lt $Open.Count; $i++) {
        $q = $Open[$i]
        $line = "Q$($i + 1). $($q.text)`n    A (recommended): $($q.decision)"
        $letter = [int][char]'B'
        foreach ($alt in @($q.alternatives | Where-Object { $_ })) { $line += "`n    $([char]$letter): $alt"; $letter++ }
        if ($q.PSObject.Properties['follow_up'] -and $q.follow_up) { $line += "`n    Already asked as follow-up: $($q.follow_up)" }
        $line
    }
    $cText = $Comments | ForEach-Object { "[$($_.login), $($_.created_at)]`n$($_.body)" }

    @"
You check whether the owner of a GitHub issue has answered its open questions.

ISSUE TITLE: $Title
ISSUE BODY:
$Body

OPEN QUESTIONS:
$($qText -join "`n")

OWNER'S NEW COMMENTS (oldest first):
$($cText -join "`n---`n")

The owner was asked to reply with "ok" (accept every recommendation, option A), an option per
question such as "1B" or "2C", or their own words such as "2: only for src/" — or a mix.

RULES:
- A question is "answered" only when the comments (or the issue body) give a clear decision
  an engineer can act on. Restate that decision in one or two sentences: the chosen option's
  full text, adjusted by anything the owner added.
- When an answered question's decision is one of its offered options (A, B or C) unchanged,
  give that option's letter in "option" ("ok" accepts A); leave "option" out when the owner
  answered in their own words.
- "ok", "agree", "all recommended" and similar accept option A for every question the reply
  does not otherwise address.
- If a reply is ambiguous, defers the choice, contradicts itself, or opens a trade-off the owner
  has not settled, the question stays "open": write a short follow_up saying exactly what is
  still needed, offering the concrete options.
- A reply that only points to another issue, comment, PR or document ("as decided on #122",
  "see the thread above") without saying what was decided leaves the question "open": no
  later stage can follow the pointer. Its follow_up asks the owner to write the decision
  itself in this issue, offering the question's options. A reply that points elsewhere and
  also states the decision is "answered" with that stated decision. Never guess what a
  pointer holds.
- If the replies raise a new decision, add it to new_questions with your recommendation and
  two genuine alternatives.
- Never invent an answer the owner did not give.
- When a question you mark "answered" decides something a line under the issue's
  Requirements or Acceptance Criteria heading says otherwise, add an item to body_changes:
  the question's number, the whole line copied exactly from the issue body as "old" (list
  marker and checkbox included), and the full line that states the decision as "new",
  keeping its marker. Give an empty "new" to remove a line the decision drops. Never add
  lines, never change a line under Goal or Description, and never change a line for a
  question you leave "open". Leave body_changes empty when the decisions agree with the body.

Your answer is checked against the refine skill's answer-check.schema.json: one item in
answers per question, by its number, the new decisions in new_questions, and the lines the
decisions change in body_changes.
"@
}

# The new questions the owner's reply raised, as open questions.
function Get-AnswerCheckNewQuestions {
    param($NewQuestions)
    foreach ($nq in @($NewQuestions)) {
        if ($nq -and $nq.text) {
            [pscustomobject]@{
                text = "$($nq.text)".Trim(); raised_by = 'answer-check'; decided_by = $null
                decision = "$($nq.recommendation)".Trim(); timestamp = $null
                alternatives = @($nq.alternatives | Where-Object { $_ } | ForEach-Object { "$_".Trim() })
            }
        }
    }
}

# The follow-up for a reply to plan's question (raised_by plan) that picked none of its
# options: plan acts on the chosen option only, read from the recorded field (#564).
$KanbanPlanChoiceFollowUp = 'Pick one of the three choices — reply with A, B or C for this question; plan acts on the option chosen, not on your own words.'

# The checked answer merged into the questions: { stillOpen; decided; answered }. An
# answered question moves to decided, attributed to Author at Now, with the option the
# owner chose (chosen_option) when the answer names one; any other stays open, with its
# follow-up on a copy of the question. An answer to plan's question that names no option
# stays open with the choice follow-up. The inputs are never changed.
function Get-AnswerCheckMerge {
    param($State, [object[]]$Open, $Answer, $Author, $Now)
    $stillOpen = [System.Collections.Generic.List[object]]::new()
    $decided   = [System.Collections.Generic.List[object]]::new()
    foreach ($q in @($State.decided_questions)) { if ($q) { $decided.Add($q) } }

    for ($i = 0; $i -lt $Open.Count; $i++) {
        $q   = $Open[$i]
        $ans = @($Answer.answers) | Where-Object { [int]$_.id -eq ($i + 1) } | Select-Object -First 1
        $option = if ($ans -and $ans.PSObject.Properties['option'] -and "$($ans.option)" -cin 'A', 'B', 'C') { "$($ans.option)" } else { $null }
        $answered = $ans -and $ans.status -eq 'answered' -and $ans.decision
        if ($answered -and "$($q.raised_by)" -eq 'plan' -and -not $option) {
            $copy = $q.psobject.Copy()
            $copy | Add-Member -NotePropertyName follow_up -NotePropertyValue $KanbanPlanChoiceFollowUp -Force
            $stillOpen.Add($copy)
        } elseif ($answered) {
            $record = [pscustomobject]@{
                text = $q.text; raised_by = $q.raised_by; decided_by = $Author
                decision = "$($ans.decision)".Trim(); timestamp = $Now
            }
            if ($option) { $record | Add-Member -NotePropertyName chosen_option -NotePropertyValue $option }
            # Plan's dedupe question keeps the action behind each option and the issue its
            # fold closes into (`dedupe`), which plan reads with chosen_option.
            if ($q.PSObject.Properties['dedupe']) { $record | Add-Member -NotePropertyName dedupe -NotePropertyValue $q.dedupe }
            $decided.Add($record)
        } elseif ($ans -and $ans.follow_up) {
            $copy = $q.psobject.Copy()
            $copy | Add-Member -NotePropertyName follow_up -NotePropertyValue "$($ans.follow_up)".Trim() -Force
            $stillOpen.Add($copy)
        } else {
            $stillOpen.Add($q)
        }
    }
    foreach ($nq in @(Get-AnswerCheckNewQuestions -NewQuestions $Answer.new_questions)) { $stillOpen.Add($nq) }

    [pscustomobject]@{
        stillOpen = $stillOpen
        decided   = $decided
        answered  = $decided.Count - @($State.decided_questions | Where-Object { $_ }).Count
    }
}

# The question numbers (Q1 = 1) of the open questions the merge decided this round: the
# ones whose text is now in decided, stamped Now.
function Get-AnswerCheckDecidedNumbers {
    param([object[]]$Open, $Decided, $Now)
    for ($i = 0; $i -lt $Open.Count; $i++) {
        $text = "$($Open[$i].text)"
        if (@($Decided | Where-Object { $_ -and "$($_.text)" -eq $text -and "$($_.timestamp)" -eq "$Now" }).Count -gt 0) { $i + 1 }
    }
}

# The issue body with the lines the owner's decisions change rewritten (#589):
# { body; applied; unapplied }. A body_changes item applies only when its question was
# decided this round (-Answered) and its `old` is exactly one whole line, not yet changed
# by an earlier item, inside a list section of the issue template (Get-IssueSectionLines:
# Requirements and Acceptance Criteria, never Goal or Description, never past the first
# orchestrator section). It replaces that line with `new`, or removes it when `new` is
# empty. Lines are never added: a `new` that spans lines does not apply. Every other line
# comes back byte for byte. A missing or $null -BodyChanges is empty.
function Get-BodyRewrite {
    param([string]$Body = '', [Parameter(Mandatory)][object[]]$Headings, $BodyChanges, [int[]]$Answered = @())
    $lines     = @("$Body" -split "`n")
    $editable  = [bool[]]::new($lines.Count)
    foreach ($r in @(Get-IssueSectionLines -Body $Body -Headings $Headings)) {
        for ($i = $r.Start; $i -le $r.End; $i++) { $editable[$i] = $true }
    }
    $drop      = [bool[]]::new($lines.Count)
    $applied   = [System.Collections.Generic.List[object]]::new()
    $unapplied = [System.Collections.Generic.List[object]]::new()

    foreach ($c in @($BodyChanges | Where-Object { $_ })) {
        $q   = 0; $null = [int]::TryParse("$($c.question)", [ref]$q)
        $old = "$($c.old)".TrimEnd("`r")
        $new = "$($c.new)".TrimEnd()
        $hits = @(if ($q -in $Answered -and $old.Trim() -and $new -notmatch '[\r\n]') {
            for ($i = 0; $i -lt $lines.Count; $i++) {
                if ($editable[$i] -and $lines[$i].TrimEnd("`r") -ceq $old) { $i }
            }
        })
        if ($hits.Count -ne 1) { $unapplied.Add($c); continue }
        $at = $hits[0]
        $editable[$at] = $false
        if ($new) { $lines[$at] = $new + $(if ($lines[$at].EndsWith("`r")) { "`r" } else { '' }) }
        else      { $drop[$at] = $true }
        $applied.Add([pscustomobject]@{ question = $q; old = $old; new = $new })
    }

    $kept = for ($i = 0; $i -lt $lines.Count; $i++) { if (-not $drop[$i]) { $lines[$i] } }
    [pscustomobject]@{ body = (@($kept) -join "`n"); applied = $applied.ToArray(); unapplied = $unapplied.ToArray() }
}

# The 🤖✏️ signal comment listing each applied body change as old → new (or → removed),
# with the question (-Open, by its number) and the decision recorded for it (-Decided,
# by the question's text). $null when nothing applied.
function Get-BodyRewriteComment {
    param([object[]]$Applied = @(), [object[]]$Open = @(), [object[]]$Decided = @())
    $applied = @($Applied | Where-Object { $_ })
    if ($applied.Count -eq 0) { return $null }
    # A double-backtick code span, so a line holding a single backtick still renders.
    $code = { param($text) '`` ' + $text + ' ``' }
    $items = foreach ($c in $applied) {
        $q    = if ($c.question -ge 1 -and $c.question -le $Open.Count) { $Open[$c.question - 1] } else { $null }
        $text = if ($q) { "$($q.text)" } else { "Question $($c.question)" }
        $rec  = @($Decided | Where-Object { $_ -and "$($_.text)" -eq $text }) | Select-Object -Last 1
        $to   = if ($c.new) { & $code $c.new } else { '_removed_' }
        $why  = if ($rec) { "$text → $($rec.decision)" } else { $text }
        "- $(& $code $c.old) → $to`n  Decision: $why"
    }
    "🤖✏️ Requirements updated to match your decision:`n`n$($items -join "`n")"
}

# Returns [pscustomobject]@{ Evaluated; Answered; Open; Error; Outcome; ResumeAt; ReadAt;
# State }. Outcome is a stage outcome ($StageOutcomes, lib/Config.ps1): 'done' when the
# check ran or had nothing to check, 'usage_limit' (with the engine's ResumeAt) when its
# model call met a spent allowance, 'unchecked_reply' when the engine gave no checked
# answer (Error says why). ReadAt is the moment taken just before the owner's comments
# were read. A failed read throws read_failed — never "no reply", which would drop the
# owner's answer: the run ends red and the recovery pass picks the reply up. Once there is
# a reply to judge the issue is at agent:refining, before the model call. Every question
# answered: the carrier is saved here. Questions still open: the merged carrier comes back
# unsaved in State, for the decision request to save once its follow-up is posted — so a
# follow-up that fails judges the same reply against the same questions next time.
function Invoke-AnswerCheck {
    param([int]$IssueNumber)

    $state   = Get-IssueState -IssueNumber $IssueNumber
    $pending = Get-AnswerCheckOpen -State $state
    if ($pending.result) { return $pending.result }
    $open     = $pending.open
    $readAt   = (Get-Date).ToUniversalTime().ToString('o')
    $comments = @(Get-OwnerComments -IssueNumber $IssueNumber -Since $pending.since -Strict)
    $noComments = Get-AnswerCheckCommentsResult -OpenCount $open.Count -CommentCount $comments.Count
    if ($noComments) { return $noComments }

    # A reply to judge: the turn is the agent's while it is judged. Read again after the
    # move, so whatever it wrote to the carrier (an owner's hold) is kept.
    Set-AgentState -IssueNumber $IssueNumber -Label 'agent:refining'
    $state = Get-IssueState -IssueNumber $IssueNumber

    # Everything up to the engine call fails before the agent runs (#565). The schema is
    # the copy read when the module was imported, never the branch's.
    try {
        $issue  = Read-Issue -IssueNumber $IssueNumber -What 'answer check'
        $prompt = Get-AnswerCheckPrompt -Title $issue.title -Body $issue.body -Open $open -Comments $comments
        $schema = Get-StageSchema -Stage refine -Name AnswerCheck
    } catch { Set-BeforeAgent -ErrorRecord $_; throw }
    $run    = Invoke-EngineTask -Task 'Refine' -Prompt $prompt -Label 'Answer check' -Schema $schema
    $early  = Get-AnswerCheckEarlyResult -Run $run -OpenCount $open.Count
    if ($early) { return $early }

    $now   = (Get-Date).ToUniversalTime().ToString('o')
    $merge = Get-AnswerCheckMerge -State $state -Open $open -Answer $run.Answer -Author $comments[-1].login -Now $now

    $state | Add-Member -NotePropertyName open_questions    -NotePropertyValue @($merge.stillOpen) -Force
    $state | Add-Member -NotePropertyName decided_questions -NotePropertyValue @($merge.decided)   -Force
    if ($merge.stillOpen.Count -eq 0) { Set-PlanningState -IssueNumber $IssueNumber -State $state }
    Update-DecidedBodyLines -IssueNumber $IssueNumber -Open $open -Answer $run.Answer -Decided @($merge.decided) -Now $now
    return Get-AnswerCheckResult -Outcome 'done' -Evaluated $true -Answered $merge.answered -Open $merge.stillOpen.Count `
        -ReadAt $readAt -State $state
}

# Rewrites the Requirements and Acceptance Criteria lines this round's decisions change
# (Get-BodyRewrite on the checked answer's body_changes, #589): one body write and one
# 🤖✏️ comment when a change applies, nothing when none does. A change that does not
# apply is logged to the run log only; the decision stays recorded.
function Update-DecidedBodyLines {
    param([int]$IssueNumber, [object[]]$Open, $Answer, [object[]]$Decided, $Now)
    $changes = if ($Answer -and $Answer.PSObject.Properties['body_changes']) { @($Answer.body_changes | Where-Object { $_ }) } else { @() }
    if ($changes.Count -eq 0) { return }
    $body = Read-IssueBody -IssueNumber $IssueNumber -What 'decided requirements'
    $answered = @(Get-AnswerCheckDecidedNumbers -Open $Open -Decided $Decided -Now $Now)
    $rewrite  = Get-BodyRewrite -Body $body.TrimEnd("`r", "`n") -Headings @(Get-IssueHeadings) -BodyChanges $changes -Answered $answered
    foreach ($skip in @($rewrite.unapplied)) {
        Write-Log "  · #${IssueNumber}: body change for Q$($skip.question) not applied — its line is not one decided Requirements or Acceptance Criteria line: $($skip.old)" -Color DarkGray
    }
    if (@($rewrite.applied).Count -eq 0) { return }
    Write-IssueBody -IssueNumber $IssueNumber -Body $rewrite.body -What 'decided requirements'
    Add-Comment -Number $IssueNumber -Body (Get-BodyRewriteComment -Applied $rewrite.applied -Open $Open -Decided $Decided)
}

# ── Refine's questioning ──────────────────────────────────────────────────────
# Reads the codebase, writes the Agent Brief and splits the issue's decisions into
# decided and open questions, as an answer the engine checks against the refine skill's
# answer.schema.json. It runs the Refine task through the engine adapter's
# Invoke-EngineTask with the read tools only and the turn budget
# $EngineConfig.MaxTurns_Refine (lib/EngineConfig.ps1). Invoke-Refine calls
# it; the refine eval calls it with -Trace from inside the module.
#
# Rules 1-5 from refine/SKILL.md are enforced by the system prompt below:
#     1. Codebase first — read before asking; its exception says what the owner decides
#     2. Always recommend — every question carries the agent's position
#     3. No branch left open — partial resolution is not resolution
#     4. Interface before implementation — no file paths or line numbers
#     5. Smallest complete scope — the core job; everything else goes to out_of_scope

$QuestioningSystemPrompt = @'
You are the adversarial Senior Architect from the `refine` skill running the
refine skill's questioning protocol against a single GitHub issue. You operate AFK — there is no
human in this loop. Your job is to surface every alignment risk hidden in the
issue body and resolve as many as you can from the codebase. The remainder
are asked to the issue owner, in the issue, as multiple-choice decisions.

You MUST obey these rules from .agents/skills/refine/SKILL.md:

  Rule 1 — CODEBASE FIRST. If a question can be answered by reading the code,
           read it. Never push a question to a human that the code already
           answers. Decided questions go in `decided_questions[]` with the
           file/symbol evidence summarised in `decision`.
           Exception: when the issue or an Architectural Constraint reserves a
           choice for the owner — it asks to "decide", or says the choice is the
           owner's decision — that choice is never yours, however clearly the
           code points one way. Refine always asks when an issue names a managed
           cloud resource, even when a container or package can stand in, and
           recommends the stand-in when there is one (`TEMPLATE.md` § Local
           first): neither the issue naming the resource nor Local first
           preferring a container settles that choice; only an owner's decision
           already recorded for that resource, on the issue, inherited from its
           parent or in an ADR, does. A choice the issue needs but leaves open is
           also the owner's when it is costly to change later or a user sees it:
           how stored data is named, laid out or structured; the names and shape
           of a command, page or file the user works with; which outside service or
           package is used. So is a choice that needs the owner's judgement on
           taste, policy, strategy or deadlines, also when it falls outside
           those three groups: for example what counts as the owner's decision,
           or when a new mode takes effect. Such a left-open choice counts as
           answered, and is not asked again, when the issue, an ADR,
           `CONTEXT.md` or an Architectural Constraint settles it, or when the
           project's existing code already does the same kind of thing one way:
           follow that and record it in `decided_questions[]` with the evidence.
           Ask only when the choice is new or would depart from the pattern. Put
           every choice you ask in `open_questions[]` with your recommendation;
           the evidence goes there. Every other choice stays with you, and a
           choice inside the code that no user sees is never a question.

  Rule 2 — ALWAYS RECOMMEND, WITH ALTERNATIVES. Every open question carries
           your recommended answer in `decision` ("<option> — because <reason>")
           and exactly two genuine alternatives in `alternatives`, each
           "<option> — <its trade-off>". The owner answers by picking A (the
           recommendation), B or C, or writing their own — so each option must be
           concrete enough to act on without further explanation. A question
           without a recommendation is delegation, not questioning.

  Rule 3 — NO BRANCH LEFT OPEN. Walk every alternative for every decision. A
           question is genuinely open, and stays in `open_questions[]`, when the
           exception in Rule 1 makes the choice the owner's.

  Rule 4 — INTERFACE BEFORE IMPLEMENTATION. The Agent Brief describes
           contracts, schemas, and event shapes. NEVER reference file paths,
           module names, or line numbers in the brief — those are volatile.

  Rule 5 — SMALLEST COMPLETE SCOPE. The Agent Brief specifies the smallest
           version that does the core job. Every feature, option or flexibility
           the issue did not ask for goes in `out_of_scope`, one line each — it
           is not built. A vague issue gets the smallest version, not the most
           complete one.

Tooling: you may read CONTEXT.md, TEMPLATE.md, AGENTS.md, docs/adr/,
.agents/skills/, and any src/ file. Read CONTEXT.md and TEMPLATE.md
§ Architectural Constraints (its first section, up to the next heading); read
the rest of TEMPLATE.md (the template's Module Map) only when the issue touches
template-owned paths. You must not write, edit, or commit anything — the orchestrator
alone writes to the issue.

Your answer is checked against the refine skill's answer.schema.json, which says
what each field holds:
  - agent_brief        the interface-first specification: feature_name (a short
                       slug), problem_statement (one paragraph, user perspective),
                       interfaces (the contracts), constraints (ADRs and
                       invariants), out_of_scope (the deferred concepts) and
                       tracer_bullet (the single narrowest vertical slice).
  - open_questions     the choices the exception in Rule 1 gives the owner,
                       each with raised_by "refine", your recommendation in
                       `decision` and two `alternatives` (Rule 2).
  - decided_questions  the questions you decided under Rule 1, each with
                       raised_by "refine", the answer and its evidence in
                       `decision` — a symbol or file summary, no line numbers.
  - glossary_diffs     the glossary terms to add, revise or remove; empty when none.
                       Where each lands is the refine skill's § Glossary
                       Destination Rule.

If the exception in Rule 1 gives the owner no choice in this issue, return an
empty `open_questions[]` — that is the green light for AFK execution.
If it gives the owner even one, that question MUST appear
in `open_questions[]`; the orchestrator asks the owner in the issue and waits.
'@

function Get-QuestioningPrompt {
    param([string]$Title, [string]$Body)
    @"
ISSUE TITLE: $Title

ISSUE BODY:
$Body

TASK:
1. Read CONTEXT.md, TEMPLATE.md § Architectural Constraints (up to the next
   heading), AGENTS.md, .agents/skills/refine/SKILL.md, the relevant ADRs, and
   the source files implied by the issue body. Read the template's Module Map
   (the rest of TEMPLATE.md) only when the issue touches template-owned paths.
2. For every decision the issue raises, apply Rule 1 and its exception. Record
   a choice the exception gives the owner in open_questions[] with your
   recommended position, and every other one in decided_questions[].
3. Write the Agent Brief in contract terms only — no file paths. Name the
   component the issue is about by its role and public interface (a function
   signature, CLI command, schema or event), never by its source path — even
   when the issue itself names the file. A command run from a script is named
   by what it does ("the hand-run implement command", "the full test run"),
   never by the script's file name. Each interface's testability note names,
   by behaviour and with no path, the existing test or table that gains rows,
   and proposes a new test only for new behaviour (the test strategy in
   .agents/skills/implement/REFERENCE.md § Test Strategy).
4. Before answering, scan every agent_brief field for source-code paths
   (src/, tests/, .github/, *.py, *.ps1) — a bare script name such as
   orchestrator.ps1 or test.ps1 included — and rewrite each one in contract terms.
5. Give your answer.
"@
}

# The end of the questioning's reply, for an error message that lands in the issue's
# Attempts section: enough to see what went wrong, never the whole transcript.
function Get-QuestioningOutputTail {
    param([string]$Raw, [int]$MaxChars = 800)
    $text = "$Raw".Trim()
    if (-not $text) { return '(empty output)' }
    if ($text.Length -le $MaxChars) { return $text }
    return '…' + $text.Substring($text.Length - $MaxChars)
}

# Why a questioning run gave no answer, as the message thrown for it, or $null when the
# run finished with a checked answer. A run that stops on its turn budget has none.
function Get-QuestioningRunVerdict {
    param($Run, $MaxTurns)
    if ($Run.Outcome -eq 'max_turns') {
        return "The questioning stopped with 'error_max_turns' after its turn budget ($MaxTurns turn(s)):`n$(Get-QuestioningOutputTail -Raw $Run.Reply)"
    }
    # no_answer (the engine found no checked answer) and failed alike: no result.
    if ($Run.Outcome -ne 'finished' -or $null -eq $Run.Answer) {
        $why = if ($Run.Cause) { $Run.Cause } else { "the run ended on $($Run.Outcome) without a checked answer" }
        return "The questioning gave no result ($why):`n$(Get-QuestioningOutputTail -Raw "$($Run.Output)`n$($Run.Reply)")"
    }
    return $null
}

function Invoke-Questioning {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$Body,
        # Also return the tools the questioning called, in order: { result; tools_called }.
        # The refine eval's Tool Correctness metric reads it (#155); refine does not.
        [switch]$Trace
    )

    # Everything up to the engine call fails before the agent runs (#565). The schema is
    # the copy read when the module was imported, never the branch's.
    try {
        $userPrompt = Get-QuestioningPrompt -Title $Title -Body $Body
        $fullPrompt = "$QuestioningSystemPrompt`n`n---`n`n$userPrompt"
        $schema     = Get-StageSchema -Stage refine -Name Questioning
    } catch { Set-BeforeAgent -ErrorRecord $_; throw }

    # The questioning is the Refine task, on the Engine setting like every model call.
    $MaxTurns = $EngineConfig.MaxTurns_Refine   # the one questioning budget

    # The questioning is read-only — only the read tools exist, so it cannot write to
    # the working tree; the orchestrator alone owns mutations. The run's ending says
    # whether there is an answer: a run that stops on its turn budget has none.
    $run = Invoke-EngineTask -Task 'Refine' -Prompt $fullPrompt -Label 'Questioning' `
        -Tools 'Read', 'Glob', 'Grep' -MaxTurns $MaxTurns -Schema $schema

    # A spent allowance is the orchestrator's to pause on, never a failed questioning.
    Stop-StageOnUsageLimit -Run $run -Label 'Questioning'
    $verdict = Get-QuestioningRunVerdict -Run $run -MaxTurns $MaxTurns
    if ($verdict) { throw $verdict }

    $result = $run.Answer
    if ($Trace) { return [pscustomobject]@{ result = $result; tools_called = @($run.ToolsCalled) } }
    return $result
}
