#Requires -Version 7.0
<#
    Decision table — start.ps1 before it creates anything: a row per stop. The
    .env of the repository it runs in names a board for new projects by both
    KANBAN_PROJECT_NUMBER and KANBAN_PROJECT_OWNER or by neither, never by one, and a named
    board belongs to the new repository's owner ('@me' read as the login). The
    template is the repository the Command runs in when it is a template repository,
    else the template it was created from; the new repository is <owner>/<name>, the owner defaulting to the login, and
    that owner must be an organization or the login itself, its account type readable, and
    your login — the creator, made a direct collaborator later — must be readable. Each
    row runs the Command in-process on the fake GitHub and asserts exit 1, the line that
    says which stop it was, no change on the fake GitHub, no folder, and no generate call (one, refused, when GitHub refuses the owner).
    The run that goes on is the start journey (tests/journeys/Commands.Tests.ps1).

    Second table: the origin of a clone resumed with -Resume, a row per accepted
    address form and per refused class. The clone's .env is a folder, so an accepted
    run stops at step 2 (settings file), before setup, commit and push: no row
    contacts github.com.

    Then two pure decisions: which board a .env names, by the owner's account type when it
    names none, and which secrets the finished start asks for — the board token only for a
    board a user owns (#721).
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
    $script:Start = Join-Path $PSScriptRoot '../../.github/orchestrator/start.ps1'
}

