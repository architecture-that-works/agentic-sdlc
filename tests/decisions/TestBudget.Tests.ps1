#Requires -Version 7.0
<#
    Decision table — the full test run's report decisions (.github/orchestrator/TestReport.ps1,
    dot-sourced by test.ps1): which tests its outlier reports name, which exported
    functions no test reached, and what its summary says of skipped tests. Each row hands the pure functions in-memory input: the lines
    of a guide, a test's runner and file, a runner's measured tests, the exports and the
    commands the coverage result lists as executed, or a result's skipped tests, and asserts what they produce. The
    budgets here are made up for the row; the real ones are stated once, in the Test budgets
    table of tests/journeys/README.md, and no row repeats them. The decisions are not in the
    module, so the table needs neither the module nor the fakes.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../../.github/orchestrator/TestReport.ps1')

    $script:Guide = @(
        '# A guide', ''
        '**Test budgets** — the most one test result may take.', ''
        '| Runner | Tests in | Budget a test |'
        '|---|---|---|'
        '| Pester | `tests/decisions/` | 0.5 s |'
        '| Pester | `tests/journeys/` | 4 s |'
        '| pytest | every test pytest runs | 1.5 s |', ''
        'A later paragraph.', ''
        '| Pester | `tests/other/` | 9 s |'
    )
    $script:Budgets = @(
        [pscustomobject]@{ Runner = 'Pester'; Folder = 'tests/decisions/'; Seconds = 0.5 }
        [pscustomobject]@{ Runner = 'pytest'; Folder = ''; Seconds = 1.5 }
    )
}

Describe 'Decision: the budgets the outlier reports judge by' {
    It 'a guide <Case> gives <Count> budget row(s)' -ForEach @(
        @{ Case = 'with a Test budgets table, a later table not read'; UseGuide = $true; Count = 3
           Expect = 'Pester tests/decisions/ 0.5|Pester tests/journeys/ 4|pytest  1.5' }
        @{ Case = 'without a Test budgets lead'; Lines = @('# A guide', '| Pester | `tests/journeys/` | 4 s |'); Count = 0; Expect = '' }
        @{ Case = 'that is empty'; Lines = @(); Count = 0; Expect = '' }
    ) {
        $in = if ($UseGuide) { $script:Guide } else { [string[]]$Lines }
        $rows = @(ConvertFrom-TestBudgetTable -Lines $in)
        $rows.Count | Should -Be $Count
        ($rows | ForEach-Object { "$($_.Runner) $($_.Folder) $($_.Seconds)" }) -join '|' | Should -BeExactly $Expect
    }

    It 'a <Runner> test in "<File>" has the budget <Budget>' -ForEach @(
        @{ Runner = 'Pester'; File = 'tests/decisions/Paths.Tests.ps1'; Budget = 0.5 }
        @{ Runner = 'Pester'; File = 'tests\decisions\Paths.Tests.ps1'; Budget = 0.5 }
        @{ Runner = 'pytest'; File = ''; Budget = 1.5 }
        @{ Runner = 'Pester'; File = 'tests/journeys/Build.Tests.ps1'; Budget = $null }
        @{ Runner = 'jest'; File = 'web/app.test.js'; Budget = $null }
    ) {
        Get-TestBudget -Budgets $script:Budgets -Runner $Runner -File $File | Should -Be $Budget
    }
}

Describe 'Decision: what a runner''s outlier report names' {
    It '<Case> reports "<Expect>"' -ForEach @(
        @{ Case = 'a test over its budget, slowest first'
           Tests = @(@{ Name = 'a'; Seconds = 0.31; Budget = 0.2 }, @{ Name = 'b'; Seconds = 3.5; Budget = 3 }, @{ Name = 'c'; Seconds = 0.1; Budget = 0.2 })
           Expect = '    3.50s  over 3 s  b|    0.31s  over 0.2 s  a' }
        @{ Case = 'a test at its budget once rounded to the printed 0.01 s'
           Tests = @(@{ Name = 'a'; Seconds = 0.2004; Budget = 0.2 }); Expect = '    no outliers' }
        @{ Case = 'a slow test the guide gives no budget'
           Tests = @(@{ Name = 'a'; Seconds = 60; Budget = $null }); Expect = '    no outliers' }
        @{ Case = 'a runner with no test times'; Tests = @(); Expect = '    no test times measured' }
        @{ Case = 'a guide with no budgets read'; Read = $false
           Tests = @(@{ Name = 'a'; Seconds = 60; Budget = $null }); Expect = '    no budgets read' }
    ) {
        $read = if ($null -eq $Read) { $true } else { $Read }
        $lines = @(Format-OutlierReport -Runner 'Pester' -Seconds 12.34 -Tests @($Tests | ForEach-Object { [pscustomobject]$_ }) -BudgetsRead $read)
        $lines[0] | Should -BeExactly 'Outliers  Pester  12.3s'
        ($lines | Select-Object -Skip 1) -join '|' | Should -BeExactly $Expect
    }

    It 'a runner that was skipped reports one line saying it did not run' {
        $lines = @(Format-OutlierReport -Runner 'Pester' -Seconds 0 -Tests @() -NotRun)
        $lines | Should -BeExactly @('Outliers  Pester  did not run')
    }
}

Describe 'Decision: which exported functions no test reached' {
    It '<Case> names "<Expect>"' -ForEach @(
        @{ Case = 'every export reached, one in another case and one twice'
           Ran = @('get-alpha', 'Get-Beta', 'Get-Beta', '', 'Get-Gamma'); Expect = '' }
        @{ Case = 'one export not reached, beside a private function that ran'
           Ran = @('Get-Alpha', 'Get-Private', 'Get-Gamma'); Expect = 'Get-Beta' }
        @{ Case = 'a coverage result with no executed command'; Ran = @(); Expect = 'Get-Gamma|Get-Alpha|Get-Beta' }
        @{ Case = 'no coverage result'; Ran = $null; Expect = 'Get-Gamma|Get-Alpha|Get-Beta' }
    ) {
        $executed = $null
        if ($null -ne $Ran) { $executed = @($Ran | ForEach-Object { [pscustomobject]@{ Function = $_ } }) }
        $unreached = @(Get-UnreachedExport -Exports @('Get-Gamma', 'Get-Alpha', 'Get-Beta') -Executed $executed)
        $unreached -join '|' | Should -BeExactly $Expect
    }
}

Describe 'Decision: what the summary says of skipped tests' {
    It '<Case> gives "<Expect>"' -ForEach @(
        @{ Case = 'a skipped test with a reason'; Skipped = @(@{ Path = 'A.b'; Reason = 'is skipped, because why' })
           Expect = '        skipped A.b: is skipped, because why' }
        @{ Case = 'a skipped test with no error record'; Skipped = @(@{ Path = 'A.b' })
           Expect = '        skipped A.b: no reason given' }
        @{ Case = 'a result with no skipped test'; Skipped = @(); Expect = '' }
        @{ Case = 'no result'; Skipped = $null; Expect = '' }
    ) {
        $result = $null
        if ($null -ne $Skipped) {
            $result = [pscustomobject]@{ Skipped = @($Skipped | ForEach-Object {
                $record = @(if ($_.Reason) { [pscustomobject]@{ Exception = [Exception]::new($_.Reason) } })
                [pscustomobject]@{ ExpandedPath = $_.Path; ErrorRecord = $record }
            }) }
        }
        @(Format-SkippedTest -Result $result) -join '|' | Should -BeExactly $Expect
    }
}
