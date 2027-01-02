#Requires -Version 7.0

<#
.SYNOPSIS
    Protect the main branch, set the repository's merge settings, and switch on secret scanning
    and push protection.

.DESCRIPTION
    Run it once after setup, on your own `gh` login, which needs admin rights on the repository;
    running it again is safe. It sets:
      - branch protection on main, for admins too: every change goes through a pull request,
        the checks in RequiredChecks (.github/orchestrator/lib/Config.ps1) must pass, and a
        path in .github/CODEOWNERS needs its owner's review. A branch need not be up to date;
      - squash merging only, and merged branches deleted;
      - secret scanning and push protection.

    GitHub's Free plan has no branch protection for a private repository. The command then warns,
    applies the rest and exits 0 (SECURITY.md § Private repository on GitHub Free).

    It ends by reading back what it set and naming each governance path that has no code owner.

    Exit codes: 0 when the settings are applied or the plan does not offer them; 1 when the
    repository cannot be read or GitHub refuses a setting its plan does offer.

.PARAMETER Root
    The repository to act on. Default: the repository this script is in.

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/protect.ps1
#>
param([string]$Root = '')

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot\TargetFolder.ps1"
$TargetFolder = Set-TargetFolder -Root $Root

if (-not (Get-Module Orchestrator)) { Import-Module "$PSScriptRoot\Orchestrator.psd1" }

function Write-RequestBody([string]$Json) {
    $file = [System.IO.Path]::GetTempFileName()
    Set-Content -LiteralPath $file -Value $Json -Encoding utf8NoBOM
    return $file
}

# ── Decisions ──────────────────────────────────────────────────────────────────

function New-Finding([bool]$Ok, [string]$Text) { [pscustomobject]@{ Ok = $Ok; Text = $Text } }

function ConvertTo-Repository {
    param([string]$Json, [int]$ExitCode)
    if ($ExitCode -ne 0) { return $null }
    try { return $Json | ConvertFrom-Json } catch { return $null }
}

# Secret scanning is free on a public repository only; any other needs GitHub Secret Protection.
function Get-SecretScanningRefusal {
    param([string]$Visibility = '')
    if ($Visibility -eq 'public') { return 'error' }
    return 'warning'
}

# A public repository has branch protection on every plan; the Free plan has none for any other.
function Get-ProtectionRefusal {
    param([string]$Visibility = '')
    if ($Visibility -eq 'public') { return 'error' }
    return 'warning'
}

function Get-ProtectionFindings {
    param([object]$Protection, [string[]]$Required = @(), [object]$AppId)
    $checks   = @($Protection.required_status_checks.checks | Where-Object { $_ })
    $missing  = @($Required | Where-Object { $_ -notin $checks.context })
    # Present, but open to any source (app_id null) or pinned to another app.
    $unpinned = @($Required | Where-Object { $_ -notin $missing } | Where-Object {
            $name = $_
            @($checks | Where-Object { $_.context -eq $name -and $null -ne $_.app_id -and $_.app_id -eq $AppId }).Count -eq 0
        })
    if ($missing.Count -gt 0) { New-Finding $false "  ⚠️  Missing required checks: $($missing -join ', ')" }
    if ($unpinned.Count -gt 0) { New-Finding $false "  ⚠️  Required checks not pinned to GitHub Actions: $($unpinned -join ', ')" }
    if ($missing.Count -eq 0 -and $unpinned.Count -eq 0) { New-Finding $true "  ✅ All $($Required.Count) required status checks configured." }
    if ($Protection.required_status_checks.strict) {
        New-Finding $false "  ⚠️  Branches are still required to be up to date before merging (strict on) — re-run protect to turn it off."
    } else {
        New-Finding $true "  ✅ Up-to-date requirement off (branches need not be up to date before merging)."
    }
    if ($Protection.required_pull_request_reviews) {
        New-Finding $true "  ✅ Pull request requirement configured."
    } else {
        New-Finding $false "  ⚠️  Pull request requirement not configured."
    }
    if ($Protection.required_pull_request_reviews.require_code_owner_reviews) {
        New-Finding $true "  ✅ Code-owner review required (require_code_owner_reviews: true)."
    } else {
        New-Finding $false "  ⚠️  Code-owner review not required — re-run protect."
    }
    if ($Protection.enforce_admins.enabled) {
        New-Finding $true "  ✅ Admin bypass disabled (enforce_admins: true)."
    } else {
        New-Finding $false "  ⚠️  Admin bypass not disabled — enforce_admins may be false."
    }
}

