#Requires -Version 7.0
<#
    The dependency audit's decision, dot-sourced by audit.ps1. No file, console, clock or
    pip-audit. The rule is in SECURITY.md § Accepted dependency advisories.
#>

function ConvertFrom-AuditAcceptedLines {
    param([AllowEmptyCollection()][AllowEmptyString()][string[]]$Lines = @())
    $entries  = [System.Collections.Generic.List[object]]::new()
    $failures = [System.Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $n    = $i + 1
        $text = "$($Lines[$i])".Trim()
        if (-not $text -or $text.StartsWith('#')) { continue }
        $fields = $text -split '\s+', 4
        if ($fields.Count -lt 3) {
            $failures.Add("line ${n}: expected '<advisory-id> <package> <YYYY-MM-DD> <reason>': $text"); continue
        }
        $date = [datetime]::MinValue
        if (-not [datetime]::TryParseExact($fields[2], 'yyyy-MM-dd', [cultureinfo]::InvariantCulture, 'None', [ref]$date)) {
            $failures.Add("line ${n}: review-by date '$($fields[2])' is not YYYY-MM-DD: $text"); continue
        }
        if ($fields.Count -lt 4 -or -not $fields[3].Trim()) {
            $failures.Add("line ${n}: the entry has no reason: $text"); continue
        }
        $first = $entries | Where-Object { $_.Id -eq $fields[0] } | Select-Object -First 1
        if ($first) {
            $failures.Add("line ${n}: advisory $($fields[0]) is already listed on line $($first.Line)"); continue
        }
        $entries.Add([pscustomobject]@{ Id = $fields[0]; Package = $fields[1]; ReviewBy = $date; Reason = $fields[3].Trim(); Line = $n })
    }
    return [pscustomobject]@{ Entries = @($entries); Failures = @($failures) }
}

# Text that cannot be read is a failure, never an empty pass.
function ConvertFrom-PipAuditJson {
    param([AllowEmptyString()][string]$Text = '')
    $unreadable = { param($why) [pscustomobject]@{ Findings = @(); Failures = @("the pip-audit report cannot be read: $why") } }
    if (-not $Text.Trim()) { return & $unreadable 'it is empty' }
    try { $doc = ConvertFrom-Json -InputObject $Text -NoEnumerate -ErrorAction Stop }
    catch { return & $unreadable 'it is not JSON' }
    $deps = if ($doc -is [System.Collections.IList]) { $doc }
            elseif ($doc -and $doc.PSObject.Properties['dependencies']) { $doc.dependencies }
            else { return & $unreadable 'it has no dependencies list' }
    $findings = foreach ($dep in @($deps)) {
        foreach ($vuln in @($dep.vulns | Where-Object { $_ })) {
            [pscustomobject]@{
                Package     = "$($dep.name)"
                Version     = "$($dep.version)"
                Id          = "$($vuln.id)"
                Aliases     = @($vuln.aliases | Where-Object { $_ } | ForEach-Object { "$_" })
                FixVersions = @($vuln.fix_versions | Where-Object { $_ } | ForEach-Object { "$_" })
            }
        }
    }
    return [pscustomobject]@{ Findings = @($findings); Failures = @() }
}

# Package names compare after PEP 503 normalisation.
function Get-AuditFailures {
    param([object[]]$Entries = @(), [object[]]$Findings = @(), [datetime]$Today)
    $norm  = { param($name) "$name".ToLowerInvariant() -replace '[-_.]+', '-' }
    $label = { param($e) "accepted advisory $($e.Id) ($($e.Package), line $($e.Line))" }
    $failures = @(foreach ($e in @($Entries | Where-Object { $_ })) {
        if ($e.ReviewBy.Date -lt $Today.Date) {
            "$(& $label $e) is past its review-by date $($e.ReviewBy.ToString('yyyy-MM-dd')): review it, then renew or remove the entry"
        }
    })
    foreach ($f in @($Findings | Where-Object { $_ })) {
        $ids   = @($f.Id) + @($f.Aliases)
        $entry = $Entries | Where-Object { $_ -and $_.Id -in $ids -and (& $norm $_.Package) -eq (& $norm $f.Package) } | Select-Object -First 1
        $fixes = @($f.FixVersions)
        if ($entry -and $fixes.Count -gt 0) {
            $failures += "$(& $label $entry) now has a fix: $($f.Package) $($fixes -join ', ') — take it and remove the entry"
        } elseif (-not $entry) {
            $aliases = if (@($f.Aliases).Count) { " ($($f.Aliases -join ', '))" } else { '' }
            $fix     = if ($fixes.Count) { "fixed in $($fixes -join ', ')" } else { 'no fixed release' }
            $failures += "$($f.Package) $($f.Version): $($f.Id)$aliases, $fix; not in .github/audit-accepted.txt"
        }
    }
    return $failures
}
