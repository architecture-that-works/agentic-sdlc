#Requires -Version 7.0
<#
.SYNOPSIS
    Implementing lane -- Develop -> PR.
#>

$ErrorActionPreference = 'Stop'
# No top-level param(): dot-sourcing would run it in the caller's scope.

# ── The note of a build waiting on open blockers ──────────────────────────────
$KanbanBlockedNoteLead = '🤖⏸ Build waits on open blockers'

function Format-BlockedNote {
    param([object[]]$Blockers)
    $lines = @($Blockers | ForEach-Object { "- #$($_.Number) — $($_.Title)" })
    return (@($KanbanBlockedNoteLead, '') + $lines + @('', 'The build starts on its own when the last one closes.')) -join "`n"
}

function Test-BlockedNoteDue {
    param([object[]]$SignalComments = @(), [object[]]$Blockers = @())
    $notes = @($SignalComments | Where-Object { "$_".StartsWith($KanbanBlockedNoteLead) })
    if ($notes.Count -eq 0) { return $true }
    $named = @([regex]::Matches("$($notes[-1])", '(?m)^- #(\d+)\b') | ForEach-Object { [int]$_.Groups[1].Value } | Sort-Object -Unique)
    $open  = @($Blockers | ForEach-Object { [int]$_.Number } | Sort-Object -Unique)
    return (($named -join ',') -ne ($open -join ','))
}

# ── The record of what changed ────────────────────────────────────────────────
function ConvertFrom-AttemptDiff {
    param([string]$NameStatus = '', [string]$Untracked = '')
    $files = [System.Collections.Generic.List[object]]::new()
    $seen  = [System.Collections.Generic.HashSet[string]]::new()

    $tokens = @($NameStatus -split [char]0 | Where-Object { $_ })
    for ($i = 0; $i + 1 -lt $tokens.Count; $i += 2) {
        $change = switch -Regex ($tokens[$i]) {
            '^A'    { 'added' }
            '^D'    { 'deleted' }
            default { 'changed' }   # M and T only: rename detection is off
        }
        $path = $tokens[$i + 1]
        if ($seen.Add($path)) { $files.Add([pscustomobject]@{ path = $path; change = $change }) }
    }

    foreach ($path in @($Untracked -split [char]0 | Where-Object { $_ })) {
        if ($seen.Add($path)) { $files.Add([pscustomobject]@{ path = $path; change = 'added' }) }
    }
    return $files.ToArray()
}

# Read from git, not from the agent's edits: a refused edit changed nothing, and a file a
# shell command deleted never appears as an edit (#346).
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

# A resolved conflict is the attempt's work, though the merge commit already holds it (#367).
function Select-AttemptChangedFiles {
    param([array]$ChangedFiles = @(), [string[]]$Conflicts = @())
    $files  = @($ChangedFiles | Where-Object { $null -ne $_ })
    $listed = @($files | ForEach-Object { $_.path })
    foreach ($f in $Conflicts) {
        if ($listed -notcontains $f) { $files += [pscustomobject]@{ path = $f; change = 'changed' } }
    }
    return $files
}

function Format-ChangedFiles {
    param([array]$ChangedFiles)
    $entries = @($ChangedFiles | Where-Object { $_ })
    if ($entries.Count -eq 0) { return '' }
    $lines = ($entries | ForEach-Object { "- ``$($_.path)`` — $($_.change)" }) -join "`n"
    return "`n`n**Files changed ($($entries.Count)):**`n$lines"
}

# Throws, so nothing is recorded as `none` or as met that the agent did not say (#418).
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

function Format-FollowUpsSection {
    param([object[]]$FollowUps = @())
    $items = @($FollowUps | Where-Object { $_ } | ForEach-Object {
        if ($_.waits_on_owner) { "$($_.title) — waits on the owner" } else { "$($_.title)" }
    })
    return Format-NoteSection -Label 'Follow-ups' -Items $items
}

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

# The review reads these labels.
function Format-NoteSection {
    param([string]$Label, [string[]]$Items)
    $lines = Format-NoteItems -Items $Items
    if (-not $lines) { return "${Label}: none" }
    return "${Label}:`n$lines"
}

