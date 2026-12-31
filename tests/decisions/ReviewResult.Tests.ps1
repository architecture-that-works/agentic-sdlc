#Requires -Version 7.0
<#
    Decision tables — how a review ends (#742). First what its checked answer means
    (Get-ReviewRunResult): an approval counts only when every criterion of the issue is
    proven and every weakened test is accounted for; one row per ending, with the fault the
    comment names. Then the evidence text the review is given (Format-ReviewEvidence), and
    the hold of an approval that names a change that is hard to undo (Get-HoldDecision,
    Format-HoldComment).
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
    $script:module = Get-Module Orchestrator
}

Describe 'Decision: how the review ends' {
    It '<Case> → <Expect>' -ForEach @(
        @{ Case = 'every criterion proven';                    Expect = 'approved' }
        @{ Case = 'a rejection, whatever its lists say';       Answer = @{ verdict = 'rejected'; criteria = @() }; Expect = 'rejected' }
        @{ Case = 'a criterion marked not_proven';             Proof = 'not_proven'; Expect = 'not_proven'; Fault = 'Criterion C1 is not proven: It greets' }
        @{ Case = 'a criterion with no proof in its list';     Proof = @(); Expect = 'not_proven'; Fault = 'Criterion C1 is not proven' }
        @{ Case = 'a proof that names nothing';                Proof = @(@{ file = 'src/a.py' }); Expect = 'not_proven'; Fault = 'Criterion C1 is not proven' }
        @{ Case = 'a criterion left out of the answer';        Criteria = @('It greets', 'It logs'); Expect = 'not_proven'; Fault = "Criterion C2 is not in the review's answer: It logs" }
        @{ Case = 'an issue without checkboxes';               Criteria = @(); Expect = 'approved' }
        @{ Case = 'an issue without checkboxes, one unproven'; Criteria = @(); Proof = 'not_proven'; Expect = 'not_proven'; Fault = 'Criterion C1' }
        @{ Case = 'an only proof that passes on the old code'; Proof = @(@{ test = 'tests/app/test_a.py::test_a[x]' }); Old = @('tests/app/test_a.py::test_a'); Expect = 'not_proven'; Fault = 'only proof also passes on the old code*tests/app/test_a.py::test_a' }
        @{ Case = 'the same proof by its bare name';           Proof = @(@{ test = 'test_a' }); Old = @('tests/app/test_a.py::test_a'); Expect = 'not_proven'; Fault = 'test_a' }
        @{ Case = 'the same proof by its absolute path';       Proof = @(@{ test = '/home/runner/work/repo/repo/tests/app/test_a.py::test_a' }); Old = @('tests/app/test_a.py::test_a'); Expect = 'not_proven'; Fault = 'test_a' }
        @{ Case = 'the same proof by a ./ path';               Proof = @(@{ test = './tests/app/test_a.py::test_a' }); Old = @('tests/app/test_a.py::test_a'); Expect = 'not_proven'; Fault = 'test_a' }
        @{ Case = 'the same name in another file';             Proof = @(@{ test = 'tests/app/test_b.py::test_a' }); Old = @('tests/app/test_a.py::test_a'); Expect = 'approved' }
        @{ Case = 'a test named like the file';                Proof = @(@{ test = 'tests/app/test_a.py::test_b' }); Old = @('tests/app/test_a.py::test_a'); Expect = 'approved' }
        @{ Case = 'another class of the same file';            Proof = @(@{ test = 'tests/app/test_a.py::TestB::test_a' }); Old = @('tests/app/test_a.py::TestA::test_a'); Expect = 'approved' }
        @{ Case = 'a second proof beside the old-code pass';   Proof = @(@{ test = 'test_a' }, @{ file = 'src/a.py'; line = 3 }); Old = @('tests/app/test_a.py::test_a'); Expect = 'approved' }
        @{ Case = 'a criterion that asks for no change';       Unchanged = $true; Proof = @(@{ test = 'test_a' }); Old = @('tests/app/test_a.py::test_a'); Expect = 'approved' }
        @{ Case = 'a removed test without a reason';           Weakened = $true; Expect = 'not_proven'; Fault = 'W1 has no accepted reason: removed test `test_old` (tests/app/test_a.py:4)' }
        @{ Case = 'a removed test with a blank reason';        Weakened = $true; Answer = @{ accounted = @(@{ id = 'W1'; reason = ' ' }) }; Expect = 'not_proven'; Fault = 'W1' }
        @{ Case = 'a removed test with a reason';              Weakened = $true; Answer = @{ accounted = @(@{ id = 'W1'; reason = 'The route is gone.' }) }; Expect = 'approved' }
        @{ Case = 'an answer without one of its lists';        Answer = @{ needs_owner = $null }; Expect = 'invalid_verdict' }
    ) {
        $result = & $script:module { param($r)
            $answer = @{ verdict = 'approved'; report = 'ok'; accounted = @(); needs_owner = @()
                criteria = @(@{ id = 'C1'; criterion = 'It greets'; asks_unchanged = [bool]$r.Unchanged
                    proof = $(if ($r.ContainsKey('Proof')) { , $r.Proof } else { , @(@{ file = 'src/a.py'; line = 1 }) }) }) }
            foreach ($k in @($r.Answer.Keys | Where-Object { $_ })) { $answer[$k] = $r.Answer[$k] }
            Get-ReviewRunResult -Outcome finished -Answer ([pscustomobject]$answer) `
                -Criteria $(if ($r.ContainsKey('Criteria')) { $r.Criteria } else { 'It greets' }) -OldCodePasses @($r.Old) `
                -Weakened $(if ($r.Weakened) { [pscustomobject]@{ Id = 'W1'; Kind = 'removed test'; File = 'tests/app/test_a.py'; Line = 4; Text = 'test_old' } })
        } $____Pester.CurrentTest.Data
        $result.Name | Should -Be $Expect
        if ($Fault) {
            @($result.Faults).Count | Should -Be 1
            $result.Faults[0].Contains(($Fault -split '\*')[0]) | Should -BeTrue -Because $result.Faults[0]
            $result.Faults[0].Contains(($Fault -split '\*')[-1]) | Should -BeTrue -Because $result.Faults[0]
        } else { $result.Faults | Should -BeNullOrEmpty }
    }
}

