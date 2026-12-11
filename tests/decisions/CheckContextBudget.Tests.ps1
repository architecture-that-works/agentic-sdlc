#Requires -Version 7.0
<#
    Decision table — check-context-budget.ps1: AGENTS.md, TEMPLATE.md and CONTEXT.md each
    stay within its own word budget (800, 5,000 and 3,000). Each row writes the three
    documents, runs the check, and asserts the exit code and the failure line. The sizes
    are far below or far above every budget, except the row that tells the two context
    documents apart: 4,000 words passes in TEMPLATE.md and fails in CONTEXT.md.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
    $script:Check = 'check-context-budget.ps1'

    function New-Words([int]$Count) {
        (1..$Count | ForEach-Object { 'word' }) -join ' '
    }
}

Describe 'Decision: check-context-budget' {
    AfterEach { Remove-CheckRepo $script:root }

    It '<Case> — exit <Exit>' -ForEach @(
        @{ Case = 'every document under its budget'; Exit = 0; Agents = 10; Template = 10; Context = 10 }
        @{ Case = 'AGENTS.md over its budget'; Exit = 1; Agents = 50000; Template = 10; Context = 10
           Match = 'AGENTS\.md: 50000 words \(budget \d+\)' }
        @{ Case = 'TEMPLATE.md over its budget'; Exit = 1; Agents = 10; Template = 50000; Context = 10
           Match = 'TEMPLATE\.md: 50000 words \(budget 5000\)'
           Expect = 'move detail into a document that is read on demand' }
        @{ Case = 'TEMPLATE.md missing'; Exit = 1; Agents = 10; Template = $null; Context = 10
           Expect = 'TEMPLATE.md is missing' }
        @{ Case = 'CONTEXT.md over its budget'; Exit = 1; Agents = 10; Template = 10; Context = 50000
           Match = 'CONTEXT\.md: 50000 words \(budget \d+\)'
           Expect = 'move detail into a document that is read on demand' }
        @{ Case = 'CONTEXT.md missing'; Exit = 1; Agents = 10; Template = 10; Context = $null
           Expect = 'CONTEXT.md is missing' }
        @{ Case = '4,000 words: within TEMPLATE.md''s budget, over CONTEXT.md''s'; Exit = 1; Agents = 10; Template = 4000; Context = 4000
           Match = 'CONTEXT\.md: 4000 words \(budget 3000\)'; NoMatch = 'TEMPLATE\.md' }
    ) {
        $files = @{ 'AGENTS.md' = (New-Words $Agents) }
        if ($null -ne $Template) { $files['TEMPLATE.md'] = (New-Words $Template) }
        if ($null -ne $Context) { $files['CONTEXT.md'] = (New-Words $Context) }
        $script:root = New-CheckRepo -Check $script:Check -Files $files -NoGit

        $run = Invoke-CheckScript -Root $script:root -Check $script:Check

        $run.Exit | Should -Be $Exit -Because $run.Output
        if ($Match) { $run.Output | Should -Match $Match }
        if ($Expect) { $run.Output | Should -Match ([regex]::Escape($Expect)) }
        if ($NoMatch) { $run.Output | Should -Not -Match $NoMatch }
        if ($Exit -eq 1) { @($run.Lines | Where-Object { $_ -like '❌*' }).Count | Should -Be 1 }
    }
}
