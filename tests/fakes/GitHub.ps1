#Requires -Version 7.0
<#
    GitHub.ps1 — the one fake GitHub for the orchestrator's journeys.

    Holds issues, labels, comments, pull requests, check runs and the project board
    in memory, answers the `gh` calls the orchestrator makes, and records what they
    changed. A test sets a starting state (New-FakeGitHub, Add-FakeIssue,
    Add-FakeComment, Set-FakeChecks / Set-FakeCheckRuns for CI and its job logs), acts
    as the owner on a pull request (Complete-FakePullRequest: merge or close it) or an
    issue (Close-FakeIssue: close it as completed or not planned), lets
    time pass on an issue (Set-FakeIssueIdle, or Add-FakeIssue -IdleMinutes) and on its
    comments (Set-FakeCommentsIdle), runs a
    journey, and reads the end state (Get-FakeIssue, Get-FakeComments,
    Get-FakePullRequest, Get-FakePrTimeline, Get-FakeStateLabel, Get-FakeDispatches). A
    person closes an issue by hand with Close-FakeIssue (GitHub's state_reason and the
    closer, closed_by) and reopens it with Open-FakeIssue (a `reopened` event);
    Add-FakeMergedPullRequest states a pull request that merged before the journey began,
    and Add-FakePullRequest one in any state, from any head (a fork's: -HeadRepo).

    The owner's feedback on a pull request (#537): Add-FakePrComment (a conversation
    comment — read, like an issue's, from issues/<pr>/comments) and Add-FakeReview (a
    review with its state, APPROVED, CHANGES_REQUESTED or COMMENTED, and its inline
    comments, each with path, line and original_line), each with its author's login,
    type and association. The reads serve them over REST: pulls/<n> (state, head ref,
    head repository and head commit, which follows the branch on the remote), pulls/<n>/reviews and pulls/<n>/comments. The orchestrator's own
    review (`gh pr review --comment`) is a COMMENTED review by its writer, and its line
    on the PR (POST issues/<pr>/comments) a conversation comment, read back with
    Get-FakeComments or Get-FakeCommentHeadings and the PR's number.

    Each issue has a last-activity time (updated_at) that every change to it moves to
    now: a label, a comment, a body edit. The repository-wide open-issues listing the
    hourly check reads serves it.

    It holds the orchestrator's workflow runs (Runs: { Id; Name; Group; Status; Conclusion }),
    named as orchestrator.yml names them. A dispatch (`gh workflow run`) adds `<stage> #<n>`,
    and an agent:backlog label event adds `implement #<n> <title>`; implement and ship
    runs share the implement-ship group. GitHub keeps one pending run per group: while a
    run of the group is in progress, a newly queued run cancels the one already waiting
    (completed, cancelled). A journey queues, starts and ends runs by hand (Add-FakeRun, Start-FakeRun,
    Complete-FakeRun) and reads them (Get-FakeRuns); the liveness check reads every run
    not completed, and the cancelled-run signal the completed ones.

    It also holds one project board (its fields, options and items: Get-FakeBoardItem;
    Get-FakeBoardSettings gives the KANBAN_* settings a journey states for it), or none
    (Project = $null) until setup creates one (`gh project create`); its Status options
    carry a colour and description that only the GraphQL read of the field returns,
    and the GraphQL update of the field replaces them (setup adding a lane). The
    BoardsAhead counts other boards of the owner that `gh project list` gives before it; the
    listing is cut to --limit, or to gh's default of 30. The
    repository's settings, branch protection, Actions variables and labels — what the
    Commands a person runs (setup, protect) read and write. Its labels are listed by name
    and deleted by name over REST (setup's clean-up), and a pull request's author and
    labels answer the listing of Dependabot's pull requests.

    Install-FakeGitHub puts a global `gh` function in front of the CLI (Uninstall-FakeGitHub
    takes it away), so the orchestrator's own code and a Command run in-process with `&` both
    reach it unchanged, and the real CLI is never reached. With -NoPester it works in a
    process with no Pester run too, where a journey runs an older version's Command on that
    version's own module: New-FakeGitHub then reads that module's settings, and this file
    keeps answering the calls the newest version's Commands make. A `gh`
    argument shape this file does not know throws `Unknown gh call: gh <args>` and is
    kept, so Assert-FakeGitHubClean fails the test and names it even when the
    orchestrator caught the throw.

    Every label change on an issue becomes a transition { Issue, From, To } — From and
    To are state labels or $null — appended to $global:OrchestratorJourneyTransitions,
    which lasts for the whole Pester run and is read by StateMachine.Tests.ps1. Set-AgentState
    removes the old label (DELETE) before it adds the new one (POST); the fake pairs a
    removal with the add that follows it, and a removal nothing follows becomes
    { From = <label>; To = $null }.

    The pull requests' diffs are read from the bare remote of the fake repo
    (tests/fakes/Repo.ps1), the way GitHub reads them from the repository it hosts.

    The journey's repository is one record; Repos holds the others, by slug, each with
    the same fields (RepoSettings, Protection, Variables, RepoLabels, Secrets, Remote,
    DefaultBranch): Add-FakeRepository states one, and `POST repos/<template>/generate`
    creates one from a template repository, with a bare remote of its own holding the
    template's files as one commit (start.ps1), under the login or any owner of
    CreatableOwners (default: the login) and refused, creating nothing, under another; a
    board `project create --owner <org>` makes is that owner's (an organization unless it
    is the login). The repository, branch, protection and
    secret-listing reads answer per slug (404 for an unknown one). `gh variable set`,
    `gh variable delete` (HTTP 404 for a variable that is not there) and `gh label create`
    take their --repo; without it they act, as `gh repo view` does, on the
    repository of the current location's origin, and fail as gh does where there is none.
    An owner is a user account when it is the login, an organization otherwise, unless
    OwnerTypes names it (the `users/<owner>` read start.ps1 and setup.ps1 make); an entry
    of '' makes that read fail (HTTP 502).

    Each repository holds its direct collaborators (Collaborators: login → permission).
    `PUT repos/<slug>/collaborators/<login> -f permission=<p>` answers as GitHub does: for
    the login under an owner of CreatableOwners (a member of that organization) it records
    the collaborator and answers with an empty body (GitHub's 204); for any other login it
    records nothing and answers with an invitation (GitHub's 201); RefuseCollaborator
    makes it fail with HTTP 403. The association GitHub reports follows: an issue or
    comment by a direct collaborator of the repository the read names reads COLLABORATOR,
    where it would otherwise read as an outsider (CONTRIBUTOR, NONE, …) — a private
    organization member is such an outsider until made one.

    A settings change (PATCH repos/<slug>) is answered with the repository as changed. Two
    switches, off by default, make GitHub disagree with that: with OutdatedRepoReads every
    read after an accepted change serves the settings from before the first one, and
    SettingsAnswer (setting → value) makes the answer to a change that sends that setting
    show this value, while the repository keeps the one sent.

    The orchestrator reads and writes issues and comments over REST only (#645): an issue
    (GET issues/<n>: title, body, state as REST words it, label names), its body (PATCH
    issues/<n> with a JSON --input) and a comment on an issue or a pull request's
    conversation (POST issues/<n>/comments with a JSON --input). The `gh issue
    view/edit/comment` and `gh pr comment` calls are
    not answered: one is a call the fake does not know. BodyWrites keeps every body PATCH
    in order, { Issue; Body }. RefuseGraphql fails every call that goes through GitHub's
    GraphQL API — `gh issue …`, `gh pr …`, `gh project …`, `gh repo view` and `gh api
    graphql`, board calls included — with the rate-limit answer, while REST still answers:
    the App's GraphQL limit used up (#645). RefuseTokens names the tokens GitHub no longer
    accepts (#665): every call made with one as GH_TOKEN fails with `gh: Bad credentials
    (HTTP 401)`, and a `gh api --include` call answers with its status line first, as
    gh prints it (`HTTP/2.0 401 Unauthorized`; `HTTP/2.0 200 OK` for an accepted one).
    SignIns records every call beside Calls: { Call; Token (GH_TOKEN as it was); Board
    (whether it reads or writes the project board) }. Set-FakeUserBoard makes the board a
    user's: from then on a board call made with any token but BoardToken is refused, as
    GitHub refuses an App there; one with no GH_TOKEN is a person's own login and is answered.
    `gh api --include user` answers with the scopes BoardTokenScopes in its header (#721).
    While those lack read:org, a board call made with BoardToken is refused what GitHub
    refuses it (#735): `gh project … --owner <login>` ends with gh's "unknown owner type", and
    a GraphQL query that selects an organization's login with a missing-scope answer. A
    person's own login and the App's sign-in are not refused so.
    An issue may stand on a second board (Add-FakeBoardItem -Board). The run writes the board
    by ids over GraphQL: CardAdds records every request to add a card, CardEdits every request
    to set a card's field, answered or refused.
    Set-FakeSignInEnd ends a token's hour in the middle of a run (#703): GitHub refuses it
    from a chosen call of that token on.

    Who writes: an issue, a comment, a pull request or a merge the orchestrator makes is
    the login's (OWNER, a user), as on a person's own gh login, until Set-FakeAppIdentity
    names a GitHub App: from then on it is the App's bot account, '<slug>[bot]' of type
    Bot with no association, as GitHub reports an App's installation token. A comment's
    author is read over REST (login, type, association).

    PrViewWarning is text every `gh pr view` prints on standard error while it still answers
    and exits 0, as gh prints a notice of its own.

    Dot-sourced by the journeys; no top-level param().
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
    # A commit's sha: the template default branch's head, read by setup's claim (#639).
    Sha         = '.sha'
    # A template's releases, every page (Read-TemplateVersion, #690).
    Releases    = '.[] | {tag_name, draft, prerelease, html_url} | @json'
    Variables   = '.variables[] | {name, value} | @json'
    # The run context's last resort (Resolve-RepoSlug, Resolve-DefaultBranch).
    RepoName    = '.nameWithOwner'
    RepoBranch  = '.defaultBranchRef.name'
    Number      = '.number'
    ChildState  = '{state, state_reason, title}'
    Labels      = 'map(.name) | .[]'
    # Read-Issue's one REST answer: the fields every stage reads.
    Issue       = '{title: .title, body: .body, state: .state, labels: [.labels[].name], login: .user.login, type: .user.type, association: .author_association}'
    Owner       = '.[] | {login: .user.login, type: .user.type, association: .author_association, created_at: .created_at, body: .body} | @json'
    Bodies      = 'map(.body) | .[]'
    Issues      = '.[] | select(.pull_request == null) | .number'
    WorkflowRuns = '.workflow_runs[] | .id'
    RunJobs     = '.jobs[] | {id, name, status, conclusion, head_sha, run_id} | tojson'
    # A pull request's changed files, a moved one's old name beside its new one.
    ChangedFiles = '.[] | {filename, previous_filename} | @json'
    Files       = '.[] | "\(.filename)\t+\(.additions) -\(.deletions)"'
    Login       = '.login'
    Survey      = '.[] | select(.pull_request == null) | {n: .number, u: .updated_at, l: [.labels[].name], b: (.issue_dependencies_summary.blocked_by // 0)} | @json'
    # The implement queue's list, with each issue's open-blocker count; an issue's dependency summary; its open blockers.
    Queue       = '.[] | select(.pull_request == null) | {n: .number, b: (.issue_dependencies_summary.blocked_by // 0)} | @json'
    DependencySummary = '.issue_dependencies_summary'
    OpenBlockers = '.[] | select(.state == "open") | {number, title} | @json'
    # The issues one issue blocks, each with its state, labels and open-blocker count (#652).
    Blocking    = '.[] | {n: .number, s: .state, l: [.labels[].name], b: (.issue_dependencies_summary.blocked_by // 0)} | @json'
    SecretNames = '.secrets[].name'
    # The repository's label names, and the labels Dependabot's pull requests carry (setup).
    RepoLabelNames   = '.[].name'
    DependabotLabels = '.[] | select(.user.login == "dependabot[bot]") | .labels[].name'
    # The live orchestrator runs other than the asking run: a journey runs in no workflow run (id 0).
    LiveRuns    = '[.workflow_runs[] | select(.status != "completed" and .id != 0)] | length'
    CancelledRuns = '.workflow_runs[] | select(.conclusion == "cancelled") | {id, display_title} | @json'
    # An issue's close: its state, GitHub's close reason, the closer, whether it is a PR, its labels.
    Close       = '{state: .state, state_reason: .state_reason, closed_by: .closed_by.login, pull_request: (.pull_request != null), labels: [.labels[].name]}'
    Reopened    = '.[] | select(.event == "reopened") | .created_at'
    MergedHeads = '.[] | select(.merged_at != null and .head.repo.full_name == .base.repo.full_name) | .head.ref'
    # A pull request's state and head (#537), its reviews and its inline review comments.
    PRHead      = '{state: .state, ref: .head.ref, repo: .head.repo.full_name, sha: .head.sha}'
    Reviews     = '.[] | {id: .id, state: .state, login: .user.login, type: .user.type, association: .author_association, created_at: .submitted_at, body: .body} | @json'
    # The board's items over REST (orgs|users/<owner>/projectsV2/<n>/items), one JSON object a line.
    BoardItems  = '.[] | @json'
    ReviewComments = '.[] | {review_id: .pull_request_review_id, login: .user.login, type: .user.type, association: .author_association, created_at: .created_at, body: .body, path: .path, line: .line, original_line: .original_line} | @json'
}

# ── Starting state ───────────────────────────────────────────────────────────

# A fresh, empty GitHub. -Remote is the bare repository pull request diffs are read
# from; -Journey names the journey in every transition it records.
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
        # The owners the login may create repositories under; GitHub refuses any other.
        CreatableOwners = @($Login)
        Issues         = [ordered]@{}
        Comments       = [System.Collections.Generic.List[object]]::new()
        PullRequests   = [System.Collections.Generic.List[object]]::new()
        PrReviews      = [System.Collections.Generic.List[object]]::new()   # { Id; PR; State; Body; Login; Type; AuthorAssociation; CreatedAt }
        PrReviewComments = [System.Collections.Generic.List[object]]::new() # { ReviewId; PR; Path; Line; OriginalLine; Body; Login; Type; AuthorAssociation; CreatedAt }
        CheckRuns      = @{}          # sha → jobs; a sha without jobs gets the default jobs
        WorkflowRuns   = @{}          # workflow run id → @{ Sha; Workflow }, as the runs listing served it
        CheckConclusion = 'success'   # every required check on every pushed commit, unless set
        Rerun          = @{ Conclusions = @{}; Fail = $false; Requests = [System.Collections.Generic.List[string]]::new(); Jobs = [System.Collections.Generic.List[object]]::new() }   # Set-FakeRerun
        CheckDefaults  = @{ Conclusions = @{}; Missing = @(); Runs = @() }   # Set-FakeChecks
        Runs           = [System.Collections.Generic.List[object]]::new()   # orchestrator.yml runs: { Id; Name; Group; Status; Conclusion }
        RefuseRuns     = $false       # every orchestrator runs listing fails (HTTP 502)
        RefuseSurvey   = $false       # the open-issues listing the hourly check reads fails (HTTP 502)
        RefuseIssueCreate = $false    # every new issue over REST fails (HTTP 422)
        RefuseMergedList = $false     # the merged pull requests listing (pulls?state=closed) fails (HTTP 502)
        RefuseBoard    = $false       # every board read fails: an issue's card (GraphQL) and the items listing (REST)
        RefusePrReady  = $false       # every `gh pr ready` (and `--undo`) fails (HTTP 502)
        RefuseGraphql  = $false       # every GraphQL call fails (the limit used up): gh issue/pr/project, gh repo view, gh api graphql
        # The tokens GitHub no longer accepts (an expired sign-in, #665): every call made with
        # one of them as GH_TOKEN fails with HTTP 401 — with --include, its status line first.
        RefuseTokens   = [System.Collections.Generic.List[string]]::new()
        SignInEnds     = [System.Collections.Generic.List[object]]::new()   # Set-FakeSignInEnd: { Token; Match; After; Body }
        BodyWrites     = [System.Collections.Generic.List[object]]::new()   # every body PATCH, in order: { Issue; Body }
        JobLogs        = @{}          # job id → the log `gh api …/actions/jobs/<id>/logs` answers
        Board          = [System.Collections.Generic.List[object]]::new()
        Project        = (New-FakeProject)
        BoardsAhead    = 0            # the owner's other boards `gh project list` gives before Project
        PrViewWarning  = ''           # what `gh pr view` prints on standard error beside its answer
        FieldListError = ''           # gh's text when `gh project field-list` fails (a login without the project scope)
        # The repository's REST answer (GET repos/<slug>). A journey adds name, description
        # and template_repository for a repository created from the template; without
        # template_repository it is the template itself (is_template marks it one).
        RepoSettings   = (New-FakeRepoSettings -Settings @{ default_branch = $facts.DefaultBranch })
        # The push runs of the template's CI workflow on its default branch, newest first
        # ({ head_sha; conclusion }), that `gh api repos/<template>/actions/workflows/ci.yml/runs`
        # answers for a template a repository names (template_repository), filtered by head_sha.
        TemplateRuns   = @()
        # That template's releases ({ tag_name; draft; prerelease; html_url }), listed at
        # repos/<template>/releases; a tag without an entry has no release.
        TemplateReleases = @()
        FailTemplateHead = $false     # the template default branch's head (repos/<template>/commits/<branch>) fails (HTTP 404)
        # Branch protection of the default branch, as PUT, its required checks kept as
        # required_status_checks.checks — { context; app_id } each, app_id $null for a check
        # open to any source. A journey may seed it so, to start from such a check.
        Protection     = $null
        UnpinnedChecks = @()          # check names a protection PUT leaves open to any source (app_id $null)
        RefuseSecretScanning = $false # a public repository refuses it too (a private one always does)
        RefuseProtection = $false     # every repository refuses the branch protection PUT
        OutdatedRepoReads = $false    # a repository read after a settings PATCH serves the settings from before it
        SettingsAnswer = @{}          # setting → the value the answer to a PATCH sending it shows, instead of the one sent
        RefuseCollaborator = $false   # every repository refuses the direct collaborator PUT
        Collaborators  = [ordered]@{} # direct collaborators: login → permission
        Variables      = [ordered]@{} # Actions repository variables
        RepoLabels     = [ordered]@{} # label name → @{ Color; Description }
        Secrets        = @()          # the names of the repository's Actions secrets
        OrgSecrets     = @()          # the names of the organization secrets every repository can read
        OrgVariables   = [ordered]@{} # the organization variables every repository can read: name → value
        OwnerTypes     = @{}          # owner → 'User' | 'Organization' | '' (the read fails), over the default (the login a user, others organizations)
        App            = ''           # the slug of the GitHub App the orchestrator writes as (Set-FakeAppIdentity); '' = the login
        Repos          = [ordered]@{} # slug → the record of every other repository (Add-FakeRepository)
        Dispatches     = [System.Collections.Generic.List[object]]::new()
        Failures       = [System.Collections.Generic.List[object]]::new()   # Set-FakeGhFailure: { Match; After; Body; Times; Exit; Message }
        Sleeps         = [System.Collections.Generic.List[int]]::new()      # every Start-Sleep's seconds, recorded rather than waited
        Calls          = [System.Collections.Generic.List[string]]::new()
        SignIns        = [System.Collections.Generic.List[object]]::new()   # every call: { Call; Token; Board }
        BoardToken     = ''           # the one token a user's board accepts (Set-FakeUserBoard)
        BoardTokenScopes = @('project', 'repo')   # the scopes GitHub reports for a token (X-Oauth-Scopes); $null = no such header
        CardReads      = [System.Collections.Generic.List[int]]::new()      # the issue of every board card read (GraphQL)
        CardAdds       = [System.Collections.Generic.List[object]]::new()   # every addProjectV2ItemById: { Project; Content }
        CardEdits      = [System.Collections.Generic.List[object]]::new()   # every updateProjectV2ItemFieldValue: { Project; Item; Field }
        Changes        = [System.Collections.Generic.List[string]]::new()
        Unknown        = [System.Collections.Generic.List[string]]::new()
        Transitions    = [System.Collections.Generic.List[object]]::new()
        Pending        = @{}          # issue → state label removed, waiting for its successor
        Clock          = 0
    }
    return $global:FakeGitHub
}

# A repository's REST answer as a fresh repository gives it, with -Settings over it.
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

# Another repository on the fake GitHub, beside the journey's: its REST answer
# (-Settings over a fresh repository's) and, for one with files, its bare -Remote.
# Returns its record.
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

# Stands in for `gh` until Uninstall-FakeGitHub (Stop-Journey): a plain global function,
# which the Orchestrator module and a Command run with `&` both find before the CLI. A
# Pester mock would cost a call path many times longer on each of a run's thousands of gh
# calls; no test asserts on the calls with Should -Invoke (the fake records them itself).
# A test's own `Mock gh` still wins over it for that Pester block. A global gh that was
# there before is put back by Uninstall-FakeGitHub. -NoPester: the module's Start-Sleep is
# a plain function in its scope, for a process of its own with no Pester run, where Mock
# does not work.
function Install-FakeGitHub {
    param([switch]$NoPester)
    if ($null -eq $global:FakeGhInstalled) {
        $global:FakeGhInstalled = @{ Saved = (Get-Item -LiteralPath 'function:global:gh' -ErrorAction SilentlyContinue)?.ScriptBlock }
    }
    function global:gh { Invoke-FakeGh -Arguments $args }
    # A retry's back-off is recorded, never waited; the CLI stand-in's count holds too.
    if ($NoPester) {
        & (Get-Module Orchestrator) { function script:Start-Sleep { param([int]$Seconds) $global:FakeGitHub.Sleeps.Add($Seconds) } }
        return
    }
    Mock Start-Sleep -ModuleName Orchestrator -MockWith {
        if ($global:FakeGitHub) { $global:FakeGitHub.Sleeps.Add([int]$Seconds) }
        if ($global:FakeCli) { $global:FakeCli.Sleeps.Add([int]$Seconds) }
    }
}

# Removes the stand-in `gh` of Install-FakeGitHub, putting back the global gh that was there before.
function Uninstall-FakeGitHub {
    if ($null -eq $global:FakeGhInstalled) { return }
    Remove-Item -LiteralPath 'function:global:gh' -Force -ErrorAction SilentlyContinue
    if ($global:FakeGhInstalled.Saved) { Set-Item -LiteralPath 'function:global:gh' -Value $global:FakeGhInstalled.Saved }
    $global:FakeGhInstalled = $null
}

# The next -Times gh calls whose command line matches the regex -Match fail the way gh
# fails — exit -Exit with -Message — before the fake answers them; later ones answer as usual.
# -After lets that many matching calls answer first: -After 2 fails the third, and its
# retries while -Times lasts. -Body matches only a write whose JSON --input carries a body
# matching that regex: one comment or one body write among many.
function Set-FakeGhFailure {
    param([Parameter(Mandatory)][string]$Match, [int]$Times = 1, [int]$After = 0, [string]$Body = '', [int]$Exit = 1, [string]$Message = 'gh: Service Unavailable (HTTP 503)')
    $global:FakeGitHub.Failures.Add(@{ Match = $Match; After = $After; Body = $Body; Times = $Times; Exit = $Exit; Message = $Message })
}

# Ends -Token's hour at a chosen call: from the next call made with it whose command line
# matches -Match on, that call included, GitHub refuses the token (RefuseTokens). -After and
# -Body choose the call as in Set-FakeGhFailure.
function Set-FakeSignInEnd {
    param([Parameter(Mandatory)][string]$Token, [Parameter(Mandatory)][string]$Match, [int]$After = 0, [string]$Body = '')
    $global:FakeGitHub.SignInEnds.Add(@{ Token = $Token; Match = $Match; After = $After; Body = $Body })
}

# The body a write sends in its JSON --input (-Flags), '' for any other call.
function Get-FakeInputBody {
    param([hashtable]$Flags)
    if (-not $Flags['--input'] -or -not (Test-Path -LiteralPath $Flags['--input'])) { return '' }
    try { $request = Get-Content -LiteralPath $Flags['--input'] -Raw | ConvertFrom-Json -AsHashtable } catch { return '' }
    if ($request -isnot [hashtable] -or -not $request.Contains('body')) { return '' }
    return "$($request.body)"
}

# The board a fresh GitHub holds: project 5 of 'octo' with a Status field holding the
# four lanes (the lanes of Get-LaneVariables), a number field Estimate and a
# single-select Priority (the options of Get-PriorityScale). -Status replaces the Status
# options' names (a board with lanes of its own); -Priority replaces the Priority options'
# names (a board that kept an old P0); -Fields replaces the field list (setup creates a
# missing Estimate or Priority).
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

# Makes the fake board one its owner's user account owns, reached with -Token only.
function Set-FakeUserBoard {
    param([Parameter(Mandatory)][string]$Token)
    $global:FakeGitHub.OwnerTypes[$global:FakeGitHub.Project.Owner] = 'User'
    $global:FakeGitHub.BoardToken = $Token
}

# An account's type: as OwnerTypes says, else a user account for the login and an
# organization for any other owner; '' when the read fails.
function Get-FakeOwnerType {
    param([string]$Owner)
    if ($global:FakeGitHub.OwnerTypes.ContainsKey($Owner)) { return $global:FakeGitHub.OwnerTypes[$Owner] }
    return $(if ($Owner -eq $global:FakeGitHub.Login) { 'User' } else { 'Organization' })
}

# The KANBAN_* settings that point the orchestrator at the fake board — what
# setup writes to the Actions variables for it. A journey that needs a board sets them in the process
# environment (Start-Journey clears them again afterwards).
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

# The journey's repository names board -Owner/-Number in its Actions variables, as an earlier
# setup leaves it.
function Set-FakeBoardVariables {
    param([string]$Number = '5', [string]$Owner = 'octo')
    $global:FakeGitHub.Variables['KANBAN_PROJECT_NUMBER'] = $Number
    $global:FakeGitHub.Variables['KANBAN_PROJECT_OWNER']  = $Owner
}

# Puts an issue on the board as it already stands there: its lane, estimate and priority.
# -NoStatus leaves the item without a Status; -Archived archives its card (archived_at set),
# which GitHub keeps but the board no longer shows. -Board puts the card on another board, by
# that board's id, as a card with an id of its own.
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

# The item of an issue on the configured board: { id; status; estimate; priority } ($null when
# not on it, whatever other board it is on).
function Get-FakeBoardItem {
    param([Parameter(Mandatory)][int]$Issue)
    return @($global:FakeGitHub.Board | Where-Object { $_.content.number -eq $Issue -and $_.project -eq $global:FakeGitHub.Project.Id }) | Select-Object -First 1
}

# An issue as the owner opened it. Its last activity (updated_at) is now, unless
# -IdleMinutes puts it that far in the past; every change the fake makes to it moves
# it forward again, as GitHub does. -Estimate / -Priority put it on the project board
# with those fields set, as a board the owner keeps by hand — and so state that board's
# settings in the process environment (Get-FakeBoardSettings), as setup leaves them.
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
        # The issues this one is blocked by ("blocked by" relationship); open ones count as blockers.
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
        # When anything last touched it (-IdleMinutes ago): the hourly check reads it as updated_at.
        UpdatedAt         = Get-FakeNow
        # A closed issue's close as REST gives it (Close-FakeIssue), and every reopen (Open-FakeIssue).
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

# The issues blocking issue -Issue that are still open, as records.
function Get-FakeOpenBlockers {
    param([Parameter(Mandatory)]$Issue)
    return @(@($Issue.BlockedBy) | ForEach-Object { $global:FakeGitHub.Issues["$_"] } | Where-Object { $_ -and $_.State -eq 'OPEN' })
}

# A person closes the issue on GitHub's issue page: -Reason is GitHub's state_reason
# (completed, not_planned, duplicate), -By the closer's login (default the login). Only
# the issue changes; the closed event's job is the journey's to run (Complete-ClosedIssue).
function Close-FakeIssue {
    param([Parameter(Mandatory)][int]$Number, [ValidateSet('completed', 'not_planned', 'duplicate')][string]$Reason = 'completed', [string]$By = $global:FakeGitHub.Login)
    $issue = Get-FakeIssueRecord -Number $Number
    $issue.State = 'CLOSED'; $issue.StateReason = $Reason; $issue.ClosedBy = $By
    Update-FakeActivity $issue
    $global:FakeGitHub.Changes.Add("#${Number}: closed as $Reason by $By")
}

# A person reopens the issue: open again, with a `reopened` event at this moment.
function Open-FakeIssue {
    param([Parameter(Mandatory)][int]$Number)
    $issue = Get-FakeIssueRecord -Number $Number
    $issue.State = 'OPEN'; $issue.StateReason = 'reopened'; $issue.ClosedBy = $null
    $issue.Reopened.Add((Get-FakeNow))
    Update-FakeActivity $issue
    $global:FakeGitHub.Changes.Add("#${Number}: reopened")
}

# A pull request that merged before the journey began, from -Head: only its record, for
# the listings that read it (no branch on the remote).
function Add-FakeMergedPullRequest {
    param([Parameter(Mandatory)][int]$Number, [Parameter(Mandatory)][string]$Head)
    $null = Add-FakePullRequest -Number $Number -Head $Head -State MERGED
}

# A pull request as someone opened it, from -Head: only its record (no branch on the
# remote). -HeadRepo is the repository its head lives in (default this one; a fork's
# slug for a fork). -Author opens it (default the login; 'dependabot[bot]' for Dependabot's)
# and -Labels are the labels it carries. Returns it.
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

# A conversation comment on pull request -PR, as the owner writes it (or anyone: -Login,
# -Type 'Bot', -AuthorAssociation). GitHub keeps it with the issue comments, under the PR's number.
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

# A review submitted on pull request -PR: -State as REST words it, -Body (may be empty),
# and -Comments, its inline comments: @(@{ Path; Line; OriginalLine; Body }) — Line $null
# for a line the diff no longer shows. The author (-Login, -Type, -AuthorAssociation) writes
# the review and its inline comments. Returns the review's id.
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

# Time passing with nobody touching the issue: its last activity becomes -Minutes ago.
function Set-FakeIssueIdle {
    param([Parameter(Mandatory)][int]$Number, [Parameter(Mandatory)][int]$Minutes)
    $issue = Get-FakeIssueRecord -Number $Number
    $issue.UpdatedAt = (Get-Date).ToUniversalTime().AddMinutes(-$Minutes).ToString('yyyy-MM-ddTHH:mm:ssZ')
}

# Time passing on a conversation: every comment on issue or pull request -Number moves
# back by the same amount, in order, so its newest is -Minutes ago; the issue then goes
# idle for as long (Set-FakeIssueIdle) when it is one.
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

# A comment as the owner writes it (or anyone, with -AuthorAssociation, -Login and
# -Type 'Bot' for a bot account). The fake's clock makes every comment newer than
# everything before it.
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

# The jobs of one commit, all in one workflow run: @{ name = conclusion }. Without them
# a commit gets the default jobs (Set-FakeChecks). -Logs @{ name = '<log text>' } is
# what the failed job's log read answers for that job.
function Set-FakeCheckRuns {
    param([Parameter(Mandatory)][string]$Sha, [Parameter(Mandatory)][hashtable]$Conclusions, [hashtable]$Logs = @{})
    $id = 1000
    $global:FakeGitHub.CheckRuns[$Sha] = @($Conclusions.Keys | ForEach-Object {
        $id++
        if ($Logs.ContainsKey($_)) { $global:FakeGitHub.JobLogs["$id"] = $Logs[$_] }
        New-FakeCheckRun -Id $id -Name $_ -Conclusion $Conclusions[$_] -Sha $Sha
    })
}

# The jobs every pushed commit gets, whatever its sha — a journey cannot know the sha
# before the orchestrator pushes. They sit in one workflow run of the commit unless a
# -Runs entry sets Workflow. Each required check (RequiredChecks, read from the
# orchestrator) concludes CheckConclusion unless:
#   -Conclusions @{ name = 'failure' | 'neutral' | $null }  — $null: still running
#   -Missing     @('name')                                   — no job at all
#   -Logs        @{ name = '<log text>' }                    — that job's log
#   -Runs        @(@{ Name; Conclusion; Status; Age; OtherCommit; Workflow }) — more jobs
#                beside those: any check name; Age 'older' or 'newer' than the required
#                jobs (default newer); OtherCommit for a job on another commit; Status for
#                a status GitHub reports beside the conclusion (default from the
#                conclusion); Workflow 'second' puts the job in a second workflow run of
#                the commit (default: the one run the required jobs are in)
function Set-FakeChecks {
    param([hashtable]$Conclusions = @{}, [string[]]$Missing = @(), [hashtable]$Logs = @{}, [object[]]$Runs = @())
    $fake = $global:FakeGitHub
    foreach ($name in @($Conclusions.Keys) + @($Missing) + @($Logs.Keys)) {
        if ($name -notin $fake.RequiredChecks) { throw "Set-FakeChecks: '$name' is not a required check ($($fake.RequiredChecks -join ', '))." }
    }
    $fake.CheckDefaults = @{ Conclusions = $Conclusions; Missing = @($Missing); Runs = @($Runs) }
    foreach ($name in $Logs.Keys) { $fake.JobLogs["$(Get-FakeDefaultJobId -Name $name)"] = $Logs[$name] }
}

# What a re-run of failed jobs does: the new job of each re-run name concludes
# -Conclusions @{ name = 'failure' | $null } (default success); -Fail makes the
# re-run request itself fail. Requests lists every run id re-run.
function Set-FakeRerun {
    param([hashtable]$Conclusions = @{}, [switch]$Fail)
    $global:FakeGitHub.Rerun.Conclusions = $Conclusions
    $global:FakeGitHub.Rerun.Fail = [bool]$Fail
}

# Changes the owner makes to a pull request by hand, as GitHub's pull-request page does:
# -Merged squash-merges it on the remote and deletes its branch; otherwise it is closed
# unmerged. -Ready first marks a draft ready (GitHub refuses to merge a draft).
# Returns what the workflow's pull_request-closed step passes to Complete-HeldPR:
# @{ PRNumber; Branch; Merged } — splat it.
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

# The orchestrator signs in as the GitHub App -Slug: every issue, comment, pull request
# and merge it makes from now on is written by '<slug>[bot]'. -Slug '' goes back to the login.
function Set-FakeAppIdentity {
    param([string]$Slug = '')
    $global:FakeGitHub.App = $Slug
}

# ── End state ─────────────────────────────────────────────────────────────────

function Get-FakeIssue {
    param([Parameter(Mandatory)][int]$Number)
    return Get-FakeIssueRecord -Number $Number
}

# The one state label the issue carries ($null for none). Throws when it carries
# more than one — the orchestrator promises exactly one.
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

# The first line of every orchestrator comment on the issue, oldest first — what the
# owner sees in the timeline: a 🤖 signal with its heading, or a · noise line.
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

# What happened to one pull request, oldest first, as its timeline shows it:
# 'opened as draft from <branch>', 'review comment', 'marked ready', 'back to draft',
# 'description rewritten', 'squash-merged', 'merged by the owner', …
function Get-FakePrTimeline {
    param([Parameter(Mandatory)][int]$Number)
    $prefix = "PR #$Number "
    return @($global:FakeGitHub.Changes | Where-Object { $_.StartsWith($prefix) } | ForEach-Object { $_.Substring($prefix.Length) })
}

# The workflow dispatches (`gh workflow run`), oldest first: { Workflow; Stage; Issue }.
function Get-FakeDispatches {
    return @($global:FakeGitHub.Dispatches | ForEach-Object {
        $fields = @{}
        foreach ($f in @($_.Fields)) { $k, $v = "$f" -split '=', 2; $fields[$k] = $v }
        [pscustomobject]@{ Workflow = $_.Workflow; Stage = $fields['stage']; Issue = [int]$fields['issue_number'] }
    })
}

# The orchestrator's workflow runs, oldest first: { Id; Name; Group; Status; Conclusion }.
function Get-FakeRuns {
    return @($global:FakeGitHub.Runs)
}

# A run GitHub starts (in_progress): -Id one of Get-FakeRuns, or -Name a run of its own,
# as for a run already going when the journey begins (in the implement-ship group
# unless -Group says otherwise). Returns the run.
function Start-FakeRun {
    param([long]$Id = 0, [string]$Name = '', [string]$Group = 'implement-ship')
    $run = if ($Id) { @($global:FakeGitHub.Runs | Where-Object Id -eq $Id)[0] } else { Add-FakeRun -Name $Name -Group $Group }
    if (-not $run) { throw "The fake GitHub holds no run $Id." }
    $run.Status = 'in_progress'
    return $run
}

# A run that ends: completed, with -Conclusion (success unless given).
function Complete-FakeRun {
    param([Parameter(Mandatory)][long]$Id, [string]$Conclusion = 'success')
    $run = @($global:FakeGitHub.Runs | Where-Object Id -eq $Id)[0]
    if (-not $run) { throw "The fake GitHub holds no run $Id." }
    $run.Status = 'completed'
    $run.Conclusion = $Conclusion
}

# The transitions this fake recorded since New-FakeGitHub, removals nothing followed included.
function Get-FakeTransitions {
    Complete-FakeTransitions
    return @($global:FakeGitHub.Transitions)
}

# Throws, naming each call, when the orchestrator made a gh call the fake does not know.
function Assert-FakeGitHubClean {
    Complete-FakeTransitions
    if ($global:FakeGitHub.Unknown.Count -gt 0) {
        throw "The fake GitHub was asked calls it does not know:`n$($global:FakeGitHub.Unknown -join "`n")"
    }
}

# ── Internals ─────────────────────────────────────────────────────────────────

function Get-FakeNow {
    # Seconds apart, so a comment is never in the same second as what came before it
    # (GitHub's `since` has a one-second resolution).
    $global:FakeGitHub.Clock++
    return (Get-Date).ToUniversalTime().AddSeconds($global:FakeGitHub.Clock).ToString('yyyy-MM-ddTHH:mm:ssZ')
}

# Who the orchestrator's gh call writes as: { Login; Type; Association } — the App's bot
# account once Set-FakeAppIdentity names one, else the login, as the owner.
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

# Any change to an issue is activity: it moves the issue's updated_at to now.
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

# A new orchestrator run, queued in -Group. GitHub keeps one pending run per group: while
# a run of the group is in progress, this one waits (pending) and the one that waited
# before it is cancelled.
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

# The record of one repository: the journey's own, another one, or $null.
function Get-FakeRepoRecord {
    param([string]$Slug)
    $fake = $global:FakeGitHub
    if ($Slug -eq $fake.Repo) { return $fake }
    if ($fake.Repos.Contains($Slug)) { return $fake.Repos[$Slug] }
    return $null
}

# The repository gh resolves without --repo: the one whose remote is the origin of the
# current location, else the journey's own. With no origin there, gh fails.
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

# The author_association GitHub reports for -Login on -Record's repository: a direct
# collaborator reads COLLABORATOR where the given association names an outsider.
function Get-FakeAssociation {
    param($Record, [string]$Login, [string]$Association)
    $outsider = $Association -in @('CONTRIBUTOR', 'FIRST_TIME_CONTRIBUTOR', 'FIRST_TIMER', 'NONE')
    if ($outsider -and $Record -and $Record.Collaborators -and $Record.Collaborators.Contains($Login)) { return 'COLLABORATOR' }
    return $Association
}

# A repository GitHub generates from a template: the template's default branch as one
# commit, in a bare remote of its own beside the journey's.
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

# git against the bare remote; the caller's exit code is set afterwards.
function Invoke-FakeRemoteGit {
    param([string[]]$GitArgs)
    $remote = $global:FakeGitHub.Remote
    if (-not $remote) { throw 'The fake GitHub has no remote — pass New-FakeGitHub -Remote.' }
    $out = & git --git-dir $remote @GitArgs 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') on the fake remote failed: $($out | Out-String)" }
    return @($out | ForEach-Object { "$_" })
}

# One job of a workflow run. Workflow is the fake's own: which of the commit's workflow
# runs holds the job (1, or 2 for a -Runs entry with Workflow); it is never served.
function New-FakeCheckRun {
    param([int]$Id, [string]$Name, $Conclusion, [string]$Sha, [int]$Workflow = 1)
    return [pscustomobject]@{
        id = $Id; name = $Name; head_sha = $Sha
        status = if ($null -eq $Conclusion) { 'in_progress' } else { 'completed' }; conclusion = $Conclusion
        workflow = $Workflow
    }
}

# Every job of one commit's workflow runs: its own (Set-FakeCheckRuns), else the
# default jobs (Set-FakeChecks) while CheckConclusion is set, else none.
function Get-FakeCommitJobs {
    param([string]$Sha)
    $fake = $global:FakeGitHub
    $rerun = @($fake.Rerun.Jobs | Where-Object { $_.head_sha -eq $Sha })
    if ($fake.CheckRuns.ContainsKey($Sha)) { return @($fake.CheckRuns[$Sha]) + $rerun }
    if ($fake.CheckConclusion) { return @(Get-FakeDefaultCheckRuns -Sha $Sha) + $rerun }
    return @()
}

# A default run's job id: the same for one check name on every commit.
function Get-FakeDefaultJobId {
    param([string]$Name)
    return 2001 + [array]::IndexOf([string[]]@($global:FakeGitHub.RequiredChecks), $Name)
}

# The jobs a commit without its own (Set-FakeCheckRuns) gets: Set-FakeChecks.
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

# A squash merge on the remote: the merged tree as one commit on the base.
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

# The PR as `gh pr list/view --json` shows it: only the fields asked for.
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

# Applies `--jq '.<field>'` the way gh does for one scalar field: the raw value.
function Select-FakeJqField {
    param($Object, [string]$Jq)
    if ($Jq -notmatch '^\.(\w+)$') { throw "jq '$Jq'" }
    return "$($Object.($Matches[1]))"
}

# ── The board's two reads and two writes ──────────────────────────────────────

# The GraphQL answer for one issue's projectItems: the issue's node id (Get-FakeNodeId) and
# its cards on every board, each with its board's id and its field values by field id — an
# archived card only when the query asks for archived items too (GitHub's default). Every card read, refused or
# answered, is recorded in CardReads by issue number. RefuseBoard fails it.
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

# The GraphQL node id of an issue.
function Get-FakeNodeId {
    param([Parameter(Mandatory)][int]$Issue)
    return "I_$Issue"
}

# addProjectV2ItemById: the issue's card on the board, both named by id — a new one, or the
# one that is there already, as GitHub answers. An unknown board or issue id fails.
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

# updateProjectV2ItemFieldValue: sets one field of a card, the board, card and field named by
# id, to a number or to an option by its id.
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

# The REST listing of the board's items (GET orgs/<owner>/projectsV2/<n>/items, or
# users/<owner>/… for a user's board; the other path of the two is a 404) under its
# q filter — repo:, is:issue, is:closed (the fake issue's state) and -status: — each item
# with content_type, archived_at and content.number, one JSON object a line as `--jq
# '.[] | @json'` gives them: every page under --paginate, else the first per_page.
# RefuseBoard fails it; any other filter term is a call the fake does not know.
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
    # An unquoted list (`--json title,labels,state`) reaches a native command as one
    # comma-joined argument, and the mock as an array.
    $argv = @(foreach ($a in $Arguments) { if ($a -is [array]) { $a -join ',' } else { "$a" } })
    $line = "gh $($argv -join ' ')"
    $fake = $global:FakeGitHub
    if (-not $fake) { throw "The fake GitHub is not set up (New-FakeGitHub) — $line" }
    $fake.Calls.Add($line)

    # Split into positionals and flags (a flag given twice keeps every value).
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

    # A label add pairs with the removal before it; anything else settles that removal.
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
        foreach ($end in @($fake.SignInEnds | Where-Object {
            $_.Token -eq "$env:GH_TOKEN" -and $line -match $_.Match -and (-not $_.Body -or (Get-FakeInputBody -Flags $flags) -match $_.Body)
        })) {
            if ($end.After -gt 0) { $end.After-- } else { $fake.RefuseTokens.Add($end.Token); $null = $fake.SignInEnds.Remove($end) }
        }
        if ($env:GH_TOKEN -and $fake.RefuseTokens.Contains("$env:GH_TOKEN")) {
            $status = if ($flags['--include']) { "HTTP/2.0 401 Unauthorized`nContent-Type: application/json; charset=utf-8`n`n{`"message`":`"Bad credentials`",`"status`":`"401`"}`n" } else { '' }
            Stop-FakeGh 1 "${status}gh: Bad credentials (HTTP 401)"
        }
        if ($board -and $fake.BoardToken -and $env:GH_TOKEN -and $env:GH_TOKEN -ne $fake.BoardToken) {
            Stop-FakeGh 1 "GraphQL: Could not resolve to a ProjectV2 with the number $($fake.Project.Number). (user.projectV2)"
        }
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

# Whether the gh call -Pos goes through GitHub's GraphQL API: every `gh issue`, `gh pr` and
# `gh project` command, `gh repo view` and `gh api graphql`. Every other `gh api` call is REST.
function Test-FakeGraphqlCall {
    param([System.Collections.Generic.List[string]]$Pos)
    if ($Pos.Count -eq 0) { return $false }
    if ($Pos[0] -in @('issue', 'pr', 'project')) { return $true }
    if ($Pos.Count -ge 2 -and "$($Pos[0]) $($Pos[1])" -in @('repo view', 'api graphql')) { return $true }
    return $false
}

# Whether the gh call -Pos reads or writes the project board: every `gh project` command, the
# GraphQL calls (the fake answers only the board's) and the REST listing of a board's items.
function Test-FakeBoardCall {
    param([System.Collections.Generic.List[string]]$Pos)
    if ($Pos.Count -lt 2) { return $false }
    return $Pos[0] -eq 'project' -or ($Pos[0] -eq 'api' -and $Pos[1] -match '^graphql$|^(orgs|users)/[^/]+/projectsV2/')
}

# A gh call that fails the way gh fails: a non-zero exit and its message.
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
            # One issue's cards (issue.projectItems), the add of a card and the edit of its
            # field by ids, and the Status field's two Projects v2 calls setup makes: read its options with their colour and
            # description, and replace them (options sent with an id keep it, a new one gets
            # a fresh id).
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
            # The token's own account, asked with --include for the scopes in its headers.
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
            # The board's items over REST, filtered by q (repo:, is:issue, is:closed, -status:).
            if ($path -match '^(orgs|users)/([^/]+)/projectsV2/(\d+)/items$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.BoardItems) {
                return Get-FakeBoardItemListing -Account $Matches[1] -Owner $Matches[2] -Number ([int]$Matches[3]) -Query $query -Paginate ([bool]$Flags['--paginate'])
            }
            if ($path -notmatch '^repos/([^/]+/[^/]+)/(.+)$') { throw 'unknown' }
            $slug = $Matches[1]
            $rest = $Matches[2]

            # A new repository from a template repository, refused as GitHub refuses it.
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
            # One branch of a repository: 404 until its remote holds it.
            if ($rest -match '^branches/([^/]+)$' -and $method -eq 'GET' -and -not $jq) {
                $record = Get-FakeRepoRecord -Slug $slug
                $name = $Matches[1]
                $has = $record -and $record.Remote -and @(& git --git-dir $record.Remote for-each-ref --format='%(objectname)' "refs/heads/$name" 2>$null).Count -gt 0
                $global:LASTEXITCODE = 0
                if (-not $has) { Stop-FakeGh 1 'gh: Branch not found (HTTP 404)' }
                return (@{ name = $name } | ConvertTo-Json -Compress)
            }
            # The names of the Actions secrets a repository can read: its own, and its organization's.
            if ($rest -match '^actions/(secrets|organization-secrets)$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.SecretNames) {
                $record = Get-FakeRepoRecord -Slug $slug
                if (-not $record) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                return @(if ($Matches[1] -eq 'secrets') { $record.Secrets } else { $fake.OrgSecrets })
            }

            # The Actions variables a repository can read, one JSON object a line, only when every
            # page is asked for: its own, and its organization's (none to list for a user's).
            if ($rest -match '^actions/(variables|organization-variables)$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Variables) {
                if (-not $Flags['--paginate']) { throw 'unknown' }
                $record = Get-FakeRepoRecord -Slug $slug
                if (-not $record) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                $own = $rest -eq 'actions/variables'
                if (-not $own -and (Get-FakeOwnerType -Owner ($slug -split '/')[0]) -eq 'User') { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                $listed = if ($own) { $record.Variables } else { $fake.OrgVariables }
                return @($listed.Keys | ForEach-Object { @{ name = $_; value = $listed[$_] } | ConvertTo-Json -Compress })
            }

            # The template -Slug as the journey's repository or another one names it
            # (template_repository), $null when none does.
            $templateRepo = @(@($fake.RepoSettings) + @($fake.Repos.Values | ForEach-Object { $_.RepoSettings }) | ForEach-Object { $_['template_repository'] } |
                Where-Object { $_ -and "$($_.full_name)" -eq $slug -and $_.clone_url }) | Select-Object -First 1

            # Its releases, one JSON object a line, only when every page is asked for.
            if ($templateRepo -and $rest -eq 'releases' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Releases) {
                if (-not $Flags['--paginate'] -or $query['per_page'] -ne '100') { throw 'unknown' }
                return @($fake.TemplateReleases | ForEach-Object { $_ | ConvertTo-Json -Compress })
            }

            # Its CI push runs on its default branch, as Read-TemplateVersion lists them:
            # head_sha keeps only the runs on that commit, and status=success only the runs
            # that passed.
            if ($templateRepo -and $rest -eq 'actions/workflows/ci.yml/runs' -and $method -eq 'GET' -and -not $jq) {
                if ($query['event'] -ne 'push' -or $query['branch'] -ne "$($templateRepo.default_branch)") { throw 'unknown' }
                $runs = @($fake.TemplateRuns | Where-Object {
                    (-not $query['status'] -or $_.conclusion -eq $query['status']) -and (-not $query['head_sha'] -or $_.head_sha -eq $query['head_sha'])
                })
                return ([ordered]@{ total_count = $runs.Count; workflow_runs = @($runs | ForEach-Object {
                    [ordered]@{ head_sha = $_.head_sha; event = 'push'; status = 'completed'; conclusion = $_.conclusion; head_branch = "$($templateRepo.default_branch)" }
                }) } | ConvertTo-Json -Depth 5 -Compress)
            }

            # The head of its default branch, as setup's claim reads it: the tip of that
            # branch in the template's clone_url.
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
            # A direct collaborator: added at once for a member of the owning organization
            # (204, no body), invited otherwise (201, the invitation).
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
                    # GitHub keeps each required check's source: the app_id a `checks` entry
                    # names, or none ($null) for a bare `contexts` name when no check has
                    # reported yet — and none for a name UnpinnedChecks lists.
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
                    # GitHub answers a read in its own shape: enforce_admins as an object, the
                    # required checks with their source and their names as contexts beside them.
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
            # An issue as Read-Issue reads it: title, body, REST's lowercase state, label names, its author.
            if ($rest -match '^issues/(\d+)$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Issue) {
                $issue = $fake.Issues[$Matches[1]]
                if (-not $issue) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                return ([ordered]@{
                    title = $issue.Title; body = $issue.Body; state = "$($issue.State)".ToLowerInvariant(); labels = @($issue.Labels)
                    login = $issue.Login; type = $issue.Type
                    association = Get-FakeAssociation -Record $record -Login $issue.Login -Association $issue.AuthorAssociation
                } | ConvertTo-Json -Depth 4 -Compress)
            }
            # The issue body written whole (Write-IssueBody), the request a JSON file.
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
            # A comment on an issue, or on a pull request's conversation — GitHub keeps both
            # as issue comments under the number — by the orchestrator's writer.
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
            # The issue's close: state, state_reason, the closer's login, labels.
            if ($rest -match '^issues/(\d+)$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Close) {
                $issue = $fake.Issues[$Matches[1]]
                if (-not $issue) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                return ([ordered]@{
                    state = "$($issue.State)".ToLowerInvariant(); state_reason = $issue.StateReason; closed_by = $issue.ClosedBy
                    pull_request = $false; labels = @($issue.Labels)
                } | ConvertTo-Json -Compress)
            }
            # The issue's reopen events, oldest first.
            if ($rest -match '^issues/(\d+)/events$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Reopened) {
                return @((Get-FakeIssueRecord -Number ([int]$Matches[1])).Reopened)
            }
            # The branches of the merged pull requests (REST, all of this repository's own).
            if ($rest -eq 'pulls' -and $method -eq 'GET' -and $query['state'] -eq 'closed' -and $jq -eq $global:FakeGhJq.MergedHeads) {
                if ($fake.RefuseMergedList) { Stop-FakeGh 1 'gh: Server Error (HTTP 502)' }
                return @($fake.PullRequests | Where-Object State -eq 'MERGED' | ForEach-Object { $_.Head })
            }
            # The repository's labels by name (setup), kept apart from an issue's labels.
            if ($rest -eq 'labels' -and $method -eq 'GET' -and $Flags['--paginate'] -and $jq -eq $global:FakeGhJq.RepoLabelNames) {
                if (-not $record) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                return @($record.RepoLabels.Keys)
            }
            # A repository label deleted by its URL-encoded name: 404 for one it does not hold.
            if ($rest -match '^labels/([^/]+)$' -and $method -eq 'DELETE' -and -not $jq) {
                $name = [uri]::UnescapeDataString($Matches[1])
                if (-not $record -or -not $record.RepoLabels.Contains($name)) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                $record.RepoLabels.Remove($name)
                $fake.Changes.Add("label $name deleted")
                return ''
            }
            # The labels on the pull requests Dependabot opened, in every state (setup).
            if ($rest -eq 'pulls' -and $method -eq 'GET' -and $query['state'] -eq 'all' -and $Flags['--paginate'] -and $jq -eq $global:FakeGhJq.DependabotLabels) {
                if (-not $record) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                $prs = if ($record -eq $fake) { @($fake.PullRequests) } else { @() }
                return @($prs | Where-Object { $_.Author -eq 'dependabot[bot]' } | ForEach-Object { @($_.Labels) })
            }
            # A child issue's state, close reason and title, as REST words them.
            if ($rest -match '^issues/(\d+)$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.ChildState) {
                $issue = $fake.Issues[$Matches[1]]
                if (-not $issue) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                return ([ordered]@{ state = "$($issue.State)".ToLowerInvariant(); state_reason = $issue.StateReason; title = $issue.Title } | ConvertTo-Json -Compress)
            }
            # A new issue over REST: title and body (-F body=@<file>), answered with its number.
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
            # Every open issue with its last activity and labels: the hourly check's survey.
            if ($rest -eq 'issues' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Survey) {
                if ($fake.RefuseSurvey) { Stop-FakeGh 1 'gh: Server Error (HTTP 502)' }
                return @($fake.Issues.Values | Where-Object State -eq 'OPEN' | ForEach-Object {
                    [ordered]@{ n = $_.Number; u = $_.UpdatedAt; l = @($_.Labels); b = @(Get-FakeOpenBlockers -Issue $_).Count } | ConvertTo-Json -Compress
                })
            }
            # The agent:backlog queue: each open issue's number and open-blocker count.
            if ($rest -eq 'issues' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Queue) {
                return @($fake.Issues.Values | Where-Object {
                    $_.State -eq 'OPEN' -and (-not $query['labels'] -or $_.Labels.Contains($query['labels']))
                } | ForEach-Object { [ordered]@{ n = $_.Number; b = @(Get-FakeOpenBlockers -Issue $_).Count } | ConvertTo-Json -Compress })
            }
            # An issue's dependency summary; the issues blocking it that are open.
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
            # The issues one issue blocks: every issue whose blocked-by list names it.
            if ($rest -match '^issues/(\d+)/dependencies/blocking$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Blocking) {
                $n = [int]$Matches[1]
                if (-not $fake.Issues["$n"]) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                return @($fake.Issues.Values | Where-Object { @($_.BlockedBy) -contains $n } | Sort-Object Number | ForEach-Object {
                    [ordered]@{ n = $_.Number; s = $_.State.ToLower(); l = @($_.Labels); b = @(Get-FakeOpenBlockers -Issue $_).Count } | ConvertTo-Json -Compress
                })
            }
            # How many orchestrator runs are live (not completed), other than the asking run.
            if ($rest -eq 'actions/workflows/orchestrator.yml/runs' -and $fake.RefuseRuns) { Stop-FakeGh 1 'gh: Server Error (HTTP 502)' }
            if ($rest -eq 'actions/workflows/orchestrator.yml/runs' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.LiveRuns) {
                return "$(@($fake.Runs | Where-Object Status -ne 'completed').Count)"
            }
            # The completed orchestrator runs that were cancelled, newest first, with their names.
            if ($rest -eq 'actions/workflows/orchestrator.yml/runs' -and $method -eq 'GET' -and $query['status'] -eq 'completed' -and $jq -eq $global:FakeGhJq.CancelledRuns) {
                $runs = @($fake.Runs | Where-Object { $_.Status -eq 'completed' -and $_.Conclusion -eq 'cancelled' })
                [array]::Reverse($runs)
                return @($runs | ForEach-Object { [ordered]@{ id = $_.Id; display_title = $_.Name } | ConvertTo-Json -Compress })
            }
            if ($rest -eq 'issues' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Issues) {
                $state = if ($query['state']) { $query['state'].ToUpper() } else { 'OPEN' }
                return @($fake.Issues.Values | Where-Object {
                    $_.State -eq $state -and (-not $query['labels'] -or $_.Labels.Contains($query['labels']))
                } | ForEach-Object { "$($_.Number)" })
            }
            # The workflow runs of one commit (Actions API): one per workflow its jobs sit in.
            # A run's id is given once per commit and workflow, and remembered so the jobs
            # read below finds the commit again.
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
            # The jobs of one workflow run (Actions API), the latest attempt's: 404 for a run
            # the runs listing never served.
            if ($rest -match '^actions/runs/(\d+)/jobs$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.RunJobs) {
                $runId = [long]$Matches[1]
                $run = $fake.WorkflowRuns["$runId"]
                if (-not $run) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                return @(Get-FakeCommitJobs -Sha $run.Sha | Where-Object { [int]$_.workflow -eq $run.Workflow } |
                    ForEach-Object { $_ | Select-Object id, name, status, conclusion, head_sha, @{ n = 'run_id'; e = { $runId } } | ConvertTo-Json -Compress })
            }
            # Re-run the failed jobs of one run: each gets a new, larger id and a scripted
            # conclusion (Set-FakeRerun). 404 for a run the runs listing never served.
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
            # A job's own log, as plain text (no --jq): 404 for a job with no log scripted.
            if ($rest -match '^actions/jobs/(\d+)/logs$' -and $method -eq 'GET' -and -not $jq) {
                if (-not $fake.JobLogs.ContainsKey($Matches[1])) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                return $fake.JobLogs[$Matches[1]]
            }
            # A pull request's state and head as REST words them: open or closed (a merge too).
            if ($rest -match '^pulls/(\d+)$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.PRHead) {
                $pr = Get-FakePullRequest -Number ([int]$Matches[1])
                if (-not $pr) { Stop-FakeGh 1 'gh: Not Found (HTTP 404)' }
                # An open PR's head follows its branch on the remote; a fake with no remote keeps its own.
                if ($fake.Remote -and $pr.State -eq 'OPEN') {
                    $sha = @(Invoke-FakeRemoteGit -GitArgs @('for-each-ref', '--format=%(objectname)', "refs/heads/$($pr.Head)"))[0]
                    if ($sha) { $pr.HeadSha = $sha }
                }
                $headRepo = if ($pr.PSObject.Properties['HeadRepo'] -and $pr.HeadRepo) { $pr.HeadRepo } else { $fake.Repo }
                return ([ordered]@{ state = $(if ($pr.State -eq 'OPEN') { 'open' } else { 'closed' }); ref = $pr.Head; repo = $headRepo; sha = $pr.HeadSha } | ConvertTo-Json -Compress)
            }
            # A pull request's reviews, oldest first, with their authors.
            if ($rest -match '^pulls/(\d+)/reviews$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.Reviews) {
                $n = [int]$Matches[1]
                return @($fake.PrReviews | Where-Object PR -eq $n | ForEach-Object {
                    $association = Get-FakeAssociation -Record $record -Login $_.Login -Association $_.AuthorAssociation
                    [ordered]@{ id = $_.Id; state = $_.State; login = $_.Login; type = $_.Type; association = $association; created_at = $_.CreatedAt; body = $_.Body } | ConvertTo-Json -Compress
                })
            }
            # The inline comments on a pull request's diff, oldest first, with their review and line.
            if ($rest -match '^pulls/(\d+)/comments$' -and $method -eq 'GET' -and $jq -eq $global:FakeGhJq.ReviewComments) {
                $n = [int]$Matches[1]
                return @($fake.PrReviewComments | Where-Object PR -eq $n | ForEach-Object {
                    $association = Get-FakeAssociation -Record $record -Login $_.Login -Association $_.AuthorAssociation
                    [ordered]@{ review_id = $_.ReviewId; login = $_.Login; type = $_.Type; association = $association; created_at = $_.CreatedAt
                        body = $_.Body; path = $_.Path; line = $_.Line; original_line = $_.OriginalLine } | ConvertTo-Json -Compress
                })
            }
            # The changed files by name; git's status line of a moved one holds old and new.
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
            # A file's text at a branch or commit of the remote; 404, its status line first, when
            # the file is not there.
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
            if ($jq -or $Flags['--label']) { throw 'unknown' }
            $state = if ($Flags['--state']) { $Flags['--state'].ToUpper() } else { 'OPEN' }
            # GitHub's search, as far as the orchestrator uses it: issues whose title or
            # body holds every word of the query.
            $words = @("$($Flags['--search'])" -split '\s+' | Where-Object { $_ })
            $issues = @($fake.Issues.Values | Where-Object {
                $text = "$($_.Title) $($_.Body)"
                ($state -eq 'ALL' -or $_.State -eq $state) -and
                    @($words | Where-Object { $text -notmatch [regex]::Escape($_) }).Count -eq 0
            } | ForEach-Object {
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
            $issue.StateReason = switch ($Flags['--reason']) { 'not planned' { 'not_planned' } 'duplicate' { 'duplicate' } default { 'completed' } }
            # The issue a duplicate was closed into (gh's --duplicate-of), or $null.
            $issue | Add-Member -NotePropertyName DuplicateOf -NotePropertyValue $(if ($Flags['--duplicate-of']) { [int]$Flags['--duplicate-of'] } else { $null }) -Force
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
            # A PR's head follows its branch on the remote.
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
            # A new board as GitHub makes it: its Status field holds GitHub's own options.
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
