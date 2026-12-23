#Requires -Version 7.0
<#
    Decision table — check-settings-read.ps1: every key of both settings tables
    ($OrchestratorConfig in lib/Config.ps1, $EngineConfig in lib/EngineConfig.ps1) is read
    by the orchestrator or a Command. Each row writes both tables — the one under test with
    two settings, the other with one — and one way of reading the second setting, runs the
    check, and asserts the exit code and the line naming a setting nothing reads.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
    $script:Check = 'check-settings-read.ps1'
    # A table file: -Variable assigned a hashtable of -Keys (each = 1).
    function New-Table {
        param([string]$Variable, [string[]]$Keys)
        $pairs = ($Keys | ForEach-Object { "    $_ = 1" }) -join "`n"
        "#Requires -Version 7.0`n`$$Variable = @{`n$pairs`n}`n"
    }
    # A reader of the first key of each table, and -Line.
    function New-Reader { param([string]$Line) "#Requires -Version 7.0`n`$n = `$OrchestratorConfig.MaxRetries`n`$e = `$EngineConfig.Engine`n$Line`n" }
}

Describe 'Decision: check-settings-read' {
    AfterEach { Remove-CheckRepo $script:root }

    It 'a setting of $OrchestratorConfig read <Case> — exit <Exit>' -ForEach @(
        @{ Case = 'as a member';                   Exit = 0; Where = '.github/orchestrator/stages/Ship.ps1'; Line = '$w = $OrchestratorConfig.Waited' }
        @{ Case = 'by index';                      Exit = 0; Where = '.github/orchestrator/stages/Ship.ps1'; Line = "`$w = `$OrchestratorConfig['Waited']" }
        @{ Case = 'inside a string';               Exit = 0; Where = '.github/orchestrator/stages/Ship.ps1'; Line = '$w = "$($OrchestratorConfig.Waited)s"' }
        @{ Case = 'by a Command';                  Exit = 0; Where = '.github/orchestrator/demo.ps1';       Line = '$w = $OrchestratorConfig.Waited' }
        @{ Case = 'nowhere';                       Exit = 1; Where = '.github/orchestrator/stages/Ship.ps1'; Line = '' }
        @{ Case = 'only in a comment';             Exit = 1; Where = '.github/orchestrator/stages/Ship.ps1'; Line = '<# $OrchestratorConfig.Waited #> # $OrchestratorConfig.Waited is not read' }
        @{ Case = 'as another object''s property'; Exit = 1; Where = '.github/orchestrator/stages/Ship.ps1'; Line = '$w = $ctx.Waited' }
    ) {
        $script:root = New-CheckRepo -Check $script:Check -NoGit -Files @{
            '.github/orchestrator/lib/Config.ps1'       = (New-Table -Variable OrchestratorConfig -Keys MaxRetries, Waited)
            '.github/orchestrator/lib/EngineConfig.ps1' = (New-Table -Variable EngineConfig -Keys Engine)
            $Where                                       = (New-Reader -Line $Line)
        }

        $run = Invoke-CheckScript -Root $script:root -Check $script:Check

        $run.Exit | Should -Be $Exit -Because $run.Output
        if ($Exit -eq 1) {
            $run.Output | Should -Match "The setting 'Waited' in \.github/orchestrator/lib/Config\.ps1 is read by nothing"
            $run.Output | Should -Not -Match "'MaxRetries'|'Engine'"
        }
    }

    It 'a setting of $EngineConfig read <Case> — exit <Exit>' -ForEach @(
        @{ Case = 'as a member';                   Exit = 0; Line = '$t = $EngineConfig.Tries' }
        @{ Case = 'by index';                      Exit = 0; Line = "`$t = `$EngineConfig['Tries']" }
        @{ Case = 'nowhere';                       Exit = 1; Line = '' }
        @{ Case = 'only in a comment';             Exit = 1; Line = '<# $EngineConfig.Tries #> # $EngineConfig.Tries is not read' }
        @{ Case = 'as another object''s property'; Exit = 1; Line = '$t = $OrchestratorConfig.Tries' }
    ) {
        $script:root = New-CheckRepo -Check $script:Check -NoGit -Files @{
            '.github/orchestrator/lib/Config.ps1'       = (New-Table -Variable OrchestratorConfig -Keys MaxRetries)
            '.github/orchestrator/lib/EngineConfig.ps1' = (New-Table -Variable EngineConfig -Keys Engine, Tries)
            '.github/orchestrator/engines/Claude.ps1'   = (New-Reader -Line $Line)
        }

        $run = Invoke-CheckScript -Root $script:root -Check $script:Check

        $run.Exit | Should -Be $Exit -Because $run.Output
        if ($Exit -eq 1) {
            $run.Output | Should -Match "The setting 'Tries' in \.github/orchestrator/lib/EngineConfig\.ps1 is read by nothing"
            $run.Output | Should -Not -Match "'MaxRetries'|'Engine'"
        }
    }

    It 'stops, naming the file, when the <Name> table is missing' -ForEach @(
        @{ Name = 'general';  Present = '.github/orchestrator/lib/EngineConfig.ps1'; Variable = 'EngineConfig';       Key = 'Engine';     Missing = 'lib/Config\.ps1 is missing' }
        @{ Name = 'engine';   Present = '.github/orchestrator/lib/Config.ps1';       Variable = 'OrchestratorConfig'; Key = 'MaxRetries'; Missing = 'lib/EngineConfig\.ps1 is missing' }
    ) {
        $script:root = New-CheckRepo -Check $script:Check -NoGit -Files @{
            $Present = (New-Table -Variable $Variable -Keys $Key)
        }

        $run = Invoke-CheckScript -Root $script:root -Check $script:Check

        $run.Exit | Should -Be 1
        $run.Output | Should -Match $Missing
    }
}
