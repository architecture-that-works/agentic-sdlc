#Requires -Version 7.0
<#
.SYNOPSIS
    Guards the code owners of the governance paths: every GovernancePaths entry has a code
    owner in the repository's .github/CODEOWNERS.

.DESCRIPTION
    Branch protection (.github/orchestrator/protect.ps1) requires a code owner's approving
    review, so a person must approve a pull request that changes a path CODEOWNERS owns. A
    governance path the file leaves without an owner would merge with no review (#615).

    The governance paths are the one list, GovernancePaths in .github/orchestrator/lib/Config.ps1,
    read through Get-UncoveredGovernancePaths. The check reads coverage, not exact text: a
    project may add its own lines to the file it owns. The last line that covers an entry
    decides it, as GitHub reads the file, so a later line with no owner leaves it uncovered.

    Exits 0 when every entry has a code owner; exits 1 with one line per entry that has none,
    or when .github/CODEOWNERS is missing.
#>

$ErrorActionPreference = 'Stop'

# The governance paths come from the orchestrator module, imported only when it is not loaded yet.
if (-not (Get-Module Orchestrator)) { Import-Module "$PSScriptRoot/../orchestrator/Orchestrator.psd1" }

# Resolve relative to repo root regardless of CWD
$repo = git rev-parse --show-toplevel 2>$null
if (-not $repo) { $repo = $PSScriptRoot | Split-Path -Parent | Split-Path -Parent }
$path = Join-Path $repo '.github' 'CODEOWNERS'

if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
    Write-Host "FAIL: .github/CODEOWNERS not found — write it from GovernancePaths: pwsh -NoProfile -File .github/orchestrator/setup.ps1"
    exit 1
}

$uncovered = @(Get-UncoveredGovernancePaths -Text (Get-Content -LiteralPath $path -Raw))
if ($uncovered.Count -gt 0) {
    foreach ($entry in $uncovered) {
        Write-Host "FAIL: '$entry' has no code owner in .github/CODEOWNERS — add a line for it that names an @owner (setup.ps1 writes them from GovernancePaths)"
    }
    exit 1
}

Write-Host "PASS: every GovernancePaths entry has a code owner in .github/CODEOWNERS."
exit 0
