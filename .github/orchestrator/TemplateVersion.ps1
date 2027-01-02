#Requires -Version 7.0
<#
    The template's versions, shared by update.ps1 and the module. No git, gh, file or console:
    the callers read those. What a version is: .github/orchestrator/README.md § Take a newer
    template.
#>

$TemplateVersionPattern = '^v(\d+)\.(\d+)\.(\d+)$'

# As a [version], so the parts compare as numbers: v1.10.0 is above v1.9.0.
function ConvertTo-TemplateVersion {
    param([AllowEmptyString()][AllowNull()][string]$Name)
    if ("$Name" -notmatch $TemplateVersionPattern) { return $null }
    try { return [version]::new([int]$Matches[1], [int]$Matches[2], [int]$Matches[3]) } catch { return $null }
}

# An annotated tag has two lines; the `^{}` one names its commit, so it wins.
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

# target_commitish is not read: it may name a branch.
function Select-ReleasedVersions {
    param([object[]]$Releases = @(), [object[]]$Tags = @())
    foreach ($release in @($Releases | Where-Object { $_ -and -not $_.draft -and -not $_.prerelease })) {
        $name = "$($release.tag_name)"
        if (-not (ConvertTo-TemplateVersion $name)) { continue }
        $tag = @($Tags | Where-Object { $_ -and "$($_.Name)" -ceq $name }) | Select-Object -First 1
        if ($tag) { [pscustomobject]@{ Name = $name; Sha = "$($tag.Sha)"; Url = "$($release.html_url)" } }
    }
}

# A named version is taken or refused with a Reason, never replaced by another.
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
