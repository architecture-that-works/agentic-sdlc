#Requires -Version 7.0
<#
.SYNOPSIS
    Apply branch-protection rules to the main branch, set the repository's merge settings,
    and switch on secret scanning and push protection.

.DESCRIPTION
    Configures branch protection on 'main' with:
      - Required status checks: RequiredChecks in .github/orchestrator/lib/Config.ps1
        (today lint, typecheck, test, audit, checks, eval; eval is skipped — reported as
        success — on PRs that touch no model-facing path), each pinned to GitHub Actions
        (RequiredChecksAppId), so no other app or commit status can satisfy it. The PUT
        replaces the whole set, so a re-run pins a check left open to any source
      - A branch need not be up to date before merging (strict off), so a pull request held
        for the owner stays mergeable after another one merges. GitHub still blocks a merge
        with a conflict or with a failed or missing required check, and ci.yml runs on
        every push to the default branch, so two changes that only fail together show up on
        the first merge
      - Require a pull request before merging (no approval count required), with no
        bypass allowances for any user, team or app — every change, the orchestrator's
        included, reaches the default branch through a pull request
      - Enforce all rules for admins too (no admin bypass)

    It then sets the merge settings, in a call of its own, so a merge by hand lands like the
    orchestrator's: squash merging only (no merge commits, no rebase merging), the pull
    request's title as the squash commit's title with the commits' messages as its body,
    merged branches deleted, and the "Update branch" button always offered.

    Last it switches on secret scanning and push protection, so GitHub refuses any push that holds a secret.
    A private repository gets them only if its owner buys GitHub Secret Protection; the branch rules
    and the merge settings, which come first, apply regardless.

    These are one-time settings. The owner runs this once from a terminal
    with their own `gh` login, which needs repository admin rights. No workflow applies
    them, and no admin-capable credential is stored as an Actions secret for it (SECURITY.md
    § GitHub App: the orchestrator's App holds no Administration permission).

    Run via:  pwsh -NoProfile -File .github/orchestrator/protect.ps1
    Verify:   gh api repos/{owner}/{repo}/branches/main/protection
              gh api repos/{owner}/{repo} --jq .security_and_analysis
              gh api repos/{owner}/{repo}   (merge settings: allow_squash_merge, …)

.PARAMETER Root
    The repository root whose .env is read. Default: the repository this script is in.

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/protect.ps1
#>
param([string]$Root = '')

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot\Settings.ps1"
Import-Settings -Root $Root

# The required check names live once, in the orchestrator config (RequiredChecks, #373):
# ship waits for the same list on the commit it pushed.
if (-not (Get-Module Orchestrator)) { Import-Module "$PSScriptRoot\Orchestrator.psd1" }

# ── Resolve repo ───────────────────────────────────────────────────────────────
# The slug comes from the run context, resolved without GraphQL; the
# visibility from the REST repository read.

$Repo = (Get-OrchestratorContext).Repo
if (-not $Repo) {
    Write-Error "Could not determine the repository — set GITHUB_REPOSITORY or add a git 'origin' remote."
    exit 1
}
$RepoJson = gh api "repos/$Repo" 2>&1 | Out-String
$RepoInfo = $null
if ($LASTEXITCODE -eq 0) {
    try { $RepoInfo = $RepoJson | ConvertFrom-Json } catch { $RepoInfo = $null }
}
if (-not $RepoInfo) {
    Write-Error "Could not read repository '$Repo': $($RepoJson.Trim()) — ensure 'gh auth login' has been run."
    exit 1
}
# Only a public repository has secret scanning at no cost; private and internal ones need
# GitHub Secret Protection, so a refusal there is reported rather than treated as an error.
$IsPublic = "$($RepoInfo.visibility)" -eq 'public'

# A JSON request body, as a file gh sends with --input.
function Write-RequestBody([string]$Json) {
    $file = [System.IO.Path]::GetTempFileName()
    Set-Content -LiteralPath $file -Value $Json -Encoding utf8NoBOM
    return $file
}

$Branch   = "main"
# Job names in ci.yml, from RequiredChecks in lib/Config.ps1 — the one list.
$Required = @((Get-OrchestratorContext).RequiredChecks)
if ($Required.Count -eq 0) {
    Write-Error "RequiredChecks in .github/orchestrator/lib/Config.ps1 is empty."
    exit 1
}
# The one source every required check counts from: GitHub Actions (RequiredChecksAppId).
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
        strict = $false
        # Each check with its source: bare names (contexts) leave a check that has not yet
        # reported open to any source (#507).
        checks = @($Required | ForEach-Object { [ordered]@{ context = $_; app_id = $AppId } })
    }
    enforce_admins                   = $true
    required_pull_request_reviews    = [ordered]@{
        required_approving_review_count = 0
        dismiss_stale_reviews           = $false
        # false: the orchestrator's App merges the PRs it may merge alone with no review, so
        # requiring code-owner review would block every one of them. Enforcement is delegated
        # to the human:approval label (GovernancePaths in lib/Config.ps1) instead.
        require_code_owner_reviews      = $false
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
if ($Exit -ne 0) {
    Write-Error "Failed to apply branch protection:`n$Result"
    exit 1
}

Write-Host "  ✅ Branch protection applied." -ForegroundColor Green

# ── Merge settings ─────────────────────────────────────────────────────────────
# A call of its own, after the branch rules and before secret scanning: a refusal of
# secret scanning then leaves these applied. They depend on no plan, so a failure is an error.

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

Write-Host "  ✅ Merge settings applied." -ForegroundColor Green

# ── Secret scanning and push protection ────────────────────────────────────────
# Applied after the branch rules, so even a refused run leaves main protected.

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
if ($Exit -ne 0) {
    if ($IsPublic) {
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

$VerifyJson = gh api "repos/$Repo/branches/$Branch/protection" 2>&1 | Out-String
if ($LASTEXITCODE -ne 0) {
    Write-Host "  ⚠️  Could not verify: $($VerifyJson.Trim())" -ForegroundColor Yellow
    exit 0
}

$Protection = $VerifyJson | ConvertFrom-Json
$Checks     = @($Protection.required_status_checks.checks | Where-Object { $_ })
$Missing    = @($Required | Where-Object { $_ -notin $Checks.context })
# A check present but open to any source (app_id null) or pinned to another app.
$Unpinned   = @($Required | Where-Object { $_ -notin $Missing } | Where-Object {
        $name = $_
        @($Checks | Where-Object { $_.context -eq $name -and $null -ne $_.app_id -and $_.app_id -eq $AppId }).Count -eq 0
    })

if ($Missing.Count -gt 0) {
    Write-Host "  ⚠️  Missing required checks: $($Missing -join ', ')" -ForegroundColor Yellow
}
if ($Unpinned.Count -gt 0) {
    Write-Host "  ⚠️  Required checks not pinned to GitHub Actions: $($Unpinned -join ', ')" -ForegroundColor Yellow
}
if ($Missing.Count -eq 0 -and $Unpinned.Count -eq 0) {
    Write-Host "  ✅ All $($Required.Count) required status checks configured." -ForegroundColor Green
}

if ($Protection.required_status_checks.strict) {
    Write-Host "  ⚠️  Branches are still required to be up to date before merging (strict on) — re-run protect to turn it off." -ForegroundColor Yellow
} else {
    Write-Host "  ✅ Up-to-date requirement off (branches need not be up to date before merging)." -ForegroundColor Green
}

if ($Protection.required_pull_request_reviews) {
    Write-Host "  ✅ Pull request requirement configured." -ForegroundColor Green
} else {
    Write-Host "  ⚠️  Pull request requirement not configured." -ForegroundColor Yellow
}

if ($Protection.enforce_admins.enabled) {
    Write-Host "  ✅ Admin bypass disabled (enforce_admins: true)." -ForegroundColor Green
} else {
    Write-Host "  ⚠️  Admin bypass not disabled — enforce_admins may be false." -ForegroundColor Yellow
}

$RepoSettingsJson = gh api "repos/$Repo" 2>&1 | Out-String
$Security = $null
$RepoSettings = $null
if ($LASTEXITCODE -eq 0) {
    try {
        $RepoSettings = $RepoSettingsJson | ConvertFrom-Json
        $Security = $RepoSettings.security_and_analysis
    } catch { $Security = $null; $RepoSettings = $null }
}
foreach ($Key in $MergeSettings.Keys) {
    $Want = $MergeSettings[$Key]
    $Got  = if ($RepoSettings) { $RepoSettings.$Key } else { $null }
    $Text  = { param($V) if ($V -is [bool]) { "$V".ToLowerInvariant() } else { "$V" } }
    $Shown = if ($null -ne $Got) { & $Text $Got } else { 'unknown' }
    if ($null -ne $Got -and $Got -eq $Want) {
        Write-Host "  ✅ Merge setting ${Key}: $Shown." -ForegroundColor Green
    } else {
        Write-Host "  ⚠️  Merge setting ${Key}: $Shown (wanted $(& $Text $Want))." -ForegroundColor Yellow
    }
}
foreach ($Feature in @(
        @{ Key = 'secret_scanning'; Name = 'Secret scanning' },
        @{ Key = 'secret_scanning_push_protection'; Name = 'Push protection' }
    )) {
    $Status = if ($Security) { "$($Security.($Feature.Key).status)" } else { '' }
    if ($Status -eq 'enabled') {
        Write-Host "  ✅ $($Feature.Name) enabled ($($Feature.Key): enabled)." -ForegroundColor Green
    } else {
        $Shown = if ($Status) { $Status } else { 'unknown' }
        Write-Host "  ⚠️  $($Feature.Name) not enabled ($($Feature.Key): $Shown)." -ForegroundColor Yellow
    }
}

Write-Host ""
Write-Host "✅ Done. Verify anytime with:" -ForegroundColor Green
Write-Host "   gh api repos/$Repo/branches/$Branch/protection" -ForegroundColor DarkGray
Write-Host ""
exit 0
