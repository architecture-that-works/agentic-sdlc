#Requires -Version 7.0

<#
.SYNOPSIS
    The dependency audit: pip-audit on the synced environment, with the advisories the owner
    accepted in .github/audit-accepted.txt.

.DESCRIPTION
    Runs pip-audit once and fails on every advisory the owner has not accepted. An accepted one
    fails too once its review-by date is past or a fixed version exists (SECURITY.md § Accepted
    dependency advisories). CI's audit job and ship run this same command.

    Exit codes: 0 when the audit passes, 1 on any failure, with one line per failure.

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/audit.ps1
#>
param()

$ErrorActionPreference = 'Stop'

$root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).ProviderPath

. "$PSScriptRoot/AuditDecision.ps1"

$listPath = Join-Path $root '.github/audit-accepted.txt'
$lines    = if (Test-Path -LiteralPath $listPath) { @(Get-Content -LiteralPath $listPath) } else { @() }
$list     = ConvertFrom-AuditAcceptedLines -Lines $lines

Push-Location -LiteralPath $root
try {
    $report = (& uv run pip-audit --format json) -join "`n"
    $auditExit = $LASTEXITCODE
} finally {
    Pop-Location
}

$failures = @($list.Failures)
if ($auditExit -notin 0, 1) {
    $failures += "pip-audit exited with code $auditExit, not 0 (no advisory) or 1 (advisories found)"
} else {
    $read = ConvertFrom-PipAuditJson -Text $report
    $failures += @($read.Failures)
    $failures += @(Get-AuditFailures -Entries $list.Entries -Findings $read.Findings -Today ([datetime]::UtcNow.Date))
}

foreach ($line in $failures) { Write-Output "FAIL  $line" }
if ($failures.Count -gt 0) {
    Write-Output "Dependency audit FAILED: $($failures.Count) failure(s); accepted advisories: $(@($list.Entries).Count) (.github/audit-accepted.txt)"
    exit 1
}
Write-Output "Dependency audit passed; accepted advisories: $(@($list.Entries).Count) (.github/audit-accepted.txt)"
exit 0
