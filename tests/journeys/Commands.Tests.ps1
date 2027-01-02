#Requires -Version 7.0
<#
    Command journeys — the Commands a person runs by hand, beside the module in
    .github/orchestrator/: orchestrator.ps1 (its four modes — refine, implement, retry,
    reconcile — each shown reaching the module function it starts, and the implement
    picker offering only the issues an implement run may start from), setup (the board it is given or creates, its lanes,
    its ids to the Actions variables, the labels, the code owners — asking
    nothing) and protect (branch rules and merge settings, then their verification).

    A project is a repository created from the template on GitHub: the project journeys
    copy this repository's files into the journey's repository, let setup make the copy
    the project's own, from the files of the template's newest release — the first template record among its files — run the template-update Command (update.ps1) against the template's
    stand-in — one pull request for a project behind its template, deleting a file the
    template removed from a template-owned folder and listing a project file it retired;
    none when it is up to date, when only a retired file is left, or when it is not
    created from a template — and run the template's repository tests
    (tests/repository/) and every check in the copy, never Pester. The
    template-update Command appends a code owner for each path the version taken newly
    protects, and takes only the highest published release whose CI passed, never
    a tag without a release or unreleased work after it, writes the template record with it, and changes nothing when no
    version passed or the project's record is already at or past it. With -RecordOnly, on a branch
    an older copy of it made with no record, it writes the record of the commit that
    branch took. One journey runs in the template only — it is skipped in a project (a template
    record is present) and in a copy setup has not claimed yet: a project on the newest version — the
    highest version tag in this clone's history — takes the code under test with that
    version's own Commands, on that version's own module in a process of its own, and the
    update branch passes the same gates. Such a copy is told from the template by its root
    commits, which its own rows show on small repositories.

    The full test run (test.ps1) runs as a child process with a pytest stand-in: once in a
    temporary repository of its own, where the template-update pull request, whose template
    files equal its record, runs pytest alone and skips Pester; and once in a copy set up as
    a project, where a change under src/ only skips Pester against setup's record. Every other reason Pester
    runs or is skipped for is a row of tests/decisions/PesterDecision.Tests.ps1.

    Each Command runs in-process with the call operator against the fake GitHub, on the
    journey's temporary repository (-Root), and the journey asserts what the owner sees:
    the issues and the board, the files the Command wrote, the repository's settings,
    the lines it printed and its exit code. No Command reads a .env.
    With no GITHUB_REPOSITORY, setup, protect, update and start act on the repository they
    belong to or -Root names, from outside any repository and from inside another one.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'Journey.ps1')
    $script:Commands = (Resolve-Path (Join-Path $PSScriptRoot '../../.github/orchestrator')).ProviderPath

    # Runs one Command in-process; returns { Exit; Output; Error }. Output is every line
    # it printed; Error is the message of the error that stopped it, if one did.
    function Invoke-Command {
        param([Parameter(Mandatory)][string]$Name, [hashtable]$Arguments = @{})
        $global:LASTEXITCODE = 0
        $err = $null
        $lines = try { & (Join-Path $script:Commands "$Name.ps1") @Arguments *>&1 } catch { $err = $_; @() }
        return [pscustomobject]@{
            Exit   = if ($err) { 1 } else { $LASTEXITCODE }
            Output = (@($lines) + @($err) | Where-Object { $null -ne $_ } | ForEach-Object { "$_" }) -join "`n"
            Error  = if ($err) { "$err" } else { '' }
        }
    }

    # Runs one Command of the journey's working tree on that tree's own module, in a
    # PowerShell process of its own: the module this run has loaded holds today's settings
    # and must stay as it is. The process stands today's fake GitHub in front of gh, seeded
    # with the journey's and its other repositories; what the Command did to it comes back into
    # the journey's. Returns what Invoke-Command does, with RequiredChecks as that tree's module
    # has them.
    # With -From the Command runs as a person starts it in that folder: no -Root, no
    # GITHUB_REPOSITORY or GITHUB_DEFAULT_BRANCH, and the module not imported yet.
    # `orchestrator refine` then runs from -RefineFrom in the same process: Refine is its
    # output, ModuleRepo the repository the module holds after it.
    function Invoke-OwnCommand {
        param([Parameter(Mandatory)][string]$Name, [string]$From = '', [string]$RefineFrom = '')
        $folder = Join-Path $script:repo.Root "command-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        $null = New-Item -ItemType Directory -Path $folder
        $file = @{ Script = (Join-Path $folder 'run.ps1'); State = (Join-Path $folder 'state.json'); Result = (Join-Path $folder 'result.json') }
        $fake = $global:FakeGitHub
        $state = @{}
        foreach ($key in 'Repo', 'DefaultBranch', 'Remote', 'Journey', 'Login', 'RepoSettings', 'TemplateRuns', 'TemplateReleases', 'PullRequests') { $state[$key] = $fake[$key] }
        $state.Repos = @($fake.Repos.Values | ForEach-Object { @{ Slug = $_.Repo; Remote = $_.Remote; DefaultBranch = $_.DefaultBranch } })
        Set-Content -LiteralPath $file.State -Value ($state | ConvertTo-Json -Depth 8) -Encoding utf8NoBOM
        Set-Content -LiteralPath $file.Script -Encoding utf8NoBOM -Value @'
param([string]$Name, [string]$Root, [string]$Fake, [string]$State, [string]$Result, [string]$From = '', [string]$RefineFrom = '')
$ErrorActionPreference = 'Stop'
$script:Commands = Join-Path $Root '.github/orchestrator'
Import-Module (Join-Path $script:Commands 'Orchestrator.psd1') -DisableNameChecking -Global
. $Fake
$start = Get-Content -LiteralPath $State -Raw | ConvertFrom-Json -AsHashtable
$github = New-FakeGitHub -Remote $start.Remote -Journey $start.Journey -Login $start.Login
foreach ($key in 'Repo', 'DefaultBranch', 'RepoSettings', 'TemplateRuns', 'TemplateReleases') { $github[$key] = $start[$key] }
foreach ($pr in $start.PullRequests) { $github.PullRequests.Add([pscustomobject]$pr) }
foreach ($other in $start.Repos) { $null = Add-FakeRepository @other }
Install-FakeGitHub -NoPester
function Invoke-Command {
__INVOKE_COMMAND__
}
$refine = $null
if ($From) {
    Remove-Module Orchestrator
    $env:GITHUB_REPOSITORY = $env:GITHUB_DEFAULT_BRANCH = $null
    Set-Location -LiteralPath $From
    $run = Invoke-Command $Name
    Set-Location -LiteralPath $RefineFrom
    $refine = Invoke-Command orchestrator -Arguments @{ Mode = 'refine' }
} else {
    $run = Invoke-Command $Name -Arguments @{ Root = $Root }
}
$answer = @{
    Refine = "$($refine.Output)"; ModuleRepo = & (Get-Module Orchestrator) { $KanbanRepo }
    Exit = $run.Exit; Output = $run.Output; Error = $run.Error; RequiredChecks = @($github.RequiredChecks)
    PullRequests = @($github.PullRequests); Changes = @($github.Changes); Unknown = @($github.Unknown)
}
Set-Content -LiteralPath $Result -Value ($answer | ConvertTo-Json -Depth 8) -Encoding utf8NoBOM
'@.Replace('__INVOKE_COMMAND__', "${function:Invoke-Command}")
        $out = & pwsh -NoProfile -File $file.Script -Name $Name -Root $script:repo.Work -Fake (Join-Path $PSScriptRoot '../fakes/GitHub.ps1') -State $file.State -Result $file.Result -From $From -RefineFrom $RefineFrom 2>&1 | Out-String
        $global:LASTEXITCODE = 0
        if (-not (Test-Path -LiteralPath $file.Result)) { throw "The $Name Command of the copy did not run to its end:`n$out" }
        $answer = Get-Content -LiteralPath $file.Result -Raw | ConvertFrom-Json
        $fake.PullRequests.Clear()
        foreach ($pr in $answer.PullRequests) { $fake.PullRequests.Add($pr) }
        foreach ($change in $answer.Changes) { $fake.Changes.Add($change) }
        foreach ($call in $answer.Unknown) { $fake.Unknown.Add($call) }
        return $answer | Select-Object Exit, Output, Error, RequiredChecks, Refine, ModuleRepo
    }

    # Leaves the journey's repository named by its own origin only: no GITHUB_REPOSITORY or
    # GITHUB_DEFAULT_BRANCH (Stop-Journey puts them back), the fake GitHub's slug the one
    # that origin gives, and origin/HEAD on `trunk`. Beside it stands another repository, with an
    # origin and a record of its own. Returns { Slug; Outside, a folder in no repository;
    # Other, the other one's folder; OtherSlug; OtherRecord }.
    function Clear-NamedRepository {
        $git = {
            param([string]$Dir, [string[]]$GitArgs)
            $out = & git -C $Dir @GitArgs 2>&1
            if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') failed in ${Dir}: $($out | Out-String)" }
        }
        $origin = $script:repo.Remote.Replace('\', '/')
        & $git $script:repo.Work @('remote', 'set-url', 'origin', $origin)
        & $git $script:repo.Work @('symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/trunk')
        $slug = & (Get-Module Orchestrator) { param($Url) Get-SlugFromRemoteUrl -Url $Url } $origin
        $global:FakeGitHub.Repo = $slug
        $env:GITHUB_REPOSITORY = $env:GITHUB_DEFAULT_BRANCH = $null

        $other       = Join-Path $script:repo.Root 'other'
        $otherRemote = "$($script:repo.Root.Replace('\', '/'))/other-org/other.git"
        $null = New-Item -ItemType Directory -Path $other
        & $git $other @('init', '--quiet', '-b', 'main')
        & $git $other @('remote', 'add', 'origin', $otherRemote)
        & $git $other @('symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main')
        return [pscustomobject]@{
            Slug = $slug; Outside = $script:repo.Root; Other = $other; OtherSlug = 'other-org/other'
            OtherRecord = Add-FakeRepository -Slug 'other-org/other' -Remote $otherRemote
        }
    }

    # One commit on the template's -Branch (its default branch in the journey), and the push
    # run of the template's CI workflow on it, with -Conclusion ('' for no run). With -Tag, a
    # person publishes it as that release (Publish-TemplateRelease). Returns the commit's sha.
    function Push-TemplateCommit {
        param([hashtable]$Files, [string]$Message = 'feat: the template moves on', [string]$Conclusion = 'success', [string]$Tag = '', [switch]$TagOnly,
            [string]$Branch = 'template-main')
        $sha = Push-RemoteCommit -Repo $script:repo -Branch $Branch -Message $Message -Files $Files
        if ($Tag) { Publish-TemplateRelease -Tag $Tag -Sha $sha -Conclusion $Conclusion -TagOnly:$TagOnly }
        elseif ($Conclusion) { Add-TemplateRun -Sha $sha -Conclusion $Conclusion }
        return $sha
    }

    # The push run of the template's CI workflow on its commit -Sha.
    function Add-TemplateRun {
        param([string]$Sha, [string]$Conclusion = 'success')
        $global:FakeGitHub.TemplateRuns = @([pscustomobject]@{ head_sha = $Sha; conclusion = $Conclusion }) + @($global:FakeGitHub.TemplateRuns)
    }

    # The template's commit -Sha, with its CI run, published as release -Tag: the
    # lightweight tag GitHub makes and the release. -TagOnly: a tag a person pushed, with no
    # release.
    function Publish-TemplateRelease {
        param([string]$Tag, [string]$Sha, [string]$Conclusion = 'success', [switch]$TagOnly)
        if ($Conclusion) { Add-TemplateRun -Sha $Sha -Conclusion $Conclusion }
        $out = & git --git-dir $script:repo.Remote tag $Tag $Sha 2>&1
        if ($LASTEXITCODE -ne 0) { throw "git tag $Tag failed: $($out | Out-String)" }
        if ($TagOnly) { return }
        $global:FakeGitHub.TemplateReleases = @([pscustomobject]@{ tag_name = $Tag; draft = $false; prerelease = $false; html_url = "https://github.com/octo/template/releases/tag/$Tag" }) +
            @($global:FakeGitHub.TemplateReleases)
    }

    # The lines the orchestrator logged in this journey.
    function Get-JourneyLog {
        return Get-Content -LiteralPath (& (Get-Module Orchestrator) { $KanbanLogFile }) -Raw
    }
}

Describe 'Command journey: orchestrator' {
    AfterEach { Stop-Journey $script:repo }

    BeforeEach {
        $script:repo = Start-Journey -Name 'Commands: orchestrator'
        # The module functions each mode starts: the journeys that follow them are
        # Refine, Build and Recovery; here only that the mode reaches them.
        Mock Invoke-Orchestration { $true }
        Mock Restart-Issue { 'implement' }
        Mock Invoke-Reconciliation { @() }
    }

    It '<Mode> <Shown> reaches <Function>' -ForEach @(
        @{ Mode = 'refine';    Shown = '-Issue 87'; Function = 'Invoke-Orchestration';  Arguments = @{ Issue = 87 }
           Filter = { $From -eq 'refine' -and $IssueNumber -eq 87 } }
        @{ Mode = 'implement'; Shown = '-Issue 13'; Function = 'Invoke-Orchestration';  Arguments = @{ Issue = 13 }
           Filter = { $From -eq 'implement' -and $IssueNumber -eq 13 } }
        @{ Mode = 'retry';     Shown = '-Issue 25'; Function = 'Restart-Issue';         Arguments = @{ Issue = 25 }
           Filter = { $IssueNumber -eq 25 -and $Reason -eq 'retry requested' } }
        @{ Mode = 'reconcile'; Shown = '';          Function = 'Invoke-Reconciliation'; Arguments = @{}
           Filter = { -not $WhatIf } }
        @{ Mode = 'reconcile'; Shown = '-WhatIf';   Function = 'Invoke-Reconciliation'; Arguments = @{ WhatIf = $true }
           Filter = { [bool]$WhatIf } }
    ) {
        $run = Invoke-Command orchestrator -Arguments (@{ Mode = $Mode } + $Arguments)

        $run.Exit | Should -Be 0 -Because $run.Output
        Should -Invoke $Function -Times 1 -Exactly -ParameterFilter $Filter
        # The Command sets no label itself.
        $global:FakeGitHub.Changes | Should -BeNullOrEmpty
        Assert-FakeGitHubClean
    }

    It 'refine with no issue refines every open issue with no agent:* label, and says how many it refines' {
        Add-FakeIssue -Number 3 -Title 'New idea'
        Add-FakeIssue -Number 4 -Title 'Waits on the owner' -Labels @('human:decision')
        Add-FakeIssue -Number 5 -Title 'Already queued' -Labels @('agent:backlog')
        Add-FakeIssue -Number 6 -Title 'Another idea' -Labels @('bug')
        Add-FakeIssue -Number 7 -Title 'Closed idea' -State 'CLOSED'
        Mock Invoke-Orchestration { $IssueNumber -eq 3 }

        $run = Invoke-Command orchestrator -Arguments @{ Mode = 'refine' }

        $run.Exit | Should -Be 0 -Because $run.Output
        # human:decision is no agent:* label: its owner's reply is judged.
        Should -Invoke Invoke-Orchestration -Times 3 -Exactly -ParameterFilter { $From -eq 'refine' }
        foreach ($n in 3, 4, 6) {
            Should -Invoke Invoke-Orchestration -Times 1 -Exactly -ParameterFilter ([scriptblock]::Create("`$IssueNumber -eq $n"))
        }
        $run.Output | Should -Match 'Refining 3 issue\(s\) with no agent:\* label'
        Assert-FakeGitHubClean
    }

    It 'implement with no issue offers only the issues an implement run may start from, and builds the one picked' {
        Add-FakeIssue -Number 10 -Title 'Queued'       -Labels @('agent:backlog')
        Add-FakeIssue -Number 11 -Title 'Half built'   -Labels @('agent:implementing', 'enhancement')
        Add-FakeIssue -Number 12 -Title 'Failed'       -Labels @('agent:failed')
        Add-FakeIssue -Number 13 -Title 'Paused'       -Labels @('agent:paused')
        Add-FakeIssue -Number 14 -Title 'In review'    -Labels @('agent:reviewing')
        Add-FakeIssue -Number 15 -Title 'Held'         -Labels @('human:approval')
        Add-FakeIssue -Number 16 -Title 'Asking'       -Labels @('human:decision')
        Add-FakeIssue -Number 17 -Title 'Refining'     -Labels @('agent:refining')
        Add-FakeIssue -Number 18 -Title 'Unlabelled'
        Add-FakeIssue -Number 19 -Title 'Closed queued' -Labels @('agent:backlog') -State 'CLOSED'
        Mock Read-Host { '2' }

        $run = Invoke-Command orchestrator -Arguments @{ Mode = 'implement' }

        $run.Exit | Should -Be 0 -Because $run.Output
        $offered = @([regex]::Matches($run.Output, '(?m)^\s+\d+\. #(\d+)') | ForEach-Object { [int]$_.Groups[1].Value })
        $offered | Should -Be @(10, 11)
        $run.Output | Should -Not -Match 'GHA suppressed'
        Should -Invoke Read-Host -Times 1 -Exactly
        Should -Invoke Invoke-Orchestration -Times 1 -Exactly -ParameterFilter { $From -eq 'implement' -and $IssueNumber -eq 11 }
        $global:FakeGitHub.Changes | Should -BeNullOrEmpty
        Assert-FakeGitHubClean
    }

    It 'implement with no issue says so and starts nothing when no issue may start' {
        Add-FakeIssue -Number 12 -Title 'Failed' -Labels @('agent:failed')
        Mock Read-Host { throw 'the picker must not ask' }

        $run = Invoke-Command orchestrator -Arguments @{ Mode = 'implement' }

        $run.Exit | Should -Be 0 -Because $run.Output
        Should -Invoke Invoke-Orchestration -Times 0 -Exactly
    }

    It 'implement refuses a pick outside the list and starts nothing' {
        Add-FakeIssue -Number 10 -Title 'Queued' -Labels @('agent:backlog')
        Mock Read-Host { '7' }

        $run = Invoke-Command orchestrator -Arguments @{ Mode = 'implement' }

        $run.Exit | Should -Be 1
        $run.Error | Should -Match "Invalid selection '7'"
        Should -Invoke Invoke-Orchestration -Times 0 -Exactly
    }

    It 'retry without an issue stops with its usage, and starts nothing' {
        $run = Invoke-Command orchestrator -Arguments @{ Mode = 'retry' }

        $run.Exit | Should -Be 1
        $run.Error | Should -Match '-Issue is required\. Usage: pwsh -NoProfile -File \.github/orchestrator/orchestrator\.ps1 retry -Issue N'
        Should -Invoke Restart-Issue -Times 0 -Exactly
    }

    It 'retry stops when the issue could not be resumed' {
        Mock Restart-Issue { $null }

        $run = Invoke-Command orchestrator -Arguments @{ Mode = 'retry'; Issue = 25 }

        $run.Exit | Should -Be 1
        $run.Error | Should -Match 'Could not resume issue #25'
    }

    It 'takes the board and the App''s slug from the repository''s Actions variables before the mode starts, its own over the organization''s, and nothing from .env or the terminal' {
        $board = Get-FakeBoardSettings
        $own   = @('KANBAN_PROJECT_NUMBER', 'KANBAN_PROJECT_OWNER', 'KANBAN_PROJECT_ID')
        foreach ($name in $board.Keys) {
            if ($name -in $own) { $global:FakeGitHub.Variables[$name] = $board[$name] } else { $global:FakeGitHub.OrgVariables[$name] = $board[$name] }
        }
        $global:FakeGitHub.OrgVariables['KANBAN_PROJECT_NUMBER'] = '99'
        $global:FakeGitHub.OrgVariables['GH_APP_SLUG'] = 'acme-orchestrator'
        $global:FakeGitHub.Variables['KANBAN_RUNNER_PROFILE'] = 'hosted'
        [System.IO.File]::WriteAllText((Join-Path $script:repo.Work '.env'), "KANBAN_PROJECT_NUMBER=7`nGH_APP_SLUG=from-file`nAPI_TOKEN=secret`n")
        $env:KANBAN_PROJECT_OWNER = 'from-the-terminal'
        $global:JourneySeen = $null
        Mock Invoke-Orchestration { $global:JourneySeen = [Environment]::GetEnvironmentVariables('Process'); $true }

        Push-Location -LiteralPath $script:repo.Work
        try { $run = Invoke-Command orchestrator -Arguments @{ Mode = 'refine'; Issue = 87 } } finally { Pop-Location }

        $run.Exit | Should -Be 0 -Because $run.Output
        foreach ($name in $board.Keys) { $global:JourneySeen[$name] | Should -Be $board[$name] -Because $name }
        $global:JourneySeen['GH_APP_SLUG'] | Should -Be 'acme-orchestrator'
        $global:JourneySeen.Contains('KANBAN_RUNNER_PROFILE') | Should -BeFalse -Because 'no script reads it: the workflow does'
        $global:JourneySeen.Contains('API_TOKEN') | Should -BeFalse
        Assert-FakeGitHubClean
    }

    It 'with no variable set runs with no board and no slug, clearing what the terminal held' {
        $env:KANBAN_PROJECT_NUMBER = '7'
        $env:GH_APP_SLUG = 'from-the-terminal'
        # A user's repository has no organization whose variables could be listed.
        $global:FakeGitHub.OwnerTypes['octo'] = 'User'

        $run = Invoke-Command orchestrator -Arguments @{ Mode = 'refine'; Issue = 87 }

        $run.Exit | Should -Be 0 -Because $run.Output
        $env:KANBAN_PROJECT_NUMBER | Should -BeNullOrEmpty
        $env:GH_APP_SLUG | Should -BeNullOrEmpty
        Assert-FakeGitHubClean
    }

    It 'stops before the mode starts when <Listing> cannot be read' -ForEach @(
        @{ Listing = 'the repository''s variables';   Match = '/actions/variables' }
        @{ Listing = 'the organization''s variables'; Match = '/actions/organization-variables' }
    ) {
        Set-FakeGhFailure -Match $Match -Times 99

        $run = Invoke-Command orchestrator -Arguments @{ Mode = 'refine'; Issue = 87 }

        $run.Exit | Should -Be 1
        $run.Error | Should -Match 'Actions variables'
        $run.Error | Should -Match 'HTTP 503'
        Should -Invoke Invoke-Orchestration -Times 0 -Exactly
    }

    It 'on GitHub Actions keeps the settings the workflow passed and reads no variable' {
        $env:GITHUB_ACTIONS = 'true'
        $env:KANBAN_PROJECT_NUMBER = '5'
        $env:GH_APP_SLUG = 'from-the-sign-in'

        $run = Invoke-Command orchestrator -Arguments @{ Mode = 'refine'; Issue = 87 }

        $run.Exit | Should -Be 0 -Because $run.Output
        $env:KANBAN_PROJECT_NUMBER | Should -Be '5'
        $env:GH_APP_SLUG | Should -Be 'from-the-sign-in'
        @($global:FakeGitHub.Calls | Where-Object { $_ -like '*variables*' }) | Should -BeNullOrEmpty
    }

    It 'no Command and no file of the module reads .env' {
        $files = @(Get-ChildItem -LiteralPath $script:Commands -Recurse -File | Where-Object Extension -in '.ps1', '.psm1', '.psd1' | ForEach-Object FullName)
        $files.Count | Should -BeGreaterThan 20
        $code = foreach ($file in $files) {
            $tokens = $null
            $null = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$null)
            $tokens | Where-Object { $_.Text -match '^["'']?(\S*[/\\])?\.env["'']?$' } | ForEach-Object { Split-Path $file -Leaf }
        }
        @($code) | Should -Be @('Config.ps1') -Because 'the secrets denylist names the file and reads nothing'
    }
}

