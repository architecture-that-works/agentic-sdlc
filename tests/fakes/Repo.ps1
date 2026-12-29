#Requires -Version 7.0
<#
    Repo.ps1 — a temporary git repository with a remote, for one journey.

    New-FakeRepo gives a journey a working tree and a bare repository as its `origin`,
    holding the files the journey starts from, committed on the default branch and
    pushed. git runs for real, so a test reads what was pushed by asking the remote
    (Get-RemoteBranches, Get-RemoteCommits, Get-RemoteFiles). It then makes the
    working tree the orchestrator's: the current location, and the folder of its log
    and lock files, so nothing a journey does reaches this repository's own clone —
    the orchestrator resets the working tree to origin when it finishes.

    Each distinct starting repository — the files, the branch, whether this
    repository's own files are in it (-Template), and of which commit (-TemplateCommit;
    without it, as they are on disk) — is built once per process, as an
    original; every call copies that original's working tree and bare remote into a
    folder of its own and points the copy's `origin` at the copy's remote, so no test
    sees another's commits, branches, logs or lock. The originals are removed when the
    process that built them exits (an exit hook of this file); $global:FakeRepoBuilds
    counts the builds per starting repository.

    The working tree holds a stand-in for the full test command
    (.github/orchestrator/test.ps1): the implement stage runs that command in the tree it
    verifies, and a journey decides what it reports (-TestExit, one exit code per run,
    the last one repeating: @(1, 0) fails the first verification and passes the next)
    instead of running this repository's whole suite inside its own test. The stand-in
    reads the exit codes from the copy's root, beside the working tree, so its text is
    the same in every original and copy. Install-FakeTestCommand runs it in the test's
    own process; a journey that leaves it out runs it in a PowerShell process of its
    own, as the implement stage starts it.

    Copy-RepositoryFiles puts this repository's own files in a working tree, as GitHub
    does for a repository created from the template (New-FakeRepo -Template does so in
    the original); Save-FakeRepoWork commits the tree. Write-RepositoryFiles is the one
    copy of those files, from disk or from a commit, and leaves this repository's own clone
    as it is: no ref, worktree or index change.
    New-GeneratedRemote makes the bare remote of a repository the fake GitHub generates
    from a template: the template's default branch as one commit.

    Someone else's work reaches the remote with Push-RemoteCommit (a commit on the
    default branch, or on a feature branch), from a clone of its own. Push-RepositoryFiles
    pushes this repository's files as they are on disk the same way, as one commit that
    replaces the branch's whole tree. Sync-FakeRepo fetches every branch into the working
    tree, as a workflow's full checkout does.

    uv commands the stages run in the working tree (the questioning's schema check, ruff)
    use this project's environment (UV_PROJECT).

    Remove-FakeRepo puts everything back and deletes the folder.

    Dot-sourced by the journeys; no top-level param().
#>

# git by its full path: called by its name, PowerShell looks through every folder of PATH on
# each call, about 10 ms of CPU that thousands of calls add up to. It is the same git.
$gitCommand = Get-Command git -CommandType Application -TotalCount 1 -ErrorAction SilentlyContinue
if ($gitCommand) { Set-Alias -Name git -Value $gitCommand.Source -Scope Global }

function New-FakeRepo {
    param(
        [hashtable]$Files = @{ 'README.md' = "# Sandbox`n" },
        [int[]]$TestExit = @(0),
        [string]$Branch = 'main',
        # This repository's own files committed over -Files, as in a repository created
        # from the template (Copy-RepositoryFiles), pushed.
        [switch]$Template,
        # With -Template: the files of this commit of this repository, not those on disk.
        [string]$TemplateCommit = ''
    )
    $module = Get-Module Orchestrator
    if (-not $module) { throw 'New-FakeRepo: import the Orchestrator module first.' }
    $projectRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).ProviderPath

    $original = Get-FakeRepoOriginal -Files $Files -Branch $Branch -Template:$Template -TemplateCommit $TemplateCommit
    $root   = Join-Path ([System.IO.Path]::GetTempPath()) "journey-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
    $work   = Join-Path $root 'work'
    $remote = Join-Path $root 'remote.git'
    Copy-FakeRepoTree -From (Join-Path $original 'work') -To $work
    Copy-FakeRepoTree -From (Join-Path $original 'remote.git') -To $remote
    $out = & git -C $work remote set-url origin $remote 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git remote set-url in the copy failed: $($out | Out-String)" }

    # The exit codes, one per run, wait outside the working tree, in the copy's root
    # where the stand-in reads them; the last code repeats.
    Set-Content -LiteralPath (Join-Path $root 'test-exits.txt') -Value @($TestExit | ForEach-Object { "$_" }) -Encoding utf8NoBOM

    $saved = & $module { @{ Log = $KanbanLogFile; Lock = $OrchestratorLockFile } }
    $logs  = Join-Path $root 'logs'
    & $module { param($Log, $Lock) $script:KanbanLogFile = $Log; $script:OrchestratorLockFile = $Lock } `
        (Join-Path $logs 'kanban.log') (Join-Path $logs 'orchestrator.lock')

    $repo = [pscustomobject]@{
        Root        = $root
        Work        = $work
        Remote      = $remote
        Branch      = $Branch
        Saved       = $saved
        UvProject   = $env:UV_PROJECT
    }
    $env:UV_PROJECT = $projectRoot
    Push-Location -LiteralPath $work
    return $repo
}

function Remove-FakeRepo {
    param([Parameter(Mandatory)]$Repo)
    Pop-Location
    $env:UV_PROJECT = $Repo.UvProject
    $module = Get-Module Orchestrator
    if ($module) {
        & $module { param($Log, $Lock) $script:KanbanLogFile = $Log; $script:OrchestratorLockFile = $Lock } $Repo.Saved.Log $Repo.Saved.Lock
    }
    Remove-Item -LiteralPath $Repo.Root -Recurse -Force -ErrorAction SilentlyContinue
}

# The stand-in for the full test command, committed at .github/orchestrator/test.ps1 in
# every starting repository: it prints a pytest line, a failure line when its code is not
# 0, a Pester line, and exits with the next code of test-exits.txt in the repository's
# root (three folders up from its own), the last code repeating.
function Get-FakeTestCommandText {
    return @'
#Requires -Version 7.0
# Stand-in for the full test command in a journey's repository (tests/fakes/Repo.ps1).
$exits = Join-Path $PSScriptRoot '../../../test-exits.txt'
$codes = @(Get-Content -LiteralPath $exits | Where-Object { $_.Trim() })
$code  = [int]$codes[0]
if ($codes.Count -gt 1) { Set-Content -LiteralPath $exits -Value $codes[1..($codes.Count - 1)] }
Write-Output "pytest  $(if ($code -eq 0) { 'passed' } else { 'failed' })  0.1s"
if ($code -ne 0) { Write-Output 'FAILED tests/app/test_main.py::test_greeting - AssertionError: the greeting names nobody' }
Write-Output 'Pester  passed  0.1s  line coverage 0.0% of .github/orchestrator/'
exit $code
'@
}

# The key of a starting repository: its files (paths and contents), its branch, whether
# this repository's own files are in it, and of which commit ('' for those on disk). The exit codes are not part of it.
function Get-FakeRepoKey {
    param([hashtable]$Files, [string]$Branch, [switch]$Template, [string]$TemplateCommit = '')
    $text = [System.Text.StringBuilder]::new()
    [string[]]$paths = @($Files.Keys)
    [System.Array]::Sort($paths, [System.StringComparer]::Ordinal)
    foreach ($path in $paths) {
        $null = $text.Append("$path`0$($Files[$path])`0")
    }
    $null = $text.Append("branch=$Branch`0template=$([bool]$Template)`0commit=$TemplateCommit")
    $hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($text.ToString()))
    return [System.Convert]::ToHexString($hash).Substring(0, 16).ToLowerInvariant()
}

# The original of a starting repository, built on its first use in this process — a
# working tree with the files (and the stand-in) committed on -Branch, pushed to a bare
# remote beside it — and its folder on every later use. The first original of a process
# registers the exit hook that removes them all.
function Get-FakeRepoOriginal {
    param([hashtable]$Files, [string]$Branch, [switch]$Template, [string]$TemplateCommit = '')
    if ($null -eq $global:FakeRepoOriginals) {
        $parent = Join-Path ([System.IO.Path]::GetTempPath()) "journey-originals-$PID"
        # An earlier process with the same id may have died before its hook ran.
        Remove-Item -LiteralPath $parent -Recurse -Force -ErrorAction SilentlyContinue
        $global:FakeRepoOriginals = @{}
        $global:FakeRepoOriginalsRoot = $parent
        # The folder is written into the action's text: an exit action sees no $Event data.
        # It may only use the Core and Utility cmdlets, so .NET deletes the folder.
        $action = @'
try {
    $path = '__PARENT__'
    if ([System.IO.Directory]::Exists($path)) {
        foreach ($file in [System.IO.Directory]::GetFiles($path, '*', [System.IO.SearchOption]::AllDirectories)) {
            [System.IO.File]::SetAttributes($file, [System.IO.FileAttributes]::Normal)   # git's read-only objects
        }
        [System.IO.Directory]::Delete($path, $true)
    }
} catch { }
'@.Replace('__PARENT__', $parent.Replace("'", "''"))
        $null = Register-EngineEvent -SourceIdentifier PowerShell.Exiting -SupportEvent -Action ([scriptblock]::Create($action))
    }
    if ($null -eq $global:FakeRepoBuilds) { $global:FakeRepoBuilds = @{} }
    $key = Get-FakeRepoKey -Files $Files -Branch $Branch -Template:$Template -TemplateCommit $TemplateCommit
    $known = $global:FakeRepoOriginals[$key]
    if ($known -and (Test-Path -LiteralPath $known)) { return $known }

    $root   = Join-Path $global:FakeRepoOriginalsRoot $key
    $work   = Join-Path $root 'work'
    $remote = Join-Path $root 'remote.git'
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    $null = New-Item -ItemType Directory -Force -Path $work, $remote
    $all = @{} + $Files
    $all['.github/orchestrator/test.ps1'] = Get-FakeTestCommandText
    foreach ($path in $all.Keys) {
        $full = Join-Path $work $path
        $null = New-Item -ItemType Directory -Force -Path (Split-Path $full)
        Set-Content -LiteralPath $full -Value $all[$path] -Encoding utf8NoBOM -NoNewline
    }

    $git = {
        param([string]$Dir, [string[]]$GitArgs)
        $out = & git -C $Dir @GitArgs 2>&1
        if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') failed in ${Dir}: $($out | Out-String)" }
    }
    & $git $remote @('init', '--quiet', '--bare', '-b', $Branch)
    & $git $work @('init', '--quiet', '-b', $Branch)
    # Both repositories get an identity: the fake GitHub's squash merge runs
    # `git commit-tree` in the bare remote, and a runner may have no global identity.
    foreach ($dir in @($work, $remote)) {
        & $git $dir @('config', 'user.name', 'Journey')
        & $git $dir @('config', 'user.email', 'journey@example.invalid')
        & $git $dir @('config', 'commit.gpgsign', 'false')
    }
    & $git $work @('add', '-A')
    & $git $work @('commit', '--quiet', '-m', 'chore: start')
    & $git $work @('remote', 'add', 'origin', $remote)
    & $git $work @('push', '--quiet', '-u', 'origin', $Branch)
    & $git $work @('remote', 'set-head', 'origin', $Branch)
    if ($Template) {
        $null = Copy-RepositoryFiles -Repo ([pscustomobject]@{ Work = $work }) -Commit $TemplateCommit
        & $git $work @('push', '--quiet', 'origin', $Branch)
    }

    $global:FakeRepoOriginals[$key] = $root
    $global:FakeRepoBuilds[$key] = 1 + [int]$global:FakeRepoBuilds[$key]
    return $root
}

# Copies the folder -From, everything in it (git's own folder included), to -To.
function Copy-FakeRepoTree {
    param([Parameter(Mandatory)][string]$From, [Parameter(Mandatory)][string]$To)
    $null = [System.IO.Directory]::CreateDirectory($To)
    $all = [System.IO.SearchOption]::AllDirectories
    foreach ($dir in [System.IO.Directory]::GetDirectories($From, '*', $all)) {
        $null = [System.IO.Directory]::CreateDirectory((Join-Path $To ([System.IO.Path]::GetRelativePath($From, $dir))))
    }
    foreach ($file in [System.IO.Directory]::GetFiles($From, '*', $all)) {
        [System.IO.File]::Copy($file, (Join-Path $To ([System.IO.Path]::GetRelativePath($From, $file))))
    }
}

# Runs the stand-in for the full test command inside the test's own process, for the
# current Pester block: the implement stage's `pwsh -NoProfile -File
# .github/orchestrator/test.ps1` runs the committed stand-in of the working tree it is
# in with the call operator, its output returned and its exit code in $LASTEXITCODE.
# Any other pwsh call starts the real process, and so does that one once
# $global:FakeTestCommandInProcess is false (a later Start-Journey -RealTestProcess in the
# same Pester block). $global:FakeTestCommandRuns counts the runs, and
# $global:FakeTestCommandWithheld holds each withheld secret a run found in its environment.
function Install-FakeTestCommand {
    $global:FakeTestCommandInProcess = $true
    $global:FakeTestCommandWithheld  = [System.Collections.Generic.List[string]]::new()
    Mock pwsh -ModuleName Orchestrator -ParameterFilter {
        $global:FakeTestCommandInProcess -and "$args" -eq '-NoProfile -File .github/orchestrator/test.ps1'
    } -MockWith {
        $global:FakeTestCommandRuns = 1 + [int]$global:FakeTestCommandRuns
        foreach ($name in Get-OrchestratorSecretNames -Withheld) {
            if (Test-Path -LiteralPath "Env:$name") { $global:FakeTestCommandWithheld.Add($name) }
        }
        $global:LASTEXITCODE = 0
        & (Join-Path (Get-Location).ProviderPath '.github/orchestrator/test.ps1') 2>&1
        $global:LASTEXITCODE = $LASTEXITCODE
    }
}

# Pushes one commit to -Branch on the remote, made in a clone of its own so the
# orchestrator's working tree is not touched: -Change, given the clone's folder, edits the
# files. A branch the remote does not have starts from the default branch. Returns the new
# commit's sha.
function Push-CloneCommit {
    param(
        [Parameter(Mandatory)]$Repo,
        [Parameter(Mandatory)][string]$Branch,
        [Parameter(Mandatory)][string]$Message,
        [Parameter(Mandatory)][scriptblock]$Change
    )
    $clone = Join-Path $Repo.Root "other-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $git = {
        param([string[]]$GitArgs)
        $out = & git -C $clone @GitArgs 2>&1
        if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') failed in ${clone}: $($out | Out-String)" }
        return @($out | ForEach-Object { "$_" })
    }
    try {
        $out = & git clone --quiet $Repo.Remote $clone 2>&1
        if ($LASTEXITCODE -ne 0) { throw "git clone of the fake remote failed: $($out | Out-String)" }
        & $git @('config', 'user.name', 'Someone Else') | Out-Null
        & $git @('config', 'user.email', 'someone@example.invalid') | Out-Null
        & $git @('config', 'commit.gpgsign', 'false') | Out-Null
        $exists = @(& $git @('ls-remote', '--heads', 'origin', $Branch)).Count -gt 0
        $start  = if ($exists) { "origin/$Branch" } else { "origin/$($Repo.Branch)" }
        & $git @('checkout', '--quiet', '-B', $Branch, $start) | Out-Null
        $null = & $Change $clone
        & $git @('add', '-A') | Out-Null
        & $git @('commit', '--quiet', '-m', $Message) | Out-Null
        & $git @('push', '--quiet', 'origin', "HEAD:refs/heads/$Branch") | Out-Null
        return @(& $git @('rev-parse', 'HEAD'))[0]
    } finally {
        Remove-Item -LiteralPath $clone -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Pushes one commit to -Branch on the remote — someone else's work. -Files
# @{ path = content } ($null content deletes the file). Returns the new commit's sha.
function Push-RemoteCommit {
    param(
        [Parameter(Mandatory)]$Repo,
        [Parameter(Mandatory)][hashtable]$Files,
        [string]$Branch = $Repo.Branch,
        [string]$Message = 'chore: someone else moves on'
    )
    return Push-CloneCommit -Repo $Repo -Branch $Branch -Message $Message -Change {
        param($Clone)
        foreach ($path in $Files.Keys) {
            $full = Join-Path $Clone $path
            if ($null -eq $Files[$path]) { Remove-Item -LiteralPath $full -Force; continue }
            $null = New-Item -ItemType Directory -Force -Path (Split-Path $full)
            Set-Content -LiteralPath $full -Value $Files[$path] -Encoding utf8NoBOM -NoNewline
        }
    }
}

# Pushes this repository's files, as they are on disk, to -Branch on the remote as one
# commit that replaces the branch's whole tree, so a file deleted here is deleted there.
# -Line is added to the file -AppendTo, so the commit always changes something. Returns
# the new commit's sha.
function Push-RepositoryFiles {
    param(
        [Parameter(Mandatory)]$Repo,
        [Parameter(Mandatory)][string]$Branch,
        [Parameter(Mandatory)][string]$AppendTo,
        [Parameter(Mandatory)][string]$Line,
        [string]$Message = 'chore: the files under test'
    )
    return Push-CloneCommit -Repo $Repo -Branch $Branch -Message $Message -Change {
        param($Clone)
        Get-ChildItem -LiteralPath $Clone -Force | Where-Object Name -ne '.git' | Remove-Item -Recurse -Force
        Write-RepositoryFiles -Into $Clone
        Add-Content -LiteralPath (Join-Path $Clone $AppendTo) -Value $Line -Encoding utf8NoBOM
    }
}

# Writes this repository's files into the folder -Into, over what it holds: the ones git
# tracks or would add, as they are on disk — or, with -Commit, the files of that commit,
# read through an index of their own so nothing in this repository's clone changes.
function Write-RepositoryFiles {
    param([Parameter(Mandatory)][string]$Into, [string]$Commit = '')
    $projectRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).ProviderPath
    if ($Commit) {
        $saved = $env:GIT_INDEX_FILE
        $index = Join-Path ([System.IO.Path]::GetTempPath()) "index-$([guid]::NewGuid().ToString('N'))"
        try {
            $env:GIT_INDEX_FILE = $index
            foreach ($a in @(@('read-tree', $Commit), @('checkout-index', '--all', '--force', "--prefix=$Into/"))) {
                $out = & git -C $projectRoot @a 2>&1
                if ($LASTEXITCODE -ne 0) { throw "git $($a -join ' ') failed in ${projectRoot}: $($out | Out-String)" }
            }
        } finally {
            $env:GIT_INDEX_FILE = $saved
            Remove-Item -LiteralPath $index -Force -ErrorAction SilentlyContinue
        }
        return
    }
    $files = @(git -C $projectRoot ls-files --cached --others --exclude-standard)
    if ($LASTEXITCODE -ne 0) { throw "git ls-files failed in $projectRoot" }
    foreach ($file in $files) {
        $from = Join-Path $projectRoot $file
        if (-not (Test-Path -LiteralPath $from -PathType Leaf)) { continue }   # deleted, not yet staged
        $to = Join-Path $Into $file
        $null = New-Item -ItemType Directory -Force -Path (Split-Path $to)
        Copy-Item -LiteralPath $from -Destination $to -Force
    }
}

# Copies this repository's files (Write-RepositoryFiles; -Commit: those of that commit)
# into the journey's working tree over what it holds (the stand-in test command included),
# and commits them: the files GitHub copies into a repository created from the template.
# Returns the commit's sha.
function Copy-RepositoryFiles {
    param([Parameter(Mandatory)]$Repo, [string]$Message = 'chore: created from the template', [string]$Commit = '')
    Write-RepositoryFiles -Into $Repo.Work -Commit $Commit
    return Save-FakeRepoWork -Repo $Repo -Message $Message
}

# Commits everything in the journey's working tree; returns the commit's sha.
function Save-FakeRepoWork {
    param([Parameter(Mandatory)]$Repo, [string]$Message = 'chore: change')
    $null = & git -C $Repo.Work add -A 2>&1
    $out = & git -C $Repo.Work commit --quiet --allow-empty -m $Message 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git commit in the working tree failed: $($out | Out-String)" }
    return "$(& git -C $Repo.Work rev-parse HEAD)".Trim()
}

# A bare repository at -Into holding -Branch of the bare repository -From as one commit
# with no parent: what GitHub makes when it creates a repository from a template.
# Returns its path.
function New-GeneratedRemote {
    param([Parameter(Mandatory)][string]$From, [Parameter(Mandatory)][string]$Branch, [Parameter(Mandatory)][string]$Into)
    $git = {
        param([string[]]$GitArgs)
        $out = & git @GitArgs 2>&1
        if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') failed: $($out | Out-String)" }
        return @($out | ForEach-Object { "$_" })
    }
    $null = & $git @('clone', '--quiet', '--bare', '--single-branch', '-b', $Branch, $From, $Into)
    foreach ($a in @(@('user.name', 'GitHub'), @('user.email', 'noreply@example.invalid'), @('commit.gpgsign', 'false'))) {
        $null = & $git (@('--git-dir', $Into, 'config') + $a)
    }
    $tree   = @(& $git @('--git-dir', $Into, 'rev-parse', "refs/heads/$Branch^{tree}"))[0]
    $commit = @(& $git @('--git-dir', $Into, 'commit-tree', $tree, '-m', 'Initial commit'))[0]
    $null = & $git @('--git-dir', $Into, 'update-ref', "refs/heads/$Branch", $commit)
    return $Into
}

# Fetches every branch of the remote into the working tree (pruning deleted ones), as
# a workflow job's full checkout (fetch-depth 0) has them before it calls the module.
function Sync-FakeRepo {
    param([Parameter(Mandatory)]$Repo)
    $out = & git -C $Repo.Work fetch --quiet --prune origin '+refs/heads/*:refs/remotes/origin/*' 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git fetch in the working tree failed: $($out | Out-String)" }
}

# The tip commit of -Branch on the remote ($null when the remote has no such branch).
function Get-RemoteHead {
    param([Parameter(Mandatory)]$Repo, [Parameter(Mandatory)][string]$Branch)
    $sha = @(git --git-dir $Repo.Remote for-each-ref --format='%(objectname)' "refs/heads/$Branch" 2>$null)
    return $sha | Select-Object -First 1
}

# The content of one file on -Branch of the remote ($null when it has no such file).
function Get-RemoteFileContent {
    param([Parameter(Mandatory)]$Repo, [Parameter(Mandatory)][string]$Branch, [Parameter(Mandatory)][string]$Path)
    $out = @(git --git-dir $Repo.Remote show "refs/heads/${Branch}:$Path" 2>$null)
    $found = $LASTEXITCODE -eq 0
    $global:LASTEXITCODE = 0
    if (-not $found) { return $null }
    return ($out -join "`n")
}

# Branch names on the remote.
function Get-RemoteBranches {
    param([Parameter(Mandatory)]$Repo)
    return @(git --git-dir $Repo.Remote for-each-ref --format='%(refname:short)' refs/heads/ 2>$null)
}

# Subjects of the commits on -Branch that the default branch does not have, newest first.
function Get-RemoteCommits {
    param([Parameter(Mandatory)]$Repo, [Parameter(Mandatory)][string]$Branch)
    return @(git --git-dir $Repo.Remote log --format=%s "refs/heads/$($Repo.Branch)..refs/heads/$Branch" 2>$null)
}

# Files -Branch changes against the default branch on the remote.
function Get-RemoteFiles {
    param([Parameter(Mandatory)]$Repo, [Parameter(Mandatory)][string]$Branch)
    return @(git --git-dir $Repo.Remote diff --name-only "refs/heads/$($Repo.Branch)...refs/heads/$Branch" 2>$null)
}

# ── A repository for one check ────────────────────────────────────────────────
# The check tables (tests/decisions/Check*.Tests.ps1) run a validator of .github/checks/
# on a temporary repository of their own: the check is copied into it (a check finds the
# repository from its own location), -Files are written — one or more @{ path = content }
# tables, a later one overriding an earlier — and the tree is committed once (-NoGit
# leaves it without git). Returns the repository's root; Remove-CheckRepo deletes it.
function New-CheckRepo {
    param([Parameter(Mandatory)][string]$Check, [hashtable[]]$Files = @(), [switch]$NoGit)
    $projectRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).ProviderPath
    $root = Join-Path ([System.IO.Path]::GetTempPath()) "check-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $root '.github/checks')
    Copy-Item -LiteralPath (Join-Path $projectRoot ".github/checks/$Check") -Destination (Join-Path $root ".github/checks/$Check")
    foreach ($table in $Files) { Set-CheckFiles -Root $root -Files $table }
    if (-not $NoGit) {
        foreach ($a in @(@('init', '--quiet', '-b', 'main'), @('config', 'user.name', 'Check'), @('config', 'user.email', 'check@example.invalid'), @('config', 'commit.gpgsign', 'false'))) {
            $null = & git -C $root @a 2>&1
        }
        $null = Add-CheckCommit -Root $root -Message 'chore: start'
    }
    return $root
}

