#Requires -Version 7.0
<#
.SYNOPSIS
    Implementing lane -- Develop -> PR.

.DESCRIPTION
    Orchestrator library -- loaded by Orchestrator.psm1; Invoke-Implement is called by
    Orchestrator.psm1 for an issue in the Implementing lane.

    Refine, Architect and Plan are NOT run here -- they are the pre-backlog
    refine → architect → plan (Refine.ps1) that already granted agent:backlog. By the time an
    issue reaches Implementing it is refined, architected and planned, so this lane
    only builds and ships:

    Phase 1 Develop -- the engine implements every requirement; verifies with
                       the full test command (.github/orchestrator/test.ps1),
                       which decides itself whether Pester runs.
    Phase 2 PR      -- commits (the message is made from the answer), pushes, opens the PR or
                       rewrites its description, from the pull request template.

    Invoke-Implement opens with a thin readiness re-check (belt-and-suspenders):
    it warns if an issue somehow reached Implementing without full alignment, but
    does not re-run alignment -- that belongs before the backlog.

    Decisions are pure and I/O sits at the edges (.agents/skills/implement/REFERENCE.md
    § Coding Principles 4). A decision's comment starts with "Decision:", and it sits
    directly above the edge that calls it; it reaches no gh, git, file, engine, clock or
    environment and logs nothing — the repository and the default branch come in as
    parameters. Edges do the I/O and switch only on what a decision returned.
#>

$ErrorActionPreference = 'Stop'
# Module-internal library -- loaded by Orchestrator.psm1, which loads Config.ps1 and
# GitHub.ps1 before this file. Declares no top-level param(): dot-sourcing runs it in the caller's scope.
# ── The record of what changed (#346) ─────────────────────────────────────────
# The "Files changed" list comes from git, never from the edits the agent asked for:
# an edit the engine refused changed nothing, and a file deleted by a shell command
# never appears as an edit. Every path that differs from the commit the attempt
# started from — commits made during the run, uncommitted changes, untracked files.
# Rename detection is off, so a rename reads as one deleted and one added path.

# The lead that marks the orchestrator's blocked note: a build waiting on open blockers.
$KanbanBlockedNoteLead = '🤖⏸ Build waits on open blockers'

# Decision: the blocked note for the open -Blockers ({ Number; Title } each): the lead, one
# `- #N — title` line per blocker and when the build starts.
function Format-BlockedNote {
    param([object[]]$Blockers)
    $lines = @($Blockers | ForEach-Object { "- #$($_.Number) — $($_.Title)" })
    return (@($KanbanBlockedNoteLead, '') + $lines + @('', 'The build starts on its own when the last one closes.')) -join "`n"
}

# Decision: whether a blocked note is due — $true when none of the orchestrator's
# -SignalComments is a blocked note, or when the newest one names a different set of
# blocker numbers than the open -Blockers.
function Test-BlockedNoteDue {
    param([object[]]$SignalComments = @(), [object[]]$Blockers = @())
    $notes = @($SignalComments | Where-Object { "$_".StartsWith($KanbanBlockedNoteLead) })
    if ($notes.Count -eq 0) { return $true }
    $named = @([regex]::Matches("$($notes[-1])", '(?m)^- #(\d+)\b') | ForEach-Object { [int]$_.Groups[1].Value } | Sort-Object -Unique)
    $open  = @($Blockers | ForEach-Object { [int]$_.Number } | Sort-Object -Unique)
    return (($named -join ',') -ne ($open -join ','))
}

# Decision: the attempt's changed files — { path; change } in git's order, each path once —
# from the NUL-separated output of `git diff --name-status -z` (-NameStatus) and of
# `git ls-files --others -z` (-Untracked); an untracked file is 'added'.
function ConvertFrom-AttemptDiff {
    param([string]$NameStatus = '', [string]$Untracked = '')
    $files = [System.Collections.Generic.List[object]]::new()
    $seen  = [System.Collections.Generic.HashSet[string]]::new()

    $tokens = @($NameStatus -split [char]0 | Where-Object { $_ })
    for ($i = 0; $i + 1 -lt $tokens.Count; $i += 2) {
        $change = switch -Regex ($tokens[$i]) {
            '^A'    { 'added' }
            '^D'    { 'deleted' }
            default { 'changed' }   # M, T (and anything rename-free git reports)
        }
        $path = $tokens[$i + 1]
        if ($seen.Add($path)) { $files.Add([pscustomobject]@{ path = $path; change = $change }) }
    }

    foreach ($path in @($Untracked -split [char]0 | Where-Object { $_ })) {
        if ($seen.Add($path)) { $files.Add([pscustomobject]@{ path = $path; change = 'added' }) }
    }
    return $files.ToArray()
}

# Edge: the files the attempt changed since -BaseCommit, read from git.
function Get-AttemptChangedFiles {
    param([string]$BaseCommit)
    $nameStatus = ''
    if ($BaseCommit) {
        $nameStatus = (git -c core.quotePath=false diff --name-status --no-renames -z $BaseCommit 2>$null) -join ''
    }
    $untracked = (git -c core.quotePath=false ls-files --others --exclude-standard -z 2>$null) -join ''
    $global:LASTEXITCODE = 0
    return ConvertFrom-AttemptDiff -NameStatus $nameStatus -Untracked $untracked
}

# Decision: the attempt's changed files with each resolved conflict file (#367) not yet
# listed added as 'changed' — the merge commit holds them, but they are the attempt's work.
function Select-AttemptChangedFiles {
    param([array]$ChangedFiles = @(), [string[]]$Conflicts = @())
    $files  = @($ChangedFiles | Where-Object { $null -ne $_ })
    $listed = @($files | ForEach-Object { $_.path })
    foreach ($f in $Conflicts) {
        if ($listed -notcontains $f) { $files += [pscustomobject]@{ path = $f; change = 'changed' } }
    }
    return $files
}

# The "Files changed" section of the 🤖 Implementation record, or '' when nothing did.
function Format-ChangedFiles {
    param([array]$ChangedFiles)
    $entries = @($ChangedFiles | Where-Object { $_ })
    if ($entries.Count -eq 0) { return '' }
    $lines = ($entries | ForEach-Object { "- ``$($_.path)`` — $($_.change)" }) -join "`n"
    return "`n`n**Files changed ($($entries.Count)):**`n$lines"
}

