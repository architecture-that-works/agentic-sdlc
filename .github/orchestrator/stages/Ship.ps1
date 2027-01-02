#Requires -Version 7.0
<#
.SYNOPSIS
    Ship stage — bring the branch up to date, wait for green CI, then merge or hold for the owner.

.DESCRIPTION
    Orchestrator library — loaded by Orchestrator.psm1. Invoke-Ship is reached only
    after the review stage approved (the orchestrator, or the drain for a build that
    outlasted its sign-in, Invoke-OutlastedShip) or by the owner's manual
    dispatch (orchestrator.yml stage=ship), so it does not re-derive approval. It merges the
    default branch into the branch (Update-Branch — a conflict ends the attempt and
    the next one settles it at implement), waits for every required check to pass
    on the commit it pushed (or, with KANBAN_LOCAL_CI, runs it locally and always holds
    the PR — #314), and then either holds a PR that the merge rules keep for the owner
    (lib/MergeRules.ps1), or that the review found hard to undo (human:approval), or
    squash-merges it and deletes the branch
    (Complete-Ship). Complete-HeldPR reconciles the issue on every feature-branch PR
    close (orchestrator.yml, pull_request closed) — merged ships it, closed-unmerged fails it —
    skipping only an issue already agent:shipped, so a direct `gh pr merge` that
    bypasses Invoke-Ship still lands the issue on agent:shipped / Shipped, even one
    the orchestrator had already marked agent:failed before the owner fixed it by hand.
#>

$ErrorActionPreference = 'Stop'
# Module-internal library — loaded by Orchestrator.psm1 (which loads Config.ps1 first).
# Not dot-sourced individually; declares no top-level param(): dot-sourcing runs it in the caller's scope.

# ── CI on the pushed commit (#373) ────────────────────────────────────────────
# Ship calls a PR green only when every required check (RequiredChecks in
# lib/Config.ps1, the list branch protection requires) has passed on the exact
# commit it pushed. `gh pr checks` cannot say that: its answer carries no commit, so
# right after a push it still shows the previous commit's checks as passed.
# How long ship waits, from its push, and how often it asks: RequiredChecksTimeoutSeconds
# and RequiredChecksPollSeconds in lib/Config.ps1.

# Every job of every workflow run of one commit, from the Actions API: id, name,
# status, conclusion, head_sha. The required checks are jobs (RequiredChecks holds
# ci.yml's job names), and the Actions API answers a fine-grained token in a private
# repository too. Each run's jobs are its latest attempt's (the endpoint's default
# filter=latest). Returns { Failed; Jobs }: when any call fails, Failed is true and Jobs is
# empty — never a partial list, which could leave out a failed job.
function Get-CommitCheckRuns {
    param([Parameter(Mandatory)][string]$Sha)
    $runIds = gh api --paginate "repos/$KanbanRepo/actions/runs?head_sha=$Sha&per_page=100" `
        --jq '.workflow_runs[] | .id' 2>$null | Out-String
    if ($LASTEXITCODE -ne 0) { return [pscustomobject]@{ Failed = $true; Jobs = @() } }
    $jobs = [System.Collections.Generic.List[object]]::new()
    foreach ($runId in @($runIds -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^\d+$' })) {
        $raw = gh api --paginate "repos/$KanbanRepo/actions/runs/$runId/jobs?per_page=100" `
            --jq '.jobs[] | {id, name, status, conclusion, head_sha, run_id} | tojson' 2>$null | Out-String
        if ($LASTEXITCODE -ne 0) { return [pscustomobject]@{ Failed = $true; Jobs = @() } }
        foreach ($line in @($raw -split '\r?\n' | Where-Object { $_.Trim().StartsWith('{') })) {
            $jobs.Add(($line | ConvertFrom-Json))
        }
    }
    return [pscustomobject]@{ Failed = $false; Jobs = $jobs.ToArray() }
}

# The verdict on one commit, from its check runs — a pure function. Runs on another
# commit are ignored; of several runs with one name (a re-run) the newest counts.
#   failed   any run on the commit ended failure, cancelled or timed_out, required or not
#   green    every required name concluded success or skipped (nothing failed)
#   missing  a required name has no run on the commit yet
#   pending  a required name has a run with no passing conclusion yet (none, or
#            neutral / action_required / stale)
# Only the conclusion is read, never the run's `status`: GitHub sets a conclusion
# only once a run has finished, while a finished job's status has been seen stuck
# at in_progress for over an hour, which kept a passed pull request from going green.
# -SupersededJobIds lists jobs a re-run replaced: they are ignored, so their name counts
# as missing until GitHub lists the newer job. Without it every job counts.
# Returns { State, Failed (names), FailedRuns, Missing, Pending }.
function Get-CheckVerdict {
    param([string[]]$RequiredNames, [object[]]$CheckRuns, [Parameter(Mandatory)][string]$Sha,
          [long[]]$SupersededJobIds = @())

    $latest = [ordered]@{}
    foreach ($run in @($CheckRuns | Where-Object { $_ -and "$($_.head_sha)" -eq $Sha -and [long]$_.id -notin $SupersededJobIds })) {
        $name = "$($run.name)"
        if (-not $latest.Contains($name) -or [long]$run.id -gt [long]$latest[$name].id) { $latest[$name] = $run }
    }
    $failedRuns = @($latest.Values | Where-Object {
        "$($_.conclusion)" -in @('failure', 'cancelled', 'timed_out') })
    $missing = @(); $pending = @()
    foreach ($name in @($RequiredNames | Where-Object { $_ })) {
        if (-not $latest.Contains($name)) { $missing += $name; continue }
        $run = $latest[$name]
        if ("$($run.conclusion)" -notin @('success', 'skipped')) { $pending += $name }
    }
    $state = if ($failedRuns.Count -gt 0) { 'failed' }
             elseif ($missing.Count -gt 0) { 'missing' }
             elseif ($pending.Count -gt 0) { 'pending' }
             else { 'green' }
    return [pscustomobject]@{
        State      = $state
        Failed     = @($failedRuns | ForEach-Object { "$($_.name)" })
        FailedRuns = $failedRuns
        Missing    = $missing
        Pending    = $pending
    }
}

# Whether ship re-runs the failed jobs of -Sha — a pure function. 'rerun' only when the
# commit is the one whose CI failure ship last reported (ci_failed_sha) and ship has not
# re-run it (ci_rerun_sha); every other case is 'report'.
function Get-CIRerunDecision {
    param([string]$Sha, [string]$ReportedSha, [string]$RerunSha)
    if ($Sha -and $Sha -eq $ReportedSha -and $Sha -ne $RerunSha) { return 'rerun' }
    return 'report'
}

# A copy of the carrier with -Field (ci_failed_sha or ci_rerun_sha) set to -Sha.
function Update-CICarrier {
    param([Parameter(Mandatory)][pscustomobject]$State,
          [Parameter(Mandatory)][ValidateSet('ci_failed_sha', 'ci_rerun_sha')][string]$Field,
          [Parameter(Mandatory)][string]$Sha)
    $state = $State.PSObject.Copy()
    $state | Add-Member -NotePropertyName $Field -NotePropertyValue $Sha -Force
    return $state
}

# The '🤖🔁' comment for a re-run — a signal, never an error note.
function Format-CIRerunComment {
    param([string[]]$Jobs, [string]$Sha)
    return "🤖🔁 Re-running failed CI jobs`n`nJobs: $($Jobs -join ', ') — on commit $Sha.`n`n" +
        "The commit has not changed since the CI failure reported on it, so the failure may not be the code's. " +
        "Ship re-runs the failed jobs once."
}

# One failed job's log tail as a Markdown block — a pure function.
function Format-JobLogBlock {
    param([string]$Name, [string]$JobId, [string[]]$Lines)
    return "`n`n**$Name** (job $JobId) — last $($Lines.Count) log lines:`n``````text`n$($Lines -join "`n")`n``````"
}

