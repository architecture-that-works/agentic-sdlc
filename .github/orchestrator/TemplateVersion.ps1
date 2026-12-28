#Requires -Version 7.0
<#
    The template's versions, dot-sourced by the template-update Command (update.ps1) and
    called by their decision table (tests/decisions/TemplateVersion.Tests.ps1). Pure: no
    git, no gh, no file, no console — the Command reads the tag listing, the template
    branch's commits, the CI runs and the ancestry answers at its edges and hands them in.

    A version is a tag `v<major>.<minor>.<patch>` on a commit of the template's default
    branch, made by a person who tags a green commit (orchestrator guide § Take a newer
    template). A project takes only versions. Unnamed: the highest one whose commit has a
    passing CI push run, and never one older than the template commit it already holds.
    Named by the project's owner: exactly that version, when its commit is on the branch and
    passed CI — also when it is older than what the project holds.
#>

# A version tag's one form: exactly `v<major>.<minor>.<patch>`, non-negative integer parts,
# no suffix (`v1.0.0-rc1` is no version).
$TemplateVersionPattern = '^v(\d+)\.(\d+)\.(\d+)$'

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
# version and whose commit is one of -BranchCommits (`git rev-list` of the template's
# default branch), tried from the highest version down; the first whose commit -Passed (a
# scriptblock given the sha) says passed CI, as { Sha; Version }, or $null when none does.
# A commit without such a tag is never returned.
# With -Version, only the tag of exactly that name is considered and never another: as
# { Sha; Version } when its commit is on the branch and passed CI, else { Reason } —
# 'not-on-branch' (no such tag, or its commit is not on the branch; CI is not asked) or
# 'not-green'.
function Select-TemplateVersion {
    param([object[]]$Tags = @(), [string[]]$BranchCommits = @(), [Parameter(Mandatory)][scriptblock]$Passed,
        [AllowEmptyString()][AllowNull()][string]$Version = '')
    $branch  = [System.Collections.Generic.HashSet[string]]::new([string[]]@($BranchCommits | ForEach-Object { "$_".Trim() } | Where-Object { $_ }))
    if ($Version) {
        $named = @($Tags | Where-Object { $_ -and "$($_.Name)" -ceq $Version } | Select-Object -First 1)
        if ($named.Count -eq 0 -or -not (ConvertTo-TemplateVersion $Version) -or -not $branch.Contains("$($named[0].Sha)")) {
            return [pscustomobject]@{ Reason = 'not-on-branch' }
        }
        $sha = "$($named[0].Sha)"
        if (& $Passed $sha) { return [pscustomobject]@{ Sha = $sha; Version = $Version } }
        return [pscustomobject]@{ Reason = 'not-green' }
    }
    $candidates = @($Tags | Where-Object { $_ } | ForEach-Object {
        $order = ConvertTo-TemplateVersion "$($_.Name)"
        if ($order -and $branch.Contains("$($_.Sha)")) {
            [pscustomobject]@{ Sha = "$($_.Sha)"; Version = "$($_.Name)"; Order = $order }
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
# empty) the version is taken: there is nothing to compare with. A -Named version is taken
# as named: a base past it gives 'move-back', the same commit gives 'take'.
function Get-MoveBackVerdict {
    param([string]$TagSha, [AllowEmptyString()][AllowNull()][string]$BaseSha, [bool]$BaseHasTag, [switch]$Named)
    if (-not $BaseSha) { return 'take' }
    if ($Named) {
        if ($BaseSha -ne $TagSha -and $BaseHasTag) { return 'move-back' }
        return 'take'
    }
    if ($BaseSha -eq $TagSha -or $BaseHasTag) { return 'at-or-past' }
    return 'take'
}