Describe 'Command journey: setup' {
    AfterEach { Stop-Journey $script:repo }

    It 'writes the board''s ids to the Actions variables and no .env, the base labels and the code owners' {
        $script:repo = Start-Journey -Name 'Commands: setup'
        Set-FakeBoardVariables
        $global:FakeGitHub.BoardsAhead = 30   # more than gh lists without a limit

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $board = Get-FakeBoardSettings
        foreach ($key in $board.Keys) { $global:FakeGitHub.Variables[$key] | Should -Be $board[$key] -Because $key }
        Test-Path -LiteralPath (Join-Path $script:repo.Work '.env') | Should -BeFalse
        $global:FakeGitHub.Variables['KANBAN_RUNNER_PROFILE'] | Should -Be 'hosted'
        foreach ($label in Get-StateLabelTable) {
            $global:FakeGitHub.RepoLabels[$label.Name].Color | Should -Be $label.Color
            $global:FakeGitHub.RepoLabels[$label.Name].Description | Should -Be $label.Description
        }
        @($global:FakeGitHub.Changes | Where-Object { $_ -like 'board option * added' }) | Should -BeNullOrEmpty -Because 'the board has every lane'

        $owners = Get-Content -LiteralPath (Join-Path $script:repo.Work '.github/CODEOWNERS')
        $paths  = @(Get-OrchestratorSetting -Name GovernancePaths)
        @($owners | Where-Object { $_ -and -not $_.StartsWith('#') }) | Should -HaveCount $paths.Count
        $owners | Should -Contain "AGENTS.md @$($global:FakeGitHub.Login)"
        $owners | Should -Contain ".github/workflows/ @$($global:FakeGitHub.Login)"
        @($global:FakeGitHub.Changes | Where-Object { $_ -like 'board field * created' }) | Should -BeNullOrEmpty -Because 'the board has every field'
        Assert-FakeGitHubClean
    }

    It 'creates a board named after the repository when no variable names one, with no .env, adds the lanes, and asks nothing' {
        $script:repo = Start-Journey -Name 'Commands: setup without a board'
        $global:FakeGitHub.Project = $null
        Mock Read-Host { throw 'setup waited for input' }
        $owner, $name = $global:FakeGitHub.Repo -split '/', 2

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $global:FakeGitHub.Project.Owner | Should -Be $owner
        $global:FakeGitHub.Project.Title | Should -Be $name
        @($global:FakeGitHub.Calls | Where-Object { $_ -like 'gh project *' })[0] | Should -Be "gh project create --owner $owner --title $name --format json"
        $board = Get-FakeBoardSettings
        foreach ($key in $board.Keys) { $global:FakeGitHub.Variables[$key] | Should -Be $board[$key] -Because $key }
        $calls = @($global:FakeGitHub.Calls)
        $made  = [Array]::FindIndex([string[]]$calls, [Predicate[string]] { $args[0] -like 'gh project create *' })
        $calls[$made + 1] | Should -BeLike 'gh variable set KANBAN_PROJECT_NUMBER *' -Because 'the board is recorded before any other step can fail'
        $calls[$made + 2] | Should -BeLike 'gh variable set KANBAN_PROJECT_OWNER *'
        Test-Path -LiteralPath (Join-Path $script:repo.Work '.env') | Should -BeFalse
        $status = $global:FakeGitHub.Project.Fields | Where-Object name -eq 'Status'
        @($status.options.name) | Should -Be (@('Todo', 'In Progress', 'Done') + @((Get-LaneVariables).Keys)) -Because 'GitHub''s own options stay, and the lanes are added after them'
        @($global:FakeGitHub.Project.Fields.name) | Should -Contain 'Estimate'
        @($global:FakeGitHub.Project.Fields.name) | Should -Contain 'Priority'
        Should -Invoke Read-Host -Times 0 -Exactly
        Assert-FakeGitHubClean

        # A second run reads the board it made from the variables and uses it.
        $again = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }
        $again.Exit | Should -Be 0 -Because $again.Output
        @($global:FakeGitHub.Changes | Where-Object { $_ -eq "board $name created" }) | Should -HaveCount 1
        @($global:FakeGitHub.Calls | Where-Object { $_ -like 'gh project create *' }) | Should -HaveCount 1
    }

    It 'adds the lanes a board with lane names of its own lacks, keeps its other options as they are, and asks nothing' {
        $script:repo = Start-Journey -Name 'Commands: setup with other lane names'
        Set-FakeBoardVariables
        $global:FakeGitHub.Project = New-FakeProject -Status @('Todo', 'Doing', 'Done', 'Review')
        $before = @(($global:FakeGitHub.Project.Fields | Where-Object name -eq 'Status').options | ForEach-Object { $_.PSObject.Copy() })
        Mock Read-Host { throw 'setup waited for input' }

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $after = @(($global:FakeGitHub.Project.Fields | Where-Object name -eq 'Status').options)
        @($after.name) | Should -Be @('Todo', 'Doing', 'Done', 'Review', 'Backlog', 'Implementing', 'Shipped')
        foreach ($old in $before) {
            $kept = $after | Where-Object id -eq $old.id
            $kept.name | Should -Be $old.name -Because "$($old.name) keeps its id"
            $kept.color | Should -Be $old.color
            $kept.description | Should -Be $old.description
        }
        $global:FakeGitHub.Variables['KANBAN_OPT_REVIEW'] | Should -Be 'OPT_status_Review' -Because 'the board''s own Review option is the Review lane'
        $board = Get-FakeBoardSettings
        foreach ($variable in (Get-LaneVariables).Values) {
            $global:FakeGitHub.Variables[$variable] | Should -Be $board[$variable]
        }
        @($global:FakeGitHub.Changes | Where-Object { $_ -like 'board option * added' }) | Should -Be @('board option Backlog added', 'board option Implementing added', 'board option Shipped added')
        Should -Invoke Read-Host -Times 0 -Exactly
        Assert-FakeGitHubClean
    }

    It 'deletes every label outside the state labels but Dependabot''s, names each, and deletes nothing on a second run' {
        $script:repo = Start-Journey -Name 'Commands: setup deletes stray labels'
        Set-FakeBoardVariables
        $github = @('bug', 'documentation', 'duplicate', 'enhancement', 'good first issue', 'help wanted', 'invalid', 'question', 'wontfix')
        $dependabot = @('dependencies', 'docker', 'python:uv')
        foreach ($name in @($github) + @($dependabot) + @('planning') + @((Get-StateLabelTable).Name)) {
            $global:FakeGitHub.RepoLabels[$name] = @{ Color = 'ededed'; Description = '' }
        }
        $null = Add-FakePullRequest -Number 70 -Head 'dependabot/docker/python-3.13' -Author 'dependabot[bot]' -Labels @('dependencies', 'docker')
        $null = Add-FakePullRequest -Number 71 -Head 'dependabot/uv/ruff-0.9' -State MERGED -Author 'dependabot[bot]' -Labels @('dependencies', 'python:uv')
        Mock Read-Host { throw 'setup waited for input' }

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        @($global:FakeGitHub.RepoLabels.Keys) | Sort-Object | Should -Be (@((Get-StateLabelTable).Name) + $dependabot | Sort-Object)
        foreach ($name in @($github) + @('planning')) { $run.Output | Should -Match ([regex]::Escape("Deleted label '$name'")) }
        $run.Output | Should -Not -Match 'nothing deleted'
        Should -Invoke Read-Host -Times 0 -Exactly
        Assert-FakeGitHubClean

        $again = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }
        $again.Exit | Should -Be 0 -Because $again.Output
        $again.Output | Should -Match 'No label outside the set — nothing deleted\.'
        $again.Output | Should -Not -Match 'Deleted label'
    }

    It 'keeps dependencies with no Dependabot pull request, and deletes a Dependabot-like label no Dependabot pull request carries' {
        $script:repo = Start-Journey -Name 'Commands: setup keeps dependencies'
        Set-FakeBoardVariables
        foreach ($name in 'dependencies', 'docker') { $global:FakeGitHub.RepoLabels[$name] = @{ Color = 'ededed'; Description = '' } }
        $null = Add-FakePullRequest -Number 72 -Head 'feature/9-docker' -Labels @('docker')

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $global:FakeGitHub.RepoLabels.Contains('dependencies') | Should -BeTrue
        $global:FakeGitHub.RepoLabels.Contains('docker') | Should -BeFalse -Because 'only a pull request Dependabot opened keeps its labels'
        $run.Output | Should -Match "Deleted label 'docker'"
        Assert-FakeGitHubClean
    }

    It 'warns naming a label it fails to delete, deletes the rest, and finishes' {
        $script:repo = Start-Journey -Name 'Commands: setup fails a delete'
        Set-FakeBoardVariables
        foreach ($name in 'bug', 'good first issue') { $global:FakeGitHub.RepoLabels[$name] = @{ Color = 'ededed'; Description = '' } }
        Set-FakeGhFailure -Match '--method DELETE repos/[^ ]+/labels/bug$' -Message 'gh: Server Error (HTTP 502)'

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $run.Output | Should -Match "Failed to delete label 'bug': gh: Server Error \(HTTP 502\)"
        $run.Output | Should -Match "Deleted label 'good first issue'"
        $global:FakeGitHub.RepoLabels.Contains('bug') | Should -BeTrue
        $global:FakeGitHub.RepoLabels.Contains('good first issue') | Should -BeFalse
    }

    It 'deletes no label when it cannot read <What>, warns, and finishes' -ForEach @(
        @{ What = 'the repository''s labels'; Match = 'api repos/[^ ]+/labels --paginate' }
        @{ What = 'Dependabot''s pull requests'; Match = 'api repos/[^ ]+/pulls\?state=all' }
    ) {
        $script:repo = Start-Journey -Name "Commands: setup cannot read $What"
        Set-FakeBoardVariables
        foreach ($name in 'bug', 'docker') { $global:FakeGitHub.RepoLabels[$name] = @{ Color = 'ededed'; Description = '' } }
        Set-FakeGhFailure -Match $Match -Message 'gh: Server Error (HTTP 502)'

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $run.Output | Should -Match ([regex]::Escape("Could not read $What"))
        $global:FakeGitHub.RepoLabels.Contains('bug') | Should -BeTrue
        $global:FakeGitHub.RepoLabels.Contains('docker') | Should -BeTrue
        @($global:FakeGitHub.Calls | Where-Object { $_ -like '*--method DELETE*' }) | Should -BeNullOrEmpty
    }

    It 'writes no code-owners file when it cannot read the GitHub login' {
        $script:repo = Start-Journey -Name 'Commands: setup without a login'
        Set-FakeBoardVariables
        $global:FakeGitHub.Login = ''

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        Test-Path -LiteralPath (Join-Path $script:repo.Work '.github/CODEOWNERS') | Should -BeFalse
    }

    It 'creates the Estimate and Priority fields a board lacks, Priority with the four values P1 to P4, and writes their ids' {
        $script:repo = Start-Journey -Name 'Commands: setup creates fields'
        Set-FakeBoardVariables
        $global:FakeGitHub.Project = New-FakeProject -Fields @($global:FakeGitHub.Project.Fields | Where-Object name -eq 'Status')

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        @($global:FakeGitHub.Project.Fields.name) | Should -Be @('Status', 'Estimate', 'Priority')
        @(($global:FakeGitHub.Project.Fields | Where-Object name -eq 'Priority').options.name) | Should -Be @('P1', 'P2', 'P3', 'P4')
        $global:FakeGitHub.Variables['KANBAN_ESTIMATE_FIELD_ID'] | Should -Be 'FIELD_estimate'
        foreach ($p in 'P1', 'P2', 'P3', 'P4') {
            $global:FakeGitHub.Variables["KANBAN_PRIORITY_OPT_$p"] | Should -Be "OPT_priority_$p"
        }
        $global:FakeGitHub.Variables.Contains('KANBAN_PRIORITY_OPT_P0') | Should -BeFalse
        Assert-FakeGitHubClean
    }

    It 'keeps the P0 option of a board''s existing Priority field, and writes no variable for it' {
        $script:repo = Start-Journey -Name 'Commands: setup keeps a P0 option'
        Set-FakeBoardVariables
        $global:FakeGitHub.Project = New-FakeProject -Priority @('P0', 'P1', 'P2', 'P3', 'P4')

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        @(($global:FakeGitHub.Project.Fields | Where-Object name -eq 'Priority').options.name) | Should -Be @('P0', 'P1', 'P2', 'P3', 'P4')
        $global:FakeGitHub.Variables['KANBAN_PRIORITY_OPT_P1'] | Should -Be 'OPT_priority_P1'
        $global:FakeGitHub.Variables.Contains('KANBAN_PRIORITY_OPT_P0') | Should -BeFalse
        @($global:FakeGitHub.Changes | Where-Object { $_ -like 'board field * created' }) | Should -BeNullOrEmpty
        Assert-FakeGitHubClean
    }

    It 'keeps an existing code-owners file as it is' {
        $script:repo = Start-Journey -Name 'Commands: setup keeps code owners' -Files @{ '.github/CODEOWNERS' = "* @someone`n" }
        Set-FakeBoardVariables

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        Get-Content -LiteralPath (Join-Path $script:repo.Work '.github/CODEOWNERS') -Raw | Should -Be "* @someone`n"
    }

    It 'stops with gh''s own message when it cannot list the board''s fields, and writes nothing' {
        $script:repo = Start-Journey -Name 'Commands: setup without board access'
        Set-FakeBoardVariables
        $ghSays = "your authentication token is missing required scopes [project]`nTo request it, run:  gh auth refresh -s project"
        $global:FakeGitHub.FieldListError = $ghSays

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 1
        $run.Error | Should -Match ('^Failed to list project fields: ' + [regex]::Escape($ghSays))
        @($global:FakeGitHub.Variables.Keys) | Should -Be @('KANBAN_PROJECT_NUMBER', 'KANBAN_PROJECT_OWNER') -Because 'nothing is added to what was set'
        Test-Path -LiteralPath (Join-Path $script:repo.Work '.github/CODEOWNERS') | Should -BeFalse
        # Setup reads the variables and the owner's account type, then the field list: it reads no token and checks no scopes.
        @($global:FakeGitHub.Calls | Where-Object { $_ -notlike 'gh api --paginate repos/*/actions/*variables *' -and $_ -notlike 'gh api users/octo *' })[0] |
            Should -BeLike 'gh project field-list *'
    }

    It 'on a user account''s repository with no board named leaves the board out, says so once, and does the rest' {
        # What an older setup left in .env names no board any more.
        $settings = "PORT=8000`nKANBAN_PROJECT_NUMBER=5`nKANBAN_PROJECT_OWNER=octo`n"
        $script:repo = Start-Journey -Name 'Commands: setup on a user account' -Files @{ '.env' = $settings }
        $global:FakeGitHub.OwnerTypes['octo'] = 'User'

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        @($global:FakeGitHub.Calls | Where-Object { $_ -like 'gh project *' -or $_ -like 'gh api graphql*' }) | Should -BeNullOrEmpty
        Get-Content -LiteralPath (Join-Path $script:repo.Work '.env') -Raw | Should -BeExactly $settings
        @($global:FakeGitHub.Variables.Keys) | Should -Be @('KANBAN_RUNNER_PROFILE')
        $global:FakeGitHub.Variables['KANBAN_RUNNER_PROFILE'] | Should -Be 'hosted'
        @($run.Output -split "`n" | Where-Object { $_ -match 'board' }) | Should -HaveCount 1
        $run.Output | Should -Match 'octo is a personal account and the Actions variables of octo/sandbox name no board, so the project has none: the issue list with its labels shows the state'
        foreach ($label in Get-StateLabelTable) { $global:FakeGitHub.RepoLabels.Contains($label.Name) | Should -BeTrue }
        Get-Content -LiteralPath (Join-Path $script:repo.Work '.github/CODEOWNERS') | Should -Contain "AGENTS.md @$($global:FakeGitHub.Login)"
        Assert-FakeGitHubClean
    }

    It 'on a user account''s repository uses the board the variables name, adding only the lanes and fields it lacks' {
        $script:repo = Start-Journey -Name 'Commands: setup on a user''s board'
        Set-FakeBoardVariables
        $global:FakeGitHub.OwnerTypes['octo'] = 'User'
        $global:FakeGitHub.Project = New-FakeProject -Status @('Todo', 'Backlog', 'Implementing', 'Review')
        $null = $global:FakeGitHub.Project.Fields.Remove(($global:FakeGitHub.Project.Fields | Where-Object name -eq 'Estimate'))

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        @($global:FakeGitHub.Changes | Where-Object { $_ -like 'board *' }) | Sort-Object | Should -Be @('board field Estimate created', 'board option Shipped added')
        @(($global:FakeGitHub.Project.Fields | Where-Object name -eq 'Status').options.name) | Should -Be @('Todo', 'Backlog', 'Implementing', 'Review', 'Shipped')
        $global:FakeGitHub.Variables['KANBAN_PROJECT_NUMBER'] | Should -Be '5'
        $global:FakeGitHub.Variables['KANBAN_PROJECT_OWNER'] | Should -Be 'octo'
        $global:FakeGitHub.Variables['KANBAN_RUNNER_PROFILE'] | Should -Be 'hosted'
        $global:FakeGitHub.Variables['KANBAN_PROJECT_ID'] | Should -Be 'PROJECT_FAKE'
        Assert-FakeGitHubClean
    }

    It 'stops before any change when no variable names a board and it cannot read the owner''s account type' {
        $script:repo = Start-Journey -Name 'Commands: setup with an unreadable owner'
        $global:FakeGitHub.OwnerTypes['octo'] = ''

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 1
        $run.Error | Should -Match ([regex]::Escape('Could not read what kind of account octo is (gh api users/octo)'))
        $global:FakeGitHub.Changes | Should -BeNullOrEmpty
        Test-Path -LiteralPath (Join-Path $script:repo.Work '.github/CODEOWNERS') | Should -BeFalse
        Assert-FakeGitHubClean
    }

    It 'puts the repository on the board -Board names, over the one its variables name, and records it there' {
        $script:repo = Start-Journey -Name 'Commands: setup -Board'
        Set-FakeBoardVariables -Number '9' -Owner 'other'

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work; Board = 'octo/5' }

        $run.Exit | Should -Be 0 -Because $run.Output
        $board = Get-FakeBoardSettings
        foreach ($key in $board.Keys) { $global:FakeGitHub.Variables[$key] | Should -Be $board[$key] -Because $key }
        @($global:FakeGitHub.Calls | Where-Object { $_ -like 'gh project create *' }) | Should -BeNullOrEmpty
        Assert-FakeGitHubClean
    }

    It 'deletes the repository''s board variables the board -Board names has no value for, and no other' {
        $script:repo = Start-Journey -Name 'Commands: setup -Board without P4'
        $global:FakeGitHub.Project = New-FakeProject -Priority @('P1', 'P2', 'P3')
        foreach ($name in Get-BoardVariableNames) { $global:FakeGitHub.Variables[$name] = "OLD_$name" }
        Set-FakeBoardVariables -Number '9' -Owner 'other'
        $others = [ordered]@{ KANBAN_RUNNER_PROFILE = 'hosted'; GH_APP_SLUG = 'app'; UNRELATED = 'kept'; KANBAN_PRIORITY_OPT_P0 = 'OLD_P0' }
        foreach ($name in $others.Keys) { $global:FakeGitHub.Variables[$name] = $others[$name] }
        $global:FakeGitHub.OrgVariables['KANBAN_PRIORITY_OPT_P4'] = 'ORG_P4'

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work; Board = 'octo/5' }

        $run.Exit | Should -Be 0 -Because $run.Output
        $global:FakeGitHub.Variables.Contains('KANBAN_PRIORITY_OPT_P4') | Should -BeFalse
        @($run.Output -split '\r?\n' | Where-Object { $_ -match 'Deleted variable' }) | Should -HaveCount 1
        $run.Output | Should -Match 'Deleted variable KANBAN_PRIORITY_OPT_P4'
        $board = Get-FakeBoardSettings
        foreach ($key in $board.Keys) { $global:FakeGitHub.Variables[$key] | Should -Be $board[$key] -Because $key }
        foreach ($name in $others.Keys) { $global:FakeGitHub.Variables[$name] | Should -Be $others[$name] -Because $name }
        $global:FakeGitHub.OrgVariables['KANBAN_PRIORITY_OPT_P4'] | Should -Be 'ORG_P4'
        Assert-FakeGitHubClean

        $again = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $again.Exit | Should -Be 0 -Because $again.Output
        $again.Output | Should -Not -Match 'Deleted variable'
    }

    It 'stops before any change when <Case>' -ForEach @(
        @{ Case = '-Board is malformed';                Board = 'octo#5'; Says = "-Board 'octo#5' is not <owner>/<number>" }
        @{ Case = '-Board is empty';                    Board = '';       Says = "-Board '' is not <owner>/<number>" }
        @{ Case = 'only the board''s number is set';    Variables = @{ KANBAN_PROJECT_NUMBER = '5' };   Says = 'variable KANBAN_PROJECT_NUMBER of octo/sandbox is set but KANBAN_PROJECT_OWNER is not. Name the board with -Board <owner>/<number>' }
        @{ Case = 'only the board''s owner is set';     Variables = @{ KANBAN_PROJECT_OWNER = 'octo' }; Says = 'variable KANBAN_PROJECT_OWNER of octo/sandbox is set but KANBAN_PROJECT_NUMBER is not. Name the board with -Board <owner>/<number>' }
        @{ Case = 'the variables cannot be read';       Fails = $true;    Says = 'Could not read the Actions variables of octo/sandbox' }
    ) {
        $script:repo = Start-Journey -Name "Commands: setup stops, $Case"
        $row = $_
        $set = if ($row.Variables) { $row.Variables } else { @{} }
        foreach ($name in $set.Keys) { $global:FakeGitHub.Variables[$name] = $set[$name] }
        if ($row.Fails) { Set-FakeGhFailure -Match '/actions/variables' -Times 99 }
        $given = if ($row.Contains('Board')) { @{ Board = $row.Board } } else { @{} }

        $run = Invoke-Command setup -Arguments (@{ Root = $script:repo.Work } + $given)

        $run.Exit | Should -Be 1
        $run.Error | Should -Match ([regex]::Escape($Says))
        $global:FakeGitHub.Changes | Should -BeNullOrEmpty
        $global:FakeGitHub.Variables.Count | Should -Be $set.Count
        $global:FakeGitHub.RepoLabels.Count | Should -Be 0
        @($global:FakeGitHub.Calls | Where-Object { $_ -like 'gh project *' -or $_ -like 'gh variable set *' }) | Should -BeNullOrEmpty
        Test-Path -LiteralPath (Join-Path $script:repo.Work '.github/CODEOWNERS') | Should -BeFalse
    }

    It 'records nothing of a -Board it cannot read' {
        $script:repo = Start-Journey -Name 'Commands: setup -Board mistyped'
        $global:FakeGitHub.FieldListError = 'GraphQL: Could not resolve to a ProjectV2 with the number 55.'

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work; Board = 'octo/55' }

        $run.Exit | Should -Be 1
        $global:FakeGitHub.Variables.Count | Should -Be 0
    }

    It 'stops when <Case>, naming the command that finishes the job on that board' -ForEach @(
        @{ Case = 'KANBAN_PROJECT_NUMBER is not saved'; Match = 'variable set KANBAN_PROJECT_NUMBER '; Existing = $false; Creates = 1 }
        @{ Case = 'KANBAN_OPT_REVIEW is not saved'; Match = 'variable set KANBAN_OPT_REVIEW '; Existing = $false; Creates = 1 }
        @{ Case = 'a stale variable is not deleted'; Match = 'variable delete KANBAN_PRIORITY_OPT_P4 '; Existing = $true; Creates = 0 }
        @{ Case = 'the variables to delete cannot be listed'; Match = '/actions/variables'; Existing = $true; Creates = 0 }
    ) {
        $script:repo = Start-Journey -Name "Commands: setup stops, $Case"
        if ($Existing) {
            $global:FakeGitHub.Project = New-FakeProject -Priority @('P1', 'P2', 'P3')
            $global:FakeGitHub.Variables['KANBAN_PRIORITY_OPT_P4'] = 'OLD_P4'
        } else {
            $global:FakeGitHub.Project = $null
        }
        Set-FakeGhFailure -Match $Match -Times 3
        $given = if ($Existing) { @{ Board = 'octo/5' } } else { @{} }

        $run = Invoke-Command setup -Arguments (@{ Root = $script:repo.Work } + $given)

        $run.Exit | Should -Be 1
        $run.Error | Should -Match 'HTTP 503'
        $board = "octo/$($global:FakeGitHub.Project.Number)"
        $run.Error | Should -Match ([regex]::Escape("pwsh -NoProfile -File .github/orchestrator/setup.ps1 -Root $($script:repo.Work) -Board $board"))
        $global:FakeGitHub.RepoLabels.Count | Should -Be 0

        $again = Invoke-Command setup -Arguments @{ Root = $script:repo.Work; Board = $board }

        $again.Exit | Should -Be 0 -Because $again.Output
        $settings = Get-FakeBoardSettings
        foreach ($key in $settings.Keys) { $global:FakeGitHub.Variables[$key] | Should -Be $settings[$key] -Because $key }
        $global:FakeGitHub.Variables.Contains('KANBAN_PRIORITY_OPT_P4') | Should -Be (-not $Existing)
        @($global:FakeGitHub.Calls | Where-Object { $_ -like 'gh project create *' }) | Should -HaveCount $Creates
    }

    It 'only warns when the runner profile is not saved' {
        $script:repo = Start-Journey -Name 'Commands: setup cannot save the runner profile'
        Set-FakeBoardVariables
        Set-FakeGhFailure -Match 'variable set KANBAN_RUNNER_PROFILE ' -Times 99

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $run.Output | Should -Match 'Could not set the Actions variable KANBAN_RUNNER_PROFILE'
        $global:FakeGitHub.RepoLabels.Count | Should -BeGreaterThan 0
    }
}

