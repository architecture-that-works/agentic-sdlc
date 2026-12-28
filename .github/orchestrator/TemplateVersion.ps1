#Requires -Version 7.0
<#
    The template's versions, dot-sourced by the template-update Command (update.ps1),
    loaded by the module (Orchestrator.psm1) for the shared read and setup's claim, and
    called by their decision table (tests/decisions/TemplateVersion.Tests.ps1). Pure: no
    git, no gh, no file, no console — the callers read the tag listing, the releases, the
    template branch's commits, the CI runs and the ancestry answers at their edges and hand
    them in.

    A version is a published GitHub Release of the template — no draft, no pre-release —
    whose tag is `v<major>.<minor>.<patch>` on a commit of the template's default branch
    (orchestrator guide § Take a newer template). A tag without a release is no version. A
    project takes only versions. Unnamed: the highest one whose commit has a passing CI
    push run, and never one older than the template commit it already holds. Named by the
    project's owner: exactly that version, when its commit is on the branch and passed CI —
    also when it is older than what the project holds. A new project starts from the
    unnamed one.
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

# Pure: the template's released versions, as { Name; Sha; Url } — each of -Releases (the REST
# fields tag_name, draft, prerelease, html_url) that is published, is no pre-release and is
# named as a version, joined by its exact tag name to the commit of that tag in -Tags
# (ConvertFrom-TagLines). target_commitish is not read: it may name a branch.
function Select-ReleasedVersions {
    param([object[]]$Releases = @(), [object[]]$Tags = @())
    foreach ($release in @($Releases | Where-Object { $_ -and -not $_.draft -and -not $_.prerelease })) {
        $name = "$($release.tag_name)"
        if (-not (ConvertTo-TemplateVersion $name)) { continue }
        $tag = @($Tags | Where-Object { $_ -and "$($_.Name)" -ceq $name }) | Select-Object -First 1
        if ($tag) { [pscustomobject]@{ Name = $name; Sha = "$($tag.Sha)"; Url = "$($release.html_url)" } }
    }
}

# Pure: the template version to take — of -Versions (Select-ReleasedVersions), those whose
# commit is one of -BranchCommits (`git rev-list` of the template's default branch), tried
# from the highest version down; the first whose commit -Passed (a scriptblock given the
# sha) says passed CI, as { Sha; Version; Url }, or $null when none does.
# With -Version, only the released version of exactly that name is considered and never
# another: as { Sha; Version; Url } when its commit is on the branch and passed CI, else
# { Reason } — 'no-release' (no published release of that name), 'not-on-branch' (CI is not
# asked for either) or 'not-green'.
function Select-TemplateVersion {
    param([object[]]$Versions = @(), [string[]]$BranchCommits = @(), [Parameter(Mandatory)][scriptblock]$Passed,
        [AllowEmptyString()][AllowNull()][string]$Version = '')
    $branch = [System.Collections.Generic.HashSet[string]]::new([string[]]@($BranchCommits | ForEach-Object { "$_".Trim() } | Where-Object { $_ }))
    $answer = { param($Taken) [pscustomobject]@{ Sha = "$($Taken.Sha)"; Version = "$($Taken.Name)"; Url = "$($Taken.Url)" } }
    if ($Version) {
        $named = @($Versions | Where-Object { $_ -and "$($_.Name)" -ceq $Version }) | Select-Object -First 1
        if (-not $named) { return [pscustomobject]@{ Reason = 'no-release' } }
        if (-not $branch.Contains("$($named.Sha)")) { return [pscustomobject]@{ Reason = 'not-on-branch' } }
        if (& $Passed $named.Sha) { return & $answer $named }
        return [pscustomobject]@{ Reason = 'not-green' }
    }
    $candidates = @($Versions | Where-Object { $_ -and $branch.Contains("$($_.Sha)") } |
        Sort-Object -Property { ConvertTo-TemplateVersion $_.Name } -Descending)
    foreach ($candidate in $candidates) {
        if (& $Passed $candidate.Sha) { return & $answer $candidate }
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
