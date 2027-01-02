#Requires -Version 7.0
<#
    GitHub.ps1 — the one fake GitHub: a global `gh` function that answers from memory and records what changed.
    Dot-source it, call New-FakeGitHub and Install-FakeGitHub, set a starting state and read the end state.
    A `gh` call it does not know throws and is kept, so Assert-FakeGitHubClean fails the test even when the orchestrator caught
    the throw.
#>

if ($null -eq $global:OrchestratorJourneyTransitions) {
    $global:OrchestratorJourneyTransitions = [System.Collections.Generic.List[object]]::new()
}

# Flags of the gh calls the orchestrator makes that take no value.
$global:FakeGhSwitches = @('--paginate', '--draft', '--undo', '--name-only', '--comment', '--squash', '--delete-branch', '--checkout', '--force', '--include')

# The jq filters the orchestrator passes, by the call that passes them. A different
# filter is a different call: the fake refuses it rather than guess its output.
$global:FakeGhJq = @{
    Author      = '{association: .author_association, login: .user.login, type: .user.type}'
    OwnerType   = '.type'
    Sha         = '.sha'
    Releases    = '.[] | {tag_name, draft, prerelease, html_url} | @json'
    Variables   = '.variables[] | {name, value} | @json'
    RepoName    = '.nameWithOwner'
    RepoBranch  = '.defaultBranchRef.name'
    Number      = '.number'
    ChildState  = '{state, state_reason, title}'
    Labels      = 'map(.name) | .[]'
    Issue       = '{title: .title, body: .body, state: .state, labels: [.labels[].name], login: .user.login, type: .user.type, association: .author_association}'
    Owner       = '.[] | {login: .user.login, type: .user.type, association: .author_association, created_at: .created_at, body: .body} | @json'
    Bodies      = 'map(.body) | .[]'
    Issues      = '.[] | select(.pull_request == null) | .number'
    WorkflowRuns = '.workflow_runs[] | .id'
    RunJobs     = '.jobs[] | {id, name, status, conclusion, head_sha, run_id} | tojson'
    ChangedFiles = '.[] | {filename, previous_filename} | @json'
    Files       = '.[] | "\(.filename)\t+\(.additions) -\(.deletions)"'
    Login       = '.login'
    Survey      = '.[] | select(.pull_request == null) | {n: .number, u: .updated_at, l: [.labels[].name], b: (.issue_dependencies_summary.blocked_by // 0)} | @json'
    Queue       = '.[] | select(.pull_request == null) | {n: .number, b: (.issue_dependencies_summary.blocked_by // 0)} | @json'
    DependencySummary = '.issue_dependencies_summary'
    OpenBlockers = '.[] | select(.state == "open") | {number, title} | @json'
    Blocking    = '.[] | {n: .number, s: .state, l: [.labels[].name], b: (.issue_dependencies_summary.blocked_by // 0)} | @json'
    SecretNames = '.secrets[].name'
    RepoLabelNames   = '.[].name'
    DependabotLabels = '.[] | select(.user.login == "dependabot[bot]") | .labels[].name'
    # A journey runs in no workflow run, so the asking run's id is 0.
    LiveRuns    = '[.workflow_runs[] | select(.status != "completed" and .id != 0)] | length'
    Close       = '{state: .state, state_reason: .state_reason, closed_by: .closed_by.login, pull_request: (.pull_request != null), labels: [.labels[].name]}'
    Reopened    = '.[] | select(.event == "reopened") | .created_at'
    MergedHeads = '.[] | select(.merged_at != null and .head.repo.full_name == .base.repo.full_name) | .head.ref'
    PRHead      = '{state: .state, ref: .head.ref, repo: .head.repo.full_name}'
    HeadSha     = '.head.sha'
    Reviews     = '.[] | {id: .id, state: .state, login: .user.login, type: .user.type, association: .author_association, created_at: .submitted_at, body: .body} | @json'
    BoardItems  = '.[] | @json'
    ReviewComments = '.[] | {review_id: .pull_request_review_id, login: .user.login, type: .user.type, association: .author_association, created_at: .created_at, body: .body, path: .path, line: .line, original_line: .original_line} | @json'
}

# ── Starting state ───────────────────────────────────────────────────────────

function New-FakeGitHub {
    param([string]$Remote = '', [string]$Journey = '', [string]$Login = 'owner')
    $module = Get-Module Orchestrator
    if (-not $module) { throw 'New-FakeGitHub: import the Orchestrator module first.' }
    $facts = & $module { @{
        Repo          = $KanbanRepo
        DefaultBranch = $KanbanDefaultBranch
        States        = @($StateLabels.Keys)
        Required      = @($OrchestratorConfig.RequiredChecks)
    } }
    $global:FakeGitHub = @{
        Repo           = $facts.Repo
        DefaultBranch  = $facts.DefaultBranch
        StateLabels    = $facts.States
        RequiredChecks = $facts.Required
        Remote         = $Remote
        Journey        = $Journey
        Login          = $Login
        CreatableOwners = @($Login)
        Issues         = [ordered]@{}
        Comments       = [System.Collections.Generic.List[object]]::new()
        PullRequests   = [System.Collections.Generic.List[object]]::new()
        PrReviews      = [System.Collections.Generic.List[object]]::new()   # { Id; PR; State; Body; Login; Type; AuthorAssociation; CreatedAt }
        PrReviewComments = [System.Collections.Generic.List[object]]::new() # { ReviewId; PR; Path; Line; OriginalLine; Body; Login; Type; AuthorAssociation; CreatedAt }
        CheckRuns      = @{}          # sha → jobs; a sha without jobs gets the default jobs
        WorkflowRuns   = @{}          # workflow run id → @{ Sha; Workflow }
        CheckConclusion = 'success'   # every required check on every pushed commit, unless set
        Rerun          = @{ Conclusions = @{}; Fail = $false; Requests = [System.Collections.Generic.List[string]]::new(); Jobs = [System.Collections.Generic.List[object]]::new() }
        CheckDefaults  = @{ Conclusions = @{}; Missing = @(); Runs = @() }
        Runs           = [System.Collections.Generic.List[object]]::new()   # { Id; Name; Group; Status; Conclusion }
        RefuseRuns     = $false
        RefuseSurvey   = $false       # the open-issues listing the hourly check reads
        RefuseIssueCreate = $false
        RefuseMergedList = $false
        RefuseBoard    = $false       # an issue's card (GraphQL) and the items listing (REST)
        RefusePrReady  = $false       # `--undo` too
        RefuseGraphql  = $false       # the App's GraphQL limit used up (#645): REST still answers
        # Expired sign-ins (#665): a call with one of these as GH_TOKEN fails with HTTP 401.
        RefuseTokens   = [System.Collections.Generic.List[string]]::new()
        SignInEnds     = [System.Collections.Generic.List[object]]::new()   # { Token; Match; After }
        BodyWrites     = [System.Collections.Generic.List[object]]::new()   # { Issue; Body }
        JobLogs        = @{}          # job id → log text
        Board          = [System.Collections.Generic.List[object]]::new()
        Project        = (New-FakeProject)
        BoardsAhead    = 0            # the owner's other boards, listed before Project
        PrViewWarning  = ''           # a notice on standard error while the call still succeeds
        FieldListError = ''           # a login without the project scope
        # Without template_repository the repository is the template itself (is_template marks it one).
        RepoSettings   = (New-FakeRepoSettings -Settings @{ default_branch = $facts.DefaultBranch })
        # Newest first: { head_sha; conclusion }.
        TemplateRuns   = @()
        # { tag_name; draft; prerelease; html_url }; a tag without an entry has no release.
        TemplateReleases = @()
        FailTemplateHead = $false
        # As PUT, but each required check is { context; app_id }, app_id $null for a check open to any source.
        Protection     = $null
        UnpinnedChecks = @()          # check names a protection PUT leaves open to any source
        RefuseSecretScanning = $false # for a public repository too; a private one always refuses
        RefuseProtection = $false
        OutdatedRepoReads = $false    # a read after a settings PATCH serves the settings from before it
        SettingsAnswer = @{}          # setting → the value a PATCH's answer shows instead of the one sent
        RefuseCollaborator = $false
        Collaborators  = [ordered]@{} # login → permission
        Variables      = [ordered]@{}
        RepoLabels     = [ordered]@{} # label name → @{ Color; Description }
        Secrets        = @()
        OrgSecrets     = @()
        OrgVariables   = [ordered]@{}
        OwnerTypes     = @{}          # owner → 'User' | 'Organization' | '' (the read fails); by default only the login is a user
        App            = ''           # the App's slug; '' = the login writes
        Repos          = [ordered]@{} # slug → record
        Dispatches     = [System.Collections.Generic.List[object]]::new()
        Failures       = [System.Collections.Generic.List[object]]::new()   # { Match; After; Body; Times; Exit; Message }
        Sleeps         = [System.Collections.Generic.List[int]]::new()      # seconds asked for, never waited
        Calls          = [System.Collections.Generic.List[string]]::new()
        SignIns        = [System.Collections.Generic.List[object]]::new()   # { Call; Token; Board }
        BoardToken     = ''           # the one token a user's board accepts
        BoardTokenScopes = @('project', 'repo')   # X-Oauth-Scopes; $null = no such header
        CardReads      = [System.Collections.Generic.List[int]]::new()      # issue numbers
        CardAdds       = [System.Collections.Generic.List[object]]::new()   # { Project; Content }
        CardEdits      = [System.Collections.Generic.List[object]]::new()   # { Project; Item; Field }
        Changes        = [System.Collections.Generic.List[string]]::new()
        Unknown        = [System.Collections.Generic.List[string]]::new()
        Transitions    = [System.Collections.Generic.List[object]]::new()
        Pending        = @{}          # issue → state label removed, waiting for its successor
        Clock          = 0
    }
    return $global:FakeGitHub
}

function New-FakeRepoSettings {
    param([hashtable]$Settings = @{})
    $answer = [ordered]@{
        visibility = 'public'; allow_squash_merge = $true; allow_merge_commit = $true; allow_rebase_merge = $true
        squash_merge_commit_title = 'COMMIT_OR_PR_TITLE'; squash_merge_commit_message = 'COMMIT_MESSAGES'
        delete_branch_on_merge = $false; allow_update_branch = $false
        security_and_analysis = [ordered]@{ secret_scanning = @{ status = 'disabled' }; secret_scanning_push_protection = @{ status = 'disabled' } }
    }
    foreach ($k in $Settings.Keys) { $answer[$k] = $Settings[$k] }
    return $answer
}

function Add-FakeRepository {
    param([Parameter(Mandatory)][string]$Slug, [hashtable]$Settings = @{}, [string]$Remote = '', [string]$DefaultBranch = 'main')
    $record = @{
        Repo = $Slug; DefaultBranch = $DefaultBranch; Remote = $Remote
        RepoSettings = (New-FakeRepoSettings -Settings (@{ name = ($Slug -split '/')[1]; full_name = $Slug; default_branch = $DefaultBranch } + $Settings))
        Protection = $null; Variables = [ordered]@{}; RepoLabels = [ordered]@{}; Secrets = @()
        Collaborators = [ordered]@{}
    }
    $global:FakeGitHub.Repos[$Slug] = $record
    return $record
}

# A plain function, not a Pester mock: a mock costs far more on each of a run's thousands of gh calls.
# A test's own `Mock gh` still wins over it. -NoPester is for a process with no Pester run, where Mock does not work.
function Install-FakeGitHub {
    param([switch]$NoPester)
    if ($null -eq $global:FakeGhInstalled) {
        $global:FakeGhInstalled = @{ Saved = (Get-Item -LiteralPath 'function:global:gh' -ErrorAction SilentlyContinue)?.ScriptBlock }
    }
    function global:gh { Invoke-FakeGh -Arguments $args }
    # A retry's back-off is recorded, never waited.
    if ($NoPester) {
        & (Get-Module Orchestrator) { function script:Start-Sleep { param([int]$Seconds) $global:FakeGitHub.Sleeps.Add($Seconds) } }
        return
    }
    Mock Start-Sleep -ModuleName Orchestrator -MockWith {
        if ($global:FakeGitHub) { $global:FakeGitHub.Sleeps.Add([int]$Seconds) }
        if ($global:FakeCli) { $global:FakeCli.Sleeps.Add([int]$Seconds) }
    }
}

function Uninstall-FakeGitHub {
    if ($null -eq $global:FakeGhInstalled) { return }
    Remove-Item -LiteralPath 'function:global:gh' -Force -ErrorAction SilentlyContinue
    if ($global:FakeGhInstalled.Saved) { Set-Item -LiteralPath 'function:global:gh' -Value $global:FakeGhInstalled.Saved }
    $global:FakeGhInstalled = $null
}

# -After lets that many matching calls answer first; -Body narrows to a write whose JSON body matches.
function Set-FakeGhFailure {
    param([Parameter(Mandatory)][string]$Match, [int]$Times = 1, [int]$After = 0, [string]$Body = '', [int]$Exit = 1, [string]$Message = 'gh: Service Unavailable (HTTP 503)')
    $global:FakeGitHub.Failures.Add(@{ Match = $Match; After = $After; Body = $Body; Times = $Times; Exit = $Exit; Message = $Message })
}

