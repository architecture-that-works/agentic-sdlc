#Requires -Version 7.0
<#
.SYNOPSIS
    Review lane — agent self-review of the open PR against acceptance criteria.

.DESCRIPTION
    Orchestrator library — loaded by Orchestrator.psm1; Invoke-Review is called by Orchestrator.psm1.

    Retrieves the PR diff and the linked issue's acceptance criteria, asks
    the engine to review the implementation, and posts the verdict as a
    comment on both the PR and the issue.

    The answer is checked by the engine against .agents/skills/review/answer.schema.json.
    How the review ends is a stage outcome ($StageOutcomes, lib/Config.ps1):
    verdict approved → the approved commit recorded in the carrier (review_approval, #703);
                       returns Outcome 'done'; label agent:reviewing, Review lane.
    verdict rejected → post the report; label agent:implementing; ends on 'failed' —
                       the orchestrator records the attempt and retries.
    turn budget spent → ends on 'turns_spent' — the round fails at once.
    allowance spent   → ends on 'usage_limit' — the orchestrator pauses the issue.
    No checked answer → ends on 'failed'; the orchestrator records a failed attempt.
    head commit or patch unreadable → ends on 'read_failed' before the engine is called;
                       nothing is decided and the label stays.
#>

$ErrorActionPreference = 'Stop'
# Module-internal library — loaded by Orchestrator.psm1 (which loads Config.ps1 first).
# Not dot-sourced individually; declares no top-level param(): dot-sourcing runs it in the caller's scope.

# Edge: the number of the open PR whose head is the branch, or 0 when there is none.
function Get-BranchPRNumber {
    param([Parameter(Mandatory)][string]$Branch)
    $found = gh pr list --head $Branch --json number --limit 1 | ConvertFrom-Json
    if ($found.Count -gt 0) { return $found[0].number }
    return 0
}

function Resolve-PR {
    param([int]$IssueNumber, [int]$PRNumber)
    if ($PRNumber -gt 0) { return $PRNumber }

    $branch   = git rev-parse --abbrev-ref HEAD
    $branchPR = Get-BranchPRNumber -Branch $branch
    if ($branchPR -gt 0) { return $branchPR }

    if ($IssueNumber -gt 0) {
        $title       = (Read-Issue -IssueNumber $IssueNumber -What 'branch name').title
        $issueBranch = Get-BranchName -Number $IssueNumber -Title $title
        $branchPR    = Get-BranchPRNumber -Branch $issueBranch
        if ($branchPR -gt 0) { return $branchPR }
    }

    throw "Could not resolve PR. Pass PR=N or run from the feature branch."
}

# Decision: the issue a PR belongs to — the first #<n> in its description, or 0.
function Get-PRBodyIssueNumber {
    param([string]$Body)
    if ($Body -match '#(\d+)') { return [int]$Matches[1] }
    return 0
}

# Decision: the verdict is a checked field (answer.schema.json); only the claude engine gives one.
function Test-EngineGivesCheckedAnswer {
    param([string]$Engine)
    return $Engine -eq 'claude'
}

# Decision: the review's turn budget — one turn per changed file on top of the base, up to the cap.
function Get-ReviewTurnBudget {
    param([string]$Diff, [int]$BaseTurns, [int]$Cap)
    $changedFileCount = ([regex]::Matches($Diff, '(?m)^diff --git')).Count
    return [pscustomobject]@{
        ChangedFileCount = $changedFileCount
        MaxTurns         = [Math]::Min($Cap, $BaseTurns + $changedFileCount)
    }
}

# Decision: the prompt's signal-history section — test results and prior rejections, '' when none.
function Get-ReviewSignalSection {
    param([string]$Signal)
    if ($Signal.Trim()) {
        return "`nSIGNAL HISTORY (test results, prior implementation notes, previous rejections — use this to verify correctness):`n$($Signal.Trim())"
    }
    return ''
}

# Decision: the review prompt. The PR description carries the implementing agent's placement
# deviations (its `Placement deviation:` items under Issues discovered), which review accepts or
# rejects against Architecture Impact § Placement.
function Get-ReviewPrompt {
    param(
        [string]$IssueTitle, [string]$IssueBody, [string]$OwnerComments,
        [string]$PRDescription, [string]$Diff, [string]$SignalSection
    )
    return @"
You are performing a strict code review for a pull request in this repository.

ISSUE TITLE: $IssueTitle

ISSUE BODY (contains Acceptance Criteria):
$IssueBody
$OwnerComments
PR DESCRIPTION:
$($PRDescription.Trim())

PR DIFF:
$Diff
$SignalSection

REVIEW INSTRUCTIONS:
Tools available: Read, Glob, and Grep only — do not attempt Bash commands or any shell invocation.
Test and check results come from the signal history (look for robot emoji Tests Passing comments) and from CI — do not re-run them.

- Read .agents/skills/review/SKILL.md and its REFERENCE.md first and review by that method: read
  the connected code (every caller of a changed function), not only the diff; every finding needs
  a concrete case; the verdict rule and the output shape are in the skill.
- Verify every requirement and acceptance criterion is fully met. The signal history holds the
  test run output (🤖✅ Tests Passing) and the implementation's ``Left undone:`` list — nothing
  left undone may be an acceptance criterion.
- Check that the conventions in AGENTS.md and .agents/skills/ are followed.
- Check placement against the issue's Architecture Impact § Placement and Purpose risks and the
  PR description's ``Placement deviation:`` items, by the skill's § Step 2 placement check: logic in a file
  other than its owning file, or a file that takes on a second purpose, is a BLOCK finding unless
  a listed deviation's reason holds.
- Lint and format are CI's job — report no style findings.

Your answer has two fields, checked against the skill's answer.schema.json:
- ``verdict``: ``approved`` or ``rejected``, by the skill's verdict rule.
- ``report``: the review in markdown, in the shape of the skill's § Step 4 — Report. A rejected
  report opens by naming every finding that must be fixed (for example ``Fix 1 and 3.``).
"@
}

# Decision: what an engine run means for the review — { Name; Message }. Name is usage_limit,
# turns_spent, no_answer, failed, invalid_verdict, approved or rejected.
function Get-ReviewRunResult {
    param([string]$Outcome, [string]$Cause, $Answer, [int]$ChangedFileCount)
    $result = { param($name, $message = '') [pscustomobject]@{ Name = $name; Message = $message } }
    if ($Outcome -eq 'usage_limit') { return & $result 'usage_limit' }
    if ($Outcome -eq 'max_turns') {
        # The same review on the same budget would end the same way: the round fails.
        return & $result 'turns_spent' "Review ran out of turns on $ChangedFileCount changed file(s) — retry needs a larger budget or a smaller PR."
    }
    if ($Outcome -eq 'no_answer') { return & $result 'no_answer' "$Cause" }
    if ($Outcome -ne 'finished') { return & $result 'failed' "Review failed: $Cause" }
    if ($Answer.verdict -notin 'approved', 'rejected') {
        return & $result 'invalid_verdict' "Review produced no checked answer: verdict '$($Answer.verdict)' is not approved or rejected"
    }
    return & $result $Answer.verdict
}

# Decision: the review's comments — { IssueComment; PRComment }.
function Get-ReviewComments {
    param([bool]$Approved, [string]$Report, [int]$IssueNumber)
    if ($Approved) {
        return [pscustomobject]@{
            IssueComment = "🤖✅ Review Approved`n`n$Report`n`n*Proceeding to merge.*"
            PRComment    = "🤖✅ Review Approved — see issue #${IssueNumber}."
        }
    }
    return [pscustomobject]@{
        IssueComment = "🤖❌ Review Rejected`n`n$Report`n`n*Returning to Implementing for fixes.*"
        PRComment    = "🤖❌ Review Rejected — see issue #${IssueNumber} for details."
    }
}

# ── The approval record (#703) ────────────────────────────────────────────────
# Which commit of which pull request the review approved: the carrier's review_approval,
# { pr; sha; at }. The drain reads it to finish an approved pull request whose build
# outlasted its sign-in; the comments never say it to code.

# Decision: the carrier with the approval of PR -PRNumber at commit -Sha recorded at -Now
# (ISO-8601 UTC), as a copy.
function New-ApprovalRecordState {
    param([Parameter(Mandatory)][pscustomobject]$State, [Parameter(Mandatory)][int]$PRNumber,
          [Parameter(Mandatory)][string]$Sha, [Parameter(Mandatory)][datetime]$Now)
    $state  = $State.PSObject.Copy()
    $record = [pscustomobject]@{ pr = $PRNumber; sha = $Sha; at = (ConvertTo-UtcTime -Value $Now).ToString('o') }
    $state | Add-Member -NotePropertyName review_approval -NotePropertyValue $record -Force
    return $state
}

# Decision: the carrier without its approval record, as a copy; $null when it holds none —
# nothing to write.
function Get-ApprovalRemoval {
    param($State)
    if ($null -eq $State -or -not $State.PSObject.Properties['review_approval']) { return $null }
    $state = $State.PSObject.Copy()
    $state.PSObject.Properties.Remove('review_approval')
    return $state
}

# Decision: the review approved commit -Sha of PR -PRNumber — the carrier's record names
# both. A missing or unreadable record is not an approval.
function Test-ApprovalRecorded {
    param($State, [int]$PRNumber, [string]$Sha)
    $record = if ($State) { $State.review_approval } else { $null }
    return ($null -ne $record -and $PRNumber -gt 0 -and [bool]$Sha -and
        "$($record.pr)" -eq "$PRNumber" -and "$($record.sha)" -eq $Sha)
}

function Invoke-Review {
    param([int]$IssueNumber = 0, [int]$PRNumber = 0)

    if ($IssueNumber -eq 0) { $IssueNumber = Get-CurrentIssueNumber }
    $PRNumber = Resolve-PR -IssueNumber $IssueNumber -PRNumber $PRNumber
    if ($IssueNumber -eq 0) {
        $prBody     = gh pr view $PRNumber --json body --jq '.body' 2>&1
        $bodyIssue  = Get-PRBodyIssueNumber -Body "$prBody"
        if ($bodyIssue -ne 0) { $IssueNumber = $bodyIssue }
    }

    if (-not (Test-EngineGivesCheckedAnswer -Engine $EngineConfig.Engine)) {
        throw "the review needs a checked answer and the $($EngineConfig.Engine) engine cannot give one"
    }

    $sp = Get-IssueEstimate -IssueNumber $IssueNumber
    Write-Log "▶ Review — issue #$IssueNumber / PR #$PRNumber  SP=$sp" -Color Cyan
    # An earlier approval ends before the label moves: this review may reject the same commit.
    $cleared = Get-ApprovalRemoval -State (Get-IssueState -IssueNumber $IssueNumber)
    if ($cleared) { Set-PlanningState -IssueNumber $IssueNumber -State $cleared }
    Set-AgentState -IssueNumber $IssueNumber -Label 'agent:reviewing'
    Add-Comment -Number $IssueNumber -Body "· reviewing PR #$PRNumber"

    $issue         = Read-Issue -IssueNumber $IssueNumber -What 'review'
    # Before the diff: a commit pushed while the review runs is never taken as approved.
    $headSha       = (Read-PRHead -PRNumber $PRNumber).Sha
    $diff          = Read-PRPatch -PRNumber $PRNumber
    $prDescription = gh pr view $PRNumber --json body --jq '.body' 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { $prDescription = '(the pull request description could not be read)' }
    $budget = Get-ReviewTurnBudget -Diff $diff -BaseTurns $OrchestratorConfig.MaxTurns_Review `
        -Cap $OrchestratorConfig.MaxTurns_Review_Cap

    # Signal history — includes 🤖✅ Tests Passing output and any prior rejections; read before owner comments.
    $signal        = (Get-SignalComments -IssueNumber $IssueNumber) -join "`n---`n"
    $ownerComments = "$(Format-OwnerComments -IssueNumber $IssueNumber)"
    $prompt = Get-ReviewPrompt -IssueTitle $issue.title -IssueBody $issue.body -OwnerComments $ownerComments `
        -PRDescription $prDescription -Diff $diff -SignalSection (Get-ReviewSignalSection -Signal $signal)

    # The copy read when the module was imported, never the branch's (#565).
    $schema = Get-StageSchema -Stage review -Name Answer

    $run = Invoke-EngineTask -Task 'Review' -Prompt $prompt -Label 'Review' `
        -Tools 'Read', 'Glob', 'Grep' -MaxTurns $budget.MaxTurns -Schema $schema
    $result = Get-ReviewRunResult -Outcome "$($run.Outcome)" -Cause "$($run.Cause)" -Answer $run.Answer `
        -ChangedFileCount $budget.ChangedFileCount
    switch ($result.Name) {
        'usage_limit' { Stop-StageOnUsageLimit -Run $run -Label 'Review' }
        'turns_spent' { Stop-Stage -Outcome turns_spent -Message $result.Message }
        { $_ -in 'no_answer', 'failed', 'invalid_verdict' } { throw $result.Message }
    }

    if ($result.Name -eq 'approved') {
        $state = Get-IssueState -IssueNumber $IssueNumber
        if ($state) {
            Set-PlanningState -IssueNumber $IssueNumber -State (New-ApprovalRecordState -State $state -PRNumber $PRNumber -Sha $headSha -Now (Get-Date))
        } else {
            Write-Log "  ⚠️ Could not load planning state for #${IssueNumber} — the approval is not recorded." -Color Yellow
        }
    }
    $comments = Get-ReviewComments -Approved ($result.Name -eq 'approved') -Report $run.Answer.report `
        -IssueNumber $IssueNumber
    Add-Comment -Number $IssueNumber -Body $comments.IssueComment
    gh pr review $PRNumber --comment --body $comments.PRComment 2>&1 | Out-Null

    if ($result.Name -eq 'rejected') {
        Set-AgentState -IssueNumber $IssueNumber -Label 'agent:implementing'
        Write-Log "❌ Review REJECTED — issue #$IssueNumber returned to Implementing." -Color Red
        # A failed attempt like any other: the orchestrator records it and retries.
        Stop-Stage -Outcome failed -Message 'Review rejected the implementation — the latest 🤖❌ Review Rejected comment lists what to fix.'
    }

    Write-Log "✅ Review APPROVED — PR #$PRNumber — proceeding to merge." -Color Green
    return [pscustomobject]@{ Outcome = 'done' }
}
