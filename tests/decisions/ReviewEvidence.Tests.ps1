#Requires -Version 7.0
<#
    Decision tables — what the review is given beside the patch (lib/ReviewEvidence.ps1,
    #742): which removed tests and added silenced checks the weakened-test list holds
    (Get-WeakenedTests), which application tests a patch adds or edits
    (Get-ChangedAppTests), and which of them pass on the old code by the run's report
    (Get-OldCodePasses, Get-OldCodeRunVerdict). One row per class of input. The real run on
    the old code is the Build journey's.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
    $script:module = Get-Module Orchestrator

    # One file's patch: its lines as `git diff` prints them, in one hunk from line 1.
    function New-FilePatch {
        param([string]$Path, [string[]]$Lines, [string]$NewPath = $Path)
        $old = @($Lines | Where-Object { $_ -notlike '+*' }).Count
        $new = @($Lines | Where-Object { $_ -notlike '-*' }).Count
        $to  = if ($new) { "b/$NewPath" } else { '/dev/null' }
        return @("diff --git a/$Path b/$NewPath", "--- a/$Path", "+++ $to", "@@ -1,$old +1,$new @@") + $Lines -join "`n"
    }
}

Describe 'Decision: the weakened tests of a patch' {
    It '<Case> → <Expect>' -ForEach @(
        @{ Case = 'a removed pytest test'; Path = 'tests/app/test_a.py'; Lines = '-def test_a():', '-    assert f() == 1', ' x = 1'
           Expect = @('W1 removed test tests/app/test_a.py:1 test_a') }
        @{ Case = 'a removed async test and a removed method'; Path = 'tests/app/test_a.py'; Lines = '-async def test_a():', '-    def test_b(self):', ' x = 1'
           Expect = @('W1 removed test tests/app/test_a.py:1 test_a', 'W2 removed test tests/app/test_a.py:2 test_b') }
        @{ Case = 'a removed Pester It with a quote in its name'; Path = 'tests/decisions/A.Tests.ps1'; Lines = "-    It 'keeps the owner''s label' {", ' }'
           Expect = @("W1 removed test tests/decisions/A.Tests.ps1:1 keeps the owner''s label") }
        @{ Case = 'a moved test, its name still on the branch'; Path = 'tests/app/test_a.py'; Lines = '-def test_a():', ' x = 1'; Remaining = @('test_a'); Expect = @() }
        @{ Case = 'a test renamed to a new name'; Path = 'tests/app/test_a.py'; Lines = '-def test_a():', '+def test_c():'; Remaining = @('test_c')
           Expect = @('W1 removed test tests/app/test_a.py:1 test_a') }
        @{ Case = 'a removed helper function'; Path = 'src/a.py'; Lines = '-def test_connection():', ' x = 1'; Expect = @() }
        @{ Case = 'an added noqa'; Path = 'src/a.py'; Lines = ' x = 1', '+import os  # noqa: F401'
           Expect = @('W1 silenced check: noqa src/a.py:2 import os  # noqa: F401') }
        @{ Case = 'an added type: ignore and a pyright: ignore'; Path = 'src/a.py'; Lines = '+x = f()  # type: ignore[arg-type]', '+y = f()  # pyright: ignore'
           Expect = @('W1 silenced check: type: ignore src/a.py:1 x = f()  # type: ignore[arg-type]', 'W2 silenced check: pyright: ignore src/a.py:2 y = f()  # pyright: ignore') }
        @{ Case = 'an added pytest skip'; Path = 'tests/app/test_a.py'; Lines = '+@pytest.mark.skipif(True, reason="slow")', ' def test_a():'
           Expect = @('W1 silenced check: skip tests/app/test_a.py:1 @pytest.mark.skipif(True, reason="slow")') }
        @{ Case = 'an added Pester skip'; Path = 'tests/decisions/A.Tests.ps1'; Lines = "+    It 'a' -Skip {", "+    It 'b' -Skip:`$IsWindows {"
           Expect = @("W1 silenced check: skip tests/decisions/A.Tests.ps1:1 It 'a' -Skip {", "W2 silenced check: skip tests/decisions/A.Tests.ps1:2 It 'b' -Skip:`$IsWindows {") }
        @{ Case = 'a pipeline that skips rows in a Pester file'; Path = 'tests/decisions/A.Tests.ps1'; Lines = "+    It 'a' { `$rows | Select-Object -Skip 1 }"; Expect = @() }
        @{ Case = 'a silenced line the patch only moves'; Path = 'src/a.py'; Lines = '-import os  # noqa: F401', ' x = 1', '+    import os  # noqa: F401'; Expect = @() }
        @{ Case = 'the marker in a document'; Path = 'docs/a.md'; Lines = '+Use `# noqa` rarely.'; Expect = @() }
        @{ Case = 'a removed line that reads like a file header'; Path = 'tests/app/test_a.py'; Lines = '--- a/x', '-def test_a():', ' x = 1'
           Expect = @('W1 removed test tests/app/test_a.py:2 test_a') }
        @{ Case = 'nothing weakened'; Path = 'tests/app/test_a.py'; Lines = '+def test_b():', '+    assert True'; Expect = @() }
    ) {
        $items = @(& $script:module { param($p, $r) Get-WeakenedTests -Patch $p -RemainingTests $r } (New-FilePatch -Path $Path -Lines $Lines) @($Remaining))
        @($items | ForEach-Object { "$($_.Id) $($_.Kind) $($_.File):$($_.Line) $($_.Text)" }) | Should -Be $Expect
    }

    It 'a deleted test file lists each of its tests' {
        $patch = New-FilePatch -Path 'tests/app/test_a.py' -Lines '-def test_a():', '-    assert 1', '-def test_b():'
        @((& $script:module { param($p) Get-WeakenedTests -Patch $p } $patch).Text) | Should -Be @('test_a', 'test_b')
    }
}