# The closing note read from the implement run's checked answer (#418): its three
# lists, every item kept, in answer order — IssuesDiscovered as objects { item, ending,
# outcome }, the ending fixed, follow_up or note (#751) — AlreadyMet — the agent's statement that
# existing code already meets every acceptance criterion (#516) — and FollowUps, the
# follow-up issues it proposes (#536), each { title, why, waits_on_owner }; the
# orchestrator opens them after the merge, or after the issue is closed as already
# implemented; the agent never does — and ChangeType and ChangeDescription, which make
# the commit message (Format-CommitMessage). The fields are
# described in .agents/skills/implement/answer.schema.json. Throws when the answer
# lacks a list, the flag, the change's type or description or a well-formed follow-up, or
# holds a discovered item without one ending or whose `follow_up` names no proposed follow-up, so nothing is recorded as
# `none` — or as met — that the agent did not say, and no fault is only written down.
function Get-ClosingNote {
    param($Answer)
    $has = {
        param([string]$Name)
        if ($Answer -is [System.Collections.IDictionary]) { return $Answer.Contains($Name) }
        if ($null -ne $Answer) { return $null -ne $Answer.PSObject.Properties[$Name] }
        return $false
    }
    $fields = [ordered]@{ Implemented = 'implemented'; LeftUndone = 'left_undone'; IssuesDiscovered = 'issues_discovered' }
    $note   = @{}
    foreach ($key in $fields.Keys) {
        $name  = $fields[$key]
        # Read the value directly: an if-expression would unroll the list.
        $value = $null
        if (& $has $name) { $value = $Answer.$name }
        if ($value -isnot [System.Collections.IList]) {
            throw "Implement produced no checked answer: '$name' is not a list"
        }
        if ($key -ne 'IssuesDiscovered') { $note[$key] = [string[]]@($value | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) }
    }
    $met = $null
    if (& $has 'already_met') { $met = $Answer.already_met }
    if ($met -isnot [bool]) {
        throw "Implement produced no checked answer: 'already_met' is not a boolean"
    }
    $note['AlreadyMet'] = $met

    $followUps = $null
    if (& $has 'follow_ups') { $followUps = $Answer.follow_ups }
    if ($followUps -isnot [System.Collections.IList]) {
        throw "Implement produced no checked answer: 'follow_ups' is not a list"
    }
    $get = { param($From, $Name) if ($From -is [System.Collections.IDictionary]) { $From[$Name] } elseif ($null -ne $From) { $From.$Name } }
    $note['FollowUps'] = [object[]]@(foreach ($f in $followUps) {
        $title = "$(& $get $f 'title')".Trim()
        $why   = "$(& $get $f 'why')".Trim()
        $waits = & $get $f 'waits_on_owner'
        if (-not $title -or -not $why -or $waits -isnot [bool]) {
            throw "Implement produced no checked answer: a follow-up needs a title, a why and the boolean waits_on_owner"
        }
        [pscustomobject]@{ title = $title; why = $why; waits_on_owner = $waits }
    })
    # Titles are compared as Get-PendingFollowUps compares them: trimmed, any case.
    $titles   = @($note['FollowUps'] | ForEach-Object { $_.title })
    $position = 0
    $note['IssuesDiscovered'] = [object[]]@(foreach ($d in $Answer.issues_discovered) {
        $position++
        $item    = "$(& $get $d 'item')".Trim()
        $ending  = "$(& $get $d 'ending')".Trim()
        $outcome = "$(& $get $d 'outcome')".Trim()
        if (-not $item) { throw "Implement produced no checked answer: discovered item $position has no text in 'item'" }
        if ($ending -cnotin 'fixed', 'follow_up', 'note') {
            throw "Implement produced no checked answer: the discovered item '$item' has no ending (fixed, follow_up or note)"
        }
        if (-not $outcome) { throw "Implement produced no checked answer: the discovered item '$item' has no outcome" }
        if ($ending -eq 'follow_up' -and $outcome -notin $titles) {
            throw "Implement produced no checked answer: the discovered item '$item' is a follow_up, but 'follow_ups' has no title '$outcome'"
        }
        [pscustomobject]@{ item = $item; ending = $ending; outcome = $outcome }
    })
    # Optional: logic placed against Architecture Impact § Placement, each with its
    # owning Module Map row and reason, for review to accept or reject.
    $deviations = @()
    if (& $has 'placement_deviations') {
        $value = $Answer.placement_deviations
        if ($value -isnot [System.Collections.IList]) {
            throw "Implement produced no checked answer: 'placement_deviations' is not a list"
        }
        $deviations = @($value | Where-Object { $null -ne $_ })
    }
    $note['PlacementDeviations'] = $deviations
    $texts = [ordered]@{ ChangeType = 'change_type'; ChangeDescription = 'change_description' }
    foreach ($key in $texts.Keys) {
        $note[$key] = "$(& $get $Answer $texts[$key])".Trim()
        if (-not $note[$key]) { throw "Implement produced no checked answer: '$($texts[$key])' is missing or blank" }
    }
    return $note
}

# The `Follow-ups:` section of the 🤖 Implementation record: each proposed follow-up by
# title and whether it waits on the owner. They are opened later (Open-FollowUps), not now.
function Format-FollowUpsSection {
    param([object[]]$FollowUps = @())
    $items = @($FollowUps | Where-Object { $_ } | ForEach-Object {
        if ($_.waits_on_owner) { "$($_.title) — waits on the owner" } else { "$($_.title)" }
    })
    return Format-NoteSection -Label 'Follow-ups' -Items $items
}

# The 🤖 signal that holds an issue the implement run built nothing for (#516): an
# empty branch only shows that nothing changed, so the issue stays open with every
# item the closing note left undone, for the owner.
function Format-NothingBuiltComment {
    param([string[]]$LeftUndone = @())
    $items = @($LeftUndone | Where-Object { $_ })
    $list  = if ($items.Count -gt 0) { "Left undone:`n$(Format-NoteItems -Items $items)" }
             else { 'Left undone: the closing note gave none.' }
    return "🤖❌ Nothing was built — needs you`n`n" +
           "The implement run changed nothing, and its closing note does not state that existing code " +
           "already meets the acceptance criteria, so the issue stays open — it is not closed as done.`n`n" +
           "$list`n`n" +
           "Once what blocks it is settled, comment on this issue — that starts a new round."
}

# One list of the closing note in the 🤖 Implementation record: `<Label>: none` when
# empty, else the label and one `- <item>` line per item. The labels are what the
# review reads.
function Format-NoteSection {
    param([string]$Label, [string[]]$Items)
    $lines = Format-NoteItems -Items $Items
    if (-not $lines) { return "${Label}: none" }
    return "${Label}:`n$lines"
}

# The five dense lines of the 🤖 Implementation record, shared by every way an
# attempt ends: Commands and Procedure are returned too, for the Attempts entry.
function New-ImplementationRecord {
    param([hashtable]$DevResult, [array]$Commands)
    $commandsLine  = (@($Commands | Where-Object { $_ }) | ForEach-Object { "$($_.Name) → $($_.Exit)" }) -join '  '
    $procedureLine = "AGENTS.md $(if ($DevResult.AgentsMdRead)  {'✓'} else {'✗'})  " +
                     "CONTEXT.md $(if ($DevResult.ContextMdRead) {'✓'} else {'✗'})  " +
                     "skill $(if ($DevResult.SkillRead)          {'✓'} else {'✗'})  " +
                     "pytest $(if ($DevResult.TestedOnce)        {'✓'} else {'✗'})"
    $body = "🤖 Implementation$($DevResult.FileSection)" +
            "`n`n$(Format-NoteSection -Label 'Implemented' -Items $DevResult.Implemented)" +
            "`n$(Format-NoteSection -Label 'Left undone' -Items $DevResult.LeftUndone)" +
            "`n$(Format-NoteSection -Label 'Issues discovered' -Items (Format-DiscoveredItems -Items $DevResult.IssuesDiscovered))" +
            "`n$(Format-FollowUpsSection -FollowUps $DevResult.FollowUps)" +
            "`nCommands: $commandsLine" +
            "`nProcedure: $procedureLine"
    return @{ Body = $body; Commands = $commandsLine; Procedure = $procedureLine }
}

# The 🤖 signal that ends a round on a refused edit: each file, why a retry cannot
# help, and what the owner does next. SECURITY.md § Protected paths explains it.
function Format-RefusalComment {
    param([string[]]$RefusedFiles, [string]$Branch, [string]$PushNote = '', [string]$Repo, [string]$DefaultBranch)
    $list = ($RefusedFiles | ForEach-Object { "- ``$_`` — the engine protects this path" }) -join "`n"
    $body = "🤖❌ Engine refused an edit — needs you`n`n" +
            "The engine would not change these file(s). It protects them in an unattended run, whatever the " +
            "allow rules say, so another attempt cannot help and none was started:`n`n$list`n`n" +
            "The change to these files is yours to make: commit it on branch ``$Branch``, then comment on this " +
            "issue — that starts a new round, which builds on the branch and opens the PR."
    if ($PushNote) { $body += "`n`n$PushNote" }
    $body += "`n`nWhy: [SECURITY.md — Protected paths](https://github.com/$Repo/blob/$DefaultBranch/SECURITY.md#protected-paths)."
    return $body
}

# The 🤖 signal that ends a round on conflict markers left after the agent's turn
# (#367): each file, and what the owner does next.
function Format-MarkersLeftComment {
    param([string[]]$MarkerFiles, [string]$Branch, [string]$DefaultBranch)
    $list = ($MarkerFiles | ForEach-Object { "- ``$_``" }) -join "`n"
    return "🤖❌ Conflict markers left — needs you`n`n" +
           "Merging ``$DefaultBranch`` into ``$Branch`` conflicted, and after the agent's turn these file(s) " +
           "still hold conflict markers, so the merge was aborted, nothing was pushed and no retry was started:`n`n$list`n`n" +
           "Resolve these files on branch ``$Branch`` — with GitHub's conflict editor on the pull request, or by " +
           "merging ``$DefaultBranch`` locally — then comment on this issue. That starts a new round with " +
           "your comment in the agent's instructions."
}

# ── Phase 1: Develop ──────────────────────────────────────────────────────────

# The MERGE CONFLICT section of the agent prompt (#367), '' when nothing conflicts.
# It comes before the numbered instructions: settling the merge is the first task.
function Format-ConflictInstructions {
    param([string[]]$Conflicts, [string]$DefaultBranch)
    $files = @($Conflicts | Where-Object { $_ })
    if ($files.Count -eq 0) { return '' }
    $list = ($files | ForEach-Object { "- $_" }) -join "`n"
    return @"

MERGE CONFLICT:
The orchestrator merged $DefaultBranch into this branch, and these files conflict:
$list
Resolving these conflicts is your FIRST task, before anything else. In each file, keep what
both sides changed — combine the two versions rather than choosing one — and remove every
conflict marker line (``<<<<<<<``, ``=======``, ``>>>>>>>``). Edit the files only: never run
``git merge``, ``git commit``, ``git merge --abort`` or ``git push``. The orchestrator completes the
merge, runs the tests and pushes. Conflict markers left in any of these files end the round.

"@
}

