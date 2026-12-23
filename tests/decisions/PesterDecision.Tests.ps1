#Requires -Version 7.0
<#
    Decision table — whether the full test run runs Pester, and the template record it
    decides by (.github/orchestrator/TemplateRecord.ps1, dot-sourced by test.ps1 and
    update.ps1). Each row hands the pure functions in-memory input — a record, the files a
    change touches, their blob ids, the lines git printed — and asserts what they produce.
    The decision is not in the module, so the table needs neither the module nor the fakes.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../../.github/orchestrator/TemplateRecord.ps1')

    $script:Owned  = @('AGENTS.md', '.github/orchestrator/', 'tests/journeys/')
    $script:Commit = 'abc1234' + ('0' * 33)
    $script:Record = [pscustomobject]@{
        Template = 'octo/template'; Commit = $script:Commit
        Files = @{ 'AGENTS.md' = 'a1'; '.github/orchestrator/test.ps1' = 't1'; 'tests/journeys/Build.Tests.ps1' = 'b1' }
    }
}

Describe 'Decision: whether the full test run runs Pester' {
    It '<Case>: Run <Run>, <Reason>' -ForEach @(
        @{ Case = 'the owner asks for it'; Full = $true; UseRecord = $true; Base = $true; Touched = @('src/main.py'); Blobs = @{}
           Run = $true; Reason = 'requested' }
        @{ Case = 'the owner asks for it in the template itself'; Full = $true; UseRecord = $false; Base = $false; Touched = @(); Blobs = @{}
           Run = $true; Reason = 'requested' }
        @{ Case = 'the template itself, or a project set up before #639';Full = $false; UseRecord = $false; Base = $true; Touched = @('src/main.py'); Blobs = @{}
           Run = $true; Reason = 'no template record' }
        @{ Case = 'the base cannot be resolved'; Full = $false; UseRecord = $true; Base = $false; Touched = @(); Blobs = @{}
           Run = $true; Reason = 'no base ref' }
        @{ Case = 'a change under src/ and tests/app/ only'; Full = $false; UseRecord = $true; Base = $true; Touched = @('src/main.py', 'tests/app/test_main.py', '.github/template-record.json'); Blobs = @{}
           Run = $false; Reason = 'no template file touched' }
        @{ Case = 'an edited template-owned file'; Full = $false; UseRecord = $true; Base = $true; Touched = @('src/main.py', '.github/orchestrator/test.ps1'); Blobs = @{ '.github/orchestrator/test.ps1' = 't2' }
           Run = $true; Reason = 'template files differ from abc1234: .github/orchestrator/test.ps1' }
        @{ Case = 'a file added under a template-owned folder'; Full = $false; UseRecord = $true; Base = $true; Touched = @('tests/journeys/New.Tests.ps1'); Blobs = @{ 'tests/journeys/New.Tests.ps1' = 'n1' }
           Run = $true; Reason = 'template files differ from abc1234: tests/journeys/New.Tests.ps1' }
        @{ Case = 'a template-owned file removed'; Full = $false; UseRecord = $true; Base = $true; Touched = @('tests/journeys/Build.Tests.ps1'); Blobs = @{}
           Run = $true; Reason = 'template files differ from abc1234: tests/journeys/Build.Tests.ps1' }
        @{ Case = 'two differing files, named in order'; Full = $false; UseRecord = $true; Base = $true; Touched = @('tests/journeys/Build.Tests.ps1', 'AGENTS.md'); Blobs = @{ 'AGENTS.md' = 'a2' }
           Run = $true; Reason = 'template files differ from abc1234: AGENTS.md, tests/journeys/Build.Tests.ps1' }
        @{ Case = 'the template update: every touched template file equals the record'; Full = $false; UseRecord = $true; Base = $true
           Touched = @('AGENTS.md', '.github/orchestrator/test.ps1', '.github/template-record.json'); Blobs = @{ 'AGENTS.md' = 'a1'; '.github/orchestrator/test.ps1' = 't1' }
           Run = $false; Reason = 'template files match abc1234' }
        @{ Case = 'an edited template file whose content is restored'; Full = $false; UseRecord = $true; Base = $true; Touched = @('AGENTS.md'); Blobs = @{ 'AGENTS.md' = 'a1' }
           Run = $false; Reason = 'template files match abc1234' }
    ) {
        $record = if ($UseRecord) { $script:Record } else { $null }
        $decision = Get-PesterDecision -Full:$Full -Record $record -BaseResolved $Base -Touched $Touched -Owned $script:Owned -TreeBlobs $Blobs
        $decision.Run | Should -Be $Run
        $decision.Reason | Should -Be $Reason
    }
}

