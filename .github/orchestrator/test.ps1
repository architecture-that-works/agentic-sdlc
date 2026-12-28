#Requires -Version 7.0
<#
.SYNOPSIS
    The full test run: pytest with the coverage gate for src/, then — on a template change,
    in the template, or on request — the orchestrator's decision tables and journeys in
    Pester, in processes side by side. One exit code.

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
      4. When Pester runs: every decision table (tests/decisions/) and every journey
         (tests/journeys/), split over up to $PesterParts PowerShell processes that run
         side by side (this file with -Part), the journeys one by one and the tables by
         file; each prints its output as one block when it ends. The run fails when a
         test ran in none of them. Then the two reports, in this process, on what all the parts
         recorded, so they read what every one of them did: the state-machine report
         (tests/journeys/StateMachine.Tests.ps1) checks the label transitions, the
         export-reach report (tests/journeys/ExportReach.Tests.ps1) that every
         exported function was reached. Line coverage is the parts' together, over the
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
    line, so a difference between a machine and the runner shows in the output. Its last
    lines, which the implement stage posts on the issue, are one summary line per runner — passed or failed, and how long it took; for
    Pester also the measured line coverage, the floor and why it ran (`ran: <reason>`),
    or `Pester  skipped  <reason>` when it did not — and exits non-zero when a runner
    that ran failed or the coverage is below the floor. When Pester is skipped, the
    exit code is pytest's and no floor applies.

    Before the summary it prints one outlier report per runner, pytest then Pester: a heading
    line with the runner's total time, then every test that took longer than the budget
    the Test budgets table of tests/journeys/README.md states for it, slowest first, or
    `no outliers` (the decision is .github/orchestrator/TestReport.ps1); a skipped
    Pester's report says it did not run. The times are read from fields — pytest's from a temporary JUnit XML
    file it writes, Pester's from its result object. The reports are information only:
    they print whether the run passed or failed and never change the exit code.

.PARAMETER Full
    Run Pester whatever the change touches — the template's tests on demand.

.PARAMETER Part
    Used by this command itself: run only the test blocks listed in this file, one
    '<file>:<line>' a line, and write what they did to <Part>.xml.

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/test.ps1

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/test.ps1 -Full
#>
param([switch]$Full, [string]$Part = '')

$ErrorActionPreference = 'Stop'

# The lowest line coverage of the orchestrator module the Pester run accepts, in whole percent.
$CoverageFloor = 83

# The most processes the tables and journeys run in side by side: one per core, up to the
# four of the hosted runner.
$PesterParts = [math]::Min(4, [System.Environment]::ProcessorCount)

$root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).ProviderPath

# The budget decision of the outlier reports: ConvertFrom-TestBudgetTable, Get-TestBudget,
# Format-OutlierReport.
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

# The blocks of one test file with the name -Block (Describe, It), as '<file>:<line>'.
function Get-PesterBlockLines {
    param([Parameter(Mandatory)][string]$File, [Parameter(Mandatory)][string]$Block)
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($File, [ref]$null, [ref]$null)
    $isBlock = { param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq $Block }
    return @($ast.FindAll($isBlock, $true) | ForEach-Object { "${File}:$($_.Extent.StartLineNumber)" })
}

# Pure: the blocks each of at most -Count parts runs, as { Tests }: the -Groups, { Tests } too,
# dealt to the parts in turn. The blocks of one group stay together.
function Split-PesterTests {
    param([object[]]$Groups = @(), [int]$Count = 1)
    $parts = @(for ($i = 0; $i -lt $Count; $i++) { [pscustomobject]@{ Tests = @() } })
    for ($i = 0; $i -lt $Groups.Count; $i++) { $parts[$i % $Count].Tests += @($Groups[$i].Tests) }
    return @($parts | Where-Object { $_.Tests.Count -gt 0 })
}

