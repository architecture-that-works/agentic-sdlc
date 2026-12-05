#Requires -Version 7.0
<#
    Repo.ps1 — a temporary git repository with a remote, for one journey.

    New-FakeRepo creates a working tree and a bare repository as its `origin`, commits
    the files the journey starts from on the default branch and pushes it. git runs
    for real, so a test reads what was pushed by asking the remote
    (Get-RemoteBranches, Get-RemoteCommits, Get-RemoteFiles). It then makes the
    working tree the orchestrator's: the current location, and the folder of its log
    and lock files, so nothing a journey does reaches this repository's own clone —
    the orchestrator resets the working tree to origin when it finishes.

    The working tree holds a stand-in for the full test command
    (.github/orchestrator/test.ps1): the implement stage runs that command in the tree it
    verifies, and a journey decides what it reports (-TestExit, one exit code per run,
    the last one repeating: @(1, 0) fails the first verification and passes the next)
    instead of running this repository's whole suite inside its own test.

    Copy-RepositoryFiles puts this repository's own files in the working tree, as GitHub
    does for a repository created from the template; Save-FakeRepoWork commits the tree.
    New-GeneratedRemote makes the bare remote of a repository the fake GitHub generates
    from a template: the template's default branch as one commit.

    Someone else's work reaches the remote with Push-RemoteCommit (a commit on the
    default branch, or on a feature branch), from a clone of its own; Sync-FakeRepo
    fetches every branch into the working tree, as a workflow's full checkout does.

    uv commands the stages run in the working tree (the questioning's schema check, ruff)
    use this project's environment (UV_PROJECT).

    Remove-FakeRepo puts everything back and deletes the folder.

    Dot-sourced by the journeys; no top-level param().
#>

function New-FakeRepo {
    param(
        [hashtable]$Files = @{ 'README.md' = "# Sandbox`n" },
        [int[]]$TestExit = @(0),
        [string]$Branch = 'main'
    )
    $module = Get-Module Orchestrator
    if (-not $module) { throw 'New-FakeRepo: import the Orchestrator module first.' }
    $projectRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).ProviderPath

    $root   = Join-Path ([System.IO.Path]::GetTempPath()) "journey-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
    $work   = Join-Path $root 'work'
    $remote = Join-Path $root 'remote.git'
    $null = New-Item -ItemType Directory -Force -Path $work, $remote

    # The exit codes, one per run, wait outside the working tree, so the stand-in that
    # reads them is committed once and never changes; the last code repeats.
    $exits = Join-Path $root 'test-exits.txt'
    Set-Content -LiteralPath $exits -Value @($TestExit | ForEach-Object { "$_" }) -Encoding utf8NoBOM
    $stub = @"
#Requires -Version 7.0
# Stand-in for the full test command in a journey's repository (tests/fakes/Repo.ps1).
`$exits = '$($exits.Replace("'", "''"))'
`$codes = @(Get-Content -LiteralPath `$exits | Where-Object { `$_.Trim() })
`$code  = [int]`$codes[0]
if (`$codes.Count -gt 1) { Set-Content -LiteralPath `$exits -Value `$codes[1..(`$codes.Count - 1)] }
Write-Output "pytest  `$(if (`$code -eq 0) { 'passed' } else { 'failed' })  0.1s"
if (`$code -ne 0) { Write-Output 'FAILED tests/app/test_main.py::test_greeting - AssertionError: the greeting names nobody' }
Write-Output 'Pester  passed  0.1s  line coverage 0.0% of .github/orchestrator/'
exit `$code
"@
    $all = @{} + $Files
    $all['.github/orchestrator/test.ps1'] = $stub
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

# Pushes one commit to -Branch on the remote — someone else's work, made in a clone of
# its own so the orchestrator's working tree is not touched. -Files @{ path = content }
# ($null content deletes the file). A branch the remote does not have starts from the
# default branch. Returns the new commit's sha.
function Push-RemoteCommit {
    param(
        [Parameter(Mandatory)]$Repo,
        [Parameter(Mandatory)][hashtable]$Files,
        [string]$Branch = $Repo.Branch,
        [string]$Message = 'chore: someone else moves on'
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
        foreach ($path in $Files.Keys) {
            $full = Join-Path $clone $path
            if ($null -eq $Files[$path]) { Remove-Item -LiteralPath $full -Force; continue }
            $null = New-Item -ItemType Directory -Force -Path (Split-Path $full)
            Set-Content -LiteralPath $full -Value $Files[$path] -Encoding utf8NoBOM -NoNewline
        }
        & $git @('add', '-A') | Out-Null
        & $git @('commit', '--quiet', '-m', $Message) | Out-Null
        & $git @('push', '--quiet', 'origin', "HEAD:refs/heads/$Branch") | Out-Null
        return @(& $git @('rev-parse', 'HEAD'))[0]
    } finally {
        Remove-Item -LiteralPath $clone -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Copies this repository's files — the ones git tracks or would add, as they are on
# disk — into the journey's working tree over what it holds (the stand-in test command
# included), and commits them: the files GitHub copies into a repository created from
# the template. Returns the commit's sha.
function Copy-RepositoryFiles {
    param([Parameter(Mandatory)]$Repo, [string]$Message = 'chore: created from the template')
    $projectRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).ProviderPath
    $files = @(git -C $projectRoot ls-files --cached --others --exclude-standard)
    if ($LASTEXITCODE -ne 0) { throw "git ls-files failed in $projectRoot" }
    foreach ($file in $files) {
        $from = Join-Path $projectRoot $file
        if (-not (Test-Path -LiteralPath $from -PathType Leaf)) { continue }   # deleted, not yet staged
        $to = Join-Path $Repo.Work $file
        $null = New-Item -ItemType Directory -Force -Path (Split-Path $to)
        Copy-Item -LiteralPath $from -Destination $to -Force
    }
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
