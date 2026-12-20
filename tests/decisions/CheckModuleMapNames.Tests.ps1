#Requires -Version 7.0
<#
    Decision table — check-module-map-names.ps1: a Module Map row in TEMPLATE.md or CONTEXT.md
    names its paths and each file's purpose, never a function. Each row writes both documents
    into a temporary repository, runs the check, and asserts its exit code and the violations
    it prints.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
    $script:Check = 'check-module-map-names.ps1'
    $script:PurposeRow = '| checks | `.github/checks/` | `.github/checks/` | one `check-references.ps1`-style file per invariant; ADR-000 is the blank form |'
    function Get-MapDocument {
        param([string]$Name, [string[]]$Rows = @(), [string]$Glossary = '| Stage | A step | — |')
        $body = (@($script:PurposeRow) + $Rows) -join "`n"
        return "# $Name`n`n## Glossary`n`n| Term | Definition | Disambiguation |`n|---|---|---|`n$Glossary`n`n## Module Map`n`nIntro naming ``.github/checks/check-module-map-names.ps1``.`n`n| Module | Path | Bounded Context | Purpose |`n|---|---|---|---|`n$body`n`n## Issue-Type → Files Index`n`n| Working on... | Read first |`n|---|---|`n| check change | ``Get-Thing`` in ``lib/Config.ps1`` |`n"
    }
}

Describe 'Decision: check-module-map-names' {
    AfterEach { Remove-CheckRepo $script:root }

    It '<Case> — exit <Exit>' -ForEach @(
        @{ Case = 'purpose-only rows'; Template = @(); Context = @(); Exit = 0; Fails = @() }
        @{ Case = 'a Verb-Noun name in a TEMPLATE.md row'; Template = @('| orchestrator (library) | `lib/` | `lib/` | the board; `Get-Thing` |'); Context = @()
           Exit = 1; Fails = @(@{ Doc = 'TEMPLATE.md'; Module = 'orchestrator (library)'; Name = 'Get-Thing' }) }
        @{ Case = 'a Python name() in a row'; Template = @(); Context = @('| config | `src/config.py` | `src/` | `load_settings()` reads `.env` |')
           Exit = 1; Fails = @(@{ Doc = 'CONTEXT.md'; Module = 'config'; Name = 'load_settings()' }) }
        @{ Case = 'a Verb-Noun name in the Glossary or Issue-Type Index'; Template = @(); Context = @(); Glossary = '| Signal | Written by `Test-OrchestratorAuthor` | — |'
           Exit = 0; Fails = @() }
        @{ Case = 'a lowercase hyphenated file name and ADR-000 in a row'; Template = @('| checks | `.github/checks/check-references.ps1` | x | `ADR-000`, `check-module-map.ps1` |'); Context = @()
           Exit = 0; Fails = @() }
        @{ Case = 'a violation in a CONTEXT.md row'; Template = @(); Context = @('| main | `src/main.py` | `src/` | `Start-Server` |')
           Exit = 1; Fails = @(@{ Doc = 'CONTEXT.md'; Module = 'main'; Name = 'Start-Server' }) }
        @{ Case = 'two violations'; Template = @('| a | `x/` | x | `Get-One`, `Set-Two` |'); Context = @()
           Exit = 1; Fails = @(@{ Doc = 'TEMPLATE.md'; Module = 'a'; Name = 'Get-One' }, @{ Doc = 'TEMPLATE.md'; Module = 'a'; Name = 'Set-Two' }) }
    ) {
        $glossary = if ($Glossary) { $Glossary } else { '| Stage | A step | — |' }
        $script:root = New-CheckRepo -Check $script:Check -NoGit -Files @(@{
                'TEMPLATE.md' = Get-MapDocument -Name 'TEMPLATE.md' -Rows $Template -Glossary $glossary
                'CONTEXT.md'  = Get-MapDocument -Name 'CONTEXT.md' -Rows $Context -Glossary $glossary
            })

        $run = Invoke-CheckScript -Root $script:root -Check $script:Check

        $run.Exit | Should -Be $Exit -Because $run.Output
        foreach ($f in $Fails) {
            $run.Output | Should -Match ("$([regex]::Escape($f.Doc)) row '$([regex]::Escape($f.Module))': '$([regex]::Escape($f.Name))' is a function — name the file's purpose instead")
        }
        @($run.Lines | Where-Object { $_ -like '*FAIL*' }).Count | Should -Be $Fails.Count
        if ($Exit -eq 0) { $run.Output | Should -Match 'no Module Map row names a function' }
    }

    It 'fails, naming it, when <Missing> is missing' -ForEach @(
        @{ Missing = 'TEMPLATE.md'; Present = 'CONTEXT.md' }
        @{ Missing = 'CONTEXT.md'; Present = 'TEMPLATE.md' }
    ) {
        $script:root = New-CheckRepo -Check $script:Check -NoGit -Files @(@{ $Present = Get-MapDocument -Name $Present })

        $run = Invoke-CheckScript -Root $script:root -Check $script:Check

        $run.Exit | Should -Be 1
        $run.Output | Should -Match "FAIL — $([regex]::Escape($Missing)) is missing"
        @($run.Lines | Where-Object { $_ -like '*FAIL*' }).Count | Should -Be 1
    }
}
