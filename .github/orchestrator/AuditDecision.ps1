#Requires -Version 7.0
<#
    The dependency audit's decision, dot-sourced by audit.ps1 and called by its decision
    table (tests/decisions/AuditDecision.Tests.ps1). Pure: no file, no console, no clock,
    no pip-audit. audit.ps1 runs pip-audit, reads .github/audit-accepted.txt and takes
    today's UTC date, and hands them in. The rule is stated once, in SECURITY.md
    § Accepted dependency advisories.
#>

# The entries of the accepted-advisories list, from its lines. Each line is trimmed; blank
# lines and # lines are dropped (the approved-sites convention), and the line number is kept.
# An entry is `<advisory-id> <package> <YYYY-MM-DD> <reason…>`, whitespace-separated, the
# reason the rest of the line. Gives { Entries = { Id; Package; ReviewBy; Reason; Line };
# Failures = one text per line that is not an entry, naming the line }.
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

# The findings of a pip-audit `--format json` report, read from its fields: one
# { Package; Version; Id; Aliases; FixVersions } per advisory of a dependency. Takes the
# `dependencies` wrapper pip-audit writes, or a top-level array of dependencies. Text that
# cannot be read is a failure, never an empty pass. Gives { Findings; Failures }.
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

# The audit: one text per failure, none when the audit passes. In order:
#   (a) an entry whose review-by date is before -Today fails, matched or not;
#   (b) a finding an entry accepts that has a fixed version fails, naming the entry and versions;
#   (c) a finding an unexpired entry accepts with no fixed version passes;
#   (d) a finding no entry accepts fails, naming package, version and advisory ID.
# An entry accepts a finding when its ID is the finding's id or one of its aliases and the
# packages are the same after PEP 503 normalisation. With no entries, any finding fails.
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
