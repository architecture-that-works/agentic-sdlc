#Requires -Version 7.0
<#
    Decision table — check-codeowners.ps1: every GovernancePaths entry has a code owner in the
    repository's .github/CODEOWNERS. Coverage, not exact text: a project's own extra lines
    pass. Each row writes one CODEOWNERS file (or none), runs the check, and asserts the exit
    code and the entry it names.

    The lines a template update appends for the entries without a code owner
    (Get-MissingCodeOwnersLines, #692) are the second table: they name the owners the file
    gives for itself, read by the same last-match and coverage rule.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
    $script:Check = 'check-codeowners.ps1'
    # The file setup writes: generator output from GovernancePaths, owned by one login.
    $script:Generated = (& (Get-Module Orchestrator) {
            Format-CodeOwnersLines -Paths @($OrchestratorConfig.GovernancePaths) -Login 'owner'
        }) -join "`n"
}

Describe 'Decision: check-codeowners' {
    AfterEach { Remove-CheckRepo $script:root }

    It '<Case> — exit <Exit>' -ForEach @(
        @{ Case = 'every entry covered (the generated file)'; Exit = 0; Shape = 'generated' }
        @{ Case = 'one entry missing'; Exit = 1; Shape = 'no-skills'; Named = '.agents/skills/*' }
        @{ Case = 'an extra project line'; Exit = 0; Shape = 'extra' }
        @{ Case = 'patterns with a leading /'; Exit = 0; Shape = 'rooted' }
        @{ Case = 'a catch-all * line'; Exit = 0; Shape = 'catch-all' }
        @{ Case = 'a folder above the entry'; Exit = 0; Shape = 'parent' }
        @{ Case = 'the entry only in a comment'; Exit = 1; Shape = 'comment'; Named = '.agents/skills/*' }
        @{ Case = 'the entry on a line with no owner'; Exit = 1; Shape = 'owner-less'; Named = '.agents/skills/*' }
        @{ Case = 'a later owner-less line un-owns a catch-all'; Exit = 1; Shape = 'unowned-after-catch-all'; Named = 'docs/adr/*' }
        @{ Case = 'no CODEOWNERS file'; Exit = 1; Shape = 'missing'; Named = 'CODEOWNERS not found' }
    ) {
        $row = $_
        $withoutSkills = (@($script:Generated -split "`n") | Where-Object { $_ -notmatch '^\.agents/skills/' }) -join "`n"
        $text = switch ($Shape) {
            'generated'               { $script:Generated }
            'no-skills'               { $withoutSkills }
            'extra'                   { "$($script:Generated)`n/docs/ @someone-else`n" }
            'rooted'                  { (@($script:Generated -split "`n") | ForEach-Object { if ($_ -match '^#') { $_ } else { "/$_" } }) -join "`n" }
            'catch-all'               { "* @owner`n" }
            'parent'                  { "$withoutSkills`n.agents/ @owner`n" }
            'comment'                 { "$withoutSkills`n# .agents/skills/ @owner`n" }
            'owner-less'              { "$withoutSkills`n.agents/skills/`n" }
            'unowned-after-catch-all' { "* @owner`ndocs/adr/`n" }
            'missing'                 { $null }
        }
        $script:root = New-CheckRepo -Check $script:Check -Files @(@{ '.github/CODEOWNERS' = $text; 'README.md' = "# r`n" })

        $result = Invoke-CheckScript -Root $script:root -Check $script:Check

        $result.Exit | Should -Be $Exit -Because $result.Output
        if ($row.Named) { $result.Output | Should -Match ([regex]::Escape($row.Named)) }
        if ($Exit -eq 1 -and $Shape -ne 'missing') {
            @($result.Lines | Where-Object { "$_" -like 'FAIL:*' }).Count | Should -Be 1 -Because 'only the uncovered entry is named'
        }
    }
}

Describe 'Decision: the code-owner lines an update adds' {
    It '<Case>' -ForEach @(
        @{ Case = 'one owner'; Text = ".github/CODEOWNERS @owner`n"; Lines = @('docs/new.md @owner') }
        @{ Case = 'several owners, all on each line in the file''s order'; Text = ".github/CODEOWNERS @b @acme/team a@example.invalid`n"; Lines = @('docs/new.md @b @acme/team a@example.invalid') }
        @{ Case = 'the owner a catch-all gives'; Text = "* @owner`ndocs/new.md`n"; Lines = @('docs/new.md @owner') }
        @{ Case = 'the owner a parent folder gives'; Text = "* @other`n.github/ @owner`n"; Lines = @('docs/new.md @owner') }
        @{ Case = 'a line rooted with /'; Text = "/.github/CODEOWNERS @owner`n"; Lines = @('docs/new.md @owner') }
        @{ Case = 'the last line that covers the file wins'; Text = ".github/CODEOWNERS @first`r`n.github/ @last`r`n"; Lines = @('docs/new.md @last') }
        @{ Case = 'a comment after the owner is not read'; Text = ".github/CODEOWNERS @owner # not @someone`n"; Lines = @('docs/new.md @owner') }
        @{ Case = 'a dir/* entry is written as its folder, one line per entry in order'; Text = "* @owner`n"; Uncovered = @('docs/new/*', 'a.md'); Lines = @('docs/new/ @owner', 'a.md @owner') }
        @{ Case = 'no line covers the file itself: none'; Text = "AGENTS.md @owner`n"; Lines = @() }
        @{ Case = 'a later owner-less line covers it: none'; Text = "* @owner`n.github/CODEOWNERS`n"; Lines = @() }
        @{ Case = 'nothing uncovered: none'; Text = "* @owner`n"; Uncovered = @(); Lines = @() }
        @{ Case = 'an empty file: none'; Text = ''; Lines = @() }
    ) {
        $entries = if ($_.ContainsKey('Uncovered')) { $_.Uncovered } else { @('docs/new.md') }

        $added = @(Get-MissingCodeOwnersLines -Text $Text -Uncovered $entries)

        $added -join "`n" | Should -BeExactly ($Lines -join "`n")
    }
}