# Pure: the files of -Expected with a test that no part ran, from every part's
# { Path; Found; Ran } (-Files). A file no part loaded is one of them.
function Get-UnrunFiles {
    param([string[]]$Expected = @(), [object[]]$Files = @())
    return @($Expected | Where-Object {
        $path = $_
        $loads = @($Files | Where-Object { $_.Path -eq $path })
        $loads.Count -eq 0 -or ($loads | Measure-Object Ran -Sum).Sum -lt ($loads | Measure-Object Found -Maximum).Maximum
    })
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

# Pure: the line coverage of the parts together — of the lines holding a command
# (-Lines), those where one ran in any part (-Hit) — as Percent (0 when none was measured:
# below any floor), the summary Text with the floor, and Covered: whether Percent reaches
# -Floor. A line is '<file>|<number>'.
function Get-LineCoverage {
    param([string[]]$Hit = @(), [string[]]$Lines = @(), [int]$Floor)
    $percent  = 0
    $coverage = 'no coverage measured'
    $ran = @($Hit | Sort-Object -Unique)
    $all = @($Lines | Sort-Object -Unique)
    if ($all.Count -gt 0) {
        $percent  = 100 * $ran.Count / $all.Count
        $coverage = 'line coverage {0:N1}% of .github/orchestrator/ ({1} of {2} lines)' -f $percent, $ran.Count, $all.Count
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
# below -Floor — and the Exit code: 1 when either runner failed or the coverage is below
# the floor, else 0. A skipped Pester (-PesterRun $false) is one line with its reason, and
# the Exit is pytest's alone.
function Get-TestSummary {
    param([int]$PytestExit, [double]$PytestTime, [bool]$PesterPassed, [double]$PesterTime,
        [object]$PesterVersion, [object]$Coverage, [int]$Floor, [bool]$PesterRun = $true, [string]$PesterReason = '')
    $verdict = { param($ok) if ($ok) { 'passed' } else { 'FAILED' } }
    $pytestLine = 'pytest  {0}  {1:N1}s' -f (& $verdict ($PytestExit -eq 0)), $PytestTime
    if (-not $PesterRun) {
        return [pscustomobject]@{ Lines = @($pytestLine, "Pester  skipped  $PesterReason"); Exit = $(if ($PytestExit -ne 0) { 1 } else { 0 }) }
    }
    $ran = if ($PesterReason) { "  ran: $PesterReason" } else { '' }
    $lines = @(
        $pytestLine
        ('Pester  {0}  {1:N1}s  Pester {2}  {3}{4}' -f (& $verdict ($PesterPassed -and $Coverage.Covered)), $PesterTime, $PesterVersion, $Coverage.Text, $ran)
        if (-not $Coverage.Covered) {
            "        line coverage is below the floor of $Floor% (`$CoverageFloor in .github/orchestrator/test.ps1)"
        }
    )
    $exit = if ($PytestExit -ne 0 -or -not $PesterPassed -or -not $Coverage.Covered) { 1 } else { 0 }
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

# Runs -Files in one Pester run in this process — of them only the blocks at -Tests
# ('<file>:<line>'), when given — and returns Pester's result object; -Coverage measures the
# module's lines.
function Invoke-PesterFiles {
    param([Parameter(Mandatory)][string[]]$Files, [string[]]$Tests = @(), [switch]$Coverage)
    $coverageFile = Join-Path ([System.IO.Path]::GetTempPath()) "pester-coverage-$PID.xml"
    $config = New-PesterConfiguration
    $config.Run.Container    = @($Files | ForEach-Object { New-PesterContainer -Path $_ })
    $config.Run.PassThru     = $true
    $config.Output.Verbosity = 'Normal'
    if ($Tests.Count -gt 0) { $config.Filter.Line = $Tests }
    if ($Coverage) {
        $config.CodeCoverage.Enabled = $true
        # Pester's profiler-based coverage, not a breakpoint on every command of the module:
        # the same lines counted, at a fraction of the cost per executed command. The setting
        # exists from Pester 5.4; an older 5.x, which this command still accepts, keeps the
        # breakpoint coverage: slower, but the same result.
        if ($config.CodeCoverage.PSObject.Properties['UseBreakpoints']) {
            $config.CodeCoverage.UseBreakpoints = $false
        }
        # Pester always writes a coverage report file, which nothing here reads: in the format
        # that is quickest to write, where this Pester has it (seconds saved in every part).
        if ($config.CodeCoverage.OutputFormat.Description -match 'Cobertura') { $config.CodeCoverage.OutputFormat = 'Cobertura' }
        # The module only: Orchestrator.psm1 and its lib/, stages/ and engines/. The
        # runnables beside it (this file, orchestrator.ps1, setup.ps1, …) and the
        # Settings Library are not the module and are not counted.
        $module = Join-Path $root '.github/orchestrator'
        $config.CodeCoverage.Path       = @(@(Join-Path $module 'Orchestrator.psm1') +
            @('lib', 'stages', 'engines' | ForEach-Object { Get-ChildItem -LiteralPath (Join-Path $module $_) -Recurse -File -Include '*.ps1' } |
                ForEach-Object { $_.FullName }))
        $config.CodeCoverage.OutputPath = $coverageFile
        $config.CodeCoverage.CoveragePercentTarget = 0   # gated below, on line coverage ($CoverageFloor)
    }
    try { return Invoke-Pester -Configuration $config }
    finally { Remove-Item -LiteralPath $coverageFile -ErrorAction SilentlyContinue }
}

$guide = Join-Path $root 'tests/journeys/README.md'
$budgets = if (Test-Path -LiteralPath $guide) { @(ConvertFrom-TestBudgetTable -Lines (Get-Content -LiteralPath $guide)) } else { @() }
$pytestTests = @()
$pesterTests = @()

# ── One part of the Pester run (-Part) ────────────────────────────────────────
# What the part did goes to the file beside its list, for the process that started it:
# the verdict, the tests' times, the lines covered, and the journeys' records the reports read.
if ($Part) {
    Import-Module (Select-PesterModule -Available @(Get-Module -ListAvailable Pester)).Path -Force
    Set-Location -LiteralPath $root
    $tests  = @(Get-Content -LiteralPath $Part)
    $result = Invoke-PesterFiles -Files @($tests -replace ':\d+$' | Select-Object -Unique) -Tests $tests -Coverage
    $key = { "$($_.File)|$($_.Line)" }
    $hit = @($result.CodeCoverage.CommandsExecuted | Where-Object { $_ } | ForEach-Object $key | Sort-Object -Unique)
    [pscustomobject]@{
        Passed      = Test-PesterPassed -Result $result
        Files       = @($result.Containers | ForEach-Object { [pscustomobject]@{ Path = "$($_.Item)"; Found = $_.TotalCount; Ran = $_.TotalCount - $_.NotRunCount } })
        Tests       = @(Get-PesterTestTimes -Result $result -Root $root -Budgets $budgets)
        Hit         = $hit
        Lines       = @($hit + @($result.CodeCoverage.CommandsMissed | Where-Object { $_ } | ForEach-Object $key) | Sort-Object -Unique)
        Transitions = @($global:OrchestratorJourneyTransitions | Where-Object { $_ })
        Exports     = @(if ($global:OrchestratorExportReach) { $global:OrchestratorExportReach.Keys })
        Starts      = [int]$global:OrchestratorJourneyStarts
    } | Export-Clixml -LiteralPath "$Part.xml" -Depth 4
    exit 0
}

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
$reports   = @('StateMachine.Tests.ps1', 'ExportReach.Tests.ps1' | ForEach-Object { Join-Path $journeys $_ })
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
        $files = @($found | Where-Object { $_.FullName -notin $reports })
        $folder = Join-Path ([System.IO.Path]::GetTempPath()) "pester-parts-$([guid]::NewGuid().ToString('N'))"
        $null = New-Item -ItemType Directory -Path $folder
        # The parts share the cores with the .NET runtime's own background work: without the
        # JIT's profiling, which a run this short never earns back, they use a third less CPU.
        $savedPgo = $env:DOTNET_TieredPGO
        $clock.Restart()
        try {
            $env:DOTNET_TieredPGO = '0'
            # Every journey (an It, the slow ones) is a group of its own and every other file is
            # one, so each part gets its share of every journey file and none waits on the longest.
            $groups = @(foreach ($file in @($files | Sort-Object Name)) {
                if ($file.DirectoryName -eq $journeys) {
                    Get-PesterBlockLines -File $file.FullName -Block 'It' | ForEach-Object { [pscustomobject]@{ Tests = @($_) } }
                } else {
                    [pscustomobject]@{ Tests = @(Get-PesterBlockLines -File $file.FullName -Block 'Describe') }
                }
            })
            $lists = @(foreach ($p in @(Split-PesterTests -Groups $groups -Count $PesterParts)) {
                $list = Join-Path $folder "part-$(1 + @(Get-ChildItem -LiteralPath $folder).Count).txt"
                Set-Content -LiteralPath $list -Value $p.Tests
                $list
            })
            Write-Host "$($files.Count) test files in $($lists.Count) processes side by side"
            $self = $PSCommandPath
            # No standard input, so no test waits on it; a part's output is printed whole.
            $lists | ForEach-Object -ThrottleLimit $PesterParts -Parallel {
                $lines = @($null | & pwsh -NoProfile -File $using:self -Part $_ 2>&1 | ForEach-Object { "$_" })
                [pscustomobject]@{ Name = Split-Path $_ -LeafBase; Lines = $lines }
            } | ForEach-Object {
                Write-Host "━━━ Pester $($_.Name) of $($lists.Count)" -ForegroundColor Cyan
                $_.Lines | ForEach-Object { Write-Host $_ }
            }
            # A part that ended before it wrote its file counts as failed.
            $parts = @($lists | Where-Object { Test-Path -LiteralPath "$_.xml" } | ForEach-Object { Import-Clixml -LiteralPath "$_.xml" })
            foreach ($list in @($lists | Where-Object { -not (Test-Path -LiteralPath "$_.xml") })) {
                Write-Host "Pester $(Split-Path $list -LeafBase) ended without a result; its output is above." -ForegroundColor Red
            }
        } finally {
            $env:DOTNET_TieredPGO = $savedPgo
            Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
        }

        $unrun = @(Get-UnrunFiles -Expected @($files.FullName) -Files @($parts | ForEach-Object { $_.Files }))
        foreach ($file in $unrun) { Write-Host "Tests of $file ran in no part of the Pester run." -ForegroundColor Red }

        # The reports read what the parts recorded: the label transitions, the exported
        # functions reached, the journeys started.
        $global:OrchestratorJourneyTransitions = [System.Collections.Generic.List[object]]::new()
        $global:OrchestratorExportReach = @{}
        $global:OrchestratorJourneyStarts = 0
        foreach ($p in $parts) {
            foreach ($t in @($p.Transitions)) { $global:OrchestratorJourneyTransitions.Add($t) }
            foreach ($name in @($p.Exports)) { $global:OrchestratorExportReach[$name] = $true }
            $global:OrchestratorJourneyStarts += $p.Starts
        }
        $present = @($reports | Where-Object { Test-Path -LiteralPath $_ })
        $result  = if ($present.Count -gt 0) { Invoke-PesterFiles -Files $present }
        $pesterTime = $clock.Elapsed.TotalSeconds
        $pesterPassed = $parts.Count -gt 0 -and $parts.Count -eq $lists.Count -and $unrun.Count -eq 0 -and @($parts | Where-Object { -not $_.Passed }).Count -eq 0 -and
            ($present.Count -eq 0 -or (Test-PesterPassed -Result $result))

        # Each executed test's time from the result objects, budgeted by the folder of its file.
        $pesterTests = @(@($parts | ForEach-Object { $_.Tests }) + @(Get-PesterTestTimes -Result $result -Root $root -Budgets $budgets))

        # The coverage gate, on line coverage.
        $coverage = Get-LineCoverage -Hit @($parts | ForEach-Object { $_.Hit }) -Lines @($parts | ForEach-Object { $_.Lines }) -Floor $CoverageFloor
    }
} finally {
    Pop-Location
}

# ── Summary ───────────────────────────────────────────────────────────────────
$summary = Get-TestSummary -PytestExit $pytestExit -PytestTime $pytestTime -PesterPassed $pesterPassed -PesterTime $pesterTime `
    -PesterVersion $(if ($pester) { $pester.Version }) -Coverage $coverage -Floor $CoverageFloor -PesterRun $decision.Run -PesterReason $decision.Reason
# The outlier reports: information only, printed on pass and on fail.
Write-Output ''
Format-OutlierReport -Runner 'pytest' -Seconds $pytestTime -Tests $pytestTests -BudgetsRead ($budgets.Count -gt 0) | Write-Output
Format-OutlierReport -Runner 'Pester' -Seconds $pesterTime -Tests $pesterTests -BudgetsRead ($budgets.Count -gt 0) -NotRun:(-not $decision.Run) | Write-Output
# The summary is last: the implement stage posts the end of this output on the issue.
Write-Host ''
Write-Host 'Test summary'
foreach ($line in $summary.Lines) { Write-Output $line }
exit $summary.Exit
