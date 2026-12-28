#Requires -Version 7.0
<#
    Decision table — the template's versions (.github/orchestrator/TemplateVersion.ps1,
    dot-sourced by update.ps1 and loaded by the module): reading `git ls-remote --tags`,
    which published releases are versions, choosing the version a project takes, and
    whether taking it would move the project back. Each row hands the pure functions
    in-memory input: the lines git printed, the releases, the branch's commits, which
    commits passed CI. The decision is not in the module, so the table needs neither the
    module nor the fakes.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../../.github/orchestrator/TemplateVersion.ps1')

    function Get-Sha { param([string]$Digit) return $Digit * 40 }

    # The release GitHub answers for tag -Name; its target_commitish is a branch, as GitHub may give it.
    function New-Release {
        param([string]$Name, [bool]$Draft = $false, [bool]$Prerelease = $false)
        return [pscustomobject]@{ tag_name = $Name; draft = $Draft; prerelease = $Prerelease; target_commitish = 'main'; html_url = "https://example.invalid/releases/$Name" }
    }

    # The version chosen from -Tags (name = sha digit) on a branch of -Branch digits, where
    # the commits of -Green digits passed CI; -Version names the one version to take. Every
    # tag has a published release but those of -TagOnly; -Draft and -Prerelease name the
    # releases that are one.
    function Select-Case {
        param([hashtable]$Tags, [string[]]$Branch, [string[]]$Green, [string]$Version = '',
            [string[]]$TagOnly = @(), [string[]]$Draft = @(), [string[]]$Prerelease = @())
        $tagList = @($Tags.Keys | ForEach-Object { [pscustomobject]@{ Name = $_; Sha = (Get-Sha $Tags[$_]) } })
        $releases = @($Tags.Keys | Where-Object { $_ -notin $TagOnly } | ForEach-Object { New-Release $_ -Draft ($_ -in $Draft) -Prerelease ($_ -in $Prerelease) })
        $green = @($Green | ForEach-Object { Get-Sha $_ })
        return Select-TemplateVersion -Versions @(Select-ReleasedVersions -Releases $releases -Tags $tagList) -BranchCommits @($Branch | ForEach-Object { Get-Sha $_ }) -Passed { param($Sha) $green -contains $Sha }.GetNewClosure() -Version $Version
    }
}

Describe 'Decision: a tag name as a version' {
    It '<Name> gives <Expect>' -ForEach @(
        @{ Name = 'v1.0.0'; Expect = '1.0.0' }
        @{ Name = 'v1.10.0'; Expect = '1.10.0' }
        @{ Name = 'v0.1.1'; Expect = '0.1.1' }
        @{ Name = 'v1.0.0-rc1'; Expect = $null }
        @{ Name = '1.0.0'; Expect = $null }
        @{ Name = 'v1.0'; Expect = $null }
        @{ Name = 'release'; Expect = $null }
        @{ Name = ''; Expect = $null }
    ) {
        $version = ConvertTo-TemplateVersion $Name
        if ($null -eq $Expect) { $version | Should -BeNullOrEmpty } else { "$version" | Should -Be $Expect }
    }

    It 'v1.10.0 is newer than v1.9.0' {
        (ConvertTo-TemplateVersion 'v1.10.0') -gt (ConvertTo-TemplateVersion 'v1.9.0') | Should -BeTrue
    }
}

Describe 'Decision: the version tags git ls-remote printed' {
    It '<Case>' -ForEach @(
        @{ Case = 'an annotated tag gives the commit it points at'
           Lines = @("$('a' * 40)`trefs/tags/v1.0.0", "$('b' * 40)`trefs/tags/v1.0.0^{}"); Expect = @("v1.0.0=$('b' * 40)") }
        @{ Case = 'a lightweight tag keeps its own sha'
           Lines = @("$('c' * 40)`trefs/tags/v1.1.0"); Expect = @("v1.1.0=$('c' * 40)") }
        @{ Case = 'a ref that is no version is dropped'
           Lines = @("$('d' * 40)`trefs/tags/latest", "$('e' * 40)`trefs/tags/v2.0.0-rc1", "$('e' * 40)`trefs/tags/v2.0.0-rc1^{}", "$('f' * 40)`trefs/tags/v1.2.3"); Expect = @("v1.2.3=$('f' * 40)") }
        @{ Case = 'no tag'; Lines = @(); Expect = @() }
    ) {
        @(ConvertFrom-TagLines -Lines $Lines | ForEach-Object { "$($_.Name)=$($_.Sha)" }) | Should -Be $Expect
    }
}

