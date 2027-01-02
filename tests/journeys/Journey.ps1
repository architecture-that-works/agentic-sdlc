#Requires -Version 7.0
<#
    Journey.ps1 — what every journey starts from. Dot-sourced in a journey's BeforeAll.

    Imports the orchestrator module only when it is not loaded yet, so a Pester run
    loads it once, whatever the number of journeys. The import sees a sandbox
    repository name, the default branch `main` and none of the board settings, so
    the module never resolves anything against the real repository; the process
    environment is put back afterwards. The import does read two kinds of file:
    .github/allowed-web-domains.txt (Read-AllowedWebDomains, lib/EngineConfig.ps1) and the stage
    schemas under .agents/skills/ (Read-StageSchemas, the single list). A missing or invalid file
    stops the import, so a test that imports a copy of the module into a sandbox
    (for example ModelTier.Tests.ps1) must make both available next to that copy,
    at the same relative paths.

    Then loads the fakes (tests/fakes/): GitHub, the engine, the repo, and the stand-in
    CLI that the engine adapter's own tables run against.
    Start-Journey gives one journey a fresh set of them, with the fake `gh` in front of the
    CLI (a plain function, until Stop-Journey) and Invoke-EngineTask mocked in the
    module's scope (and the stand-in full test command
    run in the test's own process, unless -RealTestProcess), points the run context at the
    fake's repository (GITHUB_REPOSITORY, GITHUB_DEFAULT_BRANCH), clears every setting
    of the machine it runs on (the KANBAN_* variables, the repository owner) and the board
    the module read in an earlier journey, and sets the few settings a journey may
    lower (the required-checks ceiling); Stop-Journey puts them back and removes the
    repo. A decision table's row that needs only the fakes starts with -NoRepo. A
    journey that needs a board states it: Set-JourneyBoard.

    Not a test file (no .Tests.ps1): Pester never runs it on its own. No top-level
    param().
#>

if (-not (Get-Module Orchestrator)) {
    $saved = @{}
    $names = @('GITHUB_REPOSITORY', 'GITHUB_DEFAULT_BRANCH') +
             @([System.Environment]::GetEnvironmentVariables('Process').Keys | Where-Object { "$_" -like 'KANBAN_*' })
    foreach ($n in $names) { $saved[$n] = [System.Environment]::GetEnvironmentVariable($n) }
    foreach ($n in $names) { [System.Environment]::SetEnvironmentVariable($n, $null) }
    $env:GITHUB_REPOSITORY     = 'octo/sandbox'
    $env:GITHUB_DEFAULT_BRANCH = 'main'
    try {
        Import-Module (Join-Path $PSScriptRoot '../../.github/orchestrator/Orchestrator.psd1') -DisableNameChecking -Global
    } finally {
        foreach ($n in $names) { [System.Environment]::SetEnvironmentVariable($n, $saved[$n]) }
    }
}

. (Join-Path $PSScriptRoot '../fakes/GitHub.ps1')
. (Join-Path $PSScriptRoot '../fakes/Engine.ps1')
. (Join-Path $PSScriptRoot '../fakes/Repo.ps1')
. (Join-Path $PSScriptRoot '../fakes/Cli.ps1')

