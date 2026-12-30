#Requires -Version 7.0
<#
.SYNOPSIS
    Start a project from the template with one command: a repository created from the
    template, cloned, set up, its setup commit pushed, and its protect step run.

.DESCRIPTION
    The template is the repository of -Root when that one is a template repository,
    otherwise the template it was created from (its template_repository), so a project
    can start the next project. The new repository is <Owner>/<Name>.

    Before it creates anything it stops, saying which, when the folder is not empty, when
    the .env of -Root sets only one of KANBAN_PROJECT_NUMBER and KANBAN_PROJECT_OWNER, when
    the template is not a template repository, when the owner is another person's user
    account or its account type cannot be read, when the name is taken, or when the board
    that .env names belongs to another account than the new repository's owner. Then:
      create  POST repos/<template>/generate (the default branch only, as one commit),
              and a bounded wait for that branch, since GitHub creates it asynchronously.
      1 clone          git clone of the new repository's clone_url into -Path.
      2 settings file  .env.example copied to .env in the clone (git-ignored). When the
                       .env of -Root sets both KANBAN_PROJECT_NUMBER and
                       KANBAN_PROJECT_OWNER, they are written into the clone's .env (again
                       on -Resume), so setup uses that existing board and creates none:
                       every new project started from here lands on one board. With both
                       empty the clone's .env names no board: in an organization setup
                       creates one named after the repository, on your own account the
                       project has none.
      3 setup          setup.ps1, with the run context pointed at the new repository. It
                       puts the files of the template's newest release into the project.
                       When it claimed nothing (a read failed, or an uncommitted change
                       would be lost) the start stops here, before the push and protect.
      4 commit and push  what setup wrote, as one commit pushed straight to the default
                       branch — before protect, which then requires a pull request for
                       every change, admins included.
      5 protect        protect.ps1, with the run context pointed at the new repository.
      6 owner access   you, the creator, made a direct admin collaborator of the new
                       repository. The orchestrator acts on an author GitHub reports as
                       OWNER, MEMBER or COLLABORATOR, and GitHub shows an organization
                       member whose membership is private as CONTRIBUTOR: without this
                       your issues would be skipped. A member of the organization is
                       added at once, with no invitation; any other answer stops here.
                       Skipped on your own account, where GitHub reports you as OWNER.
      7 secrets        one line per orchestrator secret and variable the new repository
                       cannot read (its own or its organization's). The board token is one
                       of them only when the project has a board on your own account
                       (SECURITY.md § Board token).
    During steps 3–5 the run context names the new repository (GITHUB_REPOSITORY,
    GITHUB_DEFAULT_BRANCH, the clone as the current location, no KANBAN_* setting of this
    repository — the board of step 2 reaches setup only through the clone's .env); the environment and location are put back when it ends.

    When a step after the creation fails it names the step and prints the command that
    finishes the job: this Command with -Resume, the same -Path and the same -Owner when given. Every step is safe to
    run again, so that command changes nothing that is already done. It never deletes
    what it created. It asks nothing, and reads and writes no secret value: it runs on
    your own `gh` login (repo, project, workflow and admin on the new repository; SECURITY.md
    § Secrets). The setup commit may change workflow files, which needs the workflow scope.

.PARAMETER Name
    The new repository's name.

.PARAMETER Owner
    The owner of the new repository: your own account, which is the default, or an
    organization. A project on your own account has a board only when .env names one.
    When GitHub refuses that owner, nothing is created.

.PARAMETER Description
    The new repository's description. Empty: setup writes its placeholder.

.PARAMETER Private
    Create a private repository. Absent: public. On GitHub's Free plan
    GitHub refuses branch protection, so the protect step warns that the repository
    has no branch protection, applies the merge settings, and the start finishes
    (SECURITY.md § Private repository on GitHub Free).

.PARAMETER Path
    The folder to clone into: it must not exist or be empty. With -Resume it may hold your
    clone, made over HTTPS or SSH; its origin is left as it is.

.PARAMETER Root
    The repository this Command acts on, from any folder — the template, or a project created
    from it — and whose .env is read. Default: the repository this script is in. Its
    KANBAN_PROJECT_NUMBER and KANBAN_PROJECT_OWNER, when both are set, name the board every
    new project is put on (step 2), so that board must belong to the new repository's owner;
    none of its other KANBAN_* values reach the project.

.PARAMETER Resume
    Finish a start that failed after the repository was created, or a repository made with
    GitHub's Use this template button: skips the name check, requires <Owner>/<Name> created
    from the same template, and runs the remaining steps.

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/start.ps1 -Name acme -Owner acme-org -Description 'Acme widgets' -Path ../acme

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/start.ps1 -Name acme -Path ../acme
#>
param(
    [Parameter(Mandatory)][string]$Name,
    [string]$Owner = '',
    [string]$Description = '',
    [switch]$Private,
    [Parameter(Mandatory)][string]$Path,
    [string]$Root = '',
    [switch]$Resume
)

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot\Settings.ps1"
. "$PSScriptRoot\TargetFolder.ps1"
$TargetFolder = Set-TargetFolder -Root $Root
Import-Settings -Root $TargetFolder

# The run context gives the template's slug; the REST reads and the creation are the module's.
if (-not (Get-Module Orchestrator)) { Import-Module "$PSScriptRoot\Orchestrator.psd1" }

# ── Decisions ─────────────────────────────────────────────────────────────────

# Pure: the command that finishes a failed start — this Command with -Resume, the same
# -Name, -Owner only when one was given, and the folder quoted when it holds a space or quote.
function Get-ResumeCommand {
    param([string]$Name, [string]$Owner = '', [string]$Folder)
    $shown = if ($Folder -match "[\s'`"]") { "'$($Folder.Replace("'", "''"))'" } else { $Folder }
    $given = if ($Owner) { " -Owner $Owner" } else { '' }
    return "pwsh -NoProfile -File .github/orchestrator/start.ps1 -Name $Name$given -Path $shown -Resume"
}

# Pure: why the folder stops a start before anything is created — a folder that is not
# empty, unless -Resume, which finishes in the clone — or '' when it does not.
function Get-FolderStop {
    param([bool]$Resume, [bool]$Empty, [string]$Folder)
    if (-not $Resume -and -not $Empty) { return "$Folder is not empty — clone into a new or empty folder" }
    return ''
}

# Pure: why the folder's origin -Origin is not the new repository, or '' when it is: its
# clone address as GitHub reports it, or a whole github.com address (HTTPS or SSH) of its
# owner/name. The host is checked here: Get-SlugFromRemoteUrl does not judge it.
function Get-CloneMismatch {
    param([string]$Origin, [object]$Repository, [string]$Folder)
    if ($Origin -eq $Repository.CloneUrl) { return '' }
    $onGitHub = $Origin -match '^(https://github\.com/|git@github\.com:|ssh://git@github\.com/)[^/:]+/[^/]+$'
    if ($onGitHub -and (Get-SlugFromRemoteUrl -Url $Origin) -eq $Repository.Slug) { return '' }
    return "$Folder is not a clone of $($Repository.Slug) (its origin is '$Origin', not '$($Repository.CloneUrl)')"
}

# Pure: the board a new project starts on, from the Key/Value records of the .env of the
# repository this runs in (-EnvPath names that file in the stop): its KANBAN_PROJECT_NUMBER
# and KANBAN_PROJECT_OWNER, the last of each, by the one 'both or neither' rule
# (Resolve-BoardChoice). Both set: that Number and Owner. Both empty: no board, and setup
# decides whether it creates one. One without the other: a Stop.
function Get-NewProjectBoard {
    param([object[]]$Settings = @(), [string]$EnvPath = '.env')
    $number = @($Settings | Where-Object Key -eq 'KANBAN_PROJECT_NUMBER') | Select-Object -Last 1
    $owner  = @($Settings | Where-Object Key -eq 'KANBAN_PROJECT_OWNER') | Select-Object -Last 1
    $choice = Resolve-BoardChoice -NumberSetting "$($number.Value)" -OwnerSetting "$($owner.Value)"
    $set, $unset = switch ($choice.Verdict) {
        'owner-only'  { 'KANBAN_PROJECT_OWNER', 'KANBAN_PROJECT_NUMBER' }
        'number-only' { 'KANBAN_PROJECT_NUMBER', 'KANBAN_PROJECT_OWNER' }
        default       { '', '' }
    }
    $stop = if ($set) {
        "$set is set in $EnvPath but $unset is not — set both to start every new project on that board, or leave both empty and each project in an organization gets its own"
    } else { '' }
    $use = $choice.Verdict -eq 'use'
    return [pscustomobject]@{
        Number = if ($use) { $choice.Number } else { 0 }
        Owner  = if ($use) { $choice.Owner } else { '' }
        Stop   = $stop
    }
}

# Pure: why the named board -Board (Get-NewProjectBoard) stops a start for owner -Owner, or
# '' when none is named or it is that owner's (case aside, '@me' read as -Login): no
# sign-in of one account's GitHub App reaches another account's board.
function Get-BoardOwnerStop {
    param([object]$Board, [string]$Owner, [string]$Login, [string]$EnvPath = '.env')
    if (-not $Board.Number) { return '' }
    $boardOwner = Get-ProjectOwner -Configured $Board.Owner -RepositoryOwner $Login
    if ($boardOwner -eq $Owner) { return '' }
    return ("$EnvPath names a board of $boardOwner (KANBAN_PROJECT_OWNER), but the new repository belongs to $Owner — " +
        "name a board of $Owner, or leave KANBAN_PROJECT_NUMBER and KANBAN_PROJECT_OWNER empty")
}

# Pure: the KANBAN_* names among -Names — this repository's settings, which never reach
# the new repository's run context.
function Select-KanbanKeys {
    param([object[]]$Names = @())
    return @($Names | Where-Object { "$_" -like 'KANBAN_*' })
}

# Pure: whether `git status --porcelain` printed anything — setup left changes to commit.
# Read as PowerShell reads the lines it is given: no line, or one empty line, is none.
function Test-SetupLeftChanges {
    param([string[]]$StatusLines)
    return [bool]$StatusLines
}

# Pure: whether `git rev-list --count` counted any commit to push.
function Test-CommitsToPush {
    param([string[]]$CountLines = @())
    return [int]@($CountLines)[0] -gt 0
}

# Pure: the Actions secrets the new project needs — every -Stored name, and the -Optional
# ones only for a project whose board (-HasBoard) a user owns (-OwnerType).
function Get-WantedSecrets {
    param([string[]]$Stored = @(), [string[]]$Optional = @(), [bool]$HasBoard, [string]$OwnerType = '')
    return @($Stored) + @(if ($HasBoard -and $OwnerType -eq 'User') { $Optional })
}

# Pure: the names in -Wanted that are not in -Readable, in -Wanted order.
function Select-UnreadableNames {
    param([string[]]$Wanted = @(), [string[]]$Readable = @())
    return @($Wanted | Where-Object { $_ -notin $Readable })
}

# Pure: the names in -Names the -Saved environment did not hold — set during the run.
function Select-AddedNames {
    param([object[]]$Names = @(), [System.Collections.IDictionary]$Saved)
    return @($Names | Where-Object { -not $Saved.Contains($_) })
}

# ── Edges ─────────────────────────────────────────────────────────────────────

$Folder = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
$Finish = Get-ResumeCommand -Name $Name -Owner $Owner -Folder $Folder

function Test-EmptyFolder([string]$Dir) {
    return -not (Test-Path -LiteralPath $Dir) -or -not (Get-ChildItem -LiteralPath $Dir -Force | Select-Object -First 1)
}

# The Key/Value records of settings file -File, none when there is no such file.
function Read-SettingsFile([string]$File) {
    if (-not (Test-Path -LiteralPath $File -PathType Leaf)) { return }
    ConvertFrom-SettingsLines -Lines @(Get-Content -LiteralPath $File)
}

function Stop-Start([string]$Message) {
    Write-Host "❌ $Message" -ForegroundColor Red
    exit 1
}

# ── Before anything is created ────────────────────────────────────────────────

$folderStop = Get-FolderStop -Resume:$Resume -Empty (Test-EmptyFolder $Folder) -Folder $Folder
if ($folderStop) { Stop-Start $folderStop }
# The board for the new project is read from this repository's .env file itself, not from
# the process environment, which the run strips of every KANBAN_* value.
$RunningEnv = Join-Path $TargetFolder '.env'
$Board = Get-NewProjectBoard -Settings @(Read-SettingsFile $RunningEnv) -EnvPath $RunningEnv
if ($Board.Stop) { Stop-Start $Board.Stop }
$start = Get-ProjectStart -Name $Name -Owner $Owner -Resume:$Resume
if ($start.Stop) { Stop-Start $start.Stop }
$boardStop = Get-BoardOwnerStop -Board $Board -Owner $start.Owner -Login $start.Creator -EnvPath $RunningEnv
if ($boardStop) { Stop-Start $boardStop }

if ($Resume) {
    $repo = $start.Repository
    Write-Host "🔁 Finishing $($repo.Slug), created from $($start.Template)..." -ForegroundColor Cyan
} else {
    Write-Host "🆕 Creating $($start.Slug) from $($start.Template)..." -ForegroundColor Cyan
    try {
        $repo = New-ProjectRepository -Template $start.Template -Owner $start.Owner -Name $Name -Description $Description -Private:$Private
    } catch {
        Stop-Start "$($_.Exception.Message)"
    }
}

# ── The steps, in order ───────────────────────────────────────────────────────

# git in the clone; throws with git's own message.
function Invoke-CloneGit([string[]]$GitArgs) {
    $out = & git -C $Folder @GitArgs 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') failed: $(($out | Out-String).Trim())" }
    return @($out | ForEach-Object { "$_" })
}

# The clone signs in to GitHub on the same `gh` login as this Command's API calls. The empty value
# clears every helper set before it for the host; only the clone's own config is written, never
# global or system config. The one definition: the clone and -Resume both read it.
$GhCredentialKey    = 'credential.https://github.com.helper'
$GhCredentialValues = @('', '!gh auth git-credential')

# A Command beside this one, in-process, on the clone.
function Invoke-SetupCommand([string]$Command) {
    $global:LASTEXITCODE = 0
    & $Command -Root $Folder
    if ($LASTEXITCODE) { throw "$(Split-Path $Command -Leaf) exited with $LASTEXITCODE" }
}

$Saved  = [Environment]::GetEnvironmentVariables('Process')
$Pushed = $false
$Step   = @{ Number = 0; Name = '' }
$Failed = $null
try {
    $Step = @{ Number = 1; Name = 'clone' }
    if (-not $repo.Ready) {
        throw "the default branch $($repo.DefaultBranch) of $($repo.Slug) did not appear in time — GitHub may still be creating it"
    }
    if (Test-EmptyFolder $Folder) {
        Write-Host "📥 Cloning $($repo.Slug) into $Folder..." -ForegroundColor Cyan
        $credentialArgs = @($GhCredentialValues | ForEach-Object { '-c'; "$GhCredentialKey=$_" })
        $out = & git clone --quiet @credentialArgs $repo.CloneUrl $Folder 2>&1
        if ($LASTEXITCODE -ne 0) { throw "git clone failed: $(($out | Out-String).Trim())" }
    } else {
        $origin = "$(& git -C $Folder remote get-url origin 2>$null)".Trim()
        $mismatch = Get-CloneMismatch -Origin $origin -Repository $repo -Folder $Folder
        if ($mismatch) { throw $mismatch }
        $null = Invoke-CloneGit @('config', '--local', '--replace-all', $GhCredentialKey, $GhCredentialValues[0])
        $null = Invoke-CloneGit @('config', '--local', '--add', $GhCredentialKey, $GhCredentialValues[1])
    }

    $Step = @{ Number = 2; Name = 'settings file' }
    $envFile = Join-Path $Folder '.env'
    if (-not (Test-Path -LiteralPath $envFile)) {
        $example = Join-Path $Folder '.env.example'
        if (Test-Path -LiteralPath $example) { Copy-Item -LiteralPath $example -Destination $envFile }
        else { $null = New-Item -ItemType File -Path $envFile }
    }
    # The board this repository's .env names, written on every run (-Resume too) so a
    # corrected board takes effect; setup then uses it and creates none.
    if ($Board.Number) {
        Write-Host "📋 Putting $($repo.Slug) on board $($Board.Owner)/$($Board.Number), named in $RunningEnv..." -ForegroundColor Cyan
        Set-EnvVar $envFile 'KANBAN_PROJECT_NUMBER' "$($Board.Number)"
        Set-EnvVar $envFile 'KANBAN_PROJECT_OWNER'  $Board.Owner
    }

    # The run context names the new repository; nothing of this repository's .env reaches it
    # but the board written into the clone's .env above.
    foreach ($n in @(Select-KanbanKeys -Names @($Saved.Keys))) { Remove-Item -LiteralPath "Env:$n" }
    $env:GITHUB_REPOSITORY     = $repo.Slug
    $env:GITHUB_DEFAULT_BRANCH = $repo.DefaultBranch
    Push-Location -LiteralPath $Folder -StackName StartProject
    $Pushed = $true

    $Step = @{ Number = 3; Name = 'setup' }
    Invoke-SetupCommand "$PSScriptRoot/setup.ps1"
    # Setup exits 0 when it claimed nothing, so the clone's own files say whether it did.
    if (Test-UnclaimedProject -Root $Folder -Template ($start.Template -split '/')[-1] -Name ($repo.Slug -split '/')[-1]) {
        throw "setup claimed nothing, so $($repo.Slug) still has the template's files — fix the reason setup printed above"
    }

    $Step = @{ Number = 4; Name = 'commit and push' }
    if (Test-SetupLeftChanges -StatusLines (Invoke-CloneGit @('status', '--porcelain'))) {
        $null = Invoke-CloneGit @('add', '-A')
        $null = Invoke-CloneGit @('commit', '--quiet', '-m', "chore: make $Name the project's own")
    }
    if (Test-CommitsToPush -CountLines @(Invoke-CloneGit @('rev-list', '--count', "origin/$($repo.DefaultBranch)..HEAD"))) {
        Write-Host "📤 Pushing the setup commit to $($repo.DefaultBranch)..." -ForegroundColor Cyan
        $null = Invoke-CloneGit @('push', '--quiet', 'origin', "HEAD:refs/heads/$($repo.DefaultBranch)")
    }

    $Step = @{ Number = 5; Name = 'protect' }
    Invoke-SetupCommand "$PSScriptRoot/protect.ps1"

    # Only in an organization: on your own account GitHub reports you as OWNER already.
    if ($start.Owner -ne $start.Creator) {
        $Step = @{ Number = 6; Name = 'owner access' }
        $access = Add-ProjectCollaborator -Repo $repo.Slug -Login $start.Creator
        if (-not $access.Added) {
            throw ("$($start.Creator) is not a direct collaborator of $($repo.Slug); GitHub shows a private organization " +
                "member as CONTRIBUTOR and the orchestrator would skip their issues ($($access.Error)). Fix it with: " +
                "gh api --method PUT repos/$($repo.Slug)/collaborators/$($start.Creator) -f permission=admin, or accept the invitation")
        }
    }

    $Step = @{ Number = 7; Name = 'secrets' }
    $readable  = @(Get-RepositorySecretNames -Repo $repo.Slug)
    # The clone's own .env says whether the project has a board, also one named there by hand.
    $hasBoard  = (Get-NewProjectBoard -Settings @(Read-SettingsFile $envFile)).Number -gt 0
    $wanted    = @(Get-WantedSecrets -Stored @(Get-OrchestratorSecretNames -Stored) -Optional @(Get-OrchestratorSecretNames -Optional) `
            -HasBoard $hasBoard -OwnerType $start.OwnerType)
    $missing   = @(Select-UnreadableNames -Wanted $wanted -Readable $readable)
    $variables = @(Get-RepositoryVariableNames -Repo $repo.Slug)
    $unset     = @(Select-UnreadableNames -Wanted @(Get-OrchestratorVariableNames) -Readable $variables)
} catch {
    $Failed = "$($_.Exception.Message)"
} finally {
    if ($Pushed) { Pop-Location -StackName StartProject }
    $now = [Environment]::GetEnvironmentVariables('Process')
    foreach ($n in @(Select-AddedNames -Names @($now.Keys) -Saved $Saved)) { Remove-Item -LiteralPath "Env:$n" }
    foreach ($n in @($Saved.Keys)) { [Environment]::SetEnvironmentVariable($n, $Saved[$n]) }
}

if ($Failed) {
    Write-Host "❌ Step $($Step.Number) ($($Step.Name)) failed: $Failed" -ForegroundColor Red
    Write-Host "   Finish the job with: $Finish" -ForegroundColor Yellow
    exit 1
}

Write-Host ""
Write-Host "✅ $($repo.Slug) is set up, in $Folder." -ForegroundColor Green
foreach ($secret in $missing) {
    Write-Host "Add the Actions secret $secret to $($repo.Slug) — SECURITY.md § Secrets" -ForegroundColor Yellow
}
foreach ($variable in $unset) {
    Write-Host "Add the Actions variable $variable to $($repo.Slug) — SECURITY.md § GitHub App" -ForegroundColor Yellow
}
exit 0
