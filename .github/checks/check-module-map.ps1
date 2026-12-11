#Requires -Version 7.0
<#
.SYNOPSIS
    Guards the Module Map: every new top-level src/<domain>/ in the pull request has a row in
    the CONTEXT.md Module Map — the project's own map; a row only in TEMPLATE.md does not count.

.DESCRIPTION
    A new top-level domain needs its Module Map row in the same change. Detects new
    top-level src/<domain>/ directories added in this PR
    (present in HEAD, absent in BaseRef) and verifies CONTEXT.md contains a matching
    Module Map row. CONTEXT.md is the project's own map and the only document read:
    TEMPLATE.md maps the template-owned paths, and an application domain is project content,
    so a row placed there does not count. Exits 0 if all rows are present; exits 1 with a
    precise message naming the missing modules and CONTEXT.md as where their rows go.

.PARAMETER BaseRef
    Git ref to diff against. Defaults to 'origin/main'.

.EXAMPLE
    pwsh .github/checks/check-module-map.ps1
    pwsh .github/checks/check-module-map.ps1 -BaseRef origin/main
#>

param(
    [string]$BaseRef = 'origin/main'
)

$ErrorActionPreference = 'Stop'

# ── Resolve repo root ──────────────────────────────────────────────────────────

$repoRoot = (git rev-parse --show-toplevel 2>&1)
if ($LASTEXITCODE -ne 0) {
    Write-Error "Not in a git repository — run this check from inside the repository clone."
    exit 1
}
$repoRoot = $repoRoot.Trim()

# ── Collect PR diff ────────────────────────────────────────────────────────────

$diffLines = @(git diff --name-only "${BaseRef}...HEAD" 2>&1)
if ($LASTEXITCODE -ne 0) {
    Write-Host "check-module-map: cannot diff against '$BaseRef' — skipping (exit 0)"
    exit 0
}

# ── Extract unique top-level src/<domain> names ───────────────────────────────

$domains = @(
    $diffLines |
        Where-Object { $_ -match '^src/([^/]+)/' } |
        ForEach-Object { $Matches[1] } |
        Sort-Object -Unique
)

if ($domains.Count -eq 0) {
    Write-Host "check-module-map: no src/<domain>/ paths in diff — pass"
    exit 0
}

# ── Filter to domains that are new (absent in BaseRef) ────────────────────────

$newDomains = @()
foreach ($domain in $domains) {
    $treeOut = @(git ls-tree $BaseRef "src/$domain" 2>&1)
    if ($LASTEXITCODE -ne 0 -or $treeOut.Count -eq 0) {
        $newDomains += $domain
    }
}

if ($newDomains.Count -eq 0) {
    Write-Host "check-module-map: no new top-level src/ domains — pass"
    exit 0
}

# ── Read CONTEXT.md ────────────────────────────────────────────────────────────
# The project's own Module Map lives here and only here; TEMPLATE.md is not read, so a row
# placed there does not count.

$contextPath = Join-Path $repoRoot 'CONTEXT.md'
if (-not (Test-Path $contextPath)) {
    Write-Error "CONTEXT.md not found at '$contextPath' — restore it; every new src/<domain>/ needs a Module Map row there."
    exit 1
}

$contextContent = Get-Content $contextPath -Raw

# ── Check each new domain has a matching Module Map row ───────────────────────

$missing = @()
foreach ($domain in $newDomains) {
    if ($contextContent -notmatch [regex]::Escape("src/$domain/")) {
        $missing += "src/$domain/"
    }
}

if ($missing.Count -eq 0) {
    Write-Host "check-module-map: all new domains have Module Map rows — pass"
    exit 0
}

foreach ($m in $missing) {
    Write-Host "check-module-map: FAIL — missing Module Map row for: $m — add a row for it to the Module Map in CONTEXT.md (a row in TEMPLATE.md does not count)"
}
Write-Host "Add a row to the Module Map in CONTEXT.md for each path listed above — only CONTEXT.md counts, not TEMPLATE.md."
exit 1
