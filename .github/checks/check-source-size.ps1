#Requires -Version 7.0
<#
.SYNOPSIS
    Guards the size of the application source: no Python module under src/ is longer
    than 300 lines.

.DESCRIPTION
    Sprawl is the main way agent-written code becomes unreadable. Walks every *.py file
    under src/, recursively, and counts its lines as Get-Content does. A file with more
    than 300 lines is a violation; Python files outside src/ are never counted. The
    function limits (complexity, arguments, statements) live in the Ruff section of
    pyproject.toml.

    Exits 0 when every module is within the limit; exits 1 with one line per file
    over it, naming its length, and one line that says the fix.

.EXAMPLE
    pwsh .github/checks/check-source-size.ps1
#>

$ErrorActionPreference = 'Stop'

$RepoRoot = (Resolve-Path "$PSScriptRoot/../..").ProviderPath
$Source   = Join-Path $RepoRoot 'src'
$MaxLines = 300

$failures = [System.Collections.Generic.List[string]]::new()
if (Test-Path -LiteralPath $Source) {
    foreach ($f in Get-ChildItem -LiteralPath $Source -Recurse -File -Filter '*.py') {
        $count = @(Get-Content -LiteralPath $f.FullName).Count
        if ($count -gt $MaxLines) {
            $rel = [IO.Path]::GetRelativePath($RepoRoot, $f.FullName).Replace('\', '/')
            $failures.Add("❌ ${rel}: $count lines (limit $MaxLines)")
        }
    }
}

foreach ($line in $failures) { Write-Host $line -ForegroundColor Red }
if ($failures.Count -gt 0) {
    Write-Host "❌ Fix: split the module by responsibility into smaller modules of at most $MaxLines lines." -ForegroundColor Red
    exit 1
}
Write-Host "✅ Every Python module under src/ is at most $MaxLines lines." -ForegroundColor Green
exit 0