# A fresh GitHub, engine and repository for one journey. Call it from BeforeEach or It:
# the mocks last for that Pester block.
#   -TestExit              the full test command's exit code, one per run (the last repeats)
#   -ChecksTimeoutSeconds  ship's ceiling on the wait for the required checks
#                          (RequiredChecksTimeoutSeconds) for this journey: 0 reads the
#                          checks once, so "not passed at the ceiling" ends at once
#   -RealEngine            leave Invoke-EngineTask unmocked: the engine adapter runs,
#                          against whatever `claude` the table stands in
#   -Template              this repository's own files committed over -Files, as in a
#                          repository created from the template (the project journeys)
#   -TemplateCommit        with -Template: the files of that commit of this repository
#                          instead of those on disk
#   -RealTestProcess       the implement stage starts the stand-in full test command in a
#                          PowerShell process of its own, on the command line it runs in
#                          a real run; without it the stand-in runs in the test's own
#                          process (Install-FakeTestCommand). One journey keeps the real
#                          process, so that command line stays tested.
#   -RealOldCodeRun        the review's comparison of changed application tests with the old
#                          code runs pytest for real; without it a stand-in answers that no
#                          such test passes there (Install-FakeOldCodeRun)
#   -NoRepo                no git repository (-Files and -TestExit unused): the fakes and
#                          the cleared settings only, for a decision table's row that
#                          runs no round (the fake GitHub's comments in memory, the
#                          engine at its seam); the orchestrator's log and lock still go
#                          to a temporary folder
# A test that calls Invoke-Orchestration always starts with a temporary repository, never
# with -NoRepo: the orchestrator resets the working tree it runs in to origin, and with
# -NoRepo that is the clone the tests run from. The starting repository is built once per
# run and copied for each test (tests/fakes/Repo.ps1), so it costs little.
function Start-Journey {
    param(
        [string]$Name = '',
        [hashtable]$Files = @{ 'README.md' = "# Sandbox`n" },
        [int[]]$TestExit = @(0),
        [int]$ChecksTimeoutSeconds = -1,
        [switch]$RealEngine,
        [switch]$Template,
        [string]$TemplateCommit = '',
        [switch]$RealTestProcess,
        [switch]$RealOldCodeRun,
        [switch]$NoRepo
    )
    $global:OrchestratorJourneyStarts = 1 + [int]$global:OrchestratorJourneyStarts
    $repo = if ($NoRepo) { New-JourneyLogFolder } else { New-FakeRepo -Files $Files -TestExit $TestExit -Template:$Template -TemplateCommit $TemplateCommit }
    $null = New-FakeGitHub -Remote "$($repo.Remote)" -Journey $Name
    $null = New-FakeEngine
    Install-FakeGitHub
    if (-not $RealEngine) { Install-FakeEngine }
    $global:FakeTestCommandInProcess = $false
    if ($RealTestProcess) { $global:OrchestratorRealTestProcessJourneys = 1 + [int]$global:OrchestratorRealTestProcessJourneys }
    elseif (-not $NoRepo) { Install-FakeTestCommand }
    if (-not $RealOldCodeRun) { Install-FakeOldCodeRun }
    # The orchestrator's console log stays in its log file (in the repo's folder);
    # the run's output is Pester's. $env:JOURNEY_LOG shows it. A plain function in the
    # module's own scope, not a Pester mock (far cheaper per call); Stop-Journey removes it.
    if (-not $env:JOURNEY_LOG) { & (Get-Module Orchestrator) { function script:Write-Host { } } }
    # The board, local CI and the rest of the KANBAN_* settings are settings of
    # the machine that runs a journey, not of the journey, and so are the workflow run a
    # CI runner is in, the commit and ref it runs on and its job summary, and the App a workflow run signs in as and the
    # tokens it signs in with (GH_TOKEN, the drain's FIRST_TOKEN and the board's), and the
    # marker of an unattended run (GITHUB_ACTIONS): cleared here, put back
    # by Stop-Journey. So is what the module read from an earlier journey's board.
    $machine = @{}
    $names = @('GITHUB_REPOSITORY', 'GITHUB_DEFAULT_BRANCH', 'GITHUB_REPOSITORY_OWNER', 'GITHUB_RUN_ID', 'GITHUB_STEP_SUMMARY', 'GH_APP_SLUG', 'GH_TOKEN', 'FIRST_TOKEN', 'GH_BOARD_TOKEN', 'GITHUB_ACTIONS', 'GITHUB_SHA', 'GITHUB_REF') +
             @([System.Environment]::GetEnvironmentVariables('Process').Keys | Where-Object { "$_" -like 'KANBAN_*' })
    foreach ($n in $names) {
        $machine[$n] = [System.Environment]::GetEnvironmentVariable($n)
        [System.Environment]::SetEnvironmentVariable($n, $null)
    }
    # The run context is read from the environment each time: it names the fake's repository.
    $env:GITHUB_REPOSITORY     = $global:FakeGitHub.Repo
    $env:GITHUB_DEFAULT_BRANCH = $global:FakeGitHub.DefaultBranch
    $repo | Add-Member -NotePropertyName Machine -NotePropertyValue $machine
    Reset-JourneyBoardCache
    $repo | Add-Member -NotePropertyName ChecksTimeout -NotePropertyValue (Get-OrchestratorSetting -Name RequiredChecksTimeoutSeconds)
    if ($ChecksTimeoutSeconds -ge 0) { Set-OrchestratorSetting -Name RequiredChecksTimeoutSeconds -Value $ChecksTimeoutSeconds }
    return $repo
}