Describe 'Decision: the application tests a patch changes' {
    BeforeAll {
        $script:Text = @(
            'import pytest', '', 'LIMIT = 3', '',            # 1-4
            'def test_a():', '    x = 1', '    assert x', '', '',   # 5-9
            '@pytest.mark.parametrize(', '    "n",', '    [1, 2],', ')', 'def test_b(n):', '    text = """', 'def test_no():', '"""', '    assert n', '',   # 10-19
            'class TestC:', '    def test_d(self):', '        assert 1'   # 20-22
        ) -join "`n"
    }
    It '<Case> → <Expect>' -ForEach @(
        @{ Case = 'an added line in a body';                      Hunk = '@@ -6,0 +7 @@', '+    assert x';                 Expect = @('::test_a') }
        @{ Case = 'a row added to a multi-line parametrize';      Hunk = '@@ -12 +12 @@', '-    [1],', '+    [1, 2],';     Expect = @('::test_b') }
        @{ Case = 'a line inside a string that reads like code';  Hunk = '@@ -15,0 +16 @@', '+def test_no():';             Expect = @('::test_b') }
        @{ Case = 'a method, named with its class';               Hunk = '@@ -21,0 +22 @@', '+        assert 1';           Expect = @('TestC::test_d') }
        @{ Case = 'a removed assertion';                          Hunk = '@@ -7 +6,0 @@', '-    assert y';                 Expect = @('::test_a') }
        @{ Case = 'a whole test removed between two others';      Hunk = '@@ -8,3 +7,0 @@', '-', '-def test_gone():', '-    pass'; Expect = @() }
        @{ Case = 'a module constant';                            Hunk = '@@ -3 +3 @@', '-LIMIT = 2', '+LIMIT = 3';        Expect = @() }
    ) {
        # A hunk without context, as `git diff -U0` numbers it: a pure removal names the line before it.
        $lines = @($Hunk)
        if ($lines[0] -match '\+(\d+),0 @@') { $lines[0] = $lines[0] -replace '\+(\d+),0', "+$([int]$Matches[1] + 1),0" }
        $patch = @('diff --git a/tests/app/test_x.py b/tests/app/test_x.py', '--- a/tests/app/test_x.py', '+++ b/tests/app/test_x.py') + $lines -join "`n"
        $found = @(& $script:module { param($p, $t) Get-ChangedAppTests -Patch $p -Texts @{ 'tests/app/test_x.py' = $t } } $patch $script:Text)
        @($found | ForEach-Object { "$($_.Class)::$($_.Name)" }) | Should -Be $Expect
    }

    It 'only pytest files under tests/app/ that the branch still has are run' {
        $patch = @(
            New-FilePatch -Path 'tests/app/test_a.py' -Lines '+x'
            New-FilePatch -Path 'tests/app/sub/test_b.py' -Lines '+x'
            New-FilePatch -Path 'tests/app/test_gone.py' -Lines '-x'
            New-FilePatch -Path 'tests/app/helper.py' -Lines '+x'
            New-FilePatch -Path 'tests/repository/test_c.py' -Lines '+x'
        ) -join "`n"
        & $script:module { param($p) Get-ChangedAppTestFiles -Patch $p } $patch | Should -Be @('tests/app/test_a.py', 'tests/app/sub/test_b.py')
    }
}