# The chosen call itself is refused too; -After counts as in Set-FakeGhFailure.
function Set-FakeSignInEnd {
    param([Parameter(Mandatory)][string]$Token, [Parameter(Mandatory)][string]$Match, [int]$After = 0)
    $global:FakeGitHub.SignInEnds.Add(@{ Token = $Token; Match = $Match; After = $After })
}

function Get-FakeInputBody {
    param([hashtable]$Flags)
    if (-not $Flags['--input'] -or -not (Test-Path -LiteralPath $Flags['--input'])) { return '' }
    try { $request = Get-Content -LiteralPath $Flags['--input'] -Raw | ConvertFrom-Json -AsHashtable } catch { return '' }
    if ($request -isnot [hashtable] -or -not $request.Contains('body')) { return '' }
    return "$($request.body)"
}

# -Status, -Priority and -Fields make a board with lanes of its own, an old P0, or a field setup must create.
function New-FakeProject {
    param([object[]]$Fields = $null, [string[]]$Status = @((Get-LaneVariables).Keys), [string[]]$Priority = @(Get-PriorityScale))
    $option = { param($Field, $Name) [pscustomobject]@{ id = "OPT_${Field}_$Name"; name = $Name; color = 'BLUE'; description = "The $Name option" } }
    if ($null -eq $Fields) {
        $Fields = @(
            [pscustomobject]@{ id = 'FIELD_status'; name = 'Status'; type = 'ProjectV2SingleSelectField'
                options = @($Status | ForEach-Object { & $option 'status' $_ }) }
            [pscustomobject]@{ id = 'FIELD_estimate'; name = 'Estimate'; type = 'ProjectV2Field' }
            [pscustomobject]@{ id = 'FIELD_priority'; name = 'Priority'; type = 'ProjectV2SingleSelectField'
                options = @($Priority | ForEach-Object { & $option 'priority' $_ }) }
        )
    }
    return [pscustomobject]@{
        Number = 5; Owner = 'octo'; Id = 'PROJECT_FAKE'; Title = 'Sandbox board'
        Fields = [System.Collections.Generic.List[object]]::new([object[]]@($Fields))
    }
}

function Set-FakeUserBoard {
    param([Parameter(Mandatory)][string]$Token)
    $global:FakeGitHub.OwnerTypes[$global:FakeGitHub.Project.Owner] = 'User'
    $global:FakeGitHub.BoardToken = $Token
}

function Get-FakeOwnerType {
    param([string]$Owner)
    if ($global:FakeGitHub.OwnerTypes.ContainsKey($Owner)) { return $global:FakeGitHub.OwnerTypes[$Owner] }
    return $(if ($Owner -eq $global:FakeGitHub.Login) { 'User' } else { 'Organization' })
}

function Get-FakeBoardSettings {
    $p = $global:FakeGitHub.Project
    $field = { param($Name) $p.Fields | Where-Object name -eq $Name | Select-Object -First 1 }
    $lane = { param($Name) ((& $field 'Status').options | Where-Object name -eq $Name).id }
    $settings = [ordered]@{
        KANBAN_PROJECT_NUMBER   = "$($p.Number)"
        KANBAN_PROJECT_OWNER    = $p.Owner
        KANBAN_PROJECT_ID       = $p.Id
        KANBAN_STATUS_FIELD_ID  = (& $field 'Status').id
    }
    $lanes = Get-LaneVariables
    foreach ($name in $lanes.Keys) { $settings[$lanes[$name]] = & $lane $name }
    $estimate = & $field 'Estimate'
    if ($estimate) { $settings['KANBAN_ESTIMATE_FIELD_ID'] = $estimate.id }
    $priority = & $field 'Priority'
    if ($priority) {
        $settings['KANBAN_PRIORITY_FIELD_ID'] = $priority.id
        # As setup writes them: only the options on the scale.
        foreach ($o in @($priority.options | Where-Object { $_.name -cin @(Get-PriorityScale) })) { $settings["KANBAN_PRIORITY_OPT_$($o.name)"] = $o.id }
    }
    return $settings
}

function Set-FakeBoardVariables {
    param([string]$Number = '5', [string]$Owner = 'octo')
    $global:FakeGitHub.Variables['KANBAN_PROJECT_NUMBER'] = $Number
    $global:FakeGitHub.Variables['KANBAN_PROJECT_OWNER']  = $Owner
}

# An archived card stays on GitHub's board but is no longer shown; -Board is another board's id.
function Add-FakeBoardItem {
    param([Parameter(Mandatory)][int]$Issue, [string]$Status = 'Backlog', $Estimate = $null, [string]$Priority = $null, [switch]$NoStatus, [switch]$Archived,
          [string]$Board = $global:FakeGitHub.Project.Id)
    $item = [pscustomobject]@{
        id = $(if ($Board -eq $global:FakeGitHub.Project.Id) { "ITEM_$Issue" } else { "ITEM_${Issue}_$Board" }); project = $Board
        content = [pscustomobject]@{ number = $Issue; repository = $global:FakeGitHub.Repo }
        estimate = $Estimate; priority = $Priority
        archived_at = $(if ($Archived) { '2026-12-01T00:00:00Z' } else { $null })
    }
    if (-not $NoStatus) { $item | Add-Member -NotePropertyName status -NotePropertyValue $Status }
    $global:FakeGitHub.Board.Add($item)
}

function Get-FakeBoardItem {
    param([Parameter(Mandatory)][int]$Issue)
    return @($global:FakeGitHub.Board | Where-Object { $_.content.number -eq $Issue -and $_.project -eq $global:FakeGitHub.Project.Id }) | Select-Object -First 1
}

# -Estimate and -Priority also state the board's settings in the process environment, as setup leaves them.
function Add-FakeIssue {
    param(
        [Parameter(Mandatory)][int]$Number,
        [string]$Title = "Issue $Number",
        [string]$Body = '',
        [string[]]$Labels = @(),
        [string]$AuthorAssociation = 'OWNER',
        [string]$Login = $global:FakeGitHub.Login,
        [string]$Type = 'User',
        [string]$State = 'OPEN',
        [int]$IdleMinutes = 0,
        [int]$Estimate = 0,
        [string]$Priority = '',
        [int[]]$BlockedBy = @()
    )
    $global:FakeGitHub.Issues["$Number"] = [pscustomobject]@{
        Number            = $Number
        Title             = $Title
        Body              = $Body
        State             = $State
        AuthorAssociation = $AuthorAssociation
        Login             = $Login
        Type              = $Type
        Labels            = [System.Collections.Generic.List[string]]::new([string[]]@($Labels))
        UpdatedAt         = Get-FakeNow
        StateReason       = $(if ($State -eq 'CLOSED') { 'completed' } else { $null })
        ClosedBy          = $(if ($State -eq 'CLOSED') { $Login } else { $null })
        Reopened          = [System.Collections.Generic.List[string]]::new()
        BlockedBy         = @($BlockedBy)
    }
    if ($IdleMinutes -gt 0) { Set-FakeIssueIdle -Number $Number -Minutes $IdleMinutes }
    if ($Estimate -gt 0 -or $Priority) {
        $global:FakeGitHub.Board.Add([pscustomobject]@{
            id = "ITEM_$Number"; project = $global:FakeGitHub.Project.Id; content = [pscustomobject]@{ number = $Number; repository = $global:FakeGitHub.Repo }
            status = 'Backlog'; estimate = $(if ($Estimate -gt 0) { $Estimate } else { $null }); priority = $(if ($Priority) { $Priority } else { $null })
            archived_at = $null
        })
        $settings = Get-FakeBoardSettings
        foreach ($k in $settings.Keys) { [System.Environment]::SetEnvironmentVariable($k, $settings[$k]) }
    }
}

function Get-FakeOpenBlockers {
    param([Parameter(Mandatory)]$Issue)
    return @(@($Issue.BlockedBy) | ForEach-Object { $global:FakeGitHub.Issues["$_"] } | Where-Object { $_ -and $_.State -eq 'OPEN' })
}

# Only the issue changes: the closed event's job is the journey's to run (Complete-ClosedIssue).
function Close-FakeIssue {
    param([Parameter(Mandatory)][int]$Number, [ValidateSet('completed', 'not_planned', 'duplicate')][string]$Reason = 'completed', [string]$By = $global:FakeGitHub.Login)
    $issue = Get-FakeIssueRecord -Number $Number
    $issue.State = 'CLOSED'; $issue.StateReason = $Reason; $issue.ClosedBy = $By
    Update-FakeActivity $issue
    $global:FakeGitHub.Changes.Add("#${Number}: closed as $Reason by $By")
}

function Open-FakeIssue {
    param([Parameter(Mandatory)][int]$Number)
    $issue = Get-FakeIssueRecord -Number $Number
    $issue.State = 'OPEN'; $issue.StateReason = 'reopened'; $issue.ClosedBy = $null
    $issue.Reopened.Add((Get-FakeNow))
    Update-FakeActivity $issue
    $global:FakeGitHub.Changes.Add("#${Number}: reopened")
}

# Only its record, for the listings: no branch on the remote.
function Add-FakeMergedPullRequest {
    param([Parameter(Mandatory)][int]$Number, [Parameter(Mandatory)][string]$Head)
    $null = Add-FakePullRequest -Number $Number -Head $Head -State MERGED
}

# Only its record: no branch on the remote. -HeadRepo is a fork's slug for a fork.
function Add-FakePullRequest {
    param(
        [Parameter(Mandatory)][int]$Number, [Parameter(Mandatory)][string]$Head,
        [ValidateSet('OPEN', 'CLOSED', 'MERGED')][string]$State = 'OPEN', [string]$HeadRepo = $global:FakeGitHub.Repo,
        [string]$Author = $global:FakeGitHub.Login, [string[]]$Labels = @()
    )
    $pr = [pscustomobject]@{
        Number = $Number; Title = "From $Head"; Body = ''; Head = $Head; HeadSha = ''; Base = $global:FakeGitHub.DefaultBranch
        State = $State; IsDraft = $false; Reviews = [System.Collections.Generic.List[string]]::new(); Author = $Author
        MergedBy = $(if ($State -eq 'MERGED') { $global:FakeGitHub.Login } else { '' }); HeadRepo = $HeadRepo; Labels = @($Labels)
    }
    $global:FakeGitHub.PullRequests.Add($pr)
    return $pr
}

# GitHub keeps it with the issue comments, under the PR's number.
function Add-FakePrComment {
    param(
        [Parameter(Mandatory)][int]$PR, [Parameter(Mandatory)][string]$Body,
        [string]$AuthorAssociation = 'OWNER', [string]$Login = $global:FakeGitHub.Login, [string]$Type = 'User'
    )
    if (-not (Get-FakePullRequest -Number $PR)) { throw "The fake GitHub holds no pull request #$PR." }
    $global:FakeGitHub.Comments.Add([pscustomobject]@{
        Id = $global:FakeGitHub.Comments.Count + 1; Issue = $PR; Body = $Body
        AuthorAssociation = $AuthorAssociation; Login = $Login; Type = $Type; CreatedAt = Get-FakeNow
    })
}

# In -Comments (@{ Path; Line; OriginalLine; Body }) Line is $null for a line the diff no longer shows.
function Add-FakeReview {
    param(
        [Parameter(Mandatory)][int]$PR,
        [Parameter(Mandatory)][ValidateSet('APPROVED', 'CHANGES_REQUESTED', 'COMMENTED')][string]$State,
        [string]$Body = '', [hashtable[]]$Comments = @(),
        [string]$AuthorAssociation = 'OWNER', [string]$Login = $global:FakeGitHub.Login, [string]$Type = 'User'
    )
    $fake = $global:FakeGitHub
    if (-not (Get-FakePullRequest -Number $PR)) { throw "The fake GitHub holds no pull request #$PR." }
    $id = [long](9001 + $fake.PrReviews.Count)
    foreach ($c in $Comments) {
        $fake.PrReviewComments.Add([pscustomobject]@{
            ReviewId = $id; PR = $PR; Path = $c.Path; Line = $c.Line
            OriginalLine = $(if ($c.ContainsKey('OriginalLine')) { $c.OriginalLine } else { $c.Line })
            Body = $c.Body; Login = $Login; Type = $Type; AuthorAssociation = $AuthorAssociation; CreatedAt = Get-FakeNow
        })
    }
    $fake.PrReviews.Add([pscustomobject]@{
        Id = $id; PR = $PR; State = $State; Body = $Body
        Login = $Login; Type = $Type; AuthorAssociation = $AuthorAssociation; CreatedAt = Get-FakeNow
    })
    return $id
}

function Set-FakeIssueIdle {
    param([Parameter(Mandatory)][int]$Number, [Parameter(Mandatory)][int]$Minutes)
    $issue = Get-FakeIssueRecord -Number $Number
    $issue.UpdatedAt = (Get-Date).ToUniversalTime().AddMinutes(-$Minutes).ToString('yyyy-MM-ddTHH:mm:ssZ')
}

