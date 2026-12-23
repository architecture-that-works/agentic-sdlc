#Requires -Version 7.0
<#
    The template's versions, dot-sourced by the template-update Command (update.ps1) and
    called by their decision table (tests/decisions/TemplateVersion.Tests.ps1). Pure: no
    git, no gh, no file, no console — the Command reads the tag listing, the template
    branch's commits, the CI runs and the ancestry answers at its edges and hands them in.

    A version is a tag `v<major>.<minor>.<patch>` on a commit of the template's default
    branch, made by a person who tags a green commit (orchestrator guide § Take a newer
    template). A project takes only versions: the highest one at or above
    $TemplateMinimumVersion whose commit has a passing CI push run, and never one older
    than the template commit it already holds.
#>

# A version tag's one form: exactly `v<major>.<minor>.<patch>`, non-negative integer parts,
# no suffix (`v1.0.0-rc1` is no version).
$TemplateVersionPattern = '^v(\d+)\.(\d+)\.(\d+)$'

# The lowest version a project takes: the tags below it (v0.1.0, v0.1.1) are older than the
# template-update Command and never qualify.
$TemplateMinimumVersion = 'v1.0.0'

# Pure: the tag name -Name as a [version] of its three parts, so versions compare part by
# part as numbers (v1.10.0 above v1.9.0) — or $null when -Name is no version.
function ConvertTo-TemplateVersion {
    param([AllowEmptyString()][AllowNull()][string]$Name)
    if ("$Name" -notmatch $TemplateVersionPattern) { return $null }
    try { return [version]::new([int]$Matches[1], [int]$Matches[2], [int]$Matches[3]) } catch { return $null }
}

# Pure: the version tags `git ls-remote --tags` printed (`<sha>\trefs/tags/<name>`, and
# `<sha>\trefs/tags/<name>^{}` for the commit an annotated tag points at), as { Name; Sha }
# with Sha the commit: an annotated tag's `^{}` line wins, a lightweight tag keeps its own
# sha. A ref that is no version is dropped.
function ConvertFrom-TagLines {
    param([string[]]$Lines = @())
    $tags = [ordered]@{}
    $peeled = @{}
    foreach ($line in @($Lines | Where-Object { $_ })) {
        if ("$line".Trim() -notmatch '^([0-9a-f]{40})\s+refs/tags/(.+?)(\^\{\})?$') { continue }
        $sha, $name, $peel = $Matches[1], $Matches[2], $Matches[3]
        if (-not (ConvertTo-TemplateVersion $name)) { continue }
        if ($peel) { $tags[$name] = $sha; $peeled[$name] = $true; continue }
        if (-not $peeled.ContainsKey($name)) { $tags[$name] = $sha }
    }
    return @($tags.Keys | ForEach-Object { [pscustomobject]@{ Name = $_; Sha = $tags[$_] } })
}

# Pure: the template version to take — of -Tags ({ Name; Sha }), those whose name is a
# version at or above $TemplateMinimumVersion and whose commit is one of -BranchCommits
# (`git rev-list` of the template's default branch), tried from the highest version down;
# the first whose commit -Passed (a scriptblock given the sha) says passed CI, as
# { Sha; Version }, or $null when none does. A commit without such a tag is never returned.
function Select-TemplateVersion {
    param([object[]]$Tags = @(), [string[]]$BranchCommits = @(), [Parameter(Mandatory)][scriptblock]$Passed)
    $minimum = ConvertTo-TemplateVersion $TemplateMinimumVersion
    $branch  = [System.Collections.Generic.HashSet[string]]::new([string[]]@($BranchCommits | ForEach-Object { "$_".Trim() } | Where-Object { $_ }))
    $candidates = @($Tags | Where-Object { $_ } | ForEach-Object {
        $version = ConvertTo-TemplateVersion "$($_.Name)"
        if ($version -and $version -ge $minimum -and $branch.Contains("$($_.Sha)")) {
            [pscustomobject]@{ Sha = "$($_.Sha)"; Version = "$($_.Name)"; Order = $version }
        }
    } | Sort-Object -Property Order -Descending)
    foreach ($candidate in $candidates) {
        if (& $Passed $candidate.Sha) { return [pscustomobject]@{ Sha = $candidate.Sha; Version = $candidate.Version } }
    }
    return $null
}

# Pure: whether the project takes the version at -TagSha — 'take', or 'at-or-past' when the
# template commit its record names (-BaseSha) is that commit or descends from it
# (-BaseHasTag: the tag commit is an ancestor of the base). With no usable record (-BaseSha
# empty) the version is taken: there is nothing to compare with.
function Get-MoveBackVerdict {
    param([string]$TagSha, [AllowEmptyString()][AllowNull()][string]$BaseSha, [bool]$BaseHasTag)
    if (-not $BaseSha) { return 'take' }
    if ($BaseSha -eq $TagSha -or $BaseHasTag) { return 'at-or-past' }
    return 'take'
}
