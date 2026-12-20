#Requires -Version 7.0
<#
    Decision table — the issue-body lines an owner's decision rewrites (#589): what
    Get-BodyRewrite does with the answer check's body_changes, one row per input. A change
    applies only to one whole line under Requirements or Acceptance Criteria, for a
    question decided this round; every other line comes back byte for byte. Then the
    🤖✏️ comment Get-BodyRewriteComment writes: none when nothing applied, else old → new
    with the decision. Both are private, so each row calls them in the module's scope.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')

    $script:Headings = @(& (Get-Module Orchestrator) { Get-IssueHeadings })
    $script:Body = @(
        '**Goal**: The home page greets a visitor by name.'
        '**Description**: The greeting is fixed today.'
        '**Requirements**:'
        '1. Read the name from the query.'
        '2. Greet by full name.'
        '3. Keep the greeting of today without a name.'
        '**Acceptance Criteria**:'
        '- [ ] A request with a name gets a greeting with that name.'
        '- [x] A request without a name gets the greeting of today.'
        ''
        '<!-- AGENT-BRIEF:BEGIN -->'
        '- [ ] A request with a name gets a greeting with that name.'
        '<!-- AGENT-BRIEF:END -->'
    ) -join "`n"

    function Invoke-BodyRewrite {
        param($Changes, [int[]]$Answered = @(1))
        & (Get-Module Orchestrator) { param($b, $h, $c, $a) Get-BodyRewrite -Body $b -Headings $h -BodyChanges $c -Answered $a } $script:Body $script:Headings $Changes $Answered
    }

    function New-Change { param([int]$Question = 1, [string]$Old, [string]$New) [pscustomobject]@{ question = $Question; old = $Old; new = $New } }
}

