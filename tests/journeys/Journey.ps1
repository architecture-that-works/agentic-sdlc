#Requires -Version 7.0
<#
    Journey.ps1 — what every journey starts from: it imports the orchestrator module once per Pester run and loads the fakes.
    Dot-source it in BeforeAll, then pair Start-Journey with Stop-Journey.
    The import also reads .github/allowed-web-domains.txt and the stage schemas under .agents/skills/, so a test that imports a
    copy of the module must put both beside that copy.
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

# Call it from BeforeEach or It: the mocks last for that Pester block.
# A test that calls Invoke-Orchestration never starts with -NoRepo: the orchestrator resets the working tree it runs in to origin,
# and with -NoRepo that is the clone the tests run from.
# -ChecksTimeoutSeconds 0 reads the required checks once. One journey uses -RealTestProcess, so the command line that starts the
# full test command stays tested.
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
    # A plain function in the module's scope, far cheaper per call than a Pester mock. $env:JOURNEY_LOG shows the log.
    if (-not $env:JOURNEY_LOG) { & (Get-Module Orchestrator) { function script:Write-Host { } } }
    # Settings of the machine or workflow run the tests run on, not of the journey: cleared here, put back by Stop-Journey.
    $machine = @{}
    $names = @('GITHUB_REPOSITORY', 'GITHUB_DEFAULT_BRANCH', 'GITHUB_REPOSITORY_OWNER', 'GITHUB_RUN_ID', 'GITHUB_STEP_SUMMARY', 'GH_APP_SLUG', 'GH_TOKEN', 'FIRST_TOKEN', 'GH_BOARD_TOKEN', 'GITHUB_ACTIONS', 'GITHUB_SHA', 'GITHUB_REF') +
             @([System.Environment]::GetEnvironmentVariables('Process').Keys | Where-Object { "$_" -like 'KANBAN_*' })
    foreach ($n in $names) {
        $machine[$n] = [System.Environment]::GetEnvironmentVariable($n)
        [System.Environment]::SetEnvironmentVariable($n, $null)
    }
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

# Answers pytest's "no test collected", so no test is named.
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

function Set-JourneyBoard {
    $settings = Get-FakeBoardSettings
    foreach ($k in $settings.Keys) { [System.Environment]::SetEnvironmentVariable($k, $settings[$k]) }
}

function Set-JourneyUserBoard {
    param([switch]$NoToken)
    Set-FakeUserBoard -Token 'board-token'
    Set-JourneyBoard
    $env:GITHUB_ACTIONS = 'true'
    $env:GH_TOKEN       = 'app-token'
    if (-not $NoToken) { $env:GH_BOARD_TOKEN = 'board-token' }
}

# A board call must carry the board token, any other call the App's.
function Get-JourneyWrongSignIns {
    return @($global:FakeGitHub.SignIns | Where-Object { $_.Token -ne $(if ($_.Board) { 'board-token' } else { 'app-token' }) } |
        ForEach-Object { "$($_.Token): $($_.Call)" })
}

function Get-JourneyBoardWarnings {
    return @(Get-Content -LiteralPath (& (Get-Module Orchestrator) { $KanbanLogFile }) | Where-Object { $_ -match 'GH_BOARD_TOKEN' })
}

# The module keeps what it read from a board for one process, which in a real run is one board's.
function Reset-JourneyBoardCache {
    & (Get-Module Orchestrator) {
        $script:_CachedCards = @{}; $script:_CachedProjectId = $null
        $script:_ProjectIdFailed = $false; $script:_BoardReadFailed = $false
        $script:_BoardUnavailable = $false; $script:_BoardOwnerType = $null
    }
}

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

function Assert-JourneyClean {
    Assert-FakeGitHubClean
    Assert-FakeEngineClean
}

