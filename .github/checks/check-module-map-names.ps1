#Requires -Version 7.0

<#
.SYNOPSIS
    Guards the Module Map's rows: a row in TEMPLATE.md or CONTEXT.md names its paths and each
    file's purpose, never a function.

.DESCRIPTION
    Function names would grow every row on almost every change, conflict between open pull
    requests and push TEMPLATE.md past its word budget. In the Module Map tables, a backticked
    span is a function when it is a PowerShell Verb-Noun name or a Python name followed by '()'.

    Exits 0 when no row names a function; exits 1 with one line per name, or per missing
    document.

.EXAMPLE
    pwsh .github/checks/check-module-map-names.ps1
#>

$ErrorActionPreference = 'Stop'

$RepoRoot   = (Resolve-Path "$PSScriptRoot/../..").ProviderPath
$Documents  = @('TEMPLATE.md', 'CONTEXT.md')
$VerbNoun   = '^[A-Z][a-z]+-[A-Z][\w-]*$'
$PythonCall = '^[A-Za-z_]\w*\(\)$'

$failures = [System.Collections.Generic.List[string]]::new()
foreach ($doc in $Documents) {
    $path = Join-Path $RepoRoot $doc
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        $failures.Add("check-module-map-names: FAIL — $doc is missing; restore it from the template.")
        continue
    }
    $inMap = $false
    foreach ($line in Get-Content -LiteralPath $path) {
        if ($line -match '^## ') { $inMap = $line -match '^## Module Map\s*$'; continue }
        if (-not $inMap -or $line -notmatch '^\s*\|') { continue }
        $cells = @($line.Trim().Trim('|') -split '\|' | ForEach-Object { $_.Trim() })
        if ($cells[0] -eq 'Module' -or $cells[0] -match '^:?-+:?$') { continue }
        foreach ($cell in $cells) {
            foreach ($m in [regex]::Matches($cell, '`([^`]+)`')) {
                $name = $m.Groups[1].Value
                if ($name -cmatch $VerbNoun -or $name -match $PythonCall) {
                    $failures.Add("check-module-map-names: FAIL — $doc row '$($cells[0])': '$name' is a function — name the file's purpose instead")
                }
            }
        }
    }
}

foreach ($line in $failures) { Write-Host $line -ForegroundColor Red }
if ($failures.Count -gt 0) { exit 1 }
Write-Host "✅ check-module-map-names: no Module Map row names a function in $($Documents -join ' or ')." -ForegroundColor Green
exit 0