function Stop-Journey {
    param($Repo)
    if (-not $Repo) { return }
    Uninstall-FakeGitHub
    Uninstall-FakeOldCodeRun
    & (Get-Module Orchestrator) { Remove-Item -LiteralPath 'function:script:Write-Host' -Force -ErrorAction SilentlyContinue }
    foreach ($n in @([System.Environment]::GetEnvironmentVariables('Process').Keys | Where-Object { "$_" -like 'KANBAN_*' })) {
        [System.Environment]::SetEnvironmentVariable($n, $null)
    }
    foreach ($n in $Repo.Machine.Keys) { [System.Environment]::SetEnvironmentVariable($n, $Repo.Machine[$n]) }
    Reset-JourneyBoardCache
    Set-OrchestratorSetting -Name RequiredChecksTimeoutSeconds -Value $Repo.ChecksTimeout
    if ($Repo.Remote) { Remove-FakeRepo -Repo $Repo } else { Remove-JourneyLogFolder -Folder $Repo }
}

# Puts a plain function in front of the module's one run of the changed tests on the old
# code (Invoke-OldCodeTests): pytest's "no test collected", so no test is named. Everything
# around the run stays the orchestrator's own. Uninstall-FakeOldCodeRun puts it back.
function Install-FakeOldCodeRun {
    & (Get-Module Orchestrator) {
        if ($script:_RealOldCodeTests) { return }
        $script:_RealOldCodeTests = ${function:Invoke-OldCodeTests}
        ${function:script:Invoke-OldCodeTests} = { param($Sha, $Files) [pscustomobject]@{ ExitCode = 5; Report = ''; Output = ''; Failure = '' } }
    }
}

function Uninstall-FakeOldCodeRun {
    & (Get-Module Orchestrator) {
        if (-not $script:_RealOldCodeTests) { return }
        ${function:script:Invoke-OldCodeTests} = $script:_RealOldCodeTests
        $script:_RealOldCodeTests = $null
    }
}