Describe 'Decision: the body lines a decision rewrites' {
    It '<Case>' -ForEach @(
        @{
            Case     = 'a decision that overrides requirement 2 rewrites only requirement 2'
            Changes  = @(@{ Old = '2. Greet by full name.'; New = '2. Greet by first name.' })
            From     = '2. Greet by full name.'; To = '2. Greet by first name.'; Applied = 1
        }
        @{
            Case     = 'a ticked criterion line is replaced with its full new text'
            Changes  = @(@{ Old = '- [x] A request without a name gets the greeting of today.'; New = '- [ ] A request without a name gets an error.' })
            From     = '- [x] A request without a name gets the greeting of today.'; To = '- [ ] A request without a name gets an error.'; Applied = 1
        }
        @{
            Case     = 'an empty new removes the line'
            Changes  = @(@{ Old = "3. Keep the greeting of today without a name."; New = '' })
            From     = "3. Keep the greeting of today without a name.`n"; To = ''; Applied = 1
        }
        @{
            Case     = 'an old copied from the Goal line is skipped'
            Changes  = @(@{ Old = '**Goal**: The home page greets a visitor by name.'; New = '**Goal**: Greet everyone.' })
            Applied  = 0
        }
        @{
            Case     = 'an old copied from the Description line is skipped'
            Changes  = @(@{ Old = '**Description**: The greeting is fixed today.'; New = '**Description**: Changed.' })
            Applied  = 0
        }
        @{
            Case     = 'an old that matches no line is skipped'
            Changes  = @(@{ Old = '2. Greet by the full name.'; New = '2. Greet by first name.' })
            Applied  = 0
        }
        @{
            Case     = 'a change for a question not decided this round is skipped'
            Changes  = @(@{ Question = 2; Old = '2. Greet by full name.'; New = '2. Greet by first name.' })
            Applied  = 0
        }
        @{
            Case     = 'a new that spans lines is skipped: lines are never added'
            Changes  = @(@{ Old = '2. Greet by full name.'; New = "2. Greet by first name.`n4. And more." })
            Applied  = 0
        }
    ) {
        $changes = @($Changes | ForEach-Object { New-Change @_ })

        $result = Invoke-BodyRewrite -Changes $changes

        @($result.applied).Count | Should -Be $Applied
        @($result.unapplied).Count | Should -Be ($changes.Count - $Applied)
        $expected = if ($Applied) { $script:Body.Replace($From, $To) } else { $script:Body }
        $result.body | Should -BeExactly $expected
        # The look-alike line inside the Agent Brief is never touched.
        $result.body | Should -Match '(?m)^<!-- AGENT-BRIEF:BEGIN -->\n- \[ \] A request with a name gets a greeting with that name\.\n<!-- AGENT-BRIEF:END -->'
    }

    It 'leaves the body unchanged and applies nothing when body_changes is <Case>' -ForEach @(
        @{ Case = 'empty';   Changes = @() }
        @{ Case = 'missing'; Changes = $null }
    ) {
        $result = Invoke-BodyRewrite -Changes $Changes

        $result.body | Should -BeExactly $script:Body
        @($result.applied).Count | Should -Be 0
        @($result.unapplied).Count | Should -Be 0
    }

    It 'changes the criterion line, never its look-alike under the Agent Brief marker' {
        $old = '- [ ] A request with a name gets a greeting with that name.'

        $result = Invoke-BodyRewrite -Changes @(New-Change -Old $old -New '- [ ] A request with a first name gets a greeting with it.')

        @($result.applied).Count | Should -Be 1
        $lines = $result.body -split "`n"
        $lines[7] | Should -BeExactly '- [ ] A request with a first name gets a greeting with it.'
        $lines[11] | Should -BeExactly $old
    }

    It 'keeps the indentation of a nested item it rewrites' {
        $nested = $script:Body.Replace("1. Read the name from the query.`n", "1. Read the name from the query.`n   - from the name parameter`n")

        $result = & (Get-Module Orchestrator) { param($b, $h, $c) Get-BodyRewrite -Body $b -Headings $h -BodyChanges $c -Answered @(1) } `
            $nested $script:Headings @(New-Change -Old '   - from the name parameter' -New '   - from the first-name parameter')

        @($result.applied).Count | Should -Be 1
        $result.body | Should -BeExactly ($nested.Replace('   - from the name parameter', '   - from the first-name parameter'))
    }

    It 'keeps Windows line ends on every line, the rewritten one included' {
        $crlf = $script:Body -replace "`n", "`r`n"

        $result = & (Get-Module Orchestrator) { param($b, $h, $c) Get-BodyRewrite -Body $b -Headings $h -BodyChanges $c -Answered @(1) } `
            $crlf $script:Headings @(New-Change -Old '2. Greet by full name.' -New '2. Greet by first name.')

        $result.body | Should -BeExactly ($crlf.Replace('2. Greet by full name.', '2. Greet by first name.'))
    }
}

Describe 'Decision: the comment a body rewrite posts' {
    BeforeAll {
        $script:Open    = @([pscustomobject]@{ text = 'Greet by first name or full name?' })
        $script:Decided = @([pscustomobject]@{ text = 'Greet by first name or full name?'; decision = 'Greet by first name.' })
        function Get-RewriteComment { param($Applied) & (Get-Module Orchestrator) { param($a, $o, $d) Get-BodyRewriteComment -Applied $a -Open $o -Decided $d } $Applied $script:Open $script:Decided }
    }

    It 'is none when nothing applied' {
        Get-RewriteComment -Applied @() | Should -BeNullOrEmpty
    }

    It 'lists <Case> with the question and the decision' -ForEach @(
        @{ Case = 'old → new';     New = '2. Greet by first name.'; Arrow = '`` 2. Greet by full name. `` → `` 2. Greet by first name. ``' }
        @{ Case = 'old → removed'; New = '';                        Arrow = '`` 2. Greet by full name. `` → _removed_' }
    ) {
        $comment = Get-RewriteComment -Applied @([pscustomobject]@{ question = 1; old = '2. Greet by full name.'; new = $New })

        ($comment -split "`n")[0] | Should -BeExactly '🤖✏️ Requirements updated to match your decision:'
        $comment | Should -Match ([regex]::Escape($Arrow))
        $comment | Should -Match ([regex]::Escape('Decision: Greet by first name or full name? → Greet by first name.'))
    }
}