Describe 'Decision: start stops before it creates anything' {
    AfterEach { Stop-Journey $script:repo }

    It '<Case> — stops with "<Says>"' -ForEach @(
        @{ Case = 'the name is taken'; Says = 'acme-org/acme already exists'
           Owner = 'acme-org'; Template = @{ is_template = $true }; Others = @{ 'acme-org/acme' = @{} } }
        @{ Case = 'the owner given is another person''s user account'; Says = 'someone is another person''s user account'
           Owner = 'someone'; OwnerType = 'User'; Template = @{ is_template = $true }; Others = @{} }
        @{ Case = 'the owner''s account type cannot be read'; Says = 'Could not read what kind of account acme-org is (gh api users/acme-org)'
           Owner = 'acme-org'; OwnerType = ''; Template = @{ is_template = $true }; Others = @{} }
        @{ Case = 'the repository it runs in is no template and was created from none'; Says = 'octo/sandbox is not a template repository'
           Template = @{ is_template = $false }; Others = @{} }
        @{ Case = 'the template it was created from is no longer a template repository'; Says = 'octo/template is not a template repository'
           Template = @{ is_template = $false; template_repository = [ordered]@{ name = 'template'; full_name = 'octo/template' } }
           Others = @{ 'octo/template' = @{ is_template = $false } } }
        @{ Case = 'GitHub refuses to create under the owner'; Says = 'Could not create acme-org/acme from'
           Owner = 'acme-org'; Generates = $true; Template = @{ is_template = $true }; Others = @{} }
        @{ Case = 'your login, the creator start makes a direct collaborator, cannot be read'; Says = 'Could not read your GitHub login (gh api user)'
           Owner = 'acme-org'; NoLogin = $true; Template = @{ is_template = $true }; Others = @{} }
    ) {
        $script:repo = Start-Journey -Name "Decision: start — $Case"
        foreach ($k in $Template.Keys) { $global:FakeGitHub.RepoSettings[$k] = $Template[$k] }
        foreach ($slug in $Others.Keys) { $null = Add-FakeRepository -Slug $slug -Settings $Others[$slug] }
        if ($null -ne $OwnerType) { $global:FakeGitHub.OwnerTypes[$Owner] = $OwnerType }
        if ($NoLogin) { $global:FakeGitHub.Login = '' }
        $folder = Join-Path $script:repo.Root 'acme'

        $global:LASTEXITCODE = 0
        $given = if ($Owner) { @{ Owner = $Owner } } else { @{} }
        $lines = & $script:Start -Name acme @given -Description 'Acme' -Path $folder -Root $script:repo.Work *>&1
        $exit = $LASTEXITCODE
        $output = @($lines | ForEach-Object { "$_" }) -join "`n"

        $exit | Should -Be 1 -Because $output
        $output | Should -Match ([regex]::Escape($Says))
        $global:FakeGitHub.Changes | Should -BeNullOrEmpty
        @($global:FakeGitHub.Calls | Where-Object { $_ -like '*/generate*' }) | Should -HaveCount $(if ($Generates) { 1 } else { 0 })
        $global:FakeGitHub.Repos.Contains('acme-org/acme') | Should -Be ($Others.Contains('acme-org/acme'))
        $global:FakeGitHub.Repos.Contains('owner/acme') | Should -BeFalse
        Test-Path -LiteralPath $folder | Should -BeFalse
        Assert-FakeGitHubClean
    }

    It 'stops when the .env it runs in <Case>' -ForEach @(
        @{ Case = 'sets only KANBAN_PROJECT_NUMBER'; Env = "KANBAN_PROJECT_NUMBER=5`nKANBAN_PROJECT_OWNER=`n"
           Owner = 'acme-org'; Says = @('KANBAN_PROJECT_NUMBER is set in', 'set both to start every new project on that board') }
        @{ Case = 'sets only KANBAN_PROJECT_OWNER'; Env = "KANBAN_PROJECT_OWNER=acme-org`n"
           Owner = 'acme-org'; Says = @('KANBAN_PROJECT_OWNER is set in', 'set both to start every new project on that board') }
        @{ Case = 'names another account''s board for an organization''s project'; Env = "KANBAN_PROJECT_NUMBER=5`nKANBAN_PROJECT_OWNER=other-org`n"
           Owner = 'acme-org'; Says = @('names a board of other-org', 'the new repository belongs to acme-org') }
        @{ Case = 'names an organization''s board for a project on the login''s own account'; Env = "KANBAN_PROJECT_NUMBER=5`nKANBAN_PROJECT_OWNER=acme-org`n"
           Owner = ''; Says = @('names a board of acme-org', 'the new repository belongs to owner') }
        @{ Case = 'names the board of @me, the login, for an organization''s project'; Env = "KANBAN_PROJECT_NUMBER=5`nKANBAN_PROJECT_OWNER=@me`n"
           Owner = 'acme-org'; Says = @('names a board of owner', 'the new repository belongs to acme-org') }
        @{ Case = 'names another account''s board, with -Resume'; Env = "KANBAN_PROJECT_NUMBER=5`nKANBAN_PROJECT_OWNER=other-org`n"
           Owner = 'acme-org'; Resume = $true; Says = @('names a board of other-org', 'the new repository belongs to acme-org') }
    ) {
        $script:repo = Start-Journey -Name "Decision: start — the .env $Case"
        $global:FakeGitHub.RepoSettings['is_template'] = $true
        [System.IO.File]::WriteAllText((Join-Path $script:repo.Work '.env'), $Env)
        $folder = Join-Path $script:repo.Root 'acme'
        if ($Resume) {
            $null = Add-FakeRepository -Slug 'acme-org/acme' -Remote $script:repo.Remote -Settings @{
                clone_url = $script:repo.Remote; template_repository = [ordered]@{ full_name = $global:FakeGitHub.Repo }
            }
        }

        $global:LASTEXITCODE = 0
        $lines = & $script:Start -Name acme -Owner $Owner -Path $folder -Root $script:repo.Work -Resume:([bool]$Resume) *>&1
        $exit = $LASTEXITCODE
        $output = @($lines | ForEach-Object { "$_" }) -join "`n"

        $exit | Should -Be 1 -Because $output
        foreach ($part in $Says) { $output | Should -Match ([regex]::Escape($part)) }
        $global:FakeGitHub.Changes | Should -BeNullOrEmpty
        @($global:FakeGitHub.Calls | Where-Object { $_ -like '*/generate*' }) | Should -HaveCount 0
        Test-Path -LiteralPath $folder | Should -BeFalse
        Assert-FakeGitHubClean
    }

    It 'stops when the folder is not empty, before it reads anything' {
        $script:repo = Start-Journey -Name 'Decision: start — the folder is not empty'
        $global:FakeGitHub.RepoSettings['is_template'] = $true
        $folder = Join-Path $script:repo.Root 'acme'
        $null = New-Item -ItemType File -Force -Path (Join-Path $folder 'notes.txt')

        $global:LASTEXITCODE = 0
        $lines = & $script:Start -Name acme -Path $folder -Root $script:repo.Work *>&1
        $exit = $LASTEXITCODE

        $exit | Should -Be 1
        (@($lines | ForEach-Object { "$_" }) -join "`n") | Should -Match 'is not empty'
        $global:FakeGitHub.Calls | Should -BeNullOrEmpty
    }
}

