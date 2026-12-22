#Requires -Version 7.0
<#
.SYNOPSIS
    The dependency audit: pip-audit on the synced environment, with the advisories the
    owner accepted in .github/audit-accepted.txt — one exit code.

.DESCRIPTION
    The one command that audits the dependencies. The required `audit` job of ci.yml and
    ship's local CI both call it; neither runs pip-audit itself.

      1. uv run pip-audit --format json, once, with no ignores. Exit code 0 (no advisory)
         and 1 (advisories found) both give a report to read; any other code fails.
      2. Reads .github/audit-accepted.txt at the repository root. A missing file accepts
         nothing, so the audit is as strict as pip-audit alone.
      3. Decides against today's date in UTC (.github/orchestrator/AuditDecision.ps1):
         an advisory no entry accepts fails, an entry past its review-by date fails, and an
         accepted advisory that now has a fixed version fails, naming the version.

    It prints one line per failure — a line of the list it cannot read, a report it cannot
    read, or a failure of the decision — then a summary line, and exits 1 on any failure,
    else 0. The rule is stated once, in SECURITY.md § Accepted dependency advisories.

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/audit.ps1
#>
param()

$ErrorActionPreference = 'Stop'

$root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).ProviderPath

# The audit decision: ConvertFrom-AuditAcceptedLines, ConvertFrom-PipAuditJson, Get-AuditFailures.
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