function New-ImplementationRecord {
    param([hashtable]$Build, [array]$Commands)
    $note          = $Build.Note
    $done          = $Build.Procedure
    $commandsLine  = (@($Commands | Where-Object { $_ }) | ForEach-Object { "$($_.Name) → $($_.Exit)" }) -join '  '
    $procedureLine = "AGENTS.md $(if ($done.agentsMdRead)  {'✓'} else {'✗'})  " +
                     "CONTEXT.md $(if ($done.contextMdRead) {'✓'} else {'✗'})  " +
                     "skill $(if ($done.skillRead)          {'✓'} else {'✗'})  " +
                     "pytest $(if ($done.pytestRun)         {'✓'} else {'✗'})"
    $body = "🤖 Implementation$(Format-ChangedFiles -ChangedFiles $Build.ChangedFiles)" +
            "`n`n$(Format-NoteSection -Label 'Implemented' -Items $note.Implemented)" +
            "`n$(Format-NoteSection -Label 'Left undone' -Items $note.LeftUndone)" +
            "`n$(Format-NoteSection -Label 'Issues discovered' -Items (Format-DiscoveredItems -Items $note.IssuesDiscovered))" +
            "`n$(Format-FollowUpsSection -FollowUps $note.FollowUps)" +
            "`nCommands: $commandsLine" +
            "`nProcedure: $procedureLine"
    return @{ Body = $body; Commands = $commandsLine; Procedure = $procedureLine }
}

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

function Format-TestResultComment {
    param([string]$Output, $ExitCode)
    if ($ExitCode -ne 0) {
        return "🤖⚠️ Tests Failing`n`n$(Format-ErrorBlock -Raw $Output)"
    }
    # test.ps1 words these lines and prints its outlier reports after them.
    $lines = $Output -split '\r?\n'
    $verdicts = [ordered]@{ pytest = 'passed'; Pester = 'passed|skipped' }
    $testSummary = foreach ($runner in $verdicts.Keys) {
        $line = $lines -cmatch "^$runner  ($($verdicts[$runner]))  " | Select-Object -Last 1
        if ($line) { $line } else { "${runner}: no summary line found in the test output" }
    }
    return "🤖✅ Tests Passing`n``````text`n$($testSummary -join "`n")`n``````"
}

function Invoke-Develop {
    param([int]$Number, [string]$Branch, [string]$BaseCommit = '', [string[]]$Conflicts = @())
    Write-Log "  Phase 1 — Develop issue #$Number on $Branch" -Color Yellow
    # Marked as failed before the agent ran, for the repeat decision (Get-RepeatDecision, #565).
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

        # A hashtable, so the callback's changes outlive its scope.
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

        # The copy read at import, never the branch's: a merge can leave conflict markers in that one (#565).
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
    $note = Get-ClosingNote -Answer $run.Answer

    $conflicts   = @($Conflicts | Where-Object { $_ })
    $markerFiles = @()
    if ($conflicts.Count -gt 0) {
        $completion  = Complete-BranchUpdate -IssueNumber $Number -Branch $Branch -Conflicts $conflicts
        $markerFiles = @($completion.MarkerFiles | Where-Object { $_ })
        # The merge commit becomes the base, so nothing from the default branch counts as the attempt's change (#367).
        if ($markerFiles.Count -eq 0) { $BaseCommit = "$(git rev-parse HEAD 2>$null)".Trim() }
    }

    $build = @{
        Note         = $note
        Procedure    = Get-ProcedureRecord -ToolCalls $implementProgress.Calls.ToArray()
        MarkerFiles  = $markerFiles
        ChangedFiles = @()
        RefusedFiles = @()
        Commands     = @()
        TestsPassed  = $false
    }
    if ($markerFiles.Count -gt 0) { return $build }

    $build.ChangedFiles = @(Select-AttemptChangedFiles -ChangedFiles @(Get-AttemptChangedFiles -BaseCommit $BaseCommit) -Conflicts $conflicts)
    $build.RefusedFiles = @($run.RefusedEdits)
    if ($build.RefusedFiles.Count -gt 0) {
        Write-Log "  ⛔ The engine refused edits to: $($build.RefusedFiles -join ', ')" -Color Red
    }

    Write-Log "  Implementation finished for issue #$Number." -Color Green

    Write-Log "  Running the full test command independently..." -Color DarkGray
    # It executes code the agent wrote, so it runs without the withheld secrets.
    $testOutput = Invoke-WithoutWithheldSecrets { pwsh -NoProfile -File .github/orchestrator/test.ps1 2>&1 | Out-String }
    $testExit   = $LASTEXITCODE
    $build.Commands    = @([pscustomobject]@{ Name = 'test'; Exit = $testExit })
    $build.TestsPassed = ($testExit -eq 0)

    Add-Comment -Number $Number -Body (Format-TestResultComment -Output $testOutput -ExitCode $testExit)
    if ($build.TestsPassed) { Write-Log "  Tests passing ✅" -Color Green }

    return $build
}

