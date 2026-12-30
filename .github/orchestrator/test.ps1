#Requires -Version 7.0
<#
.SYNOPSIS
    The full test run: pytest with the coverage gate for src/, then — on a template change,
    in the template, or on request — one Pester run over the orchestrator's decision
    tables and journeys. One exit code.

.DESCRIPTION
    The one command that runs every test. The `test` job of ci.yml, the implement
    stage's independent verification and ship's local CI all call it, with no argument,
    so all three follow the one rule below.

      1. It decides whether to run Pester (Get-PesterDecision in
         .github/orchestrator/TemplateRecord.ps1), with local git only — no network call,
         no settings. Pester runs:
           - with -Full ('requested');
           - when the repository holds no template record (.github/template-record.json,
             written first by setup's claim and renewed by the template-update Command)
             — the template itself, or a project set up before #639 that has not run
             update.ps1 -RecordOnly ('no template record');
           - when the base cannot be resolved — origin/HEAD names no branch, or HEAD
             shares no history with it ('no base ref');
           - when the change — the files that differ between the merge-base of HEAD and
             origin/<default branch> and the working tree, plus untracked files —
             touches a template-owned path (the list in update.ps1) whose file differs
             from the recorded commit ('template files differ from <short>: <paths>').
         Otherwise Pester is skipped: the change touches no template file, or every
         template file it touches equals the record — the template-update pull request.
      2. When Pester runs, Pester 5 must be available; when it is not, the command stops
         with the line that installs it (it never installs anything itself).
      3. uv run pytest --cov=src --cov-report=term-missing --cov-fail-under=80, always.
      4. When Pester runs, one Pester run: every decision table (tests/decisions/) and
         every journey (tests/journeys/), sorted by name, then the state-machine report
         (tests/journeys/StateMachine.Tests.ps1) last, so it reads the label transitions
         every one of them caused. Line coverage is measured over the module:
         .github/orchestrator/Orchestrator.psm1 and its lib/, stages/ and engines/.

    The Pester run holds four gates:
      - Coverage floor: the run fails when the line coverage of the orchestrator module
        is below $CoverageFloor, set once below in this file.
      - Export reach: the run fails, naming it, for each function in FunctionsToExport
        of .github/orchestrator/Orchestrator.psd1 that no table or journey reached: the
        coverage result lists no executed command of that function.
      - Complete state machine: the state-machine report fails, naming it, for each
        designed transition (an AllowedFrom entry of $StateLabels in
        .github/orchestrator/lib/Config.ps1) no table or journey exercised.
      - Time budget: the step of the `test` job in .github/workflows/ci.yml that
        runs this command stops at its timeout-minutes — the TEST_TIMEOUT_MINUTES
        repository variable or, when that is unset, the workflow's default.

    It prints the Pester version it runs on, before the run and on Pester's summary
    line, so a difference between a machine and the runner shows in the output. It ends
    with one summary line per runner — passed or failed, and how long it took; for
    Pester also the measured line coverage, the floor and why it ran (`ran: <reason>`),
    or `Pester  skipped  <reason>` when it did not. After Pester's line comes one line for
    each skipped Pester test, with its name and the reason for the skip, both read from
    Pester's result object; a skipped test never changes the exit code. The command exits non-zero when a runner
    that ran failed, the coverage is below the floor or an exported function was not
    reached (one line names each). When Pester is skipped, the exit code is pytest's and
    neither the floor nor the export reach applies.

    Its output ends with one outlier report per runner, pytest then Pester: a heading
    line with the runner's total time, then every test that took longer than the budget
    the Test budgets table of tests/journeys/README.md states for it, slowest first, or
    `no outliers` (the decision is .github/orchestrator/TestReport.ps1); a skipped
    Pester's report says it did not run. The times are read from fields — pytest's from a temporary JUnit XML
    file it writes, Pester's from its result object. The reports are information only:
    they print whether the run passed or failed and never change the exit code.

.PARAMETER Full
    Run Pester whatever the change touches — the template's tests on demand.

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/test.ps1

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/test.ps1 -Full
#>
param([switch]$Full)

$ErrorActionPreference = 'Stop'

# The lowest line coverage of the orchestrator module the Pester run accepts, in whole percent.
$CoverageFloor = 83

$root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).ProviderPath

# The report decisions: ConvertFrom-TestBudgetTable, Get-TestBudget, Format-OutlierReport,
# Get-UnreachedExport, Format-SkippedTest.
. "$PSScriptRoot/TestReport.ps1"