Describe 'Decision: start -Resume accepts a clone by its origin' {
    AfterEach { Stop-Journey $script:repo }

    It '<Case> — origin "<Origin>"' -ForEach @(
        @{ Case = 'HTTPS'; Accepted = $true; Origin = 'https://github.com/acme-org/acme.git' }
        @{ Case = 'HTTPS without .git'; Accepted = $true; Origin = 'https://github.com/acme-org/acme' }
        @{ Case = 'SSH, scp form'; Accepted = $true; Origin = 'git@github.com:acme-org/acme.git' }
        @{ Case = 'SSH, scp form without .git'; Accepted = $true; Origin = 'git@github.com:acme-org/acme' }
        @{ Case = 'SSH URL'; Accepted = $true; Origin = 'ssh://git@github.com/acme-org/acme.git' }
        @{ Case = 'SSH URL without .git'; Accepted = $true; Origin = 'ssh://git@github.com/acme-org/acme' }
        @{ Case = 'another letter case'; Accepted = $true; Origin = 'git@github.com:Acme-Org/ACME.git' }
        @{ Case = 'another repository'; Accepted = $false; Origin = 'git@github.com:acme-org/other.git' }
        @{ Case = 'another host'; Accepted = $false; Origin = 'git@gitlab.com:acme-org/acme.git' }
        @{ Case = 'a longer path ending in the same owner/name'; Accepted = $false; Origin = 'https://github.com/x/acme-org/acme.git' }
        @{ Case = 'no origin'; Accepted = $false; Origin = '' }
    ) {
        $script:repo = Start-Journey -Name "Decision: start -Resume — $Case"
        $global:FakeGitHub.RepoSettings['is_template'] = $true
        $remote = New-GeneratedRemote -From $script:repo.Remote -Branch 'main' -Into (Join-Path $script:repo.Root 'acme.git')
        $null = Add-FakeRepository -Slug 'acme-org/acme' -Remote $remote -Settings @{
            clone_url           = 'https://github.com/acme-org/acme.git'
            template_repository = [ordered]@{ full_name = $global:FakeGitHub.Repo }
        }
        [System.IO.File]::WriteAllText((Join-Path $script:repo.Work '.env'), "KANBAN_PROJECT_NUMBER=5`nKANBAN_PROJECT_OWNER=acme-org`n")
        $folder = Join-Path $script:repo.Root 'acme'
        $null = git init --quiet $folder
        if ($Origin) { git -C $folder remote add origin $Origin }
        # A folder where the settings file goes: step 2 fails, so nothing is pushed.
        $null = New-Item -ItemType Directory -Path (Join-Path $folder '.env')

        $global:LASTEXITCODE = 0
        $lines = & $script:Start -Name acme -Owner acme-org -Path $folder -Root $script:repo.Work -Resume *>&1
        $exit = $LASTEXITCODE
        $output = @($lines | ForEach-Object { "$_" }) -join "`n"

        $exit | Should -Be 1 -Because $output
        if ($Accepted) {
            $output | Should -Match ([regex]::Escape('Step 2 (settings file) failed'))
            $output | Should -Not -Match 'is not a clone of'
        } else {
            $output | Should -Match ([regex]::Escape("Step 1 (clone) failed: $folder is not a clone of acme-org/acme (its origin is '$Origin', not 'https://github.com/acme-org/acme.git')"))
        }
        $output | Should -Match ([regex]::Escape('Finish the job with: pwsh -NoProfile -File .github/orchestrator/start.ps1 -Name acme -Owner acme-org'))
        "$(git -C $folder remote get-url origin 2>$null)" | Should -BeExactly $Origin
        $global:FakeGitHub.Changes | Should -BeNullOrEmpty
        Assert-FakeGitHubClean
    }
}

Describe 'Decision: the board a .env names' {
    It 'number "<Number>", owner "<Owner>", under "<Type>" → <Verdict>' -ForEach @(
        @{ Number = '';  Owner = '';     Type = 'Organization'; Verdict = 'create' }
        @{ Number = '';  Owner = '';     Type = 'User';         Verdict = 'none' }
        @{ Number = '';  Owner = '';     Type = '';             Verdict = 'unknown' }
        @{ Number = '5'; Owner = 'octo'; Type = 'Organization'; Verdict = 'use' }
        @{ Number = '5'; Owner = 'octo'; Type = 'User';         Verdict = 'use' }
        @{ Number = '5'; Owner = 'octo'; Type = '';             Verdict = 'use' }
        @{ Number = '5'; Owner = '';     Type = 'User';         Verdict = 'number-only' }
        @{ Number = '';  Owner = 'octo'; Type = 'User';         Verdict = 'owner-only' }
    ) {
        (Resolve-BoardChoice -NumberSetting $Number -OwnerSetting $Owner -OwnerType $Type).Verdict | Should -Be $Verdict
    }
}

Describe 'Decision: the secrets a new project needs' {
    BeforeAll {
        # The decision alone, read from start.ps1 without running the Command.
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $script:Start).ProviderPath, [ref]$null, [ref]$null)
        . ([scriptblock]::Create($ast.Find({ param($n) $n.Name -eq 'Get-WantedSecrets' -and $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true).Extent.Text))
    }

    It 'board <HasBoard>, owner "<Type>" → the board token wanted: <Wanted>' -ForEach @(
        @{ HasBoard = $true;  Type = 'User';         Wanted = $true }
        @{ HasBoard = $false; Type = 'User';         Wanted = $false }
        @{ HasBoard = $true;  Type = 'Organization'; Wanted = $false }
    ) {
        $names = @(Get-WantedSecrets -Stored @(Get-OrchestratorSecretNames -Stored) -Optional @(Get-OrchestratorSecretNames -Optional) -HasBoard $HasBoard -OwnerType $Type)
        $names | Should -Be (@('CLAUDE_CODE_OAUTH_TOKEN', 'GH_APP_PRIVATE_KEY') + @(if ($Wanted) { 'GH_BOARD_TOKEN' }))
    }
}
