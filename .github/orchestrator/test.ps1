#Requires -Version 7.0
<#
.SYNOPSIS
    The full test run: pytest with the coverage gate for src/, then one Pester run over
    the orchestrator's decision tables and journeys — one exit code.

.DESCRIPTION
    The one command that runs every test. The `test` job of ci.yml, the implement
    stage's independent verification and ship's local CI all call it.

      1. Pester 5 must be available; when it is not, the command stops with the line
         that installs it (it never installs anything itself).
      2. uv run pytest --cov=src --cov-report=term-missing --cov-fail-under=80
      3. One Pester run: every decision table (tests/decisions/) and every journey
         (tests/journeys/), sorted by name, then the two reports last, so they read
         what every one of them did: the state-machine report
         (tests/journeys/StateMachine.Tests.ps1) checks the label transitions, the
         export-reach report (tests/journeys/ExportReach.Tests.ps1) that every
         exported function was reached. Line coverage is measured over the
         module: .github/orchestrator/Orchestrator.psm1 and its lib/, stages/ and
         engines/.

    The Pester run holds three gates:
      - Coverage floor: the run fails when the line coverage of the orchestrator module
        is below $CoverageFloor, set once below in this file.
      - Complete state machine: the state-machine report fails, naming it, for each
        designed transition (an AllowedFrom entry of $StateLabels in
        .github/orchestrator/lib/Config.ps1) no table or journey exercised.
      - Time budget: the step of the `test` job in .github/workflows/ci.yml that
        runs this command stops at its timeout-minutes.

    It prints the Pester version it runs on, before the run and on Pester's summary
    line, so a difference between a machine and the runner shows in the output. It ends
    with one summary line per runner — passed or failed, and how long it took; for
    Pester also the measured line coverage and the floor — and exits non-zero when
    either runner failed or the coverage is below the floor.

    Its output ends with one outlier report per runner, pytest then Pester: a heading
    line with the runner's total time, then every test that took longer than the budget
    the Test budgets table of tests/journeys/README.md states for it, slowest first, or
    `no outliers`. The times are read from fields — pytest's from a temporary JUnit XML
    file it writes, Pester's from its result object. The reports are information only:
    they print whether the run passed or failed and never change the exit code.

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/test.ps1
#>
param()

$ErrorActionPreference = 'Stop'

# The lowest line coverage of the orchestrator module the Pester run accepts, in whole percent.
$CoverageFloor = 83

$root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).ProviderPath

# The per-test budgets, parsed from the lines of the one place they are stated: the Test
# budgets table of tests/journeys/README.md. Pure: lines in, rows out. Each row gives
# { Runner; Folder; Seconds }; an empty Folder is every test of that runner.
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
            $runner, $tests, $seconds = $Matches[1], $Matches[2], [double]$Matches[3]
            $folder = if ($tests -match '`([^`]+)`') { $Matches[1] } else { '' }
            [pscustomobject]@{ Runner = $runner; Folder = $folder; Seconds = $seconds }
        }
    }
    return @($budgets)
}