function Get-MergeSettingFindings {
    param([System.Collections.IDictionary]$Want, [object]$Settings)
    $text = { param($V) if ($V -is [bool]) { "$V".ToLowerInvariant() } else { "$V" } }
    foreach ($key in $Want.Keys) {
        $wanted = $Want[$key]
        $got    = if ($Settings) { $Settings.$key } else { $null }
        $shown  = if ($null -ne $got) { & $text $got } else { 'unknown' }
        if ($null -ne $got -and $got -eq $wanted) {
            New-Finding $true "  ✅ Merge setting ${key}: $shown."
        } else {
            New-Finding $false "  ⚠️  Merge setting ${key}: $shown (wanted $(& $text $wanted))."
        }
    }
}

function Get-SecretScanningFindings {
    param([object]$Settings)
    $security = if ($Settings) { $Settings.security_and_analysis } else { $null }
    foreach ($feature in @(
            @{ Key = 'secret_scanning'; Name = 'Secret scanning' },
            @{ Key = 'secret_scanning_push_protection'; Name = 'Push protection' }
        )) {
        $status = if ($security) { "$($security.($feature.Key).status)" } else { '' }
        if ($status -eq 'enabled') {
            New-Finding $true "  ✅ $($feature.Name) enabled ($($feature.Key): enabled)."
        } else {
            $shown = if ($status) { $status } else { 'unknown' }
            New-Finding $false "  ⚠️  $($feature.Name) not enabled ($($feature.Key): $shown)."
        }
    }
}

function Get-CodeOwnersFindings {
    param([string[]]$Uncovered = @())
    $missing = @($Uncovered | Where-Object { $_ })
    if ($missing.Count -gt 0) {
        New-Finding $false "  ⚠️  CODEOWNERS leaves governance paths without a code owner: $($missing -join ', ')"
    }
}

function Write-Findings([object[]]$Findings) {
    foreach ($finding in $Findings) {
        Write-Host $finding.Text -ForegroundColor $(if ($finding.Ok) { 'Green' } else { 'Yellow' })
    }
}

# ── Resolve repo ───────────────────────────────────────────────────────────────

$Repo = (Get-OrchestratorContext).Repo
if (-not $Repo) {
    Write-Error "Could not determine the repository — set GITHUB_REPOSITORY or add a git 'origin' remote."
    exit 1
}
$RepoJson = gh api "repos/$Repo" 2>&1 | Out-String
$RepoInfo = ConvertTo-Repository -Json $RepoJson -ExitCode $LASTEXITCODE
if (-not $RepoInfo) {
    Write-Error "Could not read repository '$Repo': $($RepoJson.Trim()) — ensure 'gh auth login' has been run."
    exit 1
}

$Branch   = "main"
$Required = @((Get-OrchestratorContext).RequiredChecks)
if ($Required.Count -eq 0) {
    Write-Error "RequiredChecks in .github/orchestrator/lib/Config.ps1 is empty."
    exit 1
}
$AppId = (Get-OrchestratorContext).RequiredChecksAppId
if (-not $AppId) {
    Write-Error "RequiredChecksAppId in .github/orchestrator/lib/Config.ps1 is empty."
    exit 1
}

Write-Host ""
Write-Host "🔒 Applying branch protection to '$Branch' in '$Repo'..." -ForegroundColor Cyan
Write-Host "   Required checks: $($Required -join ', ') — pinned to GitHub Actions (app $AppId)" -ForegroundColor DarkGray

# ── Build protection body ──────────────────────────────────────────────────────

$BodyObject = [ordered]@{
    required_status_checks           = [ordered]@{
        # A pull request held for the owner stays mergeable after another one merges.
        strict = $false
        # Bare names (contexts) leave a check that has not yet reported open to any source (#507).
        checks = @($Required | ForEach-Object { [ordered]@{ context = $_; app_id = $AppId } })
    }
    enforce_admins                   = $true
    required_pull_request_reviews    = [ordered]@{
        required_approving_review_count = 0
        dismiss_stale_reviews           = $false
        # With a count of 0 only a code owner's path needs a review, so the App still merges the rest (#615).
        require_code_owner_reviews      = $true
        require_last_push_approval      = $false
    }
    restrictions                     = $null
    allow_force_pushes               = $false
    allow_deletions                  = $false
    required_linear_history          = $false
    required_conversation_resolution = $false
}

$BodyFile = Write-RequestBody ($BodyObject | ConvertTo-Json -Depth 10)

# ── Apply via GitHub API ────────────────────────────────────────────────────────

$Result = gh api --method PUT "repos/$Repo/branches/$Branch/protection" --input $BodyFile 2>&1 | Out-String
$Exit = $LASTEXITCODE
Remove-Item -LiteralPath $BodyFile -ErrorAction SilentlyContinue
$ProtectionApplied = $Exit -eq 0
if ($ProtectionApplied) {
    Write-Host "  ✅ Branch protection applied." -ForegroundColor Green
} elseif ((Get-ProtectionRefusal -Visibility "$($RepoInfo.visibility)") -eq 'error') {
    Write-Error "Failed to apply branch protection:`n$Result"
    exit 1
} else {
    Write-Host "  ⚠️  This repository has no branch protection: GitHub's Free plan offers none for a private repository; the human:approval label is the only hold." -ForegroundColor Yellow
}

