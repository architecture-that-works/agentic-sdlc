#Requires -Version 7.0
<#
    Decision table — check-context-budget.ps1: AGENTS.md and CONTEXT.md stay within their
    word budgets. Each row writes the two documents at a size far below or far above any
    budget, runs the check, and asserts the exit code and the failure line. The budgets
    are not restated here.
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
        @{ Case = 'both documents under their budgets'; Exit = 0; Agents = 10; Context = 10 }
        @{ Case = 'CONTEXT.md over its budget'; Exit = 1; Agents = 10; Context = 50000
           Match = 'CONTEXT\.md: 50000 words \(budget \d+\)'
           Expect = 'move detail into a document that is read on demand' }
        @{ Case = 'CONTEXT.md missing'; Exit = 1; Agents = 10; Context = $null
           Expect = 'CONTEXT.md is missing' }
    ) {
        $files = @{ 'AGENTS.md' = (New-Words $Agents) }
        if ($null -ne $Context) { $files['CONTEXT.md'] = (New-Words $Context) }
        $script:root = New-CheckRepo -Check $script:Check -Files $files -NoGit

        $run = Invoke-CheckScript -Root $script:root -Check $script:Check

        $run.Exit | Should -Be $Exit -Because $run.Output
        if ($Match) { $run.Output | Should -Match $Match }
        if ($Expect) { $run.Output | Should -Match ([regex]::Escape($Expect)) }
    }
}