# The last lines of each failed job's own log, as Markdown blocks ('' when none can
# be read). Read per job (actions/jobs/{id}/logs), so a job's log is there as soon as
# that job ends — `gh run view --log-failed` returns nothing until the whole run has.
# Each record is a job (Get-CommitCheckRuns), so its own id is the job id the log
# endpoint takes.
function Get-FailedJobLogs {
    param([object[]]$CheckRuns, [int]$Tail = 60)
    $blocks = foreach ($run in @($CheckRuns | Where-Object { $_ })) {
        $jobId = "$($run.id)"
        if (-not $jobId) { continue }
        $log = gh api "repos/$KanbanRepo/actions/jobs/$jobId/logs" 2>$null | Out-String
        if ($LASTEXITCODE -ne 0 -or -not $log.Trim()) { continue }
        $lines = @($log.TrimEnd() -split '\r?\n' | Select-Object -Last $Tail)
        Format-JobLogBlock -Name "$($run.name)" -JobId $jobId -Lines $lines
    }
    return ($blocks -join '')
}

# ── Local CI (#314) ───────────────────────────────────────────────────────────
# When GitHub Actions cannot run (observed: a spent Actions allowance on a private
# repo), KANBAN_LOCAL_CI makes ship run CI here instead of reading the commit's jobs.
# Mirrors ci.yml's lint / typecheck / test / audit jobs — keep the two in step.
# The test job is the one full test command (.github/orchestrator/test.ps1) and the
# audit job the one dependency audit command (.github/orchestrator/audit.ps1), the same
# commands CI runs, with no argument: test.ps1 decides itself whether Pester runs
# (tests/README.md § When Pester runs). The checks job is every .github/checks/check-*.ps1, the same rule
# as CI. eval stays CI-only.
$LocalCiJobs = [ordered]@{
    'lint'      = @('uv', 'run', 'ruff', 'check', '.')
    'format'    = @('uv', 'run', 'ruff', 'format', '--check', '.')
    'typecheck' = @('uv', 'run', 'pyright')
    'test'      = @('pwsh', '-NoProfile', '-File', '.github/orchestrator/test.ps1')
    'audit'     = @('pwsh', '-NoProfile', '-File', '.github/orchestrator/audit.ps1')
}

function Test-LocalCI { return [bool]$env:KANBAN_LOCAL_CI }

# Runs every local CI job in the working tree; one row per job: Name, ExitCode, Tail. The
# jobs execute code the agent wrote, so they run without the withheld secrets.
function Invoke-LocalCI {
    param([int]$Tail = 30)
    Invoke-WithoutWithheldSecrets {
        $null = & uv sync 2>&1
        $jobs = [ordered]@{}
        foreach ($k in $LocalCiJobs.Keys) { $jobs[$k] = $LocalCiJobs[$k] }
        foreach ($c in Get-ChildItem (Join-Path $_Root '.github/checks') -Filter 'check-*.ps1' | Sort-Object Name) {
            $jobs["checks: $($c.BaseName)"] = @('pwsh', '-NoProfile', '-File', $c.FullName)
        }
        foreach ($name in $jobs.Keys) {
            $cmd  = $jobs[$name]
            $rest = @($cmd | Select-Object -Skip 1)
            $out  = & $cmd[0] @rest 2>&1 | Out-String
            [pscustomobject]@{
                Name     = $name
                ExitCode = $LASTEXITCODE
                Tail     = ((($out -split '\r?\n') | Where-Object { $_.Trim() } | Select-Object -Last $Tail) -join "`n")
            }
        }
    }
}

# ── Bringing a branch up to date (#367) ───────────────────────────────────────
# The default branch is merged INTO the issue's branch, as GitHub's "Update branch"
# button does. Pull requests are squash-merged, so the branch's own history never
# reaches the default branch and nothing needs rewriting: every push is a plain
# fast-forward push. A conflict is left in place for the implementing agent
# (Invoke-Implement) instead of ending the round; ship aborts it and lets the next
# attempt, which starts at implement, settle it.

# The fixed message of the merge commit. Squash merges copy each commit's subject
# into the squash commit's body, so it follows <type>(#<issue>): <subject> too.
function Get-BranchUpdateMessage {
    param([int]$IssueNumber, [string]$Branch, [string]$DefaultBranch)
    return "chore(#${IssueNumber}): merge $DefaultBranch into $Branch"
}

# Fetches the default branch and merges it into HEAD. Returns
# { UpToDate, Merged, Conflicts }. A clean merge is committed and pushed (plain
# push); a conflicted one is left in progress — MERGE_HEAD and the unmerged paths
# stay — with Conflicts naming those paths.
function Update-Branch {
    param([int]$IssueNumber, [string]$Branch)

    $default = $KanbanDefaultBranch
    $result  = [pscustomobject]@{ UpToDate = $false; Merged = $false; Conflicts = @() }
    git fetch --quiet origin $default 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not fetch $default from origin." }

    git merge-base --is-ancestor "origin/$default" HEAD 2>$null
    if ($LASTEXITCODE -eq 0) {
        Write-Log "  Branch $Branch already contains $default — nothing to merge." -Color DarkGray
        $result.UpToDate = $true
        return $result
    }

    $behind = "$(git rev-list --count "HEAD..origin/$default" 2>$null)".Trim()
    Write-Log "  Branch $Branch is $behind commit(s) behind $default — merging..." -Color DarkGray
    Add-Comment -Number $IssueNumber -Body "· merging $default into $Branch ($behind commit(s) behind)"

    $mergeOut = git merge --no-ff --no-commit "origin/$default" 2>&1 | Out-String
    $mergeExit = $LASTEXITCODE
    $conflicts = @((git -c core.quotePath=false diff --name-only --diff-filter=U 2>$null) |
                   ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    if ($conflicts.Count -gt 0) {
        Write-Log "  Merge conflict in: $($conflicts -join ', ')" -Color Yellow
        $result.Conflicts = $conflicts
        $global:LASTEXITCODE = 0
        return $result
    }
    if ($mergeExit -ne 0) {
        git merge --abort 2>&1 | Out-Null
        throw "git merge of $default into $Branch failed:`n$($mergeOut.Trim())"
    }

    $commitOut = git commit --quiet -m (Get-BranchUpdateMessage -IssueNumber $IssueNumber -Branch $Branch -DefaultBranch $default) 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Could not commit the merge of $default into ${Branch}:`n$($commitOut.Trim())" }

    # Never push for an issue that shipped (#377): the push would re-create the branch
    # GitHub deleted at the merge.
    Assert-NotShipped -IssueNumber $IssueNumber
    $pushOut = git push --quiet origin "HEAD:refs/heads/$Branch" 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "git push after merging $default failed for branch ${Branch}:`n$($pushOut.Trim())" }

    Write-Log "  Merged $default into $Branch." -Color Green
    $result.Merged = $true
    return $result
}

# True when any of one file's lines begins a '<<<<<<< ' or '>>>>>>> ' conflict
# marker ('=======' is also a Markdown heading underline) — a pure function.
function Test-ConflictMarkerLine {
    param([string[]]$Lines)
    return @($Lines | Where-Object { $_ -match '^(<{7}|>{7}) ' }).Count -gt 0
}

# The files that were in conflict and still hold a conflict marker, read from the
# working tree (Test-ConflictMarkerLine decides each file).
function Get-ConflictMarkerFiles {
    param([string[]]$Conflicts)
    $root = Get-WorkTreeRoot
    return @(foreach ($f in @($Conflicts | Where-Object { $_ })) {
        $path = Join-Path $root $f
        if ((Test-Path -LiteralPath $path -PathType Leaf) -and
            (Test-ConflictMarkerLine -Lines @(Get-Content -LiteralPath $path))) { $f }
    })
}

# Completes a merge Update-Branch left in conflict, once the agent has edited the
# files. Scans only the files that were in conflict (Get-ConflictMarkerFiles).
# Markers left: returns them in MarkerFiles and commits nothing. Otherwise stages
# exactly those files and commits the merge with the fixed message — the agent's
# other edits stay unstaged, so they belong to the attempt's own commit.
function Complete-BranchUpdate {
    param([int]$IssueNumber, [string]$Branch, [string[]]$Conflicts)

    $markers = @(Get-ConflictMarkerFiles -Conflicts $Conflicts)
    if ($markers.Count -gt 0) {
        Write-Log "  Conflict markers left in: $($markers -join ', ')" -Color Red
        return [pscustomobject]@{ MarkerFiles = $markers }
    }

    foreach ($f in @($Conflicts | Where-Object { $_ })) {
        # A file the agent deleted to settle a modify/delete conflict is staged as deleted.
        git add -A -- $f 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Could not stage the resolved file $f." }
    }
    $commitOut = git commit --quiet -m (Get-BranchUpdateMessage -IssueNumber $IssueNumber -Branch $Branch -DefaultBranch $KanbanDefaultBranch) 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Could not commit the merge of $KanbanDefaultBranch into ${Branch}:`n$($commitOut.Trim())" }
    Write-Log "  Merge of $KanbanDefaultBranch into $Branch completed." -Color Green
    return [pscustomobject]@{ MarkerFiles = @() }
}

# True when merging the default branch into origin/<Branch> would conflict — the
# merge Update-Branch runs at the start of an attempt, done in memory (#374). Reads
# only refs that are already fetched: it checks nothing out, commits nothing, moves
# no ref and pushes nothing, so git needs no credentials (#349). Any outcome other
# than "merges cleanly" (exit 0) or "conflicts" (exit 1) throws.
function Test-BranchConflict {
    param([Parameter(Mandatory)][string]$Branch)
    # merge-tree exits 1 for an unknown ref as well as for a conflict, so both refs
    # are resolved first: a branch that was never fetched must not start a round.
    foreach ($ref in "origin/$Branch", "origin/$KanbanDefaultBranch") {
        git rev-parse --quiet --verify "$ref^{commit}" 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) {
            $global:LASTEXITCODE = 0
            throw "Could not test $Branch for a conflict: $ref is not fetched."
        }
    }
    $out  = git merge-tree --write-tree --name-only "origin/$Branch" "origin/$KanbanDefaultBranch" 2>&1 | Out-String
    $exit = $LASTEXITCODE
    $global:LASTEXITCODE = 0
    switch ($exit) {
        0 { return $false }
        1 { return $true }
        default { throw "Could not test origin/$Branch against origin/${KanbanDefaultBranch} for a conflict:`n$($out.Trim())" }
    }
}

