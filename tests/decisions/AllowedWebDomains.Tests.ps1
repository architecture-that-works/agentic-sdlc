#Requires -Version 7.0
<#
    Which hosts the project-owned list file (.github/allowed-web-domains.txt) approves, one row per shape of the file.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')

    function Read-SitesFile {
        param([AllowEmptyString()][string]$Text)
        $path = Join-Path $TestDrive 'allowed-web-domains.txt'
        Set-Content -LiteralPath $path -Value $Text -NoNewline -Encoding utf8NoBOM
        return @(& (Get-Module Orchestrator) { param($p) Read-AllowedWebDomains -Path $p } $path)
    }
}

Describe 'Decision: the approved documentation sites' {
    It '<Case> approves <Expected>' -ForEach @(
        @{ Case = 'hosts in file order';        Text = "pester.dev`ndocs.github.com";                           Expected = @('pester.dev', 'docs.github.com') }
        @{ Case = 'blanks, comments and space'; Text = "# sites`n`n  docs.python.org  `n`t# more`n`ncli.github.com`r`n"; Expected = @('docs.python.org', 'cli.github.com') }
        @{ Case = 'only comments and blanks';   Text = "# no site yet`n`n   `n";                                 Expected = @() }
        @{ Case = 'an empty file';              Text = '';                                                      Expected = @() }
    ) {
        $sites = Read-SitesFile -Text $Text

        $sites | Should -HaveCount $Expected.Count
        if ($Expected.Count) { $sites | Should -Be $Expected }
    }

    It 'a missing file stops the import and names its path' {
        $path = Join-Path $TestDrive 'nowhere/allowed-web-domains.txt'

        { & (Get-Module Orchestrator) { param($p) Read-AllowedWebDomains -Path $p } $path } |
            Should -Throw "*$path*"
    }

    It 'the setting holds the hosts of the repository''s list file, in order' {
        $file = Join-Path $PSScriptRoot '../../.github/allowed-web-domains.txt'

        $sites = @(Get-EngineSetting -Name AllowedWebDomains)

        $sites | Should -Not -BeNullOrEmpty
        $sites | Should -Be @(Read-SitesFile -Text (Get-Content -LiteralPath $file -Raw))
        $sites | ForEach-Object { $_ | Should -Match '^[a-z0-9.-]+$' -Because 'a site is a bare host: no scheme, path, wildcard or tool syntax' }
    }
}
