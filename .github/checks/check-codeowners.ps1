#Requires -Version 7.0

<#
.SYNOPSIS
    Guards the code owners of the governance paths: every GovernancePaths entry has a code
    owner in the repository's .github/CODEOWNERS.

.DESCRIPTION
    Branch protection makes a person approve a pull request that changes a path with a code
    owner; a governance path without one would merge with no review (#615). The paths are
    GovernancePaths in .github/orchestrator/lib/Config.ps1. As on GitHub, the last line that
    covers a path decides, so a later line with no owner leaves it uncovered.

    Exits 0 when every path has a code owner; exits 1 with one line per path that has none, or
    when .github/CODEOWNERS is missing.

.EXAMPLE
    pwsh -NoProfile -File .github/checks/check-codeowners.ps1
#>

$ErrorActionPreference = 'Stop'

if (-not (Get-Module Orchestrator)) { Import-Module "$PSScriptRoot/../orchestrator/Orchestrator.psd1" }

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
