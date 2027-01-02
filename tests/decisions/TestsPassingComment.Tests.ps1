#Requires -Version 7.0
<#
    What the Tests Passing comment quotes from the full test run (#781): one row per shape of its output.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
    . (Join-Path $PSScriptRoot '../../.github/orchestrator/TestReport.ps1')
    $script:module = Get-Module Orchestrator
}

Describe 'Decision: the summary in the Tests Passing comment' {
    BeforeAll {
        $slow = @(1..4 | ForEach-Object { [pscustomobject]@{ Name = "slow test $_"; Seconds = 2.0 + $_; Budget = 1.0 } })
        $script:outliers = @{
            pytest = @(Format-OutlierReport -Runner 'pytest' -Seconds 12.3 -Tests $slow)
            Pester = @(Format-OutlierReport -Runner 'Pester' -Seconds 45.6 -Tests $slow)
            NotRun = @(Format-OutlierReport -Runner 'Pester' -NotRun)
        }
    }

    It 'quotes the runners'' lines when <Case>' -ForEach @(
        @{ Case = 'Pester ran'; Report = 'Pester'
           Summary = 'pytest  passed  0.1s', 'Pester  passed  0.1s  of an earlier run',
                     'pytest  passed  12.3s', 'Pester  passed  45.6s  Pester 5.7.1  line coverage 90.0%  ran: -Full', '        skipped a test: no reason given'
           Quoted = 'pytest  passed  12.3s', 'Pester  passed  45.6s  Pester 5.7.1  line coverage 90.0%  ran: -Full' }
        @{ Case = 'Pester was skipped'; Report = 'NotRun'
           Summary = 'pytest  passed  12.3s', 'Pester  skipped  no template file touched'
           Quoted = 'pytest  passed  12.3s', 'Pester  skipped  no template file touched' }
        @{ Case = 'a summary line is missing'; Report = 'Pester'
           Summary = @('pytest  passed  12.3s')
           Quoted = 'pytest  passed  12.3s', 'Pester: no summary line found in the test output' }
    ) {
        $output = @('Test summary'; $Summary; ''; $outliers.pytest; $outliers[$Report]) -join "`r`n"
        $body = & $module { param($o) Format-TestResultComment -Output $o -ExitCode 0 } $output
        $body | Should -BeExactly "🤖✅ Tests Passing`n``````text`n$($Quoted -join "`n")`n``````"
    }
}