Describe 'Decision: the evidence the review is given' {
    It 'an empty list says none' {
        $text = & $script:module { Format-ReviewEvidence }
        [regex]::Matches($text, '(?m)^none$').Count | Should -Be 4
    }
    It 'numbers the criteria and names each item' {
        $text = & $script:module { Format-ReviewEvidence -Criteria 'It greets', 'It logs' -OldCodePasses 'tests/app/test_a.py::test_a' -OwnerDecisions 'Drop it.' `
            -Weakened ([pscustomobject]@{ Id = 'W1'; Kind = 'silenced check: noqa'; File = 'src/a.py'; Line = 2; Text = 'import os  # noqa' }) }
        foreach ($line in 'C1 — It greets', 'C2 — It logs', 'W1 — silenced check: noqa, added at src/a.py:2: `import os  # noqa`', '- tests/app/test_a.py::test_a', 'Drop it.') {
            $text -split "`n" | Should -Contain $line
        }
    }
}

Describe 'Decision: the hold of a change that is hard to undo' {
    BeforeAll {
        $script:Entry = [pscustomobject]@{ kind = 'stored data is deleted or can no longer be read'; description = 'Old orders are dropped.' }
    }
    It '<Case> → hold: <Hold>' -ForEach @(
        @{ Case = 'nothing to hold';                    Hold = $false }
        @{ Case = 'an entry';                           Entries = 1; Hold = $true; Says = 'it makes a change that is hard to undo', '**stored data is deleted or can no longer be read** — Old orders are dropped.' }
        @{ Case = 'an entry beside a governance file';  Entries = 1; Governance = @('CONTEXT.md'); Hold = $true; Says = 'it changes governance files', '`CONTEXT.md`', 'It also makes a change that is hard to undo', 'Old orders are dropped.' }
        @{ Case = 'an entry beside local CI';           Entries = 1; LocalCi = $true; Hold = $true; Says = 'Old orders are dropped.', 'Its CI ran locally' }
        @{ Case = 'a carrier that cannot be read';      NoState = $true; Hold = $true; Says = "the review's record could not be read" }
    ) {
        $answer = & $script:module { param($r, $entry)
            $decision = Get-HoldDecision -Governance @($r.Governance | Where-Object { $_ }) -Proposed @() -State $(if (-not $r.NoState) { [pscustomobject]@{ issue_number = 1 } }) `
                -LocalCi ([bool]$r.LocalCi) -NeedsOwner @($(if ($r.Entries) { $entry }))
            @{ Hold = $decision.Hold
               Body = Format-HoldComment -PRNumber 2 -Sha 'abc' -Reason $decision.Reason -HeldFiles $decision.HeldFiles -Diffstat @{} -LocalCi ([bool]$r.LocalCi) -NeedsOwner $decision.NeedsOwner }
        } $____Pester.CurrentTest.Data $script:Entry
        $answer.Hold | Should -Be $Hold
        foreach ($text in @($Says)) { $answer.Body.Contains("$text") | Should -BeTrue -Because "'$text' in: $($answer.Body)" }
    }
}