# True while a merge is in progress (MERGE_HEAD exists).
function Test-MergeInProgress {
    git rev-parse -q --verify MERGE_HEAD 2>$null | Out-Null
    $inProgress = ($LASTEXITCODE -eq 0)
    $global:LASTEXITCODE = 0
    return $inProgress
}

# ── Hold announcement ─────────────────────────────────────────────────────────

# Every changed file of a PR, one JSON object a line, across every page (Get-PRPath).
$KanbanPRFilesJq = '.[] | {filename, previous_filename} | @json'

# GitHub lists at most this many files of one PR; a list that long may be cut off.
$KanbanPRFilesLimit = 3000

# The PR's changed paths: each file's name and, for a moved one, its old name too, so a
# protected file cannot leave its place unseen. A read that fails every attempt, or that
# reaches GitHub's limit, ends on read_failed, so an empty list only ever means a read that
# found no path. gh's error-stream text is captured for that failure's message and is never
# a path.
function Get-PRPath {
    param([Parameter(Mandatory)][int]$PRNumber)
    $step = "read the changed files of pull request #$PRNumber"
    $out  = Invoke-GhRead -Step $step `
        -Block { gh api --paginate "repos/$KanbanRepo/pulls/$PRNumber/files?per_page=100" --jq $KanbanPRFilesJq 2>&1 }
    $files = @($out | Where-Object { $_ -is [string] -and $_.Trim() } | ConvertFrom-Json)
    if ($files.Count -ge $KanbanPRFilesLimit) {
        Stop-Stage -Outcome read_failed -Message "Could not ${step}: GitHub lists at most $KanbanPRFilesLimit files, so the list may not be complete."
    }
    return @($files | ForEach-Object { $_.filename; $_.previous_filename } | Where-Object { $_ })
}

# Python that reads one TOML text on standard input and writes it as JSON, its dates as
# text; exit 3 when it is not TOML.
$KanbanTomlReader = @'
import json, sys, tomllib
try:
    data = tomllib.loads(sys.stdin.buffer.read().decode("utf-8"))
except ValueError:
    sys.exit(3)
print(json.dumps(data, default=str))
'@

# One TOML text as { Parsed; Data } for the merge rules (Compare-ProjectManifest): Data is
# its table, empty for a file that does not exist (-Text $null). A text that is not TOML, or a
# parser that does not run, is not Parsed, which holds the PR. The parser is Python's own
# tomllib, run through uv away from the PR's work tree: from an empty folder, with no
# project, environment or uv settings of the PR, and without the withheld secrets.
function ConvertFrom-TomlText {
    param([AllowNull()]$Text)
    if ($null -eq $Text) { return [pscustomobject]@{ Parsed = $true; Data = @{} } }
    $folder = New-Item -ItemType Directory -Path (Join-Path ([System.IO.Path]::GetTempPath()) "toml-$([guid]::NewGuid().ToString('N'))")
    Push-Location -LiteralPath $folder.FullName
    try {
        $json = Invoke-WithoutWithheldSecrets {
            $Text | uv run --isolated --no-project --no-config --python '>=3.11' python -I -c $KanbanTomlReader 2>$null | Out-String
        }
        if ($LASTEXITCODE -ne 0) { return [pscustomobject]@{ Parsed = $false; Data = @{} } }
        return [pscustomobject]@{ Parsed = $true; Data = ($json | ConvertFrom-Json -AsHashtable) }
    } catch {
        return [pscustomobject]@{ Parsed = $false; Data = @{} }
    } finally {
        Pop-Location
        Remove-Item -LiteralPath $folder.FullName -Recurse -Force -ErrorAction SilentlyContinue
        $global:LASTEXITCODE = 0
    }
}

# What the PR at commit -Sha changes in the project manifest (Compare-ProjectManifest), read
# only when -Paths names pyproject.toml or uv.lock; $null otherwise. Both files are read on
# the default branch and on the PR's commit, so a package is new only when neither held it.
function Read-ManifestChange {
    param([string[]]$Paths = @(), [Parameter(Mandatory)][string]$Sha)
    if (-not ($Paths | Where-Object { $_ -in 'pyproject.toml', 'uv.lock' })) { return $null }
    $base, $head = foreach ($ref in $KanbanDefaultBranch, $Sha) {
        @{
            Manifest = ConvertFrom-TomlText -Text (Read-RepositoryFile -Path 'pyproject.toml' -Ref $ref)
            Lock     = ConvertFrom-TomlText -Text (Read-RepositoryFile -Path 'uv.lock' -Ref $ref)
        }
    }
    return Compare-ProjectManifest -Base $base -Head $head
}

# Paths that define the agent's own limits. Called out separately in the hold
# comment: a PR that widens the allowlist, edits CODEOWNERS or changes a workflow
# is altering the rules the next PR will be judged by, and that should not be one
# bullet among twenty in a long file list.
$KanbanBoundaryPaths = @(
    '.github/orchestrator/lib/Config.ps1', '.github/orchestrator/lib/MergeRules.ps1',
    '.github/orchestrator.conf', '.github/CODEOWNERS', '.github/workflows/*'
)

# The hold comment's heading — written once, for people: the hold comment starts with
# it. No code reads it back; an earlier hold is the carrier's held_for_approval record.
$KanbanHoldHeading = '🤖⏸ Held for human approval'

# filename → "+adds -dels", so the hold comment shows the size of what is proposed,
# not only its name. One REST call, and only on the hold path.
function Get-PRDiffstat {
    param([Parameter(Mandatory)][int]$PRNumber)
    $stat = @{}
    $raw = gh api "repos/$KanbanRepo/pulls/$PRNumber/files?per_page=100" `
        --jq '.[] | "\(.filename)\t+\(.additions) -\(.deletions)"' 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { return $stat }
    foreach ($line in @($raw -split '\r?\n' | Where-Object { $_ -match "`t" })) {
        $parts = $line -split "`t", 2
        $stat[$parts[0].Trim()] = $parts[1].Trim()
    }
    return $stat
}

