#Requires -Version 7.0
<#
    Config.ps1 — settings, run context, and model selection for the orchestrator
    module.

    Defines $OrchestratorConfig — the settings table, the one place every
    orchestrator setting but the engine settings has its value (turn budgets; run
    limits; waits; labels; paths). The engine, its models per tier, each task's tier,
    the engine-call attempts, the approved sites and refine's questioning budget are
    $EngineConfig (lib/EngineConfig.ps1, loaded before this file), the shared eval
    trigger; Get-TaskModel here reads it. Nothing overrides a key: to change a
    setting, edit it where it is defined. Reads the board's
    settings from the environment when they are used (Get-BoardSettings), resolves
    the repo slug and default branch WITHOUT GraphQL when they are read
    (Resolve-RepoSlug, Resolve-DefaultBranch, asked from the target folder a Command
    states, else the current location), and exposes
    Get-OrchestratorContext — the per-run object (issue, repo, branch, runtime)
    hydrated from the KANBAN_* env transport. Loaded by Orchestrator.psm1 right
    after lib/EngineConfig.ps1.

    Reads one kind of file when the module is imported: the nine
    checked-answer schemas the stages pass to the engine (.agents/skills/*/
    *.schema.json, Read-StageSchemas, read through Get-StageSchema) — so a stage never
    reads a schema from the branch it checks out or merges (#565). The board's settings
    are the repository's Actions variables: a workflow passes them, orchestrator.ps1 run by
    hand copies them into the process environment (Select-HandRunSettings), and a test states
    the settings it needs.
#>

# ── Paths ─────────────────────────────────────────────────────────────────────
# $_Root is the repo root (this file is .github/orchestrator/lib/, three levels deep).
$_Root    = "$PSScriptRoot\..\..\.."

$KanbanLogFile = "$_Root\logs\kanban.log"

# ── The stages' checked-answer schemas ────────────────────────────────────────
# Every schema a stage passes to Invoke-EngineTask -Schema, read once when the module
# is imported (#565). A workflow job imports the module from the default-branch
# checkout before any stage checks out or merges a branch, so a conflicted or broken
# schema on a feature branch never stops a stage before its agent runs; the agent
# still reads the branch's skill files with its own tools. The one map of which
# stage and name read which file under -SkillsRoot (.agents/skills/). Each schema is
# kept as the compressed JSON text the engine takes. A missing file or one that is
# not JSON stops the import, naming the path.
function Read-StageSchemas {
    param([Parameter(Mandatory)][string]$SkillsRoot)
    $files = [ordered]@{
        'implement/Answer'   = 'implement/answer.schema.json'      # the closing note
        'review/Answer'      = 'review/answer.schema.json'         # the verdict and the lists the merge is decided from
        'plan/Answer'        = 'plan/answer.schema.json'           # the plan
        'plan/Dedupe'        = 'plan/dedupe.schema.json'           # the dedupe judgement (#564)
        'plan/Prd'           = 'plan/prd.schema.json'              # the epic's Lean PRD and children
        'architect/Answer'   = 'architect/answer.schema.json'      # the placement
        'refine/Questioning' = 'refine/answer.schema.json'         # refine's questioning
        'refine/AnswerCheck' = 'refine/answer-check.schema.json'   # judging the owner's answers
        'refine/Structure'   = 'refine/structure.schema.json'      # the body rewrite, estimate and priority
    }
    $table = @{}
    foreach ($key in $files.Keys) {
        $path = Join-Path $SkillsRoot $files[$key]
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Read-StageSchemas: the checked-answer schema '$key' is missing at '$path' — restore it."
        }
        try {
            $table[$key] = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json | ConvertTo-Json -Depth 20 -Compress
        } catch {
            throw "Read-StageSchemas: the checked-answer schema '$key' at '$path' is not valid JSON — $($_.Exception.Message)"
        }
    }
    return $table
}

$StageSchemas = Read-StageSchemas -SkillsRoot (Join-Path $PSScriptRoot '../../../.agents/skills')

# The schema text of one stage's checked answer (-Stage implement|review|plan|architect|
# refine, -Name Answer|Questioning|AnswerCheck|Structure|Dedupe|Prd), as Invoke-EngineTask -Schema takes it.
function Get-StageSchema {
    param([Parameter(Mandatory)][string]$Stage, [Parameter(Mandatory)][string]$Name)
    $key = "$Stage/$Name"
    if (-not $StageSchemas.ContainsKey($key)) {
        throw "Get-StageSchema: no checked-answer schema '$key' — the map is Read-StageSchemas in lib/Config.ps1."
    }
    return $StageSchemas[$key]
}

# ── Settings table ────────────────────────────────────────────────────────────
# Every orchestrator setting but the engine settings ($EngineConfig,
# lib/EngineConfig.ps1), with its one value. Code reads $OrchestratorConfig.<Key>
# where it uses the setting; no environment variable, module copy or parameter
# replaces a key.

# The name of the board token's secret, written once: its row in Secrets below, and the one
# board call (Invoke-BoardCall, lib/GitHub.ps1).
$BoardTokenSecret = 'GH_BOARD_TOKEN'

$OrchestratorConfig = @{
    # Story points from which implement is the ImplementLarge task (Get-ImplementTask):
    # 1–2 or no estimate → ImplementSmall  |  3+ → ImplementLarge
    ImplementLargeFrom = 3

    # Plan-step routing (story points): SP >= threshold → the issue is an epic and
    # the Plan step decomposes it into child issues (Lean PRD synthesis, Plan.ps1)
    # instead of writing a single implementation-plan section. 13 = "large multi-
    # area", 21 = "epic requiring human collaboration" on the refine Fibonacci scale.
    DecomposeThreshold = 13

    # Turn budget — implement with no estimate. The budget for each estimate is a
    # column of $EstimatePoints, the one estimate table (Get-ImplementMaxTurns).
    MaxTurns_Implement_Unknown = 60

    # Turn budgets — other phases (flat). Refine's questioning budget is
    # MaxTurns_Refine in $EngineConfig (lib/EngineConfig.ps1).
    MaxTurns_Architect     = 40   # architect's placement reads both Module Maps, src/ and the orchestrator: the same repository as plan
    MaxTurns_Plan          = 40   # the plan reads the Module Map and the files it changes: the same repository as refine
    MaxTurns_Review        = 30   # read-only: inspect code + signal history, no writes; formula base
    MaxTurns_Review_Cap    = 90   # ceiling for the per-PR scaled formula (base + changed files)

    # Governance files, the fixed list: a PR touching any of these is held for the owner's
    # merge (human:approval) in every merge mode (lib/MergeRules.ps1) — the agent's own
    # review cannot be the last word on the rules it is bound by. Matched with -like against
    # the PR's paths. Setup writes a code owner for each, and the checks require one.
    # The approved documentation sites are among them: the list sets what the agents
    # may reach.
    GovernancePaths = @(
        'AGENTS.md', 'CLAUDE.md', 'TEMPLATE.md', 'SECURITY.md', '.github/CODEOWNERS',
        '.github/allowed-web-domains.txt', '.github/audit-accepted.txt', '.github/orchestrator.conf',
        '.github/workflows/*', '.github/orchestrator/*', '.github/checks/*',
        '.agents/skills/*', '.claude/*', '.mcp.json'
    )

    # The project's own knowledge, which most features update: held in the merge modes
    # `controlled` and `manual`, merged without the owner in `auto`. Matched like GovernancePaths.
    ControlledPaths = @('CONTEXT.md', '.out-of-scope.md', 'docs/adr/*')

    # The orchestrator's workflow, by file name: every dispatch (gh workflow run, the
    # drain's included — Complete-ImplementRun) and every read of its runs (the liveness
    # check, Test-OrchestratorBusy, and the cancelled-run signal) take it from here.
    OrchestratorWorkflow = 'orchestrator.yml'

    # The template's CI workflow, by file name: the read of the template version to take
    # (Read-TemplateVersion) asks for its push runs on the template's default branch, and
    # only a commit one of them passed on is taken.
    TemplateCiWorkflow = 'ci.yml'

    # The version a new project starts at, written once by setup's claim whatever the
    # template's own version is (#690).
    ProjectStartVersion = '0.1.0'

    # Required checks: the ci.yml job names branch protection requires
    # (.github/orchestrator/protect.ps1) and ship waits for on the commit it pushed — every
    # one must pass (or be skipped while nothing else failed) on that exact commit
    # before ship merges or calls the PR green (#373). The one place these names are
    # written; tests/repository/test_ci_workflow.py ties each to a job of ci.yml. Every
    # .github/checks/check-*.ps1 runs inside the `checks` job, so a check has no
    # name of its own here.
    RequiredChecks = @('lint', 'typecheck', 'test', 'audit', 'checks', 'eval')

    # The required source of every RequiredChecks name: GitHub Actions' app id on
    # github.com. Branch protection (protect.ps1) counts a required check only when this
    # app reports it, so no other app or commit status can satisfy it (#507).
    RequiredChecksAppId = 15368

    # Writable paths: what the agent may change *and have merged automatically* in the merge
    # mode `controlled`. This is a classifier, not a bar on writing (#285) — a change outside
    # it is committed like any other, and ship then holds the PR at human:approval with the
    # files and their diffstat named, for the owner to merge or reject. `auto` does not read
    # it, and `manual` holds every PR (lib/MergeRules.ps1).
    #
    # An empty list is fail-safe, not fatal: with no allowlist every path is a proposal. The
    # one absolute bar is the secrets denylist in Get-PathClass (its Denied flag), which
    # Invoke-CommitAndPR never stages.
    # Matched with -like against changed relative paths (same operator as GovernancePaths).
    WritablePaths = @(
        'src/*', 'tests/*', 'docs/*', 'pyproject.toml', 'uv.lock'
    )

    # Trusted authors: the orchestrator acts only on issues opened by these GitHub author
    # associations, or by its own GitHub App (#312, Test-TrustedAuthor). A public repo's
    # stranger must never reach refine or implement — not through the workflow trigger,
    # the backfill, nor an owner comment on their issue. orchestrator.yml's jobs check the same list.
    TrustedAuthors = @('OWNER', 'MEMBER', 'COLLABORATOR')

    # The orchestrator's secrets, by name: the one list (SECURITY.md § Secrets). Add-Comment
    # hides the value of every one in every comment, and check-token-scope keeps every one
    # out of the workflow-level env and installer steps. Stored: an Actions secret the
    # project must hold, named by start.ps1 when the new repository cannot read it; GH_TOKEN
    # is not stored — each job fills it from the App's token step, and check-token-scope
    # fails a workflow that reads it from the secrets. Step: the one action a stored secret
    # may reach (check-token-scope fails it anywhere else). Optional: a project may do
    # without it, so it is not one every project must hold. Withheld: never in the
    # environment of code an agent runs or wrote (Invoke-WithoutWithheldSecrets,
    # lib/Util.ps1); check-token-scope allows it only in the env of a run step of
    # orchestrator.yml. Read through Get-OrchestratorSecretNames.
    Secrets = @(
        @{ Name = 'GH_TOKEN';                Stored = $false; Optional = $false; Withheld = $false; Step = '' }
        @{ Name = 'CLAUDE_CODE_OAUTH_TOKEN'; Stored = $true;  Optional = $false; Withheld = $false; Step = '' }
        @{ Name = 'GH_APP_PRIVATE_KEY';      Stored = $true;  Optional = $false; Withheld = $false; Step = 'actions/create-github-app-token' }
        @{ Name = $BoardTokenSecret;         Stored = $true;  Optional = $true;  Withheld = $true;  Step = '' }
    )

    # The Actions variable that holds the orchestrator's GitHub App client id (SECURITY.md
    # § GitHub App): the token step reads it, and start.ps1 names it when a new repository
    # cannot read it. Read through Get-OrchestratorVariableNames.
    AppClientIdVariable = 'GH_APP_CLIENT_ID'

    # The optional Actions variable that names the same App by its slug, for the orchestrator
    # run by hand alone: a workflow takes the slug from its own sign-in.
    AppSlugVariable = 'GH_APP_SLUG'

    # start.ps1: GitHub creates a repository from a template asynchronously, so the
    # Command waits this long in total, asking this often, for its default branch.
    NewRepositoryTimeoutSeconds = 60
    NewRepositoryPollSeconds    = 2

    # The review's comparison with the old code (lib/ReviewEvidence.ps1): how long the
    # changed application tests may run on the default branch's source.
    OldCodeTestTimeoutSeconds = 300

    # Orchestrator behaviour
    MaxRetries = 3    # failed attempts per round (implement, review, CI, refine) before agent:failed

    # Reconciliation (the hourly check, lib/Reconcile.ps1). An agent-held label
    # claims work in progress; when nothing has touched the issue for this long,
    # no runner is doing that work and the state is stale. Must stay comfortably
    # above the longest silent stretch of a live run — a complex-tier implement can go a
    # while between its `·` progress comments — or the hourly check re-enters live work.
    StuckAfterMinutes = 90

    # How many times one issue may be re-entered at the same label before the
    # hourly check stops and hands it to the owner on agent:failed. Prevents a
    # permanently broken issue from being re-dispatched every hour forever.
    MaxReconcile = 2

    # Usage-limit pause (lib/Util.ps1): the longest a run waits after the model's
    # usage allowance is spent, whatever reset time the CLI reports.
    MaxPauseHours = 5

    # Ship's wait for RequiredChecks on the commit it pushed (stages/Ship.ps1): how
    # long it waits in total, and how often it asks.
    RequiredChecksTimeoutSeconds = 900
    RequiredChecksPollSeconds    = 10
}

# The orchestrator's secrets, by name (Secrets): never a value. -Stored: only the ones every
# project must hold as Actions secrets. -Optional: only the ones a project may do without.
# -Withheld: only the ones kept from agent-run code. -Rows: the rows themselves,
# { Name; Stored; Optional; Withheld; Step }.
function Get-OrchestratorSecretNames {
    param([switch]$Stored, [switch]$Optional, [switch]$Withheld, [switch]$Rows)
    $secrets = @($OrchestratorConfig.Secrets | ForEach-Object { [pscustomobject]$_ } | Where-Object {
        (-not $Stored -or ($_.Stored -and -not $_.Optional)) -and (-not $Optional -or $_.Optional) -and (-not $Withheld -or $_.Withheld)
    })
    if ($Rows) { return $secrets }
    return @($secrets | ForEach-Object { $_.Name })
}

# The Actions variables a project must hold that setup does not write: the App's client id.
function Get-OrchestratorVariableNames {
    return @($OrchestratorConfig.AppClientIdVariable)
}

# ── The agent write allowlist ─────────────────────────────────────────────────
# The paths that $OrchestratorConfig.WritablePaths does not cover: the one definition of
# "this path is outside the agent write allowlist", read through Get-PathClass. What that
# means for the merge depends on the merge mode (Get-PathHold, lib/MergeRules.ps1).
#
# An empty or missing allowlist returns every path, which is the fail-safe direction.
function Get-UnwritablePaths {
    param([string[]]$Paths)
    $writable = @($OrchestratorConfig.WritablePaths)
    return @($Paths | Where-Object {
        $p = "$_".Trim()
        $p -and @($writable | Where-Object { $p -like $_ }).Count -eq 0
    })
}

# What one changed path is, a pure decision over the settings — the one definition of
# each part: Governance (it matches GovernancePaths), Proposal (it is outside WritablePaths,
# Get-UnwritablePaths), Denied (the secrets denylist: the commit step never stages it) and
# Backlog (the retired ISSUES.md: the commit step reverts an implement run's change to it,
# #536). Which of them ship holds is Get-PathHold's answer (lib/MergeRules.ps1). The denylist
# is read on the leaf: .env, .env.* (but .env.example, the settings example), *.key, *.pem,
# *.pfx always; *secret* and *credential* unless it is a .md — a document named after
# secrets is not a secret.
function Get-PathClass {
    param([Parameter(Mandatory)][string]$Path)
    $leaf = Split-Path $Path -Leaf
    $denied = ($leaf -ne '.env.example' -and @(@('.env', '.env.*', '*.key', '*.pem', '*.pfx') | Where-Object { $leaf -like $_ }).Count -gt 0) -or
              ($leaf -notlike '*.md' -and @(@('*secret*', '*credential*') | Where-Object { $leaf -like $_ }).Count -gt 0)
    return [pscustomobject]@{
        Governance = @($OrchestratorConfig.GovernancePaths | Where-Object { $Path -like $_ }).Count -gt 0
        Proposal   = @(Get-UnwritablePaths -Paths $Path).Count -gt 0
        Denied     = $denied
        Backlog    = $Path -eq 'ISSUES.md'
    }
}

# ── The board's settings (env, read when used) ────────────────────────────────
# The GitHub Project the issues move on: written by setup.ps1 to the
# repository's Actions variables, which orchestrator.yml passes and orchestrator.ps1 run by
# hand reads (Select-HandRunSettings). Read from the process environment each time
# they are used, never frozen when this file loads — so a setting made after the
# import counts, and a test that states a board gets it without re-importing.
# The lane option ids are read the same way (Get-LaneOptionId, lib/GitHub.ps1).
function Get-BoardSettings {
    return [pscustomobject]@{
        ProjectNumber   = Get-EnvInt 'KANBAN_PROJECT_NUMBER' -Default 0
        ProjectOwner    = Get-ProjectOwner -Configured $env:KANBAN_PROJECT_OWNER -RepositoryOwner $env:GITHUB_REPOSITORY_OWNER
        StatusFieldId   = "$env:KANBAN_STATUS_FIELD_ID"
        EstimateFieldId = "$env:KANBAN_ESTIMATE_FIELD_ID"
        PriorityFieldId = "$env:KANBAN_PRIORITY_FIELD_ID"
    }
}

# Whether a board is configured: the one test every board operation reads. Without one they
# do nothing and warn of nothing; a configured board that fails keeps its warnings.
function Test-BoardConfigured {
    return (Get-BoardSettings).ProjectNumber -gt 0
}

# The board's owner (a decision): the configured one, unless it is unset or @me — gh
# project does not resolve @me in GHA context, so the repository's owner stands in, and
# @me only when that is unset too.
function Get-ProjectOwner {
    param([string]$Configured, [string]$RepositoryOwner)
    if ($Configured -and $Configured -ne '@me') { return $Configured }
    if ($RepositoryOwner) { return $RepositoryOwner }
    return '@me'
}

# Pure: which board a repository's Actions variables name, from the values of its
# KANBAN_PROJECT_NUMBER and KANBAN_PROJECT_OWNER — the one 'both or neither' rule setup.ps1
# and start.ps1 share. Verdict:
# 'owner-only' or 'number-only' (one without the other: stop), 'use' (both). With neither,
# the repository owner's account type (-OwnerType, Get-OwnerType) decides: 'create' for an
# organization, 'none' for a user account, 'unknown' for any other answer, '' included.
function Resolve-BoardChoice {
    param([string]$NumberSetting = '', [string]$OwnerSetting = '', [string]$OwnerType = '')
    $number = if ($NumberSetting) { [int]$NumberSetting } else { 0 }
    $owner  = if ($OwnerSetting)  { $OwnerSetting }       else { '' }
    $verdict = if ($number -eq 0 -and $owner) { 'owner-only' }
        elseif ($number -ne 0 -and -not $owner) { 'number-only' }
        elseif ($number -ne 0) { 'use' }
        elseif ($OwnerType -eq 'Organization') { 'create' }
        elseif ($OwnerType -eq 'User') { 'none' }
        else { 'unknown' }
    return [pscustomobject]@{ Verdict = $verdict; Number = $number; Owner = $owner }
}

# Pure: the board a -Board value names, the one parser setup.ps1 and start.ps1 share —
# { Owner; Number; Argument; Problem }. The form is <owner>/<number>: an account's login or
# @me, and a whole number above 0. Argument is the value as a shell takes it: PowerShell reads
# a bare @me as something else, so that one is quoted. Problem is why the value is malformed,
# '' when it is not.
function ConvertFrom-BoardText {
    param([AllowEmptyString()][string]$Text = '')
    $number = 0
    if ($Text -match '\A(@me|[A-Za-z0-9][A-Za-z0-9_-]*)/([0-9]+)\z' -and [int]::TryParse($Matches[2], [ref]$number) -and $number -gt 0) {
        $owner = $Matches[1]
        $shown = if ($owner -eq '@me') { "'$owner/$number'" } else { "$owner/$number" }
        return [pscustomobject]@{ Owner = $owner; Number = $number; Argument = $shown; Problem = '' }
    }
    return [pscustomobject]@{ Owner = ''; Number = 0; Argument = ''; Problem = "-Board '$Text' is not <owner>/<number>, such as acme-org/5" }
}

$KanbanStopWords = @(
    'a','an','the','and','or','for','to','of','in','on','at','with','via','by','from',
    'fix','feat','add','update','remove'
)

# ── The state machine — one row per state label ────────────────────────────
# The single table behind every state question. An issue carries exactly one of
# these labels (#225), and this is the only place that says what each one
# means:
#
#   LaneName         the board column the label implies. Set-AgentState reads it —
#                    it used to carry two parallel switch statements over the same
#                    label set, which is two copies of one mapping. The column's
#                    board option id is NOT here: those come from repository
#                    variables and must be read when the transition runs, not frozen
#                    when this file loads (Get-LaneOptionId in lib/GitHub.ps1).
#   Holder           who owes the next move while the label is set:
#                      agent — the orchestrator owes progress, so a state that has gone
#                              quiet is stale and the hourly check may re-enter it
#                      human — a person owes the move; reconciliation never touches it
#                      none  — terminal; nothing is owed
#   Recovery         what re-entry means for an agent-held state that has stalled
#                    (Invoke-Reconciliation):
#                      implement — the label is already the go signal; dispatch the
#                                  implement job, which nothing is currently running
#                      restart   — re-enter from the carrier's stage (Restart-Issue)
#                      resume    — the time-gated usage-limit path (Resume-PausedIssues)
#                      children  — never re-entered; the recovery pass closes the issue
#                                  once every child in the carrier is closed
#                                  (Close-SplitParent)
#                      none      — never re-entered
#   AllowedFrom      the set of state labels (or $null for "no state label")
#                    that may transition INTO this state. Set-AgentState throws when
#                    the current label is absent from this list — strict enforcement
#                    so callers never reach an invalid transition silently. Setting
#                    the label the issue already carries is no transition and is never
#                    listed. Only transitions on the designed path are listed, and
#                    each one is exercised by a journey or table
#                    (tests/journeys/StateMachine.Tests.ps1).
#   OnComment        routing action for the central comment router
#                    (Invoke-Orchestration -From comment):
#                      refine  — judge the owner's reply against open questions
#                      retry   — restart the failed stage (Restart-Issue)
#                      revise  — revision cycle on the existing branch + PR
#                      ack     — post "· comment noted", no further action
#                      ''      — skip (terminal or in-flight states)
#   StartsRun        the run that may start on an issue carrying the label — the one
#                    rule the orchestrator asks at its door (Test-RunMayStart), before it
#                    asks the engine, takes the lock or sets a label:
#                      refine    — a refine run starts
#                      implement — an implement run starts
#                      restart   — a refine run does not start; it re-enters the issue
#                                  through Restart-Issue, once (Restart-FailedIssue)
#                      ''        — no run starts; a run that finds it stops, changing nothing
#                    An issue with no state label starts $UnlabelledStartsRun.
#   Color            the label's colour on GitHub, six hex digits without '#'
#   Description      the label's description on GitHub. setup.ps1 creates every state
#                    label from these two (Get-StateLabelTable) and writes none itself.
#
# Adding a state means adding one row. Nothing else in the module may switch on a
# label; a second mapping is how #252, #266 and #275 each shipped the same bug.
$StateLabels = [ordered]@{
    'agent:refining' = @{
        LaneName    = 'Backlog'
        Holder      = 'agent'
        Recovery    = 'restart'
        AllowedFrom = @($null, 'human:decision', 'human:approval')
        OnComment   = 'refine'
        StartsRun   = 'refine'
        Color       = 'bfd4f2'
        Description = 'Refine, architect and plan are running'
    }
    'agent:backlog' = @{
        LaneName    = 'Backlog'
        Holder      = 'agent'
        Recovery    = 'implement'
        AllowedFrom = @($null, 'human:approval', 'human:decision', 'agent:failed', 'agent:implementing', 'agent:reviewing', 'agent:paused', 'agent:refining')
        OnComment   = 'ack'
        StartsRun   = 'implement'
        Color       = '0075ca'
        Description = 'Refined, architected, planned — implementation starts automatically'
    }
    'agent:implementing' = @{
        LaneName    = 'Implementing'
        Holder      = 'agent'
        Recovery    = 'restart'
        AllowedFrom = @('agent:backlog', 'agent:reviewing')
        OnComment   = 'ack'
        StartsRun   = 'implement'
        Color       = 'e4e669'
        Description = 'Implement stage in progress'
    }
    'agent:reviewing' = @{
        LaneName    = 'Review'
        Holder      = 'agent'
        Recovery    = 'restart'
        AllowedFrom = @('agent:implementing')
        OnComment   = 'ack'
        StartsRun   = ''
        Color       = '969696'
        Description = 'Review stage in progress'
    }
    'agent:paused' = @{
        LaneName    = 'Backlog'
        Holder      = 'agent'
        Recovery    = 'resume'
        AllowedFrom = @($null, 'agent:backlog', 'agent:implementing', 'agent:reviewing', 'human:decision', 'human:approval', 'agent:failed', 'agent:refining')
        OnComment   = 'ack'
        StartsRun   = ''
        Color       = 'fbca04'
        Description = 'Paused on the Claude usage limit — resumes automatically (max 5 h)'
    }
    # A parent the plan stage split into child issues (#523): its children are refined
    # and built, the parent never is. Reached only from the refine run that split it; it
    # has no route to agent:backlog, and an owner comment starts nothing. The recovery
    # pass closes it once every child in its carrier's `children` is closed, as closed
    # without a merge (Close-WithoutMerge, #522): no state label, the Shipped lane.
    # Like every label, it leaves for agent:shipped or agent:failed when the owner merges or
    # closes a feature-branch PR of the issue (Complete-HeldPR); a retry from agent:failed
    # re-runs refine, whose plan finds the children and ends at agent:split again.
    'agent:split' = @{
        LaneName    = 'Backlog'
        Holder      = 'none'
        Recovery    = 'children'
        AllowedFrom = @('agent:refining')
        OnComment   = 'ack'
        StartsRun   = ''
        Color       = 'c5def5'
        Description = 'Split into child issues — closes when the last child closes'
    }
    # The owner may merge or close a feature-branch PR whatever label its issue carries
    # (Complete-HeldPR, #429): agent:shipped is reached from every label and from none,
    # and agent:failed (closed without merging) likewise. agent:shipped alone means a
    # merged PR: an issue closed without one carries no state label at all, rests in the
    # Shipped lane and has one 🤖⏹ Closed without a merge note (Complete-ClosedIssue, #522)
    # — a clear of the labels, not a state of this table.
    'agent:shipped' = @{
        LaneName    = 'Shipped'
        Holder      = 'none'
        Recovery    = 'none'
        AllowedFrom = @($null, 'agent:backlog', 'agent:refining', 'agent:implementing', 'agent:reviewing', 'human:decision', 'human:approval', 'agent:paused', 'agent:failed', 'agent:split')
        OnComment   = ''
        StartsRun   = ''
        Color       = '0e8a16'
        Description = 'Shipped — PR merged and issue closed'
    }
    'agent:failed' = @{
        LaneName    = 'Backlog'
        Holder      = 'human'
        Recovery    = 'none'
        AllowedFrom = @($null, 'human:decision', 'agent:backlog', 'agent:implementing', 'agent:reviewing', 'human:approval', 'agent:refining', 'agent:paused', 'agent:split')
        OnComment   = 'retry'
        StartsRun   = 'restart'
        Color       = 'd73a4a'
        Description = 'A stage errored unrecoverably — see failed_at in the issue body'
    }
    'human:decision' = @{
        LaneName    = 'Backlog'
        Holder      = 'human'
        Recovery    = 'none'
        AllowedFrom = @($null, 'agent:failed', 'agent:refining')
        OnComment   = 'refine'
        StartsRun   = 'refine'
        Color       = 'd4c5f9'
        Description = 'Waiting on your answers — reply to the questions in a comment'
    }
    'human:approval' = @{
        LaneName    = 'Review'
        Holder      = 'human'
        Recovery    = 'none'
        AllowedFrom = @('agent:implementing', 'agent:reviewing')
        OnComment   = 'revise'
        StartsRun   = 'refine'
        Color       = 'd4c5f9'
        Description = 'Green PR waiting for your merge — the merge mode, a protected change, or your own hold'
    }
}

# The run an issue with no state label starts: a new issue is refined first.
$UnlabelledStartsRun = 'refine'

# ── The lanes — one variable per board column ──────────────────────────────
# Each LaneName of $StateLabels, in board order, and the KANBAN_* variable that holds
# its Status option id (the names are deliberately retained: KANBAN_OPT_MERGED is the
# Shipped lane). setup.ps1 maps the board's Status options by these names and writes
# the ids under these variables; Get-LaneOptionId (lib/GitHub.ps1) reads them back.
$LaneVariables = [ordered]@{
    Backlog      = 'KANBAN_OPT_BACKLOG'
    Implementing = 'KANBAN_OPT_IMPLEMENTING'
    Review       = 'KANBAN_OPT_REVIEW'
    Shipped      = 'KANBAN_OPT_MERGED'
}
$_laneNames = @($StateLabels.Values.LaneName | Sort-Object -Unique)
if (Compare-Object $_laneNames @($LaneVariables.Keys | Sort-Object)) {
    throw "`$LaneVariables (lib/Config.ps1) names the lanes $(@($LaneVariables.Keys) -join ', '), and the LaneName values of `$StateLabels are $($_laneNames -join ', ') — give every lane one variable."
}
Remove-Variable _laneNames

# The lanes and their variables, read by setup.ps1: a copy, so a caller cannot change them.
function Get-LaneVariables {
    $copy = [ordered]@{}
    foreach ($lane in $LaneVariables.Keys) { $copy[$lane] = $LaneVariables[$lane] }
    return $copy
}

# ── The issue attribute scales — the one definition of each ────────────────
# Priority, highest first: the Priority field setup creates and the list refine
# offers and sets on the board for every issue, plan's child issues included. A
# board option off this scale (an old P0) is never offered, set or read; its
# KANBAN_PRIORITY_OPT_<value> variable holds the board's option id.
$PriorityScale = @('P1', 'P2', 'P3', 'P4')

# Estimate, in story points (Fibonacci), smallest first — the one estimate table. One
# row per value: what it means (the guide refine's call gives the model, which has no
# tools to read this file) and implement's turn budget for it (Get-ImplementMaxTurns).
# $EstimateScale, the values alone, is read from it: the Estimate field setup creates,
# the values refine may assign on the board, and plan's DecomposeThreshold is one of
# them. The orchestrator guide's § Estimate and priority explains both scales.
$EstimatePoints = @(
    [pscustomobject]@{ Points = 1;  Meaning = 'trivial single-file';                MaxTurns = 60 }
    [pscustomobject]@{ Points = 2;  Meaning = 'small bounded';                      MaxTurns = 70 }
    [pscustomobject]@{ Points = 3;  Meaning = 'moderate multi-file';                MaxTurns = 80 }
    [pscustomobject]@{ Points = 5;  Meaning = 'clear multi-component';              MaxTurns = 100 }
    [pscustomobject]@{ Points = 8;  Meaning = 'complex architectural';              MaxTurns = 130 }
    [pscustomobject]@{ Points = 13; Meaning = 'large multi-area';                   MaxTurns = 160 }
    [pscustomobject]@{ Points = 21; Meaning = 'epic requiring human collaboration'; MaxTurns = 200 }
)
$EstimateScale = @($EstimatePoints | ForEach-Object { $_.Points })

# The scales, read by setup.ps1: a copy each call, so a caller cannot change them.
function Get-PriorityScale { return @($PriorityScale) }
function Get-EstimateScale { return @($EstimateScale) }

# Pure: the one list of the board variables — every Actions variable setup.ps1 can write for a
# board: its number and owner, and the ids of its project, fields, lanes and scale options.
function Get-BoardVariableNames {
    return @('KANBAN_PROJECT_NUMBER', 'KANBAN_PROJECT_OWNER', 'KANBAN_PROJECT_ID', 'KANBAN_STATUS_FIELD_ID') +
        @($LaneVariables.Values) + @('KANBAN_ESTIMATE_FIELD_ID', 'KANBAN_PRIORITY_FIELD_ID') +
        @(Get-PriorityScale | ForEach-Object { "KANBAN_PRIORITY_OPT_$_" })
}

# Pure: the settings the orchestrator run by hand takes from the Actions variables its
# repository can read (-Variables: name → value) — { Values; Unset }: each name with a value, in
# the order of the list, and the names without one. The list is the board variables
# (Get-BoardVariableNames) and the App's slug.
function Select-HandRunSettings {
    param([System.Collections.IDictionary]$Variables = @{})
    $names = @(Get-BoardVariableNames) + @($OrchestratorConfig.AppSlugVariable)
    $values = [ordered]@{}
    foreach ($name in $names) { if ("$($Variables[$name])".Trim()) { $values[$name] = "$($Variables[$name])" } }
    return [pscustomobject]@{ Values = $values; Unset = @($names | Where-Object { -not $values.Contains($_) }) }
}

# Every state label with its colour and description, in table order — what setup.ps1
# creates on GitHub. Only these three fields leave the module; the transitions stay in it.
function Get-StateLabelTable {
    return @(foreach ($name in $StateLabels.Keys) {
        [pscustomobject]@{ Name = $name; Color = $StateLabels[$name].Color; Description = $StateLabels[$name].Description }
    })
}

# May this run start on the issue? Asked by the orchestrator at its door. Reads the
# issue's state label over REST and answers from StartsRun in $StateLabels
# only; changes nothing and calls no engine.
#   Allowed  the run may start
#   Label    the state label read ($null for none)
#   ReEntry  a refine run that finds this label re-enters the issue instead
#            (StartsRun 'restart') — Restart-FailedIssue
#   Closed   a refine run found the issue closed: it starts nothing and re-enters
#            nothing, whatever the label (#430)
function Test-RunMayStart {
    param([Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][ValidateSet('refine', 'implement')][string]$Run)
    $labels = @(Get-IssueLabel -IssueNumber $IssueNumber)
    # A closed issue is never refined, and never re-entered from agent:failed: the
    # re-entry would set agent:backlog on it and start the implement job (#430). The
    # state is read over REST, like the labels, and only for a refine run — through the
    # shared reader (Read-Issue), so a read that still fails after its retries throws
    # read_failed and never reads as an open issue (#645).
    $state = ''
    if ($Run -eq 'refine') {
        $state = (Read-Issue -IssueNumber $IssueNumber -What 'start rule').state
    }
    return Get-RunStartAnswer -Labels $labels -Run $Run -State $state
}

# The answer Test-RunMayStart gives (a decision), from the issue's labels and, for a
# refine run, its state as read ('' when not read). An issue carries one state label;
# the first in table order decides a transient double label.
function Get-RunStartAnswer {
    param([string[]]$Labels, [Parameter(Mandatory)][string]$Run, [string]$State = '')
    $label  = @($StateLabels.Keys | Where-Object { $Labels -contains $_ }) | Select-Object -First 1
    $starts = if ($label) { $StateLabels[$label].StartsRun } else { $UnlabelledStartsRun }
    $closed = $Run -eq 'refine' -and "$State".Trim() -eq 'closed'
    return [pscustomobject]@{
        Allowed = $starts -eq $Run -and -not $closed
        Label   = $label
        ReEntry = $Run -eq 'refine' -and $starts -eq 'restart' -and -not $closed
        Closed  = $closed
    }
}

# The state labels a run may start from: every label whose StartsRun is that run,
# in table order. Read from $StateLabels only, with no gh call — the hand-run
# implement picker (.github/orchestrator/orchestrator.ps1) lists the open issues that
# carry one, and the orchestrator still asks Test-RunMayStart at its door.
function Get-RunStartLabels {
    param([Parameter(Mandatory)][ValidateSet('refine', 'implement')][string]$Run)
    return @($StateLabels.Keys | Where-Object { $StateLabels[$_].StartsRun -eq $Run })
}

# ── How a stage ended — the stage outcomes (#430) ─────────────────────────────
# The one list of the ways a stage can end, and what the orchestrator does after each.
# A stage reports one of these names and never decides what follows; the
# orchestrator's door, its refine → architect → plan loop and its implement → review →
# ship loop read what follows from here, and from nothing else — never from the
# wording of an error.
#
#   Follows  what the orchestrator does next:
#              next   the next stage; after ship the round is over (merged or held)
#              close  close the issue without a pull request, as closed without a merge
#                     (Close-WithoutMerge: no state label, Shipped lane); attempts reset.
#                     Implement's no_change (already implemented), and plan's closed —
#                     the owner chose fold or drop for an epic's dedupe question, carried
#                     on the result as CloseReason, DuplicateOf and Note (#564)
#              split  the plan split the issue into child issues: the refine run ends at
#                     agent:split, never agent:backlog — the children are built, the
#                     issue itself never is
#              stop   one 🤖⏹ Stopped line — no label, no attempt
#              pause  agent:paused until the engine's resume time — no attempt and no
#                     🤖❌ comment (Suspend-ForUsageLimit)
#              fail   the round ends on agent:failed at once, no retry
#              retry  an attempt is counted; a retry within MaxRetries
#              again  implement runs once more on the same pull request — no attempt, no
#                     failure recorded, no 🤖🔁 comment
#              rethrow  the run ends red as it is: no label, no attempt, no 🤖❌ comment —
#                     a GitHub read that failed after its retries (read_failed, #635), or
#                     a body write, label write or required comment that did
#                     (write_failed, #645), or an owner's reply the engine gave no checked
#                     answer on (unchecked_reply, #655); the hourly pass or the next event
#                     re-enters the issue
#   Advice   for 'fail': what the orchestrator's 🤖❌ comment tells the owner to do. None
#            when the stage writes its own message to the owner (OwnerMessage on the
#            stop), which the agent:failed hand-over posts instead.
#
# A normal return carries the name on the returned object (.Outcome); an abnormal
# end raises it with Stop-Stage, on the error's Data — Outcome, AttemptRecorded (the
# stage already wrote the attempt to the carrier), ResumeAt (usage_limit),
# BeforeAgent and OwnerMessage. An error without Data.Outcome is 'failed', not recorded.
#
# BeforeAgent qualifies a 'failed' ending, with no outcome name of its own (#565): the
# stage failed before its engine call started (Stop-Stage -BeforeAgent, or a caught
# error marked with Set-BeforeAgent). An unmarked error counts as after the agent. The
# attempt loops ask Get-RepeatDecision whether such a failure repeated the attempt
# before it; a repeat ends the round at once on agent:failed (Stop-RepeatedRound).
$StageOutcomes = [ordered]@{
    done        = @{ Follows = 'next' }
    # Plan held an epic on its dedupe question, or on a question still open before the
    # split (#667): the refine run's readiness gate fails on the open question and asks
    # the owner (human:decision) — never a build.
    held        = @{ Follows = 'next' }
    no_change   = @{ Follows = 'close' }
    closed      = @{ Follows = 'close' }
    split       = @{ Follows = 'split' }
    shipped    = @{ Follows = 'stop' }
    usage_limit = @{ Follows = 'pause' }
    turns_spent = @{ Follows = 'fail'
                     Advice  = 'To unblock: raise ``MaxTurns_Review_Cap`` in ``.github/orchestrator/lib/Config.ps1``, or split the PR into fewer changed files.' }
    blocked     = @{ Follows = 'fail' }
    # A GitHub read (Invoke-GhRead) still failed after Invoke-GhRetry: nothing was read,
    # so nothing is decided — no label changes and the run ends red (#635).
    read_failed = @{ Follows = 'rethrow' }
    # A body write or a comment that asks the owner something (Invoke-GhWrite) still failed
    # after Invoke-GhRetry: nothing was saved or asked, so it ends exactly as read_failed (#645).
    write_failed = @{ Follows = 'rethrow' }
    # The answer check got no checked answer from the engine on the owner's reply (#655):
    # nothing was judged, so no comment asks the owner to write again. The run ends red at
    # agent:refining, where the recovery pass restarts it (up to MaxReconcile, then
    # agent:failed with a message); a new owner comment starts it at once.
    unchecked_reply = @{ Follows = 'rethrow' }
    # A proven approval whose small findings are fixed before the merge (#752), at most once
    # per pull request.
    extra_round = @{ Follows = 'again' }
    failed      = @{ Follows = 'retry' }
}

# Ends a stage abnormally with -Outcome, a name from $StageOutcomes. -Message is for
# people (logs, comments, the attempt's reason); no code reads it to decide.
# -OwnerMessage is the stage's own comment to the owner for a 'fail' ending, posted by
# the agent:failed hand-over in place of the Advice comment.
function Stop-Stage {
    param(
        [Parameter(Mandatory)][string]$Outcome,
        [Parameter(Mandatory)][string]$Message,
        [switch]$AttemptRecorded,
        $ResumeAt = $null,
        [switch]$BeforeAgent,
        [string]$OwnerMessage = ''
    )
    if (-not $StageOutcomes.Contains($Outcome)) {
        throw "Stop-Stage: '$Outcome' is not a stage outcome — the list is `$StageOutcomes in lib/Config.ps1."
    }
    $ex = [System.Exception]::new($Message)
    $ex.Data['Outcome']         = $Outcome
    $ex.Data['AttemptRecorded'] = [bool]$AttemptRecorded
    $ex.Data['ResumeAt']        = $ResumeAt
    $ex.Data['BeforeAgent']     = [bool]$BeforeAgent
    $ex.Data['OwnerMessage']    = $OwnerMessage
    throw $ex
}

# Marks a caught error -ErrorRecord as raised before the stage's engine call started,
# for the caller to rethrow (`catch { Set-BeforeAgent -ErrorRecord $_; throw }`). An
# error that already names its outcome (shipped, usage_limit, …) keeps it and only gains
# BeforeAgent; any other becomes 'failed', not recorded. The message is unchanged.
function Set-BeforeAgent {
    param([Parameter(Mandatory)]$ErrorRecord)
    $ex = if ($ErrorRecord -is [System.Management.Automation.ErrorRecord]) { $ErrorRecord.Exception } else { $ErrorRecord }
    for ($e = $ex; $e; $e = $e.InnerException) {
        if ($e.Data -and $e.Data.Contains('Outcome')) {
            $e.Data['BeforeAgent'] = $true
            return
        }
    }
    $ex.Data['Outcome']         = 'failed'
    $ex.Data['AttemptRecorded'] = $false
    $ex.Data['ResumeAt']        = $null
    $ex.Data['BeforeAgent']     = $true
}

# Does a failed attempt end the round at once (a decision)? 'stop' when it failed
# before its agent ran (-BeforeAgent) with the same reason as the attempt before it in
# the same round (-PreviousReason, as the attempt record stores it; '' when there is
# none) — compared in that stored form (Format-AttemptReason), so a retry would only
# fail the same way again. 'retry' otherwise: a failure after the agent keeps every
# attempt of the round.
function Get-RepeatDecision {
    param([bool]$BeforeAgent, [string]$Reason = '', [string]$PreviousReason = '')
    if (-not $BeforeAgent -or -not $PreviousReason) { return 'retry' }
    if ((Format-AttemptReason -Reason $Reason) -ceq $PreviousReason) { return 'stop' }
    return 'retry'
}

# Ends the stage on usage_limit when the engine call -Run met a spent allowance: the
# engine's own Outcome, with the time it said work may resume. Every model call a
# stage makes passes its run through here first.
function Stop-StageOnUsageLimit {
    param([Parameter(Mandatory)]$Run, [Parameter(Mandatory)][string]$Label)
    if ("$($Run.Outcome)" -ne 'usage_limit') { return }
    Stop-Stage -Outcome usage_limit -ResumeAt $Run.ResumeAt -Message "$Label met the engine's usage limit: $($Run.Cause)"
}

# How a stage ended, read from the error it raised (-ErrorRecord) or from the
# outcome name it returned (-Outcome): { Outcome; Follows; Advice; OwnerMessage;
# AttemptRecorded; ResumeAt; BeforeAgent; Reason }. Reason is the error's message, for
# people; BeforeAgent is $false unless the error was marked so; OwnerMessage is '' unless
# the stage wrote one (Stop-Stage -OwnerMessage).
function Get-StageOutcome {
    param($ErrorRecord = $null, [string]$Outcome = '')
    $recorded = $false
    $resumeAt = $null
    $before   = $false
    $reason   = ''
    $owner    = ''
    if ($ErrorRecord) {
        $ex     = if ($ErrorRecord -is [System.Management.Automation.ErrorRecord]) { $ErrorRecord.Exception } else { $ErrorRecord }
        $reason = "$($ex.Message)"
        $Outcome = 'failed'
        # The field may sit on an exception PowerShell wrapped around the stage's own.
        for ($e = $ex; $e; $e = $e.InnerException) {
            if ($e.Data -and $e.Data.Contains('Outcome')) {
                $Outcome  = "$($e.Data['Outcome'])"
                $recorded = [bool]$e.Data['AttemptRecorded']
                $resumeAt = $e.Data['ResumeAt']
                $before   = [bool]$e.Data['BeforeAgent']
                $owner    = "$($e.Data['OwnerMessage'])"
                $reason   = "$($e.Message)"
                break
            }
        }
    }
    if (-not $StageOutcomes.Contains($Outcome)) {
        throw "Get-StageOutcome: '$Outcome' is not a stage outcome — the list is `$StageOutcomes in lib/Config.ps1."
    }
    $entry = $StageOutcomes[$Outcome]
    return [pscustomobject]@{
        Outcome         = $Outcome
        Follows         = $entry.Follows
        Advice          = $entry['Advice']
        OwnerMessage    = $owner
        AttemptRecorded = $recorded
        ResumeAt        = $resumeAt
        BeforeAgent     = $before
        Reason          = $reason
    }
}

# Resolve the repo slug WITHOUT a GraphQL call. `gh repo view` hits the GraphQL
# API, which throttles independently of REST (5000 pts/hr each). When GraphQL is
# exhausted this returned an empty string, silently breaking every downstream
# `gh ... --repo ''` call. Prefer the GHA env var, then the git remote of the target
# folder; fall back to gh repo view only if both are absent, to spare the shared
# GraphQL budget. Read when called: the run context calls it on every read, so a
# Command that points GITHUB_REPOSITORY at another repository (start.ps1) is followed.
function Resolve-RepoSlug {
    $slug = $env:GITHUB_REPOSITORY
    if (-not $slug) {
        $folder = Get-TargetFolder
        $slug = Get-SlugFromRemoteUrl -Url (git -C $folder remote get-url origin 2>$null)
        if (-not $slug) { $slug = Read-GhRepoView -Folder $folder -Field nameWithOwner -Jq '.nameWithOwner' }
    }
    if (-not $slug) {
        throw "Cannot resolve the repository slug: looked in $folder — set GITHUB_REPOSITORY, add a git 'origin' remote, or check 'gh auth status'."
    }
    return "$slug".Trim()
}

# The folder whose repository the run context names: the one a Command stated
# (Set-TargetFolder, TargetFolder.ps1), else the current location, as for a workflow run
# and the hand-run orchestrator. Read on every call, never cached.
function Get-TargetFolder {
    if ($env:KANBAN_TARGET_FOLDER) { return $env:KANBAN_TARGET_FOLDER }
    return (Get-Location).ProviderPath
}

# One field of the repository gh finds from -Folder, '' when it finds none. The last
# resort: one GraphQL call. `gh repo view` has no folder option, so it runs there.
function Read-GhRepoView {
    param([string]$Folder, [string]$Field, [string]$Jq)
    Push-Location -LiteralPath $Folder
    try { $value = gh repo view --json $Field --jq $Jq 2>$null } finally { Pop-Location }
    if ($LASTEXITCODE -ne 0) { return '' }
    return "$value"
}

# The owner/name a git remote URL ends in (a decision), with any .git dropped; '' when
# it names none.
function Get-SlugFromRemoteUrl {
    param([string]$Url)
    if ($Url -match '([^/:]+/[^/]+?)(\.git)?$') { return $Matches[1] }
    return ''
}

# Resolve the default branch WITHOUT a GraphQL call, cheapest first:
#   1. GITHUB_DEFAULT_BRANCH env (set by orchestrator.yml from the GHA event)
#   2. local origin/HEAD symref (written by `git clone`)
#   3. `git ls-remote --symref` (git protocol, NOT the GraphQL API)
#   4. `gh repo view` (last resort, one GraphQL call)
# 2–4 are asked from the target folder. Read when called, like Resolve-RepoSlug.
function Resolve-DefaultBranch {
    $branch = $env:GITHUB_DEFAULT_BRANCH
    $folder = Get-TargetFolder
    if (-not $branch) {
        $symref = git -C $folder symbolic-ref --short refs/remotes/origin/HEAD 2>$null
        if ($LASTEXITCODE -eq 0 -and $symref) {
            $branch = Get-BranchFromOriginHead -SymRef $symref
        }
    }
    if (-not $branch) {
        $branch = Get-HeadBranchFromLsRemote -Lines @(git -C $folder ls-remote --symref origin HEAD 2>$null)
    }
    if (-not $branch) { $branch = Read-GhRepoView -Folder $folder -Field defaultBranchRef -Jq '.defaultBranchRef.name' }
    if (-not $branch) {
        throw "Cannot resolve the default branch: looked in $folder — set GITHUB_DEFAULT_BRANCH, configure an 'origin' remote, or check 'gh auth status'."
    }
    return "$branch".Trim()
}

# The branch the local origin/HEAD symref names (a decision): `origin/main` gives `main`.
function Get-BranchFromOriginHead {
    param([string]$SymRef)
    return ($SymRef -replace '^origin/', '').Trim()
}

# The branch HEAD points at in the lines of `git ls-remote --symref` (a decision); '' when
# no line names it.
function Get-HeadBranchFromLsRemote {
    param([string[]]$Lines)
    $match = $Lines | Select-String 'ref:\s+refs/heads/(\S+)\s+HEAD'
    if ($match) { return @($match)[0].Matches[0].Groups[1].Value }
    return ''
}

# The repository and default branch of the run that imported the module: the stages
# work on that one repository for the whole run. A Command reads the run context.
$KanbanRepo          = Resolve-RepoSlug
$KanbanDefaultBranch = Resolve-DefaultBranch

# ── Run context — single source of truth for this run's key parameters ───────
# Hydrated from environment variables: the ONLY transport stable across &-calls,
# dot-sourcing, nested pwsh and subprocesses. Entry points (orchestrator.yml,
# orchestrator.ps1) set KANBAN_ISSUE; everything downstream reads
# it via Get-OrchestratorContext rather than fragile script-scope variables, which a
# dot-sourced param() block can silently clobber. Add a new per-run key
# in one place here → every script gets it. Built on every call, never cached:
# the environment it is read from is the one source.

# Read an integer from the environment, falling back cleanly (with a logged
# warning) when the variable is missing or not a valid integer.
function Get-EnvInt {
    param([Parameter(Mandatory)][string]$Name, [int]$Default = 0)
    $raw   = [Environment]::GetEnvironmentVariable($Name)
    $value = ConvertTo-EnvInt -Raw $raw -Default $Default
    if ($value.Invalid) {
        Write-Log "  ⚠️ Env $Name='$raw' is not an integer — falling back to $Default." -Color Yellow
    }
    return $value.Value
}

# The integer an environment value holds (a decision): { Value; Invalid }. A missing or
# blank value is -Default; one that is not an integer is -Default too, and Invalid.
function ConvertTo-EnvInt {
    param([string]$Raw, [int]$Default = 0)
    if ([string]::IsNullOrWhiteSpace($Raw)) { return [pscustomobject]@{ Value = $Default; Invalid = $false } }
    $parsed = 0
    if ([int]::TryParse($Raw.Trim(), [ref]$parsed)) { return [pscustomobject]@{ Value = $parsed; Invalid = $false } }
    return [pscustomobject]@{ Value = $Default; Invalid = $true }
}

function Get-OrchestratorContext {
    return [pscustomobject]@{
        IssueNumber    = Get-EnvInt 'KANBAN_ISSUE' -Default 0
        Repo           = Resolve-RepoSlug
        DefaultBranch  = Resolve-DefaultBranch
        ProjectNumber  = (Get-BoardSettings).ProjectNumber
        Runtime        = Get-RuntimeName
        Engine         = $EngineConfig.Engine
        RequiredChecks = @($OrchestratorConfig.RequiredChecks)
        RequiredChecksAppId = $OrchestratorConfig.RequiredChecksAppId
        TemplateCiWorkflow  = $OrchestratorConfig.TemplateCiWorkflow
    }
}

# ── Model + turn-budget selectors ────────────────────────────────────────────
# Each takes the estimate as input; the one reader of an issue's estimate is
# Get-IssueEstimate (lib/GitHub.ps1), which reads the carrier.

# The estimate an object's `estimate` field holds (a decision) — the carrier, or the
# board's field values: the estimate as a whole number, or 0 when there is no object,
# the field is empty or it is not a number.
function Get-EstimateFromFields {
    param($Fields)
    if ($Fields -and $null -ne $Fields.estimate -and "$($Fields.estimate)" -ne '') {
        try { return [int]$Fields.estimate } catch {}
    }
    return 0
}

# Which model does this task run on? The one answer to that question: the task's
# tier from TaskTiers, then that tier's model in the engine's Engines row (both in
# $EngineConfig, lib/EngineConfig.ps1). A
# missing value stops the run with the key to fill — never a fallback model, which
# once ran a mistyped phase on the smallest model without a word.
function Get-TaskModel {
    param(
        [Parameter(Mandatory)][string]$Task,
        [string]$Engine = $EngineConfig.Engine
    )
    $cfg = 'lib/EngineConfig.ps1 $EngineConfig'
    $row = $EngineConfig.Engines[$Engine]
    if (-not $row) {
        throw "Get-TaskModel: task '$Task' runs on engine '$Engine', which has no row — fill Engines.$Engine in $cfg."
    }
    $tier = $EngineConfig.TaskTiers[$Task]
    if (-not $tier) {
        throw "Get-TaskModel: task '$Task' has no tier — fill TaskTiers.$Task in $cfg."
    }
    $model = $row[$tier]
    if (-not $model) {
        throw "Get-TaskModel: task '$Task' is tier '$tier', and engine '$Engine' has no model for it — fill Engines.$Engine.$tier in $cfg."
    }
    return $model
}

# Implement is two tasks, split by the estimate: ImplementLarge from
# ImplementLargeFrom story points up, ImplementSmall below it and with no estimate (0).
function Get-ImplementTask {
    param([int]$Estimate)
    if ($Estimate -ge $OrchestratorConfig.ImplementLargeFrom) { return 'ImplementLarge' }
    return 'ImplementSmall'
}

# The turn budget of the estimate's row in $EstimatePoints; an estimate between two
# rows takes the next one up. No estimate, or one past the largest, takes the unknown budget.
function Get-ImplementMaxTurns {
    param([int]$Estimate)
    if ($Estimate -gt 0) {
        $row = $EstimatePoints | Where-Object { $_.Points -ge $Estimate } | Select-Object -First 1
        if ($row) { return $row.MaxTurns }
    }
    return $OrchestratorConfig.MaxTurns_Implement_Unknown
}
