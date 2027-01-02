#Requires -Version 7.0
<#
    Repo.ps1 — a real temporary git repository with a bare `origin`, for one journey. Dot-source it.
    New-FakeRepo makes the working tree the current location, so the orchestrator's reset to origin never reaches this
    repository's clone; Remove-FakeRepo puts that back. Each distinct starting repository is built once per process and copied,
    with a stand-in for the full test command (-TestExit: one exit code per run, the last repeating).
#>

# git by its full path: by name, PowerShell searches every PATH folder on each call, about 10 ms of CPU each time.
$gitCommand = Get-Command git -CommandType Application -TotalCount 1 -ErrorAction SilentlyContinue
if ($gitCommand) { Set-Alias -Name git -Value $gitCommand.Source -Scope Global }

function New-FakeRepo {
    param(
        [hashtable]$Files = @{ 'README.md' = "# Sandbox`n" },
        [int[]]$TestExit = @(0),
        [string]$Branch = 'main',
        [switch]$Template,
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

    # Outside the working tree, so the stand-in's text is the same in every copy.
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

# Three folders up from its own is the copy's root, where the exit codes wait; the last code repeats.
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

# The exit codes are not part of the key: they wait outside the working tree.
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

function Get-FakeRepoOriginal {
    param([hashtable]$Files, [string]$Branch, [switch]$Template, [string]$TemplateCommit = '')
    if ($null -eq $global:FakeRepoOriginals) {
        $parent = Join-Path ([System.IO.Path]::GetTempPath()) "journey-originals-$PID"
        # An earlier process with the same id may have died before its hook ran.
        Remove-Item -LiteralPath $parent -Recurse -Force -ErrorAction SilentlyContinue
        $global:FakeRepoOriginals = @{}
        $global:FakeRepoOriginalsRoot = $parent
        # An exit action sees no $Event data, so the folder is written into its text.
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
    # The fake GitHub's squash merge runs `git commit-tree` in the bare remote, and a runner may have no global identity.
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

# A call with $global:FakeTestCommandInProcess false starts the real process (Start-Journey -RealTestProcess).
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

# From a clone of its own, so the orchestrator's working tree is not touched. A new branch starts from the default branch.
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

# $null content deletes the file.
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

# Replaces the branch's whole tree, so a file deleted here is deleted there; -Line makes sure the commit changes something.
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

# A commit's files are read through an index of their own, so nothing in this repository's clone changes.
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

# Over what the tree holds, the stand-in test command included.
function Copy-RepositoryFiles {
    param([Parameter(Mandatory)]$Repo, [string]$Message = 'chore: created from the template', [string]$Commit = '')
    Write-RepositoryFiles -Into $Repo.Work -Commit $Commit
    return Save-FakeRepoWork -Repo $Repo -Message $Message
}

function Save-FakeRepoWork {
    param([Parameter(Mandatory)]$Repo, [string]$Message = 'chore: change')
    $null = & git -C $Repo.Work add -A 2>&1
    $out = & git -C $Repo.Work commit --quiet --allow-empty -m $Message 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git commit in the working tree failed: $($out | Out-String)" }
    return "$(& git -C $Repo.Work rev-parse HEAD)".Trim()
}

# One commit with no parent, as GitHub makes when it creates a repository from a template.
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

# As a workflow job's full checkout (fetch-depth 0) has the branches before it calls the module.
function Sync-FakeRepo {
    param([Parameter(Mandatory)]$Repo)
    $out = & git -C $Repo.Work fetch --quiet --prune origin '+refs/heads/*:refs/remotes/origin/*' 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git fetch in the working tree failed: $($out | Out-String)" }
}

function Get-RemoteHead {
    param([Parameter(Mandatory)]$Repo, [Parameter(Mandatory)][string]$Branch)
    $sha = @(git --git-dir $Repo.Remote for-each-ref --format='%(objectname)' "refs/heads/$Branch" 2>$null)
    return $sha | Select-Object -First 1
}

function Get-RemoteFileContent {
    param([Parameter(Mandatory)]$Repo, [Parameter(Mandatory)][string]$Branch, [Parameter(Mandatory)][string]$Path)
    $out = @(git --git-dir $Repo.Remote show "refs/heads/${Branch}:$Path" 2>$null)
    $found = $LASTEXITCODE -eq 0
    $global:LASTEXITCODE = 0
    if (-not $found) { return $null }
    return ($out -join "`n")
}

function Get-RemoteBranches {
    param([Parameter(Mandatory)]$Repo)
    return @(git --git-dir $Repo.Remote for-each-ref --format='%(refname:short)' refs/heads/ 2>$null)
}

function Get-RemoteCommits {
    param([Parameter(Mandatory)]$Repo, [Parameter(Mandatory)][string]$Branch)
    return @(git --git-dir $Repo.Remote log --format=%s "refs/heads/$($Repo.Branch)..refs/heads/$Branch" 2>$null)
}

function Get-RemoteFiles {
    param([Parameter(Mandatory)]$Repo, [Parameter(Mandatory)][string]$Branch)
    return @(git --git-dir $Repo.Remote diff --name-only "refs/heads/$($Repo.Branch)...refs/heads/$Branch" 2>$null)
}

# ── A repository for one check ────────────────────────────────────────────────
# The check is copied in because it finds the repository from its own location. A later -Files table overrides an earlier one.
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

# $null content deletes the file.
function Set-CheckFiles {
    param([Parameter(Mandatory)][string]$Root, [hashtable]$Files = @{})
    foreach ($path in $Files.Keys) {
        $full = Join-Path $Root $path
        if ($null -eq $Files[$path]) { Remove-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue; continue }
        $null = New-Item -ItemType Directory -Force -Path (Split-Path $full)
        Set-Content -LiteralPath $full -Value $Files[$path] -Encoding utf8NoBOM -NoNewline
    }
}

function Add-CheckCommit {
    param([Parameter(Mandatory)][string]$Root, [hashtable]$Files = @{}, [string]$Message = 'change')
    Set-CheckFiles -Root $Root -Files $Files
    $null = & git -C $Root add -A 2>&1
    $out = & git -C $Root commit --quiet --allow-empty -m $Message 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git commit in the check repository failed: $($out | Out-String)" }
    return "$(& git -C $Root rev-parse HEAD)".Trim()
}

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