# The hold comment's file list, one line per held path of -Held (Get-PathHold): its diffstat,
# why it waits, and a marker on anything that changes the agent's own boundary.
function Format-HeldFiles {
    param([object[]]$Held, [hashtable]$Diffstat)
    return (@($Held | Sort-Object Path -Unique | ForEach-Object {
        $f     = $_.Path
        $size  = if ($Diffstat.ContainsKey($f)) { " — $($Diffstat[$f])" } else { '' }
        $why   = Format-PathReasons -Reasons $_.Reasons
        $why   = if ($why) { " — $why" } else { '' }
        $flag  = if (@($KanbanBoundaryPaths | Where-Object { $f -like $_ }).Count -gt 0) { '  ⚠️ **changes the agent''s own boundary**' } else { '' }
        "- ``$f``$size$why$flag"
    }) -join "`n")
}

# ── Ship decisions ────────────────────────────────────────────────────────────
# Pure functions: each takes the values its edge already read and returns a name, a
# flag or a comment body. None reads GitHub, git, a file, the clock or the environment.

# True when the labels include -Label.
function Test-HasLabel {
    param([object[]]$Labels, [string]$Label)
    return @($Labels) -contains $Label
}

# The carrier with the approval hold of PR -PRNumber on commit -Sha recorded at -Now
# (held_for_approval: { pr; sha; at }, ISO-8601 UTC), as a copy. Written when the hold
# comment is posted; the record, never the comment, says the hold was announced.
function New-HoldRecordState {
    param([Parameter(Mandatory)][pscustomobject]$State, [Parameter(Mandatory)][int]$PRNumber,
          [string]$Sha, [Parameter(Mandatory)][datetime]$Now)
    $state = $State.PSObject.Copy()
    $record = [pscustomobject]@{ pr = $PRNumber; sha = $Sha; at = $Now.ToUniversalTime().ToString('o') }
    $state | Add-Member -NotePropertyName held_for_approval -NotePropertyValue $record -Force
    return $state
}

# True when PR -PRNumber is already held and announced: the issue carries human:approval
# and the carrier's held_for_approval record names this PR. The label alone is not
# enough — the owner may add it by hand, and then the hold is still to be announced; a
# record alone is not either — a revision cycle moves the label on, and the PR is held
# and announced again.
function Test-HoldRecorded {
    param([object[]]$Labels, $State, [int]$PRNumber)
    if (-not (Test-HasLabel -Labels $Labels -Label 'human:approval')) { return $false }
    $record = if ($State) { $State.held_for_approval } else { $null }
    return ($null -ne $record -and "$($record.pr)" -eq "$PRNumber")
}

# The '🤖❌ Merge Conflict' body naming the conflicted paths.
function Format-MergeConflict {
    param([string[]]$Conflicts, [string]$DefaultBranch)
    $list = ($Conflicts | ForEach-Object { "- ``$_``" }) -join "`n"
    return ("🤖❌ Merge Conflict`n`n``$DefaultBranch`` changed the same lines as " +
        "this branch in:`n`n$list`n`nThe next attempt merges ``$DefaultBranch`` again and settles these files first.")
}

# The local CI result, from Invoke-LocalCI's rows. Returns { Passed, Label, Body }:
# Body is the '🤖❌ CI Failed' comment with each failed job's tail, or the
# '🤖✅ Local CI passed' table; Label names the failed jobs.
function Get-LocalCIReport {
    param([object[]]$Rows, [string]$Sha)
    $failed = @($Rows | Where-Object { $_.ExitCode -ne 0 })
    if ($failed.Count -gt 0) {
        $label = ($failed | ForEach-Object { $_.Name }) -join ', '
        $logs  = ($failed | ForEach-Object { "`n`n**$($_.Name)** — exit $($_.ExitCode):`n``````text`n$($_.Tail)`n``````" }) -join ''
        return [pscustomobject]@{
            Passed = $false
            Label  = $label
            Body   = "🤖❌ CI Failed`n`nFailed checks (run locally on commit $Sha): $label$logs"
        }
    }
    $table = ($Rows | ForEach-Object { "| $($_.Name) | pass |" }) -join "`n"
    return [pscustomobject]@{
        Passed = $true
        Label  = ''
        Body   = ("🤖✅ Local CI passed`n`nGitHub Actions could not run, so ship ran " +
            "``ci.yml``'s jobs on commit $Sha of this branch locally (``KANBAN_LOCAL_CI``):`n`n| Job | Result |`n|---|---|`n$table")
    }
}

# The '🤖❌ CI Failed' body for failed required checks, with their job-log blocks.
function Format-RemoteCIFailure {
    param([string[]]$Failed, [string]$Sha, [string]$Logs)
    return "🤖❌ CI Failed`n`nFailed checks: $($Failed -join ', ') — on commit $Sha.$Logs"
}

# The checks that did not pass in time. Returns { Names, Body }: Names for the thrown
# message, Body the '🤖⚠️ CI did not pass within …' comment.
function Get-CITimeoutReport {
    param([string[]]$Missing, [string[]]$Pending, $TimeoutSec, [string]$Sha)
    $names = @(@($Missing | ForEach-Object { "$_ (not reported)" }) +
               @($Pending | ForEach-Object { "$_ (not passed)" }))
    $list  = ($names | ForEach-Object { "- ``$_``" }) -join "`n"
    return [pscustomobject]@{
        Names = $names
        Body  = ("🤖⚠️ CI did not pass within ${TimeoutSec}s`n`n" +
            "These required checks have not passed on commit ${Sha}:`n`n$list`n`nNothing was merged; the PR needs manual review.")
    }
}

# Whether ship holds the PR for the owner, and why: { Hold; Reasons }, every reason that
# applies, by name and in the order the hold comment gives them (Format-HoldComment):
#   mode      -Mode (Get-MergeMode) is `manual`, set or taken for a wrong value
#   files     a path of -Paths (Get-PathHold) waits
#   packages, sources, tools, manifest   -Manifest (Compare-ProjectManifest, $null when the PR
#             does not change it) names an added package, a package from another source, a
#             changed [tool.*] table, or a file that could not be parsed
#   undo      the approval record names a change that is hard to undo (-NeedsOwner,
#             Get-ApprovalNeedsOwner); record: no -State, so such an entry may be in it and is
#             never lost silently (#742)
#   local_ci  its CI ran locally
#   label     the owner held it: the human:approval label, or — once a later state replaced
#             it — the carrier's approval_required (Set-AgentState #225)
function Get-HoldDecision {
    param([Parameter(Mandatory)]$Mode, [object[]]$Paths = @(), $Manifest = $null, [object[]]$Labels, [object]$State, [bool]$LocalCi, [object[]]$NeedsOwner = @())
    $reasons = @(
        if ($Mode.Mode -eq 'manual') { 'mode' }
        if (@($Paths | Where-Object { $_.Waits }).Count -gt 0) { 'files' }
        if ($Manifest -and $Manifest.AddedPackages.Count -gt 0) { 'packages' }
        if ($Manifest -and $Manifest.ChangedSources.Count -gt 0) { 'sources' }
        if ($Manifest -and $Manifest.ChangedTools.Count -gt 0) { 'tools' }
        if ($Manifest -and $Manifest.Unparsable.Count -gt 0) { 'manifest' }
        if (@($NeedsOwner | Where-Object { $_ }).Count -gt 0) { 'undo' }
        if ($null -eq $State) { 'record' }
        if ($LocalCi) { 'local_ci' }
        if ((Test-HasLabel -Labels $Labels -Label 'human:approval') -or
            ($State -and $State.PSObject.Properties['approval_required'] -and $State.approval_required)) { 'label' }
    )
    return [pscustomobject]@{ Hold = $reasons.Count -gt 0; Reasons = $reasons }
}

