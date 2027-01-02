#Requires -Version 7.0

<#
.SYNOPSIS
    The full test run: pytest, then Pester when the change needs it. One exit code.

.DESCRIPTION
    The one command that runs every test; CI, the implement stage and ship call it too. pytest
    always runs, with the coverage gate for src/. Pester runs over the orchestrator's decision
    tables and journeys when the change touches a template file (tests/README.md § When Pester
    runs), and needs Pester 5: without it the command stops and prints the line that installs it.
    What the Pester run checks besides its tests is in tests/journeys/README.md § The Pester run.

    It ends with one summary line per runner and a report of the slow tests, which is information
    only.

    Exit codes: 0 when everything that ran passed; 1 when a runner failed, the line coverage is
    below its floor, an exported function was not reached or Pester 5 is missing.

.PARAMETER Full
    Run Pester whatever the change touches.

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/test.ps1

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/test.ps1 -Full
#>
param([switch]$Full)

$ErrorActionPreference = 'Stop'

# The lowest line coverage of the orchestrator module, in whole percent.
$CoverageFloor = 83

$root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).ProviderPath

. "$PSScriptRoot/TestReport.ps1"

. "$PSScriptRoot/TemplateRecord.ps1"

function Get-PesterBlockTests {
    param([object]$Block, [string]$File)
    foreach ($test in @($Block.Tests | Where-Object { $_ -and $_.Executed })) {
        $path = @($test.Path | Select-Object -SkipLast 1) + @($test.ExpandedName)
        [pscustomobject]@{ File = $File; Name = "$File > $($path -join ' > ')"; Seconds = $test.Duration.TotalSeconds }
    }
    foreach ($child in @($Block.Blocks | Where-Object { $_ })) { Get-PesterBlockTests -Block $child -File $File }
}

# The reports run last: they read what every other file did.
function Get-PesterRunOrder {
    param([object[]]$Found = @(), [string[]]$Reports = @(), [string[]]$PresentReports = @())
    $tables = @($Found | Where-Object { $_ -and $_.FullName -notin $Reports } | Sort-Object Name | ForEach-Object { $_.FullName })
    return $tables + @($PresentReports)
}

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

# A run without measured coverage counts as 0%, below any floor.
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
    $pester = Get-Module -ListAvailable Pester | Where-Object { $_.Version -ge [version]'5.0' } | Sort-Object Version -Descending | Select-Object -First 1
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
        # Profiler-based coverage counts the same lines far faster than breakpoints; Pester has
        # the setting from 5.4.
        if ($config.CodeCoverage.PSObject.Properties['UseBreakpoints']) {
            $config.CodeCoverage.UseBreakpoints = $false
        }
        # The module only: the commands beside it are not counted.
        $module = Join-Path $root '.github/orchestrator'
        $config.CodeCoverage.Path        = @(@(Join-Path $module 'Orchestrator.psm1') +
            @('lib', 'stages', 'engines' | ForEach-Object { Get-ChildItem -LiteralPath (Join-Path $module $_) -Recurse -File -Include '*.ps1' } |
                ForEach-Object { $_.FullName }))
        $config.CodeCoverage.OutputPath  = $coverageFile
        $config.CodeCoverage.CoveragePercentTarget = 0   # gated below, on line coverage ($CoverageFloor)

        # Read by the state-machine report.
        $global:OrchestratorJourneyTransitions = $null
        $global:OrchestratorJourneyStarts = 0
        $clock.Restart()
        $result = Invoke-Pester -Configuration $config
        $pesterTime = $clock.Elapsed.TotalSeconds
        Remove-Item -LiteralPath $coverageFile -ErrorAction SilentlyContinue
        $pesterPassed = [bool]($result -and $result.Result -eq 'Passed' -and $result.FailedCount -eq 0)
        $skipped = @(Format-SkippedTest -Result $result)

        $pesterTests = @(Get-PesterTestTimes -Result $result -Root $root -Budgets $budgets)

        $coverage = Get-LineCoverage -Result $result -Floor $CoverageFloor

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
Write-Output ''
Format-OutlierReport -Runner 'pytest' -Seconds $pytestTime -Tests $pytestTests -BudgetsRead ($budgets.Count -gt 0) | Write-Output
Format-OutlierReport -Runner 'Pester' -Seconds $pesterTime -Tests $pesterTests -BudgetsRead ($budgets.Count -gt 0) -NotRun:(-not $decision.Run) | Write-Output
exit $summary.Exit