# A temporary folder for the orchestrator's log and lock, for a start with no repository
# (Start-Journey -NoRepo). Remove-JourneyLogFolder puts the module's own paths back.
function New-JourneyLogFolder {
    $module = Get-Module Orchestrator
    $root   = Join-Path ([System.IO.Path]::GetTempPath()) "journey-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
    $saved  = & $module { @{ Log = $KanbanLogFile; Lock = $OrchestratorLockFile } }
    & $module { param($Log, $Lock) $script:KanbanLogFile = $Log; $script:OrchestratorLockFile = $Lock } `
        (Join-Path $root 'logs/kanban.log') (Join-Path $root 'logs/orchestrator.lock')
    return [pscustomobject]@{ Root = $root; Saved = $saved }
}

function Remove-JourneyLogFolder {
    param([Parameter(Mandatory)]$Folder)
    & (Get-Module Orchestrator) { param($Log, $Lock) $script:KanbanLogFile = $Log; $script:OrchestratorLockFile = $Lock } $Folder.Saved.Log $Folder.Saved.Lock
    Remove-Item -LiteralPath $Folder.Root -Recurse -Force -ErrorAction SilentlyContinue
}

# States the fake GitHub's board (Get-FakeBoardSettings) in the process environment, as
# a run has it from the Actions variables: the project, its Status field and lanes, and the
# Estimate and Priority fields. Stop-Journey clears it.
function Set-JourneyBoard {
    $settings = Get-FakeBoardSettings
    foreach ($k in $settings.Keys) { [System.Environment]::SetEnvironmentVariable($k, $settings[$k]) }
}

# The fake board as a user's own, in an unattended run (#721): its settings (Set-JourneyBoard),
# the App's token as the run's sign-in and, unless -NoToken, the board token beside it.
function Set-JourneyUserBoard {
    param([switch]$NoToken)
    Set-FakeUserBoard -Token 'board-token'
    Set-JourneyBoard
    $env:GITHUB_ACTIONS = 'true'
    $env:GH_TOKEN       = 'app-token'
    if (-not $NoToken) { $env:GH_BOARD_TOKEN = 'board-token' }
}

# Every gh call so far that did not carry the sign-in it must: a board call the board token,
# any other call the App's (Set-JourneyUserBoard).
function Get-JourneyWrongSignIns {
    return @($global:FakeGitHub.SignIns | Where-Object { $_.Token -ne $(if ($_.Board) { 'board-token' } else { 'app-token' }) } |
        ForEach-Object { "$($_.Token): $($_.Call)" })
}

# The lines of the orchestrator's log that name the board token's secret: the renewal warnings.
function Get-JourneyBoardWarnings {
    return @(Get-Content -LiteralPath (& (Get-Module Orchestrator) { $KanbanLogFile }) | Where-Object { $_ -match 'GH_BOARD_TOKEN' })
}

# What the module read from a board — each issue's card and its id — lasts for one
# process in a real run; between journeys it is forgotten, so each one reads its own board.
function Reset-JourneyBoardCache {
    & (Get-Module Orchestrator) {
        $script:_CachedCards = @{}; $script:_CachedProjectId = $null
        $script:_ProjectIdFailed = $false; $script:_BoardReadFailed = $false
        $script:_BoardUnavailable = $false; $script:_BoardOwnerType = $null
    }
}

# One value of the orchestrator's settings table ($OrchestratorConfig, lib/Config.ps1),
# so a journey reads MaxRetries or the required checks from the one place they are written.
function Get-OrchestratorSetting {
    param([Parameter(Mandatory)][string]$Name)
    return & (Get-Module Orchestrator) { param($n)
        if (-not $OrchestratorConfig.Contains($n)) { throw "The orchestrator has no setting '$n'." }
        $OrchestratorConfig[$n] } $Name
}

function Set-OrchestratorSetting {
    param([Parameter(Mandatory)][string]$Name, $Value)
    & (Get-Module Orchestrator) { param($n, $v) $OrchestratorConfig[$n] = $v } $Name $Value
}

# One value of the engine settings table ($EngineConfig, lib/EngineConfig.ps1), so a
# journey or table reads the engine, a model, a tier or refine's budget from the one
# place it is written.
function Get-EngineSetting {
    param([Parameter(Mandatory)][string]$Name)
    return & (Get-Module Orchestrator) { param($n)
        if (-not $EngineConfig.Contains($n)) { throw "The orchestrator has no engine setting '$n'." }
        $EngineConfig[$n] } $Name
}

function Set-EngineSetting {
    param([Parameter(Mandatory)][string]$Name, $Value)
    & (Get-Module Orchestrator) { param($n, $v) $EngineConfig[$n] = $v } $Name $Value
}

# Fails the journey on any call a fake did not expect: a gh call the fake GitHub does
# not know, an engine Task with nothing scripted, a scripted result never used.
function Assert-JourneyClean {
    Assert-FakeGitHubClean
    Assert-FakeEngineClean
}

# What happened to an issue, for an assertion's -Because: its orchestrator comments in
# order, then any call a fake did not expect.
function Get-JourneyStory {
    param([Parameter(Mandatory)][int]$Issue)
    $lines = @(Get-FakeComments -Issue $Issue | ForEach-Object { "  $(($_.Body -split '\r?\n' | Where-Object { $_.Trim() } | Select-Object -First 3) -join ' / ')" })
    $lines += @($global:FakeGitHub.Unknown) + @($global:FakeEngine.Unknown) | ForEach-Object { "  ! $_" }
    return "the issue's timeline was:`n$($lines -join "`n")`n"
}

# ── Starting material ─────────────────────────────────────────────────────────

# An issue body with every heading of the issue template, as the owner writes it.
function New-IssueBody {
    param([string]$Goal = 'The home page greets a visitor by name.')
    return @"
**Goal**: $Goal
**Description**: The greeting is fixed today; visitors asked to be greeted by name.
**Requirements**:
1. The greeting names the visitor when the request carries a name.
**Acceptance Criteria**:
- [ ] A request with a name gets a greeting with that name.
"@
}

# An issue body that has been refined, architected and planned, with nothing open:
# what refine leaves behind when it queues an issue at agent:backlog.
#   -Unplanned  refined only: architect and plan have not run (a refine that stopped)
#   -State      further carrier fields, e.g. @{ paused_until = '<iso time>' }
function New-PlannedIssueBody {
    param([int]$Number, [string]$Goal = 'The glossary names the journeys.', [switch]$Unplanned, [hashtable]$State = @{})
    $carrier = [ordered]@{
        issue_number      = $Number
        lane              = 'backlog'
        readiness         = [ordered]@{
            refined     = @{ done = $true; populated_by = 'refine'; timestamp = '2026-11-01T10:00:00Z' }
            architected = @{ done = -not $Unplanned; populated_by = 'architecture'; timestamp = '2026-11-01T10:01:00Z' }
            planned     = @{ done = -not $Unplanned; populated_by = 'plan (claude)'; timestamp = '2026-11-01T10:02:00Z' }
        }
        open_questions    = @()
        decided_questions = @()
        transitions       = @(@{ from = $null; to = 'backlog'; runtime = 'laptop'; timestamp = '2026-11-01T10:00:00Z' })
    }
    foreach ($key in $State.Keys) { $carrier[$key] = $State[$key] }
    $json = $carrier | ConvertTo-Json -Depth 6
    return @"
$(New-IssueBody -Goal $Goal)

<!-- AGENT-STATE:BEGIN -->
``````json
$json
``````
<!-- AGENT-STATE:END -->
"@
}

# The issue's carrier — the AGENT-STATE block of its body, as the owner can read it —
# as an object; $null when the body holds none.
function Get-CarrierState {
    param([Parameter(Mandatory)][int]$Number)
    $body = (Get-FakeIssue $Number).Body
    if ($body -notmatch '(?s)<!-- AGENT-STATE:BEGIN -->\s*```json\s*(?<json>.+?)\s*```\s*<!-- AGENT-STATE:END -->') { return $null }
    return $Matches['json'] | ConvertFrom-Json
}

# An issue body in the shape of the issue template: one section per heading the
# orchestrator's template reader gives (Get-IssueHeadings, read in the module's scope),
# in the template's style.
function New-TemplateBody {
    param([string]$Text = 'The home page greets a visitor by name.')
    $lines = foreach ($h in @(& (Get-Module Orchestrator) { Get-IssueHeadings })) {
        switch ($h.Style) {
            'inline'   { "**$($h.Name)**: $Text" }
            'numbered' { "**$($h.Name)**:`n1. $Text" }
            'checkbox' { "**$($h.Name)**:`n- [ ] $Text" }
            default    { "**$($h.Name)**:`n- $Text" }
        }
    }
    return ($lines -join "`n")
}

