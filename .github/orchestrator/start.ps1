#Requires -Version 7.0
<#
.SYNOPSIS
    Start a project from the template with one command: a repository created from the
    template, cloned, set up, its setup commit pushed, and protected.

.DESCRIPTION
    The template is the repository this is run in when that one is a template repository,
    otherwise the template it was created from (its template_repository), so a project
    can start the next project. The new repository is <Owner>/<Name>.

    Before it creates anything it stops, saying which, when the folder is not empty, when
    the template is not a template repository, when the owner is not an organization (the
    orchestrator signs in as a GitHub App; SECURITY.md § GitHub App), or when the name is
    taken. Then:
      create  POST repos/<template>/generate (the default branch only, as one commit),
              and a bounded wait for that branch, since GitHub creates it asynchronously.
      1 clone          git clone of the new repository's clone_url into -Path.
      2 settings file  .env.example copied to .env in the clone (git-ignored), naming no
                       board, so setup creates one named after the repository.
      3 setup          setup.ps1, with the run context pointed at the new repository.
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
      7 secrets        one line per orchestrator secret and variable the new repository
                       cannot read (its own or its organization's).
    During steps 3–5 the run context names the new repository (GITHUB_REPOSITORY,
    GITHUB_DEFAULT_BRANCH, the clone as the current location, no KANBAN_* setting of this
    repository); the environment and location are put back when it ends.

    When a step after the creation fails it names the step and prints the command that
    finishes the job: this Command with -Resume, the same -Path and the same -Owner when given. Every step is safe to
    run again, so that command changes nothing that is already done. It never deletes
    what it created. It asks nothing, and reads and writes no secret value: it runs on
    your own `gh` login (repo, project and admin on the new repository; SECURITY.md § Secrets).

.PARAMETER Name
    The new repository's name.

.PARAMETER Owner
    The organization to create the repository under. Default: your gh login, which is a
    user account and so stops the start: the orchestrator's GitHub App reaches only an
    organization's board (SECURITY.md § GitHub App). When GitHub refuses that owner,
    nothing is created.

.PARAMETER Description
    The new repository's description. Empty: setup writes its placeholder.

.PARAMETER Private
    Create a private repository. Absent: public.

.PARAMETER Path
    The folder to clone into: it must not exist or be empty (with -Resume, it may hold the clone).

.PARAMETER Root
    The repository whose .env is read. Default: the repository this script is in.

.PARAMETER Resume
    Finish a start that failed after the repository was created: skips the name check,
    requires <Owner>/<Name> created from the same template, and runs the remaining steps.

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/start.ps1 -Name acme -Owner acme-org -Description 'Acme widgets' -Path ../acme

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/start.ps1 -Name acme -Owner acme-org -Path ../acme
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
Import-Settings -Root $Root

# The run context gives the template's slug; the REST reads and the creation are the module's.
if (-not (Get-Module Orchestrator)) { Import-Module "$PSScriptRoot\Orchestrator.psd1" }

$Folder = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
$Shown  = if ($Folder -match "[\s'`"]") { "'$($Folder.Replace("'", "''"))'" } else { $Folder }
$Given  = if ($Owner) { " -Owner $Owner" } else { '' }
$Finish = "pwsh -NoProfile -File .github/orchestrator/start.ps1 -Name $Name$Given -Path $Shown -Resume"

function Test-EmptyFolder([string]$Dir) {
    return -not (Test-Path -LiteralPath $Dir) -or -not (Get-ChildItem -LiteralPath $Dir -Force | Select-Object -First 1)
}

function Stop-Start([string]$Message) {
    Write-Host "❌ $Message" -ForegroundColor Red
    exit 1
}

# ── Before anything is created ────────────────────────────────────────────────