Describe 'Decision: the template version a project takes' {
    It '<Case> gives <Expect>' -ForEach @(
        @{ Case = 'v1.10.0 above v1.9.0'; Tags = @{ 'v1.9.0' = '1'; 'v1.10.0' = '2' }; Branch = @('3', '2', '1'); Green = @('1', '2', '3'); Expect = 'v1.10.0=2' }
        @{ Case = 'a suffixed tag ignored'; Tags = @{ 'v1.0.0' = '1'; 'v1.1.0-rc1' = '2' }; Branch = @('2', '1'); Green = @('1', '2'); Expect = 'v1.0.0=1' }
        @{ Case = 'a tag off the branch ignored'; Tags = @{ 'v1.0.0' = '1'; 'v2.0.0' = '9' }; Branch = @('2', '1'); Green = @('1', '9'); Expect = 'v1.0.0=1' }
        @{ Case = 'a red highest tag falls back to the next lower'; Tags = @{ 'v1.0.0' = '1'; 'v1.1.0' = '2' }; Branch = @('2', '1'); Green = @('1'); Expect = 'v1.0.0=1' }
        @{ Case = 'an untagged green commit is never taken'; Tags = @{ 'v1.0.0' = '1' }; Branch = @('3', '2', '1'); Green = @('1', '2', '3'); Expect = 'v1.0.0=1' }
        @{ Case = 'v0.1.0 taken'; Tags = @{ 'v0.1.0' = '1' }; Branch = @('1'); Green = @('1'); Expect = 'v0.1.0=1' }
        @{ Case = 'v0.10.0 above v0.9.0'; Tags = @{ 'v0.9.0' = '1'; 'v0.10.0' = '2' }; Branch = @('2', '1'); Green = @('1', '2'); Expect = 'v0.10.0=2' }
        @{ Case = 'a red v1.0.0 falls back to v0.1.1'; Tags = @{ 'v0.1.1' = '1'; 'v1.0.0' = '2' }; Branch = @('2', '1'); Green = @('1'); Expect = 'v0.1.1=1' }
        @{ Case = 'no tag passed CI'; Tags = @{ 'v1.0.0' = '1'; 'v1.1.0' = '2' }; Branch = @('2', '1'); Green = @(); Expect = $null }
        @{ Case = 'no tag'; Tags = @{}; Branch = @('1'); Green = @('1'); Expect = $null }
        @{ Case = 'a named version that is not the newest'; Tags = @{ 'v1.0.0' = '1'; 'v1.1.0' = '2' }; Branch = @('2', '1'); Green = @('1', '2'); Version = 'v1.0.0'; Expect = 'v1.0.0=1' }
        @{ Case = 'a named version without green CI'; Tags = @{ 'v1.0.0' = '1'; 'v1.1.0' = '2' }; Branch = @('2', '1'); Green = @('2'); Version = 'v1.0.0'; Expect = 'not-green' }
        @{ Case = 'a named version not on the template''s main'; Tags = @{ 'v1.0.0' = '1'; 'v2.0.0' = '9' }; Branch = @('2', '1'); Green = @('1', '9'); Version = 'v2.0.0'; Expect = 'not-on-branch' }
        @{ Case = 'a named version with no such tag'; Tags = @{ 'v1.0.0' = '1' }; Branch = @('1'); Green = @('1'); Version = 'v9.9.9'; Expect = 'no-release' }
        @{ Case = 'a higher tag without a release'; Tags = @{ 'v0.2.0' = '1'; 'v0.3.0' = '2' }; TagOnly = @('v0.3.0'); Branch = @('2', '1'); Green = @('1', '2'); Expect = 'v0.2.0=1' }
        @{ Case = 'a higher draft'; Tags = @{ 'v0.2.0' = '1'; 'v0.3.0' = '2' }; Draft = @('v0.3.0'); Branch = @('2', '1'); Green = @('1', '2'); Expect = 'v0.2.0=1' }
        @{ Case = 'a higher pre-release'; Tags = @{ 'v0.2.0' = '1'; 'v0.3.0' = '2' }; Prerelease = @('v0.3.0'); Branch = @('2', '1'); Green = @('1', '2'); Expect = 'v0.2.0=1' }
        @{ Case = 'only a tag without a release'; Tags = @{ 'v0.3.0' = '2' }; TagOnly = @('v0.3.0'); Branch = @('2', '1'); Green = @('2'); Expect = $null }
        @{ Case = 'a named tag without a release'; Tags = @{ 'v0.2.0' = '1'; 'v0.3.0' = '2' }; TagOnly = @('v0.3.0'); Branch = @('2', '1'); Green = @('1', '2'); Version = 'v0.3.0'; Expect = 'no-release' }
        @{ Case = 'a named draft'; Tags = @{ 'v0.3.0' = '2' }; Draft = @('v0.3.0'); Branch = @('2', '1'); Green = @('2'); Version = 'v0.3.0'; Expect = 'no-release' }
        @{ Case = 'a named pre-release'; Tags = @{ 'v0.3.0' = '2' }; Prerelease = @('v0.3.0'); Branch = @('2', '1'); Green = @('2'); Version = 'v0.3.0'; Expect = 'no-release' }
        @{ Case = 'a named tag without a release, off the branch and red'; Tags = @{ 'v0.3.0' = '9' }; TagOnly = @('v0.3.0'); Branch = @('1'); Green = @(); Version = 'v0.3.0'; Expect = 'no-release' }
    ) {
        $chosen = Select-Case -Tags $Tags -Branch $Branch -Green $Green -Version "$Version" -TagOnly @($TagOnly) -Draft @($Draft) -Prerelease @($Prerelease)
        if ($null -eq $Expect) { $chosen | Should -BeNullOrEmpty; return }
        if ($Expect -notmatch '=') { $chosen.Reason | Should -Be $Expect; return }
        $name, $digit = $Expect -split '='
        $chosen.Version | Should -Be $name
        $chosen.Sha | Should -Be (Get-Sha $digit)
        $chosen.Url | Should -Be "https://example.invalid/releases/$name" -Because 'the choice carries its release page'
    }

    It 'asks CI only for the named version and never takes another' {
        $asked = [System.Collections.Generic.List[string]]::new()
        $versions = @(
            [pscustomobject]@{ Name = 'v1.0.0'; Sha = (Get-Sha '1') }
            [pscustomobject]@{ Name = 'v1.1.0'; Sha = (Get-Sha '2') }
        )
        $chosen = Select-TemplateVersion -Versions $versions -BranchCommits @((Get-Sha '2'), (Get-Sha '1')) -Passed { param($Sha) $asked.Add($Sha); $false }.GetNewClosure() -Version 'v1.1.0'
        $chosen.Reason | Should -Be 'not-green'
        @($asked) | Should -Be @((Get-Sha '2'))
    }

    It 'asks CI only for the versions it tries, highest first, and stops at the first green one' {
        $asked = [System.Collections.Generic.List[string]]::new()
        $versions = @(
            [pscustomobject]@{ Name = 'v1.0.0'; Sha = (Get-Sha '1') }
            [pscustomobject]@{ Name = 'v1.2.0'; Sha = (Get-Sha '3') }
            [pscustomobject]@{ Name = 'v1.1.0'; Sha = (Get-Sha '2') }
        )
        $red = Get-Sha '3'
        $chosen = Select-TemplateVersion -Versions $versions -BranchCommits @((Get-Sha '3'), (Get-Sha '2'), (Get-Sha '1')) -Passed { param($Sha) $asked.Add($Sha); $Sha -ne $red }.GetNewClosure()
        $chosen.Version | Should -Be 'v1.1.0'
        @($asked) | Should -Be @((Get-Sha '3'), (Get-Sha '2'))
    }
}