# The questioning's checked answer (.agents/skills/refine/answer.schema.json), as the
# engine hands it back: scripted with Add-EngineResult -Task Refine -Answer. -Decided
# replaces its one decided question.
function New-QuestioningAnswer {
    param(
        [object[]]$Open = @(),
        [object[]]$Decided = @([ordered]@{
            text = 'Where is the name read from?'; raised_by = 'refine'
            decision = 'The query string — evidence: the handler reads the query.'
        })
    )
    return ([ordered]@{
        agent_brief       = [ordered]@{
            feature_name      = 'greet-by-name'
            problem_statement = 'A visitor wants to be greeted by name.'
            interfaces        = @('A request with a name answers with a greeting that names the visitor.')
            constraints       = @('Standard library only.')
            out_of_scope      = @('Remembering a visitor between requests.')
            tracer_bullet     = 'One request with a name gets a greeting with that name.'
        }
        open_questions    = @($Open)
        decided_questions = @($Decided)
        glossary_diffs    = @()
    } | ConvertTo-Json -Depth 6 -Compress | ConvertFrom-Json)
}

# The refine structure call's checked answer (.agents/skills/refine/structure.schema.json),
# as the engine hands it back: scripted with Add-EngineResult -Task Refine -Answer.
function New-StructureAnswer {
    param($Body = $null, $Estimate = $null, $Priority = $null)
    return ([ordered]@{ body = $Body; estimate = $Estimate; priority = $Priority } | ConvertTo-Json -Compress | ConvertFrom-Json)
}

