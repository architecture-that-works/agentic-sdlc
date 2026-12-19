#Requires -Version 7.0
<#
    Decision table — an epic is always split, or held for the owner, never built (#564).
    Three pure decisions of the plan stage, one row per input class, each called in the
    module's scope on values held in memory:
      Test-IsEpic        the estimate the carrier records against DecomposeThreshold
      New-DedupeQuestion the dedupe judgement's overlaps → plan's one open question
      Get-DedupeAction   the owner's chosen option on that question → split, fold or drop
    The Refine journeys carry each one end to end (a failed board read, shared key terms,
    a real overlap, and each choice).
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')

    # One overlap the dedupe judgement returns (.agents/skills/plan/dedupe.schema.json).
    function New-Overlap {
        param([string]$Source = 'issue', $Ref, [string]$Requirement = 'R1')
        [pscustomobject]@{ source = $Source; ref = $Ref; requirement = $Requirement; covered_by = "Covered by $Ref." }
    }
}

Describe 'Decision: the epic test, by the carrier''s estimate' {
    It 'an estimate <Case> is an epic: <Epic>' -ForEach @(
        @{ Case = 'not recorded (0)';            Offset = $null; Epic = $false }
        @{ Case = 'one below DecomposeThreshold'; Offset = -1;   Epic = $false }
        @{ Case = 'of DecomposeThreshold';        Offset = 0;    Epic = $true }
        @{ Case = 'above DecomposeThreshold';     Offset = 8;    Epic = $true }
    ) {
        $threshold = Get-OrchestratorSetting -Name DecomposeThreshold
        $estimate  = if ($null -ne $Offset) { $threshold + $Offset } else { 0 }
        InModuleScope Orchestrator -Parameters @{ E = $estimate; T = $threshold } { param($E, $T) Test-IsEpic -Estimate $E -Threshold $T } |
            Should -Be $Epic -Because "the estimate was $estimate"
    }

    It 'the one estimate reader reads <Case> as <Expected>, never the board' -ForEach @(
        @{ Case = 'a carrier estimate of 13';  State = @{ estimate = 13 };    Expected = 13 }
        @{ Case = 'a carrier with none';       State = @{};                   Expected = 0 }
        @{ Case = 'an estimate that is no number'; State = @{ estimate = 'big' }; Expected = 0 }
    ) {
        $repo = Start-Journey -NoRepo
        try {
            # The board says otherwise: it is never read for the estimate.
            Add-FakeIssue -Number 5 -Title 'An epic' -Body (New-PlannedIssueBody -Number 5 -State $State) -Estimate 2
            InModuleScope Orchestrator { Get-IssueEstimate -IssueNumber 5 } | Should -Be $Expected
        } finally { Stop-Journey $repo }
    }
}

Describe 'Decision: the overlaps → the dedupe question' {
    It 'no overlap asks nothing' {
        InModuleScope Orchestrator { New-DedupeQuestion -Overlaps @() } | Should -BeNullOrEmpty
    }

    It 'issue overlaps recommend folding into the issue covering the most requirements, with split anyway and drop as B and C' {
        $q = InModuleScope Orchestrator -Parameters @{ O = @(
                (New-Overlap -Ref 7 -Requirement 'R1'), (New-Overlap -Ref 9 -Requirement 'R2'), (New-Overlap -Ref 9 -Requirement 'R3'))
            } { param($O) New-DedupeQuestion -Overlaps $O -Titles @{ '7' = 'Seven'; '9' = 'Nine' } }
        $q.raised_by | Should -Be 'plan'
        $q.text | Should -Match ([regex]::Escape('#7 Seven — R1; #9 Nine — R2; #9 Nine — R3'))
        $q.decision | Should -BeLike 'Fold into #9 —*'
        @($q.alternatives).Count | Should -Be 2
        $q.alternatives[0] | Should -BeLike 'Split anyway —*'
        $q.alternatives[1] | Should -BeLike 'Drop —*'
        @($q.dedupe.choices) | Should -Be @('fold', 'split', 'drop')
        $q.dedupe.fold_into | Should -Be 9
    }

    It 'a tie folds into the first issue the judgement named' {
        $q = InModuleScope Orchestrator -Parameters @{ O = @((New-Overlap -Ref 8), (New-Overlap -Ref 3)) } { param($O) New-DedupeQuestion -Overlaps $O }
        $q.dedupe.fold_into | Should -Be 8
        $q.text | Should -Match '#8 — R1; #3 — R1'
    }

    It 'an issue ref written as "#N" reads as issue N' {
        $q = InModuleScope Orchestrator -Parameters @{ O = @((New-Overlap -Ref '#42'), (New-Overlap -Ref 42 -Requirement 'R2')) } {
            param($O) New-DedupeQuestion -Overlaps $O -Titles @{ '42' = 'Forty-two' }
        }
        $q.dedupe.fold_into | Should -Be 42
        $q.text | Should -Match ([regex]::Escape('#42 Forty-two — R1; #42 Forty-two — R2'))
    }

    It 'only out-of-scope overlaps have no issue to fold into: drop is A, split anyway B' {
        $q = InModuleScope Orchestrator -Parameters @{ O = @(New-Overlap -Source out_of_scope -Ref 'A web framework') } { param($O) New-DedupeQuestion -Overlaps $O }
        $q.text | Should -Match ([regex]::Escape('out of scope: A web framework — R1'))
        $q.decision | Should -BeLike 'Drop —*'
        @($q.alternatives).Count | Should -Be 1
        @($q.dedupe.choices) | Should -Be @('drop', 'split')
    }
}