Describe 'Decision: whether taking the version would move the project back' {
    It '<Case> gives <Expect>' -ForEach @(
        @{ Case = 'the record is past the tag'; Base = 'b'; HasTag = $true; Expect = 'at-or-past' }
        @{ Case = 'the record names the tag commit'; Base = 'a'; HasTag = $true; Expect = 'at-or-past' }
        @{ Case = 'the record is behind the tag'; Base = 'c'; HasTag = $false; Expect = 'take' }
        @{ Case = 'no usable record'; Base = ''; HasTag = $false; Expect = 'take' }
        @{ Case = 'named, the record is past the tag'; Base = 'b'; HasTag = $true; Named = $true; Expect = 'move-back' }
        @{ Case = 'named, the record names the tag commit'; Base = 'a'; HasTag = $true; Named = $true; Expect = 'take' }
        @{ Case = 'named, the record is behind the tag'; Base = 'c'; HasTag = $false; Named = $true; Expect = 'take' }
        @{ Case = 'named, no usable record'; Base = ''; HasTag = $false; Named = $true; Expect = 'take' }
    ) {
        $base = if ($Base) { Get-Sha $Base } else { '' }
        Get-MoveBackVerdict -TagSha (Get-Sha 'a') -BaseSha $base -BaseHasTag $HasTag -Named:([bool]$Named) | Should -Be $Expect
    }
}
