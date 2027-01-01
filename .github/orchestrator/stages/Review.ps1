#Requires -Version 7.0
<#
.SYNOPSIS
    Review lane — agent self-review of the open PR against acceptance criteria.

.DESCRIPTION
    Orchestrator library — loaded by Orchestrator.psm1; Invoke-Review is called by Orchestrator.psm1.

    Retrieves the PR diff and the linked issue's acceptance criteria, gathers what the
    review is given beside them (lib/ReviewEvidence.ps1: the weakened tests, and the
    changed tests that also pass on the old code), asks the engine to review the
    implementation, and posts the result as a comment on both the PR and the issue.

    The answer is checked by the engine against .agents/skills/review/answer.schema.json.
    An approval counts only when its lists prove it (Get-ReviewRunResult): every criterion
    of the issue proven, every weakened test accounted for.
    How the review ends is a stage outcome ($StageOutcomes, lib/Config.ps1):
    verdict approved and proven → the approved commit and its needs_owner entries recorded
                       in the carrier (review_approval, #703, #742); returns Outcome 'done';
                       label agent:reviewing, Review lane. Ship holds one with entries.
                       Entries that cannot be recorded end on 'blocked': nothing merges.
                       The record also keeps its follow_ups, opened after the merge (#752).
    the same with a fix_now entry, the pull request's extra round unspent (#752) → the
                       round recorded in the carrier (review_extra_round), no approval
                       recorded; post the entries; label agent:implementing; ends on
                       'extra_round' — implement runs once more, no attempt counted.
    verdict approved, not proven → post what is not proven and the report; no approval
                       recorded; label agent:implementing; ends on 'failed'.
    verdict rejected → post the report; label agent:implementing; ends on 'failed' —
                       the orchestrator records the attempt and retries.
    turn budget spent → ends on 'turns_spent' — the round fails at once.
    allowance spent   → ends on 'usage_limit' — the orchestrator pauses the issue.
    No checked answer → ends on 'failed'; the orchestrator records a failed attempt.
    evidence that cannot be gathered → ends on 'failed' before the engine is called.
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

# Decision: the evidence section of the review's prompt: the issue's criteria (-Criteria,
# numbered C1, C2, … in their order), the weakened tests (-Weakened, Get-WeakenedTests), the
# changed tests that also pass on the old code (-OldCodePasses, Get-OldCodePasses) and what
# the owner decided (-OwnerDecisions, Format-OwnerDecisionRule). An empty list says none.
function Format-ReviewEvidence {
    param([string[]]$Criteria = @(), [object[]]$Weakened = @(), [string[]]$OldCodePasses = @(), [string]$OwnerDecisions = '')
    $list = { param($lines) if (@($lines).Count -gt 0) { @($lines) -join "`n" } else { 'none' } }
    $number = 0
    $numbered = @($Criteria | Where-Object { $_ } | ForEach-Object { $number++; "C$number — $_" })
    $weak     = @($Weakened | Where-Object { $_ } | ForEach-Object { "$($_.Id) — $(Format-WeakenedTest -Item $_)" })
    $passes   = @($OldCodePasses | Where-Object { $_ } | ForEach-Object { "- $_" })
    $owner    = if ($OwnerDecisions.Trim()) { $OwnerDecisions.Trim() } else { 'none' }
    return @"
ACCEPTANCE CRITERIA (answer each one in ``criteria`` under its id):
$(& $list $numbered)

REMOVED TESTS AND ADDED SILENCED CHECKS (account for each one in ``accounted`` under its id):
$(& $list $weak)

NEW OR EDITED TESTS THAT ALSO PASS ON THE OLD CODE (run by the orchestrator on the default branch's src/; such a test does not prove that the change works):
$(& $list $passes)

WHAT THE OWNER DECIDED (for ``needs_owner``, only this section counts as the owner's decision — not the rest of the issue, the brief, the plan or the pull request):
$owner
"@
}

# Decision: one weakened-test item (Get-WeakenedTests) in words, without its id.
function Format-WeakenedTest {
    param([Parameter(Mandatory)]$Item)
    $where = "$($Item.File):$($Item.Line)"
    if ($Item.Kind -eq 'removed test') { return "removed test ``$($Item.Text)`` ($where)" }
    return "$($Item.Kind), added at ${where}: ``$($Item.Text)``"
}

# Decision: the review prompt. -Evidence is Format-ReviewEvidence's text; -ExtraRound is
# Get-ExtraRoundStatus's answer: unless it is 'unspent', fix_now must be empty. The PR description carries the implementing agent's placement
# deviations (its `Placement deviation:` items under Issues discovered), which review accepts or
# rejects against Architecture Impact § Placement.
function Get-ReviewPrompt {
    param(
        [string]$IssueTitle, [string]$IssueBody, [string]$OwnerComments,
        [string]$PRDescription, [string]$Diff, [string]$Evidence, [string]$SignalSection,
        [string]$ExtraRound = 'unreadable'
    )
    $fixNow = if ($ExtraRound -eq 'unspent') {
        "This pull request's one extra round is not spent: an approval with an entry here goes back to implement once."
    } else {
        "This pull request gets no extra round any more, so ``fix_now`` must be an empty list: what is still a real fault goes in ``follow_ups``."
    }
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

$Evidence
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
- Check every item under the PR description's ``Issues discovered`` against the diff, by the skill's
  § Step 2 discovered-items check.
- Lint and format are CI's job — report no style findings.

Your answer has seven fields, checked against the skill's answer.schema.json:
- ``verdict``: ``approved`` or ``rejected``, by the skill's verdict rule.
- ``report``: the review in markdown, in the shape of the skill's § Step 4 — Report. A rejected
  report opens by naming every finding that must be fixed (for example ``Fix 1 and 3.``).
- ``criteria``: every acceptance criterion above with its proof, or ``not_proven``.
- ``accounted``: every listed removed test and silenced check whose reason you accept.
- ``needs_owner``: every deliberate change that is hard to undo and that the owner did not decide.
- ``fix_now``: every finding that does not block and that the same-pull-request rule
  (.agents/skills/implement/SKILL.md § What you discover) says to fix here. $fixNow
- ``follow_ups``: every other real fault that does not block; each is opened as an issue after the merge.
The orchestrator decides from the lists, never from the report: an approval with a criterion
not proven or an item not accounted for goes back to implement.
"@
}

# Decision: test -Proof, as the review names it, is the old-code pass -Pass
# (`<file>::<class>::<test>`): it names that function, whatever case in `[…]`, and no other
# file or class. The file may be a shorter tail of the path or a longer form of it (`./`,
# absolute). A bare function name matches in any file.
function Test-ProofIsOldCodePass {
    param([string]$Proof, [string]$Pass)
    $parts = $Pass -split '::'
    $file  = [regex]::Match($Proof, '[^\s`]+\.py\b').Value
    if ($file -and $file -ne $parts[0] -and -not $parts[0].EndsWith("/$file") -and -not $file.EndsWith("/$($parts[0])")) { return $false }
    $rest  = ($Proof -replace '[^\s`]+\.py\b', '') -replace '(?s)\[.*$', ''
    $class = [regex]::Match($rest, '(\w+)::\w+\W*$').Groups[1].Value
    if ($class -and $class -ne $(if ($parts.Count -gt 2) { $parts[-2] } else { '' })) { return $false }
    return $rest -match "(?<!\w)$([regex]::Escape($parts[-1]))(?!\w)"
}

# Decision: what an approval leaves unproven, one line per fault, none when it is proven. A
# criterion of the issue (-Criteria, C1, C2, … in order) is at fault when the answer leaves
# it out, says not_proven or gives no readable proof, or when every proof is a test that
# also passes on the old code (-OldCodePasses) and the criterion does not ask for behaviour
# to stay the same. A weakened test (-Weakened) is at fault when `accounted` gives it no
# reason. An issue without criteria leaves only the listed ones to judge.
function Get-ReviewFaults {
    param($Answer, [string[]]$Criteria = @(), [object[]]$Weakened = @(), [string[]]$OldCodePasses = @())
    $entries = @($Answer.criteria | Where-Object { $_ })
    $number  = 0
    foreach ($criterion in @($Criteria | Where-Object { $_ })) {
        $number++
        if ("C$number" -notin @($entries | ForEach-Object { "$($_.id)".Trim() })) {
            "Criterion C$number is not in the review's answer: $criterion"
        }
    }
    foreach ($entry in $entries) {
        $name   = "Criterion $($entry.id)"
        $proofs = @($entry.proof | Where-Object { $_ })
        $read   = @($proofs | Where-Object { $_ -isnot [string] -and ("$($_.test)".Trim() -or ("$($_.file)".Trim() -and $_.line)) })
        if ($proofs.Count -eq 0 -or $read.Count -ne $proofs.Count) {
            "$name is not proven: $($entry.criterion)"
            continue
        }
        if ($entry.asks_unchanged -eq $true) { continue }
        $old = @($read | Where-Object {
            $test = "$($_.test)"
            $test -and @($OldCodePasses | Where-Object { $_ -and (Test-ProofIsOldCodePass -Proof $test -Pass $_) }).Count -gt 0
        } | ForEach-Object { "``$($_.test)``" })
        if ($old.Count -eq $read.Count) {
            "$name is not proven — its only proof also passes on the old code, so it does not show that the change works: $($old -join ', ') ($($entry.criterion))"
        }
    }
    $accounted = @($Answer.accounted | Where-Object { $_ -and "$($_.reason)".Trim() } | ForEach-Object { "$($_.id)".Trim() })
    foreach ($item in @($Weakened | Where-Object { $_ -and $_.Id -notin $accounted })) {
        "$($item.Id) has no accepted reason: $(Format-WeakenedTest -Item $item)"
    }
}

# Decision: what an engine run means for the review — { Name; Message; Faults; NeedsOwner;
# FixNow; FollowUps }. Name is usage_limit, turns_spent, no_answer, failed, invalid_verdict,
# approved, extra_round, rejected or not_proven: an approval with Faults (Get-ReviewFaults,
# from -Criteria, -Weakened and -OldCodePasses). NeedsOwner holds a proven approval's
# needs_owner entries: ship holds it. A proven approval with a fix_now entry is extra_round
# while -ExtraRound (Get-ExtraRoundStatus) is 'unspent'; after that it is approved, and the
# entries it still gives are follow-ups, so no finding is lost (#752).
function Get-ReviewRunResult {
    param([string]$Outcome, [string]$Cause, $Answer, [int]$ChangedFileCount,
          [string[]]$Criteria = @(), [object[]]$Weakened = @(), [string[]]$OldCodePasses = @(), [string]$ExtraRound = 'unreadable')
    $result = { param($name, $message = '', $faults = @(), $needsOwner = @(), $fixNow = @(), $followUps = @())
        [pscustomobject]@{ Name = $name; Message = $message; Faults = @($faults); NeedsOwner = @($needsOwner)
            FixNow = @($fixNow); FollowUps = @($followUps) } }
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
    foreach ($list in 'criteria', 'accounted', 'needs_owner', 'fix_now', 'follow_ups') {
        if ($null -eq $Answer.$list) { return & $result 'invalid_verdict' "Review produced no checked answer: '$list' is not a list" }
    }
    # The engine checks that the texts are there, not that they say something.
    foreach ($list in 'fix_now', 'follow_ups') {
        if (@($Answer.$list | Where-Object { -not "$($_.title)".Trim() -or -not "$($_.why)".Trim() }).Count -gt 0) {
            return & $result 'invalid_verdict' "Review produced no checked answer: an entry of '$list' has no title or no why"
        }
    }
    if ($Answer.verdict -eq 'rejected') { return & $result 'rejected' }
    $faults = @(Get-ReviewFaults -Answer $Answer -Criteria $Criteria -Weakened $Weakened -OldCodePasses $OldCodePasses)
    if ($faults.Count -gt 0) { return & $result 'not_proven' '' $faults }
    $needsOwner = @($Answer.needs_owner | Where-Object { $_ })
    $fixNow     = @($Answer.fix_now)
    $followUps  = @($Answer.follow_ups)
    if ($fixNow.Count -gt 0 -and $ExtraRound -eq 'unspent') { return & $result 'extra_round' '' @() $needsOwner $fixNow $followUps }
    $leftover = @($fixNow | ForEach-Object { [pscustomobject]@{ title = $_.title; why = $_.why; waits_on_owner = $false } })
    return & $result 'approved' '' @() $needsOwner @() @($followUps + $leftover)
}

# Decision: needs_owner entries as list lines, for the review's and the hold's comment.
function Format-NeedsOwner {
    param([object[]]$Entries = @())
    return Format-NoteItems -Items @($Entries | Where-Object { $_ } | ForEach-Object { "**$($_.kind)** — $($_.description)" })
}

# Decision: the review's comments — { IssueComment; PRComment } — for -Result, its name
# approved, extra_round, rejected or not_proven (Get-ReviewRunResult).
function Get-ReviewComments {
    param([Parameter(Mandatory)]$Result, [string]$Report, [int]$IssueNumber)
    $followUps = if (@($Result.FollowUps).Count -gt 0) { "$(Format-FollowUpsSection -FollowUps $Result.FollowUps)`n`n" } else { '' }
    switch ($Result.Name) {
        'approved' {
            $next = if (@($Result.NeedsOwner).Count -gt 0) {
                "This change is hard to undo, so it will be held for the owner once its checks pass:`n`n$(Format-NeedsOwner -Entries $Result.NeedsOwner)"
            } else { '*Proceeding to merge.*' }
            return [pscustomobject]@{
                IssueComment = "🤖✅ Review Approved`n`n$Report`n`n$followUps$next"
                PRComment    = "🤖✅ Review Approved — see issue #${IssueNumber}."
            }
        }
        'extra_round' {
            # 🤖 without ❌: no failed attempt, so the recovery code must not read it as one.
            return [pscustomobject]@{
                IssueComment = "🤖 One extra round before the merge`n`nThe review approved this change and found small improvements that belong in the same pull request. Fix each of these:`n`n" +
                    "$(Format-NoteItems -Items @($Result.FixNow | ForEach-Object { "**$($_.title)** — $($_.why)" }))`n`n$followUps" +
                    "The review's report:`n`n$Report`n`n" +
                    '*Returning to Implementing. This is the one extra round of this pull request, not a failed attempt; the next review decides on the merge.*'
                PRComment    = "🤖 One extra round before the merge — see issue #${IssueNumber} for the small fixes."
            }
        }
        'not_proven' {
            return [pscustomobject]@{
                IssueComment = "🤖❌ Review Not Proven`n`nThe review approved this change, but it is not proven. Fix each of these:`n`n" +
                    "$(Format-NoteItems -Items $Result.Faults)`n`nThe review's report:`n`n$Report`n`n*Returning to Implementing for fixes.*"
                PRComment    = "🤖❌ Review Not Proven — see issue #${IssueNumber} for details."
            }
        }
        default {
            return [pscustomobject]@{
                IssueComment = "🤖❌ Review Rejected`n`n$Report`n`n*Returning to Implementing for fixes.*"
                PRComment    = "🤖❌ Review Rejected — see issue #${IssueNumber} for details."
            }
        }
    }
}

# ── The approval record (#703) ────────────────────────────────────────────────
# Which commit of which pull request the review approved: the carrier's review_approval,
# { pr; sha; at; needs_owner; follow_ups }: the changes ship holds for the owner (#742) and
# the follow-ups opened after the merge (#752). The drain reads it to finish an approved pull request whose build
# outlasted its sign-in; the comments never say it to code.

# Decision: the carrier with the approval of PR -PRNumber at commit -Sha recorded at -Now
# (ISO-8601 UTC) with its needs_owner entries -NeedsOwner and its follow-ups -FollowUps, as a copy.
function New-ApprovalRecordState {
    param([Parameter(Mandatory)][pscustomobject]$State, [Parameter(Mandatory)][int]$PRNumber,
          [Parameter(Mandatory)][string]$Sha, [Parameter(Mandatory)][datetime]$Now, [object[]]$NeedsOwner = @(), [object[]]$FollowUps = @())
    $state  = $State.PSObject.Copy()
    $record = [pscustomobject]@{ pr = $PRNumber; sha = $Sha; at = (ConvertTo-UtcTime -Value $Now).ToString('o')
        needs_owner = @($NeedsOwner | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ kind = "$($_.kind)"; description = "$($_.description)" } })
        follow_ups  = @($FollowUps | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ title = "$($_.title)".Trim(); why = "$($_.why)".Trim(); waits_on_owner = [bool]$_.waits_on_owner } }) }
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

# Decision: the needs_owner entries of PR -PRNumber's approval record, whichever commit it
# names; none for another pull request's record, no record or one without the field.
function Get-ApprovalNeedsOwner {
    param($State, [int]$PRNumber)
    $record = if ($State) { $State.review_approval } else { $null }
    if ($null -eq $record -or "$($record.pr)" -ne "$PRNumber") { return @() }
    return @($record.needs_owner | Where-Object { $_ })
}

# Decision: the review's follow-ups ({ title; why; waits_on_owner }) in PR -PRNumber's
# approval record, read as Get-ApprovalNeedsOwner reads its entries.
function Get-ApprovalFollowUps {
    param($State, [int]$PRNumber)
    $record = if ($State) { $State.review_approval } else { $null }
    if ($null -eq $record -or "$($record.pr)" -ne "$PRNumber") { return @() }
    return @($record.follow_ups | Where-Object { $_ })
}

# ── The extra round (#752) ────────────────────────────────────────────────────
# Whose one extra round is spent: the carrier's review_extra_round,
# { pr; at; attempt_count; attempts } — the pull request, and the stored attempt count and
# the number of attempts[] entries when the round started. It is written before the comment
# and the label, so a run that dies never starts a second round, and never removed.

# Decision: the carrier with the extra round of PR -PRNumber started at -Now, as a copy.
function New-ExtraRoundState {
    param([Parameter(Mandatory)][pscustomobject]$State, [Parameter(Mandatory)][int]$PRNumber, [Parameter(Mandatory)][datetime]$Now)
    $state = $State.PSObject.Copy()
    $state | Add-Member -NotePropertyName review_extra_round -Force -NotePropertyValue ([pscustomobject]@{
        pr            = $PRNumber
        at            = (ConvertTo-UtcTime -Value $Now).ToString('o')
        attempt_count = [int]$State.attempt_count
        attempts      = @($State.attempts | Where-Object { $_ }).Count
    })
    return $state
}

# Decision: PR -PRNumber's extra round — 'unspent' (no record, or another pull request's),
# 'spent', or 'unreadable' without a carrier: the limit of one cannot be held, so none starts.
function Get-ExtraRoundStatus {
    param($State, [int]$PRNumber)
    if ($null -eq $State) { return 'unreadable' }
    $record = $State.review_extra_round
    if ($null -ne $record -and "$($record.pr)" -eq "$PRNumber") { return 'spent' }
    return 'unspent'
}

# Decision: the attempt count an implement run of the extra round keeps, or $null outside one.
# A failure since the round started, or an owner's reset, ends it; a pause or restart does not.
function Get-ExtraRoundAttemptCount {
    param($State)
    $record = if ($State) { $State.review_extra_round } else { $null }
    if ($null -eq $record -or [int]$State.attempt_count -ne [int]$record.attempt_count) { return $null }
    $later = @($State.attempts | Where-Object { $_ } | Select-Object -Skip ([int]$record.attempts))
    if (@($later | Where-Object { "$($_.reason)" }).Count -gt 0) { return $null }
    return [int]$record.attempt_count
}

# What the owner decided in the issue (Format-OwnerDecisionRule), from the issue, its owner
# comments and its carrier. A split parent's answers come from the parent's own carrier,
# never from the copy in this body: an agent can write that section into an issue it proposes.
function Read-OwnerDecisions {
    param([Parameter(Mandatory)]$Issue, [object[]]$Comments = @(), $State, [Parameter(Mandatory)][object[]]$Headings)
    $inherited = ''
    if ($Issue.body.Contains($KanbanInheritedBeginMarker) -and $Issue.body -match '(?m)^Parent: #(\d+)\s*$') {
        $parent    = [int]$Matches[1]
        $inherited = Format-InheritedDecisions -Decided @((Get-IssueState -IssueNumber $parent).decided_questions) -ParentNumber $parent
    }
    return Format-OwnerDecisionRule -Comments $Comments -Decided @($State.decided_questions) -Inherited $inherited `
        -Body $Issue.body -Headings $Headings -PersonOpened (Test-PersonOpenedIssue -Issue $Issue -AppSlug (Get-AppSlug))
}

function Invoke-Review {
    param([int]$IssueNumber = 0, [int]$PRNumber = 0)

    if ($IssueNumber -eq 0) { $IssueNumber = Get-CurrentIssueNumber }
    $PRNumber = Resolve-PR -IssueNumber $IssueNumber -PRNumber $PRNumber
    if ($IssueNumber -eq 0) {
        $prBody     = gh pr view $PRNumber --json body --jq '.body' 2>$null
        if ($LASTEXITCODE -ne 0) { $prBody = '' }
        $bodyIssue  = Get-PRBodyIssueNumber -Body "$prBody"
        if ($bodyIssue -ne 0) { $IssueNumber = $bodyIssue }
    }

    if (-not (Test-EngineGivesCheckedAnswer -Engine $EngineConfig.Engine)) {
        throw "the review needs a checked answer and the $($EngineConfig.Engine) engine cannot give one"
    }

    $sp = Get-IssueEstimate -IssueNumber $IssueNumber
    Write-Log "▶ Review — issue #$IssueNumber / PR #$PRNumber  SP=$sp" -Color Cyan
    # An earlier approval ends before the label moves: this review may reject the same commit.
    $before  = Get-IssueState -IssueNumber $IssueNumber
    $cleared = Get-ApprovalRemoval -State $before
    if ($cleared) { Set-PlanningState -IssueNumber $IssueNumber -State $cleared }
    Set-AgentState -IssueNumber $IssueNumber -Label 'agent:reviewing'
    Add-Comment -Number $IssueNumber -Body "· reviewing PR #$PRNumber"

    $issue         = Read-Issue -IssueNumber $IssueNumber -What 'review'
    # Before the diff: a commit pushed while the review runs is never taken as approved.
    $headSha       = (Read-PRHead -PRNumber $PRNumber).Sha
    $diff          = Read-PRPatch -PRNumber $PRNumber
    $prDescription = gh pr view $PRNumber --json body --jq '.body' 2>$null | Out-String
    if ($LASTEXITCODE -ne 0) { $prDescription = '(the pull request description could not be read)' }
    $budget = Get-ReviewTurnBudget -Diff $diff -BaseTurns $OrchestratorConfig.MaxTurns_Review `
        -Cap $OrchestratorConfig.MaxTurns_Review_Cap

    # Signal history — includes 🤖✅ Tests Passing output and any prior rejections; read before owner comments.
    $signal        = (Get-SignalComments -IssueNumber $IssueNumber) -join "`n---`n"
    $comments      = @(Get-OwnerComments -IssueNumber $IssueNumber -WithPR)

    # The evidence, gathered before the model runs: the lists the answer is decided on.
    Confirm-ReviewCommit -Sha $headSha
    $headings = @(Get-IssueHeadings)
    $evidence = @{
        Criteria      = @(Get-IssueCriteria -Body $issue.body -Headings $headings)
        Weakened      = @(Read-WeakenedTests -Patch $diff -Sha $headSha)
        OldCodePasses = @(Read-OldCodePasses -Patch $diff -Sha $headSha)
    }
    $decisions = Read-OwnerDecisions -Issue $issue -Comments $comments -State $before -Headings $headings
    $prompt = Get-ReviewPrompt -IssueTitle $issue.title -IssueBody $issue.body -OwnerComments (Format-OwnerCommentBlock -Comments $comments) `
        -PRDescription $prDescription -Diff $diff -Evidence (Format-ReviewEvidence @evidence -OwnerDecisions $decisions) -SignalSection (Get-ReviewSignalSection -Signal $signal) `
        -ExtraRound (Get-ExtraRoundStatus -State $before -PRNumber $PRNumber)

    # The copy read when the module was imported, never the branch's (#565).
    $schema = Get-StageSchema -Stage review -Name Answer

    $run = Invoke-EngineTask -Task 'Review' -Prompt $prompt -Label 'Review' `
        -Tools 'Read', 'Glob', 'Grep' -MaxTurns $budget.MaxTurns -Schema $schema
    # Read again: an approval is decided and recorded on the carrier as it is now.
    $state  = if ("$($run.Answer.verdict)" -eq 'approved') { Get-IssueState -IssueNumber $IssueNumber } else { $null }
    $result = Get-ReviewRunResult -Outcome "$($run.Outcome)" -Cause "$($run.Cause)" -Answer $run.Answer `
        -ChangedFileCount $budget.ChangedFileCount @evidence -ExtraRound (Get-ExtraRoundStatus -State $state -PRNumber $PRNumber)
    switch ($result.Name) {
        'usage_limit' { Stop-StageOnUsageLimit -Run $run -Label 'Review' }
        'turns_spent' { Stop-Stage -Outcome turns_spent -Message $result.Message }
        { $_ -in 'no_answer', 'failed', 'invalid_verdict' } { throw $result.Message }
    }

    # Before the comments and the label. No approval is recorded: a build that outlasts its
    # sign-in would merge a recorded one without the extra round.
    if ($result.Name -eq 'extra_round') { Set-PlanningState -IssueNumber $IssueNumber -State (New-ExtraRoundState -State $state -PRNumber $PRNumber -Now (Get-Date)) }
    if ($result.Name -eq 'approved') {
        if ($state) {
            Set-PlanningState -IssueNumber $IssueNumber -State (New-ApprovalRecordState -State $state -PRNumber $PRNumber -Sha $headSha -Now (Get-Date) -NeedsOwner $result.NeedsOwner -FollowUps $result.FollowUps)
        } elseif ($result.NeedsOwner.Count -gt 0) {
            # Unrecorded, ship would not see them and merge a change that waits for the owner.
            Stop-Stage -Outcome blocked -Message "The review of PR #$PRNumber found a change that is hard to undo, and the state of issue #$IssueNumber could not be loaded to record it — nothing was merged." `
                -OwnerMessage "🤖❌ Not merged — needs you`n`nPR #$PRNumber makes a change that is hard to undo, and this issue's AGENT-STATE block could not be read to record it, so nothing was merged:`n`n$(Format-NeedsOwner -Entries $result.NeedsOwner)"
        } else {
            Write-Log "  ⚠️ Could not load planning state for #${IssueNumber} — the approval is not recorded, and its follow-ups stand only in the comment." -Color Yellow
        }
    }
    $answered = Get-ReviewComments -Result $result -Report $run.Answer.report -IssueNumber $IssueNumber
    Add-Comment -Number $IssueNumber -Body $answered.IssueComment
    gh pr review $PRNumber --comment --body $answered.PRComment 2>&1 | Out-Null

    if ($result.Name -eq 'rejected') {
        Set-AgentState -IssueNumber $IssueNumber -Label 'agent:implementing'
        Write-Log "❌ Review REJECTED — issue #$IssueNumber returned to Implementing." -Color Red
        # A failed attempt like any other: the orchestrator records it and retries.
        Stop-Stage -Outcome failed -Message 'Review rejected the implementation — the latest 🤖❌ Review Rejected comment lists what to fix.'
    }

    if ($result.Name -eq 'not_proven') {
        Set-AgentState -IssueNumber $IssueNumber -Label 'agent:implementing'
        Write-Log "❌ Review approved without proof — issue #$IssueNumber returned to Implementing." -Color Red
        Stop-Stage -Outcome failed -Message 'Review approved a change that is not proven — the latest 🤖❌ Review Not Proven comment lists what is missing.'
    }

    if ($result.Name -eq 'extra_round') {
        Set-AgentState -IssueNumber $IssueNumber -Label 'agent:implementing'
        Write-Log "🔧 Review approved with small findings — issue #$IssueNumber returned to Implementing for its one extra round." -Color Yellow
        Stop-Stage -Outcome extra_round -Message 'Review approved with small findings — the latest 🤖 One extra round comment lists what to fix.'
    }

    Write-Log "✅ Review APPROVED — PR #$PRNumber — proceeding to ship." -Color Green
    return [pscustomobject]@{ Outcome = 'done' }
}