# The budget of one test: the row of its runner whose folder holds its file, else the row
# of its runner for every test; $null when the guide states none.
function Get-TestBudget {
    param([object[]]$Budgets, [string]$Runner, [string]$File)
    $rows = @($Budgets | Where-Object { $_.Runner -eq $Runner })
    $row = $rows | Where-Object { $_.Folder -and $File.Replace('\', '/').StartsWith($_.Folder) } | Select-Object -First 1
    if (-not $row) { $row = $rows | Where-Object { -not $_.Folder } | Select-Object -First 1 }
    if ($row) { return $row.Seconds }
    return $null
}

# One runner's outlier report, as lines: a heading with the runner's total time, then each
# test over its budget, slowest first. Any runner feeds it a list of { Name; Seconds; Budget }.
function Format-OutlierReport {
    param([Parameter(Mandatory)][string]$Runner, [double]$Seconds, [object[]]$Tests = @(), [bool]$BudgetsRead = $true)
    $lines = @('Outliers  {0}  {1:N1}s' -f $Runner, $Seconds)
    $over = @($Tests | Where-Object { $null -ne $_.Budget -and [math]::Round($_.Seconds, 2) -gt $_.Budget } | Sort-Object Seconds -Descending)
    if (-not $BudgetsRead)       { $lines += '    no budgets read' }
    elseif ($Tests.Count -eq 0)  { $lines += '    no test times measured' }
    elseif ($over.Count -eq 0)   { $lines += '    no outliers' }
    else { $lines += $over | ForEach-Object { '    {0:N2}s  over {1} s  {2}' -f $_.Seconds, $_.Budget, $_.Name } }
    return $lines
}

# Every executed test of a Pester block, with the block names down to it.
function Get-PesterBlockTests {
    param([object]$Block, [string]$File)
    foreach ($test in @($Block.Tests | Where-Object { $_ -and $_.Executed })) {
        $path = @($test.Path | Select-Object -SkipLast 1) + @($test.ExpandedName)
        [pscustomobject]@{ File = $File; Name = "$File > $($path -join ' > ')"; Seconds = $test.Duration.TotalSeconds }
    }
    foreach ($child in @($Block.Blocks | Where-Object { $_ })) { Get-PesterBlockTests -Block $child -File $File }
}

$guide = Join-Path $root 'tests/journeys/README.md'
$budgets = if (Test-Path -LiteralPath $guide) { @(ConvertFrom-TestBudgetTable -Lines (Get-Content -LiteralPath $guide)) } else { @() }
$pytestTests = @()
$pesterTests = @()

# ── Pester 5 ──────────────────────────────────────────────────────────────────
$journeys  = Join-Path $root 'tests/journeys'
$decisions = Join-Path $root 'tests/decisions'
$reports   = @('StateMachine.Tests.ps1', 'ExportReach.Tests.ps1' | ForEach-Object { Join-Path $journeys $_ })
$pester = Get-Module -ListAvailable Pester | Where-Object { $_.Version -ge [version]'5.0' } |
    Sort-Object Version -Descending | Select-Object -First 1
if (-not $pester) {
    Write-Host 'Pester 5 is not installed. Install it, then run this command again:' -ForegroundColor Red
    Write-Host '  Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser -Force'
    exit 1
}

Push-Location -LiteralPath $root
try {
    # ── pytest ────────────────────────────────────────────────────────────────
    Write-Host '━━━ pytest' -ForegroundColor Cyan
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $junitFile = Join-Path ([System.IO.Path]::GetTempPath()) "pytest-junit-$PID.xml"
    Remove-Item -LiteralPath $junitFile -ErrorAction SilentlyContinue
    & uv run pytest --cov=src --cov-report=term-missing --cov-fail-under=80 "--junit-xml=$junitFile"
    $pytestExit = $LASTEXITCODE
    $pytestTime = $clock.Elapsed.TotalSeconds
    # Each test's time from the JUnit XML pytest wrote (setup and teardown included).
    if (Test-Path -LiteralPath $junitFile) {
        $junit = [xml](Get-Content -LiteralPath $junitFile -Raw)
        $pytestBudget = Get-TestBudget -Budgets $budgets -Runner 'pytest' -File ''
        $pytestTests = @($junit.SelectNodes('//testcase') | ForEach-Object {
            [pscustomobject]@{ Name = "$($_.classname)::$($_.name)"; Seconds = [double]$_.time; Budget = $pytestBudget }
        })
        Remove-Item -LiteralPath $junitFile -ErrorAction SilentlyContinue
    }

    # ── Pester ────────────────────────────────────────────────────────────────
    $percent = 0   # no coverage measured is below any floor
    Write-Host ''
    Write-Host "━━━ Pester $($pester.Version)" -ForegroundColor Cyan
    Import-Module $pester.Path -Force
    $tables = @($decisions, $journeys | ForEach-Object { Get-ChildItem -LiteralPath $_ -Filter '*.Tests.ps1' -File } |
        Where-Object { $_.FullName -notin $reports } | Sort-Object Name | ForEach-Object { $_.FullName })
    $files  = $tables + @($reports | Where-Object { Test-Path -LiteralPath $_ })

    $coverageFile = Join-Path ([System.IO.Path]::GetTempPath()) "pester-coverage-$PID.xml"
    $config = New-PesterConfiguration
    $config.Run.Container            = @($files | ForEach-Object { New-PesterContainer -Path $_ })
    $config.Run.PassThru             = $true
    $config.Output.Verbosity         = 'Normal'
    $config.CodeCoverage.Enabled     = $true
    # The module only: Orchestrator.psm1 and its lib/, stages/ and engines/. The
    # runnables beside it (this file, orchestrator.ps1, setup.ps1, …) and the
    # Settings Library are not the module and are not counted.
    $module = Join-Path $root '.github/orchestrator'
    $config.CodeCoverage.Path        = @(@(Join-Path $module 'Orchestrator.psm1') +
        @('lib', 'stages', 'engines' | ForEach-Object { Get-ChildItem -LiteralPath (Join-Path $module $_) -Recurse -File -Include '*.ps1' } |
            ForEach-Object { $_.FullName }))
    $config.CodeCoverage.OutputPath  = $coverageFile
    $config.CodeCoverage.CoveragePercentTarget = 0   # gated below, on line coverage ($CoverageFloor)

    # A fresh record of what the tables and journeys do, read by the reports: the
    # label transitions, the exported functions reached, the journeys started.
    $global:OrchestratorJourneyTransitions = $null
    $global:OrchestratorExportReach = $null
    $global:OrchestratorJourneyStarts = 0
    $clock.Restart()
    $result = Invoke-Pester -Configuration $config
    $pesterTime = $clock.Elapsed.TotalSeconds
    Remove-Item -LiteralPath $coverageFile -ErrorAction SilentlyContinue
    $pesterPassed = $result -and $result.Result -eq 'Passed' -and $result.FailedCount -eq 0

    # Each executed test's time from the result object, budgeted by the folder of its file.
    if ($result) {
        $pesterTests = @(foreach ($container in @($result.Containers)) {
            $file = [System.IO.Path]::GetRelativePath($root, "$($container.Item)").Replace('\', '/')
            foreach ($block in @($container.Blocks)) { Get-PesterBlockTests -Block $block -File $file }
        }) | ForEach-Object {
            [pscustomobject]@{ Name = $_.Name; Seconds = $_.Seconds; Budget = (Get-TestBudget -Budgets $budgets -Runner 'Pester' -File $_.File) }
        }
        $pesterTests = @($pesterTests)
    }

    # Line coverage: of the lines holding a command, those where one ran.
    $coverage = 'no coverage measured'
    if ($result -and $result.CodeCoverage) {
        $key  = { "$($_.File)|$($_.Line)" }
        $hit  = @($result.CodeCoverage.CommandsExecuted | ForEach-Object $key | Sort-Object -Unique)
        $all  = @(@($result.CodeCoverage.CommandsExecuted) + @($result.CodeCoverage.CommandsMissed) | ForEach-Object $key | Sort-Object -Unique)
        if ($all.Count -gt 0) {
            $percent  = 100 * $hit.Count / $all.Count
            $coverage = 'line coverage {0:N1}% of .github/orchestrator/ ({1} of {2} lines)' -f $percent, $hit.Count, $all.Count
        }
    }
    $coverage += ", floor $CoverageFloor%"
    # The coverage gate.
    $covered = $percent -ge $CoverageFloor
} finally {
    Pop-Location
}

# ── Summary ───────────────────────────────────────────────────────────────────
$verdict = { param($ok) if ($ok) { 'passed' } else { 'FAILED' } }
Write-Host ''
Write-Host 'Test summary'
Write-Output ('pytest  {0}  {1:N1}s' -f (& $verdict ($pytestExit -eq 0)), $pytestTime)
Write-Output ('Pester  {0}  {1:N1}s  Pester {2}  {3}' -f (& $verdict ($pesterPassed -and $covered)), $pesterTime, $pester.Version, $coverage)
if (-not $covered) {
    Write-Output "        line coverage is below the floor of $CoverageFloor% (`$CoverageFloor in .github/orchestrator/test.ps1)"
}
# The outlier reports: information only, printed on pass and on fail, last.
Write-Output ''
Format-OutlierReport -Runner 'pytest' -Seconds $pytestTime -Tests $pytestTests -BudgetsRead ($budgets.Count -gt 0) | Write-Output
Format-OutlierReport -Runner 'Pester' -Seconds $pesterTime -Tests $pesterTests -BudgetsRead ($budgets.Count -gt 0) | Write-Output
if ($pytestExit -ne 0 -or -not $pesterPassed -or -not $covered) { exit 1 }
exit 0