# ── Phase 2: Commit + PR ──────────────────────────────────────────────────────

function Get-PorcelainPaths {
    param([object[]]$Lines = @())
    return @($Lines |
        Where-Object { $_.Trim() } |
        ForEach-Object {
            $entry = $_.Substring(3).Trim()
            if ($entry -match ' -> ') { ($entry -split ' -> ')[1] } else { $entry }
        } | Where-Object { $_ })
}

function Get-CreatedPRUrl {
    param([string]$Output)
    $prUrl = @($Output -split '\r?\n' | Where-Object { $_ -match '^\s*https?://' } | Select-Object -Last 1)[0]
    if ($prUrl) { return $prUrl.Trim() }
    return $Output.Trim()
}

function Format-PROpenedComment {
    param([string]$PrUrl, [bool]$NotDraft)
    $opened = "· PR opened — $PrUrl"
    if ($NotDraft) {
        $opened += "`n`nThis pull request is not a draft — the repository does not support drafts — so nothing " +
                   "stops a merge before the workflow releases it. Merge it only once the workflow holds it for you."
    }
    return $opened
}

# 72, because the line is a pull request's title too and the squash merge adds " (#<pr>)" behind it.
$CommitFirstLineLimit = 72
$CommitTrailerPattern = '(?i)^\s*(Co-Authored-By|Signed-off-by)\s*:'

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

function Add-RoundChanges {
    param([int]$Number)
    # CI checks the format. The agent could have changed the formatter, so it runs without the withheld secrets.
    $fmtOut = Invoke-WithoutWithheldSecrets { uv run ruff format . 2>&1 | Out-String }
    $format = [pscustomobject]@{ Name = 'ruff'; Exit = $LASTEXITCODE }
    Write-Log "  ruff format: $($fmtOut.Trim())" -Color DarkGray

    $changedPaths = @(Get-PorcelainPaths -Lines @(git status --porcelain 2>&1))

    # A path that waits is committed all the same, so the owner has a diff to approve (#285). Read
    # with local git: a sign-in GitHub refuses must not stop the commit.
    $codeOwners = git show "origin/${KanbanDefaultBranch}:.github/CODEOWNERS" 2>$null | Out-String
    $settings   = git show "origin/${KanbanDefaultBranch}:$MergeModeFile" 2>$null | Out-String
    $global:LASTEXITCODE = 0
    $mode    = Get-MergeMode -Raw (Get-MergeModeSetting -Text $settings)
    $waiting = @(Get-PathHold -Paths $changedPaths -Mode $mode.Mode -CodeOwners $codeOwners | Where-Object { $_.Waits })
    if ($waiting.Count -gt 0) {
        Write-Log "  $($waiting.Count) changed path(s) wait for the owner — the PR will be held for approval." -Color Yellow
        foreach ($p in $waiting) { Write-Log "    held: $($p.Path) ($($p.Reasons -join ', '))" -Color DarkGray }
    }

    # ISSUES.md is retired and never a stand-in for follow-ups (#536).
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

    foreach ($p in $changedPaths) {
        git add -- $p 2>&1 | Out-Null
    }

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
    return $format
}

function New-RoundCommit {
    param([int]$Number, [string]$Message)
    if (-not (git diff --cached --name-only 2>&1)) { return $null }
    $msgFile = New-TemporaryFile
    try {
        $Message | Out-File $msgFile.FullName -Encoding utf8
        # The agent could have changed a commit hook, so it runs without the withheld secrets.
        $commitOut = Invoke-WithoutWithheldSecrets { git commit -F $msgFile.FullName 2>&1 | Out-String }
        if ($LASTEXITCODE -ne 0) { throw "git commit failed for issue #${Number}:`n$commitOut" }
        return [pscustomobject]@{ Name = 'git commit'; Exit = $LASTEXITCODE }
    } finally {
        Remove-Item $msgFile.FullName -ErrorAction SilentlyContinue
    }
}