# Every comment moves back by the same amount, so their order stays.
function Set-FakeCommentsIdle {
    param([Parameter(Mandatory)][int]$Number, [Parameter(Mandatory)][int]$Minutes)
    $comments = @($global:FakeGitHub.Comments | Where-Object { $_.Issue -eq $Number })
    if ($comments.Count -eq 0) { return }
    $newest = @($comments | ForEach-Object { [datetimeoffset]::Parse($_.CreatedAt).UtcDateTime } | Sort-Object)[-1]
    $shift  = (Get-Date).ToUniversalTime().AddMinutes(-$Minutes) - $newest
    foreach ($c in $comments) {
        $c.CreatedAt = [datetimeoffset]::Parse($c.CreatedAt).UtcDateTime.Add($shift).ToString('yyyy-MM-ddTHH:mm:ssZ')
    }
    if ($global:FakeGitHub.Issues.Contains("$Number")) { Set-FakeIssueIdle -Number $Number -Minutes $Minutes }
}

function Add-FakeComment {
    param(
        [Parameter(Mandatory)][int]$Issue,
        [Parameter(Mandatory)][string]$Body,
        [string]$AuthorAssociation = 'OWNER',
        [string]$Login = $global:FakeGitHub.Login,
        [string]$Type = 'User'
    )
    $record = Get-FakeIssueRecord -Number $Issue
    $global:FakeGitHub.Comments.Add([pscustomobject]@{
        Id                = $global:FakeGitHub.Comments.Count + 1
        Issue             = $Issue
        Body              = $Body
        AuthorAssociation = $AuthorAssociation
        Login             = $Login
        Type              = $Type
        CreatedAt         = Get-FakeNow
    })
    $record.UpdatedAt = $global:FakeGitHub.Comments[-1].CreatedAt
}

# @{ name = conclusion }, all in one workflow run.
function Set-FakeCheckRuns {
    param([Parameter(Mandatory)][string]$Sha, [Parameter(Mandatory)][hashtable]$Conclusions, [hashtable]$Logs = @{})
    $id = 1000
    $global:FakeGitHub.CheckRuns[$Sha] = @($Conclusions.Keys | ForEach-Object {
        $id++
        if ($Logs.ContainsKey($_)) { $global:FakeGitHub.JobLogs["$id"] = $Logs[$_] }
        New-FakeCheckRun -Id $id -Name $_ -Conclusion $Conclusions[$_] -Sha $Sha
    })
}

# For every pushed commit: a journey cannot know the sha before the orchestrator pushes.
# A conclusion of $null is a job still running. -Runs adds jobs: @{ Name; Conclusion; Status; Age; OtherCommit; Workflow }, Age
# 'older' or 'newer' than the required jobs, Workflow 'second' for a second workflow run of the commit.
function Set-FakeChecks {
    param([hashtable]$Conclusions = @{}, [string[]]$Missing = @(), [hashtable]$Logs = @{}, [object[]]$Runs = @())
    $fake = $global:FakeGitHub
    foreach ($name in @($Conclusions.Keys) + @($Missing) + @($Logs.Keys)) {
        if ($name -notin $fake.RequiredChecks) { throw "Set-FakeChecks: '$name' is not a required check ($($fake.RequiredChecks -join ', '))." }
    }
    $fake.CheckDefaults = @{ Conclusions = $Conclusions; Missing = @($Missing); Runs = @($Runs) }
    foreach ($name in $Logs.Keys) { $fake.JobLogs["$(Get-FakeDefaultJobId -Name $name)"] = $Logs[$name] }
}

# A conclusion of $null is a job still running; -Fail makes the re-run request itself fail.
function Set-FakeRerun {
    param([hashtable]$Conclusions = @{}, [switch]$Fail)
    $global:FakeGitHub.Rerun.Conclusions = $Conclusions
    $global:FakeGitHub.Rerun.Fail = [bool]$Fail
}

# Without -Merged it is closed unmerged; GitHub refuses to merge a draft, so -Ready marks it ready first.
function Complete-FakePullRequest {
    param([Parameter(Mandatory)][int]$Number, [switch]$Merged, [switch]$Ready)
    $fake = $global:FakeGitHub
    $pr = Get-FakePullRequest -Number $Number
    if (-not $pr) { throw "The fake GitHub holds no pull request #$Number." }
    if ($pr.State -ne 'OPEN') { throw "Pull request #$Number is $($pr.State), not open." }
    $sha = @(Invoke-FakeRemoteGit -GitArgs @('for-each-ref', '--format=%(objectname)', "refs/heads/$($pr.Head)"))[0]
    if ($sha) { $pr.HeadSha = $sha }
    if ($Ready -and $pr.IsDraft) {
        $pr.IsDraft = $false
        $fake.Changes.Add("PR #$Number marked ready by the owner")
    }
    if ($Merged) {
        if ($pr.IsDraft) { throw "Pull request #$Number is still a draft — GitHub refuses to merge it (pass -Ready)." }
        Merge-FakePullRequest -PR $pr -DeleteBranch
        $pr.MergedBy = $fake.Login
        $fake.Changes.Add("PR #$Number merged by the owner")
    } else {
        $pr.State = 'CLOSED'
        $fake.Changes.Add("PR #$Number closed by the owner")
    }
    return @{ PRNumber = $Number; Branch = $pr.Head; Merged = [bool]$Merged }
}

function Set-FakeAppIdentity {
    param([string]$Slug = '')
    $global:FakeGitHub.App = $Slug
}

# ── End state ─────────────────────────────────────────────────────────────────

function Get-FakeIssue {
    param([Parameter(Mandatory)][int]$Number)
    return Get-FakeIssueRecord -Number $Number
}

# The orchestrator promises exactly one state label.
function Get-FakeStateLabel {
    param([Parameter(Mandatory)][int]$Number)
    $labels = @((Get-FakeIssueRecord -Number $Number).Labels | Where-Object { $_ -in $global:FakeGitHub.StateLabels })
    if ($labels.Count -gt 1) { throw "Issue #$Number carries more than one state label: $($labels -join ', ')" }
    return $labels | Select-Object -First 1
}

function Get-FakeComments {
    param([Parameter(Mandatory)][int]$Issue)
    return @($global:FakeGitHub.Comments | Where-Object { $_.Issue -eq $Issue })
}

function Get-FakeCommentHeadings {
    param([Parameter(Mandatory)][int]$Issue)
    return @(Get-FakeComments -Issue $Issue |
        Where-Object { $_.Body.StartsWith('🤖') -or $_.Body.StartsWith('·') } |
        ForEach-Object { ($_.Body -split '\r?\n')[0].Trim() })
}

function Get-FakePullRequest {
    param([string]$Head = '', [int]$Number = 0)
    return @($global:FakeGitHub.PullRequests | Where-Object {
        ($Head -and $_.Head -eq $Head) -or ($Number -and $_.Number -eq $Number)
    }) | Select-Object -First 1
}

function Get-FakePrTimeline {
    param([Parameter(Mandatory)][int]$Number)
    $prefix = "PR #$Number "
    return @($global:FakeGitHub.Changes | Where-Object { $_.StartsWith($prefix) } | ForEach-Object { $_.Substring($prefix.Length) })
}

function Get-FakeDispatches {
    return @($global:FakeGitHub.Dispatches | ForEach-Object {
        $fields = @{}
        foreach ($f in @($_.Fields)) { $k, $v = "$f" -split '=', 2; $fields[$k] = $v }
        [pscustomobject]@{ Workflow = $_.Workflow; Stage = $fields['stage']; Issue = [int]$fields['issue_number'] }
    })
}

function Get-FakeRuns {
    return @($global:FakeGitHub.Runs)
}

# -Name starts a run of its own, as for one already going when the journey begins.
function Start-FakeRun {
    param([long]$Id = 0, [string]$Name = '', [string]$Group = 'implement-ship')
    $run = if ($Id) { @($global:FakeGitHub.Runs | Where-Object Id -eq $Id)[0] } else { Add-FakeRun -Name $Name -Group $Group }
    if (-not $run) { throw "The fake GitHub holds no run $Id." }
    $run.Status = 'in_progress'
    return $run
}

function Complete-FakeRun {
    param([Parameter(Mandatory)][long]$Id, [string]$Conclusion = 'success')
    $run = @($global:FakeGitHub.Runs | Where-Object Id -eq $Id)[0]
    if (-not $run) { throw "The fake GitHub holds no run $Id." }
    $run.Status = 'completed'
    $run.Conclusion = $Conclusion
}

function Get-FakeTransitions {
    Complete-FakeTransitions
    return @($global:FakeGitHub.Transitions)
}