Describe 'Decision: the changed tests that pass on the old code' {
    It '<Case> → <Expect>' -ForEach @(
        @{ Case = 'a passing test';                          Cases = '<testcase classname="tests.app.test_x" name="test_a"/>';  Expect = 'tests/app/test_x.py::test_a' }
        @{ Case = 'a failing test';                          Cases = '<testcase classname="tests.app.test_x" name="test_a"><failure/></testcase>'; Expect = $null }
        @{ Case = 'a skipped test';                          Cases = '<testcase classname="tests.app.test_x" name="test_a"><skipped/></testcase>'; Expect = $null }
        @{ Case = 'a parametrised test, every case passing'; Cases = '<testcase classname="tests.app.test_x" name="test_a[1]"/><testcase classname="tests.app.test_x" name="test_a[2::b]"/>'; Expect = 'tests/app/test_x.py::test_a' }
        @{ Case = 'a parametrised test, one case failing';   Cases = '<testcase classname="tests.app.test_x" name="test_a[1]"><error/></testcase><testcase classname="tests.app.test_x" name="test_a[2]"/>'; Expect = $null }
        @{ Case = 'a file that could not be imported';       Cases = '<testcase classname="" name="tests.app.test_x"><error/></testcase>'; Expect = $null }
        @{ Case = 'the same name in another file only';      Cases = '<testcase classname="tests.app.test_y" name="test_a"/>'; Expect = $null }
        @{ Case = 'a method of a class';                     Class = 'TestC'; Cases = '<testcase classname="tests.app.test_x.TestC" name="test_a"/>'; Expect = 'tests/app/test_x.py::TestC::test_a' }
    ) {
        $test = [pscustomobject]@{ File = 'tests/app/test_x.py'; Class = "$Class"; Name = 'test_a' }
        & $script:module { param($r, $t) Get-OldCodePasses -Report $r -Tests @($t) } "<testsuites><testsuite>$Cases</testsuite></testsuites>" $test | Should -Be $Expect
    }

    It 'a run that ended with <Case> is <Expect>' -ForEach @(
        @{ Case = 'every test passed';           Run = @{ ExitCode = 0; Report = '<x/>' }; Expect = 'read' }
        @{ Case = 'a failed test';               Run = @{ ExitCode = 1; Report = '<x/>' }; Expect = 'read' }
        @{ Case = 'exit code 1 and no report';   Run = @{ ExitCode = 1; Report = '' };     Expect = 'failed' }
        @{ Case = 'no test collected';           Run = @{ ExitCode = 5; Report = '<x/>' }; Expect = 'none' }
        @{ Case = 'a conftest.py it cannot load'; Run = @{ ExitCode = 4; Report = '' };    Expect = 'none' }
        @{ Case = 'an internal error';           Run = @{ ExitCode = 3; Report = '<x/>' }; Expect = 'failed' }
        @{ Case = 'a timeout';                   Run = @{ ExitCode = -1; Report = ''; Failure = 'the tests did not end within 1s' }; Expect = 'failed' }
    ) {
        (& $script:module { param($r) Get-OldCodeRunVerdict -Run ([pscustomobject]$r) } $Run).Name | Should -Be $Expect
    }

    It 'a process that outlasts its limit is stopped' {
        $run = & $script:module { Invoke-TimedProcess -Command 'sleep', '30' -Folder ([IO.Path]::GetTempPath()) -TimeoutSec 1 }
        $run.TimedOut | Should -BeTrue
    }
}