# Scripts the estimate refine asks for when it cannot read the issue's board fields — an
# issue on no board, as a journey's issue is unless it states one (#564): the structure
# call's checked answer holding only -Estimate, which refine records in the carrier and
# nowhere else (default 2: below ImplementLargeFrom, so a build runs ImplementSmall).
# Scripted before the questioning, which follows it.
function Add-RefineEstimate {
    param([int]$Estimate = 2)
    Add-EngineResult -Task Refine -Answer (New-StructureAnswer -Estimate $Estimate)
}

# The answer check's checked answer (.agents/skills/refine/answer-check.schema.json), as
# the engine hands it back: scripted with Add-EngineResult -Task Refine -Answer.
function New-AnswerCheckAnswer {
    param([object[]]$Answers = @(), [object[]]$NewQuestions = @(), [object[]]$BodyChanges = @())
    return ([ordered]@{ answers = @($Answers); new_questions = @($NewQuestions); body_changes = @($BodyChanges) } |
        ConvertTo-Json -Depth 6 -Compress | ConvertFrom-Json)
}

# The plan's checked answer (.agents/skills/plan/answer.schema.json), as the engine
# hands it back: scripted with Add-EngineResult -Task Plan -Answer.
function New-PlanAnswer {
    param(
        [string]$Plan = "1. Read the name from the query.`n2. Put it in the greeting.`n3. Test both.",
        [string[]]$Paths = @('src/main.py', 'tests/app/test_main.py'),
        $DocsRead = [pscustomobject]@{ none_reason = 'No package is new or central to this change.' }
    )
    return [pscustomobject]@{ plan_markdown = $Plan; paths_to_modify = @($Paths); docs_read = $DocsRead }
}

# The architect's checked answer (.agents/skills/architect/answer.schema.json), as the
# engine hands it back: scripted with Add-EngineResult -Task Architect -Answer. By default
# one placement with one function to reuse, and one purpose risk.
function New-ArchitectAnswer {
    param(
        [object[]]$Placements = @([pscustomobject]@{
            logic          = 'Read the name from the query'
            module_map_row = 'main'
            file           = 'src/main.py'
            reuse          = @([pscustomobject]@{ function = 'parse_qs'; path = 'src/utils/m_query.py' })
        }),
        [object[]]$PurposeRisks = @([pscustomobject]@{
            file           = 'src/main.py'
            second_purpose = 'Building the greeting text beside the HTTP handling'
            proposed_split = 'A greeting function in src/greeting/'
        })
    )
    return [pscustomobject]@{ placements = @($Placements); purpose_risks = @($PurposeRisks) }
}

# The files a build journey's repository starts from: a README and a glossary.
function Get-JourneyFiles {
    return @{ 'README.md' = "# Sandbox`n"; 'CONTEXT.md' = (Get-GlossaryText) }
}

# CONTEXT.md as the journey's repository has it, with -Rows added to its glossary.
# With no merge mode set (`controlled`), a change to CONTEXT.md is held for the owner.
function Get-GlossaryText {
    param([string[]]$Rows = @())
    $text = "# CONTEXT.md`n`n## Glossary`n`n| Term | Definition |`n|---|---|`n"
    foreach ($row in $Rows) { $text += "$row`n" }
    return $text
}