# The template record and the Pester decision: $TemplateRecordPath, Read-TemplateRecord,
# Read-TemplateOwnedPaths, Get-OriginBaseRef, Get-PesterDecision.
. "$PSScriptRoot/TemplateRecord.ps1"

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
# version, the -Coverage text and why it ran, -PesterReason), a line when the coverage is
# below -Floor, a line for each exported function no test reached (-UnreachedExports), with
# the -SkippedLines of Pester's skipped tests directly after its line — and
# the Exit code: 1 when either runner failed, the coverage is below the floor or an export
# was not reached, else 0. A skipped Pester (-PesterRun $false) is one line with its reason, and
# the Exit is pytest's alone.
function Get-TestSummary {
    param([int]$PytestExit, [double]$PytestTime, [bool]$PesterPassed, [double]$PesterTime,
        [object]$PesterVersion, [object]$Coverage, [int]$Floor, [bool]$PesterRun = $true, [string]$PesterReason = '',
        [string[]]$UnreachedExports = @(), [string[]]$SkippedLines = @())
    $verdict = { param($ok) if ($ok) { 'passed' } else { 'FAILED' } }
    $pytestLine = 'pytest  {0}  {1:N1}s' -f (& $verdict ($PytestExit -eq 0)), $PytestTime
    if (-not $PesterRun) {
        return [pscustomobject]@{ Lines = @($pytestLine, "Pester  skipped  $PesterReason"); Exit = $(if ($PytestExit -ne 0) { 1 } else { 0 }) }
    }
    $pesterOk = $PesterPassed -and $Coverage.Covered -and $UnreachedExports.Count -eq 0
    $ran = if ($PesterReason) { "  ran: $PesterReason" } else { '' }
    $lines = @(
        $pytestLine
        ('Pester  {0}  {1:N1}s  Pester {2}  {3}{4}' -f (& $verdict $pesterOk), $PesterTime, $PesterVersion, $Coverage.Text, $ran)
        $SkippedLines
        if (-not $Coverage.Covered) {
            "        line coverage is below the floor of $Floor% (`$CoverageFloor in .github/orchestrator/test.ps1)"
        }
        foreach ($name in $UnreachedExports) {
            "        no journey or table reached the exported function $name (FunctionsToExport in .github/orchestrator/Orchestrator.psd1)"
        }
    )
    $exit = if ($PytestExit -ne 0 -or -not $pesterOk) { 1 } else { 0 }
    return [pscustomobject]@{ Lines = $lines; Exit = $exit }
}

# Runs git at the repository root with local data only; returns its output lines, and
# none when it fails.
function Invoke-LocalGit {
    param([Parameter(Mandatory)][string[]]$GitArgs, [string[]]$InputLines)
    $out = if ($PSBoundParameters.ContainsKey('InputLines')) { @($InputLines | & git -C $root @GitArgs 2>$null) } else { @(& git -C $root @GitArgs 2>$null) }
    $failed = $LASTEXITCODE -ne 0
    $global:LASTEXITCODE = 0
    if ($failed) { return @() }
    return @($out | ForEach-Object { "$_" } | Where-Object { $_ })
}

$guide = Join-Path $root 'tests/journeys/README.md'
$budgets = if (Test-Path -LiteralPath $guide) { @(ConvertFrom-TestBudgetTable -Lines (Get-Content -LiteralPath $guide)) } else { @() }
$pytestTests = @()
$pesterTests = @()

# ── Whether Pester runs ───────────────────────────────────────────────────────
# Every input from local git and the files at the root; the decision is Get-PesterDecision.
$recordFile = Join-Path $root $TemplateRecordPath
$record = Read-TemplateRecord -Text $(if (Test-Path -LiteralPath $recordFile -PathType Leaf) { Get-Content -LiteralPath $recordFile -Raw } else { '' })
$baseSha = $null
$touched = @()
$owned   = @()
$blobs   = [hashtable]::new([StringComparer]::Ordinal)
if (-not $Full -and $record) {
    $baseRef = Get-OriginBaseRef -SymrefLines @(Invoke-LocalGit @('symbolic-ref', '-q', 'refs/remotes/origin/HEAD'))
    if ($baseRef) { $baseSha = @(Invoke-LocalGit @('merge-base', 'HEAD', $baseRef)) | Select-Object -First 1 }
    if ($baseSha) {
        $touched = @(@(Invoke-LocalGit @('-c', 'core.quotePath=false', 'diff', '--name-only', '--no-renames', $baseSha)) +
            @(Invoke-LocalGit @('-c', 'core.quotePath=false', 'ls-files', '--others', '--exclude-standard')))
        $owned = @(Read-TemplateOwnedPaths -Text (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'update.ps1') -Raw) -Ref 'the working tree')
        $present = @($touched | Sort-Object -Unique -CaseSensitive | Where-Object {
            (Test-TemplateOwnedPath -Path $_ -Owned $owned) -and (Test-Path -LiteralPath (Join-Path $root $_) -PathType Leaf)
        })
        if ($present.Count -gt 0) {
            $ids = @(Invoke-LocalGit @('hash-object', '--stdin-paths') -InputLines $present)
            for ($i = 0; $i -lt [math]::Min($ids.Count, $present.Count); $i++) { $blobs[$present[$i]] = $ids[$i] }
        }
    }
}
$decision = Get-PesterDecision -Full:$Full -Record $record -BaseResolved ([bool]$baseSha) -Touched $touched -Owned $owned -TreeBlobs $blobs
Write-Host "Pester $(if ($decision.Run) { 'runs' } else { 'is skipped' }): $($decision.Reason)" -ForegroundColor Cyan

