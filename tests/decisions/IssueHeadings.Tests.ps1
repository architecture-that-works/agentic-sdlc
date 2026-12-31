#Requires -Version 7.0
<#
    Decision table — the headings an issue template gives every issue, and how each
    section is written (its style), read by Get-IssueHeadings from
    .github/ISSUE_TEMPLATE/issue.md: refine's body check and the epic's child issues
    take them from there. One row per template; each row writes the template into a
    temporary repository and asserts the headings in order, or the error that names the
    file. Then refine's heading gate, Add-MissingIssueHeadings: one row per body, the
    body it comes back as. Last, Get-IssueSectionLines: one row per body, the line range
    of each list section, and Get-IssueCriteria: the checkbox items of its criteria. All are private, so each row calls them in the module's scope.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')

    function New-TemplateRoot {
        param($Template)
        $root = Join-Path ([System.IO.Path]::GetTempPath()) "headings-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $root '.github/ISSUE_TEMPLATE')
        if ($null -ne $Template) { Set-Content -LiteralPath (Join-Path $root '.github/ISSUE_TEMPLATE/issue.md') -Value $Template -Encoding utf8NoBOM -NoNewline }
        return $root
    }

    function Get-Headings { param([string]$Root) & (Get-Module Orchestrator) { param($r) if ($r) { Get-IssueHeadings -Root $r } else { Get-IssueHeadings } } $Root }
}

Describe 'Decision: the issue template''s headings' {
    AfterEach { if ($script:root) { Remove-Item -LiteralPath $script:root -Recurse -Force -ErrorAction SilentlyContinue } }

    It '<Case>' -ForEach @(
        @{
            Case     = 'front matter is skipped; each style is read from the line after the heading'
            Template = "---`nname: Change`nabout: x`n---`n`n**Goal**: One sentence.`n**Steps**:`n1. First.`n**Done when**:`n- [ ] Checked.`n**Notes**:`n- a note`n"
            Expected = 'Goal=inline; Steps=numbered; Done when=checkbox; Notes=bullet'
        }
        @{
            Case     = 'a template without front matter is read whole'
            Template = "**Goal**: One sentence.`n**Description**: Why.`n"
            Expected = 'Goal=inline; Description=inline'
        }
        @{
            Case     = 'a heading with neither text nor a list under it is inline'
            Template = "**Goal**:`n**Description**: Why.`n"
            Expected = 'Goal=inline; Description=inline'
        }
        @{
            Case     = 'a ticked checkbox and Windows line ends still read as a checkbox'
            Template = "**Goal**: x`r`n**Acceptance Criteria**:`r`n- [x] done`r`n"
            Expected = 'Goal=inline; Acceptance Criteria=checkbox'
        }
    ) {
        $script:root = New-TemplateRoot -Template $Template

        $headings = @(Get-Headings -Root $script:root)

        (($headings | ForEach-Object { "$($_.Name)=$($_.Style)" }) -join '; ') | Should -Be $Expected
    }

    It 'stops, naming the file, when <Case>' -ForEach @(
        @{ Case = 'the template is missing';        Template = $null;                         Message = '*issue template .github/ISSUE_TEMPLATE/issue.md is missing*' }
        @{ Case = 'the template holds no heading';  Template = "---`nname: x`n---`nJust prose.`n"; Message = '*issue template .github/ISSUE_TEMPLATE/issue.md holds no heading*' }
    ) {
        $script:root = New-TemplateRoot -Template $Template

        { Get-Headings -Root $script:root } | Should -Throw $Message
    }

    It 'this repository''s template asks for a goal, a description, numbered requirements and checkbox criteria' {
        $script:root = $null

        $headings = @(Get-Headings)

        (($headings | ForEach-Object { "$($_.Name)=$($_.Style)" }) -join '; ') |
            Should -Be 'Goal=inline; Description=inline; Requirements=numbered; Acceptance Criteria=checkbox'
    }
}