# The '🤖⏸ Held for human approval' comment: every reason of -Reasons (Get-HoldDecision) with
# what it names, in one comment. The other parameters are what the decision was made from.
function Format-HoldComment {
    param([int]$PRNumber, [string]$Sha, [string[]]$Reasons, [Parameter(Mandatory)]$Mode, [object[]]$Paths = @(), [hashtable]$Diffstat = @{}, $Manifest = $null, [object[]]$NeedsOwner = @())
    $why = foreach ($reason in $Reasons) {
        switch ($reason) {
            'mode'     { Format-MergeModeReason -Mode $Mode }
            'files'    { "It changes files that wait for you:`n`n" + (Format-HeldFiles -Held @($Paths | Where-Object { $_.Waits }) -Diffstat $Diffstat) }
            'packages' { "It adds packages, declared or brought in by another one:`n`n" + (@($Manifest.AddedPackages | ForEach-Object { "- ``$_``" }) -join "`n") }
            'sources'  { "It takes packages that were already there from another source (old → new):`n`n" + (@($Manifest.ChangedSources | ForEach-Object { Format-PackageSource -Change $_ }) -join "`n") }
            'tools'    { "It changes tool configuration in ``pyproject.toml``:`n`n" + (@($Manifest.ChangedTools | ForEach-Object { "- ``[tool.$_]``" }) -join "`n") }
            'manifest' { "The packages and tool configuration it changes are not all known, because this could not be parsed: ``$($Manifest.Unparsable -join '``, ``')``." }
            'undo'     { "It makes a change that is hard to undo — this is yours to decide:`n`n" + (Format-NeedsOwner -Entries @($NeedsOwner | Where-Object { $_ })) }
            'record'   { 'The review''s record could not be read from the issue, so a change that is hard to undo may be in it.' }
            'local_ci' { 'Its CI ran locally (`KANBAN_LOCAL_CI`).' }
            'label'    { 'This issue is labelled `human:approval`.' }
        }
    }
    return ("$KanbanHoldHeading`n`nPR #$PRNumber is green on commit $Sha and self-reviewed, but it waits for you.`n`n" +
        "$(@($why) -join "`n`n")`n`n**Comment on this issue to change the PR; close the PR to reject it.** Approve and merge PR #$PRNumber to accept. " +
        "The agent reads the issue, not PR review comments. Nothing reaches the default branch until you merge.`n`n" +
        "A draft pull request is the workflow's work in progress; the pull request marked ready for review — " +
        "this one, now — is the one to merge.")
}

# ── Ship phases ───────────────────────────────────────────────────────────────
# Private edges Invoke-Ship runs in order: resolve the PR, the already-held check,
# bring the branch up to date, CI (local or the required checks), the hold, the merge.

# The open PR of the current branch; throws when there is none.
function Resolve-ShipPR {
    $branch = git rev-parse --abbrev-ref HEAD
    $found  = gh pr list --head $branch --json number --limit 1 | ConvertFrom-Json
    if ($found.Count -gt 0) { return $found[0].number }
    throw "Could not resolve PR. Pass PR=N or run from the feature branch."
}

# The human-approval hold, already announced: once it is, a repeated run (e.g. a
# manual stage=ship) has nothing to add — the PR waits for a human merge. Decided from
# the issue's labels and its carrier's held_for_approval record (Test-HoldRecorded);
# comments are never read. A carrier that cannot be read holds no record: the hold is
# announced again — noise, never a PR nobody knows is waiting.
function Test-ShipAlreadyHeld {
    param([int]$IssueNumber, [int]$PRNumber)
    $labels = @(Get-IssueLabel -IssueNumber $IssueNumber)
    return Test-HoldRecorded -Labels $labels -State (Get-IssueState -IssueNumber $IssueNumber) -PRNumber $PRNumber
}