# Writes -Files (@{ path = content }, $null deletes) into the check's repository.
function Set-CheckFiles {
    param([Parameter(Mandatory)][string]$Root, [hashtable]$Files = @{})
    foreach ($path in $Files.Keys) {
        $full = Join-Path $Root $path
        if ($null -eq $Files[$path]) { Remove-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue; continue }
        $null = New-Item -ItemType Directory -Force -Path (Split-Path $full)
        Set-Content -LiteralPath $full -Value $Files[$path] -Encoding utf8NoBOM -NoNewline
    }
}

# Writes -Files and commits everything; returns the commit's sha.
function Add-CheckCommit {
    param([Parameter(Mandatory)][string]$Root, [hashtable]$Files = @{}, [string]$Message = 'change')
    Set-CheckFiles -Root $Root -Files $Files
    $null = & git -C $Root add -A 2>&1
    $out = & git -C $Root commit --quiet --allow-empty -m $Message 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git commit in the check repository failed: $($out | Out-String)" }
    return "$(& git -C $Root rev-parse HEAD)".Trim()
}

# Runs the check in its repository, in-process: { Exit; Lines; Output }.
function Invoke-CheckScript {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Check, [hashtable]$Arguments = @{})
    Push-Location -LiteralPath $Root
    try {
        $global:LASTEXITCODE = 0
        $exit = 0
        $lines = try {
            & (Join-Path $Root ".github/checks/$Check") @Arguments *>&1
            $exit = $LASTEXITCODE
        } catch { $exit = 1; "$_" }
    } finally {
        Pop-Location
    }
    $text = @($lines | ForEach-Object { "$_" })
    return [pscustomobject]@{ Exit = $exit; Lines = $text; Output = ($text -join "`n") }
}

function Remove-CheckRepo {
    param([string]$Root)
    if ($Root) { Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue }
}