# ── Merge settings ─────────────────────────────────────────────────────────────
# Before secret scanning: a refusal there then leaves these applied.

Write-Host ""
Write-Host "🔒 Setting merge settings in '$Repo'..." -ForegroundColor Cyan

$MergeSettings = [ordered]@{
    allow_squash_merge          = $true
    allow_merge_commit          = $false
    allow_rebase_merge          = $false
    squash_merge_commit_title   = 'PR_TITLE'
    squash_merge_commit_message = 'COMMIT_MESSAGES'
    delete_branch_on_merge      = $true
    allow_update_branch         = $true
}

$MergeFile = Write-RequestBody ($MergeSettings | ConvertTo-Json)
$MergeResult = gh api --method PATCH "repos/$Repo" --input $MergeFile 2>&1 | Out-String
$Exit = $LASTEXITCODE
Remove-Item -LiteralPath $MergeFile -ErrorAction SilentlyContinue
if ($Exit -ne 0) {
    Write-Error "Failed to apply merge settings:`n$MergeResult"
    exit 1
}
# The answer holds the new settings; a read straight after may still serve the old ones.
$MergeAnswer = ConvertTo-Repository -Json $MergeResult -ExitCode $Exit

Write-Host "  ✅ Merge settings applied." -ForegroundColor Green

# ── Secret scanning and push protection ────────────────────────────────────────

Write-Host ""
Write-Host "🔒 Switching on secret scanning and push protection in '$Repo'..." -ForegroundColor Cyan

$SecurityFile = Write-RequestBody ([ordered]@{
    security_and_analysis = [ordered]@{
        secret_scanning                 = [ordered]@{ status = 'enabled' }
        secret_scanning_push_protection = [ordered]@{ status = 'enabled' }
    }
} | ConvertTo-Json -Depth 5)

$SecurityResult = gh api --method PATCH "repos/$Repo" --input $SecurityFile 2>&1 | Out-String
$Exit = $LASTEXITCODE
Remove-Item -LiteralPath $SecurityFile -ErrorAction SilentlyContinue
$SecurityApplied = $Exit -eq 0
if (-not $SecurityApplied) {
    if ((Get-SecretScanningRefusal -Visibility "$($RepoInfo.visibility)") -eq 'error') {
        Write-Error "Failed to switch on secret scanning and push protection:`n$SecurityResult"
        exit 1
    }
    Write-Host "  ⚠️  This repository has no secret scanning: GitHub Secret Protection provides it for a private repository." -ForegroundColor Yellow
} else {
    Write-Host "  ✅ Secret scanning and push protection switched on." -ForegroundColor Green
}

# ── Verify ─────────────────────────────────────────────────────────────────────

Write-Host ""
Write-Host "🔍 Verifying branch protection and secret scanning..." -ForegroundColor Cyan

# A private repository on the Free plan has no branch rules to read back.
if ($ProtectionApplied) {
    $VerifyJson = gh api "repos/$Repo/branches/$Branch/protection" 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Host "  ⚠️  Could not verify: $($VerifyJson.Trim())" -ForegroundColor Yellow
    } else {
        $Protection = $VerifyJson | ConvertFrom-Json
        Write-Findings @(Get-ProtectionFindings -Protection $Protection -Required $Required -AppId $AppId)
    }
}

Write-Findings @(Get-MergeSettingFindings -Want $MergeSettings -Settings $MergeAnswer)

# A refused change has no answer to verify, so only then is the repository read again.
if ($SecurityApplied) {
    $SecuritySettings = ConvertTo-Repository -Json $SecurityResult -ExitCode $Exit
} else {
    $SecurityJson = gh api "repos/$Repo" 2>&1 | Out-String
    $SecuritySettings = ConvertTo-Repository -Json $SecurityJson -ExitCode $LASTEXITCODE
}
Write-Findings @(Get-SecretScanningFindings -Settings $SecuritySettings)

# A governance path without a code owner merges with no review.
$CodeOwnersPath = Join-Path $TargetFolder '.github/CODEOWNERS'
$CodeOwnersText = if (Test-Path -LiteralPath $CodeOwnersPath -PathType Leaf) { Get-Content -LiteralPath $CodeOwnersPath -Raw } else { '' }
Write-Findings @(Get-CodeOwnersFindings -Uncovered @(Get-UncoveredGovernancePaths -Text $CodeOwnersText))

Write-Host ""
Write-Host "✅ Done. Verify anytime with:" -ForegroundColor Green
Write-Host "   gh api repos/$Repo/branches/$Branch/protection" -ForegroundColor DarkGray
Write-Host ""
exit 0