Describe 'Decision: the template headings refine adds to a body' {
    BeforeAll {
        $script:Gate = @(
            [pscustomobject]@{ Name = 'Goal';                Style = 'inline' }
            [pscustomobject]@{ Name = 'Requirements';        Style = 'numbered' }
            [pscustomobject]@{ Name = 'Acceptance Criteria'; Style = 'checkbox' }
            [pscustomobject]@{ Name = 'Notes';               Style = 'bullet' }
        )
    }

    It '<Case>' -ForEach @(
        @{
            Case     = 'a body with every heading comes back unchanged'
            Body     = "**Goal**: Greet.`n**Requirements**:`n1. Read the name.`n**Acceptance Criteria**:`n- [ ] Greets.`n**Notes**:`n- none"
            Expected = "**Goal**: Greet.`n**Requirements**:`n1. Read the name.`n**Acceptance Criteria**:`n- [ ] Greets.`n**Notes**:`n- none"
        }
        @{
            Case     = 'one line of prose keeps its words and gets every heading after it, in template order and style'
            Body     = 'Visitors want a greeting.'
            Expected = "Visitors want a greeting.`n**Goal**: _(not yet stated)_`n**Requirements**:`n1. _(not yet stated)_`n**Acceptance Criteria**:`n- [ ] _(not yet stated)_`n**Notes**:`n- _(not yet stated)_"
        }
        @{
            Case     = 'a missing heading goes before the next heading the body has'
            Body     = "**Goal**: Greet.`n**Acceptance Criteria**:`n- [ ] Greets.`n**Notes**:`n- none"
            Expected = "**Goal**: Greet.`n**Requirements**:`n1. _(not yet stated)_`n**Acceptance Criteria**:`n- [ ] Greets.`n**Notes**:`n- none"
        }
        @{
            Case     = 'a missing last heading goes after the body'
            Body     = "**Goal**: Greet.`n**Requirements**:`n1. Read.`n**Acceptance Criteria**:`n- [ ] Greets.`n"
            Expected = "**Goal**: Greet.`n**Requirements**:`n1. Read.`n**Acceptance Criteria**:`n- [ ] Greets.`n**Notes**:`n- _(not yet stated)_"
        }
        @{
            Case     = 'headings go above the sections the orchestrator wrote, never below them'
            Body     = "Visitors want a greeting.`n<!-- AGENT-STATE:BEGIN -->`n{}`n<!-- AGENT-STATE:END -->"
            Expected = "Visitors want a greeting.`n**Goal**: _(not yet stated)_`n**Requirements**:`n1. _(not yet stated)_`n**Acceptance Criteria**:`n- [ ] _(not yet stated)_`n**Notes**:`n- _(not yet stated)_`n<!-- AGENT-STATE:BEGIN -->`n{}`n<!-- AGENT-STATE:END -->"
        }
        @{
            Case     = 'an empty body gets every heading'
            Body     = ''
            Expected = "**Goal**: _(not yet stated)_`n**Requirements**:`n1. _(not yet stated)_`n**Acceptance Criteria**:`n- [ ] _(not yet stated)_`n**Notes**:`n- _(not yet stated)_"
        }
    ) {
        $result = & (Get-Module Orchestrator) { param($b, $h) Add-MissingIssueHeadings -Body $b -Headings $h } $Body $script:Gate

        $result | Should -Be $Expected
    }
}

Describe 'Decision: where each list section of a body sits' {
    BeforeAll {
        $script:Sections = @(
            [pscustomobject]@{ Name = 'Goal';                Style = 'inline' }
            [pscustomobject]@{ Name = 'Description';         Style = 'inline' }
            [pscustomobject]@{ Name = 'Requirements';        Style = 'numbered' }
            [pscustomobject]@{ Name = 'Acceptance Criteria'; Style = 'checkbox' }
        )
    }

    It '<Case>' -ForEach @(
        @{
            Case     = 'list sections get their item lines and inline ones none; a range stops at the next heading'
            Body     = "**Goal**: Greet.`n**Description**: Why.`n**Requirements**:`n1. Read.`n2. Greet.`n**Acceptance Criteria**:`n- [ ] Greets."
            Expected = 'Requirements=3..4; Acceptance Criteria=6..6'
        }
        @{
            Case     = 'a range stops at the first section the orchestrator wrote'
            Body     = "**Goal**: Greet.`n**Acceptance Criteria**:`n- [ ] Greets.`n`n<!-- AGENT-BRIEF:BEGIN -->`n- [ ] Greets.`n<!-- AGENT-BRIEF:END -->"
            Expected = 'Acceptance Criteria=2..3'
        }
        @{
            Case     = 'a missing heading gets no range, and one only inside an orchestrator section is missing'
            Body     = "**Goal**: Greet.`n**Requirements**:`n1. Read.`n<!-- PLAN:BEGIN -->`n**Acceptance Criteria**:`n- [ ] x`n<!-- PLAN:END -->"
            Expected = 'Requirements=2..2'
        }
        @{
            Case     = 'Windows line ends keep the same line numbers'
            Body     = "**Goal**: Greet.`r`n**Requirements**:`r`n1. Read.`r`n**Acceptance Criteria**:`r`n- [ ] x`r`n"
            Expected = 'Requirements=2..2; Acceptance Criteria=4..5'
        }
    ) {
        $ranges = @(& (Get-Module Orchestrator) { param($b, $h) Get-IssueSectionLines -Body $b -Headings $h } $Body $script:Sections)

        (($ranges | ForEach-Object { "$($_.Name)=$($_.Start)..$($_.End)" }) -join '; ') | Should -Be $Expected
    }
}

Describe 'Decision: the acceptance criteria of an issue body' {
    It '<Case>' -ForEach @(
        @{ Case = 'each checkbox item, ticked or not, a wrapped one joined'; Expect = @('It greets', 'It logs every visit')
           Body = "**Requirements**:`n1. Greet`n**Acceptance Criteria**:`n- [ ] It greets`n- [x] It logs`n  every visit`n`n<!-- AGENT-STATE:BEGIN -->`n- [ ] not a criterion" }
        @{ Case = 'none when the section has no checkbox'; Expect = @(); Body = "**Acceptance Criteria**:`nIt greets" }
        @{ Case = 'none when only the placeholder stands there'; Expect = @(); Body = "**Acceptance Criteria**:`n- [ ] _(not yet stated)_" }
        @{ Case = 'none when the body has no such section'; Expect = @(); Body = "Please greet.`n- [ ] a task" }
    ) {
        & (Get-Module Orchestrator) { param($b) Get-IssueCriteria -Body $b -Headings (Get-IssueHeadings) } $Body | Should -Be $Expect
    }
}