function Push-RoundBranch {
    param([int]$Number, [string]$Branch)
    # GitHub deleted a shipped issue's branch at the merge; the push would create it again (#377).
    Assert-NotShipped -IssueNumber $Number
    # A plain push: the branch is never rewritten, so a push that does not fast-forward means someone else pushed (#367).
    $pushOut = git push --quiet origin "HEAD:refs/heads/$Branch" 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "git push failed for branch ${Branch}:`n$($pushOut.Trim())" }
    return [pscustomobject]@{ Name = 'git push'; Exit = $LASTEXITCODE }
}

function Publish-RoundWork {
    param([int]$Number, [string]$Branch, [string]$Message)
    Write-Log "  Phase 2 — Commit + push for issue #$Number" -Color Yellow
    $commands = @(Add-RoundChanges -Number $Number)
    $commit   = New-RoundCommit -Number $Number -Message $Message
    if ($commit) {
        $commands += $commit
    } else {
        # The agent may have committed during the run, and those commits still need the push (#346).
        git fetch --quiet origin $KanbanDefaultBranch 2>$null
        $aheadCount = [int]((git rev-list --count "origin/${KanbanDefaultBranch}..HEAD" 2>$null) | Out-String).Trim()
        if ($aheadCount -eq 0) {
            Write-Log "  Branch has no commits ahead of $KanbanDefaultBranch — nothing to push or PR." -Color DarkGray
            return @{ Commands = $commands; Pushed = $false }
        }
        Write-Log "  ✅ No new changes this run — pushing the prior commits on the branch." -Color Green
    }
    $commands += Push-RoundBranch -Number $Number -Branch $Branch
    return @{ Commands = $commands; Pushed = $true }
}