# One implement run: the agent reads the first file it edits, edits every file in
# -Edits, runs a test and closes with its checked answer — -Implemented, -LeftUndone
# and -IssuesDiscovered (each @{ item; ending; outcome }), the three lists of the closing
# note (one item naming the edited files, and two empty lists, unless given), and -AlreadyMet, its flag. An empty
# -Edits is a run that changes nothing: it only runs a test, and -Implemented is empty
# unless given. -Type and -Description are the change the note names, for the commit message.
# -RefusedEdits and -During go to the fake engine as they are (tests/fakes/Engine.ps1).
# -Task is the implement task the run is scripted for (ImplementSmall unless the estimate
# makes it ImplementLarge).
function Add-ImplementRun {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable]$Edits,
        [ValidateSet('ImplementSmall', 'ImplementLarge')][string]$Task = 'ImplementSmall',
        [string]$Type = 'docs',
        [string]$Description = 'describe the change',
        [string[]]$RefusedEdits = @(),
        [scriptblock]$During = $null,
        [string[]]$Implemented = @(),
        [string[]]$LeftUndone = @(),
        [object[]]$IssuesDiscovered = @(),
        [object[]]$FollowUps = @(),
        [object[]]$PlacementDeviations = $null,
        [switch]$AlreadyMet
    )
    $paths = @($Edits.Keys | Sort-Object)
    $calls = @()
    if ($paths.Count -gt 0) {
        $calls += @(@{ Name = 'Read'; Input = @{ file_path = $paths[0] } })
        $calls += @($paths | ForEach-Object { @{ Name = 'Edit'; Input = @{ file_path = $_ } } })
    }
    $calls += @(@{ Name = 'Bash'; Input = @{ command = 'uv run pytest tests/app/test_main.py' } })
    if (-not $PSBoundParameters.ContainsKey('Implemented') -and $paths.Count -gt 0) {
        $Implemented = @("Changed $($paths -join ', ')")
    }
    Add-EngineResult -Task $Task -Edits $Edits -ToolCalls $calls -RefusedEdits $RefusedEdits -During $During `
        -Answer (New-ClosingNote -Implemented $Implemented -LeftUndone $LeftUndone -IssuesDiscovered $IssuesDiscovered `
            -FollowUps $FollowUps -PlacementDeviations $PlacementDeviations -AlreadyMet:$AlreadyMet -Type $Type -Description $Description)
}

# The implement task's checked answer: the closing note's three lists (a discovered item is
# @{ item; ending; outcome }), its follow-ups
# (each @{ title; why; waits_on_owner }), its already_met flag and the change's type and
# description, as the engine returns it for .agents/skills/implement/answer.schema.json; with -PlacementDeviations, the
# optional placement_deviations list (left out otherwise).
function New-ClosingNote {
    param([string[]]$Implemented = @(), [string[]]$LeftUndone = @(), [object[]]$IssuesDiscovered = @(),
        [object[]]$FollowUps = @(), [object[]]$PlacementDeviations = $null, [switch]$AlreadyMet,
        [string]$Type = 'docs', [string]$Description = 'describe the change')
    $note = @{
        implemented = @($Implemented); left_undone = @($LeftUndone); issues_discovered = @($IssuesDiscovered)
        follow_ups  = @($FollowUps); already_met = [bool]$AlreadyMet
        change_type = $Type; change_description = $Description
    }
    if ($null -ne $PlacementDeviations) { $note['placement_deviations'] = @($PlacementDeviations) }
    return $note
}

# One queued issue through one implement → review → ship round of the orchestrator: the
# agent edits -Edits and commits, the review approves. Returns the issue's pull request.
function Invoke-BuildRound {
    param([Parameter(Mandatory)][int]$Number, [Parameter(Mandatory)][hashtable]$Edits, [string]$Title = 'Describe the decisions')
    Add-FakeIssue -Number $Number -Title $Title -Body (New-PlannedIssueBody -Number $Number) -Labels @('agent:backlog')
    Add-ImplementRun -Edits $Edits -Description $Title.ToLower()
    Add-ReviewVerdict
    Invoke-Orchestration -IssueNumber $Number -From implement
    return @($global:FakeGitHub.PullRequests | Where-Object { $_.Head -like "feature/$Number-*" })[0]
}

