#Requires -Version 7.0
<#
.SYNOPSIS
    Guards the size of the two documents every stage reads: AGENTS.md and CONTEXT.md
    stay within their word budgets.

.DESCRIPTION
    Every stage starts by reading both documents, so their size is paid for in tokens
    every time. Counts the words of each file at the repository root (a word is a run
    of non-whitespace characters, as Measure-Object -Word counts) and judges each file
    on its own against its budget, declared once below.

    Exits 0 when both are within budget; exits 1 with one line per file over its budget,
    or missing.

.EXAMPLE
    pwsh .github/checks/check-context-budget.ps1
#>

$ErrorActionPreference = 'Stop'

$RepoRoot = (Resolve-Path "$PSScriptRoot/../..").ProviderPath
$Budgets  = [ordered]@{ 'AGENTS.md' = 800; 'CONTEXT.md' = 5000 }

$failures = [System.Collections.Generic.List[string]]::new()
foreach ($file in $Budgets.Keys) {
    $path = Join-Path $RepoRoot $file
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        $failures.Add("❌ $file is missing — restore it from the template.")
        continue
    }
    $count = (Get-Content -LiteralPath $path -Raw | Measure-Object -Word).Words
    if ($count -gt $Budgets[$file]) {
        $failures.Add("❌ ${file}: $count words (budget $($Budgets[$file])) — move detail into a document that is read on demand")
    }
}

foreach ($line in $failures) { Write-Host $line -ForegroundColor Red }
if ($failures.Count -gt 0) { exit 1 }
Write-Host '✅ AGENTS.md and CONTEXT.md are within their word budgets.' -ForegroundColor Green
exit 0