Describe 'Project journey: setup makes a copy of the template the project''s own' {
    BeforeAll {
        # The template record's shape, text form and the Pester decision, and a version's form and
        # order, as the Commands read them.
        . (Join-Path $script:Commands 'TemplateRecord.ps1')
        . (Join-Path $script:Commands 'TemplateVersion.ps1')

        # A repository created from the template: this repository's files, committed and
        # pushed (the template's starting repository, built once per run and copied for
        # each journey), with the board its Actions variables name. -Repository is what GitHub answers for
        # it: name, description and template_repository (none in the template itself).
        # -TemplateCommit starts it from that commit's files instead of those on disk, with
        # the .env that the setup of a version before #754 still needs.
        function Start-ProjectCopy {
            param([string]$Name, [hashtable]$Repository = @{}, [string]$TemplateCommit = '')
            $repo = Start-Journey -Name $Name -Template -TemplateCommit $TemplateCommit
            # The template's licence line names a person. The files copied here may be a
            # project's already (this suite runs in every project), so give the copy the
            # template's shape: a licence line that names no project, and no template record.
            $licence = Join-Path $repo.Work 'LICENSE'
            [IO.File]::WriteAllText($licence, ([IO.File]::ReadAllText($licence) -replace '(?m)^Copyright \(c\) [^\r\n]*', 'Copyright (c) 2026 Template Owner'))
            . (Join-Path $script:Commands 'TemplateRecord.ps1')
            $record = Join-Path $repo.Work $TemplateRecordPath
            if (Test-Path -LiteralPath $record) { Remove-Item -LiteralPath $record -Force }
            $null = Save-FakeRepoWork -Repo $repo -Message 'chore: the template''s shape'
            $null = & git -C $repo.Work push --quiet origin HEAD 2>&1
            Set-FakeBoardVariables
            if ($TemplateCommit) { Set-Content -LiteralPath (Join-Path $repo.Work '.env') -Value "KANBAN_PROJECT_NUMBER=5`nKANBAN_PROJECT_OWNER=octo`n" }
            $template = Get-ProjectName -Root $repo.Work
            $repo | Add-Member -NotePropertyName Template -NotePropertyValue $template
            foreach ($key in $Repository.Keys) { $global:FakeGitHub.RepoSettings[$key] = $Repository[$key] }
            return $repo
        }

        # GitHub's answer for a repository created from the template: its name, its
        # description and the template it came from (the journey's bare repository, on
        # -TemplateBranch: the default branch, or a branch of its own standing in for the
        # template's default branch).
        function Set-CreatedFromTemplate {
            param([string]$Name, $Description, [string]$TemplateBranch = $script:repo.Branch)
            $global:FakeGitHub.RepoSettings['name'] = $Name
            $global:FakeGitHub.RepoSettings['description'] = $Description
            $global:FakeGitHub.RepoSettings['template_repository'] = [ordered]@{
                name = $script:repo.Template; full_name = "octo/$($script:repo.Template)"; clone_url = $script:repo.Remote; default_branch = $TemplateBranch
                html_url = "https://github.com/octo/$($script:repo.Template)"
            }
        }

        # The template record on -Branch of the project's remote, read as JSON ($null when none).
        function Get-RemoteRecord {
            param([string]$Branch = 'template-update')
            $text = Get-RemoteFileContent -Repo $script:repo -Branch $Branch -Path '.github/template-record.json'
            if (-not $text) { return $null }
            return $text | ConvertFrom-Json -AsHashtable
        }

        # The record a template commit gives: every file under the template-owned paths
        # its own update.ps1 lists, with its blob id, as git lists them there.
        function Get-ExpectedRecordFiles {
            param([string]$Sha)
            . (Join-Path $script:Commands 'TemplateRecord.ps1')
            $source = (git --git-dir $script:repo.Remote show "${Sha}:.github/orchestrator/update.ps1") -join "`n"
            $owned = @(Read-TemplateOwnedPaths -Text $source -Ref $Sha)
            $files = [ordered]@{}
            foreach ($line in @(git --git-dir $script:repo.Remote -c core.quotePath=false ls-tree -r $Sha -- @owned)) {
                if ($line -match '^\d+ blob ([0-9a-f]+)\t(.+)$') { $files[$Matches[2]] = $Matches[1] }
            }
            return $files
        }

        # A copy set up as a project and pushed, whose template — the branch
        # template-main of the journey's bare repository, started from the copy as
        # GitHub made it, which setup's record names ($script:templateStart) — moves on
        # by -TemplateFiles, released as version -Tag. -ProjectFiles are the project's
        # own changes on its default branch ($null removes a file). Returns the project's
        # own files as they are on its default branch.
        function Start-ProjectBehindTemplate {
            param([string]$Name, [hashtable]$TemplateFiles, [hashtable]$ProjectFiles = @{}, [string]$Tag = 'v1.0.0')
            $script:repo = Start-ProjectCopy -Name $Name
            Set-CreatedFromTemplate -Name 'acme' -Description 'Acme' -TemplateBranch 'template-main'
            $global:FakeGitHub.TemplateRuns = @()
            $script:templateStart = "$(git --git-dir $script:repo.Remote rev-parse "refs/heads/$($script:repo.Branch)")".Trim()
            $null = & git --git-dir $script:repo.Remote update-ref refs/heads/template-main $script:templateStart 2>&1
            $setup = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }
            $setup.Exit | Should -Be 0 -Because $setup.Output
            $null = Push-TemplateCommit -Message 'docs: the template moves on' -Files $TemplateFiles -Tag $Tag
            Add-Content -LiteralPath (Join-Path $script:repo.Work '.github/allowed-web-domains.txt') -Value 'docs.acme.example'
            foreach ($path in $ProjectFiles.Keys) {
                $full = Join-Path $script:repo.Work $path
                if ($null -eq $ProjectFiles[$path]) { Remove-Item -LiteralPath $full -Force; continue }
                Set-Content -LiteralPath $full -Value $ProjectFiles[$path] -Encoding utf8NoBOM -NoNewline
            }
            $null = Save-FakeRepoWork -Repo $script:repo -Message 'chore: the project is its own'
            $null = & git -C $script:repo.Work push --quiet origin HEAD 2>&1
            $kept = @{}
            foreach ($path in @('README.md', 'CONTEXT.md', '.github/allowed-web-domains.txt', '.github/CODEOWNERS', 'pyproject.toml')) {
                $kept[$path] = Get-RemoteFileContent -Repo $script:repo -Branch $script:repo.Branch -Path $path
            }
            $script:setupRecord = Get-RemoteFileContent -Repo $script:repo -Branch $script:repo.Branch -Path '.github/template-record.json'
            $script:setupRecord | Should -Not -BeNullOrEmpty -Because 'setup''s claim writes the first record'
            $global:FakeGitHub.Calls.Clear()
            $global:FakeGitHub.Changes.Clear()
            return $kept
        }

        # The template's lib/Config.ps1 with one more protected path, docs/protected/*, which
        # the project's running Command does not know.
        function Get-ConfigWithNewPath {
            $config = Get-Content -LiteralPath (Join-Path $script:Commands 'lib/Config.ps1') -Raw
            $config | Should -Not -Match 'docs/protected/' -Because 'the running Command''s own list predates the new path'
            $newer = $config -replace '(?m)^(    GovernancePaths = @\(\r?\n)', "`$1        'docs/protected/*',`n"
            $newer | Should -Match "'docs/protected/\*'"
            return $newer
        }

        # check-codeowners.ps1 of the update branch on the branch's own tree, as { Exit; Output },
        # with Owners, the exact text of its code-owners file, line endings included.
        # In a process of its own: in this one it would read the path list already loaded.
        function Invoke-BranchCodeOwnersCheck {
            $tree = Join-Path ([IO.Path]::GetTempPath()) "update-tree-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
            $null = & git -C $script:repo.Work fetch --quiet origin '+refs/heads/template-update:refs/remotes/origin/template-update' 2>&1
            $null = & git -C $script:repo.Work worktree add --quiet --detach $tree 'refs/remotes/origin/template-update' 2>&1
            try {
                Push-Location -LiteralPath $tree
                try { $out = & pwsh -NoProfile -File (Join-Path $tree '.github/checks/check-codeowners.ps1') 2>&1 | Out-String } finally { Pop-Location }
                return [pscustomobject]@{ Exit = $LASTEXITCODE; Output = $out; Owners = [IO.File]::ReadAllText((Join-Path $tree '.github/CODEOWNERS')) }
            } finally {
                $null = & git -C $script:repo.Work worktree remove --force $tree 2>&1
                $global:LASTEXITCODE = 0
            }
        }

        function Get-UpdatePullRequests {
            return @($global:FakeGitHub.PullRequests | Where-Object { $_.Head -eq 'template-update' })
        }

        function Get-ProjectName {
            param([string]$Root)
            $found = (Get-Content -LiteralPath (Join-Path $Root 'pyproject.toml') -Raw) -match '(?m)^name = "([^"]*)"'
            if (-not $found) { throw "pyproject.toml in $Root has no project name" }
            return $Matches[1]
        }

        function Read-ProjectFile {
            param([string]$Path)
            return Get-Content -LiteralPath (Join-Path $script:repo.Work $Path) -Raw
        }

        function Get-ChangedFiles {
            return @(git -C $script:repo.Work status --porcelain)
        }

        # The newest version of the template in this repository's own clone: the highest
        # version tag on the commit under test or an ancestor of it, as { Sha; Version }.
        # With none it throws, naming the command that fetches the tags. No CI run or release
        # is read: that takes the network.
        function Get-NewestVersion {
            param([string]$Root = $PSScriptRoot)
            $tags = @(git -C $Root show-ref --tags -d)
            $global:LASTEXITCODE = 0   # show-ref exits 1 when there is no tag
            $newest = Select-TemplateVersion -Versions @(ConvertFrom-TagLines -Lines $tags) -BranchCommits @(git -C $Root rev-list HEAD) -Passed { $true }
            if ($newest) { return $newest }
            $fetch = if ("$(git -C $Root rev-parse --is-shallow-repository)".Trim() -eq 'true') { 'git fetch --unshallow --tags origin' } else { 'git fetch --tags origin' }
            throw "This clone has no version tag (v<major>.<minor>.<patch>) in the history of HEAD, so the update from the newest version cannot be tested. Fetch the tags: $fetch"
        }

        # This file, as the template's repository holds it.
        $script:JourneyFile = 'tests/journeys/Commands.Tests.ps1'

        # Pure: whether a clone is a copy of the template, as GitHub makes one: a single
        # commit with no parent that already holds the whole template, this journey
        # included, while the template's own history began before it. Every root commit
        # must hold it. A shallow clone, whose oldest commit only looks like a root, or no
        # root read, is never a copy: in doubt the journey runs, or fails.
        function Test-UnclaimedCopy {
            param([bool]$Shallow, [bool[]]$RootsHoldJourney = @())
            return -not $Shallow -and $RootsHoldJourney.Count -gt 0 -and $RootsHoldJourney -notcontains $false
        }

        # Test-UnclaimedCopy on what local git says of the repository at -Root; $false
        # when a read fails.
        function Test-UnclaimedCopyClone {
            param([string]$Root = $PSScriptRoot)
            $shallow = "$(git -C $Root rev-parse --is-shallow-repository 2>$null)".Trim()
            $failed = $LASTEXITCODE -ne 0
            $commits = @(git -C $Root rev-list --max-parents=0 HEAD 2>$null)
            $failed = $failed -or $LASTEXITCODE -ne 0
            $held = @(foreach ($commit in $commits) {
                $found = @(git -C $Root ls-tree --full-tree --name-only $commit -- $script:JourneyFile 2>$null)
                $failed = $failed -or $LASTEXITCODE -ne 0
                $found.Count -gt 0
            })
            $global:LASTEXITCODE = 0
            if ($failed) { return $false }
            return Test-UnclaimedCopy -Shallow ($shallow -cne 'false') -RootsHoldJourney $held
        }

        # The jobs of the CI workflow under test, read by the repository tests' own reader.
        function Get-WorkflowJobs {
            $root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).ProviderPath
            $read = 'import sys; from pathlib import Path; sys.path.insert(0, sys.argv[1]); from workflow_text import job_names, without_comments; ' +
                    'print("\n".join(job_names(without_comments(Path(sys.argv[2]).read_text(encoding="utf-8")))))'
            $out = & uv run --project $root python -c $read (Join-Path $root 'tests/repository') (Join-Path $root '.github/workflows/ci.yml') 2>&1
            if ($LASTEXITCODE -ne 0) { throw "The jobs of ci.yml could not be read: $($out | Out-String)" }
            return @($out | Where-Object { $_ -is [string] })
        }

        # A project's gates on the checkout at -Folder: the template's repository tests, then
        # every check, each run as { Name; Exit; Output }. The checkout runs on its own
        # environment, and as the current location: some checks find the repository from it.
        # Only the template-owned tests/repository/ runs — the outer full test run already
        # runs every application test with the src/ gate — so the time does not grow with the
        # project's tests/app/ or src/. Never Pester, which the outer run has done.
        function Invoke-ProjectGates {
            param([Parameter(Mandatory)][string]$Folder)
            $saved = $env:UV_PROJECT
            Push-Location -LiteralPath $Folder
            try {
                $env:UV_PROJECT = $null
                $out = & uv run --project $Folder pytest tests/repository 2>&1
                [pscustomobject]@{ Name = 'repository tests'; Exit = $LASTEXITCODE; Output = ($out | Out-String) }
                foreach ($check in Get-ChildItem -LiteralPath (Join-Path $Folder '.github/checks') -Filter 'check-*.ps1' | Sort-Object Name) {
                    $out = & pwsh -NoProfile -File $check.FullName 2>&1
                    [pscustomobject]@{ Name = $check.Name; Exit = $LASTEXITCODE; Output = ($out | Out-String) }
                }
            } finally {
                Pop-Location
                $env:UV_PROJECT = $saved
            }
        }
    }

    AfterEach { Stop-Journey $script:repo }

    It 'writes the name and description into pyproject.toml, the lock file, the licence and the README, replaces the code owners, starts at version 0.1.0 with the newest release''s files, and a second run changes nothing' {
        $script:repo = Start-ProjectCopy -Name 'Projects: setup claims a copy'
        Set-CreatedFromTemplate -Name 'Acme_Widget' -Description 'Widgets for "everyone"' -TemplateBranch 'template-main'
        # The template released 7.8.9, then moved on: one file added, one changed, one removed.
        $release = Push-TemplateCommit -Tag 'v7.8.9' -Files @{
            'pyproject.toml' = ((Read-ProjectFile 'pyproject.toml') -replace '(?m)^version = "[^"]*"', 'version = "7.8.9"')
            'uv.lock' = ((Read-ProjectFile 'uv.lock') -replace '(version = ")[^"]*("\r?\nsource = \{ editable = "\." \})', '${1}7.8.9$2')
            'docs/released.md' = "# Released`n"; 'docs/[odd] name é.md' = "# Released`n"
            '.github/orchestrator.conf' = "# What merges without you.`nMERGE_MODE=auto`n"
        }
        $lockBefore = @(git --git-dir $script:repo.Remote show "${release}:uv.lock")
        $tip = Push-TemplateCommit -Message 'feat: unreleased work' -Files @{
            'docs/unreleased.md' = "# Unreleased`n"; 'docs/ünreleased [1].md' = "# Unreleased`n"
            'docs/released.md' = $null; 'src/main.py' = "raise SystemExit('unreleased')`n"
        }
        # The copy as GitHub made it from that main, with the template's own code owners, and
        # a file the person added.
        $null = & git -C $script:repo.Work fetch --quiet origin template-main 2>&1
        $null = & git -C $script:repo.Work checkout --quiet $tip -- . 2>&1
        Set-Content -LiteralPath (Join-Path $script:repo.Work '.github/CODEOWNERS') -Value "* @template-owner`n" -NoNewline
        Set-Content -LiteralPath (Join-Path $script:repo.Work 'docs/mine.md') -Value "# Mine`n" -NoNewline
        $null = Save-FakeRepoWork -Repo $script:repo -Message 'chore: the copy, and a file of my own'
        Test-Path -LiteralPath (Join-Path $script:repo.Work 'docs/unreleased.md') | Should -BeTrue
        # Untracked, and core.ignorecase unset: a name that differs from the release's
        # docs/released.md only in letter case is another file.
        Set-Content -LiteralPath (Join-Path $script:repo.Work 'docs/Released.md') -Value 'My own.'

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        Get-ProjectName -Root $script:repo.Work | Should -Be 'Acme_Widget'
        Read-ProjectFile 'pyproject.toml' | Should -Match '(?m)^description = "Widgets for \\"everyone\\""$'
        $lock = Read-ProjectFile 'uv.lock'
        Read-ProjectFile 'pyproject.toml' | Should -Match '(?m)^version = "0\.1\.0"$' -Because 'a project starts at its own version, not the template''s 7.8.9'
        $lock | Should -Match '(?m)^name = "acme-widget"\r?\nversion = "0\.1\.0"\r?\nsource = \{ editable = "\." \}'
        $lockAfter = @($lock.TrimEnd("`n") -split "`n")
        $lockAfter.Count | Should -Be $lockBefore.Count
        @(0..($lockBefore.Count - 1) | Where-Object { $lockAfter[$_] -cne $lockBefore[$_] }) | Should -HaveCount 2 -Because 'only the root package''s name and version change'
        # The release's files, not the template's main; the person's own file stays.
        foreach ($path in 'docs/unreleased.md', 'docs/ünreleased [1].md') { Test-Path -LiteralPath (Join-Path $script:repo.Work $path) | Should -BeFalse -Because "$path is not released" }
        foreach ($path in 'docs/released.md', 'docs/[odd] name é.md', 'docs/mine.md') { Test-Path -LiteralPath (Join-Path $script:repo.Work $path) | Should -BeTrue -Because $path }
        (Read-ProjectFile 'docs/Released.md').Trim() | Should -Be 'My own.'
        Read-ProjectFile 'docs/released.md' | Should -Match '^# Released'
        Read-ProjectFile 'src/main.py' | Should -Not -Match 'unreleased'
        @(git -C $script:repo.Work tag --list) | Should -BeNullOrEmpty -Because 'the template''s tags are never stored in the project'
        $lock | Should -Not -Match ('(?m)^name = "' + [regex]::Escape($script:repo.Template) + '"\r?\nversion = "[^"]*"\r?\nsource = \{ editable')
        $licence = Read-ProjectFile 'LICENSE'
        $licence | Should -Match '^MIT License'
        @($licence -split '\r?\n' | Where-Object { $_ -like 'Copyright*' }) | Should -Be @("Copyright (c) $((Get-Date).Year) Acme_Widget contributors")
        $readme = Read-ProjectFile 'README.md'
        $readme | Should -Match '^# Acme_Widget\r?\n\r?\n## Purpose\r?\n\r?\nWidgets for "everyone"\r?\n'
        @([regex]::Matches($readme, '(?m)^## (.+?)\r?$') | ForEach-Object { $_.Groups[1].Value }) | Should -Be @('Purpose', 'Run it', 'How it works', 'Status')
        $readme | Should -Match ([regex]::Escape('(.github/orchestrator/README.md)'))
        $readme | Should -Match ([regex]::Escape('(TEMPLATE.md)')) -Because 'the project README sends readers to TEMPLATE.md for the template''s map and constraints'
        $readme | Should -Match ('(?m)^\| \[`CONTEXT\.md`\]\(CONTEXT\.md\) \| ' + [regex]::Escape("This project's own")) -Because 'CONTEXT.md is the project''s own map'
        $owners = Read-ProjectFile '.github/CODEOWNERS'
        $owners | Should -Not -Match '@template-owner'
        Read-ProjectFile '.github/orchestrator.conf' | Should -BeExactly "# What merges without you.`nMERGE_MODE=controlled`n" -Because 'a new project starts at controlled, whatever the template''s own mode is'
        $owners | Should -Match "(?m)^AGENTS\.md @$($global:FakeGitHub.Login)\r?$"
        # The first template record: the release's commit, with the blob id of every
        # template-owned file there, in the record's one text form.
        $head = $release
        $text = Read-ProjectFile '.github/template-record.json'
        $record = $text | ConvertFrom-Json -AsHashtable
        @($record.Keys) | Should -Be @('template', 'commit', 'files')
        $record.template | Should -Be "octo/$($script:repo.Template)"
        $record.commit | Should -Match '^[0-9a-f]{40}$'
        $record.commit | Should -Be $head
        $expected = Get-ExpectedRecordFiles -Sha $head
        $expected.Count | Should -BeGreaterThan 10
        @($record.files.Keys) | Should -Be @($expected.Keys)
        foreach ($path in $expected.Keys) { $record.files[$path] | Should -Be $expected[$path] -Because $path }
        $text | Should -Be (Format-TemplateRecordText -Record (ConvertTo-TemplateRecord -Template "octo/$($script:repo.Template)" -Commit $head -TreeLines @(
            git -C $script:repo.Work -c core.quotePath=false ls-tree -r $release -- @(Read-TemplateOwnedPaths -Text (Read-ProjectFile '.github/orchestrator/update.ps1') -Ref 'HEAD'))))
        Get-JourneyLog | Should -Match ([regex]::Escape('.github/template-record.json written'))
        Get-JourneyLog | Should -Not -Match 'has no release to take'
        $removed = @((Get-JourneyLog) -split '\r?\n' | Where-Object { $_ -match 'Removing' })
        $removed | Should -HaveCount 1
        foreach ($path in 'docs/unreleased.md', 'docs/ünreleased [1].md') { $removed[0] | Should -Match ([regex]::Escape($path)) }
        $removed[0] | Should -Not -Match 'docs/mine\.md'

        $null = Save-FakeRepoWork -Repo $script:repo -Message 'chore: set up'
        $again = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $again.Exit | Should -Be 0 -Because $again.Output
        Get-ChangedFiles | Should -BeNullOrEmpty -Because 'a second run writes no project file'
        Assert-FakeGitHubClean
    }

    It 'changes no project file in the template repository itself' {
        $script:repo = Start-ProjectCopy -Name 'Projects: setup in the template' -Repository @{ name = 'agentic-sdlc'; description = 'The template' }

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        Get-ChangedFiles | Should -BeNullOrEmpty
        Test-Path -LiteralPath (Join-Path $script:repo.Work '.github/template-record.json') | Should -BeFalse -Because 'a missing record means the template itself'
        Assert-FakeGitHubClean
    }

    It 'writes the placeholder description when the repository has none' {
        $script:repo = Start-ProjectCopy -Name 'Projects: setup without a description'
        Set-CreatedFromTemplate -Name 'quiet-app' -Description $null

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        Read-ProjectFile 'pyproject.toml' | Should -Match '(?m)^description = "Add your description here"$'
        Read-ProjectFile 'README.md' | Should -Match '## Purpose\r?\n\r?\nAdd your description here\r?\n'
    }

    It 'claims nothing when it cannot read the GitHub login, so a later run claims it all' {
        $script:repo = Start-ProjectCopy -Name 'Projects: setup without a login'
        Set-CreatedFromTemplate -Name 'acme' -Description 'x'
        $global:FakeGitHub.Login = ''

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        Get-ChangedFiles | Should -BeNullOrEmpty
    }

    It 'claims nothing when <Case>, names it, and a later run claims it all' -ForEach @(
        @{ Case = 'it cannot read the template''s head'; Says = 'Could not read the head of octo/<template>''s main'; Also = 'HTTP 404'
           Break = { $global:FakeGitHub.FailTemplateHead = $true }; Mend = { $global:FakeGitHub.FailTemplateHead = $false } }
        @{ Case = 'it cannot read the releases'; Says = 'Could not read the releases of octo/<template>'; Also = 'HTTP 503'
           Break = { Set-FakeGhFailure -Match 'repos/[^ ]+/releases' -Times 3 }; Mend = { } }
        @{ Case = 'it cannot fetch the template'; Says = 'git fetch'; Also = 'no-such\.git'
           Break = { $global:FakeGitHub.RepoSettings['template_repository'].clone_url = Join-Path $script:repo.Root 'no-such.git' }
           Mend = { $global:FakeGitHub.RepoSettings['template_repository'].clone_url = $script:repo.Remote } }
        @{ Case = 'the release would overwrite an uncommitted change'; Says = 'Uncommitted changes would be lost, commit or undo them first: AGENTS.md'; Also = 'Nothing claimed'
           Break = {
               Publish-TemplateRelease -Tag 'v1.0.0' -Sha "$(git --git-dir $script:repo.Remote rev-parse "refs/heads/$($script:repo.Branch)")".Trim()
               Add-Content -LiteralPath (Join-Path $script:repo.Work 'AGENTS.md') -Value 'Not committed yet.'
           }
           Mend = { $null = & git -C $script:repo.Work checkout --quiet -- AGENTS.md 2>&1 } }
        # AGENTS.md differs, `tests` is a file where the release has a folder, and a folder
        # stands where it has the file SECURITY.md; the untracked TEMPLATE.md equals the release's.
        @{ Case = 'the release would overwrite files git does not track'
           Says = 'Files git does not track would be lost, move or delete them first: AGENTS.md, SECURITY.md/mine.txt, tests'; Also = 'Nothing claimed'
           Mine = @('AGENTS.md', 'SECURITY.md/mine.txt', 'tests')
           Break = {
               Publish-TemplateRelease -Tag 'v1.0.0' -Sha "$(git --git-dir $script:repo.Remote rev-parse "refs/heads/$($script:repo.Branch)")".Trim()
               $null = & git -C $script:repo.Work rm -r --quiet --cached -- AGENTS.md TEMPLATE.md SECURITY.md tests 2>&1
               $null = & git -C $script:repo.Work commit --quiet -m 'chore: untrack my files' 2>&1
               foreach ($path in 'SECURITY.md', 'tests') { Remove-Item -LiteralPath (Join-Path $script:repo.Work $path) -Recurse -Force }
               $null = New-Item -ItemType Directory -Path (Join-Path $script:repo.Work 'SECURITY.md')
               foreach ($path in $Mine) { Set-Content -LiteralPath (Join-Path $script:repo.Work $path) -Value 'My own.' }
           }
           Mend = { foreach ($path in 'AGENTS.md', 'SECURITY.md', 'tests') { Move-Item -LiteralPath (Join-Path $script:repo.Work $path) -Destination (Join-Path $script:repo.Root "mine-$path") } } }
        # With core.ignorecase true: `Tests` is a file where the release has the folder `tests`,
        # agents.md differs, a folder stands where it has SECURITY.md, and context.md equals
        # the release's CONTEXT.md. Git lists no case variant of a path still in the index.
        @{ Case = 'the release would overwrite files whose names differ only in letter case'
           Says = 'Files git does not track would be lost, move or delete them first: Tests, agents.md, security.md/mine.txt'; Also = 'Nothing claimed'
           Mine = @('Tests', 'agents.md', 'security.md/mine.txt')
           Break = {
               Publish-TemplateRelease -Tag 'v1.0.0' -Sha "$(git --git-dir $script:repo.Remote rev-parse "refs/heads/$($script:repo.Branch)")".Trim()
               $null = & git -C $script:repo.Work config core.ignorecase true 2>&1
               $null = & git -C $script:repo.Work rm -r --quiet --cached -- AGENTS.md CONTEXT.md SECURITY.md tests 2>&1
               $null = & git -C $script:repo.Work commit --quiet -m 'chore: untrack my files' 2>&1
               Move-Item -LiteralPath (Join-Path $script:repo.Work 'CONTEXT.md') -Destination (Join-Path $script:repo.Work 'context.md')
               foreach ($path in 'AGENTS.md', 'SECURITY.md', 'tests') { Remove-Item -LiteralPath (Join-Path $script:repo.Work $path) -Recurse -Force }
               $null = New-Item -ItemType Directory -Path (Join-Path $script:repo.Work 'security.md')
               foreach ($path in $Mine) { Set-Content -LiteralPath (Join-Path $script:repo.Work $path) -Value 'My own.' }
           }
           Mend = { foreach ($path in 'Tests', 'agents.md', 'security.md') { Move-Item -LiteralPath (Join-Path $script:repo.Work $path) -Destination (Join-Path $script:repo.Root "mine-$path") } } }
        # A file the claim always writes anew is the person's own while git does not track it.
        @{ Case = 'the release would overwrite a file git ignores'
           Says = 'Files git does not track would be lost, move or delete them first: README.md'; Also = 'Nothing claimed'; Mine = @('README.md')
           Break = {
               Publish-TemplateRelease -Tag 'v1.0.0' -Sha "$(git --git-dir $script:repo.Remote rev-parse "refs/heads/$($script:repo.Branch)")".Trim()
               $null = & git -C $script:repo.Work rm --quiet --cached -- README.md 2>&1
               $null = & git -C $script:repo.Work commit --quiet -m 'chore: untrack my file' 2>&1
               Add-Content -LiteralPath (Join-Path $script:repo.Work '.git/info/exclude') -Value 'README.md'
               Set-Content -LiteralPath (Join-Path $script:repo.Work 'README.md') -Value 'My own.'
           }
           Mend = { Move-Item -LiteralPath (Join-Path $script:repo.Work 'README.md') -Destination (Join-Path $script:repo.Root 'mine.md') } }
    ) {
        $script:repo = Start-ProjectCopy -Name "Projects: setup claims nothing — $Case"
        Set-CreatedFromTemplate -Name 'acme' -Description 'x'
        & $Break
        $before = Get-ChangedFiles

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        Get-JourneyLog | Should -Match ([regex]::Escape($Says.Replace('<template>', $script:repo.Template)))
        Get-JourneyLog | Should -Match $Also
        Get-JourneyLog | Should -Not -Match 'has no release to take' -Because 'a failed read is never "no release"'
        Get-ChangedFiles | Should -Be $before -Because 'no file is written'
        foreach ($path in @($Mine | Where-Object { $_ })) { (Read-ProjectFile $path).Trim() | Should -Be 'My own.' -Because "git status does not show what an untracked $path holds" }

        & $Mend
        $again = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $again.Exit | Should -Be 0 -Because $again.Output
        Get-JourneyLog | Should -Not -Match 'Removing' -Because 'the copy holds no unreleased file'
        Get-ProjectName -Root $script:repo.Work | Should -Be 'acme'
        (Read-ProjectFile '.github/template-record.json' | ConvertFrom-Json).commit |
            Should -Be "$(git --git-dir $script:repo.Remote rev-parse "refs/heads/$($script:repo.Branch)")".Trim()
    }

    It 'in a copy set up as a project, a change under src/ only runs no Pester and a changed template file runs it' {
        $script:repo = Start-ProjectCopy -Name 'Projects: Pester in a set-up copy'
        Set-CreatedFromTemplate -Name 'pester-free' -Description 'Skips the template''s Pester tests'
        $setup = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }
        $setup.Exit | Should -Be 0 -Because $setup.Output
        $null = Save-FakeRepoWork -Repo $script:repo -Message 'chore: make pester-free the project''s own'
        $null = & git -C $script:repo.Work push --quiet origin HEAD 2>&1
        $null = & git -C $script:repo.Work fetch --quiet origin 2>&1
        $null = & git -C $script:repo.Work remote set-head origin $script:repo.Branch 2>&1
        Set-Content -LiteralPath (Join-Path $script:repo.Work 'src/extra.py') -Value "x = 1`n" -Encoding utf8NoBOM
        # pytest is a `uv` stand-in on PATH: the decision is what is under test.
        $stubs = Join-Path $script:repo.Root 'uv-stand-in'
        $null = New-Item -ItemType Directory -Force -Path $stubs
        Set-Content -LiteralPath (Join-Path $stubs 'uv.ps1') -Value "#Requires -Version 7.0`nWrite-Output 'pytest stand-in'`nexit 0`n"

        $saved = $env:PATH
        try {
            $env:PATH = "$stubs$([IO.Path]::PathSeparator)$env:PATH"
            $output = (& pwsh -NoProfile -File (Join-Path $script:repo.Work '.github/orchestrator/test.ps1') 2>&1 | ForEach-Object { "$_" }) -join "`n"
        } finally {
            $env:PATH = $saved
            $global:LASTEXITCODE = 0
        }

        @($output -split "`n" | Where-Object { $_ -match '^Pester  ' }) | Should -Be @('Pester  skipped  no template file touched') -Because $output
        $output | Should -Not -Match '━━━ Pester' -Because 'no Pester test runs'

        # A changed template-owned file differs from setup's record: Pester runs.
        Add-Content -LiteralPath (Join-Path $script:repo.Work 'AGENTS.md') -Value 'A project edit.'
        $record = Read-TemplateRecord -Text (Read-ProjectFile '.github/template-record.json')
        $owned = @(Read-TemplateOwnedPaths -Text (Read-ProjectFile '.github/orchestrator/update.ps1') -Ref 'HEAD')
        $blob = "$(git -C $script:repo.Work hash-object AGENTS.md)".Trim()
        $decision = Get-PesterDecision -Record $record -BaseResolved $true -Touched @('AGENTS.md', 'src/extra.py') -Owned $owned -TreeBlobs @{ 'AGENTS.md' = $blob }
        $decision.Run | Should -BeTrue
        $decision.Reason | Should -Be "template files differ from $($record.Commit.Substring(0, 7)): AGENTS.md"
    }

    It 'a project that keeps the template''s name is claimed once: a second run keeps its edited README and code owners' {
        $script:repo = Start-ProjectCopy -Name 'Projects: setup with the template''s name'
        Set-CreatedFromTemplate -Name $script:repo.Template -Description 'Same name'

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        Read-ProjectFile 'README.md' | Should -Match "^# $([regex]::Escape($script:repo.Template))\r?\n\r?\n## Purpose\r?\n\r?\nSame name"
        Set-Content -LiteralPath (Join-Path $script:repo.Work 'README.md') -Value "# Our own README`n" -NoNewline
        Add-Content -LiteralPath (Join-Path $script:repo.Work '.github/CODEOWNERS') -Value '/docs/ @someone-else'
        $null = Save-FakeRepoWork -Repo $script:repo -Message 'docs: the project edits its own files'

        $again = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $again.Exit | Should -Be 0 -Because $again.Output
        Get-ChangedFiles | Should -BeNullOrEmpty -Because 'the licence line already names the project, so it is claimed'
    }

    It 'writes the description literally on a CRLF checkout, with a $ in it' {
        $script:repo = Start-ProjectCopy -Name 'Projects: setup on a CRLF checkout'
        foreach ($file in 'pyproject.toml', 'LICENSE') {
            $full = Join-Path $script:repo.Work $file
            [IO.File]::WriteAllText($full, ([IO.File]::ReadAllText($full) -replace '\r?\n', "`r`n"))
        }
        Set-CreatedFromTemplate -Name 'crlf-app' -Description 'Costs $$ less, $_ and $& too'

        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $pyproject = Read-ProjectFile 'pyproject.toml'
        $pyproject | Should -Match '(?m)^name = "crlf-app"\r$'
        $pyproject | Should -Match ('(?m)^description = "' + [regex]::Escape('Costs $$ less, $_ and $& too') + '"\r$')
        Read-ProjectFile 'LICENSE' | Should -Match "(?m)^Copyright \(c\) $((Get-Date).Year) crlf-app contributors\r$"
    }

    It 'the template-update Command brings TEMPLATE.md to a project with the old single CONTEXT.md, keeps the project''s own and lists the template rows to remove' {
        $guide = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../.github/orchestrator/README.md') -Raw) + "`nA newer template.`n"
        # Before the split, the project's one CONTEXT.md held the template's rows; it has no TEMPLATE.md.
        $oldContext = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../TEMPLATE.md') -Raw) -replace '^# TEMPLATE\.md', '# CONTEXT.md'
        $kept = Start-ProjectBehindTemplate -Name 'Projects: the template-update Command' -TemplateFiles @{
            '.github/orchestrator/README.md' = $guide
            'README.md' = "# The template's front door, renewed`n"
            '.github/allowed-web-domains.txt' = "docs.github.com`n"
            '.github/CODEOWNERS' = "* @template-owner`n"
            'CONTEXT.md' = "# The template's own CONTEXT.md`n"
        } -ProjectFiles @{ 'CONTEXT.md' = $oldContext; 'TEMPLATE.md' = $null }
        $mainBefore = Get-RemoteHead -Repo $script:repo -Branch $script:repo.Branch

        $run = Invoke-Command update -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $prs = Get-UpdatePullRequests
        $prs | Should -HaveCount 1
        $pr = $prs[0]
        $pr.State | Should -Be 'OPEN'
        $pr.Base | Should -Be $script:repo.Branch
        $pr.Title | Should -Match ('^chore\(template\): take ' + [regex]::Escape($script:repo.Template) + ' v1\.0\.0 at [0-9a-f]{7}$')
        Get-RemoteCommits -Repo $script:repo -Branch 'template-update' | Should -Be @($pr.Title)
        Get-RemoteFiles -Repo $script:repo -Branch 'template-update' | Should -Be @('.github/orchestrator/README.md', '.github/template-record.json', 'TEMPLATE.md')
        # The template record, in the same commit: the commit taken and the blob id of
        # every template-owned file there.
        $taken = "$(git --git-dir $script:repo.Remote rev-parse refs/heads/template-main)".Trim()
        $pr.Title | Should -Match "at $($taken.Substring(0, 7))$"
        $record = Get-RemoteRecord
        @($record.Keys) | Should -Be @('template', 'commit', 'files')
        $record.template | Should -Be "octo/$($script:repo.Template)"
        $record.commit | Should -Be $taken
        $expected = Get-ExpectedRecordFiles -Sha $taken
        $expected.Count | Should -BeGreaterThan 10
        @($record.files.Keys) | Should -Be @($expected.Keys)
        foreach ($path in $expected.Keys) { $record.files[$path] | Should -Be $expected[$path] -Because $path }
        $pr.Body | Should -Not -Match 'template-record' -Because 'the changed paths are the template''s'
        Get-RemoteFileContent -Repo $script:repo -Branch 'template-update' -Path '.github/orchestrator/README.md' | Should -Match 'A newer template\.'
        Get-RemoteFileContent -Repo $script:repo -Branch 'template-update' -Path 'TEMPLATE.md' | Should -Match '^# TEMPLATE\.md'
        foreach ($path in $kept.Keys) {
            Get-RemoteFileContent -Repo $script:repo -Branch 'template-update' -Path $path | Should -Be $kept[$path] -Because "$path is the project's own"
        }
        $pr.Body | Should -Match ([regex]::Escape('- `.github/orchestrator/README.md` — modified'))
        $pr.Body | Should -Match ([regex]::Escape('- `TEMPLATE.md` — added')) -Because 'TEMPLATE.md is taken like any template-owned file'
        $pr.Body | Should -Match ([regex]::Escape('[the notes of v1.0.0](https://github.com/octo/template/releases/tag/v1.0.0)'))
        $pr.Body | Should -Match ([regex]::Escape("[all releases](https://github.com/octo/$($script:repo.Template)/releases)"))
        $pr.Body | Should -Match '## CONTEXT\.md: template rows to remove'
        $pr.Body | Should -Match '(?m)^- Module Map — orchestrator \(library\)$'
        $pr.Body | Should -Match '(?m)^- Architectural Constraints — UV only$'
        $pr.Body | Should -Match '(?m)^- Glossary — Stage$'
        $pr.Body | Should -Match '(?m)^- Issue-Type → Files Index — check change$'
        $pr.Body | Should -Match 'the context-budget check fails until they are removed'
        $pr.Body | Should -Match "Also trim the Module Map's ``tests`` row" -Because 'the old mixed tests row has a different key than the template tests row'
        $pr.Body | Should -Not -Match '(?m)^- \S.* — (Term|Module|Context|Working on\.\.\.)$' -Because 'a table''s header row is no template row'
        $pr.Body | Should -Not -Match '```diff' -Because 'nothing is left to copy by hand'
        $pr.Body | Should -Not -Match 'Closes #'
        # It belongs to no issue: no label, no issue touched; the default branch is not moved.
        @($global:FakeGitHub.Calls | Where-Object { $_ -match 'label' }) | Should -BeNullOrEmpty
        @($global:FakeGitHub.Changes) | Should -Be @("PR #$($pr.Number) opened from template-update")
        Get-RemoteHead -Repo $script:repo -Branch $script:repo.Branch | Should -Be $mainBefore
        # The caller's checkout is left as it was.
        @(git -C $script:repo.Work status --porcelain) | Should -BeNullOrEmpty
        @(git -C $script:repo.Work worktree list) | Should -HaveCount 1
        Assert-FakeGitHubClean

        # A second run, with nothing newer, opens no second pull request and pushes nothing.
        $head = Get-RemoteHead -Repo $script:repo -Branch 'template-update'
        $again = Invoke-Command update -Arguments @{ Root = $script:repo.Work }

        $again.Exit | Should -Be 0 -Because $again.Output
        Get-UpdatePullRequests | Should -HaveCount 1
        @($global:FakeGitHub.Changes) | Should -Be @("PR #$($pr.Number) opened from template-update")
        Get-RemoteHead -Repo $script:repo -Branch 'template-update' | Should -Be $head
        Assert-FakeGitHubClean
    }

    It 'the template-update Command rebuilds its own branch when the template moves on again, and leaves a branch with a person''s commit alone' {
        $guide = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../.github/orchestrator/README.md') -Raw)
        # The project's own CONTEXT.md, within its budget, with one template constraint not yet removed.
        $context = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../CONTEXT.md') -Raw) -replace '(?m)^(## Glossary)', "- **UV only** — never ``pip install``.`n`n`$1"
        $null = Start-ProjectBehindTemplate -Name 'Projects: the template moves on again' -TemplateFiles @{ '.github/orchestrator/README.md' = "$guide`nA newer template.`n" } -ProjectFiles @{ 'CONTEXT.md' = $context }
        $first = Invoke-Command update -Arguments @{ Root = $script:repo.Work }
        $first.Exit | Should -Be 0 -Because $first.Output
        $pr = (Get-UpdatePullRequests)[0]

        # The template moves on; the branch holds only the Command's own commit: rebuilt.
        $null = Push-TemplateCommit -Message 'feat: a newer check' -Files @{ '.github/checks/check-renewed.ps1' = "#Requires -Version 7.0`nexit 0`n" } -Tag 'v1.1.0'
        $second = Invoke-Command update -Arguments @{ Root = $script:repo.Work }

        $second.Exit | Should -Be 0 -Because $second.Output
        Get-UpdatePullRequests | Should -HaveCount 1
        $short = "$(git --git-dir $script:repo.Remote rev-parse --short=7 refs/heads/template-main)".Trim()
        $pr.Title | Should -Match "take $([regex]::Escape($script:repo.Template)) v1\.1\.0 at $short$"
        Get-RemoteCommits -Repo $script:repo -Branch 'template-update' | Should -Be @($pr.Title) -Because 'the branch is rebuilt as one commit'
        Get-RemoteFiles -Repo $script:repo -Branch 'template-update' | Should -Be @('.github/checks/check-renewed.ps1', '.github/orchestrator/README.md', '.github/template-record.json')
        (Get-RemoteRecord).commit | Should -Be "$(git --git-dir $script:repo.Remote rev-parse refs/heads/template-main)".Trim() -Because 'the rebuilt branch records the newer commit'
        $pr.Body | Should -Match ([regex]::Escape('- `.github/checks/check-renewed.ps1` — added'))
        $pr.Body | Should -Match '(?m)^- Architectural Constraints — UV only$'
        @([regex]::Matches($pr.Body, '(?m)^- [^`].* — ')) | Should -HaveCount 1 -Because 'only the one template row is left'
        $pr.Body | Should -Match 'with a commit on the `template-update` branch'
        $pr.Body | Should -Not -Match 'context-budget check fails' -Because 'CONTEXT.md is within its budget, so the check passes'

        # A person edits CONTEXT.md on the branch; the template moves on again.
        $null = Push-RemoteCommit -Repo $script:repo -Branch 'template-update' -Message 'docs: remove the template rows from CONTEXT.md' -Files @{ 'CONTEXT.md' = "# CONTEXT.md, by hand`n" }
        $handHead = Get-RemoteHead -Repo $script:repo -Branch 'template-update'
        $null = Push-TemplateCommit -Message 'feat: newer still' -Files @{ '.github/checks/check-renewed.ps1' = "#Requires -Version 7.0`nexit 0 # newer`n" } -Tag 'v1.2.0'
        $third = Invoke-Command update -Arguments @{ Root = $script:repo.Work }

        $third.Exit | Should -Be 0 -Because $third.Output
        Get-RemoteHead -Repo $script:repo -Branch 'template-update' | Should -Be $handHead -Because 'a person''s commit is never rewritten'
        $short = "$(git --git-dir $script:repo.Remote rev-parse --short=7 refs/heads/template-main)".Trim()
        @([regex]::Matches($pr.Body, 'A newer template exists:')) | Should -HaveCount 1
        $pr.Body | Should -Match "A newer template exists: \*\*\S+\*\* v1\.2\.0 at ``$short``"

        # Said once: a fourth run changes nothing.
        $changes = @($global:FakeGitHub.Changes)
        $fourth = Invoke-Command update -Arguments @{ Root = $script:repo.Work }
        $fourth.Exit | Should -Be 0 -Because $fourth.Output
        @($global:FakeGitHub.Changes) | Should -Be $changes
        Get-UpdatePullRequests | Should -HaveCount 1
        Assert-FakeGitHubClean
    }

    It 'the template-update Command takes the template-owned list of the template it takes, so a newly owned file arrives with the check that needs it' {
        $command = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../.github/orchestrator/update.ps1') -Raw
        $command | Should -Not -Match 'template-owned\.md' -Because 'the project''s own Command predates the new path'
        $newer = $command -replace '(?m)^(\$TemplateOwnedPaths = @\(\r?\n)', "`$1    'template-owned.md'`n"
        $newer | Should -Match "'template-owned\.md'"
        $check = @(
            '#Requires -Version 7.0'
            '$root = (Resolve-Path (Join-Path $PSScriptRoot ''../..'')).ProviderPath'
            'if (-not (Test-Path -LiteralPath (Join-Path $root ''template-owned.md'') -PathType Leaf)) { Write-Host ''template-owned.md is missing — restore it from the template''; exit 1 }'
            'exit 0'
        ) -join "`n"
        $null = Start-ProjectBehindTemplate -Name 'Projects: a newly template-owned file' -TemplateFiles @{
            'template-owned.md' = "# Newly template-owned`n"
            '.github/orchestrator/update.ps1' = $newer
            '.github/checks/check-template-owned.ps1' = $check
        }

        $run = Invoke-Command update -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $prs = Get-UpdatePullRequests
        $prs | Should -HaveCount 1
        $files = Get-RemoteFiles -Repo $script:repo -Branch 'template-update'
        foreach ($path in 'template-owned.md', '.github/checks/check-template-owned.ps1', '.github/orchestrator/update.ps1') {
            $files | Should -Contain $path
        }
        $prs[0].Body | Should -Match ([regex]::Escape('- `template-owned.md` — added')) -Because 'a path the template newly owns is taken like any template-owned file'
        $prs[0].Body | Should -Match ([regex]::Escape("``CONTEXT.md`` holds no template rows — none left to remove.")) -Because 'the project''s CONTEXT.md holds only its own rows'

        # On the branch's tree the new check passes, and the template's checks name no
        # missing file: only a CONTEXT.md budget verdict could still fail there.
        $tree = Join-Path ([IO.Path]::GetTempPath()) "update-tree-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
        $null = & git -C $script:repo.Work fetch --quiet origin '+refs/heads/template-update:refs/remotes/origin/template-update' 2>&1
        $null = & git -C $script:repo.Work worktree add --quiet --detach $tree 'refs/remotes/origin/template-update' 2>&1
        try {
            $out = & pwsh -NoProfile -File (Join-Path $tree '.github/checks/check-template-owned.ps1') 2>&1 | Out-String
            $LASTEXITCODE | Should -Be 0 -Because $out
            foreach ($name in 'check-context-budget.ps1', 'check-references.ps1') {
                $out = & pwsh -NoProfile -File (Join-Path $tree ".github/checks/$name") 2>&1 | Out-String
                $out | Should -Not -Match 'missing|restore it from the template' -Because "$name on the branch:`n$out"
                if ($LASTEXITCODE -ne 0) { $out | Should -Match 'CONTEXT\.md: \d+ words' -Because "$name fails only for the CONTEXT.md budget:`n$out" }
            }
        } finally {
            $null = & git -C $script:repo.Work worktree remove --force $tree 2>&1
            $global:LASTEXITCODE = 0
        }
        Assert-FakeGitHubClean
    }

    It 'the template-update Command adds the code owner a newly protected path needs, in its one commit' {
        # The project's file covers every path protected so far, in CRLF; its last line has no line ending.
        $covered = @(Get-OrchestratorSetting -Name GovernancePaths | ForEach-Object { "$($_ -replace '/\*$', '/') @someone" })
        $owners = (@('# Ours') + $covered + '.github/ @octo-owner @acme/team' + 'docs/adr/ @someone') -join "`r`n"
        # The version taken knows no target folder, like one older than #736.
        $config = Get-ConfigWithNewPath
        $config | Should -Match 'KANBAN_TARGET_FOLDER'
        $null = Start-ProjectBehindTemplate -Name 'Projects: a newly protected path' -TemplateFiles @{
            '.github/orchestrator/lib/Config.ps1' = $config.Replace('KANBAN_TARGET_FOLDER', 'KANBAN_UNKNOWN_KEY')
        } -ProjectFiles @{ '.github/CODEOWNERS' = $owners }
        $mainBefore = Get-RemoteHead -Repo $script:repo -Branch $script:repo.Branch
        $place = Clear-NamedRepository

        $run = Invoke-Command update -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $prs = Get-UpdatePullRequests
        $prs | Should -HaveCount 1
        Get-RemoteCommits -Repo $script:repo -Branch 'template-update' | Should -Be @($prs[0].Title) -Because 'the line is in the update''s own commit'
        Get-RemoteFiles -Repo $script:repo -Branch 'template-update' | Should -Be @('.github/CODEOWNERS', '.github/orchestrator/lib/Config.ps1', '.github/template-record.json')
        $prs[0].Body | Should -Match '(?m)^## Code owners added$'
        $prs[0].Body | Should -Match ('(?m)^' + [regex]::Escape('- `docs/protected/` — `@octo-owner @acme/team`') + '$')
        (Get-RemoteRecord).files.Keys | Should -Not -Contain '.github/CODEOWNERS' -Because 'the file stays the project''s own'
        $check = Invoke-BranchCodeOwnersCheck
        $check.Exit | Should -Be 0 -Because $check.Output
        $check.Owners | Should -BeExactly "$owners`r`ndocs/protected/ @octo-owner @acme/team`r`n" -Because 'the old content is followed by exactly the new line'
        Get-RemoteHead -Repo $script:repo -Branch $script:repo.Branch | Should -Be $mainBefore
        @(git -C $script:repo.Work status --porcelain) | Should -BeNullOrEmpty -Because 'the caller''s checkout is left as it was'
        @($global:FakeGitHub.Calls | Where-Object { $_ -match 'protection' }) | Should -BeNullOrEmpty -Because 'branch protection is not touched'

        # A second run, from outside any repository, recomputes the same line and pushes nothing.
        $head = Get-RemoteHead -Repo $script:repo -Branch 'template-update'
        Push-Location -LiteralPath $place.Outside
        try { $again = Invoke-Command update -Arguments @{ Root = $script:repo.Work } } finally { Pop-Location }

        $again.Exit | Should -Be 0 -Because $again.Output
        Get-RemoteHead -Repo $script:repo -Branch 'template-update' | Should -Be $head
        Assert-FakeGitHubClean
    }

    It 'the template-update Command leaves the code owners as they are when <Case>' -ForEach @(
        @{ Case = 'a catch-all covers the new path'; Owners = "* @owner`r`n"; CheckExit = 0 }
        @{ Case = 'the file gives no owner for itself'; Owners = "* @owner`ndocs/protected/`n.github/CODEOWNERS`n"; CheckExit = 1 }
        @{ Case = 'the version taken cannot say which paths have none'; Owners = "AGENTS.md @owner`n.github/ @owner`n"; Unasked = $true }
    ) {
        $files = @{ '.github/orchestrator/lib/Config.ps1' = Get-ConfigWithNewPath }
        if ($_.Unasked) {
            $manifest = Get-Content -LiteralPath (Join-Path $script:Commands 'Orchestrator.psd1') -Raw
            $files['.github/orchestrator/Orchestrator.psd1'] = $manifest -replace "(?m)^\s*'Get-UncoveredGovernancePaths'\r?\n", ''
            $files['.github/orchestrator/Orchestrator.psd1'] | Should -Not -Be $manifest
        }
        $null = Start-ProjectBehindTemplate -Name "Projects: code owners kept — $Case" -TemplateFiles $files -ProjectFiles @{ '.github/CODEOWNERS' = $Owners }

        $run = Invoke-Command update -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $prs = Get-UpdatePullRequests
        $prs | Should -HaveCount 1
        Get-RemoteFiles -Repo $script:repo -Branch 'template-update' | Should -Not -Contain '.github/CODEOWNERS'
        $prs[0].Body | Should -Not -Match 'Code owners added'
        if ($_.Unasked) {
            $run.Output | Should -Match 'could not say which protected paths have no code owner'
        } else {
            $check = Invoke-BranchCodeOwnersCheck
            $check.Exit | Should -Be $CheckExit -Because $check.Output
            if ($CheckExit) { $check.Output | Should -Match ([regex]::Escape("'docs/protected/*' has no code owner")) }
        }
        Assert-FakeGitHubClean
    }

    It 'the template-update Command deletes a file the template removed from a template-owned folder, and lists a retired project file for a person to delete' {
        $command = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../.github/orchestrator/update.ps1') -Raw
        $newer = $command -replace '(?m)^(\$TemplateRetiredPaths = @\(\r?\n)', "`$1    'RETIRED.md'`n"
        $newer | Should -Match "'RETIRED\.md'"
        # The project still holds a Command the template has since removed from its folder,
        # and a project-owned file the template has retired.
        $null = Start-ProjectBehindTemplate -Name 'Projects: a removed and a retired file' -TemplateFiles @{
            '.github/orchestrator/update.ps1' = $newer
        } -ProjectFiles @{
            '.github/orchestrator/old.ps1' = "#Requires -Version 7.0`nexit 0`n"
            'RETIRED.md' = "# The project's old backlog`n"
        }

        $run = Invoke-Command update -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $prs = Get-UpdatePullRequests
        $prs | Should -HaveCount 1
        $body = $prs[0].Body
        $body | Should -Match ([regex]::Escape('- `.github/orchestrator/old.ps1` — deleted')) -Because 'a template-owned folder is mirrored'
        $body | Should -Match ([regex]::Escape('- `.github/orchestrator/update.ps1` — modified'))
        & git --git-dir $script:repo.Remote cat-file -e 'refs/heads/template-update:.github/orchestrator/old.ps1' 2>$null
        $LASTEXITCODE | Should -Not -Be 0 -Because 'the removed file is gone from the branch'
        $body | Should -Match '## Project files the template retired'
        $body | Should -Match ([regex]::Escape('- `RETIRED.md`'))
        $body | Should -Not -Match ([regex]::Escape('- `RETIRED.md` — ')) -Because 'a retired file is no changed path'
        Get-RemoteFileContent -Repo $script:repo -Branch 'template-update' -Path 'RETIRED.md' | Should -Match "^# The project's old backlog" -Because 'the Command never deletes a project-owned file'
        $global:LASTEXITCODE = 0
        Assert-FakeGitHubClean
    }

    It 'the template-update Command opens nothing when a retired project file is all that is left' {
        $command = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../.github/orchestrator/update.ps1') -Raw
        $null = Start-ProjectBehindTemplate -Name 'Projects: only a retired file' -TemplateFiles @{ 'README.md' = "# Renewed front door`n" } -ProjectFiles @{
            '.github/orchestrator/update.ps1' = ($command -replace '(?m)^(\$TemplateRetiredPaths = @\(\r?\n)', "`$1    'RETIRED.md'`n")
            'RETIRED.md' = "# The project's old backlog`n"
        }
        # The template carries the same Command, so its retired list names the file too.
        $null = Push-TemplateCommit -Message 'feat: retire a file' -Tag 'v1.1.0' -Files @{
            '.github/orchestrator/update.ps1' = ($command -replace '(?m)^(\$TemplateRetiredPaths = @\(\r?\n)', "`$1    'RETIRED.md'`n")
        }

        $run = Invoke-Command update -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        Get-UpdatePullRequests | Should -BeNullOrEmpty -Because 'a retired file alone is no change'
        $global:FakeGitHub.Changes | Should -BeNullOrEmpty
        Assert-FakeGitHubClean
    }

    It 'the template-update Command stops before any push when the template declares no readable template-owned list' {
        $command = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../.github/orchestrator/update.ps1') -Raw
        $broken = $command -replace '(?m)^\$TemplateOwnedPaths = @\(', '$TemplateOwnedPaths = Get-Paths @('
        $broken | Should -Match 'TemplateOwnedPaths = Get-Paths'
        $guide = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../.github/orchestrator/README.md') -Raw) + "`nA newer template.`n"
        $null = Start-ProjectBehindTemplate -Name 'Projects: an unreadable template-owned list' -TemplateFiles @{
            '.github/orchestrator/update.ps1' = $broken
            '.github/orchestrator/README.md' = $guide
        }

        $run = Invoke-Command update -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Not -Be 0 -Because $run.Output
        $run.Output | Should -Match ([regex]::Escape('refs/remotes/template/template-main declares no readable $TemplateOwnedPaths'))
        $run.Output | Should -Match 'not assigned an @\( \.\.\. \) array'
        Get-RemoteBranches -Repo $script:repo | Should -Not -Contain 'template-update'
        Get-UpdatePullRequests | Should -BeNullOrEmpty
        $global:FakeGitHub.Changes | Should -BeNullOrEmpty
        @(git -C $script:repo.Work worktree list) | Should -HaveCount 1
        $global:LASTEXITCODE = 0
    }

    It 'the template-update Command opens nothing for a project that is up to date, even when the template''s CONTEXT.md differs' {
        $context = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../CONTEXT.md') -Raw) + "| renewed | ``x`` | ``y`` | z |`n"
        $null = Start-ProjectBehindTemplate -Name 'Projects: up to date' -TemplateFiles @{ 'CONTEXT.md' = $context; 'README.md' = "# Renewed front door`n" }

        $run = Invoke-Command update -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        Get-UpdatePullRequests | Should -BeNullOrEmpty
        Get-RemoteBranches -Repo $script:repo | Should -Not -Contain 'template-update'
        $record = Get-RemoteRecord -Branch $script:repo.Branch
        $record.commit | Should -Be $script:templateStart -Because 'setup wrote the record of the template''s head it came from'
        Get-RemoteFileContent -Repo $script:repo -Branch $script:repo.Branch -Path '.github/template-record.json' |
            Should -Be $script:setupRecord -Because 'a record alone opens no pull request: setup''s is left as it was'
        $global:FakeGitHub.Changes | Should -BeNullOrEmpty
        Assert-FakeGitHubClean
    }

    It 'the template-update Command takes the next lower version when the highest version''s CI failed' {
        $guide = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../.github/orchestrator/README.md') -Raw)
        $null = Start-ProjectBehindTemplate -Name 'Projects: a red highest version' -TemplateFiles @{ '.github/orchestrator/README.md' = "$guide`nA green template.`n" }
        $green = "$(git --git-dir $script:repo.Remote rev-parse refs/heads/template-main)".Trim()
        $red = Push-TemplateCommit -Message 'feat: a red commit' -Conclusion 'failure' -Tag 'v1.1.0' -Files @{ '.github/checks/check-red.ps1' = "#Requires -Version 7.0`nexit 1`n" }

        $run = Invoke-Command update -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $prs = Get-UpdatePullRequests
        $prs | Should -HaveCount 1
        $prs[0].Title | Should -Be "chore(template): take $($script:repo.Template) v1.0.0 at $($green.Substring(0, 7))"
        $prs[0].Title | Should -Not -Match $red.Substring(0, 7)
        (Get-RemoteRecord).commit | Should -Be $green
        Get-RemoteFiles -Repo $script:repo -Branch 'template-update' | Should -Not -Contain '.github/checks/check-red.ps1' -Because 'nothing of the red commit is taken'
        Get-RemoteFileContent -Repo $script:repo -Branch 'template-update' -Path '.github/orchestrator/README.md' | Should -Match 'A green template\.'
        Assert-FakeGitHubClean

        # The same branch as an older copy of the Command made it — no record, and its
        # subject naming no version — on which -RecordOnly writes the record of the commit
        # the branch took, not the template's tip.
        $null = & git -C $script:repo.Work fetch --quiet origin '+refs/heads/template-update:refs/remotes/origin/template-update' 2>&1
        $null = & git -C $script:repo.Work checkout --quiet -B template-update origin/template-update 2>&1
        $null = & git -C $script:repo.Work rm --quiet .github/template-record.json 2>&1
        $null = & git -C $script:repo.Work commit --quiet --amend -m "chore(template): take $($script:repo.Template) at $($green.Substring(0, 7))" 2>&1
        $changes = @($global:FakeGitHub.Changes)

        $only = Invoke-Command update -Arguments @{ Root = $script:repo.Work; RecordOnly = $true }

        $only.Exit | Should -Be 0 -Because $only.Output
        $written = Get-Content -LiteralPath (Join-Path $script:repo.Work '.github/template-record.json') -Raw | ConvertFrom-Json -AsHashtable
        $written.commit | Should -Be $green
        $written.template | Should -Be "octo/$($script:repo.Template)"
        $expected = Get-ExpectedRecordFiles -Sha $green
        @($written.files.Keys) | Should -Be @($expected.Keys)
        foreach ($path in $expected.Keys) { $written.files[$path] | Should -Be $expected[$path] -Because $path }
        @(git -C $script:repo.Work status --porcelain) | Should -Be @('?? .github/template-record.json') -Because 'it writes the record and commits nothing'
        @($global:FakeGitHub.Changes) | Should -Be $changes -Because 'it pushes and opens nothing'
        $global:LASTEXITCODE = 0
        Assert-FakeGitHubClean
    }

    It 'the template-update Command changes nothing and exits 0 when no template version passed CI' {
        $guide = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../.github/orchestrator/README.md') -Raw)
        $null = Start-ProjectBehindTemplate -Name 'Projects: no green template version' -TemplateFiles @{ '.github/orchestrator/README.md' = "$guide`nA red template.`n" }
        # v1.0.0 is red, v1.1.0 has no run at all, and the green commit after them is untagged.
        $global:FakeGitHub.TemplateRuns = @($global:FakeGitHub.TemplateRuns | ForEach-Object { [pscustomobject]@{ head_sha = $_.head_sha; conclusion = 'failure' } })
        $null = Push-TemplateCommit -Message 'feat: an untested version' -Conclusion '' -Tag 'v1.1.0' -Files @{ '.github/checks/check-untested.ps1' = "#Requires -Version 7.0`nexit 0`n" }
        $null = Push-TemplateCommit -Message 'feat: green and untagged' -Files @{ '.github/checks/check-untagged.ps1' = "#Requires -Version 7.0`nexit 0`n" }
        $global:FakeGitHub.Calls.Clear()

        $run = Invoke-Command update -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $run.Output | Should -Match ([regex]::Escape('No release (v<major>.<minor>.<patch>) on'))
        $run.Output | Should -Not -Match 'at or above'
        @($global:FakeGitHub.Calls | Where-Object { $_ -match 'actions/workflows' }) | Should -HaveCount 2 -Because 'CI is asked for each version tried, not for the untagged commit'
        Get-RemoteBranches -Repo $script:repo | Should -Not -Contain 'template-update'
        Get-UpdatePullRequests | Should -BeNullOrEmpty
        $global:FakeGitHub.Changes | Should -BeNullOrEmpty
        @(git -C $script:repo.Work worktree list) | Should -HaveCount 1
        $global:LASTEXITCODE = 0
        Assert-FakeGitHubClean
    }

    It 'the template-update Command takes the newest release, not a higher tag without a release or the green commits after it' {
        $guide = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../.github/orchestrator/README.md') -Raw)
        $null = Start-ProjectBehindTemplate -Name 'Projects: a version and newer work' -TemplateFiles @{ '.github/orchestrator/README.md' = "$guide`nVersion one.`n" }
        $tagged = "$(git --git-dir $script:repo.Remote rev-parse refs/heads/template-main)".Trim()
        $null = Push-TemplateCommit -Message 'feat: tagged, not released' -Tag 'v1.1.0' -TagOnly -Files @{ '.github/checks/check-unreleased.ps1' = "#Requires -Version 7.0`nexit 0`n" }
        $null = Push-TemplateCommit -Message 'feat: more unreleased work' -Files @{ '.github/orchestrator/README.md' = "$guide`nUnreleased.`n" }

        $run = Invoke-Command update -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $prs = Get-UpdatePullRequests
        $prs | Should -HaveCount 1
        $prs[0].Title | Should -Be "chore(template): take $($script:repo.Template) v1.0.0 at $($tagged.Substring(0, 7))"
        $prs[0].Body | Should -Match ([regex]::Escape("from **$($script:repo.Template)** v1.0.0 at ``$tagged``"))
        (Get-RemoteRecord).commit | Should -Be $tagged -Because 'the record names the version taken, not the newest commit'
        Get-RemoteFiles -Repo $script:repo -Branch 'template-update' | Should -Not -Contain '.github/checks/check-unreleased.ps1'
        Get-RemoteFileContent -Repo $script:repo -Branch 'template-update' -Path '.github/orchestrator/README.md' | Should -Match 'Version one\.'
        @(git -C $script:repo.Work tag --list) | Should -BeNullOrEmpty -Because 'the template''s tags are listed, never stored in the project'
        Assert-FakeGitHubClean
    }

    It 'the template-update Command opens nothing for a project whose record is past the highest version' {
        $guide = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../.github/orchestrator/README.md') -Raw)
        $null = Start-ProjectBehindTemplate -Name 'Projects: past the version' -TemplateFiles @{ '.github/orchestrator/README.md' = "$guide`nVersion one.`n" }
        $newer = Push-TemplateCommit -Message 'feat: unreleased work' -Files @{ '.github/checks/check-unreleased.ps1' = "#Requires -Version 7.0`nexit 0`n" }
        # The project was copied from the template's main after the version.
        $record = Get-RemoteRecord -Branch $script:repo.Branch
        $record.commit = $newer
        $null = Push-RemoteCommit -Repo $script:repo -Message 'chore: copied from a newer main' -Files @{ '.github/template-record.json' = (($record | ConvertTo-Json -Depth 4) + "`n") }
        $global:FakeGitHub.Changes.Clear()

        $run = Invoke-Command update -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $run.Output | Should -Match ("is already at or past $([regex]::Escape($script:repo.Template)) v1\.0\.0")
        Get-RemoteBranches -Repo $script:repo | Should -Not -Contain 'template-update'
        Get-UpdatePullRequests | Should -BeNullOrEmpty
        $global:FakeGitHub.Changes | Should -BeNullOrEmpty
        @(git -C $script:repo.Work worktree list) | Should -HaveCount 1
        Assert-FakeGitHubClean
    }

    It 'the template-update Command takes a named older version and says it moves the project back' {
        $guide = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../.github/orchestrator/README.md') -Raw)
        $null = Start-ProjectBehindTemplate -Name 'Projects: a named older version' -TemplateFiles @{ '.github/orchestrator/README.md' = "$guide`nVersion one.`n" }
        $older = "$(git --git-dir $script:repo.Remote rev-parse refs/heads/template-main)".Trim()
        $newerCheck = "#Requires -Version 7.0`nexit 0`n"
        $newer = Push-TemplateCommit -Message 'feat: version one point one' -Tag 'v1.1.0' -Files @{ '.github/checks/check-newer.ps1' = $newerCheck }
        # The project took v1.1.0: its record names that commit and it holds that version's check.
        $record = Get-RemoteRecord -Branch $script:repo.Branch
        $record.commit = $newer
        $null = Push-RemoteCommit -Repo $script:repo -Message 'chore: took v1.1.0' -Files @{
            '.github/template-record.json'  = (($record | ConvertTo-Json -Depth 4) + "`n")
            '.github/checks/check-newer.ps1' = $newerCheck
        }
        $global:FakeGitHub.Changes.Clear()

        $run = Invoke-Command update -Arguments @{ Root = $script:repo.Work; Version = 'v1.0.0' }

        $run.Exit | Should -Be 0 -Because $run.Output
        $prs = Get-UpdatePullRequests
        $prs | Should -HaveCount 1
        $prs[0].Title | Should -Be "chore(template): take $($script:repo.Template) v1.0.0 at $($older.Substring(0, 7))"
        (Get-RemoteRecord).commit | Should -Be $older -Because 'the record names the version named'
        Get-RemoteFiles -Repo $script:repo -Branch 'template-update' | Should -Contain '.github/checks/check-newer.ps1' -Because 'v1.1.0''s check is deleted'
        Get-RemoteFileContent -Repo $script:repo -Branch 'template-update' -Path '.github/checks/check-newer.ps1' | Should -BeNullOrEmpty -Because 'v1.0.0 has no such check'
        Get-RemoteFileContent -Repo $script:repo -Branch 'template-update' -Path '.github/orchestrator/README.md' | Should -Match 'Version one\.'
        $prs[0].Body | Should -Match ([regex]::Escape("**This pull request moves the project back**: from template commit ``$newer`` to **$($script:repo.Template)** v1.0.0 at ``$older``"))
        $prs[0].Body | Should -Match ([regex]::Escape('(https://github.com/octo/template/releases/tag/v1.0.0)')) -Because 'the notes of the release taken, also on a move back'
        $prs[0].Body | Should -Match ([regex]::Escape("(https://github.com/octo/$($script:repo.Template)/releases)"))
        Assert-FakeGitHubClean
    }

    It 'the template-update Command stops with an error, changing nothing, when the named version has no published release or is no version, or the releases cannot be read' {
        $guide = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../.github/orchestrator/README.md') -Raw)
        $null = Start-ProjectBehindTemplate -Name 'Projects: a named version that does not exist' -TemplateFiles @{ '.github/orchestrator/README.md' = "$guide`nVersion one.`n" }

        $null = Push-TemplateCommit -Message 'feat: tagged, not released' -Tag 'v1.1.0' -TagOnly -Files @{ '.github/checks/check-unreleased.ps1' = "#Requires -Version 7.0`nexit 0`n" }

        foreach ($named in 'v1.1.0', 'v9.9.9') {
            $run = Invoke-Command update -Arguments @{ Root = $script:repo.Work; Version = $named }

            $run.Exit | Should -Not -Be 0 -Because $run.Output
            $run.Output | Should -Match ([regex]::Escape("$named has no published release on octo/$($script:repo.Template)"))
        }
        Set-FakeGhFailure -Match 'repos/[^ ]+/releases' -Times 3
        $unread = Invoke-Command update -Arguments @{ Root = $script:repo.Work }

        $unread.Exit | Should -Not -Be 0 -Because 'releases that cannot be read are never "no release"'
        $unread.Output | Should -Match ([regex]::Escape("Could not read the releases of octo/$($script:repo.Template)"))
        @($global:FakeGitHub.Calls | Where-Object { $_ -match 'actions/workflows' }) | Should -BeNullOrEmpty -Because 'CI is asked about no other version'
        Get-RemoteBranches -Repo $script:repo | Should -Not -Contain 'template-update'
        Get-UpdatePullRequests | Should -BeNullOrEmpty
        $global:FakeGitHub.Changes | Should -BeNullOrEmpty
        @(git -C $script:repo.Work worktree list) | Should -HaveCount 1

        $global:FakeGitHub.Calls.Clear()
        $malformed = Invoke-Command update -Arguments @{ Root = $script:repo.Work; Version = 'main' }

        $malformed.Exit | Should -Not -Be 0 -Because $malformed.Output
        $malformed.Output | Should -Match 'v<major>\.<minor>\.<patch>'
        @($global:FakeGitHub.Calls) | Should -BeNullOrEmpty -Because 'a value that is no version is refused before any gh call'
        $global:FakeGitHub.Changes | Should -BeNullOrEmpty
        $global:LASTEXITCODE = 0
        Assert-FakeGitHubClean
    }

    It 'the template-update Command refuses a named version, changing nothing, when the open template-update pull request carries a person''s commit' {
        $guide = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../.github/orchestrator/README.md') -Raw)
        $null = Start-ProjectBehindTemplate -Name 'Projects: a named version against hand edits' -TemplateFiles @{ '.github/orchestrator/README.md' = "$guide`nVersion one.`n" }
        $first = Invoke-Command update -Arguments @{ Root = $script:repo.Work }
        $first.Exit | Should -Be 0 -Because $first.Output
        $pr = (Get-UpdatePullRequests)[0]

        $null = Push-RemoteCommit -Repo $script:repo -Branch 'template-update' -Message 'docs: remove the template rows from CONTEXT.md' -Files @{ 'CONTEXT.md' = "# CONTEXT.md, by hand`n" }
        $handHead = Get-RemoteHead -Repo $script:repo -Branch 'template-update'
        $null = Push-TemplateCommit -Message 'feat: a newer check' -Tag 'v1.1.0' -Files @{ '.github/checks/check-renewed.ps1' = "#Requires -Version 7.0`nexit 0`n" }
        $changes = @($global:FakeGitHub.Changes)
        $body = "$($pr.Body)"

        $run = Invoke-Command update -Arguments @{ Root = $script:repo.Work; Version = 'v1.1.0' }

        $run.Exit | Should -Be 1 -Because $run.Output
        $run.Output | Should -Match "#$($pr.Number)\b"
        Get-RemoteHead -Repo $script:repo -Branch 'template-update' | Should -Be $handHead -Because 'a person''s commit is never rewritten'
        Get-RemoteCommits -Repo $script:repo -Branch 'template-update' | Should -Contain 'docs: remove the template rows from CONTEXT.md'
        Get-UpdatePullRequests | Should -HaveCount 1
        $after = (Get-UpdatePullRequests)[0].Body
        $after | Should -Be $body
        $after | Should -Not -Match 'A newer template exists:' -Because 'a named version adds no notice'
        @($global:FakeGitHub.Changes) | Should -Be $changes -Because 'no push, description rewrite or comment'
        $global:LASTEXITCODE = 0
        Assert-FakeGitHubClean
    }

    It 'the template-update Command does nothing in a repository that was not created from a template' {
        $script:repo = Start-ProjectCopy -Name 'Projects: update in the template' -Repository @{ name = 'agentic-sdlc'; description = 'The template' }
        $branches = Get-RemoteBranches -Repo $script:repo

        $run = Invoke-Command update -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $run.Output | Should -Match 'was not created from a template'
        @($global:FakeGitHub.Calls) | Should -Be @("gh api repos/$($global:FakeGitHub.Repo)")
        $global:FakeGitHub.Changes | Should -BeNullOrEmpty
        Get-RemoteBranches -Repo $script:repo | Should -Be $branches
        @(git -C $script:repo.Work remote) | Should -Be @('origin')
        @(git -C $script:repo.Work for-each-ref --format='%(refname)' refs/remotes/template) | Should -BeNullOrEmpty
        Assert-FakeGitHubClean
    }

    It 'a copy set up as a project, with its own application, passes the template''s repository tests and every check' {
        $script:repo = Start-ProjectCopy -Name 'Projects: a project passes its gates'
        Set-CreatedFromTemplate -Name 'end-to-end-project' -Description 'An end-to-end project'
        # The template is at another version than a project starts at.
        foreach ($edit in @(@('pyproject.toml', '(?m)^(version = ")[^"]*(")'), @('uv.lock', '(version = ")[^"]*("\r?\nsource = \{ editable = "\." \})'))) {
            $full = Join-Path $script:repo.Work $edit[0]
            [IO.File]::WriteAllText($full, ([regex]$edit[1]).Replace([IO.File]::ReadAllText($full), '${1}7.8.9$2', 1))
        }
        $null = Save-FakeRepoWork -Repo $script:repo -Message 'chore: the template at 7.8.9'
        $run = Invoke-Command setup -Arguments @{ Root = $script:repo.Work }
        $run.Exit | Should -Be 0 -Because $run.Output
        # A project test that always fails: the copy never collects tests/app/.
        Set-Content -LiteralPath (Join-Path $script:repo.Work 'tests/app/test_always_fails.py') -Value "def test_always_fails():`n    assert False`n" -Encoding utf8NoBOM
        # A project replaces the sample application, so a template test that needs it fails here first.
        Set-Content -LiteralPath (Join-Path $script:repo.Work 'src/main.py') -Value "def main() -> None:`n    print(`"An end-to-end project`")`n`n`nif __name__ == `"__main__`":`n    main()`n" -Encoding utf8NoBOM
        $null = Save-FakeRepoWork -Repo $script:repo -Message 'chore: set up'
        $null = & git -C $script:repo.Work push --quiet origin HEAD 2>&1

        # The copy runs on its own environment.
        $saved = @{ UV_PROJECT = $env:UV_PROJECT }
        $results = @()
        try {
            $env:UV_PROJECT = $null
            # First: `uv run` would bring a stale lock file up to date.
            $out = & uv lock --check --project $script:repo.Work 2>&1
            $results += [pscustomobject]@{ Name = 'uv lock --check'; Exit = $LASTEXITCODE; Output = ($out | Out-String) }
            $results += @(Invoke-ProjectGates -Folder $script:repo.Work)
        } finally {
            foreach ($n in $saved.Keys) { [Environment]::SetEnvironmentVariable($n, $saved[$n]) }
        }

        foreach ($result in $results) { $result.Exit | Should -Be 0 -Because "$($result.Name) in the project:`n$($result.Output)" }
        @($results | Where-Object Name -eq 'repository tests').Output | Should -Not -Match 'test_always_fails' -Because 'the copy runs only the template''s repository tests, never the project''s tests/app/'
    }

    It 'a project on the newest version takes the code under test' {
        $script:repo = $null   # AfterEach stops only what this journey starts
        if (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../..' $TemplateRecordPath)) {
            Set-ItResult -Skipped -Because 'this repository is a project: the version tags here are its own, not the template''s'
            return
        }
        if (Test-UnclaimedCopyClone) {
            Set-ItResult -Skipped -Because 'this repository is a copy of the template without a template record: setup has not claimed it yet, and the template''s version tags are not in it'
            return
        }
        $newest = Get-NewestVersion

        # The project, set up from the newest version by that version's own Command.
        $script:repo = Start-ProjectCopy -Name 'Projects: the newest version takes the code under test' -TemplateCommit $newest.Sha
        Set-CreatedFromTemplate -Name 'acme' -Description 'Acme' -TemplateBranch 'template-main'
        $start = Get-RemoteHead -Repo $script:repo -Branch $script:repo.Branch
        $null = & git --git-dir $script:repo.Remote update-ref refs/heads/template-main $start 2>&1
        Publish-TemplateRelease -Tag $newest.Version -Sha $start
        $setup = Invoke-OwnCommand setup
        $setup.Exit | Should -Be 0 -Because $setup.Output
        $null = Save-FakeRepoWork -Repo $script:repo -Message 'chore: set up'
        $null = & git -C $script:repo.Work push --quiet origin HEAD 2>&1

        # The code under test, released as the next version. The added line gives the
        # update something to take when nothing has changed since the newest version.
        $number = ConvertTo-TemplateVersion $newest.Version
        $next = "v$($number.Major).$($number.Minor + 1).0"
        $taken = Push-RepositoryFiles -Repo $script:repo -Branch 'template-main' -AppendTo '.github/orchestrator/README.md' -Line "`nReleased as $next."
        Publish-TemplateRelease -Tag $next -Sha $taken
        $run = Invoke-OwnCommand update

        $run.Exit | Should -Be 0 -Because $run.Output
        $prs = Get-UpdatePullRequests
        $prs | Should -HaveCount 1 -Because $run.Output
        $prs[0].State | Should -Be 'OPEN'
        $prs[0].Title | Should -Match ([regex]::Escape(" $next at "))
        Get-RemoteCommits -Repo $script:repo -Branch 'template-update' | Should -Be @($prs[0].Title) -Because 'the branch holds only the Command''s own commit'
        (Get-RemoteRecord).commit | Should -Be $taken

        # Branch protection in a project keeps the names the version it holds required.
        $run.RequiredChecks | Should -Not -BeNullOrEmpty
        $jobs = Get-WorkflowJobs
        $missing = @($run.RequiredChecks | Where-Object { $_ -cnotin $jobs })
        $missing -join ', ' | Should -BeNullOrEmpty -Because "ci.yml has no job of that name any more, and branch protection in projects on $($newest.Version) still requires the old name, so their update pull request can never merge"

        Sync-FakeRepo -Repo $script:repo
        $out = & git -C $script:repo.Work checkout --quiet --detach origin/template-update 2>&1
        $LASTEXITCODE | Should -Be 0 -Because ($out | Out-String)
        $failed = @(Invoke-ProjectGates -Folder $script:repo.Work | Where-Object Exit -ne 0 | ForEach-Object { "$($_.Name) exits $($_.Exit) on the update branch:`n$($_.Output)" })
        $failed -join "`n" | Should -BeNullOrEmpty -Because "a project on $($newest.Version) must take the code under test with every gate green and no commit by a person"
        Assert-FakeGitHubClean
    }

    It '<Case> is a copy of the template: <Copy>' -ForEach @(
        @{ Case = 'the one commit GitHub makes'; History = 'generated'; Copy = $true }
        @{ Case = 'that copy after a second commit'; History = 'generated, then a commit'; Copy = $true }
        @{ Case = 'a history whose root commit lacks the journey file'; History = 'file added later'; Copy = $false; Fetch = 'git fetch --tags origin' }
        @{ Case = 'a shallow clone of that history'; History = 'shallow'; Copy = $false; Fetch = 'git fetch --unshallow --tags origin' }
    ) {
        $journey = @{ $script:JourneyFile = "# the journey`n" }
        $files = @{ 'README.md' = "# Sandbox`n" }
        if ($History -like 'generated*') { $files += $journey }
        $script:repo = Start-Journey -Name "Projects: $Case" -Files $files
        $root = $script:repo.Remote
        if ($History -like 'generated*') {
            $root = New-GeneratedRemote -From $root -Branch $script:repo.Branch -Into (Join-Path $script:repo.Root 'generated.git')
            if ($History -eq 'generated, then a commit') {
                $generated = [pscustomobject]@{ Root = $script:repo.Root; Remote = $root; Branch = $script:repo.Branch }
                $null = Push-RemoteCommit -Repo $generated -Files @{ 'docs/more.md' = "# More`n" }
            }
        } else {
            $null = Push-RemoteCommit -Repo $script:repo -Files $journey
            if ($History -eq 'shallow') {
                # From a file:// address: git ignores --depth on a plain local path.
                $root = Join-Path $script:repo.Root 'shallow'
                $out = & git clone --quiet --depth 1 ([uri]::new($script:repo.Remote)).AbsoluteUri $root 2>&1
                $LASTEXITCODE | Should -Be 0 -Because ($out | Out-String)
            }
        }

        Test-UnclaimedCopyClone -Root $root | Should -Be $Copy
        # Where the journey is not skipped, a clone without a version tag still fails.
        if ($Fetch) { { Get-NewestVersion -Root $root } | Should -Throw "*has no version tag*Fetch the tags: $Fetch" }
    }
}

