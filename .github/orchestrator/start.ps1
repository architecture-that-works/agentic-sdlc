#Requires -Version 7.0

<#
.SYNOPSIS
    Start a project from the template with one command: create the repository, clone it, set
    it up, push the setup commit and protect the default branch.

.DESCRIPTION
    Creates <Owner>/<Name> on GitHub from the template of the repository it acts on, clones it
    into -Path, runs setup.ps1 there, pushes what setup wrote as one commit to the default
    branch, and runs protect.ps1. In an organization it also makes you a direct admin
    collaborator, because the orchestrator skips the issues of a member whose membership is
    private. It ends with one line per secret or variable you still have to add.

    It runs on your own `gh` login, with the repo, project and workflow scopes
    (.github/orchestrator/README.md § The `gh` login). It asks nothing, and reads and writes no
    secret value.

    It checks the folder, the name, the owner and the board before it creates anything, and
    never deletes what it created. When a later step fails it names the step and prints the
    command that finishes the job, with -Resume.

    Exit codes: 0 when every step succeeded, 1 when one failed or nothing could be created.

.PARAMETER Name
    The new repository's name.

.PARAMETER Owner
    The owner of the new repository: an organization or your own account. Default: your own
    account.

.PARAMETER Description
    The new repository's description. Empty: setup writes its placeholder.

.PARAMETER Private
    Create a private repository. Default: public. On GitHub's Free plan a private repository
    has no branch protection (SECURITY.md § Private repository on GitHub Free).

.PARAMETER Path
    The folder to clone into: it must not exist or be empty. With -Resume it may hold your
    clone, made over HTTPS or SSH; its origin is left as it is.

.PARAMETER Board
    An existing board of the new repository's owner, as <owner>/<number>, such as acme-org/5;
    @me is your login, quoted in PowerShell: '@me/5'. Default: a new board in an organization,
    none on your own account.

.PARAMETER Root
    The template, or a project created from it. Default: the repository this script is in.

.PARAMETER Resume
    Finish a start that failed after the repository was created, or set up a repository made
    with GitHub's Use this template button.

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

if (-not (Get-Module Orchestrator)) { Import-Module "$PSScriptRoot\Orchestrator.psd1" }

# ── Decisions ─────────────────────────────────────────────────────────────────

function Get-ResumeCommand {
    param([string]$Name, [string]$Owner = '', [string]$Board = '', [string]$Folder)
    $given = if ($Owner) { " -Owner $Owner" } else { '' }
    if ($Board) { $given += " -Board $Board" }
    return "pwsh -NoProfile -File .github/orchestrator/start.ps1 -Name $Name$given -Path $(ConvertTo-FolderArgument $Folder) -Resume"
}

function Get-FolderStop {
    param([bool]$Resume, [bool]$Empty, [string]$Folder)
    if (-not $Resume -and -not $Empty) { return "$Folder is not empty — clone into a new or empty folder" }
    return ''
}

# The host is checked here: Get-SlugFromRemoteUrl does not judge it.
function Get-CloneMismatch {
    param([string]$Origin, [object]$Repository, [string]$Folder)
    if ($Origin -eq $Repository.CloneUrl) { return '' }
    $onGitHub = $Origin -match '^(https://github\.com/|git@github\.com:|ssh://git@github\.com/)[^/:]+/[^/]+$'
    if ($onGitHub -and (Get-SlugFromRemoteUrl -Url $Origin) -eq $Repository.Slug) { return '' }
    return "$Folder is not a clone of $($Repository.Slug) (its origin is '$Origin', not '$($Repository.CloneUrl)')"
}

# No sign-in of one account's GitHub App reaches another account's board.
function Get-BoardOwnerStop {
    param([string]$BoardOwner = '', [string]$Owner, [string]$Login)
    if (-not $BoardOwner) { return '' }
    $account = Get-ProjectOwner -Configured $BoardOwner -RepositoryOwner $Login
    if ($account -eq $Owner) { return '' }
    return "-Board names a board of $account, but the new repository belongs to $Owner — name a board of $Owner, or leave -Board out"
}

# A board a user owns is the only one the App cannot reach, so only it needs the optional secret.
function Get-WantedSecrets {
    param([string[]]$Stored = @(), [string[]]$Optional = @(), [bool]$HasBoard, [string]$OwnerType = '')
    return @($Stored) + @(if ($HasBoard -and $OwnerType -eq 'User') { $Optional })
}

function Select-UnreadableNames {
    param([string[]]$Wanted = @(), [string[]]$Readable = @())
    return @($Wanted | Where-Object { $_ -notin $Readable })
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

function Invoke-CloneGit([string[]]$GitArgs) {
    $out = & git -C $Folder @GitArgs 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') failed: $(($out | Out-String).Trim())" }
    return @($out | ForEach-Object { "$_" })
}

# The clone signs in on the same `gh` login as the API calls: the empty value clears every helper
# set before it, and only the clone's own config is written.
$GhCredentialKey    = 'credential.https://github.com.helper'
$GhCredentialValues = @('', '!gh auth git-credential')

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
    foreach ($n in @($Saved.Keys | Where-Object { "$_" -like 'KANBAN_*' })) { Remove-Item -LiteralPath "Env:$n" }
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
    if (Invoke-CloneGit @('status', '--porcelain')) {
        $null = Invoke-CloneGit @('add', '-A')
        $null = Invoke-CloneGit @('commit', '--quiet', '-m', "chore: make $Name the project's own")
    }
    if ([int]@(Invoke-CloneGit @('rev-list', '--count', "origin/$($repo.DefaultBranch)..HEAD"))[0] -gt 0) {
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
    foreach ($n in @($now.Keys | Where-Object { -not $Saved.Contains($_) })) { Remove-Item -LiteralPath "Env:$n" }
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