# ── Pester 5 ──────────────────────────────────────────────────────────────────
$journeys  = Join-Path $root 'tests/journeys'
$decisions = Join-Path $root 'tests/decisions'
$reports   = @(Join-Path $journeys 'StateMachine.Tests.ps1')
$pester = $null
if ($decision.Run) {
    $pester = Select-PesterModule -Available @(Get-Module -ListAvailable Pester)
    if (-not $pester) {
        Write-Host 'Pester 5 is not installed. Install it, then run this command again:' -ForegroundColor Red
        Write-Host '  Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser -Force'
        exit 1
    }
}
$pesterPassed = $false
$pesterTime   = 0
$coverage     = $null
$unreached    = @()
$skipped      = @()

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
    if ($decision.Run) {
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
        # Pester's profiler-based coverage, not a breakpoint on every command of the module:
        # the same lines counted, at a fraction of the cost per executed command. The setting
        # exists from Pester 5.4; an older 5.x, which this command still accepts, keeps the
        # breakpoint coverage: slower, but the same result.
        if ($config.CodeCoverage.PSObject.Properties['UseBreakpoints']) {
            $config.CodeCoverage.UseBreakpoints = $false
        }
        # The module only: Orchestrator.psm1 and its lib/, stages/ and engines/. The
        # runnables beside it (this file, orchestrator.ps1, setup.ps1, …) and the
        # Settings Library are not the module and are not counted.
        $module = Join-Path $root '.github/orchestrator'
        $config.CodeCoverage.Path        = @(@(Join-Path $module 'Orchestrator.psm1') +
            @('lib', 'stages', 'engines' | ForEach-Object { Get-ChildItem -LiteralPath (Join-Path $module $_) -Recurse -File -Include '*.ps1' } |
                ForEach-Object { $_.FullName }))
        $config.CodeCoverage.OutputPath  = $coverageFile
        $config.CodeCoverage.CoveragePercentTarget = 0   # gated below, on line coverage ($CoverageFloor)

        # A fresh record of what the tables and journeys do, read by the state-machine
        # report: the label transitions and the journeys started.
        $global:OrchestratorJourneyTransitions = $null
        $global:OrchestratorJourneyStarts = 0
        $clock.Restart()
        $result = Invoke-Pester -Configuration $config
        $pesterTime = $clock.Elapsed.TotalSeconds
        Remove-Item -LiteralPath $coverageFile -ErrorAction SilentlyContinue
        $pesterPassed = Test-PesterPassed -Result $result
        $skipped = @(Format-SkippedTest -Result $result)

        # Each executed test's time from the result object, budgeted by the folder of its file.
        $pesterTests = @(Get-PesterTestTimes -Result $result -Root $root -Budgets $budgets)

        # The coverage gate, on line coverage.
        $coverage = Get-LineCoverage -Result $result -Floor $CoverageFloor

        # The export-reach gate, on the commands the same coverage result lists as executed.
        $exports   = (Import-PowerShellDataFile -LiteralPath (Join-Path $module 'Orchestrator.psd1')).FunctionsToExport
        $unreached = @(Get-UnreachedExport -Exports $exports -Executed $result.CodeCoverage.CommandsExecuted)
    }
} finally {
    Pop-Location
}

# ── Summary ───────────────────────────────────────────────────────────────────
$summary = Get-TestSummary -PytestExit $pytestExit -PytestTime $pytestTime -PesterPassed $pesterPassed -PesterTime $pesterTime `
    -PesterVersion $(if ($pester) { $pester.Version }) -Coverage $coverage -Floor $CoverageFloor -PesterRun $decision.Run -PesterReason $decision.Reason `
    -UnreachedExports $unreached -SkippedLines $skipped
Write-Host ''
Write-Host 'Test summary'
foreach ($line in $summary.Lines) { Write-Output $line }
# The outlier reports: information only, printed on pass and on fail, last.
Write-Output ''
Format-OutlierReport -Runner 'pytest' -Seconds $pytestTime -Tests $pytestTests -BudgetsRead ($budgets.Count -gt 0) | Write-Output
Format-OutlierReport -Runner 'Pester' -Seconds $pesterTime -Tests $pesterTests -BudgetsRead ($budgets.Count -gt 0) -NotRun:(-not $decision.Run) | Write-Output
exit $summary.Exit