function Get-JourneyStory {
    param([Parameter(Mandatory)][int]$Issue)
    $lines = @(Get-FakeComments -Issue $Issue | ForEach-Object { "  $(($_.Body -split '\r?\n' | Where-Object { $_.Trim() } | Select-Object -First 3) -join ' / ')" })
    $lines += @($global:FakeGitHub.Unknown) + @($global:FakeEngine.Unknown) | ForEach-Object { "  ! $_" }
    return "the issue's timeline was:`n$($lines -join "`n")`n"
}

# ── Starting material ─────────────────────────────────────────────────────────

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

# -Unplanned: a refine that stopped before architect and plan. -State: further carrier fields.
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

function Get-CarrierState {
    param([Parameter(Mandatory)][int]$Number)
    $body = (Get-FakeIssue $Number).Body
    if ($body -notmatch '(?s)<!-- AGENT-STATE:BEGIN -->\s*```json\s*(?<json>.+?)\s*```\s*<!-- AGENT-STATE:END -->') { return $null }
    return $Matches['json'] | ConvertFrom-Json
}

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

function New-StructureAnswer {
    param($Body = $null, $Estimate = $null, $Priority = $null)
    return ([ordered]@{ body = $Body; estimate = $Estimate; priority = $Priority } | ConvertTo-Json -Compress | ConvertFrom-Json)
}

# An issue on no board has no estimate to read, so refine asks for one (#564); script this before the questioning.
# The default 2 is below ImplementLargeFrom, so a build runs ImplementSmall.
function Add-RefineEstimate {
    param([int]$Estimate = 2)
    Add-EngineResult -Task Refine -Answer (New-StructureAnswer -Estimate $Estimate)
}

function New-AnswerCheckAnswer {
    param([object[]]$Answers = @(), [object[]]$NewQuestions = @(), [object[]]$BodyChanges = @())
    return ([ordered]@{ answers = @($Answers); new_questions = @($NewQuestions); body_changes = @($BodyChanges) } |
        ConvertTo-Json -Depth 6 -Compress | ConvertFrom-Json)
}

function New-PlanAnswer {
    param(
        [string]$Plan = "1. Read the name from the query.`n2. Put it in the greeting.`n3. Test both.",
        [string[]]$Paths = @('src/main.py', 'tests/app/test_main.py'),
        $DocsRead = [pscustomobject]@{ none_reason = 'No package is new or central to this change.' }
    )
    return [pscustomobject]@{ plan_markdown = $Plan; paths_to_modify = @($Paths); docs_read = $DocsRead }
}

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

function Get-JourneyFiles {
    return @{ 'README.md' = "# Sandbox`n"; 'CONTEXT.md' = (Get-GlossaryText) }
}

# With no merge mode set (`controlled`), a change to CONTEXT.md is held for the owner.
function Get-GlossaryText {
    param([string[]]$Rows = @())
    $text = "# CONTEXT.md`n`n## Glossary`n`n| Term | Definition |`n|---|---|`n"
    foreach ($row in $Rows) { $text += "$row`n" }
    return $text
}

# Empty -Edits is a run that changes nothing. A discovered item is @{ item; ending; outcome }.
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

# placement_deviations is optional in the schema, so it is left out unless given.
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

function Invoke-BuildRound {
    param([Parameter(Mandatory)][int]$Number, [Parameter(Mandatory)][hashtable]$Edits, [string]$Title = 'Describe the decisions')
    Add-FakeIssue -Number $Number -Title $Title -Body (New-PlannedIssueBody -Number $Number) -Labels @('agent:backlog')
    Add-ImplementRun -Edits $Edits -Description $Title.ToLower()
    Add-ReviewVerdict
    Invoke-Orchestration -IssueNumber $Number -From implement
    return @($global:FakeGitHub.PullRequests | Where-Object { $_.Head -like "feature/$Number-*" })[0]
}

# C1 is the one criterion of New-IssueBody. -FixNow items are @{ title; why }, -FollowUps @{ title; why; waits_on_owner }.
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

# A change to the glossary is held for the owner in `controlled`.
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

# Leaves what New-HeldIssue leaves without running a round, for rows that test a comment or review on a held pull request.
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
