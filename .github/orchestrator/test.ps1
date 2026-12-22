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
        runs this command stops at its timeout-minutes — the TEST_TIMEOUT_MINUTES
        repository variable or, when that is unset, the workflow's default.

    It prints the Pester version it runs on, before the run and on Pester's summary
    line, so a difference between a machine and the runner shows in the output. It ends
    with one summary line per runner — passed or failed, and how long it took; for
    Pester also the measured line coverage and the floor — and exits non-zero when
    either runner failed or the coverage is below the floor.

    Its output ends with one outlier report per runner, pytest then Pester: a heading
    line with the runner's total time, then every test that took longer than the budget
    the Test budgets table of tests/journeys/README.md states for it, slowest first, or
    `no outliers` (the decision is .github/orchestrator/TestReport.ps1). The times are read from fields — pytest's from a temporary JUnit XML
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

# The budget decision of the outlier reports: ConvertFrom-TestBudgetTable, Get-TestBudget,
# Format-OutlierReport.
. "$PSScriptRoot/TestReport.ps1"

# Every executed test of a Pester block, with the block names down to it.
function Get-PesterBlockTests {
    param([object]$Block, [string]$File)
    foreach ($test in @($Block.Tests | Where-Object { $_ -and $_.Executed })) {
        $path = @($test.Path | Select-Object -SkipLast 1) + @($test.ExpandedName)
        [pscustomobject]@{ File = $File; Name = "$File > $($path -join ' > ')"; Seconds = $test.Duration.TotalSeconds }
    }
    foreach ($child in @($Block.Blocks | Where-Object { $_ })) { Get-PesterBlockTests -Block $child -File $File }
}

# Pure: the newest Pester 5 or later among the -Available modules, or $null.
function Select-PesterModule {
    param([object[]]$Available = @())
    return $Available | Where-Object { $_ -and $_.Version -ge [version]'5.0' } | Sort-Object Version -Descending | Select-Object -First 1
}

# Pure: the Pester run's files in order — every table and journey (-Found) that is not a
# report (-Reports), sorted by name, then the reports that exist (-PresentReports), last,
# so they read what every other file did.
function Get-PesterRunOrder {
    param([object[]]$Found = @(), [string[]]$Reports = @(), [string[]]$PresentReports = @())
    $tables = @($Found | Where-Object { $_ -and $_.FullName -notin $Reports } | Sort-Object Name | ForEach-Object { $_.FullName })
    return $tables + @($PresentReports)
}

