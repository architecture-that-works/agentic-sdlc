#Requires -Version 7.0
<#
    Decision table — a failure that would only repeat (#565). First: does a failed
    attempt end the round at once (Get-RepeatDecision)? Only when it failed before its
    agent ran and its reason, in the form the attempt record stores it, is the reason of
    the attempt before it in the same round; otherwise it is retried within MaxRetries.

    Then: whether a stage's ending was before the agent, as Get-StageOutcome reads it
    from the error's data — Stop-Stage -BeforeAgent, a caught error marked with
    Set-BeforeAgent (which keeps an outcome the error already names), or no mark at all.

    Then: the stages' checked-answer schemas are read once, when the module is imported
    (Read-StageSchemas), and a missing or broken one stops the import, naming the path.

    Each row calls the decision in the module's scope with in-memory inputs; the Build and
    Conflict journeys follow the same decisions end to end.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
}

Describe 'Decision: a failed attempt ends the round at once, or is retried' {
    It '<Case> → <Expected>' -ForEach @(
        @{ Case = 'a failure after the agent, the same as the one before'; Before = $false; Reason = 'Tests failed'; Previous = 'Tests failed'; Expected = 'retry' }
        @{ Case = 'the first failure of the round';                     Before = $true;  Reason = 'gh pr ready failed'; Previous = '';  Expected = 'retry' }
        @{ Case = 'a failure before the agent, the same as the one before'; Before = $true; Reason = 'gh pr ready failed'; Previous = 'gh pr ready failed'; Expected = 'stop' }
        @{ Case = 'a failure before the agent, another than the one before'; Before = $true; Reason = 'git fetch failed'; Previous = 'gh pr ready failed'; Expected = 'retry' }
        @{ Case = 'a failure before the agent that differs only in whitespace'; Before = $true; Reason = "gh pr ready`n  failed "; Previous = 'gh pr ready failed'; Expected = 'stop' }
        @{ Case = 'a failure before the agent that differs only in letter case'; Before = $true; Reason = 'GH PR READY FAILED'; Previous = 'gh pr ready failed'; Expected = 'retry' }
        @{ Case = 'a long failure before the agent, equal up to the record''s cut'; Before = $true; Reason = ('x' * 450); Previous = (('x' * 397) + '...'); Expected = 'stop' }
    ) {
        InModuleScope Orchestrator -Parameters @{ Before = $Before; Reason = $Reason; Previous = $Previous } {
            param($Before, $Reason, $Previous)
            Get-RepeatDecision -BeforeAgent $Before -Reason $Reason -PreviousReason $Previous
        } | Should -Be $Expected
    }

    It 'the attempt before it is the last of the current round; after a reset there is none' -ForEach @(
        @{ Count = 2; Expected = 'second' }
        @{ Count = 0; Expected = '' }
    ) {
        InModuleScope Orchestrator -Parameters @{ Count = $Count } {
            param($Count)
            $state = [pscustomobject]@{ attempt_count = $Count; attempts = @([pscustomobject]@{ reason = 'first' }, [pscustomobject]@{ reason = 'second' }) }
            Get-PreviousAttemptReason -State $state
        } | Should -Be $Expected
    }
}

Describe 'Decision: a stage''s ending was before the agent' {
    It '<Case> → BeforeAgent <Before>, outcome <Outcome>' -ForEach @(
        @{ Case = 'Stop-Stage -BeforeAgent';                      Mark = 'stop-stage'; Before = $true;  Outcome = 'failed' }
        @{ Case = 'an unmarked error';                            Mark = 'none';       Before = $false; Outcome = 'failed' }
        @{ Case = 'a plain error marked with Set-BeforeAgent';    Mark = 'plain';      Before = $true;  Outcome = 'failed' }
        @{ Case = 'the shipped stop marked with Set-BeforeAgent'; Mark = 'shipped';    Before = $true;  Outcome = 'shipped' }
    ) {
        $ended = InModuleScope Orchestrator -Parameters @{ Mark = $Mark } {
            param($Mark)
            try {
                try {
                    switch ($Mark) {
                        'stop-stage' { Stop-Stage -Outcome failed -BeforeAgent -Message 'no branch' }
                        'none'       { throw 'no branch' }
                        'plain'      { throw 'no branch' }
                        'shipped'    { Stop-Stage -Outcome shipped -Message 'no branch' }
                    }
                } catch {
                    if ($Mark -in 'plain', 'shipped') { Set-BeforeAgent -ErrorRecord $_ }
                    throw
                }
            } catch {
                Get-StageOutcome -ErrorRecord $_
            }
        }
        $ended.BeforeAgent | Should -Be $Before
        $ended.Outcome     | Should -Be $Outcome
        $ended.Reason      | Should -Be 'no branch'
    }
}