if (-not $Resume -and -not (Test-EmptyFolder $Folder)) {
    Stop-Start "$Folder is not empty — clone into a new or empty folder"
}
$start = Get-ProjectStart -Name $Name -Owner $Owner -Resume:$Resume
if ($start.Stop) { Stop-Start $start.Stop }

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
        if ($origin -ne $repo.CloneUrl) { throw "$Folder is not a clone of $($repo.Slug) (its origin is '$origin', not '$($repo.CloneUrl)')" }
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

    # The run context names the new repository; nothing of this repository's .env reaches it.
    foreach ($n in @($Saved.Keys | Where-Object { "$_" -like 'KANBAN_*' })) { Remove-Item -LiteralPath "Env:$n" }
    $env:GITHUB_REPOSITORY     = $repo.Slug
    $env:GITHUB_DEFAULT_BRANCH = $repo.DefaultBranch
    Push-Location -LiteralPath $Folder -StackName StartProject
    $Pushed = $true

    $Step = @{ Number = 3; Name = 'setup' }
    Invoke-SetupCommand "$PSScriptRoot/setup.ps1"

    $Step = @{ Number = 4; Name = 'commit and push' }
    if (Invoke-CloneGit @('status', '--porcelain')) {
        $null = Invoke-CloneGit @('add', '-A')
        $null = Invoke-CloneGit @('commit', '--quiet', '-m', "chore: make $Name the project's own")
    }
    if ([int]@(Invoke-CloneGit @('rev-list', '--count', "origin/$($repo.DefaultBranch)..HEAD"))[0] -gt 0) {
        Write-Host "📤 Pushing the setup commit to $($repo.DefaultBranch)..." -ForegroundColor Cyan
        $null = Invoke-CloneGit @('push', '--quiet', 'origin', "HEAD:refs/heads/$($repo.DefaultBranch)")
    }

    $Step = @{ Number = 5; Name = 'protect' }
    Invoke-SetupCommand "$PSScriptRoot/protect.ps1"

    # Get-ProjectStart has stopped any owner that is not an organization, so the owner here
    # is one: on a user's own repository the creator would already read as OWNER.
    $Step = @{ Number = 6; Name = 'owner access' }
    $access = Add-ProjectCollaborator -Repo $repo.Slug -Login $start.Creator
    if (-not $access.Added) {
        throw ("$($start.Creator) is not a direct collaborator of $($repo.Slug); GitHub shows a private organization " +
            "member as CONTRIBUTOR and the orchestrator would skip their issues ($($access.Error)). Fix it with: " +
            "gh api --method PUT repos/$($repo.Slug)/collaborators/$($start.Creator) -f permission=admin, or accept the invitation")
    }

    $Step = @{ Number = 7; Name = 'secrets' }
    $readable  = @(Get-RepositorySecretNames -Repo $repo.Slug)
    $missing   = @(Get-OrchestratorSecretNames -Stored | Where-Object { $_ -notin $readable })
    $variables = @(Get-RepositoryVariableNames -Repo $repo.Slug)
    $unset     = @(Get-OrchestratorVariableNames | Where-Object { $_ -notin $variables })
} catch {
    $Failed = "$($_.Exception.Message)"
} finally {
    if ($Pushed) { Pop-Location -StackName StartProject }
    $now = [Environment]::GetEnvironmentVariables('Process')
    foreach ($n in @($now.Keys)) { if (-not $Saved.Contains($n)) { Remove-Item -LiteralPath "Env:$n" } }
    foreach ($n in @($Saved.Keys)) { [Environment]::SetEnvironmentVariable($n, $Saved[$n]) }
}

if ($Failed) {
    Write-Host "❌ Step $($Step.Number) ($($Step.Name)) failed: $Failed" -ForegroundColor Red
    Write-Host "   Finish the job with: $Finish" -ForegroundColor Yellow
    exit 1
}

Write-Host ""
Write-Host "✅ $($repo.Slug) is set up and protected, in $Folder." -ForegroundColor Green
foreach ($secret in $missing) {
    Write-Host "Add the Actions secret $secret to $($repo.Slug) — SECURITY.md § Secrets" -ForegroundColor Yellow
}
foreach ($variable in $unset) {
    Write-Host "Add the Actions variable $variable to $($repo.Slug) — SECURITY.md § GitHub App" -ForegroundColor Yellow
}
exit 0