# Decision: the Develop prompt — the issue, the owner's comments (-OwnerComments, which also
# hold the owner's feedback on the issue's open pull request, #537: a revision round reads the
# review that started it, and each inline comment under its path:line with its suggestion block
# verbatim), the 🤖 signal history (-SignalComments: review rejections, CI failures, prior
# implementation summaries and errors) and the MERGE CONFLICT section (-ConflictInstructions).
function Format-DevelopPrompt {
    param(
        [int]$Number, [string]$Branch, [string]$Title, [string]$Body,
        [string]$OwnerComments = '', [string[]]$SignalComments = @(), [string]$ConflictInstructions = ''
    )
    $signal = $SignalComments -join "`n---`n"
    $signalSection = if ($signal.Trim()) {
        "`nISSUE SIGNAL HISTORY (agent decisions and outcomes — address all rejections and failures before finishing):`n$($signal.Trim())"
    } else { '' }
    return @"
You are implementing GitHub issue #$Number on branch $Branch in this repository.

ISSUE TITLE: $Title

ISSUE BODY:
$Body
$OwnerComments$signalSection
${ConflictInstructions}INSTRUCTIONS:
0. If the issue body has an "Attempts" section, earlier attempts failed. Read each failure there
   and in the signal history (test output, review rejections, CI logs), find the root cause with the
   ``diagnosis`` skill (``.agents/skills/diagnosis/SKILL.md``), and fix it — do not repeat an approach
   that already failed. The branch may already hold earlier work; build on it.
1. Read AGENTS.md, CONTEXT.md and TEMPLATE.md first to understand the project boundaries and constraints (TEMPLATE.md: its Architectural Constraints, and the rest when the work touches a template-owned path).
2. Read the relevant parts of the codebase before writing any code.
3. Implement every requirement listed in the issue body completely. Put each piece of new logic in
   the file the issue's Architecture Impact § Placement names, reusing the functions it names. Logic
   you place in another file goes in your answer's ``placement_deviations`` with its owning Module Map
   row and the reason; review accepts or rejects that reason. A fault you discover on the way is
   fixed in this change when the implement skill's § What you discover says so.
4. Follow all conventions in AGENTS.md. The skill files in ``.agents/skills/`` are your constraint documents — locate the relevant skill via the Skills index in AGENTS.md, then read its SKILL.md (and REFERENCE.md / EXAMPLES.md if linked) before implementing.
5. After implementation run the tests of what you changed (a test, a test file or a folder) with ``uv run pytest <target>``, and run ``uv run ruff check``, ``uv run ruff format --check`` and ``uv run pyright``, which CI requires too. Do not run the whole suite: the orchestrator runs it after you finish.
6. If the tests you ran fail, diagnose and fix the root cause before stopping.
7. Do NOT commit any changes — only implement.
8. Your answer is your closing note, checked against ``.agents/skills/implement/answer.schema.json``,
   which says what each field holds. The orchestrator posts every item to the issue and the pull
   request; an empty list means none. Give every discovered item its ending by the skill's
   § What you discover, and carry over what is still true of the last closing note recorded in
   ``attempts`` in the issue's AGENT-STATE block, as that section says. Set ``already_met`` true only when existing code already
   meets every acceptance criterion, so no change was needed, as the schema describes.
   ``change_type`` and ``change_description`` become the commit message and the pull request's title.
9. Never open, label or edit a GitHub issue, and never edit ``ISSUES.md``. Each follow-up issue
   the work needs goes only in ``follow_ups`` — its title, why it is needed, and whether it waits
   on the owner. The orchestrator opens them after the pull request merges, or after the issue is
   closed as already implemented.
"@
}

# Decision: the progress step a tool call marks — { Name; Comment } for Explored (a Read, Glob
# or Grep), Writing (a Write or Edit of a file) or Tested (a Bash command running pytest), when
# -Marked does not hold that step yet; else $null. The three steps never match the same call.
function Get-ProgressStep {
    param($Call, [hashtable]$Marked)
    if ($Call.Name -in @('Read', 'Glob', 'Grep') -and -not $Marked.Explored) {
        return [pscustomobject]@{ Name = 'Explored'; Comment = '· exploring codebase' }
    }
    if ($Call.Name -in @('Write', 'Edit') -and $Call.Input.file_path -and -not $Marked.Writing) {
        return [pscustomobject]@{ Name = 'Writing'; Comment = '· writing implementation' }
    }
    if ($Call.Name -eq 'Bash' -and "$($Call.Input.command)" -match 'pytest' -and -not $Marked.Tested) {
        return [pscustomobject]@{ Name = 'Tested'; Comment = '· running tests' }
    }
    return $null
}

# Decision: the 🤖 signal of the full test command — Tests Failing with its whole output, or
# Tests Passing with its last four non-blank lines (one summary line per runner).
function Format-TestResultComment {
    param([string]$Output, $ExitCode)
    if ($ExitCode -ne 0) {
        return "🤖⚠️ Tests Failing`n`n$(Format-ErrorBlock -Raw $Output)"
    }
    $testSummary = (($Output -split '\r?\n') | Where-Object { $_.Trim() } | Select-Object -Last 4) -join "`n"
    return "🤖✅ Tests Passing`n``````text`n$($testSummary.Trim())`n``````"
}