Describe 'Decision: whether a path is template-owned' {
    It '<Path> is owned: <Owned>' -ForEach @(
        @{ Path = 'AGENTS.md'; Owned = $true }
        @{ Path = '.github/orchestrator/lib/Config.ps1'; Owned = $true }
        @{ Path = '.github/orchestrator'; Owned = $false }
        @{ Path = 'agents.md'; Owned = $false }
        @{ Path = 'AGENTS.md.bak'; Owned = $false }
        @{ Path = '.github/template-record.json'; Owned = $false }
        @{ Path = ''; Owned = $false }
    ) {
        Test-TemplateOwnedPath -Path $Path -Owned $script:Owned | Should -Be $Owned
    }
}

Describe 'Decision: the template record' {
    It 'is built from the lines git ls-tree -r printed, blobs only, in their order' {
        $lines = @(
            "100644 blob 1111111111111111111111111111111111111111`tAGENTS.md"
            "100755 blob 2222222222222222222222222222222222222222`t.github/orchestrator/test.ps1"
            "160000 commit 3333333333333333333333333333333333333333`ttests/journeys/vendored"
            ''
        )
        $record = ConvertTo-TemplateRecord -Template 'octo/template' -Commit $script:Commit -TreeLines $lines
        @($record.Keys) | Should -Be @('template', 'commit', 'files')
        $record.template | Should -Be 'octo/template'
        $record.commit | Should -Be $script:Commit
        @($record.files.Keys) | Should -Be @('AGENTS.md', '.github/orchestrator/test.ps1')
        $record.files['.github/orchestrator/test.ps1'] | Should -Be '2222222222222222222222222222222222222222'
    }

    It 'reads back the record it writes' {
        $json = ConvertTo-TemplateRecord -Template 'octo/template' -Commit $script:Commit -TreeLines @("100644 blob 1111111111111111111111111111111111111111`tAGENTS.md") | ConvertTo-Json -Depth 4
        $read = Read-TemplateRecord -Text $json
        $read.Template | Should -Be 'octo/template'
        $read.Commit | Should -Be $script:Commit
        $read.Files['AGENTS.md'] | Should -Be '1111111111111111111111111111111111111111'
    }

    It 'a record that is <Case> is no record' -ForEach @(
        @{ Case = 'absent'; Text = '' }
        @{ Case = 'not JSON'; Text = '{ "commit": ' }
        @{ Case = 'a JSON list'; Text = '[1, 2]' }
        @{ Case = 'without a commit'; Text = '{ "template": "octo/t", "files": {} }' }
        @{ Case = 'with a commit that is no sha'; Text = '{ "template": "octo/t", "commit": "main", "files": {} }' }
        @{ Case = 'without files'; Text = '{ "template": "octo/t", "commit": "' + ('a' * 40) + '" }' }
    ) {
        Read-TemplateRecord -Text $Text | Should -BeNullOrEmpty
    }
}

Describe 'Decision: the template commit a branch took, for -RecordOnly' {
    It '<Case> gives <Expect>' -ForEach @(
        @{ Case = 'the update commit on the branch'; Subjects = @('chore(template): take agentic-sdlc at abc1234'); Expect = 'abc1234' }
        @{ Case = 'the newest update commit, under a person''s commit'; Subjects = @('chore(template): record the template commit taken', 'chore(template): take agentic-sdlc at abc1234', 'chore(template): take agentic-sdlc at 1111111'); Expect = 'abc1234' }
        @{ Case = 'a squash-merged update commit'; Subjects = @('feat(#3): a change (#4)', 'chore(template): take agentic-sdlc at abc1234 (#2)'); Expect = 'abc1234' }
        @{ Case = 'the update commit naming a version'; Subjects = @('chore(template): take acme v1.0.0 at abc1234'); Expect = 'abc1234' }
        @{ Case = 'a squash-merged update commit naming a version'; Subjects = @('chore(template): take acme v1.0.0 at abc1234 (#12)'); Expect = 'abc1234' }
        @{ Case = 'no update commit'; Subjects = @('feat(#3): a change', 'chore: the project is its own'); Expect = $null }
        @{ Case = 'an update subject without a sha'; Subjects = @('chore(template): take agentic-sdlc at main'); Expect = $null }
        @{ Case = 'no commit'; Subjects = @(); Expect = $null }
    ) {
        Get-TakenTemplateCommit -Subjects $Subjects -Prefix 'chore(template): take ' | Should -Be $Expect
    }
}

Describe 'Decision: the base a change is compared with' {
    It '<Case> gives <Expect>' -ForEach @(
        @{ Case = 'origin/HEAD naming main'; Lines = @('refs/remotes/origin/main'); Expect = 'origin/main' }
        @{ Case = 'origin/HEAD naming a branch with a slash'; Lines = @('refs/remotes/origin/release/v2'); Expect = 'origin/release/v2' }
        @{ Case = 'no origin/HEAD'; Lines = @(); Expect = $null }
        @{ Case = 'a symref outside origin'; Lines = @('refs/remotes/upstream/main'); Expect = $null }
    ) {
        Get-OriginBaseRef -SymrefLines $Lines | Should -Be $Expect
    }
}
