#Requires -Version 7.0
<#
    Decision table — check-label-set.ps1: no template-owned skill, workflow or script names
    a label outside the state labels (#642). A row per label-naming form (a gh label flag,
    the label: search qualifier, a workflow comparison) and per skipped form (a value that
    is not a literal, a comment, a file the check never reads). Each row writes its files
    into a temporary repository whose update.ps1 lists the template-owned paths, runs the
    check, and asserts the exit code and the file:line naming the label. The label set is
    read from Get-StateLabelTable; no row copies it.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
    $script:Check = 'check-label-set.ps1'
    $script:ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).ProviderPath
    $owned = "'.agents/skills/'`n    '.github/orchestrator/'`n    '.github/checks/'`n    '.github/workflows/'`n    'tests/decisions/'"
    $script:Base = @{
        '.github/orchestrator/TemplateRecord.ps1' = Get-Content -LiteralPath (Join-Path $script:ProjectRoot '.github/orchestrator/TemplateRecord.ps1') -Raw
        '.github/orchestrator/update.ps1'         = "#Requires -Version 7.0`n`$TemplateOwnedPaths = @(`n    $owned`n)`n"
    }
    # The update.ps1 of a row that also lists .github/dependabot.yml as template-owned.
    $script:OwnsDependabot = "#Requires -Version 7.0`n`$TemplateOwnedPaths = @(`n    $owned`n    '.github/dependabot.yml'`n)`n"
}

Describe 'Decision: check-label-set' {
    AfterEach { Remove-CheckRepo $script:root }

    It '<Case> — exit <Exit>' -ForEach @(
        # The forms that name a label outside the set.
        @{ Case = 'a skill line that adds reverted'; Exit = 1; Line = ".agents/skills/ship/EXAMPLES.md:2: 'reverted' is not a state label"
           Files = @{ '.agents/skills/ship/EXAMPLES.md' = "# Ship`ngh pr edit 55 --add-label `"reverted`"`n" } }
        @{ Case = 'a skill line that lists by --label architecture'; Exit = 1; Line = ".agents/skills/architect/SKILL.md:2: 'architecture' is not a state label"
           Files = @{ '.agents/skills/architect/SKILL.md' = "# Architect`ngh issue list --label architecture --json number`n" } }
        @{ Case = 'a comma list in --remove-label in a script'; Exit = 1; Line = ".github/orchestrator/lib/Labels.ps1:2: 'bug' is not a state label"
           Files = @{ '.github/orchestrator/lib/Labels.ps1' = "#Requires -Version 7.0`ngh pr edit 5 --remove-label bug,agent:backlog`n" } }
        @{ Case = 'a bare label: search qualifier'; Exit = 1; Line = ".agents/skills/plan/SKILL.md:2: 'enhancement' is not a state label"
           Files = @{ '.agents/skills/plan/SKILL.md' = "# Plan`ngh issue list --search `"label:enhancement is:open`"`n" } }
        @{ Case = 'a quoted label: search qualifier'; Exit = 1; Line = ".agents/skills/plan/SKILL.md:2: 'help wanted' is not a state label"
           Files = @{ '.agents/skills/plan/SKILL.md' = "# Plan`ngh issue list --search 'label:`"help wanted`"'`n" } }
        @{ Case = 'a workflow that compares the label name with planning'; Exit = 1; Line = ".github/workflows/orchestrator.yml:3: 'planning' is not a state label"
           Files = @{ '.github/workflows/orchestrator.yml' = "jobs:`n  run:`n    if: github.event.label.name == 'planning'`n" } }
        @{ Case = 'a workflow that looks for bug among the issue''s labels'; Exit = 1; Line = ".github/workflows/ci.yml:3: 'bug' is not a state label"
           Files = @{ '.github/workflows/ci.yml' = "jobs:`n  run:`n    if: contains(github.event.issue.labels.*.name, 'bug')`n" } }
        # The forms that pass.
        @{ Case = 'a state label added'; Exit = 0
           Files = @{ '.agents/skills/ship/SKILL.md' = "# Ship`ngh pr edit 55 --add-label agent:backlog`n" } }
        @{ Case = 'a workflow that compares the label name with a state label'; Exit = 0
           Files = @{ '.github/workflows/orchestrator.yml' = "jobs:`n  run:`n    if: github.event.label.name == 'agent:backlog'`n" } }
        @{ Case = 'values that are not literals: a $variable, a (subexpression), a <placeholder>'; Exit = 0
           Files = @{ '.agents/skills/implement/REFERENCE.md' = "# Implement`ngh pr edit 5 --add-label `$label`ngh pr edit 5 --add-label (Get-OutcomeLabel `$Verdict)`ngh issue list --label <name>`ngh issue list --search `"label:`${{ inputs.label }}`"`n" } }
        @{ Case = 'a stray label in a script''s comment line and comment block'; Exit = 0
           Files = @{ '.github/orchestrator/lib/Labels.ps1' = "#Requires -Version 7.0`n# never gh pr edit --add-label reverted`n<#`n  gh issue list --label architecture`n#>`n" } }
        @{ Case = 'a stray label in a file the project added'; Exit = 0
           Files = @{ 'docs/guide.md' = "gh pr edit 5 --add-label reverted`n"; 'scripts/tidy.ps1' = "gh pr edit 5 --add-label docs`n" } }
        @{ Case = 'a stray label in a template-owned file under tests/'; Exit = 0
           Files = @{ 'tests/decisions/Fake.Tests.ps1' = "#Requires -Version 7.0`ngh issue edit 5 --add-label bug`n" } }
        @{ Case = 'a Dependabot configuration with its own labels, even listed as template-owned'; Exit = 0; OwnsDependabot = $true
           Files = @{ '.github/dependabot.yml' = "updates:`n  - package-ecosystem: docker`n    commit-message: { prefix: `"--label docker`" }`n" } }
    ) {
        $owner = if ($OwnsDependabot) { @{ '.github/orchestrator/update.ps1' = $script:OwnsDependabot } } else { @{} }
        $script:root = New-CheckRepo -Check $script:Check -Files $script:Base, $owner, $Files

        $run = Invoke-CheckScript -Root $script:root -Check $script:Check

        $run.Exit | Should -Be $Exit -Because $run.Output
        if ($Line) { $run.Output | Should -Match ([regex]::Escape($Line)) }
        if ($Exit -eq 1) { @($run.Lines | Where-Object { $_ -match "^❌ .+:\d+: '" }) | Should -HaveCount 1 -Because $run.Output }
    }

    It 'fails when update.ps1, the template-owned list, is missing' {
        $script:root = New-CheckRepo -Check $script:Check -Files $script:Base, @{ '.github/orchestrator/update.ps1' = $null }

        $run = Invoke-CheckScript -Root $script:root -Check $script:Check

        $run.Exit | Should -Be 1
        $run.Output | Should -Match 'update\.ps1 not found'
    }

    It 'passes on the template as shipped' {
        $script:root = $null
        $run = Invoke-CheckScript -Root $script:ProjectRoot -Check $script:Check

        $run.Exit | Should -Be 0 -Because $run.Output
    }
}
