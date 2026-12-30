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
      - Require a pull request before merging, with no bypass allowances for any user,
        team or app — every change, the orchestrator's included, reaches the default branch
        through a pull request
      - Require a code owner's approving review (require_code_owner_reviews), with no
        general approval count (0). .github/CODEOWNERS is written from GovernancePaths, so
        GitHub asks for a person's review exactly on a pull request that changes a
        governance path, and the orchestrator's App still merges a pull request that changes
        only writable paths on its own. The human:approval label stays the second hold
      - Enforce all rules for admins too (no admin bypass)

    GitHub's Free plan offers no branch protection for a private repository, so GitHub
    refuses the branch rules there. The command then prints one warning that the repository
    has no branch protection and that the human:approval label is the only hold, applies the
    merge settings, tries secret scanning (refused with another warning unless the owner buys
    GitHub Secret Protection) and exits 0. On a public repository a refusal of the branch
    rules is an error. SECURITY.md § Private repository on GitHub Free says what such a
    repository lacks and what the Team plan adds.

    It then sets the merge settings, in a call of its own, so a merge by hand lands like the
    orchestrator's: squash merging only (no merge commits, no rebase merging), the pull
    request's title as the squash commit's title with the commits' messages as its body,
    merged branches deleted, and the "Update branch" button always offered.

    Last it switches on secret scanning and push protection, so GitHub refuses any push that holds a secret.
    A private repository gets them only if its owner buys GitHub Secret Protection.

    These are one-time settings. The owner runs this once from a terminal
    with their own `gh` login, which needs repository admin rights. No workflow applies
    them, and no admin-capable credential is stored as an Actions secret for it (SECURITY.md
    § GitHub App: the orchestrator's App holds no Administration permission).

    Run via:  pwsh -NoProfile -File .github/orchestrator/protect.ps1
    It ends by naming each GovernancePaths entry that .github/CODEOWNERS leaves without a
    code owner (.github/checks/check-codeowners.ps1 fails CI on the same).

    Verify:   gh api repos/{owner}/{repo}/branches/main/protection
              gh api repos/{owner}/{repo} --jq .security_and_analysis
              gh api repos/{owner}/{repo}   (merge settings: allow_squash_merge, …)

.PARAMETER Root
    The root of the repository this Command acts on, from any folder, whose .env and
    .github/CODEOWNERS are read. Default: the repository this script is in.

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/protect.ps1
#>
param([string]$Root = '')

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot\Settings.ps1"
. "$PSScriptRoot\TargetFolder.ps1"
$TargetFolder = Set-TargetFolder -Root $Root
Import-Settings -Root $TargetFolder

# The required check names live once, in the orchestrator config (RequiredChecks, #373):
# ship waits for the same list on the commit it pushed.
if (-not (Get-Module Orchestrator)) { Import-Module "$PSScriptRoot\Orchestrator.psd1" }

# A JSON request body, as a file gh sends with --input.
function Write-RequestBody([string]$Json) {
    $file = [System.IO.Path]::GetTempFileName()
    Set-Content -LiteralPath $file -Value $Json -Encoding utf8NoBOM
    return $file
}

# ── Decisions ──────────────────────────────────────────────────────────────────
# A finding is one verification line: Ok (shown green) or not (shown yellow), and its Text.

function New-Finding([bool]$Ok, [string]$Text) { [pscustomobject]@{ Ok = $Ok; Text = $Text } }

# Pure: the repository a `gh api repos/{owner}/{repo}` call answered, from its output and
# exit code — $null when the call failed or the output is not JSON.
function ConvertTo-Repository {
    param([string]$Json, [int]$ExitCode)
    if ($ExitCode -ne 0) { return $null }
    try { return $Json | ConvertFrom-Json } catch { return $null }
}

# Pure: what a refusal to switch on secret scanning is, from the repository's visibility.
# Only a public repository has secret scanning at no cost: there a refusal is an 'error'.
# Private and internal ones need GitHub Secret Protection, so there it is a 'warning'.
function Get-SecretScanningRefusal {
    param([string]$Visibility = '')
    if ($Visibility -eq 'public') { return 'error' }
    return 'warning'
}

# Pure: what a refusal of the branch protection PUT is, from the repository's visibility —
# the twin of Get-SecretScanningRefusal, under another plan rule. A public repository has
# branch protection on every plan: there a refusal is an 'error'. GitHub's Free plan offers
# none for a private or internal one, so there it is a 'warning'.
function Get-ProtectionRefusal {
    param([string]$Visibility = '')
    if ($Visibility -eq 'public') { return 'error' }
    return 'warning'
}

# Pure: the findings of the branch protection read back — the required checks (each
# present, and pinned to GitHub Actions: -AppId), strict off, the pull request
# requirement, the code owner's review and enforce_admins.
function Get-ProtectionFindings {
    param([object]$Protection, [string[]]$Required = @(), [object]$AppId)
    $checks   = @($Protection.required_status_checks.checks | Where-Object { $_ })
    $missing  = @($Required | Where-Object { $_ -notin $checks.context })
    # A check present but open to any source (app_id null) or pinned to another app.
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

# Pure: one finding per merge setting — the value -Settings (GitHub's answer to the change,
# the repository with its new settings; $null when unreadable) has, against the one -Want holds.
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

# Pure: one finding each for secret scanning and push protection, from -Settings: GitHub's
# answer to the change, or the repository read after a refusal ($null when unreadable).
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

# Pure: one finding naming the GovernancePaths entries -Uncovered (Get-UncoveredGovernancePaths)
# lists, or none when every entry has a code owner.
function Get-CodeOwnersFindings {
    param([string[]]$Uncovered = @())
    $missing = @($Uncovered | Where-Object { $_ })
    if ($missing.Count -gt 0) {
        New-Finding $false "  ⚠️  CODEOWNERS leaves governance paths without a code owner: $($missing -join ', ')"
    }
}

# Prints each finding: green when it holds, yellow when it does not.
function Write-Findings([object[]]$Findings) {
    foreach ($finding in $Findings) {
        Write-Host $finding.Text -ForegroundColor $(if ($finding.Ok) { 'Green' } else { 'Yellow' })
    }
}

# ── Resolve repo ───────────────────────────────────────────────────────────────
# The slug comes from the run context, resolved without GraphQL; the
# visibility from the REST repository read.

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
        # true with a count of 0: GitHub requires the code owner's approval on exactly the
        # paths .github/CODEOWNERS owns — written from GovernancePaths in lib/Config.ps1 — and
        # no general review. A pull request that changes only writable paths has no code
        # owner, so the orchestrator's App still merges it alone. The human:approval label
        # stays the second hold (#615).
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
# The answer holds the new settings; a read straight after may still serve the old ones.
$MergeAnswer = ConvertTo-Repository -Json $MergeResult -ExitCode $Exit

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

# The branch rules are read back only when they were applied: a private Free-plan
# repository has none, and its merge settings and secret scanning are still verified.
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

# The code owners: a governance path .github/CODEOWNERS leaves without an owner merges with
# no review.
$CodeOwnersPath = Join-Path $TargetFolder '.github/CODEOWNERS'
$CodeOwnersText = if (Test-Path -LiteralPath $CodeOwnersPath -PathType Leaf) { Get-Content -LiteralPath $CodeOwnersPath -Raw } else { '' }
Write-Findings @(Get-CodeOwnersFindings -Uncovered @(Get-UncoveredGovernancePaths -Text $CodeOwnersText))

Write-Host ""
Write-Host "✅ Done. Verify anytime with:" -ForegroundColor Green
Write-Host "   gh api repos/$Repo/branches/$Branch/protection" -ForegroundColor DarkGray
Write-Host ""
exit 0
