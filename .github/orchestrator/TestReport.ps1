#Requires -Version 7.0
<#
    The report decisions of the full test run, dot-sourced by test.ps1. No file, no console, no
    runner. The budgets are in the Test budgets table of tests/journeys/README.md.
#>

# An empty Folder in the table stands for every test of that runner.
function ConvertFrom-TestBudgetTable {
    param([AllowEmptyCollection()][AllowEmptyString()][string[]]$Lines = @())
    $state = 'before'   # before the Test budgets lead, in its table, or past it
    $seenRow = $false
    $budgets = foreach ($line in $Lines) {
        if ($state -eq 'before') { if ($line -match '^\*\*Test budgets\*\*') { $state = 'in' }; continue }
        if ($state -eq 'past') { continue }
        if ($line -notmatch '^\|' -and $line.Trim() -and $seenRow) { $state = 'past'; continue }
        if ($line -match '^\|') { $seenRow = $true }
        if ($line -match '^\|\s*([^|`]+?)\s*\|\s*([^|]+?)\s*\|\s*([\d.]+)\s*s\s*\|\s*$') {
            $runner, $tests, $seconds = $Matches[1], $Matches[2], [double]::Parse($Matches[3], [cultureinfo]::InvariantCulture)
            $folder = if ($tests -match '`([^`]+)`') { $Matches[1] } else { '' }
            [pscustomobject]@{ Runner = $runner; Folder = $folder; Seconds = $seconds }
        }
    }
    return @($budgets)
}

function Get-TestBudget {
    param([object[]]$Budgets = @(), [string]$Runner, [string]$File = '')
    $rows = @($Budgets | Where-Object { $_.Runner -eq $Runner })
    $row = $rows | Where-Object { $_.Folder -and $File.Replace('\', '/').StartsWith($_.Folder) } | Select-Object -First 1
    if (-not $row) { $row = $rows | Where-Object { -not $_.Folder } | Select-Object -First 1 }
    if ($row) { return $row.Seconds }
    return $null
}

# A time is compared at the precision it is printed, so 0.2004 s is not over 0.2 s.
function Format-OutlierReport {
    param([Parameter(Mandatory)][string]$Runner, [double]$Seconds, [object[]]$Tests = @(), [bool]$BudgetsRead = $true, [switch]$NotRun)
    if ($NotRun) { return @("Outliers  $Runner  did not run") }
    $inv = [cultureinfo]::InvariantCulture
    $lines = @([string]::Format($inv, 'Outliers  {0}  {1:N1}s', $Runner, $Seconds))
    $over = @($Tests | Where-Object { $null -ne $_.Budget -and [math]::Round($_.Seconds, 2) -gt $_.Budget } | Sort-Object Seconds -Descending)
    if (-not $BudgetsRead)       { $lines += '    no budgets read' }
    elseif ($Tests.Count -eq 0)  { $lines += '    no test times measured' }
    elseif ($over.Count -eq 0)   { $lines += '    no outliers' }
    else { $lines += $over | ForEach-Object { [string]::Format($inv, '    {0:N2}s  over {1} s  {2}', $_.Seconds, $_.Budget, $_.Name) } }
    return $lines
}

# A mocked call does not count: no command of the function itself ran.
function Get-UnreachedExport {
    param([string[]]$Exports = @(), [object[]]$Executed = @())
    $reached = @($Executed | ForEach-Object { $_.Function } | Sort-Object -Unique)
    return @($Exports | Where-Object { $_ -notin $reached })
}

function Format-SkippedTest {
    param([object]$Result)
    if (-not $Result) { return @() }
    return @($Result.Skipped | Where-Object { $_ } | ForEach-Object {
        $record = @($_.ErrorRecord) | Select-Object -First 1
        $reason = if ($record) { $record.Exception.Message } else { 'no reason given' }
        "        skipped $($_.ExpandedPath): $reason"
    })
}
