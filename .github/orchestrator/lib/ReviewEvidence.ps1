#Requires -Version 7.0
<#
    ReviewEvidence.ps1 — what the review is given beside the patch, gathered by the
    orchestrator before the review's model runs, so the model never has to run a test.

    Two facts about a pull request:
      - the weakened tests: every test it removes and every silenced check it adds, each
        with an id (W1, W2, …) the review must account for (Read-WeakenedTests);
      - the tests that prove nothing new: the application tests (tests/app/) it adds or
        edits that also pass on the default branch's src/ (Read-OldCodePasses).

    Loaded after Config.ps1, Util.ps1 and GitHub.ps1; stages/Review.ps1 calls the two
    reads and decides from what they return.

    Every function is a pure decision or an edge (.agents/skills/implement/REFERENCE.md
    § Coding Principles 4). A decision's comment starts with "Decision:"; it reaches no gh,
    git, file, process or environment. Edges run git and the tests.
#>

$ErrorActionPreference = 'Stop'

# ── The patch ─────────────────────────────────────────────────────────────────

# Decision: a unified patch as its files — { OldPath; NewPath; Lines }, a path '' where the
# file does not exist on that side. Each line is { Kind; Text; Old; New }: Kind '+', '-' or
# ' '; Old and New the line's number on each side (for a removed line, New is the number of
# the line that follows it). Hunk lengths are counted, so a removed line that reads
# `-- a/x` is never taken for a file header.
function ConvertFrom-Patch {
    param([string]$Patch = '')
    $files = [System.Collections.Generic.List[object]]::new()
    $file = $null; $old = 0; $new = 0; $oldLeft = 0; $newLeft = 0
    $path = { param($raw)
        $p = "$raw".TrimEnd("`t").Trim('"')
        if ($p -eq '/dev/null') { '' } else { $p -replace '^[ab]/', '' }
    }
    foreach ($line in ("$Patch" -split "`n")) {
        if ($oldLeft -gt 0 -or $newLeft -gt 0) {
            $kind = if ($line.Length) { $line.Substring(0, 1) } else { ' ' }
            if ($kind -eq '\') { continue }
            $text = if ($line.Length) { $line.Substring(1).TrimEnd("`r") } else { '' }
            $file.Lines.Add([pscustomobject]@{ Kind = $kind; Text = $text; Old = $old; New = $new })
            if ($kind -ne '+') { $old++; $oldLeft-- }
            if ($kind -ne '-') { $new++; $newLeft-- }
        } elseif ($line -match '^diff --git ') {
            $file = [pscustomobject]@{ OldPath = ''; NewPath = ''; Lines = [System.Collections.Generic.List[object]]::new() }
            $files.Add($file)
        } elseif ($file -and $line -match '^--- (.+?)\r?$') {
            $file.OldPath = & $path $Matches[1]
        } elseif ($file -and $line -match '^\+\+\+ (.+?)\r?$') {
            $file.NewPath = & $path $Matches[1]
        } elseif ($file -and $line -match '^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@') {
            $m = $Matches
            $old = [int]$m[1]; $oldLeft = if ($null -ne $m[2]) { [int]$m[2] } else { 1 }
            $new = [int]$m[3]; $newLeft = if ($null -ne $m[4]) { [int]$m[4] } else { 1 }
        }
    }
    return $files.ToArray()
}

# ── Weakened tests ────────────────────────────────────────────────────────────

# What silences a check, written once: the name the item carries, the files it applies to
# and the pattern of the marker on a line.
$SilencedCheckMarkers = @(
    @{ Name = 'noqa';            Path = '\.pyi?$';           Pattern = '(?i)#\s*(?:(?:ruff|flake8):\s*)?noqa\b' }
    @{ Name = 'type: ignore';    Path = '\.pyi?$';           Pattern = '#\s*type:\s*ignore\b' }
    @{ Name = 'pyright: ignore'; Path = '\.pyi?$';           Pattern = '#\s*pyright:\s*ignore\b' }
    @{ Name = 'skip';            Path = '\.pyi?$';           Pattern = '\bmark\.skip(?:if)?\b|\bpytest\.(?:skip|importorskip)\b|\bunittest\.skip(?:If|Unless)?\b|\bskipTest\s*\(|^\s*@skip(?:If|Unless)?\b' }
    @{ Name = 'skip';            Path = '(?i)\.Tests\.ps1$'; Pattern = '(?i)^\s*(?:(?:It|Describe|Context)\b.*\s|\)\s*)-Skip(?=:(?!\s*\$false)|\s*\{|\s+-|\s*`?\s*$)|\bSet-ItResult\b.*\s-Skipped\b' }
)

# Where tests are written and how one is named, by language: Path the test files, Spec the
# same files for `git grep`, Grep the lines to look at there, Pattern the test's name.
$TestDeclarations = @(
    @{ Path = '(?:^|/)tests/.*\.py$|(?:^|/)(?:test_[^/]*|[^/]*_test)\.py$'; Spec = '*.py'; Grep = '^[[:space:]]*(async[[:space:]]+)?def[[:space:]]+test'
       Pattern = '^\s*(?:async\s+)?def\s+(?<name>test\w*)\s*[\(\[]' }
    @{ Path = '(?i)\.Tests\.ps1$'; Spec = '*.Tests.ps1'; Grep = '^[[:space:]]*It[[:space:]]'
       Pattern = '^\s*It\s+(?:-Name\s+)?(?:''(?<name>(?:[^'']|'''')*)''|"(?<name>(?:[^"`]|`.|"")*)")' }
)

# Decision: the name of the test that -Line of file -Path declares; '' when it declares none.
function Get-DeclaredTest {
    param([string]$Path, [string]$Line)
    foreach ($t in $TestDeclarations) {
        if ($Path -match $t.Path -and $Line -match $t.Pattern) { return $Matches['name'] }
    }
    return ''
}

# Decision: what a patch weakens — one { Id; Kind; File; Line; Text } per test it removes
# whose name is not among -RemainingTests, the names that still exist on the branch, and
# per silenced check it adds ($SilencedCheckMarkers). Kind is 'removed test' (Text its name,
# Line its old line) or 'silenced check: <marker>' (Text the line, Line its new line). A
# marker line the patch only moves is not listed: each removed line with the same text
# stands for one added line. Ids are W1, W2, … in the patch's order.
function Get-WeakenedTests {
    param([string]$Patch = '', [string[]]$RemainingTests = @())
    $files = @(ConvertFrom-Patch -Patch $Patch)
    $moved = @{}
    foreach ($line in @($files | ForEach-Object { $_.Lines } | Where-Object { $_.Kind -eq '-' })) {
        $moved[$line.Text.Trim()] = 1 + [int]$moved[$line.Text.Trim()]
    }
    $remaining = [System.Collections.Generic.HashSet[string]]::new([string[]]@($RemainingTests | Where-Object { $_ }))
    $items = [System.Collections.Generic.List[object]]::new()
    $add = { param($kind, $file, $number, $text)
        $items.Add([pscustomobject]@{ Id = "W$($items.Count + 1)"; Kind = $kind; File = $file; Line = $number; Text = $text })
    }
    foreach ($file in $files) {
        foreach ($line in $file.Lines) {
            if ($line.Kind -eq '-') {
                $name = Get-DeclaredTest -Path $file.OldPath -Line $line.Text
                if ($name -and -not $remaining.Contains($name)) { & $add 'removed test' $file.OldPath $line.Old $name }
            } elseif ($line.Kind -eq '+') {
                $found = @($SilencedCheckMarkers | Where-Object { $file.NewPath -match $_.Path -and $line.Text -match $_.Pattern })
                if ($found.Count -eq 0) { continue }
                $text = $line.Text.Trim()
                if ([int]$moved[$text] -gt 0) { $moved[$text]--; continue }
                foreach ($marker in $found) { & $add "silenced check: $($marker.Name)" $file.NewPath $line.New $text }
            }
        }
    }
    return $items.ToArray()
}

# Makes commit -Sha readable in this clone, fetching it from origin when it is not there.
function Confirm-ReviewCommit {
    param([Parameter(Mandatory)][string]$Sha)
    $root = Get-WorkTreeRoot
    git -C $root cat-file -e "$Sha^{commit}" 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) { return }
    $out = git -C $root fetch --quiet origin $Sha 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { Stop-Stage -Outcome failed -Message "The review could not fetch the reviewed commit ${Sha}: $($out.Trim())" }
}

# The names of every pytest test and Pester `It` in the test files of commit -Sha.
function Read-TestNames {
    param([Parameter(Mandatory)][string]$Sha)
    $root = Get-WorkTreeRoot
    foreach ($t in $TestDeclarations) {
        $out  = @(git -C $root -c core.quotePath=false grep -I --null -E -e $t.Grep $Sha -- $t.Spec 2>&1)
        $exit = $LASTEXITCODE
        $global:LASTEXITCODE = 0
        if ($exit -gt 1) { Stop-Stage -Outcome failed -Message "The review could not list the tests of commit ${Sha}: $($out -join ' ')" }
        foreach ($hit in $out) {
            $parts = "$hit" -split "`0", 2
            if ($parts.Count -eq 2) { Get-DeclaredTest -Path $parts[0].Substring($Sha.Length + 1) -Line $parts[1].TrimEnd("`r") }
        }
    }
}

# What the reviewed commit -Sha weakens (Get-WeakenedTests).
function Read-WeakenedTests {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Patch, [Parameter(Mandatory)][string]$Sha)
    return @(Get-WeakenedTests -Patch $Patch -RemainingTests @(Read-TestNames -Sha $Sha | Where-Object { $_ }))
}

# ── The changed tests on the old code ─────────────────────────────────────────

# Decision: the test functions of a pytest file's -Text, each { Name; Class; Start; End }:
# Start is its first decorator line, End its last line that is not blank, Class the classes
# around it joined with '::' ('' for none). Text inside a triple-quoted string is not code.
function Get-TestFunctionSpans {
    param([string]$Text = '')
    $spans   = [System.Collections.Generic.List[object]]::new()
    $classes = [System.Collections.Generic.List[object]]::new()
    $current = $null; $decorator = 0; $decoratorIndent = 0; $quote = ''; $number = 0
    foreach ($raw in ("$Text" -split "`n")) {
        $number++
        $line = $raw.TrimEnd()
        if (-not $line.Trim()) { continue }
        $inString = [bool]$quote
        foreach ($m in [regex]::Matches($line, '"""|''''''')) {
            if (-not $quote) { $quote = $m.Value } elseif ($quote -eq $m.Value) { $quote = '' }
        }
        $indent = $line.Length - $line.TrimStart().Length
        # A closing bracket or a comment ends no block, whatever its indent.
        if (-not $inString -and $line.TrimStart() -notmatch '^[\)\]\}#]') {
            if ($current -and $indent -le $current.Indent) { $current = $null }
            while ($classes.Count -gt 0 -and $indent -le $classes[$classes.Count - 1].Indent) { $classes.RemoveAt($classes.Count - 1) }
            if (-not $current) {
                if ($line -match '^\s*@') {
                    if (-not $decorator) { $decorator = $number; $decoratorIndent = $indent }
                } elseif ($line -match '^\s*(?:async\s+)?def\s+(\w+)') {
                    $current = [pscustomobject]@{
                        Name = $Matches[1]; Class = (@($classes | ForEach-Object { $_.Name }) -join '::')
                        Start = $(if ($decorator) { $decorator } else { $number }); End = $number; Indent = $indent
                    }
                    $decorator = 0
                    if ($current.Name -like 'test*') { $spans.Add($current) }
                } elseif ($line -match '^\s*class\s+(\w+)') {
                    $classes.Add([pscustomobject]@{ Name = $Matches[1]; Indent = $indent }); $decorator = 0
                } elseif ($decorator -and $indent -le $decoratorIndent) { $decorator = 0 }
            }
        }
        if ($current) { $current.End = $number }
    }
    return $spans.ToArray()
}

# Decision: the application tests a patch adds or edits, each { File; Class; Name }: the
# functions of a pytest file under tests/app/ that hold an added line, or from inside which a
# line was removed. -Texts holds each changed file's text on the branch, by path.
function Get-ChangedAppTests {
    param([string]$Patch = '', [Parameter(Mandatory)][hashtable]$Texts)
    foreach ($file in @(ConvertFrom-Patch -Patch $Patch | Where-Object { $_.NewPath -and $Texts.ContainsKey($_.NewPath) })) {
        $added   = @($file.Lines | Where-Object { $_.Kind -eq '+' -and $_.Text.Trim() } | ForEach-Object { $_.New })
        # A removed line lies between New - 1 and New; a removed test is not an edit of its neighbour.
        $removed = @($file.Lines | Where-Object { $_.Kind -eq '-' -and $_.Text.Trim() } | Group-Object New |
            Where-Object { -not ($_.Group.Text -match '^\s*(?:async\s+)?def\s+test') } | ForEach-Object { [int]$_.Name })
        foreach ($span in @(Get-TestFunctionSpans -Text $Texts[$file.NewPath])) {
            $edited = @($added | Where-Object { $_ -ge $span.Start -and $_ -le $span.End }).Count -gt 0 -or
                      @($removed | Where-Object { $_ -gt $span.Start -and $_ -le $span.End + 1 }).Count -gt 0
            if ($edited) { [pscustomobject]@{ File = $file.NewPath; Class = $span.Class; Name = $span.Name } }
        }
    }
}

# Decision: the pytest files under tests/app/ a patch leaves changed on the branch.
function Get-ChangedAppTestFiles {
    param([string]$Patch = '')
    return @(ConvertFrom-Patch -Patch $Patch | Where-Object { $_.NewPath -match '^tests/app/(?:.*/)?(?:test_[^/]*|[^/]*_test)\.py$' } |
        ForEach-Object { $_.NewPath } | Select-Object -Unique)
}

# Decision: which of the changed tests -Tests (Get-ChangedAppTests) pass on the old code, by
# the run's JUnit report: named `<file>::<class>::<test>` when the report holds the test and
# every case of it passed. A failure, an error or a skip in one case is no pass.
function Get-OldCodePasses {
    param([Parameter(Mandatory)][string]$Report, [object[]]$Tests = @())
    # A reader with its default settings refuses a DTD: the report comes from agent-written code.
    $xml = [System.Xml.XmlDocument]::new()
    $xml.Load([System.Xml.XmlReader]::Create([System.IO.StringReader]::new($Report)))
    $cases = @{}
    foreach ($case in $xml.SelectNodes('//testcase')) {
        $key = "$($case.GetAttribute('classname'))::$($case.GetAttribute('name') -replace '(?s)\[.*$', '')"
        $passed = $null -eq $case.SelectSingleNode('failure|error|skipped')
        $cases[$key] = $passed -and ($cases[$key] -ne $false)
    }
    foreach ($test in $Tests) {
        $module = ($test.File -replace '\.py$', '') -replace '/', '.'
        $class  = if ($test.Class) { "$module.$($test.Class -replace '::', '.')" } else { $module }
        if ($cases["${class}::$($test.Name)"]) { (@($test.File, $test.Class, $test.Name) | Where-Object { $_ }) -join '::' }
    }
}

# Decision: what a run of the comparison (Invoke-OldCodeTests) means — { Name; Message }.
# Name is 'read' (its report says which tests pass), 'none' (none does) or 'failed' (it says
# nothing, and Message why). pytest's exit code 5 is no test collected, and 4, once the
# probe passed, a conftest.py that cannot be loaded on the old code.
function Get-OldCodeRunVerdict {
    param([Parameter(Mandatory)]$Run)
    $answer = { param($name, $message = '') [pscustomobject]@{ Name = $name; Message = $message } }
    if ($Run.Failure) { return & $answer 'failed' $Run.Failure }
    if ($Run.ExitCode -in 0, 1 -and $Run.Report) { return & $answer 'read' }
    if ($Run.ExitCode -in 4, 5) { return & $answer 'none' }
    return & $answer 'failed' "pytest ended with exit code $($Run.ExitCode) and no result:`n$($Run.Output)"
}

# Starts -Command in -Folder with the variables -Environment and waits at most -TimeoutSec:
# { ExitCode; TimedOut; Output }. At the limit its whole process tree is stopped.
function Invoke-TimedProcess {
    param([Parameter(Mandatory)][string[]]$Command, [Parameter(Mandatory)][string]$Folder,
          [hashtable]$Environment = @{}, [Parameter(Mandatory)][int]$TimeoutSec)
    $start = [System.Diagnostics.ProcessStartInfo]::new($Command[0])
    foreach ($argument in @($Command | Select-Object -Skip 1)) { $start.ArgumentList.Add($argument) }
    $start.WorkingDirectory = $Folder
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError  = $true
    foreach ($name in $Environment.Keys) { $start.Environment[$name] = $Environment[$name] }
    $process = [System.Diagnostics.Process]::Start($start)
    try {
        $streams = @($process.StandardOutput.ReadToEndAsync(), $process.StandardError.ReadToEndAsync())
        $ended   = $process.WaitForExit($TimeoutSec * 1000)
        if (-not $ended) { $process.Kill($true); $process.WaitForExit() }
        # A process the tests left behind may hold the streams open: do not wait on it.
        $null = [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]$streams, 5000)
        $text = (@($streams | Where-Object { $_.IsCompletedSuccessfully } | ForEach-Object { $_.Result }) -join "`n").Trim()
        return [pscustomobject]@{ ExitCode = $(if ($ended) { $process.ExitCode } else { -1 }); TimedOut = -not $ended; Output = $text }
    } finally {
        $process.Dispose()
    }
}

# Runs the test files -Files, as they stand on commit -Sha, on the default branch's source:
# { ExitCode; Report; Output; Failure }, Failure '' unless the run could not be made. It
# works in a temporary worktree outside the checkout, which it always removes; the
# checkout's own files are not touched. The tests are code an agent wrote, so they run
# without the withheld secrets.
# The checkout's environment is used as it is (UV_PROJECT, --no-sync), and it holds the
# branch's src as an editable install. src has no __init__.py, so Python would merge both
# folders into one package and a module only the branch has would still be found: an empty
# __init__.py makes the worktree's src the only one, and the probe proves it before the run.
function Invoke-OldCodeTests {
    param([Parameter(Mandatory)][string]$Sha, [Parameter(Mandatory)][string[]]$Files)
    $root   = Get-WorkTreeRoot
    $work   = Join-Path ([System.IO.Path]::GetTempPath()) "old-code-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
    $report = "$work.xml"
    $end    = { param($failure, $run = $null)
        [pscustomobject]@{ ExitCode = $run.ExitCode; Output = $run.Output; Failure = $failure
            Report = $(if (Test-Path -LiteralPath $report) { Get-Content -LiteralPath $report -Raw } else { '' }) }
    }
    try {
        $out = git -C $root worktree add --quiet --detach $work "origin/$KanbanDefaultBranch" 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { return & $end "no worktree of ${KanbanDefaultBranch}: $($out.Trim())" }
        $out = git -C $work restore "--source=$Sha" -- tests 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { return & $end "the tests of $Sha could not be put into it: $($out.Trim())" }
        $source = Join-Path $work 'src'
        $null   = New-Item -ItemType Directory -Force -Path $source
        $init   = Join-Path $source '__init__.py'
        if (-not (Test-Path -LiteralPath $init)) { $null = New-Item -ItemType File -Path $init }

        $python = @('uv', 'run', '--no-sync', 'python')
        $probe  = 'import os, sys, src; p = list(src.__path__); sys.exit(0 if len(p) == 1 and os.path.samefile(p[0], sys.argv[1]) else 3)'
        $common = @{
            Folder      = $work
            TimeoutSec  = $OrchestratorConfig.OldCodeTestTimeoutSeconds
            Environment = @{ UV_PROJECT = $(if ($env:UV_PROJECT) { $env:UV_PROJECT } else { $root }); PYTHONSAFEPATH = '' }
        }
        return Invoke-WithoutWithheldSecrets {
            $run = Invoke-TimedProcess @common -Command ($python + @('-c', $probe, $source))
            if ($run.TimedOut -or $run.ExitCode -ne 0) { return & $end "the old src is not the one Python imports: $($run.Output)" $run }
            $run = Invoke-TimedProcess @common -Command ($python + @('-m', 'pytest') + $Files +
                @("--rootdir=$work", '--continue-on-collection-errors', '-p', 'no:cacheprovider', "--junit-xml=$report"))
            if ($run.TimedOut) { return & $end "the tests did not end within $($common.TimeoutSec)s" $run }
            return & $end '' $run
        }
    } finally {
        if (Test-Path -LiteralPath $work) { git -C $root worktree remove --force $work 2>&1 | Out-Null }
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
        git -C $root worktree prune 2>&1 | Out-Null
        Remove-Item -LiteralPath $report -Force -ErrorAction SilentlyContinue
        $global:LASTEXITCODE = 0
    }
}

# The text of -File on commit -Sha.
function Read-FileAtCommit {
    param([Parameter(Mandatory)][string]$Sha, [Parameter(Mandatory)][string]$File)
    $out = git -C (Get-WorkTreeRoot) show "${Sha}:$File" 2>&1
    if ($LASTEXITCODE -ne 0) { Stop-Stage -Outcome failed -Message "The review could not read $File of commit ${Sha}: $($out -join ' ')" }
    return @($out) -join "`n"
}

# The application tests the reviewed commit -Sha adds or edits that also pass on the default
# branch's src/ (Get-OldCodePasses). No such test, no run. A comparison that cannot be made
# fails the attempt: it is never read as 'none'.
function Read-OldCodePasses {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Patch, [Parameter(Mandatory)][string]$Sha)
    $texts = @{}
    foreach ($file in @(Get-ChangedAppTestFiles -Patch $Patch)) { $texts[$file] = Read-FileAtCommit -Sha $Sha -File $file }
    $tests = @(Get-ChangedAppTests -Patch $Patch -Texts $texts)
    if ($tests.Count -eq 0) { return @() }
    Write-Log "  Running $($tests.Count) changed application test(s) on the source of $KanbanDefaultBranch..." -Color DarkGray
    $run     = Invoke-OldCodeTests -Sha $Sha -Files @($tests.File | Select-Object -Unique)
    $verdict = Get-OldCodeRunVerdict -Run $run
    switch ($verdict.Name) {
        'read'  { return @(Get-OldCodePasses -Report $run.Report -Tests $tests) }
        'none'  { return @() }
        default { Stop-Stage -Outcome failed -Message "The review's comparison of the changed tests with the old code could not be made — $($verdict.Message)" }
    }
}