Describe 'Decision: the stages'' schemas are read when the module is imported' {
    BeforeEach {
        $script:skills = Join-Path ([System.IO.Path]::GetTempPath()) "skills-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
        $source = Join-Path $PSScriptRoot '../../.agents/skills'
        foreach ($stage in 'implement', 'review', 'plan', 'architect', 'refine') {
            $null = New-Item -ItemType Directory -Force -Path (Join-Path $script:skills $stage)
            Copy-Item -Path (Join-Path $source "$stage/*.schema.json") -Destination (Join-Path $script:skills $stage)
        }
    }
    AfterEach { Remove-Item -LiteralPath $script:skills -Recurse -Force -ErrorAction SilentlyContinue }

    It 'each stage gets the schema of its skill, as the engine takes it' {
        $read = InModuleScope Orchestrator -Parameters @{ Root = $script:skills } { param($Root) Read-StageSchemas -SkillsRoot $Root }
        $expected = Get-Content -Raw (Join-Path $script:skills 'refine/answer-check.schema.json') | ConvertFrom-Json | ConvertTo-Json -Depth 20 -Compress
        $read['refine/AnswerCheck'] | Should -Be $expected
        InModuleScope Orchestrator { Get-StageSchema -Stage refine -Name AnswerCheck } | Should -Be $expected
        @($read.Keys).Count | Should -Be 9
    }

    It 'the <Key> schema is read from <File>, as the engine takes it' -ForEach @(
        @{ Key = 'plan/Prd';         Of = 'plan';   Name = 'Prd';       File = 'plan/prd.schema.json' }
        @{ Key = 'refine/Structure'; Of = 'refine'; Name = 'Structure'; File = 'refine/structure.schema.json' }
    ) {
        $read = InModuleScope Orchestrator -Parameters @{ Root = $script:skills } { param($Root) Read-StageSchemas -SkillsRoot $Root }
        $expected = Get-Content -Raw (Join-Path $script:skills $File) | ConvertFrom-Json | ConvertTo-Json -Depth 20 -Compress
        $read[$Key] | Should -Be $expected
        InModuleScope Orchestrator -Parameters @{ S = $Of; N = $Name } { param($S, $N) Get-StageSchema -Stage $S -Name $N } |
            Should -Be $expected
    }

    It 'a <Case> <Key> schema stops the import and names the path' -ForEach @(
        @{ Case = 'missing';    Key = 'implement/Answer'; File = 'implement/answer.schema.json'; Content = $null }
        @{ Case = 'conflicted'; Key = 'implement/Answer'; File = 'implement/answer.schema.json'; Content = "<<<<<<< HEAD`n{ `"type`": `"object`" }`n=======`n{ }`n>>>>>>> main`n" }
        @{ Case = 'missing';    Key = 'plan/Prd';         File = 'plan/prd.schema.json';         Content = $null }
        @{ Case = 'conflicted'; Key = 'plan/Prd';         File = 'plan/prd.schema.json';         Content = "<<<<<<< HEAD`n{ }`n=======`n{ }`n>>>>>>> main`n" }
        @{ Case = 'missing';    Key = 'refine/Structure'; File = 'refine/structure.schema.json'; Content = $null }
        @{ Case = 'conflicted'; Key = 'refine/Structure'; File = 'refine/structure.schema.json'; Content = "<<<<<<< HEAD`n{ }`n=======`n{ }`n>>>>>>> main`n" }
    ) {
        $path = Join-Path $script:skills $File
        if ($null -eq $Content) { Remove-Item -LiteralPath $path } else { Set-Content -LiteralPath $path -Value $Content -NoNewline }
        { InModuleScope Orchestrator -Parameters @{ Root = $script:skills } { param($Root) Read-StageSchemas -SkillsRoot $Root } } |
            Should -Throw "*$Key*$([WildcardPattern]::Escape($path))*"
    }

    It 'an unknown schema is refused, naming the map' {
        { InModuleScope Orchestrator { Get-StageSchema -Stage ship -Name Answer } } | Should -Throw '*ship/Answer*Read-StageSchemas*'
    }
}