Describe 'Command journey: protect' {
    BeforeAll {
        # The file setup writes: every GovernancePaths entry owned by one login.
        $script:CodeOwners = (& (Get-Module Orchestrator) {
                Format-CodeOwnersLines -Paths @($OrchestratorConfig.GovernancePaths) -Login 'owner'
            }) -join "`n"
    }
    AfterEach { Stop-Journey $script:repo }

    It 'applies the required checks, the branch rules and the merge settings on a public repository, then verifies them' {
        $script:repo = Start-Journey -Name 'Commands: protect' -Files @{ 'README.md' = "# Sandbox`n"; '.github/CODEOWNERS' = $script:CodeOwners }

        $run = Invoke-Command protect -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $required = @(Get-OrchestratorSetting -Name RequiredChecks)
        $rules = $global:FakeGitHub.Protection
        @($rules.required_status_checks.checks.context) | Should -Be $required
        $appId = Get-OrchestratorSetting -Name RequiredChecksAppId
        foreach ($check in $rules.required_status_checks.checks) { $check.app_id | Should -Be $appId -Because "$($check.context) counts only from GitHub Actions" }
        $rules.required_status_checks.Contains('contexts') | Should -BeFalse -Because 'bare names leave a check open to any source'
        $rules.required_status_checks.strict | Should -BeFalse
        $rules.enforce_admins | Should -BeTrue
        $rules.required_pull_request_reviews.required_approving_review_count | Should -Be 0 -Because 'only the code owners'' paths need a review'
        $rules.required_pull_request_reviews.require_code_owner_reviews | Should -BeTrue
        $rules.required_pull_request_reviews.dismiss_stale_reviews | Should -BeFalse
        $rules.required_pull_request_reviews.require_last_push_approval | Should -BeFalse
        $rules.allow_force_pushes | Should -BeFalse
        $settings = $global:FakeGitHub.RepoSettings
        $settings.allow_squash_merge | Should -BeTrue
        $settings.allow_merge_commit | Should -BeFalse
        $settings.allow_rebase_merge | Should -BeFalse
        $settings.squash_merge_commit_title | Should -Be 'PR_TITLE'
        $settings.delete_branch_on_merge | Should -BeTrue
        $settings.security_and_analysis.secret_scanning.status | Should -Be 'enabled'
        $settings.security_and_analysis.secret_scanning_push_protection.status | Should -Be 'enabled'
        # Branch rules first, then the merge settings in a call of their own, then secret scanning.
        @($global:FakeGitHub.Changes) | Should -Be @(
            'branch protection of main', "repository settings: $('allow_squash_merge, allow_merge_commit, allow_rebase_merge, squash_merge_commit_title, squash_merge_commit_message, delete_branch_on_merge, allow_update_branch')",
            'repository settings: security_and_analysis')
        $run.Output | Should -Match "✅ All $($required.Count) required status checks configured\."
        $run.Output | Should -Match '✅ Up-to-date requirement off'
        $run.Output | Should -Match '✅ Admin bypass disabled'
        $run.Output | Should -Match '✅ Code-owner review required'
        $run.Output | Should -Match '✅ Merge setting allow_merge_commit: false\.'
        $run.Output | Should -Match '✅ Push protection enabled'
        $run.Output | Should -Not -Match '⚠️'
        Assert-FakeGitHubClean
    }

    It 'verifies the settings from GitHub''s answer to each change, not from an outdated read' {
        $script:repo = Start-Journey -Name 'Commands: protect outdated read'
        $global:FakeGitHub.OutdatedRepoReads = $true

        $run = Invoke-Command protect -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        @([regex]::Matches($run.Output, '✅ Merge setting ')).Count | Should -Be 7 -Because $run.Output
        $run.Output | Should -Match '✅ Secret scanning enabled'
        $run.Output | Should -Match '✅ Push protection enabled'
        $run.Output | Should -Not -Match '⚠️  (Merge setting|Secret scanning|Push protection)'
        Assert-FakeGitHubClean
    }

    It 'warns when GitHub''s answer to the change holds another value than the wanted one' {
        $script:repo = Start-Journey -Name 'Commands: protect differing answer'
        $global:FakeGitHub.SettingsAnswer = @{ allow_merge_commit = $true }

        $run = Invoke-Command protect -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because 'verification warns, it does not fail the Command'
        $run.Output | Should -Match '⚠️  Merge setting allow_merge_commit: true \(wanted false\)\.'
        Assert-FakeGitHubClean
    }

    It 'pins a required check left open to any source, and verifies all of them pinned' {
        $script:repo = Start-Journey -Name 'Commands: protect unpinned'
        $required = @(Get-OrchestratorSetting -Name RequiredChecks)
        $appId = Get-OrchestratorSetting -Name RequiredChecksAppId
        $global:FakeGitHub.Protection = @{
            required_status_checks = @{
                strict = $false
                checks = @($required | ForEach-Object { @{ context = $_; app_id = $(if ($_ -eq 'test') { $null } else { $appId }) } })
            }
            enforce_admins = $true
        }

        $run = Invoke-Command protect -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $checks = @($global:FakeGitHub.Protection.required_status_checks.checks)
        @($checks.context) | Should -Be $required
        foreach ($check in $checks) { $check.app_id | Should -Be $appId -Because "$($check.context) is pinned to GitHub Actions" }
        $run.Output | Should -Match "✅ All $($required.Count) required status checks configured\."
        $run.Output | Should -Not -Match 'not pinned'
        Assert-FakeGitHubClean
    }

    It 'names a required check that is not pinned to GitHub Actions' {
        $script:repo = Start-Journey -Name 'Commands: protect not pinned'
        $global:FakeGitHub.UnpinnedChecks = @('test')

        $run = Invoke-Command protect -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because 'verification warns, it does not fail the Command'
        $run.Output | Should -Match '⚠️  Required checks not pinned to GitHub Actions: test(\r?\n|$)'
        $run.Output | Should -Not -Match 'Missing required checks'
        $run.Output | Should -Not -Match '✅ All \d+ required status checks configured'
        Assert-FakeGitHubClean
    }

    It 'fails when a public repository refuses secret scanning, with the branch rules and merge settings already applied' {
        $script:repo = Start-Journey -Name 'Commands: protect public refusal'
        $global:FakeGitHub.RefuseSecretScanning = $true

        $run = Invoke-Command protect -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 1
        $run.Error | Should -Match 'Failed to switch on secret scanning and push protection'
        $global:FakeGitHub.Protection | Should -Not -BeNullOrEmpty
        $global:FakeGitHub.RepoSettings.allow_merge_commit | Should -BeFalse
        Assert-FakeGitHubClean
    }

    It 'reports a private repository''s refused secret scanning once and keeps the branch rules and merge settings' {
        $script:repo = Start-Journey -Name 'Commands: protect private'
        $global:FakeGitHub.RepoSettings.visibility = 'private'

        $run = Invoke-Command protect -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $global:FakeGitHub.Protection | Should -Not -BeNullOrEmpty
        $global:FakeGitHub.RepoSettings.allow_merge_commit | Should -BeFalse
        @([regex]::Matches($run.Output, 'GitHub Secret Protection provides it')).Count | Should -Be 1
        $run.Output | Should -Match '⚠️  Secret scanning not enabled \(secret_scanning: disabled\)'
        $run.Output | Should -Match '✅ Merge setting delete_branch_on_merge: true\.'
        Assert-FakeGitHubClean
    }

    It 'warns once and goes on when a private repository has no branch protection' {
        $script:repo = Start-Journey -Name 'Commands: protect private no protection'
        $global:FakeGitHub.RepoSettings.visibility = 'private'
        $global:FakeGitHub.RefuseProtection = $true

        $run = Invoke-Command protect -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $global:FakeGitHub.Protection | Should -BeNullOrEmpty
        @([regex]::Matches($run.Output, 'no branch protection')).Count | Should -Be 1
        $run.Output | Should -Match 'the human:approval label is the only hold'
        $global:FakeGitHub.RepoSettings.allow_merge_commit | Should -BeFalse
        $run.Output | Should -Match '✅ Merge setting delete_branch_on_merge: true\.'
        $run.Output | Should -Not -Match 'Could not verify'
        Assert-FakeGitHubClean
    }

    It 'fails when a public repository refuses the branch protection, before any repository setting changes' {
        $script:repo = Start-Journey -Name 'Commands: protect public no protection'
        $global:FakeGitHub.RefuseProtection = $true

        $run = Invoke-Command protect -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 1
        $run.Error | Should -Match 'Failed to apply branch protection'
        @($global:FakeGitHub.Changes | Where-Object { "$_" -like 'repository settings*' }) | Should -BeNullOrEmpty
        Assert-FakeGitHubClean
    }

    It 'names a governance path CODEOWNERS leaves without a code owner' {
        $partial = (@($script:CodeOwners -split "`n") | Where-Object { $_ -notmatch '^\.agents/skills/' }) -join "`n"
        $script:repo = Start-Journey -Name 'Commands: protect code owners' -Files @{ 'README.md' = "# Sandbox`n"; '.github/CODEOWNERS' = $partial }

        $run = Invoke-Command protect -Arguments @{ Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because 'verification warns, it does not fail the Command'
        $run.Output | Should -Match '⚠️  CODEOWNERS leaves governance paths without a code owner: \.agents/skills/\*(\r?\n|$)'
        Assert-FakeGitHubClean
    }
}

Describe 'Command journey: start' {
    BeforeAll {
        # The template's stand-in: a template repository holding files setup makes
        # the project's own and the settings example.
        function Start-TemplateJourney {
            param([string]$Name)
            $repo = Start-Journey -Name $Name -Files @{
                'pyproject.toml'     = "[project]`nname = `"sandbox`"`nversion = `"3.2.1`"`ndescription = `"The template`"`n"
                'uv.lock'            = "version = 1`n`n[[package]]`nname = `"sandbox`"`nversion = `"3.2.1`"`nsource = { editable = `".`" }`n"
                'LICENSE'            = "MIT License`n`nCopyright (c) 2026 Template Owner`n"
                'README.md'          = "# The template's front door`n"
                '.github/CODEOWNERS' = "* @template-owner`n"
                '.env.example'       = "# ANTHROPIC_API_KEY=`n"
                # The template-owned list setup's claim reads for the first template record.
                'AGENTS.md'          = "# Agents`n"
                '.github/orchestrator/update.ps1' = "#Requires -Version 7.0`n`$TemplateOwnedPaths = @(`n    'AGENTS.md'`n    '.github/orchestrator/'`n)`n"
            }
            $global:FakeGitHub.RepoSettings['name'] = 'sandbox'
            $global:FakeGitHub.RepoSettings['is_template'] = $true
            $global:FakeGitHub.Project = $null
            # The login's own account, and an organization the login is a member of.
            $global:FakeGitHub.CreatableOwners = @('owner', 'acme-org')
            # A runner may have no git identity of its own for the setup commit.
            $repo | Add-Member -NotePropertyName Identity -NotePropertyValue @{}
            foreach ($n in 'GIT_AUTHOR_NAME', 'GIT_COMMITTER_NAME', 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_EMAIL') {
                $repo.Identity[$n] = [Environment]::GetEnvironmentVariable($n)
                [Environment]::SetEnvironmentVariable($n, $(if ($n -like '*EMAIL') { 'owner@example.invalid' } else { 'Owner' }))
            }
            # A machine's own helper stands in for the global git config, which is never the developer's.
            $repo.Identity['GIT_CONFIG_GLOBAL'] = [Environment]::GetEnvironmentVariable('GIT_CONFIG_GLOBAL')
            $globalConfig = Join-Path $repo.Root 'global.gitconfig'
            [System.IO.File]::WriteAllText($globalConfig, "[credential]`n`thelper = store`n")
            [Environment]::SetEnvironmentVariable('GIT_CONFIG_GLOBAL', $globalConfig)
            return $repo
        }

        # The helpers the clone's own git configuration names for GitHub.
        function Get-CloneHelpers {
            param([string]$Folder)
            return @(& git -C $Folder config --local --get-all credential.https://github.com.helper 2>$null)
        }

        # git against the new repository's bare remote.
        function Invoke-NewRemoteGit {
            param([string[]]$GitArgs, [string]$Slug = 'acme-org/acme')
            return @(& git --git-dir $global:FakeGitHub.Repos[$Slug].Remote @GitArgs 2>$null)
        }
    }

    AfterEach {
        foreach ($n in $script:repo.Identity.Keys) {
            if ($null -eq $script:repo.Identity[$n]) { Remove-Item -LiteralPath "Env:$n" -ErrorAction SilentlyContinue }
            else { [Environment]::SetEnvironmentVariable($n, $script:repo.Identity[$n]) }
        }
        Stop-Journey $script:repo
    }

    It 'creates the project from the template, pushes setup''s one commit before protecting it, and names the secrets it cannot read' {
        $script:repo = Start-TemplateJourney -Name 'Commands: start'
        $folder = Join-Path $script:repo.Root 'acme'
        $before = @{ Repo = $env:GITHUB_REPOSITORY; Branch = $env:GITHUB_DEFAULT_BRANCH; Location = (Get-Location).Path }
        Mock Read-Host { throw 'start waited for input' }
        $globalBefore = [System.IO.File]::ReadAllBytes($env:GIT_CONFIG_GLOBAL)
        # The template's newest release, and a newer commit on its main that adds a file and changes one.
        $release = "$(git --git-dir $global:FakeGitHub.Remote rev-parse refs/heads/main)".Trim()
        Publish-TemplateRelease -Tag 'v3.2.1' -Sha $release
        $null = Push-TemplateCommit -Branch 'main' -Message 'feat: unreleased work' -Files @{ 'unreleased.md' = "# Unreleased`n"; 'AGENTS.md' = "# Unreleased agents`n" }

        $run = Invoke-Command start -Arguments @{ Name = 'acme'; Owner = 'acme-org'; Description = 'Acme'; Path = $folder; Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        Get-CloneHelpers $folder | Should -Be @('', '!gh auth git-credential')
        [System.IO.File]::ReadAllBytes($env:GIT_CONFIG_GLOBAL) | Should -Be $globalBefore
        $new = $global:FakeGitHub.Repos['acme-org/acme']
        $new.RepoSettings.template_repository.full_name | Should -Be $global:FakeGitHub.Repo
        $new.RepoSettings.description | Should -Be 'Acme'
        $new.RepoSettings.visibility | Should -Be 'public'

        # GitHub's one commit, then setup's: exactly the project's own files and the template record,
        # carrying the name, and the two unreleased changes taken back.
        Invoke-NewRemoteGit @('log', '--format=%s', 'refs/heads/main') | Should -HaveCount 2
        @(Invoke-NewRemoteGit @('diff', '--name-only', 'refs/heads/main~1', 'refs/heads/main') | Sort-Object) |
            Should -Be @('.github/CODEOWNERS', '.github/orchestrator.conf', '.github/template-record.json', 'AGENTS.md', 'LICENSE', 'README.md', 'pyproject.toml', 'unreleased.md', 'uv.lock' | Sort-Object)
        Invoke-NewRemoteGit @('ls-tree', '--name-only', 'refs/heads/main', '--', 'unreleased.md') | Should -BeNullOrEmpty -Because 'the file is only on the template''s unreleased main'
        $show = { param($File) (Invoke-NewRemoteGit @('show', "refs/heads/main:$File")) -join "`n" }
        & $show 'pyproject.toml' | Should -Match '(?m)^name = "acme"$'
        & $show 'pyproject.toml' | Should -Match '(?m)^description = "Acme"$'
        & $show 'pyproject.toml' | Should -Match '(?m)^version = "0\.1\.0"$'
        & $show 'uv.lock' | Should -Match '(?m)^name = "acme"\nversion = "0\.1\.0"$'
        & $show 'AGENTS.md' | Should -Be '# Agents' -Because 'the release''s version of the file'
        & $show 'LICENSE' | Should -Match "(?m)^Copyright \(c\) \d+ acme contributors$"
        & $show 'README.md' | Should -Match '^# acme'
        & $show '.github/CODEOWNERS' | Should -Match "(?m)^AGENTS\.md @$($global:FakeGitHub.Login)$"
        $record = & $show '.github/template-record.json' | ConvertFrom-Json -AsHashtable
        $record.template | Should -Be $global:FakeGitHub.Repo
        $record.commit | Should -Be $release -Because 'it names the release''s commit, not the template''s head'
        $owned = @(Invoke-NewRemoteGit @('-c', 'core.quotePath=false', 'ls-tree', '-r', '--name-only', 'refs/heads/main', '--', 'AGENTS.md', '.github/orchestrator/'))
        $owned | Should -Contain 'AGENTS.md'
        @($record.files.Keys) | Should -Be $owned -Because 'every file under the owned paths the release''s update.ps1 lists'
        $record.files['AGENTS.md'] | Should -Be "$(git --git-dir $global:FakeGitHub.Remote rev-parse "${release}:AGENTS.md")".Trim()

        # The board, lanes, labels, variables and protection are the new repository's.
        $global:FakeGitHub.Project.Title | Should -Be 'acme'
        $global:FakeGitHub.Project.Owner | Should -Be 'acme-org'
        @(($global:FakeGitHub.Project.Fields | Where-Object name -eq 'Status').options.name) | Should -Contain 'Implementing'
        foreach ($label in Get-StateLabelTable) { $new.RepoLabels.Contains($label.Name) | Should -BeTrue }
        $new.Variables['KANBAN_PROJECT_NUMBER'] | Should -Be "$($global:FakeGitHub.Project.Number)"
        $new.Protection.enforce_admins | Should -BeTrue
        # Every required check counts only from GitHub Actions, though none had reported yet.
        $newChecks = @($new.Protection.required_status_checks.checks)
        @($newChecks.context) | Should -Be @(Get-OrchestratorSetting -Name RequiredChecks)
        foreach ($check in $newChecks) { $check.app_id | Should -Be (Get-OrchestratorSetting -Name RequiredChecksAppId) -Because "$($check.context) is pinned to GitHub Actions" }
        $new.RepoSettings.allow_merge_commit | Should -BeFalse
        $global:FakeGitHub.Protection | Should -BeNullOrEmpty -Because 'the template is left as it was'
        $global:FakeGitHub.Variables.Count | Should -Be 0
        $global:FakeGitHub.RepoLabels.Count | Should -Be 0
        # The setup commit reached the default branch before protection did.
        $changes = @($global:FakeGitHub.Changes)
        $changes[0] | Should -Be "repository acme-org/acme created from $($global:FakeGitHub.Repo)"
        $changes | Should -Contain 'branch protection of main'

        Test-Path -LiteralPath (Join-Path $folder '.env') | Should -BeFalse
        $lines = @($run.Output -split "`n" | Where-Object { $_.Trim() })
        $lines[-3..-1] | Should -Be @(
            'Add the Actions secret CLAUDE_CODE_OAUTH_TOKEN to acme-org/acme — SECURITY.md § Secrets'
            'Add the Actions secret GH_APP_PRIVATE_KEY to acme-org/acme — SECURITY.md § Secrets'
            'Add the Actions variable GH_APP_CLIENT_ID to acme-org/acme — SECURITY.md § GitHub App')
        $run.Output | Should -Not -Match 'secret GH_TOKEN' -Because 'each job makes GH_TOKEN from the App; no project stores it'
        $env:GITHUB_REPOSITORY | Should -Be $before.Repo
        $env:GITHUB_DEFAULT_BRANCH | Should -Be $before.Branch
        (Get-Location).Path | Should -Be $before.Location
        Should -Invoke Read-Host -Times 0 -Exactly

        # A template update right after takes nothing.
        $env:GITHUB_REPOSITORY = 'acme-org/acme'
        try { $update = Invoke-Command update -Arguments @{ Root = $folder } } finally { $env:GITHUB_REPOSITORY = $before.Repo }
        $update.Exit | Should -Be 0 -Because $update.Output
        $update.Output | Should -Match 'acme-org/acme is already at or past \S+ v3\.2\.1 — nothing is taken'
        $global:FakeGitHub.PullRequests | Should -BeNullOrEmpty
        Assert-FakeGitHubClean
    }

    It 'names no secret the new repository can already read' {
        $script:repo = Start-TemplateJourney -Name 'Commands: start with a shared secret'
        $global:FakeGitHub.OrgSecrets = @('CLAUDE_CODE_OAUTH_TOKEN')

        $run = Invoke-Command start -Arguments @{ Name = 'acme'; Owner = 'acme-org'; Path = (Join-Path $script:repo.Root 'acme'); Private = $true; Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $global:FakeGitHub.Repos['acme-org/acme'].RepoSettings.visibility | Should -Be 'private'
        $run.Output | Should -Match ([regex]::Escape('Add the Actions secret GH_APP_PRIVATE_KEY to acme-org/acme'))
        $run.Output | Should -Not -Match 'secret CLAUDE_CODE_OAUTH_TOKEN'
    }

    It 'names no secret or variable when every one is shared by the organization' {
        $script:repo = Start-TemplateJourney -Name 'Commands: start with every secret and variable shared'
        $global:FakeGitHub.OrgSecrets = @(Get-OrchestratorSecretNames -Stored)
        foreach ($name in Get-OrchestratorVariableNames) { $global:FakeGitHub.OrgVariables[$name] = 'shared' }

        $run = Invoke-Command start -Arguments @{ Name = 'acme'; Owner = 'acme-org'; Path = (Join-Path $script:repo.Root 'acme'); Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $run.Output | Should -Not -Match 'Add the Actions (secret|variable)'
        Assert-FakeGitHubClean
    }

    It 'names the failed step and the command that finishes the job, which then changes nothing already done' {
        $script:repo = Start-TemplateJourney -Name 'Commands: start resumes'
        $folder = Join-Path $script:repo.Root 'acme'
        $global:FakeGitHub.RefuseProtection = $true

        $run = Invoke-Command start -Arguments @{ Name = 'acme'; Owner = 'acme-org'; Description = 'Acme'; Path = $folder; Root = $script:repo.Work }

        $run.Exit | Should -Be 1
        $run.Output | Should -Match 'Step 4 \(protect\) failed: '
        $run.Output | Should -Match ([regex]::Escape("pwsh -NoProfile -File .github/orchestrator/start.ps1 -Name acme -Owner acme-org -Path $folder -Resume"))
        $run.Output | Should -Not -Match 'Add the Actions (secret|variable)'
        $env:GITHUB_REPOSITORY | Should -Be $global:FakeGitHub.Repo
        $head = Invoke-NewRemoteGit @('rev-parse', 'refs/heads/main')
        $board = $global:FakeGitHub.Project.Number

        $global:FakeGitHub.RefuseProtection = $false
        $again = Invoke-Command start -Arguments @{ Name = 'acme'; Owner = 'acme-org'; Path = $folder; Resume = $true; Root = $script:repo.Work }

        $again.Exit | Should -Be 0 -Because $again.Output
        Invoke-NewRemoteGit @('rev-parse', 'refs/heads/main') | Should -Be $head -Because 'the setup commit is already pushed'
        $global:FakeGitHub.Project.Number | Should -Be $board -Because 'the board setup made is reused'
        @($global:FakeGitHub.Changes | Where-Object { $_ -like 'repository * created *' }) | Should -HaveCount 1
        $global:FakeGitHub.Repos['acme-org/acme'].Protection.enforce_admins | Should -BeTrue
        $again.Output | Should -Match ([regex]::Escape('Add the Actions variable GH_APP_CLIENT_ID to acme-org/acme'))
        Assert-FakeGitHubClean
    }

    It 'stops at setup when it claimed nothing because <Case>, and -Resume finishes it' -ForEach @(
        @{ Case = 'a read failed'; Resume = $false; Created = 1; Says = 'Could not read the releases of '
           Break = { Set-FakeGhFailure -Match 'repos/[^ ]+/releases' -Times 3 }; Mend = { } }
        @{ Case = 'an uncommitted change would be lost'; Resume = $true; Created = 0; Says = 'Uncommitted changes would be lost, commit or undo them first: AGENTS.md'
           Break = {
               param($Folder)
               $remote = New-GeneratedRemote -From $global:FakeGitHub.Remote -Branch 'main' -Into (Join-Path $script:repo.Root 'acme-generated.git')
               $null = Add-FakeRepository -Slug 'acme-org/acme' -Remote $remote -DefaultBranch 'main' -Settings @{
                   is_template = $false; clone_url = $remote
                   template_repository = [ordered]@{
                       name = ($global:FakeGitHub.Repo -split '/')[1]; full_name = $global:FakeGitHub.Repo
                       clone_url = $global:FakeGitHub.Remote; default_branch = 'main'
                   }
               }
               $null = & git clone --quiet $remote $Folder 2>&1
               Publish-TemplateRelease -Tag 'v3.2.1' -Sha "$(git --git-dir $global:FakeGitHub.Remote rev-parse refs/heads/main)".Trim()
               Add-Content -LiteralPath (Join-Path $Folder 'AGENTS.md') -Value 'Not committed yet.'
           }
           Mend = {
               param($Folder)
               Get-Content -LiteralPath (Join-Path $Folder 'AGENTS.md') | Should -Contain 'Not committed yet.' -Because 'the owner''s change is kept'
               $null = & git -C $Folder checkout --quiet -- AGENTS.md 2>&1
           } }
    ) {
        $script:repo = Start-TemplateJourney -Name "Commands: start claims nothing — $Case"
        $folder = Join-Path $script:repo.Root 'acme'
        & $Break $folder

        $run = Invoke-Command start -Arguments @{ Name = 'acme'; Owner = 'acme-org'; Path = $folder; Resume = $Resume; Root = $script:repo.Work }

        $run.Exit | Should -Be 1 -Because $run.Output
        $run.Output | Should -Match 'Step 2 \(setup\) failed: setup claimed nothing'
        $run.Output | Should -Match ([regex]::Escape("pwsh -NoProfile -File .github/orchestrator/start.ps1 -Name acme -Owner acme-org -Path $folder -Resume"))
        $run.Output | Should -Not -Match 'acme-org/acme is set up'
        $run.Output | Should -Not -Match 'Add the Actions (secret|variable)'
        Get-JourneyLog | Should -Match ([regex]::Escape($Says)) -Because 'setup names the cause'
        $new = $global:FakeGitHub.Repos['acme-org/acme']
        Invoke-NewRemoteGit @('log', '--format=%s', 'refs/heads/main') | Should -HaveCount 1 -Because 'nothing is pushed'
        $new.Protection | Should -BeNullOrEmpty
        $new.Collaborators.Count | Should -Be 0
        Get-Content -LiteralPath (Join-Path $folder 'pyproject.toml') | Should -Contain 'name = "sandbox"'
        $board = $global:FakeGitHub.Project.Number

        & $Mend $folder
        $again = Invoke-Command start -Arguments @{ Name = 'acme'; Owner = 'acme-org'; Path = $folder; Resume = $true; Root = $script:repo.Work }

        $again.Exit | Should -Be 0 -Because $again.Output
        $again.Output | Should -Match 'acme-org/acme is set up'
        Invoke-NewRemoteGit @('log', '--format=%s', 'refs/heads/main') | Should -HaveCount 2
        Invoke-NewRemoteGit @('show', 'refs/heads/main:pyproject.toml') | Should -Contain 'name = "acme"'
        $new.Protection.enforce_admins | Should -BeTrue
        $global:FakeGitHub.Project.Number | Should -Be $board -Because 'the board of the stopped run is reused'
        @($global:FakeGitHub.Calls | Where-Object { $_ -like 'gh project create *' }) | Should -HaveCount 1
        @($global:FakeGitHub.Changes | Where-Object { $_ -like 'repository * created *' }) | Should -HaveCount $Created
        Assert-FakeGitHubClean
    }

    It 'finishes a private start whose branch protection GitHub refuses, warns once and does not call it protected' {
        $script:repo = Start-TemplateJourney -Name 'Commands: start private no protection'
        $folder = Join-Path $script:repo.Root 'acme'
        $global:FakeGitHub.RefuseProtection = $true

        $run = Invoke-Command start -Arguments @{ Name = 'acme'; Owner = 'acme-org'; Path = $folder; Private = $true; Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $new = $global:FakeGitHub.Repos['acme-org/acme']
        $new.RepoSettings.visibility | Should -Be 'private'
        $new.Protection | Should -BeNullOrEmpty
        @([regex]::Matches($run.Output, 'no branch protection')).Count | Should -Be 1
        $new.RepoSettings.allow_merge_commit | Should -BeFalse
        $run.Output | Should -Not -Match 'protected'
        $lines = @($run.Output -split "`n" | Where-Object { $_.Trim() } | ForEach-Object { $_.TrimEnd() })
        $lines[-4] | Should -Be "✅ acme-org/acme is set up, in $folder."
        $lines[-3] | Should -Match '^Add the Actions secret '
        Assert-FakeGitHubClean
    }

    It 'puts the project on the board -Board names, creates no board, and takes nothing from this repository''s variables, .env or session' {
        $script:repo = Start-TemplateJourney -Name 'Commands: start on a shared board'
        $global:FakeGitHub.Project = New-FakeProject
        $global:FakeGitHub.Project.Owner = 'acme-org'
        [System.IO.File]::WriteAllText((Join-Path $script:repo.Work '.env'), "KANBAN_PROJECT_NUMBER=7`nKANBAN_PROJECT_OWNER=from-file`n")
        Set-FakeBoardVariables -Number '8' -Owner 'template-owner'
        $env:KANBAN_STATUS_FIELD_ID = 'template-status'
        $folder = Join-Path $script:repo.Root 'acme'

        $run = Invoke-Command start -Arguments @{ Name = 'acme'; Owner = 'acme-org'; Board = 'acme-org/5'; Path = $folder; Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $global:FakeGitHub.Project.Number | Should -Be 5
        $global:FakeGitHub.Project.Title | Should -Be 'Sandbox board' -Because 'the named board is used as it is'
        @($global:FakeGitHub.Changes | Where-Object { $_ -like 'board * created' }) | Should -HaveCount 0
        @($global:FakeGitHub.Calls | Where-Object { $_ -like 'gh project create *' }) | Should -HaveCount 0
        Test-Path -LiteralPath (Join-Path $folder '.env') | Should -BeFalse
        $new = $global:FakeGitHub.Repos['acme-org/acme']
        $new.Variables['KANBAN_PROJECT_NUMBER'] | Should -Be '5'
        $new.Variables['KANBAN_PROJECT_OWNER'] | Should -Be 'acme-org'
        foreach ($value in $new.Variables.Values) { "$value" | Should -Not -Match 'template-status|template-owner|from-file' }
        $global:FakeGitHub.Variables['KANBAN_PROJECT_NUMBER'] | Should -Be '8' -Because 'this repository''s own board stays'
        $run.Output | Should -Not -Match 'GH_BOARD_TOKEN' -Because 'the App reaches an organization''s board'
        Assert-FakeGitHubClean
    }

    It 'prints -Board in the command that finishes the job, which puts the project on that board though none was recorded' {
        $script:repo = Start-TemplateJourney -Name 'Commands: start on a shared board resumes'
        $global:FakeGitHub.Project = New-FakeProject
        $global:FakeGitHub.Project.Owner = 'acme-org'
        $folder = Join-Path $script:repo.Root 'acme'
        $global:FakeGitHub.FieldListError = 'gh: Bad Gateway (HTTP 502)'

        $run = Invoke-Command start -Arguments @{ Name = 'acme'; Owner = 'acme-org'; Board = 'acme-org/5'; Path = $folder; Root = $script:repo.Work }

        $run.Exit | Should -Be 1
        $run.Output | Should -Match 'Step 2 \(setup\) failed: '
        $run.Output | Should -Match ([regex]::Escape("pwsh -NoProfile -File .github/orchestrator/start.ps1 -Name acme -Owner acme-org -Board acme-org/5 -Path $folder -Resume"))
        $global:FakeGitHub.Repos['acme-org/acme'].Variables.Count | Should -Be 0

        $global:FakeGitHub.FieldListError = ''
        $again = Invoke-Command start -Arguments @{ Name = 'acme'; Owner = 'acme-org'; Board = 'acme-org/5'; Path = $folder; Resume = $true; Root = $script:repo.Work }

        $again.Exit | Should -Be 0 -Because $again.Output
        $global:FakeGitHub.Repos['acme-org/acme'].Variables['KANBAN_PROJECT_NUMBER'] | Should -Be '5'
        @($global:FakeGitHub.Calls | Where-Object { $_ -like 'gh project create *' }) | Should -HaveCount 0
        Assert-FakeGitHubClean
    }

    It 'names the new repository''s folder in the setup command that records a created board, and -Resume then uses that board' {
        $script:repo = Start-TemplateJourney -Name 'Commands: start cannot record its board'
        $global:FakeGitHub.CreatableOwners = @('owner', 'acme-org')
        $folder = Join-Path $script:repo.Root 'acme site'
        Set-FakeGhFailure -Match 'variable set KANBAN_PROJECT_NUMBER ' -Times 3

        $run = Invoke-Command start -Arguments @{ Name = 'acme'; Owner = 'acme-org'; Path = $folder; Root = $script:repo.Work }

        $run.Exit | Should -Be 1
        $board = "acme-org/$($global:FakeGitHub.Project.Number)"
        $run.Output | Should -Match ([regex]::Escape("pwsh -NoProfile -File .github/orchestrator/setup.ps1 -Root '$folder' -Board $board"))
        $run.Output | Should -Match ([regex]::Escape("-Path '$folder' -Resume"))

        # The clone's origin names the new repository to a person's run; here the session does.
        $template = $env:GITHUB_REPOSITORY
        $env:GITHUB_REPOSITORY = 'acme-org/acme'
        $setup = Invoke-Command setup -Arguments @{ Root = $folder; Board = $board }
        $env:GITHUB_REPOSITORY = $template
        $setup.Exit | Should -Be 0 -Because $setup.Output
        $again = Invoke-Command start -Arguments @{ Name = 'acme'; Owner = 'acme-org'; Path = $folder; Resume = $true; Root = $script:repo.Work }

        $again.Exit | Should -Be 0 -Because $again.Output
        "acme-org/$($global:FakeGitHub.Repos['acme-org/acme'].Variables['KANBAN_PROJECT_NUMBER'])" | Should -Be $board
        $global:FakeGitHub.Variables.Contains('KANBAN_PROJECT_NUMBER') | Should -BeFalse -Because 'the template is untouched'
        @($global:FakeGitHub.Calls | Where-Object { $_ -like 'gh project create *' }) | Should -HaveCount 1
        Assert-FakeGitHubClean
    }

    It 'starts under an organization owner: its repository, board and variables, and -Resume finishes it' {
        $script:repo = Start-TemplateJourney -Name 'Commands: start under an organization'
        $folder = Join-Path $script:repo.Root 'acme'
        $global:FakeGitHub.CreatableOwners = @('owner', 'acme-org')
        $global:FakeGitHub.RefuseProtection = $true

        $run = Invoke-Command start -Arguments @{ Name = 'acme'; Owner = 'acme-org'; Path = $folder; Root = $script:repo.Work }

        $run.Exit | Should -Be 1
        $run.Output | Should -Match 'Step 4 \(protect\) failed: '
        $run.Output | Should -Match ([regex]::Escape("start.ps1 -Name acme -Owner acme-org -Path $folder -Resume"))
        $new = $global:FakeGitHub.Repos['acme-org/acme']
        $new.RepoSettings.template_repository.full_name | Should -Be $global:FakeGitHub.Repo
        $global:FakeGitHub.Repos.Contains('owner/acme') | Should -BeFalse
        $global:FakeGitHub.Project.Owner | Should -Be 'acme-org'
        $board = $global:FakeGitHub.Project.Number
        $new.Variables['KANBAN_PROJECT_NUMBER'] | Should -Be "$board"
        $global:FakeGitHub.Variables.Contains('KANBAN_PROJECT_NUMBER') | Should -BeFalse -Because 'the template is untouched'

        $global:FakeGitHub.RefuseProtection = $false
        $again = Invoke-Command start -Arguments @{ Name = 'acme'; Owner = 'acme-org'; Path = $folder; Resume = $true; Root = $script:repo.Work }

        $again.Exit | Should -Be 0 -Because $again.Output
        @($global:FakeGitHub.Changes | Where-Object { $_ -like 'repository * created *' }) | Should -HaveCount 1
        $global:FakeGitHub.Project.Number | Should -Be $board
        $new.Protection.enforce_admins | Should -BeTrue
        $again.Output | Should -Match ([regex]::Escape('Add the Actions variable GH_APP_CLIENT_ID to acme-org/acme'))
        Assert-FakeGitHubClean
    }

    It 'starts on the login''s own account, <Case>: no collaborator call, and the missing secrets and variable named' -ForEach @(
        @{ Case = 'public, with no owner given and no board'; Private = $false; Given = @{}; Board = $false }
        @{ Case = 'private, with the owner in another case, on the board of that account -Board names as @me'; Private = $true; Board = $true
           Given = @{ Owner = 'OWNER'; Board = '@me/5' } }
    ) {
        $script:repo = Start-TemplateJourney -Name "Commands: start on the login's own account, $Case"
        $folder = Join-Path $script:repo.Root 'acme'
        $global:FakeGitHub.Project = New-FakeProject
        $global:FakeGitHub.Project.Owner = 'owner'
        # GitHub refuses branch protection to a private repository of a free personal account.
        $global:FakeGitHub.RefuseProtection = $Private

        $run = Invoke-Command start -Arguments (@{ Name = 'acme'; Path = $folder; Private = $Private; Root = $script:repo.Work } + $Given)

        $run.Exit | Should -Be 0 -Because $run.Output
        $new = $global:FakeGitHub.Repos['owner/acme']
        $new.RepoSettings.visibility | Should -Be $(if ($Private) { 'private' } else { 'public' })
        Invoke-NewRemoteGit @('log', '--format=%s', 'refs/heads/main') -Slug 'owner/acme' | Should -HaveCount 2
        Invoke-NewRemoteGit @('show', 'refs/heads/main:pyproject.toml') -Slug 'owner/acme' | Should -Contain 'name = "acme"'
        foreach ($label in Get-StateLabelTable) { $new.RepoLabels.Contains($label.Name) | Should -BeTrue }

        @($global:FakeGitHub.Calls | Where-Object { $_ -like 'gh project create *' }) | Should -BeNullOrEmpty
        if ($Board) {
            $new.Variables['KANBAN_PROJECT_NUMBER'] | Should -Be '5'
            $new.Variables['KANBAN_PROJECT_OWNER'] | Should -Be '@me'
        } else {
            @($global:FakeGitHub.Calls | Where-Object { $_ -like 'gh project *' -or $_ -like 'gh api graphql*' }) | Should -BeNullOrEmpty
            @($new.Variables.Keys) | Should -Be @('KANBAN_RUNNER_PROFILE')
            @([regex]::Matches($run.Output, 'name no board')) | Should -HaveCount 1
        }
        @($global:FakeGitHub.Calls | Where-Object { $_ -like '*/collaborators/*' }) | Should -BeNullOrEmpty
        if ($Private) {
            $new.Protection | Should -BeNullOrEmpty
            @([regex]::Matches($run.Output, 'no branch protection')) | Should -HaveCount 1
        } else {
            $new.Protection.enforce_admins | Should -BeTrue
        }
        $slug = @($global:FakeGitHub.Repos.Keys)[0]
        $lines = @($run.Output -split "`n" | Where-Object { $_.Trim() })
        @($lines | Where-Object { $_ -like 'Add the Actions *' }) | Should -Be @(
            "Add the Actions secret CLAUDE_CODE_OAUTH_TOKEN to $slug — SECURITY.md § Secrets"
            "Add the Actions secret GH_APP_PRIVATE_KEY to $slug — SECURITY.md § Secrets"
            if ($Board) { "Add the Actions secret GH_BOARD_TOKEN to $slug — SECURITY.md § Secrets" }
            "Add the Actions variable GH_APP_CLIENT_ID to $slug — SECURITY.md § GitHub App")
        Assert-FakeGitHubClean
    }

    It 'makes the creator, a private organization member GitHub reports as CONTRIBUTOR, a direct collaborator: their first issue is refined and their first comment routed' {
        $script:repo = Start-TemplateJourney -Name 'Commands: start recognises its creator'
        $folder = Join-Path $script:repo.Root 'acme'
        $creator = $global:FakeGitHub.Login

        $run = Invoke-Command start -Arguments @{ Name = 'acme'; Owner = 'acme-org'; Path = $folder; Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        $global:FakeGitHub.Repos['acme-org/acme'].Collaborators[$creator] | Should -Be 'admin'
        $global:FakeGitHub.Changes | Should -Contain "$creator a direct admin collaborator of acme-org/acme"
        @($global:FakeGitHub.Changes | Where-Object { $_ -like '* invited *' }) | Should -BeNullOrEmpty -Because 'a member is added, never invited'

        # The orchestrator runs in the new project, where the creator's membership is private:
        # GitHub would report them as CONTRIBUTOR, were they no direct collaborator.
        $module = Get-Module Orchestrator
        $template = & $module { $script:KanbanRepo }
        & $module { $script:KanbanRepo = 'acme-org/acme' }
        try {
            Add-FakeIssue -Number 1 -Title 'Greet the visitor by name' -Body (New-IssueBody) -AuthorAssociation 'CONTRIBUTOR' -Login $creator
            $question = [ordered]@{
                text = 'Greet by first name or full name?'; raised_by = 'refine'
                decision = 'First name — because it reads friendlier'; alternatives = @('Full name — formal')
            }
            Add-RefineEstimate
            Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer -Open @($question))
            Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
            Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

            $null = Invoke-Orchestration -IssueNumber 1 -From refine

            Get-FakeStateLabel 1 | Should -Be 'human:decision' -Because (Get-JourneyStory 1)

            Add-FakeComment -Issue 1 -Body 'First name, please.' -AuthorAssociation 'CONTRIBUTOR' -Login $creator
            Add-EngineResult -Task Refine -Answer (New-AnswerCheckAnswer -Answers @([ordered]@{ id = 1; status = 'answered'; decision = 'Greet by first name.' }))
            Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
            Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

            $null = Invoke-Orchestration -IssueNumber 1 -From comment

            Get-FakeStateLabel 1 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 1)
            $check = @(Get-FakeEngineCalls -Task Refine | Where-Object Label -eq 'Answer check')
            $check.Count | Should -Be 1
            $check[0].Prompt | Should -Match "OWNER'S NEW COMMENTS[\s\S]*\[$creator, [^\]]+\]\s+First name, please\."
        } finally {
            & $module { param($r) $script:KanbanRepo = $r } $template
        }
        Assert-JourneyClean
    }

    It 'stops at owner access when GitHub refuses the creator as a direct collaborator, naming the condition and the fix, and -Resume finishes it' {
        $script:repo = Start-TemplateJourney -Name 'Commands: start refused a collaborator'
        $folder = Join-Path $script:repo.Root 'acme'
        $global:FakeGitHub.RefuseCollaborator = $true

        $run = Invoke-Command start -Arguments @{ Name = 'acme'; Owner = 'acme-org'; Path = $folder; Root = $script:repo.Work }

        $run.Exit | Should -Be 1
        $run.Output | Should -Match 'Step 5 \(owner access\) failed: owner is not a direct collaborator of acme-org/acme; GitHub shows a private organization member as CONTRIBUTOR'
        $run.Output | Should -Match ([regex]::Escape('gh api --method PUT repos/acme-org/acme/collaborators/owner -f permission=admin'))
        $run.Output | Should -Match ([regex]::Escape("start.ps1 -Name acme -Owner acme-org -Path $folder -Resume"))
        $run.Output | Should -Not -Match 'Add the Actions (secret|variable)'
        $new = $global:FakeGitHub.Repos['acme-org/acme']
        $new.Collaborators.Count | Should -Be 0
        $new.Protection.enforce_admins | Should -BeTrue -Because 'the steps before it are done'
        $head = Invoke-NewRemoteGit @('rev-parse', 'refs/heads/main')

        $global:FakeGitHub.RefuseCollaborator = $false
        $again = Invoke-Command start -Arguments @{ Name = 'acme'; Owner = 'acme-org'; Path = $folder; Resume = $true; Root = $script:repo.Work }

        $again.Exit | Should -Be 0 -Because $again.Output
        $new.Collaborators['owner'] | Should -Be 'admin'
        Invoke-NewRemoteGit @('rev-parse', 'refs/heads/main') | Should -Be $head
        @($global:FakeGitHub.Changes | Where-Object { $_ -like 'repository * created *' }) | Should -HaveCount 1
        $again.Output | Should -Match ([regex]::Escape('Add the Actions variable GH_APP_CLIENT_ID to acme-org/acme'))
        Assert-FakeGitHubClean
    }

    It 'resumed while GitHub is still generating the repository, waits for its branch and stops at the clone, cloning nothing' {
        $script:repo = Start-TemplateJourney -Name 'Commands: start resumed too soon'
        $folder = Join-Path $script:repo.Root 'acme'
        # Created from the template, but its default branch is not there yet.
        $remote = Join-Path $script:repo.Root 'acme-generating.git'
        $null = & git init --quiet --bare $remote 2>&1
        $null = Add-FakeRepository -Slug 'acme-org/acme' -Remote $remote -Settings @{
            is_template = $false; clone_url = $remote
            template_repository = [ordered]@{ full_name = $global:FakeGitHub.Repo }
        }
        $config = & (Get-Module Orchestrator) { $OrchestratorConfig }
        $timeout = $config.NewRepositoryTimeoutSeconds
        $config.NewRepositoryTimeoutSeconds = 0
        try {
            $run = Invoke-Command start -Arguments @{ Name = 'acme'; Owner = 'acme-org'; Path = $folder; Resume = $true; Root = $script:repo.Work }
        } finally {
            $config.NewRepositoryTimeoutSeconds = $timeout
        }

        $run.Exit | Should -Be 1
        $run.Output | Should -Match 'Step 1 \(clone\) failed: the default branch main of acme-org/acme did not appear in time'
        $run.Output | Should -Match ([regex]::Escape("start.ps1 -Name acme -Owner acme-org -Path $folder -Resume"))
        Test-Path -LiteralPath $folder | Should -BeFalse -Because 'an empty repository is never cloned'
        @(& git --git-dir $remote for-each-ref 2>$null) | Should -HaveCount 0
        $global:FakeGitHub.Changes | Should -HaveCount 0
    }

    It 'finishes a repository made with Use this template on -Resume: sets the gh credential helper, starts from the template''s main when it has no release and says so once, and pushes the setup commit' {
        $script:repo = Start-TemplateJourney -Name 'Commands: start resumed without the helper'
        $folder = Join-Path $script:repo.Root 'acme'
        $remote = New-GeneratedRemote -From $global:FakeGitHub.Remote -Branch 'main' -Into (Join-Path $script:repo.Root 'acme-generated.git')
        $null = Add-FakeRepository -Slug 'acme-org/acme' -Remote $remote -DefaultBranch 'main' -Settings @{
            is_template = $false; clone_url = $remote
            template_repository = [ordered]@{
                name = ($global:FakeGitHub.Repo -split '/')[1]; full_name = $global:FakeGitHub.Repo
                clone_url = $global:FakeGitHub.Remote; default_branch = 'main'
            }
        }
        $null = & git clone --quiet $remote $folder 2>&1
        Get-CloneHelpers $folder | Should -HaveCount 0
        $globalBefore = [System.IO.File]::ReadAllBytes($env:GIT_CONFIG_GLOBAL)

        $run = Invoke-Command start -Arguments @{ Name = 'acme'; Owner = 'acme-org'; Path = $folder; Resume = $true; Root = $script:repo.Work }

        $run.Exit | Should -Be 0 -Because $run.Output
        Get-CloneHelpers $folder | Should -Be @('', '!gh auth git-credential')
        Invoke-NewRemoteGit @('log', '--format=%s', 'refs/heads/main') | Should -HaveCount 2 -Because $run.Output
        @([regex]::Matches((Get-JourneyLog), 'has no release to take')) | Should -HaveCount 1
        ((Invoke-NewRemoteGit @('show', 'refs/heads/main:.github/template-record.json')) -join "`n" | ConvertFrom-Json).commit |
            Should -Be "$(git --git-dir $global:FakeGitHub.Remote rev-parse refs/heads/main)".Trim() -Because 'without a release the record names the template''s head'
        [System.IO.File]::ReadAllBytes($env:GIT_CONFIG_GLOBAL) | Should -Be $globalBefore

        $again = Invoke-Command start -Arguments @{ Name = 'acme'; Owner = 'acme-org'; Path = $folder; Resume = $true; Root = $script:repo.Work }
        $again.Exit | Should -Be 0 -Because $again.Output
        Get-CloneHelpers $folder | Should -Be @('', '!gh auth git-credential')
        Assert-FakeGitHubClean
    }
}

Describe 'Command journey: the repository a Command acts on' {
    AfterEach { Stop-Journey $script:repo }

    It '<Command>, run from <From>, acts on the repository -Root names' -ForEach @(
        @{ Command = 'setup'; From = 'inside another repository'; Exit = 0; Says = 'Setup complete'
           Check = {
               foreach ($key in 'KANBAN_RUNNER_PROFILE', 'KANBAN_PROJECT_NUMBER') { $global:FakeGitHub.Variables[$key] | Should -Not -BeNullOrEmpty }
               @($global:FakeGitHub.RepoLabels.Keys) | Should -Contain 'agent:backlog'
           } }
        @{ Command = 'protect'; From = 'outside any repository'; Root = 'work'; Exit = 0; Says = "in '<slug>'"
           Check = {
               $global:FakeGitHub.Protection | Should -Not -BeNullOrEmpty
               $global:FakeGitHub.RepoSettings.allow_merge_commit | Should -BeFalse
           } }
        @{ Command = 'update'; From = 'inside another repository'; Exit = 0; Says = '<slug> was not created from a template' }
        @{ Command = 'start'; From = 'inside another repository'; Arguments = @{ Name = 'acme'; Path = 'acme' }; Exit = 1; Says = '<slug> is not a template repository' }
    ) {
        $script:repo = Start-Journey -Name "Commands: $Command from $From"
        Set-FakeBoardVariables
        $place = Clear-NamedRepository
        $settings = $place.OtherRecord.RepoSettings | ConvertTo-Json -Depth 6
        $arguments = @{ Root = $(if ($_.Root) { $_.Root } else { $script:repo.Work }) } + $(if ($_.Arguments) { $_.Arguments } else { @{} })

        Push-Location -LiteralPath $(if ($From -eq 'outside any repository') { $place.Outside } else { $place.Other })
        try {
            $run = Invoke-Command $Command -Arguments $arguments
            $context = Get-OrchestratorContext
        } finally { Pop-Location }

        $run.Exit | Should -Be $_.Exit -Because $run.Output
        $run.Output | Should -Match ([regex]::Escape($Says.Replace('<slug>', $place.Slug)))
        $context.Repo | Should -Be $place.Slug
        $context.DefaultBranch | Should -Be 'trunk'
        if ($Check) { & $Check }
        $place.OtherRecord.Variables.Count | Should -Be 0
        $place.OtherRecord.RepoLabels.Count | Should -Be 0
        $place.OtherRecord.Protection | Should -BeNullOrEmpty
        $place.OtherRecord.RepoSettings | ConvertTo-Json -Depth 6 | Should -Be $settings
        Assert-FakeGitHubClean
    }

    It 'stops before any write, naming the folder it looked in, when -Root holds no repository' {
        $script:repo = Start-Journey -Name 'Commands: no repository at -Root'
        $place = Clear-NamedRepository
        $empty = Join-Path $script:repo.Root 'empty'
        $null = New-Item -ItemType Directory -Path $empty

        Push-Location -LiteralPath $place.Other
        try { $run = Invoke-Command protect -Arguments @{ Root = '../empty' } } finally { Pop-Location }

        $run.Exit | Should -Be 1
        $run.Error | Should -Match ([regex]::Escape($empty))
        $run.Error | Should -Match 'GITHUB_REPOSITORY'
        $global:FakeGitHub.Changes | Should -BeNullOrEmpty
        Assert-FakeGitHubClean
    }

    It 'without -Root acts on the repository that holds it, and a later orchestrator run follows its own folder' {
        $script:repo = Start-Journey -Name 'Commands: no -Root' -Template
        $place = Clear-NamedRepository

        $run = Invoke-OwnCommand protect -From $place.Outside -RefineFrom $place.Other

        $run.Exit | Should -Be 0 -Because $run.Output
        $run.Output | Should -Match ([regex]::Escape("in '$($place.Slug)'"))
        $global:FakeGitHub.Changes | Should -Contain 'branch protection of main'
        $run.Refine | Should -Match 'nothing to refine'
        $run.ModuleRepo | Should -Be $place.OtherSlug
        Assert-FakeGitHubClean
    }
}

Describe 'Command journey: test' {
    # One row, as a child process: the full test run's git edge end to end. Every reason
    # Pester runs or is skipped for is a row of tests/decisions/PesterDecision.Tests.ps1.
    BeforeAll {
        function Invoke-RunGit {
            param([string]$Dir, [string[]]$GitArgs)
            $out = & git -C $Dir @GitArgs 2>&1
            if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') failed: $($out | Out-String)" }
            return @($out | ForEach-Object { "$_" })
        }

        function Set-RunFiles {
            param([string]$Dir, [hashtable]$Files)
            foreach ($path in $Files.Keys) {
                $full = Join-Path $Dir $path
                $null = New-Item -ItemType Directory -Force -Path (Split-Path $full)
                Set-Content -LiteralPath $full -Value $Files[$path] -Encoding utf8NoBOM -NoNewline
            }
        }

        # The template record of the tree at HEAD: what the template-update Command writes.
        function Write-TestRunRecord {
            param([string]$Dir)
            . (Join-Path $script:Commands 'TemplateRecord.ps1')
            $owned = @(Read-TemplateOwnedPaths -Text (Get-Content -LiteralPath (Join-Path $Dir '.github/orchestrator/update.ps1') -Raw) -Ref 'HEAD')
            $commit = @(Invoke-RunGit $Dir @('rev-parse', 'HEAD'))[0].Trim()
            $record = ConvertTo-TemplateRecord -Template 'octo/template' -Commit $commit -TreeLines @(Invoke-RunGit $Dir (@('ls-tree', '-r', 'HEAD', '--') + $owned))
            Set-Content -LiteralPath (Join-Path $Dir '.github/template-record.json') -Value (Format-TemplateRecordText -Record $record) -Encoding utf8NoBOM -NoNewline
            return $commit.Substring(0, 7)
        }
    }

    AfterEach { if ($script:runRoot) { Remove-Item -LiteralPath $script:runRoot -Recurse -Force -ErrorAction SilentlyContinue } }

    It 'the template-update pull request with a project change runs pytest alone, skips Pester and exits with pytest''s verdict' {
        # A project: a bare origin with origin/HEAD set, main holding the run's own files
        # and a record matching them; a branch that takes newer template files with their
        # record — as the template-update Command commits them — plus a project change and
        # an untracked file. pytest is a `uv` stand-in on PATH that fails.
        $script:runRoot = Join-Path ([IO.Path]::GetTempPath()) "test-run-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
        $work = Join-Path $script:runRoot 'work'
        $remote = Join-Path $script:runRoot 'remote.git'
        $stubs = Join-Path $script:runRoot 'bin'
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $work '.github/orchestrator'), $remote, $stubs
        Set-Content -LiteralPath (Join-Path $stubs 'uv.ps1') -Value "#Requires -Version 7.0`nWrite-Output 'pytest stand-in'`nexit 3`n"
        Set-RunFiles $work @{ 'AGENTS.md' = "# Agents`n"; 'tests/decisions/Trivial.Tests.ps1' = "Describe 'trivial' { It 'runs' { 1 | Should -Be 1 } }`n"; 'src/main.py' = "print('hello')`n" }
        foreach ($name in 'test.ps1', 'TestReport.ps1', 'TemplateRecord.ps1', 'update.ps1') {
            Copy-Item -LiteralPath (Join-Path $script:Commands $name) -Destination (Join-Path $work ".github/orchestrator/$name")
        }
        $null = Invoke-RunGit $remote @('init', '--quiet', '--bare', '-b', 'main')
        $null = Invoke-RunGit $work @('init', '--quiet', '-b', 'main')
        foreach ($setting in @(@('user.name', 'Journey'), @('user.email', 'journey@example.invalid'), @('commit.gpgsign', 'false'))) {
            $null = Invoke-RunGit $work (@('config') + $setting)
        }
        $null = Invoke-RunGit $work @('add', '-A')
        $null = Invoke-RunGit $work @('commit', '--quiet', '-m', 'chore: the template at its commit')
        $null = Write-TestRunRecord $work
        $null = Invoke-RunGit $work @('add', '-A')
        $null = Invoke-RunGit $work @('commit', '--quiet', '-m', 'chore(template): take the template')
        $null = Invoke-RunGit $work @('remote', 'add', 'origin', $remote)
        $null = Invoke-RunGit $work @('push', '--quiet', '-u', 'origin', 'main')
        $null = Invoke-RunGit $work @('remote', 'set-head', 'origin', 'main')
        $null = Invoke-RunGit $work @('checkout', '--quiet', '-b', 'template-update')
        Set-RunFiles $work @{ 'AGENTS.md' = "# Newer agents`n"; 'tests/decisions/Trivial.Tests.ps1' = "Describe 'newer' { It 'runs' { 1 | Should -Be 1 } }`n"; 'src/new.py' = "x = 1`n" }
        $null = Invoke-RunGit $work @('add', '-A')
        $null = Invoke-RunGit $work @('commit', '--quiet', '-m', 'chore(template): take the newer template')
        $short = Write-TestRunRecord $work
        $null = Invoke-RunGit $work @('commit', '--quiet', '--amend', '-a', '--no-edit')
        Set-Content -LiteralPath (Join-Path $work 'src/untracked.py') -Value "y = 2`n"

        $saved = $env:PATH
        try {
            $env:PATH = "$stubs$([IO.Path]::PathSeparator)$env:PATH"
            $output = (& pwsh -NoProfile -File (Join-Path $work '.github/orchestrator/test.ps1') 2>&1 | ForEach-Object { "$_" }) -join "`n"
            $exit = $LASTEXITCODE
        } finally {
            $env:PATH = $saved
            $global:LASTEXITCODE = 0
        }

        @($output -split "`n" | Where-Object { $_ -match '^Pester  ' }) | Should -Be @("Pester  skipped  template files match $short") -Because $output
        $output | Should -Not -Match '━━━ Pester' -Because 'no Pester test runs'
        $output | Should -Not -Match 'line coverage is below the floor' -Because 'no floor applies'
        $output | Should -Match 'Outliers  Pester  did not run'
        $output | Should -Match '(?m)^pytest  FAILED'
        $exit | Should -Be 1 -Because 'the exit code is pytest''s alone'
    }
}