Describe 'Decision: the owner''s chosen option → what plan does' {
    It '<Case>: <Action>' -ForEach @(
        @{ Case = 'A on a fold question';     Option = 'A'; Choices = @('fold', 'split', 'drop'); Action = 'fold'; Into = 42 }
        @{ Case = 'B on a fold question';     Option = 'B'; Choices = @('fold', 'split', 'drop'); Action = 'split'; Into = $null }
        @{ Case = 'C on a fold question';     Option = 'C'; Choices = @('fold', 'split', 'drop'); Action = 'drop'; Into = $null }
        @{ Case = 'A on an out-of-scope question'; Option = 'A'; Choices = @('drop', 'split'); Action = 'drop'; Into = $null }
        @{ Case = 'C where only two options were offered'; Option = 'C'; Choices = @('drop', 'split'); Action = $null }
        @{ Case = 'no option recorded (own words)'; Option = $null; Choices = @('fold', 'split', 'drop'); Action = $null }
    ) {
        $decided = [pscustomobject]@{ text = 'Dup?'; raised_by = 'plan'; decided_by = 'owner'; decision = 'x'
            dedupe = [pscustomobject]@{ choices = $Choices; fold_into = 42 } }
        if ($Option) { $decided | Add-Member -NotePropertyName chosen_option -NotePropertyValue $Option }
        $state = [pscustomobject]@{ decided_questions = @($decided) }
        $got = InModuleScope Orchestrator -Parameters @{ S = $state } { param($S) Get-DedupeAction -State $S }
        if ($null -eq $Action) { $got | Should -BeNullOrEmpty; return }
        $got.Action | Should -Be $Action
        $got.Into | Should -Be $Into
    }

    It 'a question refine decided is never read as plan''s choice' {
        $state = [pscustomobject]@{ decided_questions = @([pscustomobject]@{ text = 'Q'; raised_by = 'refine'; decision = 'x'; chosen_option = 'A' }) }
        InModuleScope Orchestrator -Parameters @{ S = $state } { param($S) Get-DedupeAction -State $S } | Should -BeNullOrEmpty
    }

    It 'fold closes as a duplicate linking the issue, drop as not planned' {
        $fold = InModuleScope Orchestrator { Get-DedupeCloseResult -Action ([pscustomobject]@{ Action = 'fold'; Into = 42 }) }
        $fold.Outcome | Should -Be 'closed'
        $fold.CloseReason | Should -Be 'duplicate'
        $fold.DuplicateOf | Should -Be 42
        $fold.Note | Should -Match '#42'
        $drop = InModuleScope Orchestrator { Get-DedupeCloseResult -Action ([pscustomobject]@{ Action = 'drop'; Into = $null }) }
        $drop.CloseReason | Should -Be 'not_planned'
        InModuleScope Orchestrator { (Get-StageOutcome -Outcome 'closed').Follows } | Should -Be 'close'
        InModuleScope Orchestrator { (Get-StageOutcome -Outcome 'held').Follows } | Should -Be 'next'
    }
}
