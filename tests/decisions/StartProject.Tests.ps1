#Requires -Version 7.0
<#
    Decision table — start.ps1 before it creates anything: a row per stop. The
    .env of the repository it runs in names a board for new projects by both
    KANBAN_PROJECT_NUMBER and KANBAN_PROJECT_OWNER or by neither, never by one. The
    template is the repository the Command runs in when it is a template repository,
    else the template it was created from; the new repository is <owner>/<name>, the owner defaulting to the login, and
    that owner must be an organization (the orchestrator signs in as a GitHub App), and
    your login — the creator, made a direct collaborator later — must be readable. Each
    row runs the Command in-process on the fake GitHub and asserts exit 1, the line that
    says which stop it was, no change on the fake GitHub, no folder, and no generate call (one, refused, when GitHub refuses the owner).
    The run that goes on is the start journey (tests/journeys/Commands.Tests.ps1).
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
        @{ Case = 'the owner defaults to the login, a user account'; Says = 'owner is a user account — the orchestrator signs in as a GitHub App'
           Template = @{ is_template = $true }; Others = @{} }
        @{ Case = 'the owner given is a user account'; Says = 'someone is a user account'
           Owner = 'someone'; Users = @('someone'); Template = @{ is_template = $true }; Others = @{} }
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
        foreach ($user in @($Users)) { if ($user) { $global:FakeGitHub.OwnerTypes[$user] = 'User' } }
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

    It 'stops when the .env it runs in <Case>, before it reads anything' -ForEach @(
        @{ Case = 'sets only KANBAN_PROJECT_NUMBER'; Env = "KANBAN_PROJECT_NUMBER=5`nKANBAN_PROJECT_OWNER=`n"
           Says = 'KANBAN_PROJECT_NUMBER is set in' }
        @{ Case = 'sets only KANBAN_PROJECT_OWNER'; Env = "KANBAN_PROJECT_OWNER=acme-org`n"
           Says = 'KANBAN_PROJECT_OWNER is set in' }
    ) {
        $script:repo = Start-Journey -Name "Decision: start — the .env $Case"
        $global:FakeGitHub.RepoSettings['is_template'] = $true
        [System.IO.File]::WriteAllText((Join-Path $script:repo.Work '.env'), $Env)
        $folder = Join-Path $script:repo.Root 'acme'

        $global:LASTEXITCODE = 0
        $lines = & $script:Start -Name acme -Owner acme-org -Path $folder -Root $script:repo.Work *>&1
        $exit = $LASTEXITCODE
        $output = @($lines | ForEach-Object { "$_" }) -join "`n"

        $exit | Should -Be 1 -Because $output
        $output | Should -Match ([regex]::Escape($Says))
        $output | Should -Match 'set both to start every new project on that board'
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