function Invoke-Develop {
    param([int]$Number, [string]$Branch, [string]$BaseCommit = '', [string[]]$Conflicts = @())
    Write-Log "  Phase 1 — Develop issue #$Number on $Branch" -Color Yellow
    # Everything up to the engine call fails before the agent runs (#565): marked so,
    # for the attempt loop's repeat decision (Get-RepeatDecision).
    try {
        $null = Move-ToLane -IssueNumber $Number -OptionId (Get-LaneOptionId -LaneName 'Implementing') -LaneName 'Implementing'
        Add-Comment -Number $Number -Body "· branch checked out — starting"

        if ((Get-ChildItem .agents/skills -Recurse -Filter *.md -ErrorAction SilentlyContinue).Count -eq 0) {
            Write-Log "⚠️ Skills directory is empty — agent constraints will not be applied." -Color Yellow
        }

        $issue  = Read-Issue -IssueNumber $Number -What 'implement prompt'
        $prompt = Format-DevelopPrompt -Number $Number -Branch $Branch -Title $issue.title -Body $issue.body `
            -SignalComments @(Get-SignalComments -IssueNumber $Number) `
            -OwnerComments (Format-OwnerComments -IssueNumber $Number) `
            -ConflictInstructions (Format-ConflictInstructions -Conflicts $Conflicts -DefaultBranch $KanbanDefaultBranch)

        $sp       = Get-IssueEstimate -IssueNumber $Number
        $devTask  = Get-ImplementTask -Estimate $sp
        $devTurns = Get-ImplementMaxTurns -Estimate $sp
        Write-Log "  Task: $devTask  SP=$sp  max-turns=$devTurns" -Color DarkGray

        # Progress while the run is going: the engine hands each tool call to the callback,
        # which posts the three progress comments once each and keeps the calls for the
        # Procedure line. A hashtable, so the callback's changes outlive its scope.
        $implementProgress = @{
            Explored = $false; Writing = $false; Tested = $false
            Calls    = [System.Collections.Generic.List[object]]::new()
        }
        $onToolCall = {
            param($call)
            $implementProgress.Calls.Add($call)
            $step = Get-ProgressStep -Call $call -Marked $implementProgress
            if ($step) {
                $implementProgress[$step.Name] = $true
                Add-Comment -Number $Number -Body $step.Comment
            }
        }

        # The closing note is a checked answer (#418): the engine checks it against the
        # skill's schema, and a run without one comes back failed. The schema is the copy
        # read when the module was imported, never the branch's (#565): a merge that left
        # conflict markers in it is the agent's to settle.
        $schema = Get-StageSchema -Stage implement -Name Answer
    } catch { Set-BeforeAgent -ErrorRecord $_; throw }

    $run = Invoke-EngineTask -Task $devTask -Prompt $prompt -Label 'Implement' `
        -Tools 'Read', 'Write', 'Edit', 'Bash', 'Glob', 'Grep' -MaxTurns $devTurns -OnToolCall $onToolCall -Schema $schema
    Stop-StageOnUsageLimit -Run $run -Label 'Implement'
    if ($run.Outcome -eq 'max_turns') {
        # Unlike review, a retry goes on from the branch this run left: 'failed', retried.
        Stop-Stage -Outcome failed -Message "Implement used its whole turn budget ($devTurns) before it finished."
    }
    if ($run.Outcome -eq 'no_answer') { throw "$($run.Cause)" }
    if ($run.Outcome -ne 'finished') { throw "The engine failed to implement: $($run.Cause)" }
    $note       = Get-ClosingNote -Answer $run.Answer
    $testedOnce = $implementProgress.Tested
    $toolCalls  = $implementProgress.Calls.ToArray()

    # A merge left in conflict at the start of the attempt (#367) is completed before
    # anything is measured: the merge commit — with the agent's resolution — becomes
    # the attempt's base, so nothing that came in from the default branch is counted
    # as the attempt's change. Markers left behind end here, before the tests.
    $conflicts   = @($Conflicts | Where-Object { $_ })
    $markerFiles = @()
    if ($conflicts.Count -gt 0) {
        $completion  = Complete-BranchUpdate -IssueNumber $Number -Branch $Branch -Conflicts $conflicts
        $markerFiles = @($completion.MarkerFiles | Where-Object { $_ })
        if ($markerFiles.Count -eq 0) { $BaseCommit = "$(git rev-parse HEAD 2>$null)".Trim() }
    }
    if ($markerFiles.Count -gt 0) {
        $proc = Get-ProcedureRecord -ToolCalls $toolCalls
        return @{
            FileSection      = ''
            ChangedFiles     = @()
            RefusedFiles     = @()
            MarkerFiles      = $markerFiles
            Implemented      = $note.Implemented
            LeftUndone       = $note.LeftUndone
            IssuesDiscovered = $note.IssuesDiscovered
            PlacementDeviations = $note.PlacementDeviations
            AlreadyMet       = $note.AlreadyMet
            ChangeType       = $note.ChangeType
            ChangeDescription = $note.ChangeDescription
            FollowUps        = $note.FollowUps
            PhaseOneCommands = @()
            AgentsMdRead     = $proc.agentsMdRead
            ContextMdRead    = $proc.contextMdRead
            SkillRead        = $proc.skillRead
            TestedOnce       = $testedOnce
            TestsPassed      = $false
        }
    }

    # What really changed (git) and what the engine refused (its result event).
    # The conflicted files the agent resolved are the attempt's work too, even though
    # the merge commit already holds them.
    $changedFiles = @(Select-AttemptChangedFiles -ChangedFiles @(Get-AttemptChangedFiles -BaseCommit $BaseCommit) -Conflicts $conflicts)
    $fileSection  = Format-ChangedFiles -ChangedFiles $changedFiles
    $refusedFiles = @($run.RefusedEdits)
    if ($refusedFiles.Count -gt 0) {
        Write-Log "  ⛔ The engine refused edits to: $($refusedFiles -join ', ')" -Color Red
    }

    Write-Log "  Implementation finished for issue #$Number." -Color Green

    # Independent verification — the one full test command, run with no argument in the
    # working tree it verifies: pytest, then Pester only when the command's own rule says
    # so (tests/README.md § When Pester runs — always in the template). Its output is
    # posted as signal so the reviewer can read exact results. The command ends with one
    # summary line per runner, saying whether Pester ran and why. It executes code the agent
    # wrote, so it runs without the withheld secrets.
    Write-Log "  Running the full test command independently..." -Color DarkGray
    $testOutput = Invoke-WithoutWithheldSecrets { pwsh -NoProfile -File .github/orchestrator/test.ps1 2>&1 | Out-String }
    $testExit   = $LASTEXITCODE
    $phaseOneCommands = @([pscustomobject]@{ Name = 'test'; Exit = $testExit })

    Add-Comment -Number $Number -Body (Format-TestResultComment -Output $testOutput -ExitCode $testExit)
    if ($testExit -eq 0) { Write-Log "  Tests passing ✅" -Color Green }

    $proc = Get-ProcedureRecord -ToolCalls $toolCalls

    return @{
        FileSection      = $fileSection
        ChangedFiles     = $changedFiles
        RefusedFiles     = $refusedFiles
        MarkerFiles      = @()
        Implemented      = $note.Implemented
        LeftUndone       = $note.LeftUndone
        IssuesDiscovered = $note.IssuesDiscovered
        PlacementDeviations = $note.PlacementDeviations
        AlreadyMet       = $note.AlreadyMet
        ChangeType       = $note.ChangeType
        ChangeDescription = $note.ChangeDescription
        FollowUps        = $note.FollowUps
        PhaseOneCommands = $phaseOneCommands
        AgentsMdRead     = $proc.agentsMdRead
        ContextMdRead    = $proc.contextMdRead
        SkillRead        = $proc.skillRead
        TestedOnce       = $testedOnce
        TestsPassed      = ($testExit -eq 0)
    }
}

# ── Phase 2: Commit + PR ──────────────────────────────────────────────────────

# Decision: the changed paths in `git status --porcelain` lines — a rename's new side of ' -> '.
function Get-PorcelainPaths {
    param([object[]]$Lines = @())
    return @($Lines |
        Where-Object { $_.Trim() } |
        ForEach-Object {
            $entry = $_.Substring(3).Trim()
            if ($entry -match ' -> ') { ($entry -split ' -> ')[1] } else { $entry }
        } | Where-Object { $_ })
}

# Decision: the URL of the PR `gh pr create` opened — its last line that is a URL, else its
# whole output.
function Get-CreatedPRUrl {
    param([string]$Output)
    $prUrl = @($Output -split '\r?\n' | Where-Object { $_ -match '^\s*https?://' } | Select-Object -Last 1)[0]
    if ($prUrl) { return $prUrl.Trim() }
    return $Output.Trim()
}

# Decision: the '· PR opened' comment, with the warning that nothing stops a merge when the
# repository opened it not as a draft (-NotDraft).
function Format-PROpenedComment {
    param([string]$PrUrl, [bool]$NotDraft)
    $opened = "· PR opened — $PrUrl"
    if ($NotDraft) {
        $opened += "`n`nThis pull request is not a draft — the repository does not support drafts — so nothing " +
                   "stops a merge before the workflow releases it. Merge it only once the workflow holds it for you."
    }
    return $opened
}

# Decision: the round has a change of its own to commit — `git diff --cached --name-only`
# printed anything.
function Test-StagedChange {
    param($Staged)
    return [bool]$Staged
}

# Decision: how a round with nothing staged ends, from the branch's commit count ahead of the
# default branch — 'not-pushed' when nothing is ahead and no PR is wanted (-NoPR), 'nothing-ahead'
# when nothing is ahead (GitHub refuses a PR with no commits between branches), else 'push-prior':
# the commits the agent made during the run are pushed and go on to the PR.
function Get-UnstagedRoundEnd {
    param([int]$AheadCount, [bool]$NoPR)
    if ($AheadCount -eq 0 -and $NoPR) { return 'not-pushed' }
    if ($AheadCount -eq 0) { return 'nothing-ahead' }
    return 'push-prior'
}

# Decision: what happens to the branch's PR — 'edit' rewrites the description of the one
# `gh pr list` found, 'create' opens one.
function Get-PRAction {
    param($Existing)
    if ($Existing.Count -gt 0) { return 'edit' }
    return 'create'
}

# The limit of the commit message's one line. It is a new pull request's title too, and a
# squash merge puts it on the default branch with " (#<pr>)" behind it.
$CommitFirstLineLimit = 72
$CommitTrailerPattern = '(?i)^\s*(Co-Authored-By|Signed-off-by)\s*:'

# Decision: the commit message `<Type>(#<Number>): <Description>` — one line within the limit,
# cut at a word, without trailer lines, markdown fences or a final period. A description with
# no text left names the issue.
function Format-CommitMessage {
    param(
        [Parameter(Mandatory)][int]$Number, [Parameter(Mandatory)][string]$Type,
        [AllowEmptyString()][string]$Description
    )
    $prefix = "${Type}(#${Number}): "
    $room   = $CommitFirstLineLimit - $prefix.Length
    $lines  = @($Description -split '\r?\n' | Where-Object { $_ -notmatch $CommitTrailerPattern }) -replace '^\s*```[\w+#.-]*\s*$'
    $text   = ($lines -join ' ' -replace '```' -replace '\s+', ' ').Trim().TrimEnd('.', ' ')
    if ($text.Length -gt $room) {
        $last = $text.LastIndexOf(' ', $room)
        $text = $text.Substring(0, ($last -gt 0 ? $last : $room)).TrimEnd('.', ' ')
    }
    if (-not $text) { $text = "implement issue #$Number" }
    return "$prefix$text"
}

function Invoke-CommitAndPR {
    # -NoPR commits and pushes only (#346): a round the engine's refusal ended keeps
    # the rest of its work on the branch for the owner, without a PR or a review.
    # -ChangeType and -ChangeDescription come from the round's checked answer. The save of a
    # build that outlasted its sign-in (#665) has none: `feat` and the issue's title stand in.
    #
    # The PR description is filled from the pull request template (#375) with the
    # round's facts: the closing note's three lists, its placement deviations and every command run — those
    # before this step (-PriorCommands) and this step's own. The template is read and
    # checked before anything is staged, so a broken one stops the round before any
    # commit or push; it is filled after the push, so Validation lists the push too.
    param(
        [int]$Number, [string]$Title, [string]$Branch, [switch]$NoPR,
        [string]$ChangeType = '', [string]$ChangeDescription = '',
        [string[]]$Implemented = @(), [string[]]$LeftUndone = @(), [object[]]$IssuesDiscovered = @(),
        [array]$PlacementDeviations = @(), [array]$PriorCommands = @()
    )
    Write-Log "  Phase 2 — Commit $(if ($NoPR) { '+ push (no PR)' } else { '+ PR' }) for issue #$Number" -Color Yellow

    $prTemplate = $null
    if (-not $NoPR) {
        $prTemplate = Get-PullRequestTemplate
        $null = Format-PullRequestBody -Template $prTemplate -Number $Number
    }

    $commands = [System.Collections.Generic.List[object]]::new()

    # Auto-format before staging so ruff format --check in CI always passes. The agent could
    # have changed the formatter or a commit hook, so both run without the withheld secrets.
    $fmtOut = Invoke-WithoutWithheldSecrets { uv run ruff format . 2>&1 | Out-String }
    $commands.Add([pscustomobject]@{ Name = 'ruff'; Exit = $LASTEXITCODE })
    Write-Log "  ruff format: $($fmtOut.Trim())" -Color DarkGray

    # ── What will wait for the owner ──────────────────────────────────────────────
    # The merge rules decide whether a PR can merge by itself, not whether the agent may
    # write (#285). A change that waits is staged and committed like any other, and
    # ship then holds the PR at human:approval with the diff named, so the owner
    # approves or rejects it. Blocking the commit instead meant the agent could not
    # even produce a diff for the owner to read — and the owner had to write every
    # orchestrator change by hand.

    # Enumerate all changed paths before any git add.
    $changedPaths = @(Get-PorcelainPaths -Lines @(git status --porcelain 2>&1))

    # Only the early warning: ship classifies the PR's own diff again, by the same rule. The
    # merge mode and the code owners come from the fetched default branch with local git, so a
    # sign-in GitHub refuses cannot stop the commit.
    $codeOwners = git show "origin/${KanbanDefaultBranch}:.github/CODEOWNERS" 2>$null | Out-String
    $settings   = git show "origin/${KanbanDefaultBranch}:$MergeModeFile" 2>$null | Out-String
    $global:LASTEXITCODE = 0
    $mode    = Get-MergeMode -Raw (Get-MergeModeSetting -Text $settings)
    $waiting = @(Get-PathHold -Paths $changedPaths -Mode $mode.Mode -CodeOwners $codeOwners | Where-Object { $_.Waits })
    if ($waiting.Count -gt 0) {
        Write-Log "  $($waiting.Count) changed path(s) wait for the owner — the PR will be held for approval." -Color Yellow
        foreach ($p in $waiting) { Write-Log "    held: $($p.Path) ($($p.Reasons -join ', '))" -Color DarkGray }
    }

    # ISSUES.md is retired (intake is the one way in; an older project may still hold
    # one) and never a stand-in for follow-ups (#536): the run's change to it is reverted before anything is staged — restored
    # from HEAD, or removed when the run created it — and named in one 🤖 signal.
    $backlogPaths = @($changedPaths | Where-Object { (Get-PathClass -Path $_).Backlog })
    foreach ($p in $backlogPaths) {
        git cat-file -e "HEAD:$p" 2>$null
        if ($LASTEXITCODE -eq 0) { git checkout HEAD -- $p 2>&1 | Out-Null }
        else { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
        Write-Log "  ISSUES.md change reverted: $p" -Color Yellow
    }
    $global:LASTEXITCODE = 0
    if ($backlogPaths.Count -gt 0) {
        $changedPaths = @($changedPaths | Where-Object { $backlogPaths -notcontains $_ })
        Add-Comment -Number $Number -Body ("🤖 ISSUES.md change reverted`n`n" +
            "The implement run changed ``ISSUES.md``, which an agent never edits, so the change was reverted before the commit. " +
            "A follow-up issue goes in the closing note's ``follow_ups``; the orchestrator opens it after the pull request merges.")
    }

    # Stage every changed path. The secrets denylist below is the one absolute bar.
    foreach ($p in $changedPaths) {
        git add -- $p 2>&1 | Out-Null
    }

    # Guard: inspect staged additions/modifications (deletions excluded) against the secrets
    # denylist (Get-PathClass); unstage any match and report each dropped path in a 🤖 signal comment.
    $unstagedPaths = @()
    $stagedAddMod  = @((git diff --staged --name-only --diff-filter=d -z 2>&1) -split [char]0 | Where-Object { $_ })
    foreach ($file in $stagedAddMod) {
        if ((Get-PathClass -Path $file).Denied) {
            git reset HEAD -- $file 2>&1 | Out-Null
            Write-Log "  WARNING: sensitive file unstaged from index: $file" -Color Red
            $unstagedPaths += $file
        }
    }
    if ($unstagedPaths.Count -gt 0) {
        $lines = $unstagedPaths | ForEach-Object { "Unstaged by the secrets denylist: $_" }
        Add-Comment -Number $Number -Body ("🤖 Secrets Denylist`n`n" + ($lines -join "`n"))
    }

    # One line for the commit and for a new pull request's title (#417).
    $message = if ($ChangeType -and $ChangeDescription) { Format-CommitMessage -Number $Number -Type $ChangeType -Description $ChangeDescription }
               else { Format-CommitMessage -Number $Number -Type 'feat' -Description $Title }
    if (Test-StagedChange -Staged (git diff --cached --name-only 2>&1)) {
        $msgFile = New-TemporaryFile
        try {
            $message | Out-File $msgFile.FullName -Encoding utf8
            $commitOut = Invoke-WithoutWithheldSecrets { git commit -F $msgFile.FullName 2>&1 | Out-String }
            $commands.Add([pscustomobject]@{ Name = 'git commit'; Exit = $LASTEXITCODE })
            if ($LASTEXITCODE -ne 0) { throw "git commit failed for issue #${Number}:`n$commitOut" }
        } finally {
            Remove-Item $msgFile.FullName -ErrorAction SilentlyContinue
        }
    } else {
        # No new changes this run. Determine whether the branch as a whole has any
        # commits vs the default branch — if not, there is nothing to push or PR
        # (GitHub refuses a PR with "no commits between branches"). An empty branch
        # only shows that nothing changed, not that the issue is done (#516): the
        # caller decides from the closing note, so nothing is posted here.
        $defaultBranch = $KanbanDefaultBranch
        git fetch --quiet origin $defaultBranch 2>$null
        $aheadCount = [int]((git rev-list --count "origin/${defaultBranch}..HEAD" 2>$null) | Out-String).Trim()

        # -NoPR: commits the agent made during the run still need the push below (#346).
        $unstagedEnd = Get-UnstagedRoundEnd -AheadCount $aheadCount -NoPR $NoPR.IsPresent
        if ($unstagedEnd -eq 'not-pushed') { return @{ PrUrl = $null; Commands = $commands.ToArray(); Pushed = $false } }
        if ($unstagedEnd -eq 'nothing-ahead') {
            Write-Log "  Branch has no commits ahead of $defaultBranch — nothing to push or PR." -Color DarkGray
            return @{ PrUrl = $null; Commands = $commands.ToArray(); NothingAhead = $true }
        }

        Write-Log "  ✅ No new changes this run — prior commits on branch. Proceeding to PR." -Color Green
    }

    # Capture stderr so any push rejection (workflow scope, branch protection,
    # secret scanning) surfaces in the thrown message. Previously `2>$null`
    # turned every push failure into a useless generic "git push failed" —
    # observed when issue #42 modified .github/workflows/ci.yml and the PAT
    # lacked the `workflow` scope; the real GitHub error never made it to logs.
    #
    # Always a plain push (#367). The branch is never rewritten: the default branch is
    # merged in (Update-Branch), not rebased onto, and a resumed branch is checked out
    # from origin (New-FeatureBranch, #154), so HEAD always descends from the pushed tip
    # and the push fast-forwards. A rejection means someone else pushed — surface it.
    #
    # Never push for an issue that shipped while the agent ran (#377): GitHub deleted
    # the branch at the merge, and the push would re-create it.
    Assert-NotShipped -IssueNumber $Number
    $pushOut = git push --quiet origin "HEAD:refs/heads/$Branch" 2>&1 | Out-String
    $commands.Add([pscustomobject]@{ Name = 'git push'; Exit = $LASTEXITCODE })
    if ($LASTEXITCODE -ne 0) {
        throw "git push failed for branch ${Branch}:`n$($pushOut.Trim())"
    }
    if ($NoPR) {
        Write-Log "  Pushed to $Branch — no PR opened." -Color DarkGray
        return @{ PrUrl = $null; Commands = $commands.ToArray(); Pushed = $true }
    }

    # A merged PR is not open, so the lookup would find none and a second PR would be
    # opened for a shipped issue (#377).
    Assert-NotShipped -IssueNumber $Number
    $body = Format-PullRequestBody -Template $prTemplate -Number $Number `
        -Implemented $Implemented -LeftUndone $LeftUndone -IssuesDiscovered $IssuesDiscovered `
        -PlacementDeviations $PlacementDeviations -Commands (@($PriorCommands) + $commands.ToArray())
    $existing = gh pr list --head $Branch --json url --limit 1 | ConvertFrom-Json
    $notDraft = $false
    $tmp = New-TemporaryFile
    try {
        $body | Out-File $tmp.FullName -Encoding utf8
        if ((Get-PRAction -Existing $existing) -eq 'edit') {
            # A later round rewrites the description from its own facts (#375) and
            # leaves the title as it is (#417).
            $prUrl = $existing[0].url
            $editOut = gh pr edit $prUrl --body-file $tmp.FullName 2>&1 | Out-String
            if ($LASTEXITCODE -ne 0) { throw "Updating the description of $prUrl failed for issue #${Number}:`n$($editOut.Trim())" }
            Write-Log "  PR already exists, description rewritten: $prUrl" -Color DarkGray
        } else {
            # Opened as a draft (#377): GitHub refuses to merge a draft, so nobody merges
            # the PR before the workflow releases it (ship marks it ready). A repository
            # without drafts refuses --draft; only then is it opened ready.
            Assert-NotShipped -IssueNumber $Number
            $createArgs = @('pr', 'create', '--title', $message, '--body-file', $tmp.FullName, '--head', $Branch)
            $createOut  = gh @createArgs --draft 2>&1 | Out-String
            if ($LASTEXITCODE -ne 0 -and (Test-DraftUnsupported -Output $createOut)) {
                Write-Log "  ⚠️ This repository does not support draft pull requests — opening the PR ready for review." -Color Yellow
                $notDraft  = $true
                $createOut = gh @createArgs 2>&1 | Out-String
            }
            if ($LASTEXITCODE -ne 0) { throw "PR creation failed for issue #${Number}:`n$($createOut.Trim())" }
            $prUrl = Get-CreatedPRUrl -Output $createOut
            Write-Log "  PR created: $prUrl" -Color Green
        }
    } finally {
        Remove-Item $tmp.FullName -ErrorAction SilentlyContinue
    }

    Add-Comment -Number $Number -Body (Format-PROpenedComment -PrUrl $prUrl -NotDraft $notDraft)
    return @{ PrUrl = $prUrl; Commands = $commands.ToArray() }
}

# ── The work of a build that outlasted its sign-in (#665) ─────────────────────
# A build step that ran past its token's hour fails on its next GitHub call, before its
# work is pushed. The run's return to the default branch (Invoke-ReturnToDefaultBranch)
# stashed the work it left and kept the feature branch with its local commits. The drain
# (Complete-ImplementRun) reads that work from git alone and saves it with its new token.

# Decision: the ref (stash@{n}) of issue -IssueNumber's branch-switch stash among
# `git stash list --format=%gd%x09%s` lines, the newest first — '' when there is none. A
# stash's subject is "On <branch>: <message>"; the message is Format-BranchSwitchStashMessage's.
function Select-BranchSwitchStash {
    param([object[]]$Lines = @(), [Parameter(Mandatory)][int]$IssueNumber)
    $message = Format-BranchSwitchStashMessage -IssueNumber $IssueNumber
    foreach ($line in @($Lines | Where-Object { $_ })) {
        $ref, $subject = "$line" -split "`t", 2
        if ("$subject".EndsWith(": $message") -or "$subject" -eq $message) { return $ref.Trim() }
    }
    return ''
}

# Decision: issue -IssueNumber's feature branch among local branch names -Branches
# (Get-BranchIssue, the one branch rule), '' when the clone has none.
function Select-IssueBranch {
    param([object[]]$Branches = @(), [Parameter(Mandatory)][int]$IssueNumber)
    $found = @($Branches | ForEach-Object { "$_".Trim() } | Where-Object { (Get-BranchIssue -Branch $_) -eq $IssueNumber }) | Select-Object -First 1
    return "$found"
}

# Decision: there is work no push saved — a branch-switch -Stash, or local commits
# -Ahead of what origin holds.
function Test-UnsavedWork {
    param([string]$Stash = '', [int]$Ahead = 0)
    return [bool]($Stash -or $Ahead -gt 0)
}

# The work a run left unpushed for issue -IssueNumber, from local git state alone — no
# network call, so it answers while git's stored credential is the expired one: { Branch;
# Stash; Ahead; Unsaved }. Ahead counts the local branch's commits past origin's copy of
# it, as the clone last saw it, or past the default branch when origin never held it.
function Get-UnsavedWork {
    param([Parameter(Mandatory)][int]$IssueNumber)
    $branch = Select-IssueBranch -IssueNumber $IssueNumber -Branches @(git for-each-ref --format='%(refname:short)' refs/heads/feature/ 2>$null)
    $stash  = Select-BranchSwitchStash -IssueNumber $IssueNumber -Lines @(git stash list --format='%gd%x09%s' 2>$null)
    $ahead  = 0
    if ($branch) {
        git rev-parse --verify --quiet "refs/remotes/origin/$branch" 2>$null | Out-Null
        $base  = if ($LASTEXITCODE -eq 0) { "origin/$branch" } else { "origin/$KanbanDefaultBranch" }
        $ahead = [int]("$(git rev-list --count "$base..refs/heads/$branch" 2>$null)".Trim() -replace '^$', '0')
    }
    $global:LASTEXITCODE = 0
    return [pscustomobject]@{ Branch = $branch; Stash = $stash; Ahead = $ahead; Unsaved = (Test-UnsavedWork -Stash $stash -Ahead $ahead) }
}

# Saves the work of issue -IssueNumber's build that outlasted its sign-in: checks out the
# issue's local feature branch with plain git (New-FeatureBranch would stash the work
# away again), restores the branch-switch stash, then commits and pushes through
# Invoke-CommitAndPR -NoPR — the formatter, the ISSUES.md revert, the
# secrets denylist and the shipped guard all apply, no pull request is opened and no model
# starts. git pushes with -Token, the second sign-in, over the credential actions/checkout
# stored. Returns { Pushed; Branch; Commit }. A step that fails throws, naming it, with
# git's output verbatim.
function Save-OutlastedRound {
    param([Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][string]$Token)

    $work = Get-UnsavedWork -IssueNumber $IssueNumber
    if (-not $work.Branch) { throw "No local feature branch of issue #$IssueNumber holds the build's work." }
    $title = (Read-Issue -IssueNumber $IssueNumber -What 'the save of its build').title

    $credential = Set-GitCredential -Token $Token
    try {
        $out = git checkout --quiet $work.Branch 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { throw "git checkout of $($work.Branch) failed:`n$($out.Trim())" }
        if ($work.Stash) {
            $out = git stash pop --quiet $work.Stash 2>&1 | Out-String
            if ($LASTEXITCODE -ne 0) { throw "git stash pop of $($work.Stash) on $($work.Branch) failed:`n$($out.Trim())" }
        }
        Write-Log "  Saving the work of #$IssueNumber's build on $($work.Branch) (stash: $(if ($work.Stash) { $work.Stash } else { 'none' }); $($work.Ahead) local commit(s))." -Color Yellow
        $result = Invoke-CommitAndPR -Number $IssueNumber -Title $title -Branch $work.Branch -NoPR
        $commit = "$(git rev-parse --short HEAD 2>$null)".Trim()
        return [pscustomobject]@{ Pushed = [bool]$result.Pushed; Branch = $work.Branch; Commit = $commit }
    } finally {
        Restore-GitCredential -Saved $credential
    }
}

# ── Orchestrator entry point ──────────────────────────────────────────────────

# Decision: the open PRs in `gh pr list --json` output — none when the output is not a JSON list.
function ConvertFrom-PRList {
    param([string]$Raw)
    if ($Raw.StartsWith('[')) { return @($Raw | ConvertFrom-Json) }
    return @()
}

# Decision: the branch's open PR goes back to draft — it is listed and marked ready for review.
function Test-PRToDraft {
    param([object[]]$OpenPR = @())
    return [bool]($OpenPR.Count -gt 0 -and $OpenPR[0].PSObject.Properties['isDraft'] -and -not $OpenPR[0].isDraft)
}

# Decision: how the round starts — 'conflicts' when merging the default branch conflicted (the
# agent runs even when a PR exists and the run is not forced: review must never start on a
# half-merged tree), 'skip' when a PR exists and the run is not forced, else 'build'.
function Get-RoundStart {
    param([string[]]$Conflicts = @(), [object[]]$OpenPR = @(), [bool]$Force)
    if (@($Conflicts | Where-Object { $_ }).Count -gt 0) { return 'conflicts' }
    if (-not $Force -and $OpenPR.Count -gt 0) { return 'skip' }
    return 'build'
}

# Decision: the number of this attempt — one past the carrier's attempt_count, else 1. In the
# review's extra round it is the count to keep (-KeptCount, Get-ExtraRoundAttemptCount; at
# least 1): the build before it already used that number.
function Get-NextAttempt {
    param($State, $KeptCount = $null)
    if ($null -ne $KeptCount) { return [Math]::Max(1, [int]$KeptCount) }
    if ($State -and $State.PSObject.Properties['attempt_count']) { return [int]$State.attempt_count + 1 }
    return 1
}

# Decision: how the round ends — { Name; Items }. From the Develop result alone: 'markers-left'
# (Items: the files still holding conflict markers), 'refused' (Items: the files the engine
# refused to edit) or 'tests-failed', else 'done' — the round goes on to the commit. With the
# commit's result (-CommitResult) too, a branch with nothing ahead of the default branch is
# 'already-implemented' when the closing note states existing code meets every criterion and
# left nothing undone, else 'nothing-built' (Items: what it left undone).
function Get-RoundEnding {
    param([hashtable]$DevResult, [hashtable]$CommitResult)
    $ending = { param($Name, $Items = @()) [pscustomobject]@{ Name = $Name; Items = [string[]]@($Items) } }
    $markerFiles = @($DevResult.MarkerFiles | Where-Object { $_ })
    if ($markerFiles.Count -gt 0) { return & $ending 'markers-left' $markerFiles }
    $refused = @($DevResult.RefusedFiles | Where-Object { $_ })
    if ($refused.Count -gt 0) { return & $ending 'refused' $refused }
    if (-not $DevResult.TestsPassed) { return & $ending 'tests-failed' }
    if ($CommitResult -and $CommitResult.NothingAhead) {
        $leftUndone = @($DevResult.LeftUndone | Where-Object { $_ })
        if ($DevResult.AlreadyMet -eq $true -and $leftUndone.Count -eq 0) { return & $ending 'already-implemented' }
        return & $ending 'nothing-built' $leftUndone
    }
    return & $ending 'done'
}

# Decision: the issue's feature branch is still needed — the checked-out branch is not it.
function Test-NeedsFeatureBranch {
    param($Current, $Expected)
    return [bool]($Current -ne $Expected)
}

# Decision: the branch can take the default branch — `git status --porcelain` printed nothing,
# so git merge will not refuse over local changes.
function Test-CanUpdateBranch {
    param($Porcelain)
    return -not $Porcelain
}

function Invoke-Implement {
    param([int]$IssueNumber = 0, [switch]$Force)

    if ($IssueNumber -eq 0) { $IssueNumber = Get-CurrentIssueNumber }
    if ($IssueNumber -eq 0) {
        throw "No issue found — Invoke-Implement must be called with an explicit IssueNumber."
    }
    # Branch setup fails before the agent runs (#565): every failure up to the engine
    # call is marked so (Set-BeforeAgent), for the attempt loop's repeat decision. The
    # shipped stop keeps its own outcome.
    try {
        # Every attempt starts here: an issue that shipped since the last one gets no more work (#377).
        Assert-NotShipped -IssueNumber $IssueNumber

        # Thin readiness re-check — alignment (refine/architect/plan) is a pre-backlog
        # gate; the orchestrator only picks agent:backlog issues, so a fully-aligned
        # state is expected here. Warn (don't re-align) if it is missing, e.g. an issue
        # was dispatched manually or its state block was hand-edited.
        $state = Get-IssueState -IssueNumber $IssueNumber
        if (-not (Test-Readiness -State $state)) {
            Write-Log "  ⚠️ Issue #$IssueNumber reached Implementing without full alignment (refined+architected+planned). Proceeding; run 'pwsh -NoProfile -File .github/orchestrator/orchestrator.ps1 refine' next time to align before backlog." -Color Yellow
        }

        # Over REST (Read-Issue): a failed read throws read_failed, never a nameless branch feature/<n>- (#645).
        $meta           = Read-Issue -IssueNumber $IssueNumber -What 'branch name'
        $expectedBranch = Get-BranchName -Number $IssueNumber -Title $meta.title
        $branch         = git rev-parse --abbrev-ref HEAD

        if (Test-NeedsFeatureBranch -Current $branch -Expected $expectedBranch) {
            Write-Log "  Creating feature branch for issue #$IssueNumber..." -Color DarkGray
            Add-Comment -Number $IssueNumber -Body "· picked up — branch ``$expectedBranch``"
            $branch = New-FeatureBranch -Number $IssueNumber -Title $meta.title
        }

        # Take the PR back before anything changes it (#377): a PR marked ready is the one
        # to merge, and this round is about to change it. Ship marks it ready again when it
        # holds the PR for the owner or merges it. Every entry, so a PR opened ready before
        # drafts existed, or a held PR under revision, is covered too.
        $prRaw  = "$(gh pr list --head $branch --json number,url,isDraft --limit 1 2>$null)".Trim()
        $openPR = @(ConvertFrom-PRList -Raw $prRaw)
        if (Test-PRToDraft -OpenPR $openPR) {
            Write-Log "  PR #$($openPR[0].number) is ready for review — back to draft while the workflow works on it." -Color DarkGray
            $null = Set-PRReady -PRNumber $openPR[0].number -Undo
        }

        # Bring the branch up to date with the default branch BEFORE writing code, not
        # only at merge time. Invoke-Ship merges too (Ship.ps1), but by then the agent has
        # finished — PR #175 sat seven weeks and acquired a pyproject.toml conflict that
        # had to be resolved by hand. Merging here means drift surfaces while the agent is
        # still in the loop, and the implementation is written against current main.
        #
        # The default branch is merged in (Update-Branch, #367), never rebased onto: a
        # conflict is left in place and becomes the agent's first task, instead of ending
        # the round before the agent runs. A freshly-created branch already contains
        # origin/<default>, so the update is a no-op; only resumed branches do real work.
        #
        # The dirty-tree check matters for local runs: when the caller is ALREADY on the
        # feature branch, New-FeatureBranch (and its auto-stash) never ran, and git merge
        # refuses to start over local changes. Skipping is safe — Invoke-Ship still brings
        # the branch up to date before merging, so this is an earlier opportunity.
        $conflicts = @()
        if (Test-RemoteBranch -Branch $branch) {
            $dirtyTree = git status --porcelain 2>$null
            if (Test-CanUpdateBranch -Porcelain $dirtyTree) {
                $update    = Update-Branch -IssueNumber $IssueNumber -Branch $branch
                $conflicts = @($update.Conflicts | Where-Object { $_ })
            } else {
                Write-Log "  Working tree has uncommitted changes — skipping the update from $KanbanDefaultBranch (ship will still merge it)." -Color Yellow
            }
        }

        $start = Get-RoundStart -Conflicts $conflicts -OpenPR $openPR -Force $Force.IsPresent
        if ($start -eq 'conflicts') {
            $list = ($conflicts | ForEach-Object { "- ``$_``" }) -join "`n"
            Add-Comment -Number $IssueNumber -Body ("🤖⚠️ Merge conflict with $KanbanDefaultBranch — the agent resolves it first`n`n" +
                "Merging ``$KanbanDefaultBranch`` into ``$branch`` conflicts in:`n`n$list")
        } elseif ($start -eq 'skip') {
            Write-Log "  PR #$($openPR[0].number) already exists — skipping implement." -Color DarkGray
            return [pscustomobject]@{ Outcome = 'done'; PrUrl = $openPR[0].url }
        }
    } catch { Set-BeforeAgent -ErrorRecord $_; throw }

    Write-Log "▶ Implement — issue #$IssueNumber on $branch" -Color Cyan

    $headBefore  = git rev-parse HEAD 2>$null
    $devResult   = $null
    try {
        $devResult = Invoke-Develop -Number $IssueNumber -Branch $branch -BaseCommit $headBefore -Conflicts $conflicts

        $carrier    = Get-IssueState -IssueNumber $IssueNumber
        $keptCount  = Get-ExtraRoundAttemptCount -State $carrier
        $runAttempt = Get-NextAttempt -State $carrier -KeptCount $keptCount
        $maxR       = $OrchestratorConfig.MaxRetries

        $ending = Get-RoundEnding -DevResult $devResult
        if ($ending.Name -eq 'markers-left') {
            $markerFiles = $ending.Items
            # Conflict markers left after the agent's turn (#367). The same merge retried
            # unchanged would end the same way, so the round ends here, like a refused
            # edit. The merge is aborted and nothing is pushed: a commit with markers
            # would put broken files in the PR and break CI.
            git merge --abort 2>&1 | Out-Null
            $record = New-ImplementationRecord -DevResult $devResult -Commands @()
            Add-Comment -Number $IssueNumber -Body $record.Body

            $reason = "Conflict markers left in: $($markerFiles -join ', ')"
            Add-ImplementAttempt -IssueNumber $IssueNumber -Stage 'implement' -Reason $reason `
                -Attempt $runAttempt -Max $maxR `
                -Implemented $devResult.Implemented -LeftUndone $devResult.LeftUndone `
                -IssuesDiscovered $devResult.IssuesDiscovered -FollowUps $devResult.FollowUps -Commands $record.Commands -Procedure $record.Procedure

            Stop-Stage -Outcome blocked -AttemptRecorded -Message $reason `
                -OwnerMessage (Format-MarkersLeftComment -MarkerFiles $markerFiles -Branch $branch -DefaultBranch $KanbanDefaultBranch)
        }

        if ($ending.Name -eq 'refused') {
            $refused = $ending.Items
            # The engine refused an edit to a path it protects (#346). The refusal is a
            # property of the path, not of the attempt, so the round ends here, before
            # the tests-failed retry and without a review. The rest of the work is
            # pushed to the branch (no PR) so the owner can add the protected change.
            $pushNote = ''
            $commitCmds = @()
            try {
                $commitResult = Invoke-CommitAndPR -Number $IssueNumber -Title $meta.title -Branch $branch -NoPR `
                    -ChangeType $devResult.ChangeType -ChangeDescription $devResult.ChangeDescription
                $commitCmds   = @($commitResult.Commands)
                if (-not $commitResult.Pushed) { $pushNote = "The attempt changed nothing else, so nothing was pushed." }
            } catch {
                if ((Get-StageOutcome -ErrorRecord $_).Outcome -eq 'shipped') { throw }
                Write-Log "  ⚠️ Could not push the attempt's other work: $_" -Color Yellow
                $pushNote = "⚠️ The attempt's other work could not be pushed to the branch:`n``````text`n$("$_".Trim())`n``````"
            }

            $record = New-ImplementationRecord -DevResult $devResult -Commands (@($devResult.PhaseOneCommands) + $commitCmds)
            Add-Comment -Number $IssueNumber -Body $record.Body

            $reason = "Engine refused edits to protected path(s): $($refused -join ', ')"
            Add-ImplementAttempt -IssueNumber $IssueNumber -Stage 'implement' -Reason $reason `
                -Attempt $runAttempt -Max $maxR `
                -Implemented $devResult.Implemented -LeftUndone $devResult.LeftUndone `
                -IssuesDiscovered $devResult.IssuesDiscovered -FollowUps $devResult.FollowUps -Commands $record.Commands -Procedure $record.Procedure

            Stop-Stage -Outcome blocked -AttemptRecorded -Message $reason `
                -OwnerMessage (Format-RefusalComment -RefusedFiles $refused -Branch $branch -PushNote $pushNote -Repo $KanbanRepo -DefaultBranch $KanbanDefaultBranch)
        }

        if ($ending.Name -eq 'tests-failed') {
            # Post a partial Implementation comment, then end on 'failed' for a retry.
            $record = New-ImplementationRecord -DevResult $devResult -Commands @($devResult.PhaseOneCommands)
            Add-Comment -Number $IssueNumber -Body $record.Body
            Add-ImplementAttempt -IssueNumber $IssueNumber -Stage 'implement' -Reason 'Tests failed' `
                -Attempt $runAttempt -Max $maxR `
                -Implemented $devResult.Implemented -LeftUndone $devResult.LeftUndone `
                -IssuesDiscovered $devResult.IssuesDiscovered -FollowUps $devResult.FollowUps -Commands $record.Commands -Procedure $record.Procedure

            Stop-Stage -Outcome failed -AttemptRecorded -Message "Test suite failed after implementation for issue #$IssueNumber"
        }

        $commitResult = Invoke-CommitAndPR -Number $IssueNumber -Title $meta.title -Branch $branch `
            -ChangeType $devResult.ChangeType -ChangeDescription $devResult.ChangeDescription `
            -Implemented $devResult.Implemented -LeftUndone $devResult.LeftUndone `
            -IssuesDiscovered $devResult.IssuesDiscovered -PlacementDeviations @($devResult.PlacementDeviations) `
            -PriorCommands @($devResult.PhaseOneCommands)
        $prUrl        = $commitResult.PrUrl

        # The unified 🤖 Implementation comment with five dense lines.
        $record = New-ImplementationRecord -DevResult $devResult -Commands (@($devResult.PhaseOneCommands) + @($commitResult.Commands))
        Add-Comment -Number $IssueNumber -Body $record.Body

        $ending = Get-RoundEnding -DevResult $devResult -CommitResult $commitResult
        if ($ending.Name -eq 'already-implemented') {
            # The branch has no commits ahead of the default branch (#516). That only
            # shows nothing changed; the closing note's fields say why. Closed as done
            # only when the agent states existing code meets every criterion and left
            # nothing undone — otherwise held at once, as a retry of the same input
            # would end the same way.
            Add-ImplementAttempt -IssueNumber $IssueNumber -Stage 'implement' -Reason '' `
                -Attempt $runAttempt -Max $maxR `
                -Implemented $devResult.Implemented -LeftUndone $devResult.LeftUndone `
                -IssuesDiscovered $devResult.IssuesDiscovered -FollowUps $devResult.FollowUps -Commands $record.Commands -Procedure $record.Procedure
            Add-Comment -Number $IssueNumber -Body ("🤖✅ Already Implemented`n`nThe implementing agent states that existing code " +
                "already meets every acceptance criterion — branch ``$branch`` has no commits ahead of " +
                "``$KanbanDefaultBranch`` and the tests pass. Closing without raising a PR.")
            Write-Log "✅ Implement complete — issue already satisfied; no PR needed." -Color Green
            return [pscustomobject]@{ Outcome = 'no_change'; PrUrl = $null }
        }

        if ($ending.Name -eq 'nothing-built') {
            $reason = 'Nothing was built'
            Add-ImplementAttempt -IssueNumber $IssueNumber -Stage 'implement' -Reason $reason `
                -Attempt $runAttempt -Max $maxR `
                -Implemented $devResult.Implemented -LeftUndone $devResult.LeftUndone `
                -IssuesDiscovered $devResult.IssuesDiscovered -FollowUps $devResult.FollowUps -Commands $record.Commands -Procedure $record.Procedure
            Stop-Stage -Outcome blocked -AttemptRecorded -Message "Nothing was built for issue #$IssueNumber — the issue stays open." `
                -OwnerMessage (Format-NothingBuiltComment -LeftUndone $ending.Items)
        }

        Add-ImplementAttempt -IssueNumber $IssueNumber -Stage 'implement' -Reason '' `
            -Attempt $runAttempt -KeptCount $keptCount -Max $maxR `
            -Implemented $devResult.Implemented -LeftUndone $devResult.LeftUndone `
            -IssuesDiscovered $devResult.IssuesDiscovered -FollowUps $devResult.FollowUps -Commands $record.Commands -Procedure $record.Procedure

        Write-Log "✅ Implement complete — PR at $prUrl" -Color Green
        return [pscustomobject]@{ Outcome = 'done'; PrUrl = $prUrl }
    } catch {
        # Never leave a merge half done for the next attempt: it would start on a tree
        # with conflict markers and no instructions about them. The next attempt merges
        # again and sees the conflict fresh.
        if (Test-MergeInProgress) { git merge --abort 2>&1 | Out-Null }
        # The 🤖❌ comment is for a failure nobody announced yet. A recorded attempt
        # posted its own record; the shipped stop is the orchestrator's to announce (#377),
        # once; a spent allowance shows only as the orchestrator's 🤖⏳ Paused; and a
        # GitHub read that still failed after its retries (read_failed, #635) posts
        # nothing — the run ends red and the next event re-enters the issue.
        $ended = Get-StageOutcome -ErrorRecord $_
        if (-not $ended.AttemptRecorded -and $ended.Follows -notin 'stop', 'pause', 'rethrow') {
            $errBlock = Format-ErrorBlock -Raw "$_"
            Add-Comment -Number $IssueNumber -Body "🤖❌ Implement Failed`n`n$errBlock"
        }
        throw
    }
}