# The review's checked answer (.agents/skills/review/answer.schema.json). By default its one
# criterion, C1 of New-IssueBody, is proven by a line read, nothing is accounted for and
# nothing waits for the owner, is small enough to fix at once (-FixNow, each @{ title; why })
# or becomes an issue (-FollowUps, each @{ title; why; waits_on_owner }). -During goes to the fake engine as it is.
function Add-ReviewVerdict {
    param(
        [ValidateSet('approved', 'rejected')][string]$Verdict = 'approved',
        [string]$Report = 'Every acceptance criterion is met.',
        [object[]]$Proof = @(@{ file = 'README.md'; line = 1 }),
        [switch]$AsksUnchanged,
        [object[]]$Accounted = @(),
        [object[]]$NeedsOwner = @(),
        [object[]]$FixNow = @(),
        [object[]]$FollowUps = @(),
        [scriptblock]$During = $null
    )
    Add-EngineResult -Task Review -During $During -Answer @{
        verdict = $Verdict; report = $Report; accounted = @($Accounted); needs_owner = @($NeedsOwner)
        fix_now = @($FixNow); follow_ups = @($FollowUps)
        criteria = @(@{ id = 'C1'; criterion = 'A request with a name gets a greeting with that name.'; asks_unchanged = [bool]$AsksUnchanged; proof = @($Proof) })
    }
}

# A queued issue held for the owner: one implement → review → ship run through the
# orchestrator on a change to the glossary (held in `controlled`). Returns its pull request.
function New-HeldIssue {
    param([Parameter(Mandatory)][int]$Number, [Parameter(Mandatory)][string]$Title, [Parameter(Mandatory)][string]$Row)
    Add-FakeIssue -Number $Number -Title $Title -Body (New-PlannedIssueBody -Number $Number) -Labels @('agent:backlog')
    Add-ImplementRun -Edits @{ 'CONTEXT.md' = (Get-GlossaryText -Rows $Row) } -Description $Title.ToLower()
    Add-ReviewVerdict
    Invoke-Orchestration -IssueNumber $Number -From implement
    $label = Get-FakeStateLabel $Number
    if ($label -ne 'human:approval') { throw "New-HeldIssue: #$Number ended at '$label', not human:approval.`n$(Get-JourneyStory $Number)" }
    return @($global:FakeGitHub.PullRequests | Where-Object { $_.Head -like "feature/$Number-*" })[0]
}

# A queued issue held for the owner, written straight into the fake GitHub and the
# journey's remote (-Repo) — no implement → review → ship round runs: the issue at
# human:approval with the carrier a held issue has (its attempt and held_for_approval),
# its branch feature/<n>-<slug> on the remote holding the glossary change -Row, and its
# open pull request from that branch. What New-HeldIssue leaves, for a table row that
# tests what a comment or a review does to a held pull request. Returns the pull request.
function Add-HeldPullRequest {
    param([Parameter(Mandatory)]$Repo, [Parameter(Mandatory)][int]$Number, [Parameter(Mandatory)][string]$Title, [Parameter(Mandatory)][string]$Row)
    $branch  = & (Get-Module Orchestrator) { param($n, $t) Get-BranchName -Number $n -Title $t } $Number $Title
    $message = "docs(#$Number): $($Title.ToLower())"
    $sha = Push-RemoteCommit -Repo $Repo -Branch $branch -Message $message -Files @{ 'CONTEXT.md' = (Get-GlossaryText -Rows $Row) }
    $prNumber = [math]::Max((Get-FakeNextNumber), $Number + 1)
    $at = '2026-11-01T10:10:00Z'
    $state = @{
        attempts          = @([ordered]@{
            attempt = 1; of = (Get-OrchestratorSetting -Name MaxRetries); stage = 'implement'; reason = ''; timestamp = $at
            implemented = @('Changed CONTEXT.md'); left_undone = @(); issues_discovered = @(); follow_ups = @()
        })
        held_for_approval = [ordered]@{ pr = $prNumber; sha = $sha; at = $at }
        attempt_count     = 0
    }
    Add-FakeIssue -Number $Number -Title $Title -Body (New-PlannedIssueBody -Number $Number -State $state) -Labels @('human:approval')
    $pr = Add-FakePullRequest -Number $prNumber -Head $branch
    $pr.Title   = $message
    $pr.Body    = "## Summary`n`n- Changed CONTEXT.md`n`nCloses #$Number"
    $pr.HeadSha = $sha
    return $pr
}