# Checks out the PR's branch (ship may run standalone from the default branch) and
# merges the default branch in (Update-Branch), never rebases onto it: the PR is
# squash-merged, so the branch's history need not be rewritten or force-pushed.
# A conflict is not resolved in ship: abort, name the files, and fail the attempt —
# the next attempt starts at implement, where the agent settles it. Returns the
# commit the checks must pass on: HEAD after the update — the merge commit
# Update-Branch pushed, or the head the implement stage pushed when the branch was
# already up to date. Both are the PR's head. A clean merge of the default branch keeps the
# review's approval: the record moves to the merge commit once it is pushed (#703).
function Invoke-ShipBranchUpdate {
    param([int]$IssueNumber, [int]$PRNumber)
    $featureBranch = gh pr view $PRNumber --json headRefName --jq '.headRefName' 2>&1 | Out-String | ForEach-Object { $_.Trim() }
    $currentBranch = git rev-parse --abbrev-ref HEAD 2>&1 | Out-String | ForEach-Object { $_.Trim() }
    if ($currentBranch -ne $featureBranch) {
        git checkout --quiet $featureBranch 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Could not switch to feature branch $featureBranch." }
    }
    $before = "$(git rev-parse HEAD 2>$null)".Trim()
    $update = Update-Branch -IssueNumber $IssueNumber -Branch $featureBranch
    $conflicts = @($update.Conflicts | Where-Object { $_ })
    if ($conflicts.Count -gt 0) {
        git merge --abort 2>&1 | Out-Null
        Add-Comment -Number $IssueNumber -Body (Format-MergeConflict -Conflicts $conflicts -DefaultBranch $KanbanDefaultBranch)
        throw "Merge conflict between $featureBranch and $KanbanDefaultBranch in: $($conflicts -join ', ')"
    }
    $sha = "$(git rev-parse HEAD 2>$null)".Trim()
    if ($sha -notmatch '^[0-9a-f]{40}$') { throw "Could not read the HEAD commit of $featureBranch." }
    if ($update.Merged) {
        $state = Get-IssueState -IssueNumber $IssueNumber
        if (Test-ApprovalRecorded -State $state -PRNumber $PRNumber -Sha $before) {
            Set-PlanningState -IssueNumber $IssueNumber -State (New-ApprovalRecordState -State $state -PRNumber $PRNumber -Sha $sha -Now (Get-Date) `
                -NeedsOwner @(Get-ApprovalNeedsOwner -State $state -PRNumber $PRNumber) -FollowUps @(Get-ApprovalFollowUps -State $state -PRNumber $PRNumber))
        }
    }
    return $sha
}

# Local CI (#314): runs ci.yml's jobs here instead of reading GitHub's check runs,
# posts the result, and throws when a job failed. A pass always ends in the owner's
# hold — nothing merges on local CI alone.
function Invoke-ShipLocalCI {
    param([int]$IssueNumber, [int]$PRNumber, [string]$Sha)
    Write-Log "  Running CI locally (KANBAN_LOCAL_CI) on PR #$PRNumber at $Sha..." -Color DarkGray
    $report = Get-LocalCIReport -Rows @(Invoke-LocalCI) -Sha $Sha
    Add-Comment -Number $IssueNumber -Body $report.Body
    if (-not $report.Passed) { throw "CI checks failed for PR #${PRNumber}: $($report.Label)" }
}

# The verdict on -Sha once it is green or failed, or the last one at the ceiling.
# An empty or partial answer — the checks of a fresh push take seconds to appear —
# means ask again, up to one ceiling counted from the push. So does a failed read, unless
# GitHub refuses this run's sign-in (HTTP 401, Test-SignInRefused): no later read can
# answer then, so the wait ends at once on read_failed (#703).
function Get-ShipCheckVerdict {
    param([int]$PRNumber, [string]$Sha, [long[]]$SupersededJobIds = @())
    $required = @((Get-OrchestratorContext).RequiredChecks)
    if ($required.Count -eq 0) { throw 'RequiredChecks in .github/orchestrator/lib/Config.ps1 is empty.' }
    Write-Log "  Waiting for the required checks ($($required -join ', ')) on $Sha (PR #$PRNumber)..." -Color DarkGray

    $pollSec  = $OrchestratorConfig.RequiredChecksPollSeconds
    $deadline = (Get-Date).AddSeconds($OrchestratorConfig.RequiredChecksTimeoutSeconds)
    while ($true) {
        $read = Get-CommitCheckRuns -Sha $Sha
        if ($read.Failed) {
            if (Test-SignInRefused -Token "$env:GH_TOKEN") {
                Stop-Stage -Outcome read_failed -Message "Could not read the required checks of PR #$PRNumber on ${Sha}: GitHub no longer accepts this run's sign-in (HTTP 401)."
            }
            Write-Log "  ⚠️ Could not read the jobs of $Sha — asking again." -Color Yellow
        }
        $verdict = Get-CheckVerdict -RequiredNames $required -CheckRuns $read.Jobs -Sha $Sha `
            -SupersededJobIds $SupersededJobIds
        if ($verdict.State -in @('green', 'failed') -or (Get-Date) -ge $deadline) { return $verdict }
        $waiting = @($verdict.Missing) + @($verdict.Pending)
        Write-Log "  CI on ${Sha}: waiting for $($waiting -join ', ') — asking again in ${pollSec}s..." -Color DarkGray
        Start-Sleep -Seconds $pollSec
    }
}

# Posts the failed required checks with their log tails and throws. The log tail is
# what lets the next attempt fix the failure rather than guess.
function Add-RemoteCIFailure {
    param([int]$IssueNumber, [int]$PRNumber, [string]$Sha, [object]$Verdict)
    $logs = Get-FailedJobLogs -CheckRuns $Verdict.FailedRuns
    Add-Comment -Number $IssueNumber -Body (Format-RemoteCIFailure -Failed $Verdict.Failed -Sha $Sha -Logs $logs)
    $state = Get-IssueState -IssueNumber $IssueNumber
    if ($state) { Set-PlanningState -IssueNumber $IssueNumber -State (Update-CICarrier -State $state -Field ci_failed_sha -Sha $Sha) }
    throw "CI checks failed for PR #${PRNumber}: $($Verdict.Failed -join ', ')"
}

# One POST per distinct failed workflow run to the re-run-failed-jobs endpoint. $false
# on the first failure, never retried.
function Invoke-CIRerunRequest {
    param([object[]]$FailedRuns)
    foreach ($runId in @($FailedRuns | ForEach-Object { "$($_.run_id)" } | Where-Object { $_ } | Select-Object -Unique)) {
        gh api --method POST "repos/$KanbanRepo/actions/runs/$runId/rerun-failed-jobs" 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Log "  ⚠️ Could not re-run the failed jobs of run $runId." -Color Yellow
            return $false
        }
    }
    return $true
}

# Posts the required checks that did not pass within the ceiling and throws.
function Add-CITimeout {
    param([int]$IssueNumber, [int]$PRNumber, [string]$Sha, [object]$Verdict)
    $timeoutSec = $OrchestratorConfig.RequiredChecksTimeoutSeconds
    $report = Get-CITimeoutReport -Missing $Verdict.Missing -Pending $Verdict.Pending -TimeoutSec $timeoutSec -Sha $Sha
    Add-Comment -Number $IssueNumber -Body $report.Body
    throw "Required checks did not pass on $Sha within ${timeoutSec}s for PR #${PRNumber}: $($report.Names -join ', ')"
}

# Green only when every required name has passed on -Sha (Get-CheckVerdict); there
# is no path that merges without the required checks.
function Invoke-ShipRequiredChecks {
    param([int]$IssueNumber, [int]$PRNumber, [string]$Sha)
    $verdict = Get-ShipCheckVerdict -PRNumber $PRNumber -Sha $Sha
    if ($verdict.State -eq 'failed') {
        $state = Get-IssueState -IssueNumber $IssueNumber
        $decision = Get-CIRerunDecision -Sha $Sha -ReportedSha "$($state.ci_failed_sha)" -RerunSha "$($state.ci_rerun_sha)"
        if ($decision -ne 'rerun') {
            Add-RemoteCIFailure -IssueNumber $IssueNumber -PRNumber $PRNumber -Sha $Sha -Verdict $verdict
        }
        # The marker is written first, so a lost runner never re-runs the commit twice.
        Set-PlanningState -IssueNumber $IssueNumber -State (Update-CICarrier -State $state -Field ci_rerun_sha -Sha $Sha)
        Add-Comment -Number $IssueNumber -Body (Format-CIRerunComment -Jobs $verdict.Failed -Sha $Sha)
        if (-not (Invoke-CIRerunRequest -FailedRuns $verdict.FailedRuns)) {
            Add-RemoteCIFailure -IssueNumber $IssueNumber -PRNumber $PRNumber -Sha $Sha -Verdict $verdict
        }
        $superseded = @($verdict.FailedRuns | ForEach-Object { [long]$_.id })
        $verdict = Get-ShipCheckVerdict -PRNumber $PRNumber -Sha $Sha -SupersededJobIds $superseded
    }
    switch ($verdict.State) {
        'failed' { Add-RemoteCIFailure -IssueNumber $IssueNumber -PRNumber $PRNumber -Sha $Sha -Verdict $verdict }
        'green'  { Write-Log "  CI green on $Sha ✅" -Color Green }
        default  { Add-CITimeout -IssueNumber $IssueNumber -PRNumber $PRNumber -Sha $Sha -Verdict $verdict }
    }
}

# The human-approval hold, decided from the actual diff once CI is green
# (Get-HoldDecision). A held PR is released to the owner (#377): ready is the PR to
# merge. It never merges it and never enables auto-merge — only the owner merges a
# held PR. The issue goes to human:approval through the owner hand-over
# (Submit-OwnerHandover): the hold comment, then the hold record, then the label last
# — Test-ShipAlreadyHeld needs both, so a label that cannot move leaves the hold
# unrecognised and the next ship announces it again. The owner can also add the label
# by hand to hold any issue. The diffstat is read only on the hold path, and only when
# files are held — the owner is about to read that list and decide on it. Returns
# $true when it held.
# Everything the decision needs is read before any write: the merge mode this run started
# with, the changed files, the default branch's CODEOWNERS (never the PR's own, which could
# drop its hold) and, when it changed, the project manifest. A read that fails decides nothing
# (read_failed). Holding before the merge is tried is also what keeps a code-owned path from
# ending at agent:failed: GitHub would refuse that merge. Plan and the commit step warn from
# the same classification (Get-PathHold).
function Invoke-ShipHold {
    param([int]$IssueNumber, [int]$PRNumber, [string]$Sha, [bool]$LocalCi)
    $mode    = Read-MergeMode
    $changed = @(Get-PRPath -PRNumber $PRNumber)
    $facts   = @{
        Mode     = $mode
        Paths    = @(Get-PathHold -Paths $changed -Mode $mode.Mode -CodeOwners (Read-RepositoryFile -Path '.github/CODEOWNERS' -Ref $KanbanDefaultBranch))
        Manifest = Read-ManifestChange -Paths $changed -Sha $Sha
    }
    $state  = Get-IssueState -IssueNumber $IssueNumber
    $labels = @(Get-IssueLabel -IssueNumber $IssueNumber)
    $facts.NeedsOwner = @(Get-ApprovalNeedsOwner -State $state -PRNumber $PRNumber)
    $decision = Get-HoldDecision @facts -Labels $labels -State $state -LocalCi $LocalCi
    if (-not $decision.Hold) { return $false }

    $null = Set-PRReady -PRNumber $PRNumber
    $stat = if ($decision.Reasons -contains 'files') { Get-PRDiffstat -PRNumber $PRNumber } else { @{} }
    $hold = if ($state) { New-HoldRecordState -State $state -PRNumber $PRNumber -Sha $Sha -Now (Get-Date) } else { $null }
    if (-not $hold) {
        Write-Log "  ⚠️ Could not load planning state for #${IssueNumber} — the hold is not recorded, so a repeated ship announces it again." -Color Yellow
    }
    Submit-OwnerHandover -IssueNumber $IssueNumber -Label 'human:approval' -State $hold `
        -Body (Format-HoldComment @facts -PRNumber $PRNumber -Sha $Sha -Reasons $decision.Reasons -Diffstat $stat)
    Write-Log "⏸ Issue #$IssueNumber held for human approval — merge mode $($mode.Mode); $($decision.Reasons -join ', ')." -Color Yellow
    return $true
}

# Squash-merges the PR, deletes its branch and ships the issue. GitHub refuses to
# merge a draft (#377), so the PR is marked ready first.
function Invoke-ShipMerge {
    param([int]$IssueNumber, [int]$PRNumber)
    $null = Set-PRReady -PRNumber $PRNumber
    gh pr merge $PRNumber --squash --delete-branch 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "gh pr merge failed for PR #$PRNumber" }
    Complete-Ship -IssueNumber $IssueNumber -PRNumber $PRNumber -How 'squash-merged'
}

# Composing edge: runs the ship phases in order. The hold is decided once CI is
# green and lives here, not in the orchestrator, because a manual stage=ship calls
# Invoke-Ship directly. -Force skips the already-held check and the hold, for a
# deliberate merge from a local session. $true merged; $false held or already held.
function Invoke-Ship {
    param([int]$IssueNumber = 0, [int]$PRNumber = 0, [switch]$Force)

    if ($IssueNumber -eq 0) { $IssueNumber = Get-CurrentIssueNumber }
    if ($PRNumber -eq 0) { $PRNumber = Resolve-ShipPR }

    Write-Log "▶ Merge — issue #$IssueNumber / PR #$PRNumber" -Color Cyan

    if (-not $Force -and (Test-ShipAlreadyHeld -IssueNumber $IssueNumber -PRNumber $PRNumber)) {
        Write-Log "⏸ Issue #$IssueNumber already held for human approval — nothing to do." -Color DarkGray
        return $false
    }

    $sha = Invoke-ShipBranchUpdate -IssueNumber $IssueNumber -PRNumber $PRNumber

    $localCi = Test-LocalCI
    if ($localCi) {
        Invoke-ShipLocalCI -IssueNumber $IssueNumber -PRNumber $PRNumber -Sha $sha
    } else {
        Invoke-ShipRequiredChecks -IssueNumber $IssueNumber -PRNumber $PRNumber -Sha $sha
    }

    if (-not $Force -and (Invoke-ShipHold -IssueNumber $IssueNumber -PRNumber $PRNumber -Sha $sha -LocalCi $localCi)) {
        return $false
    }

    Invoke-ShipMerge -IssueNumber $IssueNumber -PRNumber $PRNumber
    return $true
}

# The merge step again for a build that outlasted its sign-in after its review approved
# commit -Sha of PR -PRNumber (#703): the drain runs it with -Token, the second sign-in,
# which git uses too, over the credential actions/checkout stored. It starts from the
# commit GitHub holds: a merge of the default branch the refused sign-in could not push is
# dropped and made again. A branch that moved past -Sha is not approved, so it throws.
# Then Invoke-Ship as in any round, its hold and required checks included, and its answer.
function Invoke-OutlastedShip {
    param(
        [Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][int]$PRNumber,
        [Parameter(Mandatory)][string]$Branch, [Parameter(Mandatory)][string]$Sha, [Parameter(Mandatory)][string]$Token
    )
    $credential = Set-GitCredential -Token $Token
    try {
        $out = git fetch --quiet origin "+refs/heads/${Branch}:refs/remotes/origin/${Branch}" 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { Stop-Stage -Outcome read_failed -Message "Could not fetch $Branch from origin:`n$($out.Trim())" }
        $head = "$(git rev-parse "refs/remotes/origin/$Branch" 2>$null)".Trim()
        if ($head -ne $Sha) { throw "$Branch moved from the approved commit $Sha to $head — nothing was merged." }
        $out = git checkout --quiet -B $Branch "refs/remotes/origin/$Branch" 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { throw "git checkout of $Branch failed:`n$($out.Trim())" }
        return Invoke-Ship -IssueNumber $IssueNumber -PRNumber $PRNumber
    } finally {
        Restore-GitCredential -Saved $credential
    }
}

