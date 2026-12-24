#Requires -Version 7.0
<#
    Decision table — the owner's decisions on a parent, copied into each child of a split
    (#667). Two pure decisions of the plan stage, one row per input class, each called in
    the module's scope on values held in memory:
      Format-InheritedDecisions  the parent's decided_questions → the child's section
      Format-PlanChildBody       the child body with that section before the planner note
    The Refine journeys carry the split end to end (an owner's decision reaching every child).
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')

    function New-Decided {
        param([string]$Text, [string]$Decision, $By)
        [pscustomobject]@{ text = $Text; raised_by = 'refine'; decided_by = $By; decision = $Decision; timestamp = $null }
    }

    function Format-Inherited {
        param([object[]]$Decided, [int]$Parent = 13)
        InModuleScope Orchestrator -Parameters @{ D = $Decided; P = $Parent } {
            param($D, $P) Format-InheritedDecisions -Decided $D -ParentNumber $P
        }
    }

    $script:Refine = New-Decided -Text 'Where is the name read from?' -Decision 'The query string.' -By 'refine'
    $script:Intro  = 'Decided by the owner on parent #13; they apply where they concern this issue:'
}

Describe 'Decision: the parent''s decided questions → the inherited section' {
    It 'no owner decision (<Case>) gives no section' -ForEach @(
        @{ Case = 'no record at all';        Records = @() }
        @{ Case = 'only refine''s';          Records = @('refine') }
        @{ Case = 'refine''s, an empty and a null decided_by'; Records = @('refine', '', $null) }
    ) {
        $decided = @($Records | ForEach-Object { New-Decided -Text 'A question?' -Decision 'An answer.' -By $_ })
        Format-Inherited -Decided $decided | Should -BeExactly ''
    }

    It 'one owner decision gives the marked section with the intro line and the parent''s number' {
        $owner = New-Decided -Text 'Time limit per test?' -Decision '5 seconds' -By 'alice'
        $text  = Format-Inherited -Decided @($script:Refine, $owner)
        $text | Should -BeExactly (@(
            '<!-- INHERITED-DECISIONS:BEGIN -->'
            $script:Intro
            ''
            '- Time limit per test? → 5 seconds (#13)'
            '<!-- INHERITED-DECISIONS:END -->'
        ) -join "`n")
    }

    It 'several owner decisions are all listed word for word, in carrier order, each with the parent''s number, and refine''s is not' {
        $decided = @(
            (New-Decided -Text 'Time limit per test?' -Decision '5 seconds' -By 'alice')
            $script:Refine
            (New-Decided -Text 'Time limit for the suite?' -Decision '10 minutes — the CI job''s limit' -By 'bob')
            (New-Decided -Text 'Fail or warn past the limit?' -Decision 'Fail' -By 'alice')
        )
        $lines = @((Format-Inherited -Decided $decided) -split "`n" | Where-Object { $_ -like '- *' })
        $lines | Should -Be @(
            '- Time limit per test? → 5 seconds (#13)'
            '- Time limit for the suite? → 10 minutes — the CI job''s limit (#13)'
            '- Fail or warn past the limit? → Fail (#13)'
        )
        Format-Inherited -Decided $decided | Should -Not -Match 'Where is the name read from'
    }
}

Describe 'Decision: the child body with the inherited section' {
    BeforeAll {
        $script:Child = [pscustomobject]@{ title = 'A child'; needs_owner = $true; sections = [pscustomobject]@{} }
    }

    It 'an empty -Inherited gives today''s body, byte for byte (NeedsOwner <NeedsOwner>)' -ForEach @(
        @{ NeedsOwner = $false }
        @{ NeedsOwner = $true }
    ) {
        InModuleScope Orchestrator -Parameters @{ C = $script:Child; N = $NeedsOwner } {
            param($C, $N)
            $h = @(Get-IssueHeadings)
            $today = Format-PlanChildBody -Child $C -Headings $h -NeedsOwner $N
            Format-PlanChildBody -Child $C -Headings $h -NeedsOwner $N -Inherited '' | Should -BeExactly $today
            # The headings close the body; only the planner note follows, when it is asked for.
            $today | Should -Not -Match 'INHERITED-DECISIONS'
        }
    }

    It 'a section goes after the template sections and before the planner note' {
        InModuleScope Orchestrator -Parameters @{ C = $script:Child } {
            param($C)
            $h = @(Get-IssueHeadings)
            $section = Format-InheritedDecisions -ParentNumber 13 -Decided @(
                [pscustomobject]@{ text = 'Time limit per test?'; decided_by = 'alice'; decision = '5 seconds' })
            $body = Format-PlanChildBody -Child $C -Headings $h -NeedsOwner $true -Inherited $section
            $begin = $body.IndexOf('<!-- INHERITED-DECISIONS:BEGIN -->')
            $begin | Should -BeGreaterThan $body.IndexOf("**$($h[-1].Name)**:")
            $body.IndexOf('<!-- INHERITED-DECISIONS:END -->') | Should -BeLessThan $body.IndexOf('_Planner note:')
            $body | Should -Match ([regex]::Escape("- Time limit per test? → 5 seconds (#13)"))
        }
    }
}
