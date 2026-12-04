#Requires -Version 7.0
<#
    Decision table — check-source-size.ps1: no Python module under src/ is longer than
    300 lines. Each row writes one file of a given length, runs the check, and asserts the
    exit code and, on a failure, the line naming the file and its length and the fix.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
    $script:Check = 'check-source-size.ps1'
    $script:Base = @{ 'src/main.py' = "print('hello')`n" }

    function New-Lines([int]$Count) {
        ((1..$Count | ForEach-Object { "x = $_" }) -join "`n") + "`n"
    }
}

Describe 'Decision: check-source-size' {
    AfterEach { Remove-CheckRepo $script:root }

    It '<Case> — exit <Exit>' -ForEach @(
        @{ Case = 'a 301-line module under src/'; Exit = 1; Path = 'src/big.py'; Lines = 301
           Expect = 'src/big.py: 301 lines (limit 300)', 'split the module by responsibility' }
        @{ Case = 'a 300-line module under src/'; Exit = 0; Path = 'src/edge.py'; Lines = 300 }
        @{ Case = 'a 400-line Python file outside src/'; Exit = 0; Path = 'tests/long_test.py'; Lines = 400 }
    ) {
        $files = @{ $Path = (New-Lines $Lines) }
        $script:root = New-CheckRepo -Check $script:Check -Files $script:Base, $files -NoGit

        $run = Invoke-CheckScript -Root $script:root -Check $script:Check

        $run.Exit | Should -Be $Exit -Because $run.Output
        foreach ($text in @($Expect | Where-Object { $_ })) {
            $run.Output | Should -Match ([regex]::Escape($text))
        }
    }
}