# ── After the merge ───────────────────────────────────────────────────────────
# Shared by the orchestrator's own merge and the owner's merge of a held PR: the issue
# reaches agent:shipped and gets its signal comment, then the follow-ups its last
# implement attempt and the review's approval proposed are opened (Open-FollowUps, #536, #752) — so a PR the owner
# merges by hand gets its follow-ups too, and one that never merges gets none. A
# follow-up that cannot be opened never un-ships the issue. Ship makes no
# commit, push or branch switch after the merge: knowledge reaches the default branch
# only inside the reviewed PR (#349), and returning to a clean default branch is the
# orchestrator's final cleanup and New-FeatureBranch's job.
function Complete-Ship {
    param([int]$IssueNumber, [int]$PRNumber, [string]$How)

    Set-AgentState -IssueNumber $IssueNumber -Label 'agent:shipped'
    Add-Comment -Number $IssueNumber -Body "🤖✅ Merged`n`nPR #$PRNumber $How. Issue closed."
    try {
        $null = Open-FollowUps -IssueNumber $IssueNumber -PRNumber $PRNumber
    } catch {
        Write-Log "  ⚠️ Could not open the follow-ups of #${IssueNumber}: $_" -Color Yellow
    }

    Write-Log "✅ Merged PR #$PRNumber — issue #$IssueNumber complete." -Color Green
}

