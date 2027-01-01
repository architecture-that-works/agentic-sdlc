#Requires -Version 7.0
<#
    Decision table — check-codeowners.ps1: every GovernancePaths entry has a code owner in the
    repository's .github/CODEOWNERS. Coverage, not exact text: a project's own extra lines
    pass. Each row writes one CODEOWNERS file (or none), runs the check, and asserts the exit
    code and the entry it names.

    The lines a template update appends for the entries without a code owner
    (Get-MissingCodeOwnersLines, #692) are the second table: they name the owners the file
    gives for itself, read by the same last-match and coverage rule. The third is the owners of
    a real changed path (Get-PathOwners, #743): GitHub's pattern rules, one row per form.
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
        @{ Case = 'a later owner-less line un-owns a catch-all'; Exit = 1; Shape = 'unowned-after-catch-all'; Named = '.github/checks/*' }
        @{ Case = 'a file written from the older list, with the lines an update adds'; Exit = 0; Shape = 'updated' }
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
            'unowned-after-catch-all' { "* @owner`n.github/checks/`n" }
            'updated'                 {
                # A project's own file from before #743: CONTEXT.md, the ledger and the ADRs on it, the three new entries not.
                $old = (@($script:Generated -split "`n") | Where-Object { $_ -notmatch '^(CLAUDE\.md|\.mcp\.json|\.claude/) ' }) -join "`n"
                $old += "`nCONTEXT.md @owner`n.out-of-scope.md @owner`ndocs/adr/ @owner`n"
                $added = @(Get-MissingCodeOwnersLines -Text $old -Uncovered @(Get-UncoveredGovernancePaths -Text $old))
                $added | Should -HaveCount 3
                $old + ($added -join "`n") + "`n"
            }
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

Describe 'Decision: the code owners of a changed path' {
    It '<Case>: <Path> → <Owners>' -ForEach @(
        @{ Case = 'a file by name, at any depth';              Text = 'notes.md @a';            Path = 'docs/x/notes.md';     Owners = '@a' }
        @{ Case = 'a file by name, another name';              Text = 'notes.md @a';            Path = 'docs/my-notes.md';    Owners = '' }
        @{ Case = 'a leading / anchors to the root';           Text = '/notes.md @a';           Path = 'docs/notes.md';       Owners = '' }
        @{ Case = 'an inner / anchors to the root';            Text = 'docs/notes.md @a';       Path = 'src/docs/notes.md';   Owners = '' }
        @{ Case = 'a folder covers everything below it';       Text = 'db/ @a';                 Path = 'src/db/v1/up.sql';    Owners = '@a' }
        @{ Case = 'a rooted folder does not cover a nested one'; Text = '/db/ @a';              Path = 'src/db/up.sql';       Owners = '' }
        @{ Case = 'a folder pattern is no file of that name';  Text = 'db/ @a';                 Path = 'src/db';              Owners = '' }
        @{ Case = 'a folder named without a / covers its files'; Text = '/src/db @a';           Path = 'src/db/v1/up.sql';    Owners = '@a' }
        @{ Case = 'dir/* covers a direct child';               Text = 'docs/* @a';              Path = 'docs/a.md';           Owners = '@a' }
        @{ Case = 'dir/* covers no nested file';               Text = 'docs/* @a';              Path = 'docs/x/a.md';         Owners = '' }
        @{ Case = 'an extension, at any depth';                Text = '*.sql @a';               Path = 'src/db/up.sql';       Owners = '@a' }
        @{ Case = 'an extension, its dot is no wildcard';      Text = '*.sql @a';               Path = 'src/db/upsql';        Owners = '' }
        @{ Case = 'a star stays inside one folder';            Text = 'src/*/up.sql @a';        Path = 'src/db/v1/up.sql';    Owners = '' }
        @{ Case = 'a leading ** matches at any depth';         Text = '**/logs @a';             Path = 'build/x/logs/a.txt';  Owners = '@a' }
        @{ Case = 'an inner ** matches no folder too';         Text = 'src/**/up.sql @a';       Path = 'src/up.sql';          Owners = '@a' }
        @{ Case = 'a closing ** covers everything below';      Text = 'src/** @a';              Path = 'src/db/up.sql';       Owners = '@a' }
        @{ Case = 'the catch-all';                             Text = '* @a';                   Path = 'src/db/up.sql';       Owners = '@a' }
        @{ Case = 'the case counts';                           Text = 'Docs/ @a';               Path = 'docs/a.md';           Owners = '' }
        @{ Case = 'an escaped space';                          Text = '/my\ docs/ @a';          Path = 'my docs/a.md';        Owners = '@a' }
        @{ Case = 'the last matching line decides';            Text = "* @a`n*.md @b @c";       Path = 'docs/a.md';           Owners = '@b @c' }
        @{ Case = 'a last line without an owner decides too';  Text = "* @a`ndocs/";            Path = 'docs/a.md';           Owners = '' }
        @{ Case = 'a line GitHub does not support is skipped'; Text = "* @a`n!docs/`n[d]ocs/";  Path = 'docs/a.md';           Owners = '@a' }
        @{ Case = 'a comment is not read';                     Text = "# * @a`ndocs/ @b # @c";  Path = 'docs/a.md';           Owners = '@b' }
        @{ Case = 'an empty file';                             Text = '';                       Path = 'docs/a.md';           Owners = '' }
    ) {
        $found = InModuleScope Orchestrator -Parameters @{ Text = $Text; Path = $Path } { param($Text, $Path) , @(Get-PathOwners -Text $Text -Path $Path) }

        $found -join ' ' | Should -BeExactly $Owners
    }
}
