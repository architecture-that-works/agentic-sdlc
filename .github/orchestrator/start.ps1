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
    -Board is malformed, when the template is not a template repository, when the owner is
    another person's user account or its account type cannot be read, when the name is taken,
    or when the board -Board names belongs to another account than the new repository's
    owner. Then:
      create  POST repos/<template>/generate (the default branch only, as one commit),
              and a bounded wait for that branch, since GitHub creates it asynchronously.
      1 clone          git clone of the new repository's clone_url into -Path.
      2 setup          setup.ps1, with the run context pointed at the new repository. With
                       -Board it puts the project on that existing board and creates none.
                       Without, it uses the board the new repository's own Actions variables
                       name, as after a start that failed later; when they name none it
                       creates one named after the repository in an organization, and on
                       your own account the project has none. It puts the files of the template's newest release into the project.
                       When it claimed nothing (a read failed, or an uncommitted change
                       would be lost) the start stops here, before the push and protect.
      3 commit and push  what setup wrote, as one commit pushed straight to the default
                       branch — before protect, which then requires a pull request for
                       every change, admins included.
      4 protect        protect.ps1, with the run context pointed at the new repository.
      5 owner access   you, the creator, made a direct admin collaborator of the new
                       repository. The orchestrator acts on an author GitHub reports as
                       OWNER, MEMBER or COLLABORATOR, and GitHub shows an organization
                       member whose membership is private as CONTRIBUTOR: without this
                       your issues would be skipped. A member of the organization is
                       added at once, with no invitation; any other answer stops here.
                       Skipped on your own account, where GitHub reports you as OWNER.
      6 secrets        one line per orchestrator secret and variable the new repository
                       cannot read (its own or its organization's). The board token is one
                       of them only when the project has a board on your own account
                       (SECURITY.md § Board token).
    During steps 2–4 the run context names the new repository (GITHUB_REPOSITORY,
    GITHUB_DEFAULT_BRANCH, the clone as the current location, no KANBAN_* setting of this
    session); the environment and location are put back when it ends. The Actions variables of
    the repository this runs in are never read.

    When a step after the creation fails it names the step and prints the command that
    finishes the job: this Command with -Resume, the same -Path, and the same -Owner and -Board when given. Every step is safe to
    run again, so that command changes nothing that is already done. It never deletes
    what it created. It asks nothing, and reads and writes no secret value: it runs on
    your own `gh` login (repo, project, workflow and admin on the new repository; SECURITY.md
    § Secrets). The setup commit may change workflow files, which needs the workflow scope.

.PARAMETER Name
    The new repository's name.

.PARAMETER Owner
    The owner of the new repository: your own account, which is the default, or an
    organization. A project on your own account has a board only when -Board names one.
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

.PARAMETER Board
    An existing board to put the project on, as <owner>/<number>, such as acme-org/5. It must
    belong to the new repository's owner; @me is your login, quoted in PowerShell: '@me/5'.
    Left out: step 2 says which board the project gets, if any.

.PARAMETER Root
    The repository this Command acts on, from any folder — the template, or a project created
    from it. Default: the repository this script is in.

.PARAMETER Resume
    Finish a start that failed after the repository was created, or a repository made with
    GitHub's Use this template button: skips the name check, requires <Owner>/<Name> created
    from the same template, and runs the remaining steps.

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/start.ps1 -Name acme -Owner acme-org -Description 'Acme widgets' -Path ../acme

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/start.ps1 -Name acme -Path ../acme

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/start.ps1 -Name acme -Owner acme-org -Board acme-org/5 -Path ../acme
#>
param(
    [Parameter(Mandatory)][string]$Name,
    [string]$Owner = '',
    [string]$Description = '',
    [switch]$Private,
    [Parameter(Mandatory)][string]$Path,
    [string]$Board = '',
    [string]$Root = '',
    [switch]$Resume
)

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot\TargetFolder.ps1"
$null = Set-TargetFolder -Root $Root

# The run context gives the template's slug; the REST reads and the creation are the module's.
if (-not (Get-Module Orchestrator)) { Import-Module "$PSScriptRoot\Orchestrator.psd1" }

# ── Decisions ─────────────────────────────────────────────────────────────────

# Pure: the command that finishes a failed start — this Command with -Resume, the same
# -Name, -Owner and -Board (as a shell takes it) only when given, and the folder quoted when
# it holds a space or quote.
function Get-ResumeCommand {
    param([string]$Name, [string]$Owner = '', [string]$Board = '', [string]$Folder)
    $shown = if ($Folder -match "[\s'`"]") { "'$($Folder.Replace("'", "''"))'" } else { $Folder }
    $given = if ($Owner) { " -Owner $Owner" } else { '' }
    if ($Board) { $given += " -Board $Board" }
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

# Pure: why the board of -BoardOwner stops a start for owner -Owner, or '' when none is named
# or it is that owner's (case aside, '@me' read as -Login): no sign-in of one account's
# GitHub App reaches another account's board.
function Get-BoardOwnerStop {
    param([string]$BoardOwner = '', [string]$Owner, [string]$Login)
    if (-not $BoardOwner) { return '' }
    $account = Get-ProjectOwner -Configured $BoardOwner -RepositoryOwner $Login
    if ($account -eq $Owner) { return '' }
    return "-Board names a board of $account, but the new repository belongs to $Owner — name a board of $Owner, or leave -Board out"
}

# Pure: the KANBAN_* names among -Names — this session's settings, which never reach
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
$Named  = if ($PSBoundParameters.ContainsKey('Board')) { ConvertFrom-BoardText -Text $Board }
$Finish = Get-ResumeCommand -Name $Name -Owner $Owner -Board "$($Named.Argument)" -Folder $Folder

function Test-EmptyFolder([string]$Dir) {
    return -not (Test-Path -LiteralPath $Dir) -or -not (Get-ChildItem -LiteralPath $Dir -Force | Select-Object -First 1)
}

function Stop-Start([string]$Message) {
    Write-Host "❌ $Message" -ForegroundColor Red
    exit 1
}

# ── Before anything is created ────────────────────────────────────────────────

$folderStop = Get-FolderStop -Resume:$Resume -Empty (Test-EmptyFolder $Folder) -Folder $Folder
if ($folderStop) { Stop-Start $folderStop }
if ($Named.Problem) { Stop-Start $Named.Problem }
$start = Get-ProjectStart -Name $Name -Owner $Owner -Resume:$Resume
if ($start.Stop) { Stop-Start $start.Stop }
$boardStop = Get-BoardOwnerStop -BoardOwner "$($Named.Owner)" -Owner $start.Owner -Login $start.Creator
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

# A Command beside this one, in-process, on the clone, with -Arguments of its own.
function Invoke-SetupCommand([string]$Command, [hashtable]$Arguments = @{}) {
    $global:LASTEXITCODE = 0
    & $Command -Root $Folder @Arguments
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

    $Step = @{ Number = 2; Name = 'setup' }
    # The run context names the new repository; no board setting of this session reaches it.
    foreach ($n in @(Select-KanbanKeys -Names @($Saved.Keys))) { Remove-Item -LiteralPath "Env:$n" }
    $env:GITHUB_REPOSITORY     = $repo.Slug
    $env:GITHUB_DEFAULT_BRANCH = $repo.DefaultBranch
    Push-Location -LiteralPath $Folder -StackName StartProject
    $Pushed = $true

    Invoke-SetupCommand "$PSScriptRoot/setup.ps1" -Arguments $(if ($Named) { @{ Board = $Board } } else { @{} })
    # Setup exits 0 when it claimed nothing, so the clone's own files say whether it did.
    if (Test-UnclaimedProject -Root $Folder -Template ($start.Template -split '/')[-1] -Name ($repo.Slug -split '/')[-1]) {
        throw "setup claimed nothing, so $($repo.Slug) still has the template's files — fix the reason setup printed above"
    }

    $Step = @{ Number = 3; Name = 'commit and push' }
    if (Test-SetupLeftChanges -StatusLines (Invoke-CloneGit @('status', '--porcelain'))) {
        $null = Invoke-CloneGit @('add', '-A')
        $null = Invoke-CloneGit @('commit', '--quiet', '-m', "chore: make $Name the project's own")
    }
    if (Test-CommitsToPush -CountLines @(Invoke-CloneGit @('rev-list', '--count', "origin/$($repo.DefaultBranch)..HEAD"))) {
        Write-Host "📤 Pushing the setup commit to $($repo.DefaultBranch)..." -ForegroundColor Cyan
        $null = Invoke-CloneGit @('push', '--quiet', 'origin', "HEAD:refs/heads/$($repo.DefaultBranch)")
    }

    $Step = @{ Number = 4; Name = 'protect' }
    Invoke-SetupCommand "$PSScriptRoot/protect.ps1"

    # Only in an organization: on your own account GitHub reports you as OWNER already.
    if ($start.Owner -ne $start.Creator) {
        $Step = @{ Number = 5; Name = 'owner access' }
        $access = Add-ProjectCollaborator -Repo $repo.Slug -Login $start.Creator
        if (-not $access.Added) {
            throw ("$($start.Creator) is not a direct collaborator of $($repo.Slug); GitHub shows a private organization " +
                "member as CONTRIBUTOR and the orchestrator would skip their issues ($($access.Error)). Fix it with: " +
                "gh api --method PUT repos/$($repo.Slug)/collaborators/$($start.Creator) -f permission=admin, or accept the invitation")
        }
    }

    $Step = @{ Number = 6; Name = 'secrets' }
    $readable  = @(Get-RepositorySecretNames -Repo $repo.Slug)
    # The project's own variables say whether it has a board, and what is still unset.
    $variables = Get-RepositoryVariables -Repo $repo.Slug
    $hasBoard  = (Resolve-BoardChoice -NumberSetting $variables['KANBAN_PROJECT_NUMBER'] -OwnerSetting $variables['KANBAN_PROJECT_OWNER']).Verdict -eq 'use'
    $wanted    = @(Get-WantedSecrets -Stored @(Get-OrchestratorSecretNames -Stored) -Optional @(Get-OrchestratorSecretNames -Optional) `
            -HasBoard $hasBoard -OwnerType $start.OwnerType)
    $missing   = @(Select-UnreadableNames -Wanted $wanted -Readable $readable)
    $unset     = @(Select-UnreadableNames -Wanted @(Get-OrchestratorVariableNames) -Readable @($variables.Keys))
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