function Assert-FakeGitHubClean {
    Complete-FakeTransitions
    if ($global:FakeGitHub.Unknown.Count -gt 0) {
        throw "The fake GitHub was asked calls it does not know:`n$($global:FakeGitHub.Unknown -join "`n")"
    }
}

# ── Internals ─────────────────────────────────────────────────────────────────

function Get-FakeNow {
    # GitHub's `since` has a one-second resolution.
    $global:FakeGitHub.Clock++
    return (Get-Date).ToUniversalTime().AddSeconds($global:FakeGitHub.Clock).ToString('yyyy-MM-ddTHH:mm:ssZ')
}

function Get-FakeWriter {
    $fake = $global:FakeGitHub
    if ($fake.App) { return @{ Login = "$($fake.App)[bot]"; Type = 'Bot'; Association = 'NONE' } }
    return @{ Login = $fake.Login; Type = 'User'; Association = 'OWNER' }
}

function Get-FakeIssueRecord {
    param([int]$Number)
    $issue = $global:FakeGitHub.Issues["$Number"]
    if (-not $issue) { throw "The fake GitHub holds no issue #$Number." }
    return $issue
}

function Add-FakeTransition {
    param([int]$Issue, $From, $To)
    $t = [pscustomobject]@{ Journey = $global:FakeGitHub.Journey; Issue = $Issue; From = $From; To = $To }
    $global:FakeGitHub.Transitions.Add($t)
    $global:OrchestratorJourneyTransitions.Add($t)
}

# A removal no add followed: the issue was left without that state label.
function Complete-FakeTransitions {
    param([int]$Except = 0)
    foreach ($n in @($global:FakeGitHub.Pending.Keys)) {
        if ([int]$n -eq $Except) { continue }
        Add-FakeTransition -Issue ([int]$n) -From $global:FakeGitHub.Pending[$n] -To $null
        $global:FakeGitHub.Pending.Remove($n)
    }
}

function Update-FakeActivity {
    param($Issue)
    $Issue.UpdatedAt = Get-FakeNow
}

function Remove-FakeLabel {
    param([int]$Number, [string]$Label)
    $issue = Get-FakeIssueRecord -Number $Number
    if (-not $issue.Labels.Remove($Label)) { return $false }
    Update-FakeActivity $issue
    $global:FakeGitHub.Changes.Add("#${Number}: label - $Label")
    if ($Label -in $global:FakeGitHub.StateLabels -and -not $global:FakeGitHub.Pending.ContainsKey("$Number")) {
        $global:FakeGitHub.Pending["$Number"] = $Label
    }
    return $true
}

function Add-FakeLabel {
    param([int]$Number, [string]$Label)
    $issue = Get-FakeIssueRecord -Number $Number
    if ($issue.Labels.Contains($Label)) { return }
    if ($Label -in $global:FakeGitHub.StateLabels) {
        $from = if ($global:FakeGitHub.Pending.ContainsKey("$Number")) { $global:FakeGitHub.Pending["$Number"] }
                else { @($issue.Labels | Where-Object { $_ -in $global:FakeGitHub.StateLabels }) | Select-Object -First 1 }
        $global:FakeGitHub.Pending.Remove("$Number")
        Add-FakeTransition -Issue $Number -From $from -To $Label
    }
    $issue.Labels.Add($Label)
    Update-FakeActivity $issue
    $global:FakeGitHub.Changes.Add("#${Number}: label + $Label")
    # The agent:backlog label event starts orchestrator.yml's implement job.
    if ($Label -eq 'agent:backlog') { $null = Add-FakeRun -Name "implement #$Number $($issue.Title)" -Group 'implement-ship' }
}

# GitHub keeps one pending run per group: a new one cancels the one already waiting.
function Add-FakeRun {
    param([string]$Name, [string]$Group)
    $fake = $global:FakeGitHub
    $busy = @($fake.Runs | Where-Object { $_.Group -eq $Group -and $_.Status -eq 'in_progress' }).Count -gt 0
    if ($busy) {
        foreach ($waiting in @($fake.Runs | Where-Object { $_.Group -eq $Group -and $_.Status -in 'queued', 'pending', 'waiting' })) {
            $waiting.Status = 'completed'
            $waiting.Conclusion = 'cancelled'
        }
    }
    $run = [pscustomobject]@{
        Id = [long](7001 + $fake.Runs.Count); Name = $Name; Group = $Group
        Status = $(if ($busy) { 'pending' } else { 'queued' }); Conclusion = $null
    }
    $fake.Runs.Add($run)
    return $run
}

function Read-FakeBodyFile {
    param([string]$Path)
    return "$(Get-Content -LiteralPath $Path -Raw -Encoding utf8)".TrimEnd("`r", "`n")
}

function Get-FakePrUrl {
    param([int]$Number)
    return "https://github.com/$($global:FakeGitHub.Repo)/pull/$Number"
}

function Get-FakeNextNumber {
    $numbers = @($global:FakeGitHub.Issues.Values | ForEach-Object { $_.Number }) +
               @($global:FakeGitHub.PullRequests | ForEach-Object { $_.Number }) + 0
    return ([int]($numbers | Measure-Object -Maximum).Maximum) + 1
}

function Get-FakeRepoRecord {
    param([string]$Slug)
    $fake = $global:FakeGitHub
    if ($Slug -eq $fake.Repo) { return $fake }
    if ($fake.Repos.Contains($Slug)) { return $fake.Repos[$Slug] }
    return $null
}

function Get-FakeLocalRepo {
    $origin = "$(git remote get-url origin 2>$null)".Trim()
    $global:LASTEXITCODE = 0
    if (-not $origin) { Stop-FakeGh 1 'no git remotes found' }
    $full = { param($p) [IO.Path]::GetFullPath($p).TrimEnd('/', '\') }
    foreach ($record in $global:FakeGitHub.Repos.Values) {
        if ($record.Remote -and (& $full $record.Remote) -eq (& $full $origin)) { return $record }
    }
    return $global:FakeGitHub
}

# A direct collaborator reads COLLABORATOR; a private organization member reads as an outsider until made one.
function Get-FakeAssociation {
    param($Record, [string]$Login, [string]$Association)
    $outsider = $Association -in @('CONTRIBUTOR', 'FIRST_TIME_CONTRIBUTOR', 'FIRST_TIMER', 'NONE')
    if ($outsider -and $Record -and $Record.Collaborators -and $Record.Collaborators.Contains($Login)) { return 'COLLABORATOR' }
    return $Association
}

function New-FakeGeneratedRepository {
    param([Parameter(Mandatory)]$Template, [Parameter(Mandatory)][string]$Slug, [Parameter(Mandatory)]$Request)
    $fake   = $global:FakeGitHub
    $branch = $Template.DefaultBranch
    $remote = New-GeneratedRemote -From $Template.Remote -Branch $branch `
        -Into (Join-Path (Split-Path $fake.Remote) "generated-$($Slug -replace '/', '-').git")
    $record = Add-FakeRepository -Slug $Slug -Remote $remote -DefaultBranch $branch -Settings @{
        description = "$($Request.description)"; is_template = $false; clone_url = $remote
        visibility  = $(if ($Request.private) { 'private' } else { 'public' })
        template_repository = [ordered]@{
            name = ($Template.Repo -split '/')[1]; full_name = $Template.Repo; clone_url = $Template.Remote; default_branch = $branch
            html_url = "https://github.com/$($Template.Repo)"
        }
    }
    $fake.Changes.Add("repository $Slug created from $($Template.Repo)")
    return $record
}

function Invoke-FakeRemoteGit {
    param([string[]]$GitArgs)
    $remote = $global:FakeGitHub.Remote
    if (-not $remote) { throw 'The fake GitHub has no remote — pass New-FakeGitHub -Remote.' }
    $out = & git --git-dir $remote @GitArgs 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') on the fake remote failed: $($out | Out-String)" }
    return @($out | ForEach-Object { "$_" })
}

# Workflow is the fake's own (which of the commit's runs holds the job) and is never served.
function New-FakeCheckRun {
    param([int]$Id, [string]$Name, $Conclusion, [string]$Sha, [int]$Workflow = 1)
    return [pscustomobject]@{
        id = $Id; name = $Name; head_sha = $Sha
        status = if ($null -eq $Conclusion) { 'in_progress' } else { 'completed' }; conclusion = $Conclusion
        workflow = $Workflow
    }
}

function Get-FakeCommitJobs {
    param([string]$Sha)
    $fake = $global:FakeGitHub
    $rerun = @($fake.Rerun.Jobs | Where-Object { $_.head_sha -eq $Sha })
    if ($fake.CheckRuns.ContainsKey($Sha)) { return @($fake.CheckRuns[$Sha]) + $rerun }
    if ($fake.CheckConclusion) { return @(Get-FakeDefaultCheckRuns -Sha $Sha) + $rerun }
    return @()
}

function Get-FakeDefaultJobId {
    param([string]$Name)
    return 2001 + [array]::IndexOf([string[]]@($global:FakeGitHub.RequiredChecks), $Name)
}

function Get-FakeDefaultCheckRuns {
    param([string]$Sha)
    $fake = $global:FakeGitHub
    $defaults = $fake.CheckDefaults
    $i = 0
    $extra = @(foreach ($r in @($defaults.Runs)) {
        $i++
        $id  = if ($r.Age -eq 'older') { 1000 + $i } else { 3000 + $i }
        $run = New-FakeCheckRun -Id $id -Name $r.Name -Conclusion $r.Conclusion -Sha $(if ($r.OtherCommit) { 'f' * 40 } else { $Sha }) `
            -Workflow $(if ($r.Workflow) { 2 } else { 1 })
        if ($r.Status) { $run.status = $r.Status }
        $run
    })
    return @($extra) + @($fake.RequiredChecks | Where-Object { $_ -notin $defaults.Missing } | ForEach-Object {
        $conclusion = if ($defaults.Conclusions.ContainsKey($_)) { $defaults.Conclusions[$_] } else { $fake.CheckConclusion }
        New-FakeCheckRun -Id (Get-FakeDefaultJobId -Name $_) -Name $_ -Conclusion $conclusion -Sha $Sha
    })
}

function Merge-FakePullRequest {
    param($PR, [switch]$DeleteBranch)
    $tree = @(Invoke-FakeRemoteGit -GitArgs @('merge-tree', '--write-tree', "refs/heads/$($PR.Base)", $PR.HeadSha))[0]
    $base = @(Invoke-FakeRemoteGit -GitArgs @('rev-parse', "refs/heads/$($PR.Base)"))[0]
    $commit = @(Invoke-FakeRemoteGit -GitArgs @('commit-tree', $tree, '-p', $base, '-m', "$($PR.Title) (#$($PR.Number))"))[0]
    Invoke-FakeRemoteGit -GitArgs @('update-ref', "refs/heads/$($PR.Base)", $commit) | Out-Null
    if ($DeleteBranch) { Invoke-FakeRemoteGit -GitArgs @('update-ref', '-d', "refs/heads/$($PR.Head)") | Out-Null }
    $PR.State = 'MERGED'
}

function Get-FakePrDiff {
    param($PR, [ValidateSet('patch', 'names', 'numstat', 'status')][string]$Shape)
    $range = "refs/heads/$($PR.Base)...$($PR.HeadSha)"
    switch ($Shape) {
        'names'   { return Invoke-FakeRemoteGit -GitArgs @('diff', '--name-only', $range) }
        'numstat' { return Invoke-FakeRemoteGit -GitArgs @('diff', '--numstat', $range) }
        'status'  { return Invoke-FakeRemoteGit -GitArgs @('diff', '--name-status', '--find-renames', $range) }
        default   { return Invoke-FakeRemoteGit -GitArgs @('diff', $range) }
    }
}

function ConvertTo-FakePrJson {
    param($PR, [string[]]$Fields)
    $all = @{
        number            = $PR.Number
        url               = (Get-FakePrUrl -Number $PR.Number)
        isDraft           = $PR.IsDraft
        headRefName       = $PR.Head
        baseRefName       = $PR.Base
        isCrossRepository = [bool]($PR.PSObject.Properties['HeadRepo'] -and $PR.HeadRepo -and $PR.HeadRepo -ne $global:FakeGitHub.Repo)
        title             = $PR.Title
        body              = $PR.Body
        state             = $PR.State
    }
    $o = [ordered]@{}
    foreach ($f in $Fields) {
        if (-not $all.ContainsKey($f)) { throw "pr field '$f'" }
        $o[$f] = $all[$f]
    }
    return [pscustomobject]$o
}

function Select-FakeJqField {
    param($Object, [string]$Jq)
    if ($Jq -notmatch '^\.(\w+)$') { throw "jq '$Jq'" }
    return "$($Object.($Matches[1]))"
}

# ── The board's two reads and two writes ──────────────────────────────────────

# An archived card is given only when the query asks for archived items too (GitHub's default).
function Get-FakeBoardCardAnswer {
    param([Parameter(Mandatory)]$Request)
    $fake = $global:FakeGitHub
    $v = $Request.variables
    $number = [int]$v.number
    $fake.CardReads.Add($number)
    if ($fake.RefuseBoard) { Stop-FakeGh 1 'gh: API rate limit exceeded for installation (HTTP 403)' }
    if ("$($v.owner)/$($v.name)" -ne $fake.Repo) { Stop-FakeGh 1 "gh: Could not resolve to a Repository with the name '$($v.owner)/$($v.name)'." }
    $withArchived = $Request.query -notmatch 'includeArchived:\s*false'
    $p = $fake.Project
    $nodes = @(if ($p) {
        foreach ($item in @($fake.Board | Where-Object { $_.content.number -eq $number -and $_.content.repository -eq $fake.Repo })) {
            if ($item.archived_at -and -not $withArchived) { continue }
            $values = @(foreach ($f in $p.Fields) {
                $key = switch ($f.name) { 'Status' { 'status' } 'Estimate' { 'estimate' } 'Priority' { 'priority' } default { '' } }
                if (-not $key -or -not $item.PSObject.Properties[$key] -or $null -eq $item.$key) { continue }
                if ($key -eq 'estimate') { [ordered]@{ number = [double]$item.$key; field = @{ id = $f.id } } }
                else { [ordered]@{ name = "$($item.$key)"; field = @{ id = $f.id } } }
            })
            [ordered]@{
                id = $item.id; isArchived = [bool]$item.archived_at
                project = @{ id = $item.project }
                fieldValues = @{ nodes = $values }
            }
        }
    })
    return (@{ data = @{ repository = @{ issue = @{ id = (Get-FakeNodeId -Issue $number); projectItems = @{ nodes = $nodes } } } } } | ConvertTo-Json -Depth 10 -Compress)
}

function Get-FakeNodeId {
    param([Parameter(Mandatory)][int]$Issue)
    return "I_$Issue"
}

# As on GitHub, adding an issue that is there already answers with its card.
function Add-FakeBoardCard {
    param([Parameter(Mandatory)]$Variables)
    $fake = $global:FakeGitHub
    $fake.CardAdds.Add([pscustomobject]@{ Project = $Variables.project; Content = $Variables.content })
    $n = @($fake.Issues.Values | Where-Object { (Get-FakeNodeId -Issue $_.Number) -eq $Variables.content }).Number
    foreach ($unknown in @(if ($Variables.project -ne $fake.Project.Id) { $Variables.project }; if (-not $n) { $Variables.content })) {
        Stop-FakeGh 1 "gh: Could not resolve to a node with the global id of '$unknown'"
    }
    if (-not (Get-FakeBoardItem -Issue $n)) {
        Add-FakeBoardItem -Issue $n -NoStatus
        $fake.Changes.Add("#${n}: added to the board")
    }
    return (@{ data = @{ addProjectV2ItemById = @{ item = @{ id = (Get-FakeBoardItem -Issue $n).id } } } } | ConvertTo-Json -Depth 5 -Compress)
}

function Set-FakeBoardCardField {
    param([Parameter(Mandatory)]$Variables)
    $fake = $global:FakeGitHub
    $fake.CardEdits.Add([pscustomobject]@{ Project = $Variables.project; Item = $Variables.item; Field = $Variables.field })
    $item  = @($fake.Board | Where-Object { $_.id -eq $Variables.item -and $_.project -eq $Variables.project }) | Select-Object -First 1
    $field = @($fake.Project.Fields | Where-Object id -eq $Variables.field) | Select-Object -First 1
    if ($Variables.project -ne $fake.Project.Id -or -not $item -or -not $field) {
        Stop-FakeGh 1 "gh: Could not resolve to a node (board $($Variables.project), item $($Variables.item), field $($Variables.field))"
    }
    if ($null -ne $Variables.value.number) {
        $value = [int]$Variables.value.number
    } else {
        $option = @($field.options | Where-Object id -eq $Variables.value.singleSelectOptionId) | Select-Object -First 1
        if (-not $option) { Stop-FakeGh 1 "gh: '$($Variables.value.singleSelectOptionId)' is not an option of $($field.name)" }
        $value = $option.name
    }
    $key = switch ($field.name) { 'Status' { 'status' } 'Estimate' { 'estimate' } 'Priority' { 'priority' } default { throw 'unknown' } }
    $item | Add-Member -NotePropertyName $key -NotePropertyValue $value -Force
    $fake.Changes.Add("board item $($item.id) $($field.name) = $value")
    return (@{ data = @{ updateProjectV2ItemFieldValue = @{ projectV2Item = @{ id = $item.id } } } } | ConvertTo-Json -Depth 5 -Compress)
}

# The path must match the owner's type, as on GitHub: orgs/… for a user's board is a 404.
function Get-FakeBoardItemListing {
    param([string]$Account, [string]$Owner, [int]$Number, [hashtable]$Query, [bool]$Paginate)
    $fake = $global:FakeGitHub
    if ($fake.RefuseBoard) { Stop-FakeGh 1 'gh: Bad Gateway (HTTP 502)' }
    if (-not $fake.Project -or $fake.Project.Owner -ne $Owner -or $fake.Project.Number -ne $Number -or
        ($Account -eq 'users') -ne ((Get-FakeOwnerType -Owner $Owner) -eq 'User')) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
    $items = @($fake.Board | Where-Object project -eq $fake.Project.Id)
    foreach ($term in @("$($Query['q'])" -split '\s+' | Where-Object { $_ })) {
        $items = @(switch -Regex ($term) {
            '^repo:(.+)$'    { $repo = $Matches[1]; $items | Where-Object { $_.content.repository -eq $repo } }
            '^is:issue$'     { $items }
            '^is:closed$'    { $items | Where-Object { $i = $fake.Issues["$($_.content.number)"]; $i -and $i.State -eq 'CLOSED' } }
            '^-status:(.+)$' { $lane = $Matches[1]; $items | Where-Object { -not $_.PSObject.Properties['status'] -or $_.status -ne $lane } }
            default          { throw 'unknown' }
        })
    }
    $perPage = if ($Query['per_page']) { [int]$Query['per_page'] } else { 30 }
    if (-not $Paginate) { $items = @($items | Select-Object -First $perPage) }
    return (@($items | ForEach-Object {
        [ordered]@{ id = $_.id; content_type = 'Issue'; archived_at = $_.archived_at; content = @{ number = $_.content.number } } | ConvertTo-Json -Depth 4 -Compress
    }) -join "`n")
}

# ── The dispatcher: one gh call ───────────────────────────────────────────────

function Invoke-FakeGh {
    param([object[]]$Arguments)
    # An unquoted list (`--json title,labels,state`) reaches a native command comma-joined, and this function as an array.
    $argv = @(foreach ($a in $Arguments) { if ($a -is [array]) { $a -join ',' } else { "$a" } })
    $line = "gh $($argv -join ' ')"
    $fake = $global:FakeGitHub
    if (-not $fake) { throw "The fake GitHub is not set up (New-FakeGitHub) — $line" }
    $fake.Calls.Add($line)

    # A flag given twice keeps every value.
    $pos   = [System.Collections.Generic.List[string]]::new()
    $flags = @{}
    for ($i = 0; $i -lt $argv.Count; $i++) {
        $a = $argv[$i]
        if ($a -match '^-{1,2}[A-Za-z]') {
            $value = if ($a -in $global:FakeGhSwitches) { $true } else { $i++; $argv[$i] }
            if ($flags.ContainsKey($a)) { $flags[$a] = @($flags[$a]) + $value } else { $flags[$a] = $value }
        } else {
            $pos.Add($a)
        }
    }

    $board = Test-FakeBoardCall -Pos $pos
    $fake.SignIns.Add([pscustomobject]@{ Call = $line; Token = "$env:GH_TOKEN"; Board = $board })

    # Set-AgentState removes the old label before it adds the new one, so an add pairs with the removal before it.
    $labelAdd = ($pos.Count -ge 2 -and $pos[0] -eq 'api' -and $flags['--method'] -eq 'POST' -and $pos[1] -match '/issues/(\d+)/labels$')
    Complete-FakeTransitions -Except $(if ($labelAdd) { [int]$Matches[1] } else { 0 })

    try {
        $global:LASTEXITCODE = 0
        if ($fake.RefuseGraphql -and (Test-FakeGraphqlCall -Pos $pos)) {
            Stop-FakeGh 1 'GraphQL: API rate limit already exceeded for installation ID 1. (RATE_LIMIT)'
        }
        $failure = @($fake.Failures | Where-Object {
            $_.Times -gt 0 -and $line -match $_.Match -and (-not $_.Body -or (Get-FakeInputBody -Flags $flags) -match $_.Body)
        }) | Select-Object -First 1
        if ($failure -and $failure.After -gt 0) { $failure.After--; $failure = $null }
        if ($failure) { $failure.Times--; Stop-FakeGh $failure.Exit $failure.Message }
        foreach ($end in @($fake.SignInEnds | Where-Object { $_.Token -eq "$env:GH_TOKEN" -and $line -match $_.Match })) {
            if ($end.After -gt 0) { $end.After-- } else { $fake.RefuseTokens.Add($end.Token); $null = $fake.SignInEnds.Remove($end) }
        }
        if ($env:GH_TOKEN -and $fake.RefuseTokens.Contains("$env:GH_TOKEN")) {
            $status = if ($flags['--include']) { "HTTP/2.0 401 Unauthorized`nContent-Type: application/json; charset=utf-8`n`n{`"message`":`"Bad credentials`",`"status`":`"401`"}`n" } else { '' }
            Stop-FakeGh 1 "${status}gh: Bad credentials (HTTP 401)"
        }
        # GitHub refuses an App's token on a user's board (#721).
        if ($board -and $fake.BoardToken -and $env:GH_TOKEN -and $env:GH_TOKEN -ne $fake.BoardToken) {
            Stop-FakeGh 1 "GraphQL: Could not resolve to a ProjectV2 with the number $($fake.Project.Number). (user.projectV2)"
        }
        # Without read:org GitHub refuses the board token these calls (#735).
        if ($board -and $fake.BoardToken -and $env:GH_TOKEN -eq $fake.BoardToken -and 'read:org' -notin $fake.BoardTokenScopes) {
            if ($pos[0] -eq 'project' -and $flags['--owner']) { Stop-FakeGh 1 'unknown owner type' }
            if ($flags['--input'] -and (Get-Content -LiteralPath $flags['--input'] -Raw) -match '\.\.\. on Organization \{[^}]*\blogin\b') {
                Stop-FakeGh 1 "gh: Your token has not been granted the required scopes to execute this query. The 'login' field requires one of the following scopes: ['read:org']."
            }
        }
        $out = Invoke-FakeGhRoute -Pos $pos -Flags $flags
        # --include: the response's status line and headers come first, as gh prints them.
        $scopes = if ($null -ne $fake.BoardTokenScopes) { "X-Oauth-Scopes: $($fake.BoardTokenScopes -join ', ')`n" } else { '' }
        if ($flags['--include']) { return "HTTP/2.0 200 OK`nContent-Type: application/json; charset=utf-8`n$scopes`n$(@($out) -join "`n")" }
        return $out
    } catch {
        if ("$($_.Exception.Message)" -like 'FAKE-EXIT|*') {
            $parts = "$($_.Exception.Message)" -split '\|', 3
            $global:LASTEXITCODE = [int]$parts[1]
            return $parts[2]
        }
        $message = "Unknown gh call: $line$(if ($_.Exception.Message -notlike 'unknown') { " ($($_.Exception.Message))" })"
        $fake.Unknown.Add($message)
        $global:LASTEXITCODE = 1
        throw $message
    }
}

function Test-FakeGraphqlCall {
    param([System.Collections.Generic.List[string]]$Pos)
    if ($Pos.Count -eq 0) { return $false }
    if ($Pos[0] -in @('issue', 'pr', 'project')) { return $true }
    if ($Pos.Count -ge 2 -and "$($Pos[0]) $($Pos[1])" -in @('repo view', 'api graphql')) { return $true }
    return $false
}

function Test-FakeBoardCall {
    param([System.Collections.Generic.List[string]]$Pos)
    if ($Pos.Count -lt 2) { return $false }
    return $Pos[0] -eq 'project' -or ($Pos[0] -eq 'api' -and $Pos[1] -match '^graphql$|^(orgs|users)/[^/]+/projectsV2/')
}

function Stop-FakeGh {
    param([int]$Exit, [string]$Message)
    throw "FAKE-EXIT|$Exit|$Message"
}

function Invoke-FakeGhRoute {
    param([System.Collections.Generic.List[string]]$Pos, [hashtable]$Flags)
    $fake = $global:FakeGitHub
    $jq   = $Flags['--jq']
    $cmd  = "$($Pos[0]) $(if ($Pos.Count -gt 1) { $Pos[1] })".Trim()

    switch -Regex ($cmd) {
        '^auth status$' { return "github.com`n  ✓ Logged in to github.com account $($fake.Login) (fake)" }

        '^api graphql$' {
            # An option sent with an id keeps it; a new one gets a fresh id.
            if (-not $Flags['--input']) { throw 'unknown' }
            $request = Read-FakeBodyFile -Path $Flags['--input'] | ConvertFrom-Json
            if ($request.query -match '^\s*query\b' -and $request.query -match '\bprojectItems\(') {
                return Get-FakeBoardCardAnswer -Request $request
            }
            if ($request.query -match '^\s*mutation\b' -and $request.query -match '\baddProjectV2ItemById\(') {
                return Add-FakeBoardCard -Variables $request.variables
            }
            if ($request.query -match '^\s*mutation\b' -and $request.query -match '\bupdateProjectV2ItemFieldValue\(') {
                return Set-FakeBoardCardField -Variables $request.variables
            }
            $field   = @($fake.Project.Fields | Where-Object id -eq $request.variables.field) | Select-Object -First 1
            if (-not $field) { Stop-FakeGh 1 "gh: Could not resolve to a node with the global id of '$($request.variables.field)'" }
            if ($request.query -match '^\s*query\b' -and $request.query -match 'options \{ id name color description \}') {
                return (@{ data = @{ node = @{ options = @($field.options) } } } | ConvertTo-Json -Depth 6 -Compress)
            }
            if ($request.query -match '^\s*mutation\b' -and $request.query -match 'updateProjectV2Field') {
                $field.options = @(foreach ($o in @($request.variables.options)) {
                    if (-not $o.name -or -not $o.color -or $null -eq $o.description) { Stop-FakeGh 1 'gh: an option needs a name, a color and a description' }
                    if ($o.id) {
                        if ($o.id -notin @($field.options.id)) { Stop-FakeGh 1 "gh: '$($o.id)' is not an option of $($field.name)" }
                        [pscustomobject]@{ id = $o.id; name = $o.name; color = $o.color; description = $o.description }
                    } else {
                        $fake.Changes.Add("board option $($o.name) added")
                        [pscustomobject]@{ id = "OPT_status_$($o.name)_new"; name = $o.name; color = $o.color; description = $o.description }
                    }
                })
                $options = @($field.options | Select-Object id, name)
                return (@{ data = @{ updateProjectV2Field = @{ projectV2Field = @{ options = $options } } } } | ConvertTo-Json -Depth 8 -Compress)
            }
            throw 'unknown'
        }

        '^api ' {
            $path   = $Pos[1]
            $method = if ($Flags['--method']) { $Flags['--method'] } else { 'GET' }
            $query  = @{}
            if ($path -match '^([^?]+)\?(.*)$') {
                $path = $Matches[1]
                foreach ($kv in ($Matches[2] -split '&')) { $k, $v = $kv -split '=', 2; $query[$k] = [uri]::UnescapeDataString("$v") }
            }
            if ($path -eq 'user' -and $jq -eq $global:FakeGhJq.Login) { return $fake.Login }
            if ($path -eq 'user' -and $Flags['--include'] -and -not $jq) { return (@{ login = $fake.Login } | ConvertTo-Json -Compress) }
            if ($path -match '^users/([^/]+)$' -and $jq -eq $global:FakeGhJq.OwnerType) {
                $type = Get-FakeOwnerType -Owner $Matches[1]
                if (-not $type) { Stop-FakeGh 1 'gh: Bad Gateway (HTTP 502)' }
                return $type
            }
            if ($path -match '^repos/([^/]+/[^/]+)$' -and -not $jq) {
                $record = Get-FakeRepoRecord -Slug $Matches[1]
                if (-not $record) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                if ($method -eq 'GET') {
                    if ($record.Contains('OutdatedSettings')) { return $record.OutdatedSettings }
                    return ($record.RepoSettings | ConvertTo-Json -Depth 6 -Compress)
                }
                if ($method -eq 'PATCH' -and $Flags['--input']) {
                    $patch = Get-Content -LiteralPath $Flags['--input'] -Raw | ConvertFrom-Json -AsHashtable
                    if ($patch.Contains('security_and_analysis') -and ($record.RepoSettings.visibility -ne 'public' -or $fake.RefuseSecretScanning)) {
                        Stop-FakeGh 1 'gh: Advanced security has not been purchased (HTTP 422)'
                    }
                    # Kept as text, so this change and later ones cannot alter it.
                    if ($fake.OutdatedRepoReads -and -not $record.Contains('OutdatedSettings')) {
                        $record.OutdatedSettings = $record.RepoSettings | ConvertTo-Json -Depth 6 -Compress
                    }
                    foreach ($k in $patch.Keys) { $record.RepoSettings[$k] = $patch[$k] }
                    $fake.Changes.Add("repository settings: $(@($patch.Keys) -join ', ')")
                    $answer = $record.RepoSettings | ConvertTo-Json -Depth 6 | ConvertFrom-Json -AsHashtable
                    foreach ($k in $patch.Keys) {
                        if ($fake.SettingsAnswer.ContainsKey($k)) { $answer[$k] = $fake.SettingsAnswer[$k] }
                    }
                    return ($answer | ConvertTo-Json -Depth 6 -Compress)
                }
                throw 'unknown'
            }
            if ($path -match '^(orgs|users)/([^/]+)/projectsV2/(\d+)/items$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.BoardItems) {
                return Get-FakeBoardItemListing -Account $Matches[1] -Owner $Matches[2] -Number ([int]$Matches[3]) -Query $query -Paginate ([bool]$Flags['--paginate'])
            }
            if ($path -notmatch '^repos/([^/]+/[^/]+)/(.+)$') { throw 'unknown' }
            $slug = $Matches[1]
            $rest = $Matches[2]

            if ($rest -eq 'generate' -and $method -eq 'POST' -and $Flags['--input']) {
                $template = Get-FakeRepoRecord -Slug $slug
                if (-not $template) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                if (-not $template.RepoSettings['is_template']) { Stop-FakeGh 1 "gh: $slug is not a template repository (HTTP 422)" }
                $request = Get-Content -LiteralPath $Flags['--input'] -Raw | ConvertFrom-Json
                if ($request.include_all_branches) { throw 'unknown' }
                if ("$($request.owner)" -notin @($fake.CreatableOwners)) {
                    Stop-FakeGh 1 "gh: You do not have permission to create repositories in $($request.owner) (HTTP 403)"
                }
                $new = "$($request.owner)/$($request.name)"
                if (Get-FakeRepoRecord -Slug $new) { Stop-FakeGh 1 'gh: Name already exists on this account (HTTP 422)' }
                $record = New-FakeGeneratedRepository -Template $template -Slug $new -Request $request
                return ([ordered]@{ full_name = $new; clone_url = $record.Remote; default_branch = $record.DefaultBranch } | ConvertTo-Json -Compress)
            }
            if ($rest -match '^branches/([^/]+)$' -and $method -eq 'GET' -and -not $jq) {
                $record = Get-FakeRepoRecord -Slug $slug
                $name = $Matches[1]
                $has = $record -and $record.Remote -and @(& git --git-dir $record.Remote for-each-ref --format='%(objectname)' "refs/heads/$name" 2>$null).Count -gt 0
                $global:LASTEXITCODE = 0
                if (-not $has) { Stop-FakeGh 1 'gh: Branch not found (HTTP 404)' }
                return (@{ name = $name } | ConvertTo-Json -Compress)
            }
            if ($rest -match '^actions/(secrets|organization-secrets)$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.SecretNames) {
                $record = Get-FakeRepoRecord -Slug $slug
                if (-not $record) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                return @(if ($Matches[1] -eq 'secrets') { $record.Secrets } else { $fake.OrgSecrets })
            }

            # Only when every page is asked for; a user has no organization variables to list.
            if ($rest -match '^actions/(variables|organization-variables)$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Variables) {
                if (-not $Flags['--paginate']) { throw 'unknown' }
                $record = Get-FakeRepoRecord -Slug $slug
                if (-not $record) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                $own = $rest -eq 'actions/variables'
                if (-not $own -and (Get-FakeOwnerType -Owner ($slug -split '/')[0]) -eq 'User') { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                $listed = if ($own) { $record.Variables } else { $fake.OrgVariables }
                return @($listed.Keys | ForEach-Object { @{ name = $_; value = $listed[$_] } | ConvertTo-Json -Compress })
            }

            $templateRepo = @(@($fake.RepoSettings) + @($fake.Repos.Values | ForEach-Object { $_.RepoSettings }) | ForEach-Object { $_['template_repository'] } |
                Where-Object { $_ -and "$($_.full_name)" -eq $slug -and $_.clone_url }) | Select-Object -First 1

            # Only when every page is asked for.
            if ($templateRepo -and $rest -eq 'releases' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Releases) {
                if (-not $Flags['--paginate'] -or $query['per_page'] -ne '100') { throw 'unknown' }
                return @($fake.TemplateReleases | ForEach-Object { $_ | ConvertTo-Json -Compress })
            }

            if ($templateRepo -and $rest -eq 'actions/workflows/ci.yml/runs' -and $method -eq 'GET' -and -not $jq) {
                if ($query['event'] -ne 'push' -or $query['branch'] -ne "$($templateRepo.default_branch)") { throw 'unknown' }
                $runs = @($fake.TemplateRuns | Where-Object {
                    (-not $query['status'] -or $_.conclusion -eq $query['status']) -and (-not $query['head_sha'] -or $_.head_sha -eq $query['head_sha'])
                })
                return ([ordered]@{ total_count = $runs.Count; workflow_runs = @($runs | ForEach-Object {
                    [ordered]@{ head_sha = $_.head_sha; event = 'push'; status = 'completed'; conclusion = $_.conclusion; head_branch = "$($templateRepo.default_branch)" }
                }) } | ConvertTo-Json -Depth 5 -Compress)
            }

            if ($rest -match '^commits/([^/]+)$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Sha) {
                $branch = $Matches[1]
                if (-not $templateRepo -or "$($templateRepo.default_branch)" -ne $branch) { throw 'unknown' }
                if ($fake.FailTemplateHead) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                $sha = "$(& git --git-dir "$($templateRepo.clone_url)" rev-parse --verify --quiet "refs/heads/$branch" 2>$null)".Trim()
                $global:LASTEXITCODE = 0
                if (-not $sha) { Stop-FakeGh 1 'gh: No commit found for SHA (HTTP 422)' }
                return $sha
            }

            $record = Get-FakeRepoRecord -Slug $slug
            # A member of the owning organization is added at once (204); anyone else is invited (201).
            if ($rest -match '^collaborators/([^/]+)$' -and $method -eq 'PUT' -and $Flags['-f'] -match '^permission=(\w+)$') {
                $permission = $Matches[1]
                $login = ($rest -split '/')[1]
                if (-not $record) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                if ($fake.RefuseCollaborator) { Stop-FakeGh 1 'gh: Must have admin rights to Repository. (HTTP 403)' }
                if ($login -eq $fake.Login -and ($slug -split '/')[0] -in @($fake.CreatableOwners)) {
                    $record.Collaborators[$login] = $permission
                    $fake.Changes.Add("$login a direct $permission collaborator of $slug")
                    return ''
                }
                $fake.Changes.Add("$login invited to $slug")
                return ([ordered]@{ id = 1; invitee = @{ login = $login }; permissions = $permission
                    html_url = "https://github.com/$slug/invitations" } | ConvertTo-Json -Compress)
            }
            if ($record -and $rest -eq "branches/$($record.DefaultBranch)/protection" -and -not $jq) {
                if ($method -eq 'PUT' -and $Flags['--input']) {
                    if ($fake.RefuseProtection) { Stop-FakeGh 1 'gh: Resource not accessible by integration (HTTP 403)' }
                    $body = Get-Content -LiteralPath $Flags['--input'] -Raw | ConvertFrom-Json -AsHashtable
                    # GitHub keeps no source (app_id $null) for a bare `contexts` name when no check has reported yet.
                    $sent = $body.required_status_checks
                    if ($sent) {
                        $checks = if ($sent.Contains('checks')) {
                            @($sent.checks | ForEach-Object { [ordered]@{ context = $_.context; app_id = $_.app_id } })
                        } else {
                            @($sent.contexts | ForEach-Object { [ordered]@{ context = $_; app_id = $null } })
                        }
                        foreach ($check in $checks) { if ($check.context -in $fake.UnpinnedChecks) { $check.app_id = $null } }
                        $body.required_status_checks = [ordered]@{ strict = $sent.strict; checks = $checks }
                    }
                    $record.Protection = $body
                    $fake.Changes.Add("branch protection of $($record.DefaultBranch)")
                    return '{}'
                }
                if ($method -eq 'GET') {
                    if (-not $record.Protection) { Stop-FakeGh 1 'gh: Branch not protected (HTTP 404)' }
                    $put = $record.Protection
                    # GitHub answers a read in its own shape: enforce_admins as an object, the checks' names as contexts beside
                    # them.
                    $checks = @($put.required_status_checks.checks)
                    return ([ordered]@{
                        required_status_checks        = [ordered]@{
                            strict   = $put.required_status_checks.strict
                            checks   = $checks
                            contexts = @($checks | ForEach-Object { $_.context })
                        }
                        enforce_admins                = @{ enabled = [bool]$put.enforce_admins }
                        required_pull_request_reviews = $put.required_pull_request_reviews
                        allow_force_pushes            = @{ enabled = [bool]$put.allow_force_pushes }
                    } | ConvertTo-Json -Depth 6 -Compress)
                }
                throw 'unknown'
            }
            if ($rest -match '^issues/(\d+)$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Issue) {
                $issue = $fake.Issues[$Matches[1]]
                if (-not $issue) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                return ([ordered]@{
                    title = $issue.Title; body = $issue.Body; state = "$($issue.State)".ToLowerInvariant(); labels = @($issue.Labels)
                    login = $issue.Login; type = $issue.Type
                    association = Get-FakeAssociation -Record $record -Login $issue.Login -Association $issue.AuthorAssociation
                } | ConvertTo-Json -Depth 4 -Compress)
            }
            if ($rest -match '^issues/(\d+)$' -and $method -eq 'PATCH' -and $Flags['--input'] -and -not $jq) {
                $issue = Get-FakeIssueRecord -Number ([int]$Matches[1])
                $patch = Get-Content -LiteralPath $Flags['--input'] -Raw | ConvertFrom-Json -AsHashtable
                if (@($patch.Keys) -join ',' -ne 'body') { throw 'unknown' }
                $issue.Body = "$($patch.body)"
                $fake.BodyWrites.Add([pscustomobject]@{ Issue = $issue.Number; Body = $issue.Body })
                Update-FakeActivity $issue
                $fake.Changes.Add("#$($issue.Number): body edited")
                return ([ordered]@{ number = $issue.Number } | ConvertTo-Json -Compress)
            }
            # GitHub keeps a pull request's conversation as issue comments under its number.
            if ($rest -match '^issues/(\d+)/comments$' -and $method -eq 'POST' -and $Flags['--input'] -and -not $jq) {
                $n = [int]$Matches[1]
                $pr = Get-FakePullRequest -Number $n
                if (-not $pr) { Get-FakeIssueRecord -Number $n | Out-Null }
                $request = Get-Content -LiteralPath $Flags['--input'] -Raw | ConvertFrom-Json -AsHashtable
                if (@($request.Keys) -join ',' -ne 'body') { throw 'unknown' }
                $writer = Get-FakeWriter
                if ($pr) {
                    $fake.Comments.Add([pscustomobject]@{
                        Id = $fake.Comments.Count + 1; Issue = $n; Body = "$($request.body)"
                        AuthorAssociation = $writer.Association; Login = $writer.Login; Type = $writer.Type; CreatedAt = Get-FakeNow
                    })
                    $fake.Changes.Add("PR #$n comment")
                } else {
                    Add-FakeComment -Issue $n -Body "$($request.body)" -AuthorAssociation $writer.Association -Login $writer.Login -Type $writer.Type
                    $fake.Changes.Add("#${n}: comment")
                }
                return ([ordered]@{ id = $fake.Comments.Count } | ConvertTo-Json -Compress)
            }
            if ($rest -match '^issues/(\d+)$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Author) {
                $issue = $fake.Issues[$Matches[1]]
                if (-not $issue) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                $association = Get-FakeAssociation -Record $record -Login $issue.Login -Association $issue.AuthorAssociation
                return ([ordered]@{ association = $association; login = $issue.Login; type = $issue.Type } | ConvertTo-Json -Compress)
            }
            if ($rest -match '^issues/(\d+)$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Close) {
                $issue = $fake.Issues[$Matches[1]]
                if (-not $issue) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                return ([ordered]@{
                    state = "$($issue.State)".ToLowerInvariant(); state_reason = $issue.StateReason; closed_by = $issue.ClosedBy
                    pull_request = $false; labels = @($issue.Labels)
                } | ConvertTo-Json -Compress)
            }
            if ($rest -match '^issues/(\d+)/events$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Reopened) {
                return @((Get-FakeIssueRecord -Number ([int]$Matches[1])).Reopened)
            }
            if ($rest -eq 'pulls' -and $method -eq 'GET' -and $query['state'] -eq 'closed' -and $jq -eq $global:FakeGhJq.MergedHeads) {
                if ($fake.RefuseMergedList) { Stop-FakeGh 1 'gh: Server Error (HTTP 502)' }
                return @($fake.PullRequests | Where-Object State -eq 'MERGED' | ForEach-Object { $_.Head })
            }
            if ($rest -eq 'labels' -and $method -eq 'GET' -and $Flags['--paginate'] -and $jq -eq $global:FakeGhJq.RepoLabelNames) {
                if (-not $record) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                return @($record.RepoLabels.Keys)
            }
            if ($rest -match '^labels/([^/]+)$' -and $method -eq 'DELETE' -and -not $jq) {
                $name = [uri]::UnescapeDataString($Matches[1])
                if (-not $record -or -not $record.RepoLabels.Contains($name)) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                $record.RepoLabels.Remove($name)
                $fake.Changes.Add("label $name deleted")
                return ''
            }
            if ($rest -eq 'pulls' -and $method -eq 'GET' -and $query['state'] -eq 'all' -and $Flags['--paginate'] -and $jq -eq $global:FakeGhJq.DependabotLabels) {
                if (-not $record) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                $prs = if ($record -eq $fake) { @($fake.PullRequests) } else { @() }
                return @($prs | Where-Object { $_.Author -eq 'dependabot[bot]' } | ForEach-Object { @($_.Labels) })
            }
            if ($rest -match '^issues/(\d+)$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.ChildState) {
                $issue = $fake.Issues[$Matches[1]]
                if (-not $issue) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                return ([ordered]@{ state = "$($issue.State)".ToLowerInvariant(); state_reason = $issue.StateReason; title = $issue.Title } | ConvertTo-Json -Compress)
            }
            if ($rest -eq 'issues' -and $method -eq 'POST' -and $jq -eq $global:FakeGhJq.Number) {
                $title = @($Flags['-f']) | Where-Object { "$_" -like 'title=*' } | Select-Object -First 1
                $body  = @($Flags['-F']) | Where-Object { "$_" -like 'body=@*' } | Select-Object -First 1
                if (-not $title -or -not $body) { throw 'unknown' }
                if ($fake.RefuseIssueCreate) { Stop-FakeGh 1 'gh: Validation Failed (HTTP 422)' }
                $n = Get-FakeNextNumber
                $writer = Get-FakeWriter
                Add-FakeIssue -Number $n -Title ("$title".Substring(6)) -Body (Read-FakeBodyFile -Path ("$body".Substring(6))) `
                    -AuthorAssociation $writer.Association -Login $writer.Login -Type $writer.Type
                $fake.Changes.Add("#${n}: opened")
                return "$n"
            }
            if ($rest -match '^issues/(\d+)/labels$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Labels) {
                return @((Get-FakeIssueRecord -Number ([int]$Matches[1])).Labels)
            }
            if ($rest -match '^issues/(\d+)/labels$' -and $method -eq 'POST' -and $Flags['-f'] -match '^labels\[\]=(.+)$') {
                $label = $Matches[1]
                Add-FakeLabel -Number ([int]($rest -replace '^issues/(\d+)/labels$', '$1')) -Label $label
                return '[]'
            }
            if ($rest -match '^issues/(\d+)/labels/(.+)$' -and $method -eq 'DELETE') {
                $n = [int]$Matches[1]; $label = [uri]::UnescapeDataString($Matches[2])
                if (-not (Remove-FakeLabel -Number $n -Label $label)) { Stop-FakeGh 1 'gh: Label does not exist (HTTP 404)' }
                return '[]'
            }
            if ($rest -match '^issues/(\d+)/comments$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Owner) {
                $since = if ($query['since']) { [datetimeoffset]::Parse($query['since']).UtcDateTime } else { [datetime]::MinValue }
                return @(Get-FakeComments -Issue ([int]$Matches[1]) | Where-Object {
                    [datetimeoffset]::Parse($_.CreatedAt).UtcDateTime -ge $since
                } | ForEach-Object {
                    $association = Get-FakeAssociation -Record $record -Login $_.Login -Association $_.AuthorAssociation
                    [ordered]@{ login = $_.Login; type = $_.Type; association = $association; created_at = $_.CreatedAt; body = $_.Body } | ConvertTo-Json -Compress
                })
            }
            if ($rest -match '^issues/(\d+)/comments$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Bodies) {
                return @(Get-FakeComments -Issue ([int]$Matches[1]) | ForEach-Object { $_.Body })
            }
            if ($rest -eq 'issues' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Survey) {
                if ($fake.RefuseSurvey) { Stop-FakeGh 1 'gh: Server Error (HTTP 502)' }
                return @($fake.Issues.Values | Where-Object State -eq 'OPEN' | ForEach-Object {
                    [ordered]@{ n = $_.Number; u = $_.UpdatedAt; l = @($_.Labels); b = @(Get-FakeOpenBlockers -Issue $_).Count } | ConvertTo-Json -Compress
                })
            }
            if ($rest -eq 'issues' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Queue) {
                return @($fake.Issues.Values | Where-Object {
                    $_.State -eq 'OPEN' -and (-not $query['labels'] -or $_.Labels.Contains($query['labels']))
                } | ForEach-Object { [ordered]@{ n = $_.Number; b = @(Get-FakeOpenBlockers -Issue $_).Count } | ConvertTo-Json -Compress })
            }
            if ($rest -match '^issues/(\d+)$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.DependencySummary) {
                $issue = $fake.Issues[$Matches[1]]
                if (-not $issue) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                return ([ordered]@{ blocked_by = @(Get-FakeOpenBlockers -Issue $issue).Count; total_blocked_by = @($issue.BlockedBy).Count; blocking = 0; total_blocking = 0 } | ConvertTo-Json -Compress)
            }
            if ($rest -match '^issues/(\d+)/dependencies/blocked_by$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.OpenBlockers) {
                $issue = $fake.Issues[$Matches[1]]
                if (-not $issue) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                return @(Get-FakeOpenBlockers -Issue $issue | ForEach-Object { [ordered]@{ number = $_.Number; title = $_.Title } | ConvertTo-Json -Compress })
            }
            if ($rest -match '^issues/(\d+)/dependencies/blocking$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Blocking) {
                $n = [int]$Matches[1]
                if (-not $fake.Issues["$n"]) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                return @($fake.Issues.Values | Where-Object { @($_.BlockedBy) -contains $n } | Sort-Object Number | ForEach-Object {
                    [ordered]@{ n = $_.Number; s = $_.State.ToLower(); l = @($_.Labels); b = @(Get-FakeOpenBlockers -Issue $_).Count } | ConvertTo-Json -Compress
                })
            }
            if ($rest -eq 'actions/workflows/orchestrator.yml/runs' -and $fake.RefuseRuns) { Stop-FakeGh 1 'gh: Server Error (HTTP 502)' }
            if ($rest -eq 'actions/workflows/orchestrator.yml/runs' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.LiveRuns) {
                return "$(@($fake.Runs | Where-Object Status -ne 'completed').Count)"
            }
            if ($rest -eq 'issues' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Issues) {
                $state = if ($query['state']) { $query['state'].ToUpper() } else { 'OPEN' }
                return @($fake.Issues.Values | Where-Object {
                    $_.State -eq $state -and (-not $query['labels'] -or $_.Labels.Contains($query['labels']))
                } | ForEach-Object { "$($_.Number)" })
            }
            # A run's id is remembered, so the jobs read below finds the commit again.
            if ($rest -eq 'actions/runs' -and $method -eq 'GET' -and $query['head_sha'] -and $jq -eq $global:FakeGhJq.WorkflowRuns) {
                $sha = $query['head_sha']
                $workflows = @(Get-FakeCommitJobs -Sha $sha | ForEach-Object { [int]$_.workflow } | Sort-Object -Unique)
                return @(foreach ($w in $workflows) {
                    $known = @($fake.WorkflowRuns.Keys | Where-Object {
                        $fake.WorkflowRuns[$_].Sha -eq $sha -and $fake.WorkflowRuns[$_].Workflow -eq $w })
                    if ($known) { $known[0]; continue }
                    $runId = "$(5001 + $fake.WorkflowRuns.Count)"
                    $fake.WorkflowRuns[$runId] = @{ Sha = $sha; Workflow = $w }
                    $runId
                })
            }
            # 404 for a run the runs listing never served.
            if ($rest -match '^actions/runs/(\d+)/jobs$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.RunJobs) {
                $runId = [long]$Matches[1]
                $run = $fake.WorkflowRuns["$runId"]
                if (-not $run) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                return @(Get-FakeCommitJobs -Sha $run.Sha | Where-Object { [int]$_.workflow -eq $run.Workflow } |
                    ForEach-Object { $_ | Select-Object id, name, status, conclusion, head_sha, @{ n = 'run_id'; e = { $runId } } | ConvertTo-Json -Compress })
            }
            # A re-run job gets a new, larger id.
            if ($rest -match '^actions/runs/(\d+)/rerun-failed-jobs$' -and $method -eq 'POST') {
                $run = $fake.WorkflowRuns[$Matches[1]]
                if (-not $run) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                $fake.Rerun.Requests.Add($Matches[1])
                if ($fake.Rerun.Fail) { Stop-FakeGh 1 'gh: Resource not accessible by integration (HTTP 403)' }
                $failed = @(Get-FakeCommitJobs -Sha $run.Sha | Where-Object {
                    [int]$_.workflow -eq $run.Workflow -and "$($_.conclusion)" -in @('failure', 'cancelled', 'timed_out') })
                foreach ($job in $failed) {
                    $conclusion = if ($fake.Rerun.Conclusions.ContainsKey($job.name)) { $fake.Rerun.Conclusions[$job.name] } else { 'success' }
                    $new = New-FakeCheckRun -Id (9000 + $fake.Rerun.Jobs.Count) -Name $job.name -Conclusion $conclusion -Sha $run.Sha -Workflow $run.Workflow
                    $fake.Rerun.Jobs.Add($new)
                }
                return ''
            }
            if ($rest -match '^actions/jobs/(\d+)/logs$' -and $method -eq 'GET' -and -not $jq) {
                if (-not $fake.JobLogs.ContainsKey($Matches[1])) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                return $fake.JobLogs[$Matches[1]]
            }
            # REST says closed for a merged pull request too.
            if ($rest -match '^pulls/(\d+)$' -and $method -eq 'GET' -and $jq -in $global:FakeGhJq.PRHead, $global:FakeGhJq.HeadSha) {
                $pr = Get-FakePullRequest -Number ([int]$Matches[1])
                if (-not $pr) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                # An open PR's head follows its branch on the remote; a fake with no remote keeps its own.
                if ($fake.Remote -and $pr.State -eq 'OPEN') {
                    $sha = @(Invoke-FakeRemoteGit -GitArgs @('for-each-ref', '--format=%(objectname)', "refs/heads/$($pr.Head)"))[0]
                    if ($sha) { $pr.HeadSha = $sha }
                }
                if ($jq -eq $global:FakeGhJq.HeadSha) { return $pr.HeadSha }
                $headRepo = if ($pr.PSObject.Properties['HeadRepo'] -and $pr.HeadRepo) { $pr.HeadRepo } else { $fake.Repo }
                return ([ordered]@{ state = $(if ($pr.State -eq 'OPEN') { 'open' } else { 'closed' }); ref = $pr.Head; repo = $headRepo } | ConvertTo-Json -Compress)
            }
            if ($rest -match '^pulls/(\d+)/reviews$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Reviews) {
                $n = [int]$Matches[1]
                return @($fake.PrReviews | Where-Object PR -eq $n | ForEach-Object {
                    $association = Get-FakeAssociation -Record $record -Login $_.Login -Association $_.AuthorAssociation
                    [ordered]@{ id = $_.Id; state = $_.State; login = $_.Login; type = $_.Type; association = $association; created_at = $_.CreatedAt; body = $_.Body } | ConvertTo-Json -Compress
                })
            }
            if ($rest -match '^pulls/(\d+)/comments$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.ReviewComments) {
                $n = [int]$Matches[1]
                return @($fake.PrReviewComments | Where-Object PR -eq $n | ForEach-Object {
                    $association = Get-FakeAssociation -Record $record -Login $_.Login -Association $_.AuthorAssociation
                    [ordered]@{ review_id = $_.ReviewId; login = $_.Login; type = $_.Type; association = $association; created_at = $_.CreatedAt
                        body = $_.Body; path = $_.Path; line = $_.Line; original_line = $_.OriginalLine } | ConvertTo-Json -Compress
                })
            }
            if ($rest -match '^pulls/(\d+)/files$' -and $Flags['--paginate'] -and $jq -eq $global:FakeGhJq.ChangedFiles) {
                $pr = Get-FakePullRequest -Number ([int]$Matches[1])
                if (-not $pr) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                if ($pr.State -eq 'OPEN') {
                    $sha = @(Invoke-FakeRemoteGit -GitArgs @('for-each-ref', '--format=%(objectname)', "refs/heads/$($pr.Head)"))[0]
                    if ($sha) { $pr.HeadSha = $sha }
                }
                return @(Get-FakePrDiff -PR $pr -Shape status | ForEach-Object {
                    $status, $names = $_ -split "`t"
                    [ordered]@{ filename = @($names)[-1]; previous_filename = $(if ($status -like 'R*') { @($names)[0] }) } | ConvertTo-Json -Compress
                })
            }
            if ($rest -match '^contents/(.+)$' -and $method -eq 'GET' -and $Flags['--include'] -and $query['ref'] -and
                $Flags['-H'] -eq 'Accept: application/vnd.github.raw+json' -and -not $jq) {
                $file = $Matches[1]
                if (-not (Invoke-FakeRemoteGit -GitArgs @('ls-tree', '--name-only', $query['ref'], '--', $file))) {
                    Stop-FakeGh 1 "HTTP/2.0 404 Not Found`nContent-Type: application/json; charset=utf-8`n`n{`"message`":`"Not Found`"}`ngh: Not Found (HTTP 404)"
                }
                return Invoke-FakeRemoteGit -GitArgs @('show', "$($query['ref']):$file")
            }
            if ($rest -match '^pulls/(\d+)/files$' -and $jq -eq $global:FakeGhJq.Files) {
                $pr = Get-FakePullRequest -Number ([int]$Matches[1])
                if (-not $pr) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                return @(Get-FakePrDiff -PR $pr -Shape numstat | ForEach-Object {
                    $add, $del, $file = $_ -split "`t", 3
                    "$file`t+$add -$del"
                })
            }
            throw 'unknown'
        }

        '^issue list$' {
            $fields = "$($Flags['--json'])" -split ','
            if ($jq -or $Flags['--label'] -or $Flags['--search']) { throw 'unknown' }
            $state = if ($Flags['--state']) { $Flags['--state'].ToUpper() } else { 'OPEN' }
            $issues = @($fake.Issues.Values | Where-Object { $state -eq 'ALL' -or $_.State -eq $state } | ForEach-Object {
                $issue = $_
                $o = [ordered]@{}
                foreach ($f in $fields) {
                    $o[$f] = switch ($f) {
                        'number' { $issue.Number }
                        'title'  { $issue.Title }
                        'body'   { $issue.Body }
                        'url'    { "https://github.com/$($fake.Repo)/issues/$($issue.Number)" }
                        'labels' { @($issue.Labels | ForEach-Object { [pscustomobject]@{ name = $_ } }) }
                        default  { throw "issue field '$f'" }
                    }
                }
                [pscustomobject]$o
            })
            return (ConvertTo-Json -InputObject @($issues) -Depth 5 -Compress)
        }
        '^issue close$' {
            $issue = Get-FakeIssueRecord -Number ([int]$Pos[2])
            $issue.State = 'CLOSED'
            $issue.StateReason = 'completed'
            $issue.ClosedBy = (Get-FakeWriter).Login
            Update-FakeActivity $issue
            $fake.Changes.Add("#$($issue.Number): closed")
            return ''
        }
        '^issue develop$' {
            # Linked branches are not modelled: the orchestrator falls back to git.
            Stop-FakeGh 1 'gh issue develop: linked branches are not modelled by the fake GitHub'
        }

        '^pr list$' {
            $state  = if ($Flags['--state']) { $Flags['--state'].ToUpper() } else { 'OPEN' }
            $fields = "$($Flags['--json'])" -split ','
            $limit  = if ($Flags['--limit']) { [int]$Flags['--limit'] } else { 30 }
            $prs = @($fake.PullRequests | Where-Object {
                ($state -eq 'ALL' -or $_.State -eq $state) -and (-not $Flags['--head'] -or $_.Head -eq $Flags['--head'])
            } | Select-Object -First $limit | ForEach-Object { ConvertTo-FakePrJson -PR $_ -Fields $fields })
            return (ConvertTo-Json -InputObject @($prs) -Depth 5 -Compress)
        }
        '^pr create$' {
            $head = $Flags['--head']
            if (-not $head -or -not $Flags['--title'] -or -not $Flags['--body-file']) { throw 'unknown' }
            $sha = @(Invoke-FakeRemoteGit -GitArgs @('for-each-ref', '--format=%(objectname)', "refs/heads/$head"))[0]
            if (-not $sha) { Stop-FakeGh 1 "pull request create failed: GraphQL: Head sha can't be blank (createPullRequest)" }
            if (@($fake.PullRequests | Where-Object { $_.Head -eq $head -and $_.State -eq 'OPEN' }).Count -gt 0) {
                Stop-FakeGh 1 "a pull request for branch `"$head`" already exists"
            }
            $pr = [pscustomobject]@{
                Number  = Get-FakeNextNumber
                Title   = $Flags['--title']
                Body    = Read-FakeBodyFile -Path $Flags['--body-file']
                Head    = $head
                HeadSha = $sha
                Base    = $fake.DefaultBranch
                State   = 'OPEN'
                IsDraft = [bool]$Flags['--draft']
                Reviews = [System.Collections.Generic.List[string]]::new()
                Author  = (Get-FakeWriter).Login
                MergedBy = ''
            }
            $fake.PullRequests.Add($pr)
            $fake.Changes.Add("PR #$($pr.Number) opened$(if ($pr.IsDraft) { ' as draft' }) from $head")
            return "Creating pull request for $head into $($pr.Base)`n`n$(Get-FakePrUrl -Number $pr.Number)"
        }
        '^pr (edit|view|ready|review|merge|diff)$' {
            $ref = $Pos[2]
            $pr  = if ($ref -match '/pull/(\d+)$') { Get-FakePullRequest -Number ([int]$Matches[1]) } else { Get-FakePullRequest -Number ([int]$ref) }
            if (-not $pr) { Stop-FakeGh 1 "no pull requests found for $ref" }
            $sha = @(Invoke-FakeRemoteGit -GitArgs @('for-each-ref', '--format=%(objectname)', "refs/heads/$($pr.Head)"))[0]
            if ($sha -and $pr.State -eq 'OPEN') { $pr.HeadSha = $sha }
            switch ($Pos[1]) {
                'edit' {
                    if (-not $Flags['--body-file']) { throw 'unknown' }
                    $pr.Body = Read-FakeBodyFile -Path $Flags['--body-file']
                    if ($Flags['--title']) { $pr.Title = $Flags['--title'] }
                    $fake.Changes.Add("PR #$($pr.Number) description rewritten")
                    return Get-FakePrUrl -Number $pr.Number
                }
                'view' {
                    if ($fake.PrViewWarning) { Write-Error $fake.PrViewWarning -ErrorAction Continue }
                    $json = ConvertTo-FakePrJson -PR $pr -Fields ("$($Flags['--json'])" -split ',')
                    if ($jq) { return Select-FakeJqField -Object $json -Jq $jq }
                    return ($json | ConvertTo-Json -Depth 5 -Compress)
                }
                'ready' {
                    if ($fake.RefusePrReady) { Stop-FakeGh 1 'gh: Server Error (HTTP 502)' }
                    $pr.IsDraft = [bool]$Flags['--undo']
                    $fake.Changes.Add("PR #$($pr.Number) $(if ($pr.IsDraft) { 'back to draft' } else { 'marked ready' })")
                    return ''
                }
                'review' {
                    if (-not $Flags['--comment'] -or -not $Flags['--body']) { throw 'unknown' }
                    $pr.Reviews.Add($Flags['--body'])
                    $writer = Get-FakeWriter
                    $fake.PrReviews.Add([pscustomobject]@{
                        Id = [long](9001 + $fake.PrReviews.Count); PR = $pr.Number; State = 'COMMENTED'; Body = $Flags['--body']
                        Login = $writer.Login; Type = $writer.Type; AuthorAssociation = $writer.Association; CreatedAt = Get-FakeNow
                    })
                    $fake.Changes.Add("PR #$($pr.Number) review comment")
                    return ''
                }
                'merge' {
                    if (-not $Flags['--squash']) { throw 'unknown' }
                    if ($pr.IsDraft) { Stop-FakeGh 1 "Pull request #$($pr.Number) is still a draft" }
                    Merge-FakePullRequest -PR $pr -DeleteBranch:([bool]$Flags['--delete-branch'])
                    $pr.MergedBy = (Get-FakeWriter).Login
                    $fake.Changes.Add("PR #$($pr.Number) squash-merged")
                    return ''
                }
                'diff' {
                    if ($Flags['--name-only']) { return Get-FakePrDiff -PR $pr -Shape names }
                    return Get-FakePrDiff -PR $pr -Shape patch
                }
            }
        }

        '^project list$' {
            $p = $fake.Project
            $boards = @(
                for ($i = 1; $i -le $fake.BoardsAhead; $i++) { @{ number = 100 + $i; id = "PROJECT_OTHER_$i"; title = "Other board $i" } }
                if ($p) { @{ number = $p.Number; id = $p.Id; title = $p.Title } }
            )
            $limit  = if ($Flags['--limit']) { [int]$Flags['--limit'] } else { 30 }
            $listed = @($boards | Select-Object -First $limit)
            if ($jq) {
                if ($jq -notmatch '^\.projects\[\] \| select\(\.number == (\d+)\) \| \.id$') { throw 'unknown' }
                $number = [int]$Matches[1]
                return "$(@($listed | Where-Object { $_.number -eq $number })[0].id)"
            }
            return (@{ projects = $listed; totalCount = $boards.Count } | ConvertTo-Json -Depth 4 -Compress)
        }
        '^project create$' {
            if ($Flags['--format'] -ne 'json' -or -not $Flags['--owner'] -or -not $Flags['--title']) { throw 'unknown' }
            $number = if ($fake.Project) { $fake.Project.Number + 1 } else { 1 }
            $fake.Project = [pscustomobject]@{
                Number = $number; Owner = $Flags['--owner']; Id = "PROJECT_NEW_$number"; Title = $Flags['--title']
                Fields = [System.Collections.Generic.List[object]]::new([object[]]@(
                    [pscustomobject]@{ id = 'FIELD_status'; name = 'Status'; type = 'ProjectV2SingleSelectField'
                        options = @('Todo', 'In Progress', 'Done' | ForEach-Object {
                            [pscustomobject]@{ id = "OPT_status_$($_ -replace ' ', '')"; name = $_; color = 'GREEN'; description = "GitHub's $_" } }) }
                ))
            }
            $fake.Changes.Add("board $($Flags['--title']) created")
            return (@{ number = $number; id = $fake.Project.Id; title = $Flags['--title']; owner = @{ login = $Flags['--owner']; type = $(if ($Flags['--owner'] -eq $fake.Login) { 'User' } else { 'Organization' }) } } | ConvertTo-Json -Depth 4 -Compress)
        }
        '^project view$' {
            if ($jq -ne '.title') { throw 'unknown' }
            return $fake.Project.Title
        }
        '^project field-list$' {
            if ($fake.FieldListError) { Stop-FakeGh -Exit 1 -Message $fake.FieldListError }
            if (-not $fake.Project -or "$($fake.Project.Number)" -ne "$($Pos[2])") {
                Stop-FakeGh -Exit 1 -Message "Could not resolve to a ProjectV2 with the number $($Pos[2])."
            }
            # gh lists an option's id and name only; its colour and description come from GraphQL.
            $fields = @($fake.Project.Fields | ForEach-Object {
                    if ($_.PSObject.Properties['options']) { $_ | Select-Object id, name, type, @{ n = 'options'; e = { @($_.options | Select-Object id, name) } } } else { $_ }
                })
            return (@{ fields = $fields; totalCount = $fields.Count } | ConvertTo-Json -Depth 6 -Compress)
        }
        '^project field-create$' {
            $name = $Flags['--name']
            $type = switch ($Flags['--data-type']) { 'NUMBER' { 'ProjectV2Field' } 'SINGLE_SELECT' { 'ProjectV2SingleSelectField' } default { throw 'unknown' } }
            $field = [pscustomobject]@{ id = "FIELD_$($name.ToLower())"; name = $name; type = $type }
            if ($Flags['--single-select-options']) {
                $field | Add-Member -NotePropertyName options -NotePropertyValue @("$($Flags['--single-select-options'])" -split ',' |
                    ForEach-Object { [pscustomobject]@{ id = "OPT_$($name.ToLower())_$_"; name = $_ } })
            }
            $fake.Project.Fields.Add($field)
            $fake.Changes.Add("board field $name created")
            return ''
        }

        '^repo view$' {
            if ($jq -notin $global:FakeGhJq.RepoName, $global:FakeGhJq.RepoBranch) { throw 'unknown' }
            $record = Get-FakeLocalRepo
            return $(if ($jq -eq $global:FakeGhJq.RepoName) { $record.Repo } else { $record.DefaultBranch })
        }
        '^variable set$' {
            if ($null -eq $Flags['--body']) { throw 'unknown' }
            $record = if ($Flags['--repo']) { Get-FakeRepoRecord -Slug $Flags['--repo'] } else { Get-FakeLocalRepo }
            if (-not $record) { Stop-FakeGh 1 'HTTP 404: Not Found' }
            $record.Variables[$Pos[2]] = "$($Flags['--body'])"
            return ''
        }
        '^variable delete$' {
            $record = if ($Flags['--repo']) { Get-FakeRepoRecord -Slug $Flags['--repo'] } else { Get-FakeLocalRepo }
            if (-not $record -or -not $record.Variables.Contains($Pos[2])) { Stop-FakeGh 1 'HTTP 404: Not Found' }
            $record.Variables.Remove($Pos[2])
            return ''
        }
        '^label create$' {
            if (-not $Flags['--force']) { throw 'unknown' }
            $record = if ($Flags['--repo']) { Get-FakeRepoRecord -Slug $Flags['--repo'] } else { Get-FakeLocalRepo }
            if (-not $record) { Stop-FakeGh 1 'HTTP 404: Not Found' }
            $record.RepoLabels[$Pos[2]] = @{ Color = $Flags['--color']; Description = $Flags['--description'] }
            return ''
        }

        '^workflow run$' {
            $fake.Dispatches.Add([pscustomobject]@{ Workflow = $Pos[2]; Fields = @($Flags['--field']) })
            $fields = @{}
            foreach ($f in @($Flags['--field'])) { $k, $v = "$f" -split '=', 2; $fields[$k] = $v }
            $group = if ($fields['stage'] -in 'implement', 'ship') { 'implement-ship' } else { "$($fields['stage'])-$($fields['issue_number'])" }
            $null = Add-FakeRun -Name "$($fields['stage']) #$($fields['issue_number'])" -Group $group
            $fake.Changes.Add("workflow $($Pos[2]) dispatched: $(@($Flags['--field']) -join ' ')")
            return ''
        }
    }
    throw 'unknown'
}