function Open-RoundPR {
    param([int]$Number, [string]$Branch, [string]$Title, [string]$Template, [hashtable]$Build, [array]$Commands)
    # The lookup finds no merged pull request, so a shipped issue would get a second one (#377).
    Assert-NotShipped -IssueNumber $Number
    $body = Format-PullRequestBody -Template $Template -Number $Number -Note $Build.Note -Commands $Commands
    $existing = gh pr list --head $Branch --json url --limit 1 | ConvertFrom-Json
    $notDraft = $false
    $tmp = New-TemporaryFile
    try {
        $body | Out-File $tmp.FullName -Encoding utf8
        if ($existing.Count -gt 0) {
            $prUrl = $existing[0].url
            $editOut = gh pr edit $prUrl --body-file $tmp.FullName 2>&1 | Out-String
            if ($LASTEXITCODE -ne 0) { throw "Updating the description of $prUrl failed for issue #${Number}:`n$($editOut.Trim())" }
            Write-Log "  PR already exists, description rewritten: $prUrl" -Color DarkGray
        } else {
            # Again, because the issue can ship between the lookup and the create.
            Assert-NotShipped -IssueNumber $Number
            # A draft, because GitHub refuses to merge one before ship releases it (#377).
            $createArgs = @('pr', 'create', '--title', $Title, '--body-file', $tmp.FullName, '--head', $Branch)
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
    return $prUrl
}

# ── The work of a build that outlasted its sign-in (#665) ─────────────────────

# git writes a stash's subject as "On <branch>: <message>".
function Select-BranchSwitchStash {
    param([object[]]$Lines = @(), [Parameter(Mandatory)][int]$IssueNumber)
    $message = Format-BranchSwitchStashMessage -IssueNumber $IssueNumber
    foreach ($line in @($Lines | Where-Object { $_ })) {
        $ref, $subject = "$line" -split "`t", 2
        if ("$subject".EndsWith(": $message") -or "$subject" -eq $message) { return $ref.Trim() }
    }
    return ''
}

function Select-IssueBranch {
    param([object[]]$Branches = @(), [Parameter(Mandatory)][int]$IssueNumber)
    $found = @($Branches | ForEach-Object { "$_".Trim() } | Where-Object { (Get-BranchIssue -Branch $_) -eq $IssueNumber }) | Select-Object -First 1
    return "$found"
}

function Test-UnsavedWork {
    param([string]$Stash = '', [int]$Ahead = 0)
    return [bool]($Stash -or $Ahead -gt 0)
}

# Local git state alone, because git's stored credential is the expired one.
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

function Save-OutlastedRound {
    param([Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][string]$Token)

    $work = Get-UnsavedWork -IssueNumber $IssueNumber
    if (-not $work.Branch) { throw "No local feature branch of issue #$IssueNumber holds the build's work." }
    $title = (Read-Issue -IssueNumber $IssueNumber -What 'the save of its build').title

    # git would push with the expired credential actions/checkout stored.
    $credential = Set-GitCredential -Token $Token
    try {
        # Plain git, because New-FeatureBranch would stash the work away again.
        $out = git checkout --quiet $work.Branch 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { throw "git checkout of $($work.Branch) failed:`n$($out.Trim())" }
        if ($work.Stash) {
            $out = git stash pop --quiet $work.Stash 2>&1 | Out-String
            if ($LASTEXITCODE -ne 0) { throw "git stash pop of $($work.Stash) on $($work.Branch) failed:`n$($out.Trim())" }
        }
        Write-Log "  Saving the work of #$IssueNumber's build on $($work.Branch) (stash: $(if ($work.Stash) { $work.Stash } else { 'none' }); $($work.Ahead) local commit(s))." -Color Yellow
        $result = Publish-RoundWork -Number $IssueNumber -Branch $work.Branch `
            -Message (Format-CommitMessage -Number $IssueNumber -Type 'feat' -Description $title)
        $commit = "$(git rev-parse --short HEAD 2>$null)".Trim()
        return [pscustomobject]@{ Pushed = [bool]$result.Pushed; Branch = $work.Branch; Commit = $commit }
    } finally {
        Restore-GitCredential -Saved $credential
    }
}

# ── Orchestrator entry point ──────────────────────────────────────────────────

function ConvertFrom-PRList {
    param([string]$Raw)
    if ($Raw.StartsWith('[')) { return @($Raw | ConvertFrom-Json) }
    return @()
}

function Test-PRToDraft {
    param([object[]]$OpenPR = @())
    return [bool]($OpenPR.Count -gt 0 -and $OpenPR[0].PSObject.Properties['isDraft'] -and -not $OpenPR[0].isDraft)
}

# Conflicts come first: review must never start on a half-merged tree.
function Get-RoundStart {
    param([string[]]$Conflicts = @(), [object[]]$OpenPR = @(), [bool]$Force)
    if (@($Conflicts | Where-Object { $_ }).Count -gt 0) { return 'conflicts' }
    if (-not $Force -and $OpenPR.Count -gt 0) { return 'skip' }
    return 'build'
}

# The build before the review's extra round already used the number that round keeps.
function Get-NextAttempt {
    param($State, $KeptCount = $null)
    if ($null -ne $KeptCount) { return [Math]::Max(1, [int]$KeptCount) }
    if ($State -and $State.PSObject.Properties['attempt_count']) { return [int]$State.attempt_count + 1 }
    return 1
}

# An empty branch only shows that nothing changed, so the closing note says whether the issue is done (#516).
function Get-RoundEnding {
    param([hashtable]$Build, [hashtable]$Published)
    $ending = { param($Name, $Items = @()) [pscustomobject]@{ Name = $Name; Items = [string[]]@($Items) } }
    $markerFiles = @($Build.MarkerFiles | Where-Object { $_ })
    if ($markerFiles.Count -gt 0) { return & $ending 'markers-left' $markerFiles }
    $refused = @($Build.RefusedFiles | Where-Object { $_ })
    if ($refused.Count -gt 0) { return & $ending 'refused' $refused }
    if (-not $Build.TestsPassed) { return & $ending 'tests-failed' }
    if ($Published -and -not $Published.Pushed) {
        $leftUndone = @($Build.Note.LeftUndone | Where-Object { $_ })
        if ($Build.Note.AlreadyMet -eq $true -and $leftUndone.Count -eq 0) { return & $ending 'already-implemented' }
        return & $ending 'nothing-built' $leftUndone
    }
    return & $ending 'done'
}

function Add-RoundRecord {
    param([int]$IssueNumber, [hashtable]$Build, [array]$Commands = @(), [string]$Reason = '', [int]$Attempt, [int]$Max, $KeptCount = $null)
    $record = New-ImplementationRecord -Build $Build -Commands $Commands
    Add-Comment -Number $IssueNumber -Body $record.Body
    Add-ImplementAttempt -IssueNumber $IssueNumber -Stage 'implement' -Reason $Reason -Attempt $Attempt -KeptCount $KeptCount -Max $Max `
        -Note $Build.Note -Commands $record.Commands -Procedure $record.Procedure
}

function Invoke-Implement {
    param([int]$IssueNumber = 0, [switch]$Force)

    if ($IssueNumber -eq 0) { $IssueNumber = Get-CurrentIssueNumber }
    if ($IssueNumber -eq 0) {
        throw "No issue found — Invoke-Implement must be called with an explicit IssueNumber."
    }
    # Marked as failed before the agent ran, for the repeat decision (Get-RepeatDecision, #565).
    try {
        # An issue that shipped since the last attempt gets no more work (#377).
        Assert-NotShipped -IssueNumber $IssueNumber

        # Only a warning: alignment belongs before the backlog, and an issue can be dispatched by hand.
        $state = Get-IssueState -IssueNumber $IssueNumber
        if (-not (Test-Readiness -State $state)) {
            Write-Log "  ⚠️ Issue #$IssueNumber reached Implementing without full alignment (refined+architected+planned). Proceeding; run 'pwsh -NoProfile -File .github/orchestrator/orchestrator.ps1 refine' next time to align before backlog." -Color Yellow
        }

        # Read-Issue throws on a failed read, so the branch is never a nameless feature/<n>- (#645).
        $meta           = Read-Issue -IssueNumber $IssueNumber -What 'branch name'
        $expectedBranch = Get-BranchName -Number $IssueNumber -Title $meta.title
        $branch         = git rev-parse --abbrev-ref HEAD

        if ($branch -ne $expectedBranch) {
            Write-Log "  Creating feature branch for issue #$IssueNumber..." -Color DarkGray
            Add-Comment -Number $IssueNumber -Body "· picked up — branch ``$expectedBranch``"
            $branch = New-FeatureBranch -Number $IssueNumber -Title $meta.title
        }

        # A pull request marked ready can be merged, and this round is about to change it (#377).
        $prRaw  = "$(gh pr list --head $branch --json number,url,isDraft --limit 1 2>$null)".Trim()
        $openPR = @(ConvertFrom-PRList -Raw $prRaw)
        if (Test-PRToDraft -OpenPR $openPR) {
            Write-Log "  PR #$($openPR[0].number) is ready for review — back to draft while the workflow works on it." -Color DarkGray
            $null = Set-PRReady -PRNumber $openPR[0].number -Undo
        }

        # Merged in before the agent runs, so it settles a conflict itself and builds on the current default branch (#367).
        $conflicts = @()
        if (Test-RemoteBranch -Branch $branch) {
            # git merge refuses to start over local changes, which a local run can have.
            if (-not (git status --porcelain 2>$null)) {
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

    $headBefore = git rev-parse HEAD 2>$null
    try {
        $build = Invoke-Develop -Number $IssueNumber -Branch $branch -BaseCommit $headBefore -Conflicts $conflicts

        $carrier   = Get-IssueState -IssueNumber $IssueNumber
        $keptCount = Get-ExtraRoundAttemptCount -State $carrier
        $round     = @{
            IssueNumber = $IssueNumber
            Build       = $build
            Attempt     = Get-NextAttempt -State $carrier -KeptCount $keptCount
            Max         = $OrchestratorConfig.MaxRetries
        }
        $message = Format-CommitMessage -Number $IssueNumber -Type $build.Note.ChangeType -Description $build.Note.ChangeDescription

        $ending = Get-RoundEnding -Build $build
        if ($ending.Name -eq 'markers-left') {
            # A commit with markers would break the pull request, and the same merge retried would end the same way (#367).
            git merge --abort 2>&1 | Out-Null
            $reason = "Conflict markers left in: $($ending.Items -join ', ')"
            Add-RoundRecord @round -Reason $reason
            Stop-Stage -Outcome blocked -AttemptRecorded -Message $reason `
                -OwnerMessage (Format-MarkersLeftComment -MarkerFiles $ending.Items -Branch $branch -DefaultBranch $KanbanDefaultBranch)
        }

        if ($ending.Name -eq 'refused') {
            # The refusal belongs to the path, so a retry cannot help; the owner builds on the rest of the work (#346).
            $pushNote  = ''
            $published = $null
            try {
                $published = Publish-RoundWork -Number $IssueNumber -Branch $branch -Message $message
                if (-not $published.Pushed) { $pushNote = "The attempt changed nothing else, so nothing was pushed." }
            } catch {
                if ((Get-StageOutcome -ErrorRecord $_).Outcome -eq 'shipped') { throw }
                Write-Log "  ⚠️ Could not push the attempt's other work: $_" -Color Yellow
                $pushNote = "⚠️ The attempt's other work could not be pushed to the branch:`n``````text`n$("$_".Trim())`n``````"
            }
            $reason = "Engine refused edits to protected path(s): $($ending.Items -join ', ')"
            Add-RoundRecord @round -Reason $reason -Commands ($build.Commands + $published.Commands)
            Stop-Stage -Outcome blocked -AttemptRecorded -Message $reason `
                -OwnerMessage (Format-RefusalComment -RefusedFiles $ending.Items -Branch $branch -PushNote $pushNote -Repo $KanbanRepo -DefaultBranch $KanbanDefaultBranch)
        }

        if ($ending.Name -eq 'tests-failed') {
            Add-RoundRecord @round -Reason 'Tests failed' -Commands $build.Commands
            Stop-Stage -Outcome failed -AttemptRecorded -Message "Test suite failed after implementation for issue #$IssueNumber"
        }

        # Checked before anything is staged, so a broken template stops the round before any commit or push (#375).
        $template = Get-PullRequestTemplate
        $null = Format-PullRequestBody -Template $template -Number $IssueNumber

        $published = Publish-RoundWork -Number $IssueNumber -Branch $branch -Message $message
        $commands  = $build.Commands + $published.Commands
        $prUrl     = $null
        if ($published.Pushed) {
            $prUrl = Open-RoundPR -Number $IssueNumber -Branch $branch -Title $message -Template $template -Build $build -Commands $commands
        }

        $ending = Get-RoundEnding -Build $build -Published $published
        if ($ending.Name -eq 'already-implemented') {
            Add-RoundRecord @round -Commands $commands
            Add-Comment -Number $IssueNumber -Body ("🤖✅ Already Implemented`n`nThe implementing agent states that existing code " +
                "already meets every acceptance criterion — branch ``$branch`` has no commits ahead of " +
                "``$KanbanDefaultBranch`` and the tests pass. Closing without raising a PR.")
            Write-Log "✅ Implement complete — issue already satisfied; no PR needed." -Color Green
            return [pscustomobject]@{ Outcome = 'no_change'; PrUrl = $null }
        }

        if ($ending.Name -eq 'nothing-built') {
            # Held at once: a retry of the same input would end the same way (#516).
            Add-RoundRecord @round -Reason 'Nothing was built' -Commands $commands
            Stop-Stage -Outcome blocked -AttemptRecorded -Message "Nothing was built for issue #$IssueNumber — the issue stays open." `
                -OwnerMessage (Format-NothingBuiltComment -LeftUndone $ending.Items)
        }

        Add-RoundRecord @round -Commands $commands -KeptCount $keptCount
        Write-Log "✅ Implement complete — PR at $prUrl" -Color Green
        return [pscustomobject]@{ Outcome = 'done'; PrUrl = $prUrl }
    } catch {
        # The next attempt would start on conflict markers without instructions about them.
        if (Test-MergeInProgress) { git merge --abort 2>&1 | Out-Null }
        # A recorded attempt posted its own record, the orchestrator announces a stop or a pause, and a failed read posts nothing (#377, #635).
        $ended = Get-StageOutcome -ErrorRecord $_
        if (-not $ended.AttemptRecorded -and $ended.Follows -notin 'stop', 'pause', 'rethrow') {
            $errBlock = Format-ErrorBlock -Raw "$_"
            Add-Comment -Number $IssueNumber -Body "🤖❌ Implement Failed`n`n$errBlock"
        }
        throw
    }
}