# Reconciles the issue after ANY PR on a feature/{n}-* branch closes (orchestrator.yml, on the
# PR's closed event) — a held PR the owner merged, a PR merged directly outside the
# orchestrator (gh pr merge, bypassing Invoke-Ship), or one closed unmerged. This is the
# single deterministic backstop: whatever merged the PR, the issue must still reach
# agent:shipped / Shipped. Merged: ships it. Closed unmerged: agent:failed at review,
# so the owner's comment saying what should change starts the next attempt (Restart-FailedIssue)
# — unless the issue is closed, which then keeps the closed-without-merge shape (Complete-ClosedIssue).
#
# The only skip is an issue already agent:shipped. That is not a "was this held" check
# — it is an idempotency guard against the race with Invoke-Ship's own in-process
# Complete-Ship call, which runs synchronously right after its own `gh pr merge` and in
# practice always wins: this handler's job has to cold-start (checkout, install uv)
# before it ever reads a label. Whichever path gets there first
# wins; the other is a no-op. agent:failed is deliberately NOT a skip condition (#266):
# issues #223/#251/#256 all reached agent:failed from the orchestrator's own blocked
# attempts, were then fixed hands-on and merged on the matching branch — exactly the
# case this handler exists to catch. Treating agent:failed as terminal left all three
# stuck, because the merge that should have shipped them saw the stale failed label and
# skipped.
# What a closed feature-branch PR means for its issue — a pure function: 'ship' when
# it merged, 'closed' when the issue is already closed (-IssueClose, read only for an
# unmerged PR), otherwise 'failed'.
function Get-ClosedPROutcome {
    param([bool]$Merged, [object]$IssueClose)
    if ($Merged) { return 'ship' }
    if ($null -ne $IssueClose -and $IssueClose.state -eq 'closed') { return 'closed' }
    return 'failed'
}

function Complete-HeldPR {
    param([int]$PRNumber, [string]$Branch, [bool]$Merged)

    # The branch rule only (Get-BranchIssue): the pull request is closed by now.
    $issue = Get-BranchIssue -Branch $Branch
    if ($issue -eq 0) { return }
    if (Test-IssueShipped -IssueNumber $issue) {
        Write-Log "PR #$PRNumber closed; issue #$issue already shipped — nothing to do." -Color DarkGray
        return
    }

    # The issue's close state is read only for an unmerged PR. An issue the owner
    # already closed has no next attempt: no agent:failed and no retry comment, which
    # could never route on a closed issue (#522).
    $close = if ($Merged) { $null } else { Get-IssueClose -IssueNumber $issue }
    switch (Get-ClosedPROutcome -Merged $Merged -IssueClose $close) {
        'ship' {
            Complete-Ship -IssueNumber $issue -PRNumber $PRNumber -How 'merged'
        }
        'closed' {
            $null = Complete-ClosedIssue -IssueNumber $issue
            Write-Log "PR #$PRNumber closed unmerged; issue #$issue is closed — left without a state label." -Color DarkGray
        }
        default {
            # Label first, the one agent:failed outside the owner hand-over (#655): the
            # owner closed the PR, so they know, and their next comment must restart it.
            $state = Get-IssueState -IssueNumber $issue
            if ($state) {
                Set-PlanningState -IssueNumber $issue -State (Update-FailedState -State $state -FailedAt 'review' -Reason "PR #$PRNumber was closed without merging.")
            }
            Set-AgentState -IssueNumber $issue -Label 'agent:failed'
            Add-Comment -Number $issue -Body ("🤖⏸ PR #$PRNumber closed without merging`n`n" +
                'Comment on this issue with what should change; the next attempt starts from your comment.')
            Write-Log "⏸ Issue #$issue — PR #$PRNumber closed unmerged; waiting on the owner's comment." -Color Yellow
        }
    }
}

# ── Held pull requests after a merge (#374) ───────────────────────────────────
# A merge can make a PR held for the owner (human:approval) conflict, and GitHub then
# refuses its merge. Run after every merged feature-branch PR (orchestrator.yml conflict-rounds
# job, whoever merged it): every other open same-repo feature/{n}-* PR whose issue is
# at human:approval is probed (Test-BranchConflict), and each one that conflicts gets
# a round — agent:backlog (the hold moves into the carrier as approval_required, so
# ship holds it again) and one signal comment naming the merge. The agent:backlog label
# event starts the implement run; no separate dispatch is made. A pending run in the
# one implement queue can be replaced by a newer one, and an issue left at
# agent:backlog is what the drain at the end of every implement run picks up again, so
# a cancelled round is never lost (#518). The round settles the conflict as any attempt
# does. A clean PR is not touched. The label is the only idempotency: a repeated check
# sees agent:backlog and skips the issue, so one conflict never starts two rounds.
# Returns one row per held PR examined: IssueNumber, PRNumber, Conflicts, RoundStarted
# (the round's label was set).
# Whether a held PR is examined for a conflict round — a pure function, asked once
# per fact as the edge reads it, so each read happens only when the facts before it
# pass: a same-repo PR other than the merged one, whose branch names an issue
# (-IssueNumber, 0 when none), and whose only state label is human:approval
# (-Labels). A fact not passed yet is not judged.
function Test-ConflictRoundCandidate {
    param([object]$PR, [int]$MergedPR, [int]$IssueNumber, [object[]]$Labels)
    if ($PR.number -eq $MergedPR -or $PR.isCrossRepository) { return $false }
    if ($PSBoundParameters.ContainsKey('IssueNumber') -and $IssueNumber -eq 0) { return $false }
    if ($PSBoundParameters.ContainsKey('Labels')) {
        $stateLabel = @($Labels | Where-Object { $StateLabels.Contains($_) })
        if (($stateLabel -join ',') -ne 'human:approval') { return $false }
    }
    return $true
}

# The '🤖⚠️ Merge conflict after PR #… merged' body of a conflict round.
function Format-ConflictRoundComment {
    param([int]$MergedPR, [int]$PRNumber, [string]$HeadBranch, [string]$DefaultBranch)
    return ("🤖⚠️ Merge conflict after PR #$MergedPR merged — a round is starting`n`n" +
        "PR #$PRNumber now conflicts with ``$DefaultBranch``. The agent merges ``$DefaultBranch`` " +
        "into ``$HeadBranch`` and settles the conflict; the PR is then held for you again, or the " +
        "files it could not settle are named here.")
}

function Start-ConflictRounds {
    param([Parameter(Mandatory)][int]$MergedPR)

    $raw = gh pr list --repo $KanbanRepo --state open --limit 200 --json number,headRefName,isCrossRepository 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Could not list the open pull requests:`n$($raw.Trim())" }

    foreach ($pr in @($raw | ConvertFrom-Json)) {
        if (-not (Test-ConflictRoundCandidate -PR $pr -MergedPR $MergedPR)) { continue }
        $issue = Get-BranchIssue -Branch $pr.headRefName
        if (-not (Test-ConflictRoundCandidate -PR $pr -MergedPR $MergedPR -IssueNumber $issue)) { continue }
        $labels = @(Get-IssueLabel -IssueNumber $issue)
        if (-not (Test-ConflictRoundCandidate -PR $pr -MergedPR $MergedPR -IssueNumber $issue -Labels $labels)) { continue }

        # One PR that cannot be probed (e.g. opened after this job fetched) does not
        # stop the check for the others; the next merge checks it again.
        try {
            $conflicts = Test-BranchConflict -Branch $pr.headRefName
        } catch {
            Write-Log "  ⚠️ PR #$($pr.number) (issue #$issue) skipped: $($_.Exception.Message)" -Color Yellow
            continue
        }
        $started   = $false
        if ($conflicts) {
            # Label first: a check that runs while this round does skips the issue.
            Set-AgentState -IssueNumber $issue -Label 'agent:backlog'
            Add-Comment -Number $issue -Body (Format-ConflictRoundComment -MergedPR $MergedPR -PRNumber $pr.number `
                -HeadBranch $pr.headRefName -DefaultBranch $KanbanDefaultBranch)
            $started = Test-HasLabel -Labels @(Get-IssueLabel -IssueNumber $issue) -Label 'agent:backlog'
            Write-Log "  PR #$($pr.number) (issue #$issue) conflicts after PR #$MergedPR — round started: $started." -Color Yellow
        } else {
            Write-Log "  PR #$($pr.number) (issue #$issue) still merges cleanly." -Color DarkGray
        }
        [pscustomobject]@{ IssueNumber = $issue; PRNumber = [int]$pr.number; Conflicts = $conflicts; RoundStarted = $started }
    }
}
