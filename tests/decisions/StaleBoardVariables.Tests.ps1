#Requires -Version 7.0
<#
    Decision table — which of a repository's own variables setup.ps1 deletes after it saved a
    board's ids: a row per case. The board's number and owner are on the repository and not in
    the id map in every row, and are never deleted. The run that deletes is the setup journey
    (tests/journeys/Commands.Tests.ps1).
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
    # The decision alone, read from setup.ps1 without running the Command.
    $setup = (Resolve-Path (Join-Path $PSScriptRoot '../../.github/orchestrator/setup.ps1')).ProviderPath
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($setup, [ref]$null, [ref]$null)
    . ([scriptblock]::Create($ast.Find({ param($n) $n.Name -eq 'Get-StaleBoardVariables' -and $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true).Extent.Text))
}

Describe 'Decision: the board variables setup deletes' {
    It '<Case>' -ForEach @(
        @{ Case = 'nothing is stale'; Lacks = @(); Extra = @(); Absent = @(); Deleted = @() }
        @{ Case = 'the board has no P4 option'; Lacks = @('KANBAN_PRIORITY_OPT_P4'); Extra = @(); Absent = @(); Deleted = @('KANBAN_PRIORITY_OPT_P4') }
        @{ Case = 'the board has no Priority field'
           Lacks = @('KANBAN_PRIORITY_FIELD_ID', 'KANBAN_PRIORITY_OPT_P1', 'KANBAN_PRIORITY_OPT_P2', 'KANBAN_PRIORITY_OPT_P3', 'KANBAN_PRIORITY_OPT_P4')
           Extra = @(); Absent = @()
           Deleted = @('KANBAN_PRIORITY_FIELD_ID', 'KANBAN_PRIORITY_OPT_P1', 'KANBAN_PRIORITY_OPT_P2', 'KANBAN_PRIORITY_OPT_P3', 'KANBAN_PRIORITY_OPT_P4') }
        @{ Case = 'the board has no Estimate field'; Lacks = @('KANBAN_ESTIMATE_FIELD_ID'); Extra = @(); Absent = @(); Deleted = @('KANBAN_ESTIMATE_FIELD_ID') }
        @{ Case = 'the project node id is unresolved'; Lacks = @('KANBAN_PROJECT_ID'); Extra = @(); Absent = @(); Deleted = @('KANBAN_PROJECT_ID') }
        @{ Case = 'other variables are on the repository'; Lacks = @(); Absent = @(); Deleted = @()
           Extra = @('KANBAN_RUNNER_PROFILE', 'GH_APP_SLUG', 'KANBAN_PRIORITY_OPT_P0', 'UNRELATED') }
        @{ Case = 'a board variable without a value is not on the repository'; Lacks = @('KANBAN_PRIORITY_OPT_P4'); Extra = @(); Absent = @('KANBAN_PRIORITY_OPT_P4'); Deleted = @() }
    ) {
        $names = @(Get-BoardVariableNames)
        $ids = @{}
        foreach ($name in $names) {
            if ($name -notin $Lacks + @('KANBAN_PROJECT_NUMBER', 'KANBAN_PROJECT_OWNER')) { $ids[$name] = 'id' }
        }
        $existing = @($names | Where-Object { $_ -notin $Absent }) + $Extra

        @(Get-StaleBoardVariables -Existing $existing -BoardNames $names -Ids $ids) | Should -Be $Deleted
    }
}