# Pure: each executed Pester test of -Result with its time and the budget the Test
# budgets table (-Budgets) gives the folder of its file; none when there is no result.
function Get-PesterTestTimes {
    param([object]$Result, [string]$Root, [object[]]$Budgets = @())
    if (-not $Result) { return @() }
    $tests = @(foreach ($container in @($Result.Containers)) {
        $file = [System.IO.Path]::GetRelativePath($Root, "$($container.Item)").Replace('\', '/')
        foreach ($block in @($container.Blocks)) { Get-PesterBlockTests -Block $block -File $file }
    })
    return @($tests | ForEach-Object {
        [pscustomobject]@{ Name = $_.Name; Seconds = $_.Seconds; Budget = (Get-TestBudget -Budgets $Budgets -Runner 'Pester' -File $_.File) }
    })
}

# Pure: the line coverage of a Pester result — of the lines holding a command, those
# where one ran — as Percent (0 when none was measured: below any floor), the summary
# Text with the floor, and Covered: whether Percent reaches -Floor.
function Get-LineCoverage {
    param([object]$Result, [int]$Floor)
    $percent  = 0
    $coverage = 'no coverage measured'
    if ($Result -and $Result.CodeCoverage) {
        $key = { "$($_.File)|$($_.Line)" }
        $hit = @($Result.CodeCoverage.CommandsExecuted | ForEach-Object $key | Sort-Object -Unique)
        $all = @(@($Result.CodeCoverage.CommandsExecuted) + @($Result.CodeCoverage.CommandsMissed) | ForEach-Object $key | Sort-Object -Unique)
        if ($all.Count -gt 0) {
            $percent  = 100 * $hit.Count / $all.Count
            $coverage = 'line coverage {0:N1}% of .github/orchestrator/ ({1} of {2} lines)' -f $percent, $hit.Count, $all.Count
        }
    }
    return [pscustomobject]@{ Percent = $percent; Text = "$coverage, floor $Floor%"; Covered = $percent -ge $Floor }
}

# Pure: whether the Pester run passed — a result, its verdict Passed, and no failed test.
function Test-PesterPassed {
    param([object]$Result)
    return [bool]($Result -and $Result.Result -eq 'Passed' -and $Result.FailedCount -eq 0)
}

# Pure: the summary — one line per runner, passed or FAILED with its time (Pester also its
# version and the -Coverage text), a line when the coverage is below -Floor — and the Exit
# code: 1 when either runner failed or the coverage is below the floor, else 0.
function Get-TestSummary {
    param([int]$PytestExit, [double]$PytestTime, [bool]$PesterPassed, [double]$PesterTime,
        [object]$PesterVersion, [object]$Coverage, [int]$Floor)
    $verdict = { param($ok) if ($ok) { 'passed' } else { 'FAILED' } }
    $lines = @(
        ('pytest  {0}  {1:N1}s' -f (& $verdict ($PytestExit -eq 0)), $PytestTime)
        ('Pester  {0}  {1:N1}s  Pester {2}  {3}' -f (& $verdict ($PesterPassed -and $Coverage.Covered)), $PesterTime, $PesterVersion, $Coverage.Text)
        if (-not $Coverage.Covered) {
            "        line coverage is below the floor of $Floor% (`$CoverageFloor in .github/orchestrator/test.ps1)"
        }
    )
    $exit = if ($PytestExit -ne 0 -or -not $PesterPassed -or -not $Coverage.Covered) { 1 } else { 0 }
    return [pscustomobject]@{ Lines = $lines; Exit = $exit }
}

$guide = Join-Path $root 'tests/journeys/README.md'
$budgets = if (Test-Path -LiteralPath $guide) { @(ConvertFrom-TestBudgetTable -Lines (Get-Content -LiteralPath $guide)) } else { @() }
$pytestTests = @()
$pesterTests = @()

# ── Pester 5 ──────────────────────────────────────────────────────────────────
$journeys  = Join-Path $root 'tests/journeys'
$decisions = Join-Path $root 'tests/decisions'
$reports   = @('StateMachine.Tests.ps1', 'ExportReach.Tests.ps1' | ForEach-Object { Join-Path $journeys $_ })
$pester = Select-PesterModule -Available @(Get-Module -ListAvailable Pester)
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
    Write-Host ''
    Write-Host "━━━ Pester $($pester.Version)" -ForegroundColor Cyan
    Import-Module $pester.Path -Force
    $found = @($decisions, $journeys | ForEach-Object { Get-ChildItem -LiteralPath $_ -Filter '*.Tests.ps1' -File })
    $files = @(Get-PesterRunOrder -Found $found -Reports $reports -PresentReports @($reports | Where-Object { Test-Path -LiteralPath $_ }))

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
    $pesterPassed = Test-PesterPassed -Result $result

    # Each executed test's time from the result object, budgeted by the folder of its file.
    $pesterTests = @(Get-PesterTestTimes -Result $result -Root $root -Budgets $budgets)

    # The coverage gate, on line coverage.
    $coverage = Get-LineCoverage -Result $result -Floor $CoverageFloor
} finally {
    Pop-Location
}

# ── Summary ───────────────────────────────────────────────────────────────────
$summary = Get-TestSummary -PytestExit $pytestExit -PytestTime $pytestTime -PesterPassed $pesterPassed -PesterTime $pesterTime `
    -PesterVersion $pester.Version -Coverage $coverage -Floor $CoverageFloor
Write-Host ''
Write-Host 'Test summary'
foreach ($line in $summary.Lines) { Write-Output $line }
# The outlier reports: information only, printed on pass and on fail, last.
Write-Output ''
Format-OutlierReport -Runner 'pytest' -Seconds $pytestTime -Tests $pytestTests -BudgetsRead ($budgets.Count -gt 0) | Write-Output
Format-OutlierReport -Runner 'Pester' -Seconds $pesterTime -Tests $pesterTests -BudgetsRead ($budgets.Count -gt 0) | Write-Output
exit $summary.Exit
