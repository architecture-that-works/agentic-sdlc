#Requires -Version 7.0
<#
    Refine journeys — an issue the owner opened, from its first run to agent:backlog,
    human:decision or agent:failed: a questioning that names the owner as the decider,
    a reply that settles the questions or leaves one
    open, a reply whose decision rewrites an acceptance criterion (or changes no line), a refine the owner starts by hand on a failed issue, an owner's hold from the
    start, an engine that breaks while it reads a reply or gives no checked answer on it, a follow-up that cannot be
    posted and is asked once by the recovery pass, a reply posted while another is checked, a body reshaped to the issue template, a bare issue given every template heading
    when the engine's rewrite leaves one out or cannot be read, an epic split into child issues
    that ends at agent:split and closes with its last child (each child holding the owner's
    decisions on it, never refine's), an epic with an open question held at human:decision
    and split only after the answer, a split run again or that creates no child, a
    plan read from its checked answer and proposing paths outside the writable ones, the
    architect's placement call (placement written; unknown when it ends without an answer), its Docs
    read subsection (entries, "none", an off-site link), a plan
    that ends without a checked answer, the questioning's tools and turn
    budget, the outsider's issue, an issue read that fails mid-refine, a refine and a
    reply with every GraphQL call failing, and a decision request that cannot be
    posted. Enters only through Invoke-Orchestration
    (-From refine | comment) and asserts what the owner sees: the label, the comments,
    the sections of the issue body and the issues created.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'Journey.ps1')

    # The issue template's headings, read inside the module the way refine and plan read them.
    $script:Headings = @(& (Get-Module Orchestrator) { Get-IssueHeadings })

    # A refined issue that waits on the owner's answers to two questions, as refine left
    # it: architect and plan have not run on the answers yet.
    function New-WaitingIssueBody {
        param([int]$Number, [hashtable]$State = @{})
        $open = @(
            [ordered]@{ id = 1; text = 'Greet by first name or full name?'; raised_by = 'refine'
                decision = 'First name — because it reads friendlier'; alternatives = @('Full name — formal') }
            [ordered]@{ id = 2; text = 'What does a visitor without a name see?'; raised_by = 'refine'
                decision = 'The greeting of today — nothing changes for them'; alternatives = @('An error — strict') }
        )
        return New-PlannedIssueBody -Number $Number -Unplanned -State (@{ open_questions = $open } + $State)
    }

    # When the two questions of New-WaitingIssueBody were asked: two hours ago.
    $script:AskedAt = (Get-Date).ToUniversalTime().AddHours(-2).ToString('o')

    # The answer check's checked answer: the first question answered, the second still open.
    function New-PartialAnswer {
        return New-AnswerCheckAnswer -Answers @(
            [ordered]@{ id = 1; status = 'answered'; decision = 'Greet by first name.' }
            [ordered]@{ id = 2; status = 'open'; follow_up = 'Pick A (the greeting of today) or B (an error).' }
        )
    }

    # The PRD synthesis's checked answer (.agents/skills/plan/prd.schema.json) for an epic,
    # as the engine hands it back: one child per title, each with a section per heading of
    # the issue template.
    function New-PrdAnswer {
        param([string[]]$Titles)
        return ([ordered]@{
            problem_statement        = 'Visitors want to be greeted by name on every page.'
            user_stories             = @('As a visitor, I want to be greeted by name, so that the site feels personal.')
            tracer_bullet            = 'The home page greets a visitor by name.'
            implementation_decisions = @('The name is read from the query string.')
            testing_decisions        = @('One request per page.')
            out_of_scope             = @('Remembering a visitor — not asked for.')
            children                 = @($Titles | ForEach-Object {
                $title = $_
                $sections = [ordered]@{}
                foreach ($h in $script:Headings) {
                    $sections[$h.Name] = if ($h.Style -eq 'inline') { "$title." } else { @("$title.") }
                }
                [ordered]@{ title = $title; needs_owner = $false; sections = $sections }
            })
        } | ConvertTo-Json -Depth 8 -Compress | ConvertFrom-Json)
    }

    # The dedupe judgement's checked answer (.agents/skills/plan/dedupe.schema.json): open
    # issue -Ref covers the issue's one requirement (New-IssueBody's).
    function New-DedupeOverlap {
        param([int]$Ref)
        return [pscustomobject]@{ overlaps = @([pscustomobject]@{
            source = 'issue'; ref = $Ref
            requirement = 'The greeting names the visitor when the request carries a name.'
            covered_by  = 'The greeting names the visitor.'
        }) }
    }

    # A refine schema's text as the engine receives it.
    function Get-RefineSchemaText {
        param([string]$Name)
        Get-Content -Raw (Join-Path $PSScriptRoot "../../.agents/skills/refine/$Name") | ConvertFrom-Json | ConvertTo-Json -Depth 20 -Compress
    }
}

Describe 'Refine journey' {
    BeforeEach { $script:repo = Start-Journey -Name "Refine: $($____Pester.CurrentTest.Name)" }
    AfterEach { Stop-Journey $script:repo }

    It 'refines, plans and queues an issue with nothing open' {
        Add-FakeIssue -Number 7 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 7 -From refine

        Get-FakeStateLabel 7 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 7)
        $body = (Get-FakeIssue 7).Body
        $body | Should -Match '## Agent Brief'
        $body | Should -Match '## Architecture Impact'
        $body | Should -Match '## Implementation Plan'
        $headings = Get-FakeCommentHeadings 7
        $headings | Should -Contain '· refined — estimate=2, open_questions=0'
        $headings | Should -Contain '· architected — blast-radius impact and placement written to issue body'
        $headings | Should -Contain '· planned — implementation plan written to issue body'
        $headings[-1] | Should -BeLike '🤖✅ Ready — refined, architected and planned*'
        @($headings | Where-Object { $_ -like '🤖❌*' -or $_ -like '🤖⚠️*' }) | Should -BeNullOrEmpty
        Get-RemoteBranches $repo | Should -Be @('main')
        # The questioning answers in the fields the refine skill's schema defines, and its
        # brief and decided question reach the issue as written.
        $questioning = @(Get-FakeEngineCalls -Task Refine | Where-Object Label -eq 'Questioning')
        $questioning[0].Schema | Should -Be (Get-RefineSchemaText 'answer.schema.json')
        # Who decided is never the model's to say (#746).
        ($questioning[0].Schema | ConvertFrom-Json).definitions.question.properties.PSObject.Properties.Name | Should -Not -Contain 'decided_by'
        # It reads the project's CONTEXT.md and the inherited constraints; the template's
        # Module Map only for an issue that touches template-owned paths.
        $questioning[0].Prompt | Should -Match 'Read CONTEXT\.md, TEMPLATE\.md § Architectural Constraints \(up to the next\s+heading\)'
        $questioning[0].Prompt | Should -Match 'Read the template''s Module Map\s+\(the rest of TEMPLATE\.md\) only when the issue touches template-owned paths'
        $questioning[0].Prompt | Should -Match 'Where each lands is the refine skill''s § Glossary\s+Destination Rule'
        $body | Should -Match '\*\*Problem Statement\*\*\s+A visitor wants to be greeted by name\.'
        $body | Should -Match '\*\*Tracer Bullet\*\*\s+One request with a name gets a greeting with that name\.'
        $decided = @((Get-CarrierState 7).decided_questions)
        $decided.Count | Should -Be 1
        $decided[0].text | Should -Be 'Where is the name read from?'
        $decided[0].decided_by | Should -Be 'refine'
        $decided[0].decision | Should -Be 'The query string — evidence: the handler reads the query.'
        Assert-JourneyClean
    }

    It 'records refine, never the owner the questioning names, as the decider of what the questioning returned' {
        Add-FakeIssue -Number 9 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        $owner   = $global:FakeGitHub.Login
        $decided = [ordered]@{ text = 'Drop the old greetings?'; raised_by = 'refine'; decided_by = $owner; decision = 'Yes — evidence: nothing reads them.' }
        $open    = [ordered]@{
            text = 'Greet by first name or full name?'; raised_by = 'refine'; decided_by = $owner
            decision = 'First name — because it reads friendlier'
            alternatives = @('Full name — formal', 'Whatever the visitor typed — no parsing')
        }
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer -Open @($open) -Decided @($decided))
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 9 -From refine

        Get-FakeStateLabel 9 | Should -Be 'human:decision' -Because (Get-JourneyStory 9)
        $state = Get-CarrierState 9
        @($state.decided_questions).Count | Should -Be 1
        $state.decided_questions[0].text | Should -Be $decided.text
        $state.decided_questions[0].decided_by | Should -Be 'refine'
        @($state.open_questions).Count | Should -Be 1
        $state.open_questions[0].text | Should -Be $open.text
        $state.open_questions[0].PSObject.Properties.Name | Should -Not -Contain 'decided_by'
        # So the review is told the owner decided nothing.
        & (Get-Module Orchestrator) { param($d) Format-OwnerDecisionRule -Decided $d -Headings (Get-IssueHeadings) -PersonOpened $false } @($state.decided_questions) |
            Should -Be 'none'
        Assert-JourneyClean
    }

    It 'puts an issue on the board it states, with the estimate and priority refine gives it' {
        Set-JourneyBoard
        Add-FakeIssue -Number 11 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        # With a board, refine first asks for the estimate and the priority the item lacks.
        Add-EngineResult -Task Refine -Answer (New-StructureAnswer -Body (New-IssueBody) -Estimate 3 -Priority 'P2')
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 11 -From refine

        Get-FakeStateLabel 11 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 11)
        $item = Get-FakeBoardItem 11
        $item | Should -Not -BeNullOrEmpty -Because 'refine adds an issue opened over REST to the board'
        $item.status   | Should -Be 'Backlog'
        $item.estimate | Should -Be 3
        $item.priority | Should -Be 'P2'
        Assert-JourneyClean
    }

    It 'finds an issue past the 200th board item and sets its estimate and priority on the board' {
        Set-JourneyBoard
        foreach ($i in 1..200) { Add-FakeBoardItem -Issue (1000 + $i) }
        Add-FakeIssue -Number 12 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        # It stands on another board too, listed first: only the configured board's card is its card.
        Add-FakeBoardItem -Issue 12 -Status 'Shipped' -Estimate 8 -Priority 'P4' -Board 'PROJECT_OTHER'
        Add-FakeBoardItem -Issue 12
        Add-EngineResult -Task Refine -Answer (New-StructureAnswer -Body (New-IssueBody) -Estimate 3 -Priority 'P2')
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 12 -From refine

        Get-FakeStateLabel 12 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 12)
        $item = Get-FakeBoardItem 12
        $item.estimate | Should -Be 3 -Because 'the issue is read as on the board, so refine sets its Estimate'
        $item.priority | Should -Be 'P2'
        $other = $global:FakeGitHub.Board | Where-Object project -eq 'PROJECT_OTHER'
        "$($other.status) $($other.estimate) $($other.priority)" | Should -Be 'Shipped 8 P4' -Because 'the other board is left alone'
        $global:FakeGitHub.Board.Count | Should -Be 202
        # Read as on the board: never added again, nor moved to Backlog as a newly added item is.
        @($global:FakeGitHub.CardAdds) | Should -BeNullOrEmpty
        @($global:FakeGitHub.Changes | Where-Object { $_ -eq 'board item ITEM_12 Status = Backlog' }) | Should -BeNullOrEmpty
        # Its own card, read once for the whole run (#650): the board's size never reaches the read.
        @($global:FakeGitHub.CardReads) | Should -Be @(12)
        Assert-JourneyClean
    }

    It 'adds an issue that is not on a board of more than 200 items once, reading only its own card' {
        Set-JourneyBoard
        foreach ($i in 1..250) { Add-FakeBoardItem -Issue (1000 + $i) }
        Add-FakeIssue -Number 15 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-EngineResult -Task Refine -Answer (New-StructureAnswer -Body (New-IssueBody) -Estimate 3 -Priority 'P2')
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 15 -From refine

        Get-FakeStateLabel 15 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 15)
        $item = Get-FakeBoardItem 15
        $item.status   | Should -Be 'Backlog'
        $item.estimate | Should -Be 3
        $item.priority | Should -Be 'P2'
        $global:FakeGitHub.Board.Count | Should -Be 251
        @($global:FakeGitHub.CardAdds).Count | Should -Be 1 -Because 'an issue not on the board is added once'
        # One card read: the card added is remembered for the rest of the run (#650).
        @($global:FakeGitHub.CardReads) | Should -Be @(15)
        @($global:FakeGitHub.Calls | Where-Object { $_ -like 'gh project item-list*' -or $_ -match 'projectsV2/\d+/items' }) | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'on <Case>' -ForEach @(
        @{ Case = 'a user''s board adds the issue and sets its lane, estimate and priority with the board token alone'; User = $true; Token = 'board-token' }
        @{ Case = 'a user''s board without a board token refines the issue, leaves the board alone and warns once';     User = $true; Token = '' }
        @{ Case = 'an organization''s board adds the issue and sets its lane, estimate and priority with the App''s sign-in'; User = $false; Token = 'app-token' }
    ) {
        if ($User) { Set-JourneyUserBoard -NoToken:(-not $Token) } else { Set-JourneyBoard; $env:GITHUB_ACTIONS = 'true'; $env:GH_TOKEN = 'app-token' }
        Add-FakeIssue -Number 16 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-EngineResult -Task Refine -Answer (New-StructureAnswer -Body (New-IssueBody) -Estimate 3 -Priority 'P2')
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 16 -From refine

        Get-FakeStateLabel 16 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 16)
        (Get-CarrierState 16).estimate | Should -Be 3
        $item = Get-FakeBoardItem 16
        if (-not $Token) {
            $item | Should -BeNullOrEmpty
            @(Get-JourneyBoardWarnings) | Should -HaveCount 1
            Get-Content -Raw -LiteralPath (& (Get-Module Orchestrator) { $KanbanLogFile }) | Should -Not -Match 'Could not read project fields'
        } else {
            "$($item.status) $($item.estimate) $($item.priority)" | Should -Be 'Backlog 3 P2'
            @($global:FakeGitHub.CardReads) | Should -Be @(16)
            @($global:FakeGitHub.CardAdds) | Should -HaveCount 1
            @($global:FakeGitHub.SignIns | Where-Object { $_.Board -and $_.Token -ne $Token }) | Should -BeNullOrEmpty
            @($global:FakeGitHub.Calls | Where-Object { $_ -like 'gh project *' }) | Should -BeNullOrEmpty -Because 'no board call names the owner'
            if ($User) { Get-JourneyWrongSignIns | Should -BeNullOrEmpty }
        }
        Assert-JourneyClean
    }

    It 'without the board''s id <Case>' -ForEach @(
        @{ Case = 'finds an organization''s board by its number and adds the issue';   User = $false; Number = '5'; Lookups = 1; Reason = '' }
        @{ Case = 'finds a board that comes after the owner''s first 30';              User = $false; Number = '5'; Lookups = 1; Reason = ''; Ahead = 30 }
        @{ Case = 'names setup once when GitHub refuses the lookup of a user''s board'; User = $true;  Number = '5'; Lookups = 3; Reason = 'unknown owner type' }
        @{ Case = 'names setup once when the owner has no board of that number';       User = $false; Number = '6'; Lookups = 1; Reason = 'no board' }
    ) {
        if ($User) { Set-JourneyUserBoard } else { Set-JourneyBoard }
        $env:KANBAN_PROJECT_ID = $null
        $env:KANBAN_PROJECT_NUMBER = $Number
        $global:FakeGitHub.BoardsAhead = [int]$Ahead
        Add-FakeIssue -Number 17 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-EngineResult -Task Refine -Answer (New-StructureAnswer -Body (New-IssueBody) -Estimate 3 -Priority 'P2')
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 17 -From refine

        Get-FakeStateLabel 17 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 17)
        # Looked up once for the whole run, a refused lookup with its attempts.
        @($global:FakeGitHub.Calls | Where-Object { $_ -like 'gh project list *' }) | Should -HaveCount $Lookups
        $warnings = @(Get-Content -LiteralPath (& (Get-Module Orchestrator) { $KanbanLogFile }) | Where-Object { $_ -match 'setup\.ps1' })
        $item = Get-FakeBoardItem 17
        if ($Reason) {
            $warnings | Should -HaveCount 1
            $warnings[0] | Should -Match $Reason
            @($global:FakeGitHub.CardReads) + @($global:FakeGitHub.CardAdds) | Should -BeNullOrEmpty
        } else {
            $warnings | Should -BeNullOrEmpty
            "$($item.status) $($item.estimate) $($item.priority)" | Should -Be 'Backlog 3 P2'
        }
        Assert-JourneyClean
    }

    It 'refines an issue whose card GitHub refuses to add <Case>, with one warning per failed add that gives its reason' -ForEach @(
        @{ Case = 'to a board it does not know'; Reason = "Could not resolve to a node with the global id of 'PROJECT_GONE'"; Retried = $true
           Refuse = { $env:KANBAN_PROJECT_ID = 'PROJECT_GONE' } }
        # After the card read, every GraphQL call answers with errors and gh's exit code 0.
        @{ Case = 'in an answer that holds errors'; Reason = 'The board is full'; Retried = $false
           Refuse = { Set-FakeGhFailure -Match 'api graphql' -After 1 -Times 99 -Exit 0 -Message '{"data":{"addProjectV2ItemById":{"item":{"id":"ITEM_18"}}},"errors":[{"message":"The board is full"}]}' } }
    ) {
        Set-JourneyUserBoard
        & $Refuse
        Add-FakeIssue -Number 18 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-EngineResult -Task Refine -Answer (New-StructureAnswer -Body (New-IssueBody) -Estimate 3 -Priority 'P2')
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 18 -From refine

        Get-FakeStateLabel 18 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 18)
        $global:FakeGitHub.Board | Should -BeNullOrEmpty
        $attempts = if ($Retried) { & (Get-Module Orchestrator) { $script:GhRetryMaxAttempts } } else { 1 }
        # Every GraphQL call but the one card read is an attempt to add the card.
        @($global:FakeGitHub.CardReads) | Should -Be @(18)
        $adds = @($global:FakeGitHub.Calls | Where-Object { $_ -like 'gh api graphql *' }).Count - 1
        $warnings = @(Get-Content -LiteralPath (& (Get-Module Orchestrator) { $KanbanLogFile }) | Where-Object { $_ -match 'Could not add issue #18' })
        $warnings.Count | Should -BeGreaterThan 0
        $warnings.Count | Should -Be ($adds / $attempts)
        $warnings | ForEach-Object { $_ | Should -Match $Reason }
        Assert-JourneyClean
    }

    It 'gives the estimate call every value of the scale with its meaning' {
        Set-JourneyBoard
        Add-FakeIssue -Number 16 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-EngineResult -Task Refine -Answer (New-StructureAnswer -Body (New-IssueBody) -Estimate 3 -Priority 'P2')
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 16 -From refine

        Get-FakeStateLabel 16 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 16)
        # The call has no tools and cannot read the config: the prompt itself says what each value means.
        $prompt = @(Get-FakeEngineCalls -Task Refine | Where-Object Label -eq 'Refine body')[0].Prompt
        foreach ($meaning in '1=trivial single-file', '2=small bounded', '3=moderate multi-file',
                             '5=clear multi-component', '8=complex architectural', '13=large multi-area',
                             '21=epic requiring human collaboration') {
            $prompt | Should -Match ([regex]::Escape($meaning))
        }
        Assert-JourneyClean
    }

    It 'offers only P1 to P4 on a board that still has a P0 option, and gives an item at P0 a priority from the scale' {
        $global:FakeGitHub.Project = New-FakeProject -Priority @('P0', 'P1', 'P2', 'P3', 'P4')
        Set-JourneyBoard
        # An earlier setup wrote the P0 option's variable; nothing reads it any more.
        [System.Environment]::SetEnvironmentVariable('KANBAN_PRIORITY_OPT_P0', 'OPT_priority_P0')
        Add-FakeIssue -Number 14 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-FakeBoardItem -Issue 14 -Estimate 3 -Priority 'P0'
        Add-EngineResult -Task Refine -Answer (New-StructureAnswer -Body (New-IssueBody) -Priority 'P2')
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 14 -From refine

        Get-FakeStateLabel 14 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 14)
        $prompt = @(Get-FakeEngineCalls -Task Refine | Where-Object Label -eq 'Refine body')[0].Prompt
        $prompt | Should -Match 'ASSIGN priority using exactly one of: P1, P2, P3, P4 '
        $prompt | Should -Not -Match 'P0'
        $prompt | Should -Match 'Estimate already set'
        $item = Get-FakeBoardItem 14
        $item.priority | Should -Be 'P2'
        $item.estimate | Should -Be 3
        Assert-JourneyClean
    }

    It 'sets nothing when the engine gives a priority or an estimate off the scale' {
        Set-JourneyBoard
        Add-FakeIssue -Number 15 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-EngineResult -Task Refine -Answer (New-StructureAnswer -Body (New-IssueBody) -Estimate 4 -Priority 'P0')
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 15 -From refine

        Get-FakeStateLabel 15 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 15)
        $prompt = @(Get-FakeEngineCalls -Task Refine | Where-Object Label -eq 'Refine body')[0].Prompt
        $prompt | Should -Match 'ASSIGN estimate using exactly one of: 1, 2, 3, 5, 8, 13, 21 '
        $item = Get-FakeBoardItem 15
        $item.priority | Should -BeNullOrEmpty
        $item.estimate | Should -BeNullOrEmpty
        @($global:FakeGitHub.Changes | Where-Object { $_ -like '*Priority*' -or $_ -like '*Estimate*' }) | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'moves a board item that has no status yet to Backlog once, and refines the issue' {
        Set-JourneyBoard
        Add-FakeIssue -Number 12 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-FakeBoardItem -Issue 12 -NoStatus -Estimate 3 -Priority 'P2'
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 12 -From refine

        Get-FakeStateLabel 12 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 12)
        @($global:FakeGitHub.Changes | Where-Object { $_ -eq 'board item ITEM_12 Status = Backlog' }).Count | Should -Be 1
        (Get-FakeBoardItem 12).status | Should -Be 'Backlog'
        @(Get-FakeCommentHeadings 12 | Where-Object { $_ -like '🤖❌*' }) | Should -BeNullOrEmpty
        @(Get-FakeCommentHeadings 12)[-1] | Should -BeLike '🤖✅ Ready — refined, architected and planned*'
        Assert-JourneyClean
    }

    It 'asks the owner, records the answer from a comment, and queues the issue' {
        Add-FakeIssue -Number 8 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        $question = [ordered]@{
            text = 'Greet by first name or full name?'; raised_by = 'refine'
            decision = 'First name — because it reads friendlier'
            alternatives = @('Full name — formal', 'Whatever the visitor typed — no parsing')
        }
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer -Open @($question))
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 8 -From refine

        Get-FakeStateLabel 8 | Should -Be 'human:decision' -Because (Get-JourneyStory 8)
        (Get-FakeCommentHeadings 8)[-1] | Should -Be '🤖⏸ Needs your decision — 1 question(s) before this can be built:'
        (Get-FakeIssue 8).Body | Should -Match '### Waiting on you'

        # The owner answers in a plain comment; the comment entry point takes it from there.
        Add-FakeComment -Issue 8 -Body 'ok'
        Add-EngineResult -Task Refine -Answer (New-AnswerCheckAnswer -Answers @([ordered]@{ id = 1; status = 'answered'; decision = 'Greet by first name.' }))
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 8 -From comment

        Get-FakeStateLabel 8 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 8)
        $check = @(Get-FakeEngineCalls -Task Refine | Where-Object Label -eq 'Answer check')
        $check.Count | Should -Be 1
        $check[0].Schema | Should -Be (Get-RefineSchemaText 'answer-check.schema.json')
        $check[0].Tools | Should -BeNullOrEmpty
        $body = (Get-FakeIssue 8).Body
        $body | Should -Match '### Decided'
        $body | Should -Match 'Greet by first name or full name\? → Greet by first name\.'
        $body | Should -Not -Match '### Waiting on you'
        (Get-FakeCommentHeadings 8)[-1] | Should -BeLike '🤖✅ Ready — refined, architected and planned*'
        Assert-JourneyClean
    }

    It 'records the owner''s 1B and <Ends>' -ForEach @(
        @{ Ends = 'rewrites the acceptance criterion option B changes, with one old → new comment'; Rewrites = $true }
        @{ Ends = 'leaves the body''s lines and posts no rewrite comment when B changes no line'; Rewrites = $false }
    ) {
        Add-FakeIssue -Number 12 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        $question = [ordered]@{
            text = 'What does a request with a name get?'; raised_by = 'refine'
            decision = 'A greeting with that name — because it is what visitors asked for'
            alternatives = @('A greeting with the first name only — friendlier', 'The greeting of today — nothing changes')
        }
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer -Open @($question))
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)
        $null = Invoke-Orchestration -IssueNumber 12 -From refine
        Get-FakeStateLabel 12 | Should -Be 'human:decision' -Because (Get-JourneyStory 12)
        $before = (Get-FakeIssue 12).Body

        Add-FakeComment -Issue 12 -Body '1B' -Login 'owner-login'
        $old = '- [ ] A request with a name gets a greeting with that name.'
        $new = '- [ ] A request with a name gets a greeting with the first name only.'
        $changes = if ($Rewrites) { @([ordered]@{ question = 1; old = $old; new = $new }) } else { @() }
        Add-EngineResult -Task Refine -Answer (New-AnswerCheckAnswer -BodyChanges $changes -Answers @(
            [ordered]@{ id = 1; status = 'answered'; decision = 'A greeting with the first name only.'; option = 'B' }))
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 12 -From comment

        Get-FakeStateLabel 12 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 12)
        $decided = @((Get-CarrierState 12).decided_questions | Where-Object { $_.text -eq $question.text })
        $decided.Count | Should -Be 1
        $decided[0].chosen_option | Should -Be 'B'
        $decided[0].decided_by | Should -Be 'owner-login' -Because 'the answer is recorded under the name of who commented'
        # The owner's own lines: everything above the first section the orchestrator writes.
        $ownLines = { param($b) @(($b -split '<!-- [A-Z][A-Z-]*:BEGIN -->')[0].TrimEnd() -split "`n") }
        $expected = @(& $ownLines $before)
        if ($Rewrites) { $expected = @($expected | ForEach-Object { if ($_ -eq $old) { $new } else { $_ } }) }
        $after = (Get-FakeIssue 12).Body
        (& $ownLines $after) -join "`n" | Should -BeExactly ($expected -join "`n")
        $rewrite = @(Get-FakeComments 12 | Where-Object { $_.Body.StartsWith('🤖✏️') })
        if ($Rewrites) {
            $rewrite.Count | Should -Be 1
            $rewrite[0].Body | Should -Match ([regex]::Escape($old + ' `` → `` ' + $new))
            $rewrite[0].Body | Should -Match ([regex]::Escape("$($question.text) → A greeting with the first name only."))
        } else {
            $rewrite.Count | Should -Be 0
            $after | Should -Match ([regex]::Escape($old))
        }
        Assert-JourneyClean
    }

    It 'answers a reply that leaves a question open with a follow-up, and keeps the issue at human:decision' {
        Add-FakeIssue -Number 11 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        $first = [ordered]@{
            text = 'Greet by first name or full name?'; raised_by = 'refine'
            decision = 'First name — because it reads friendlier'
            alternatives = @('Full name — formal', 'Whatever the visitor typed — no parsing')
        }
        $second = [ordered]@{
            text = 'What does a visitor without a name see?'; raised_by = 'refine'
            decision = 'The greeting of today — because nothing changes for them'
            alternatives = @('A prompt to give a name — one more step', 'An error — strict')
        }
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer -Open @($first, $second))
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)
        $null = Invoke-Orchestration -IssueNumber 11 -From refine
        (Get-FakeCommentHeadings 11)[-1] | Should -Be '🤖⏸ Needs your decision — 2 question(s) before this can be built:' -Because (Get-JourneyStory 11)

        # The owner settles the first question only; the answer check asks again for the second.
        Add-FakeComment -Issue 11 -Body '1A. Not sure about the second one yet.'
        $followUp = 'Pick B (a prompt to give a name) or C (an error), or keep A.'
        Add-EngineResult -Task Refine -Answer (New-AnswerCheckAnswer -Answers @(
            [ordered]@{ id = 1; status = 'answered'; decision = 'Greet by first name.' }
            [ordered]@{ id = 2; status = 'open'; follow_up = $followUp }
        ))

        $null = Invoke-Orchestration -IssueNumber 11 -From comment

        Get-FakeStateLabel 11 | Should -Be 'human:decision' -Because (Get-JourneyStory 11)
        (Get-FakeCommentHeadings 11)[-1] | Should -Be '🤖⏸ Thanks — 1 answer(s) recorded. Still needed:'
        $ask = (Get-FakeComments 11)[-1].Body
        $ask | Should -Match ([regex]::Escape($second.text))
        $ask | Should -Match ([regex]::Escape($followUp))
        $ask | Should -Not -Match ([regex]::Escape($first.text))
        $body = (Get-FakeIssue 11).Body
        $body | Should -Match '### Waiting on you'
        $body | Should -Match 'Greet by first name or full name\? → Greet by first name\.'
        # Nothing new to plan while a question is open: the plan ran once, on the first pass.
        @(Get-FakeEngineCalls -Task Plan).Count | Should -Be 1
        Assert-JourneyClean
    }

    It 'refines and queues a failed issue when the owner starts refine for it by hand' {
        # A refine that failed before anything was written; the owner dispatches stage=refine.
        # agent:failed starts no refine in place: the run re-enters the issue, which clears
        # its label and dispatches refine.
        Add-FakeIssue -Number 17 -Title 'Greet the visitor by name' -Body (New-IssueBody) -Labels @('agent:failed')
        $null = Invoke-Orchestration -IssueNumber 17 -From refine
        Get-FakeStateLabel 17 | Should -BeNullOrEmpty -Because (Get-JourneyStory 17)
        @(Get-FakeDispatches | Where-Object { $_.Stage -eq 'refine' -and $_.Issue -eq 17 }).Count | Should -Be 1

        # The dispatched refine run.
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)
        $null = Invoke-Orchestration -IssueNumber 17 -From refine

        Get-FakeStateLabel 17 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 17)
        (Get-FakeIssue 17).Body | Should -Match '## Implementation Plan'
        @(Get-FakeCommentHeadings 17)[-1] | Should -BeLike '🤖✅ Ready — refined, architected and planned*'
        Assert-JourneyClean
    }

    It 'refines an issue the owner held for approval from the start, and keeps the hold for ship' {
        Add-FakeIssue -Number 18 -Title 'Greet the visitor by name' -Body (New-IssueBody) -Labels @('human:approval')
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 18 -From refine

        Get-FakeStateLabel 18 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 18)
        (Get-CarrierState 18).approval_required | Should -BeTrue
        @(Get-FakeCommentHeadings 18)[-1] | Should -BeLike '🤖✅ Ready — refined, architected and planned*'
        Assert-JourneyClean
    }

    It 'asks again for what is still open when the owner starts refine by hand on a failed issue that waits on answers' {
        Add-FakeIssue -Number 19 -Title 'Greet the visitor by name' -Body (New-WaitingIssueBody -Number 19) -Labels @('agent:failed')
        Add-FakeComment -Issue 19 -Body '1A. Not sure about the second one yet.'
        $null = Invoke-Orchestration -IssueNumber 19 -From refine
        @(Get-FakeDispatches | Where-Object { $_.Stage -eq 'refine' -and $_.Issue -eq 19 }).Count | Should -Be 1 -Because (Get-JourneyStory 19)

        # The dispatched refine run reads the reply.
        Add-EngineResult -Task Refine -Answer (New-PartialAnswer)
        $null = Invoke-Orchestration -IssueNumber 19 -From refine

        Get-FakeStateLabel 19 | Should -Be 'human:decision' -Because (Get-JourneyStory 19)
        @(Get-FakeCommentHeadings 19)[-1] | Should -Be '🤖⏸ Thanks — 1 answer(s) recorded. Still needed:'
        (Get-FakeIssue 19).Body | Should -Match 'Greet by first name or full name\? → Greet by first name\.'
        Get-FakeEngineCalls -Task Plan | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'fails an issue waiting on decisions when the engine breaks while it reads the owner''s reply' {
        Add-FakeIssue -Number 21 -Title 'Greet the visitor by name' -Body (New-WaitingIssueBody -Number 21) -Labels @('human:decision')
        Add-FakeComment -Issue 21 -Body 'ok'
        Add-EngineResult -Task Refine -During { throw 'The engine CLI stopped: broken pipe' }

        $null = Invoke-Orchestration -IssueNumber 21 -From comment

        Get-FakeStateLabel 21 | Should -Be 'agent:failed' -Because (Get-JourneyStory 21)
        @(Get-FakeCommentHeadings 21)[-1] | Should -Be '🤖❌ Orchestrator Error'
        (Get-FakeComments 21)[-1].Body | Should -Match 'broken pipe'
        Assert-JourneyClean
    }

    It 'processes nothing while the author of an answered issue cannot be read, and records the answer on the next run' {
        Add-FakeIssue -Number 26 -Title 'Greet the visitor by name' -Body (New-WaitingIssueBody -Number 26) -Labels @('human:decision')
        Add-FakeComment -Issue 26 -Body 'ok'
        Set-FakeGhFailure -Match 'issues/26 --jq .*association' -Times 3
        $before = @(Get-FakeComments 26).Count

        # GitHub fails the author read on every attempt: the run ends red, before anything is written.
        { Invoke-Orchestration -IssueNumber 26 -From comment } | Should -Throw '*Could not read the author of issue #26 after 3 attempts:*HTTP 503*'

        Get-FakeStateLabel 26 | Should -Be 'human:decision' -Because (Get-JourneyStory 26)
        @(Get-FakeComments 26).Count | Should -Be $before
        @(Get-FakeComments 26 | Where-Object { $_.Body -like '*outside contributor*' -or $_.Body -like '🤖❌*' }) | Should -BeNullOrEmpty
        Get-FakeEngineCalls | Should -BeNullOrEmpty

        # GitHub is healthy again: the next run reads the owner's comment that stayed and records it.
        Add-EngineResult -Task Refine -Answer (New-AnswerCheckAnswer -Answers @(
            [ordered]@{ id = 1; status = 'answered'; decision = 'Greet by first name.' }
            [ordered]@{ id = 2; status = 'answered'; decision = 'The greeting of today.' }))
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 26 -From comment

        Get-FakeStateLabel 26 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 26)
        @((Get-CarrierState 26).decided_questions.decision) | Should -Contain 'Greet by first name.'
        @((Get-CarrierState 26).decided_questions.decision) | Should -Contain 'The greeting of today.'
        (Get-FakeIssue 26).Body | Should -Match 'Greet by first name or full name\? → Greet by first name\.'
        Assert-JourneyClean
    }

    It 'posts the Orchestrator Error comment first, and ends the run red when the failed state cannot be set' {
        Add-FakeIssue -Number 25 -Title 'Greet the visitor by name' -Body (New-WaitingIssueBody -Number 25) -Labels @('human:decision')
        Add-FakeComment -Issue 25 -Body 'ok'
        # A merge lands mid-run: agent:failed is not allowed from agent:shipped, so the failed-state change throws.
        Add-EngineResult -Task Refine -During {
            Remove-FakeLabel -Number 25 -Label 'agent:refining'
            Add-FakeLabel -Number 25 -Label 'agent:shipped'
            throw 'The engine CLI stopped: broken pipe'
        }

        { Invoke-Orchestration -IssueNumber 25 -From comment } | Should -Throw "*transition from 'agent:shipped' to 'agent:failed' is not allowed*"

        Get-FakeStateLabel 25 | Should -Be 'agent:shipped' -Because (Get-JourneyStory 25)
        $errors = @(Get-FakeComments 25 | Where-Object { $_.Body -like '🤖❌ Orchestrator Error*' })
        $errors.Count | Should -Be 1
        $errors[0].Body | Should -Match 'broken pipe'
        Assert-JourneyClean
    }

    It 'ends the run red at agent:refining, asking the owner nothing, when the answer check gives no checked answer' {
        Add-FakeIssue -Number 23 -Title 'Greet the visitor by name' -Body (New-WaitingIssueBody -Number 23 -State @{ questions_asked_at = $script:AskedAt }) -Labels @('human:decision')
        Add-FakeComment -Issue 23 -Body 'ok'
        Add-EngineResult -Task Refine -Outcome no_answer

        { Invoke-Orchestration -IssueNumber 23 -From comment } | Should -Throw '*answer check returned no usable result*'

        Get-FakeStateLabel 23 | Should -Be 'agent:refining' -Because (Get-JourneyStory 23)
        @(Get-FakeComments 23).Body | Should -Be @('ok')
        $carrier = Get-CarrierState 23
        @($carrier.open_questions).Count | Should -Be 2
        ([datetime]$carrier.questions_asked_at).ToUniversalTime() | Should -Be ([datetime]$script:AskedAt).ToUniversalTime()
        Get-FakeEngineCalls -Task Plan | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'ends a partial answer whose follow-up cannot be posted red at agent:refining, and the recovery pass asks once what is still open' {
        Add-FakeIssue -Number 27 -Title 'Greet the visitor by name' -Body (New-WaitingIssueBody -Number 27 -State @{ questions_asked_at = $script:AskedAt }) -Labels @('human:decision')
        Add-FakeComment -Issue 27 -Body '1A. Not sure about the second one yet.'
        Add-EngineResult -Task Refine -Answer (New-PartialAnswer)
        Set-FakeGhFailure -Match 'POST repos/.*/issues/27/comments' -Body 'Thanks' -Times 3

        { Invoke-Orchestration -IssueNumber 27 -From comment } | Should -Throw '*Could not post a comment on #27 after 3 attempts*'

        # Nothing asked, so nothing saved: the same reply is judged against the same questions next time.
        Get-FakeStateLabel 27 | Should -Be 'agent:refining' -Because (Get-JourneyStory 27)
        $carrier = Get-CarrierState 27
        @($carrier.open_questions).Count | Should -Be 2
        @($carrier.decided_questions | Where-Object { $_ }) | Should -BeNullOrEmpty
        ([datetime]$carrier.questions_asked_at).ToUniversalTime() | Should -Be ([datetime]$script:AskedAt).ToUniversalTime()

        # No new comment: the recovery pass finds agent:refining quiet and restarts refine.
        Set-FakeIssueIdle -Number 27 -Minutes ((Get-OrchestratorSetting -Name StuckAfterMinutes) + 1)
        $null = Invoke-Reconciliation
        @(Get-FakeDispatches | Where-Object { $_.Stage -eq 'refine' -and $_.Issue -eq 27 }).Count | Should -Be 1 -Because (Get-JourneyStory 27)
        Add-EngineResult -Task Refine -Answer (New-PartialAnswer)
        $null = Invoke-Orchestration -IssueNumber 27 -From refine

        Get-FakeStateLabel 27 | Should -Be 'human:decision' -Because (Get-JourneyStory 27)
        $asks = @(Get-FakeComments 27 | Where-Object { $_.Body.StartsWith('🤖⏸') })
        $asks.Count | Should -Be 1
        $asks[0].Body | Should -BeLike '🤖⏸ Thanks — 1 answer(s) recorded. Still needed:*'
        $asks[0].Body | Should -Not -Match ([regex]::Escape('Greet by first name or full name?'))
        $carrier = Get-CarrierState 27
        @($carrier.decided_questions).decision | Should -Be @('Greet by first name.')
        @($carrier.open_questions).text | Should -Be @('What does a visitor without a name see?')
        @(Get-FakeTransitions | Where-Object { $_.Issue -eq 27 })[-1].To | Should -Be 'human:decision'
        Assert-JourneyClean
    }

    It 'records "1A" and the "2B" the owner posts while the first is being checked' {
        Add-FakeIssue -Number 28 -Title 'Greet the visitor by name' -Body (New-WaitingIssueBody -Number 28 -State @{ questions_asked_at = $script:AskedAt }) -Labels @('human:decision')
        Add-FakeComment -Issue 28 -Body '1A'
        Add-EngineResult -Task Refine -Answer (New-PartialAnswer) -During {
            Add-FakeComment -Issue 28 -Body '2B'
            $global:SecondReplyAt = (Get-Date).ToUniversalTime()
            $global:FakeGitHub.Comments[-1].CreatedAt = $global:SecondReplyAt.ToString('yyyy-MM-ddTHH:mm:ssZ')
        }
        $null = Invoke-Orchestration -IssueNumber 28 -From comment
        # Stamped with the moment the replies were read, before "2B" was posted.
        ([datetime](Get-CarrierState 28).questions_asked_at).ToUniversalTime() | Should -BeLessThan $global:SecondReplyAt -Because (Get-JourneyStory 28)

        # The "2B" comment's own run.
        Add-EngineResult -Task Refine -Answer (New-AnswerCheckAnswer -Answers @(
            [ordered]@{ id = 1; status = 'answered'; decision = 'An error.'; option = 'B' }))
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)
        $null = Invoke-Orchestration -IssueNumber 28 -From comment

        Get-FakeStateLabel 28 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 28)
        @(Get-FakeEngineCalls -Task Refine | Where-Object Label -eq 'Answer check')[-1].Prompt | Should -Match '\b2B\b'
        @((Get-CarrierState 28).decided_questions.decision) | Should -Contain 'Greet by first name.'
        @((Get-CarrierState 28).decided_questions.decision) | Should -Contain 'An error.'
        Assert-JourneyClean
    }

    It 'brings an issue body without the template''s headings into the template''s shape' {
        Add-FakeIssue -Number 12 -Title 'Greet the visitor by name' -Body 'Visitors should be greeted by name on the home page.'
        $shaped = New-TemplateBody -Text 'Visitors are greeted by name on the home page.'
        Add-EngineResult -Task Refine -Answer (New-StructureAnswer -Body $shaped)
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 12 -From refine

        Get-FakeStateLabel 12 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 12)
        $body = (Get-FakeIssue 12).Body
        foreach ($name in $script:Headings.Name) { $body | Should -Match ([regex]::Escape("**$name**:")) }
        $body | Should -Not -Match 'Visitors should be greeted by name on the home page\.'
        $body | Should -Match '## Agent Brief'
        Get-FakeCommentHeadings 12 | Should -Contain '· refined — body structured, open_questions=0'
        # The rewrite is asked for against the template itself.
        $rewrite = @(Get-FakeEngineCalls -Task Refine | Where-Object Label -eq 'Refine body')
        $rewrite.Count | Should -Be 1
        foreach ($name in $script:Headings.Name) { $rewrite[0].Prompt | Should -Match ([regex]::Escape("**$name**")) }
        Assert-JourneyClean
    }

    # The structure call's result is its checked answer, whatever text the reply around it
    # holds: the same answer gives the same body, estimate and priority.
    It 'structures the body and sets the estimate and priority from the checked answer when the reply text <Case>' -ForEach @(
        @{ Case = 'is empty';                             Reply = '' }
        @{ Case = 'is prose naming other values';         Reply = 'Here is the refined issue — I would say 13 points, priority P4.' }
        @{ Case = 'is fenced JSON with other values';     Reply = "``````json`n{`"body`":`"Something else entirely.`",`"estimate`":21,`"priority`":`"P4`"}`n``````" }
    ) {
        Set-JourneyBoard
        Add-FakeIssue -Number 18 -Title 'Greet the visitor by name' -Body 'Visitors should be greeted by name on the home page.'
        $shaped = New-TemplateBody -Text 'Visitors are greeted by name on the home page.'
        Add-EngineResult -Task Refine -Reply $Reply -Answer (New-StructureAnswer -Body $shaped -Estimate 3 -Priority 'P2')
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 18 -From refine

        Get-FakeStateLabel 18 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 18)
        $body = (Get-FakeIssue 18).Body
        $body | Should -Match ([regex]::Escape($shaped))
        $body | Should -Not -Match 'Something else entirely'
        $item = Get-FakeBoardItem 18
        $item.estimate | Should -Be 3
        $item.priority | Should -Be 'P2'
        (Get-CarrierState 18).estimate | Should -Be 3
        Get-FakeCommentHeadings 18 | Should -Contain '· refined — body structured, estimate=3, priority=P2, open_questions=0'
        # The call asks for the refine skill's structure answer; the prompt no longer spells a JSON shape.
        $call = @(Get-FakeEngineCalls -Task Refine | Where-Object Label -eq 'Refine body')
        $call[0].Schema | Should -Be (Get-RefineSchemaText 'structure.schema.json')
        $call[0].Prompt | Should -Not -Match 'Return ONLY valid JSON'
        Assert-JourneyClean
    }

    # Refine is the one gate for the issue format (#539): an issue opened over REST with
    # one line of prose ends with every template heading, in template order, whatever the
    # engine's rewrite gives back.
    It 'gives an issue opened over REST every template heading when the engine''s body <Case>' -ForEach @(
        @{ Case = 'leaves one out';                     Unparsed = $false; Change = 'body structured' }
        @{ Case = 'comes with no checked answer';       Unparsed = $true;  Change = 'headings added' }
    ) {
        $prose = 'Visitors should be greeted by name on the home page.'
        Add-FakeIssue -Number 17 -Title 'Greet the visitor by name' -Body $prose
        $left  = $script:Headings[1]
        if ($Unparsed) {
            # The run finishes without a checked answer: the warning, and on to the questioning.
            Add-EngineResult -Task Refine -Outcome no_answer -Reply 'The body is ready, but here it is in prose, not JSON.'
        } else {
            $kept = (New-TemplateBody -Text 'Visitors are greeted by name.') -split "`n(?=\*\*)" |
                Where-Object { $_ -notmatch "^\*\*$([regex]::Escape($left.Name))\*\*" }
            Add-EngineResult -Task Refine -Answer (New-StructureAnswer -Body ($kept -join "`n"))
        }
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 17 -From refine

        Get-FakeStateLabel 17 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 17)
        $body = (Get-FakeIssue 17).Body
        $at = foreach ($name in $script:Headings.Name) {
            $m = [regex]::Match($body, '(?m)^' + [regex]::Escape("**$name**:"))
            $m.Success | Should -BeTrue -Because "the body carries the template heading '$name'"
            $m.Index
        }
        @($at) | Should -Be @($at | Sort-Object) -Because 'the headings stand in template order'
        $body | Should -Match ([regex]::Escape("**$($left.Name)**:"))
        if ($Unparsed) {
            $body | Should -Match ([regex]::Escape($prose)) -Because 'the owner''s words are kept'
            $log = Get-Content -Raw (& (Get-Module Orchestrator) { $KanbanLogFile })
            $log | Should -Match 'could not parse structured-output response — falling through to the questioning'
        }
        Get-FakeCommentHeadings 17 | Should -Contain "· refined — $Change, open_questions=0"
        # The questioning reads the body with every heading.
        $questioning = @(Get-FakeEngineCalls -Task Refine | Where-Object Label -eq 'Questioning')
        foreach ($name in $script:Headings.Name) { $questioning[0].Prompt | Should -Match ([regex]::Escape("**$name**")) }
        Assert-JourneyClean
    }

    It 'stops a follow-up that waits on the owner at human:decision until the owner answers, and never asks again' {
        $note = & (Get-Module Orchestrator) { Format-OwnerWaitNote -Reason 'The owner supplies the font files.' }
        Add-FakeIssue -Number 44 -Title 'Set the title page in the brand fonts' -Body ((New-TemplateBody -Text 'The title page uses the brand fonts.') + "`n`n$note`n`nParent: #40")
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 44 -From refine

        Get-FakeStateLabel 44 | Should -Be 'human:decision' -Because (Get-JourneyStory 44)
        $ask = (Get-FakeComments 44)[-1].Body
        $ask | Should -Match 'This follow-up waits on you: The owner supplies the font files\. Is it met\?'
        $ask | Should -Match 'A — recommended:\*\* Wait until the owner confirms it is met'

        # The owner's answer releases it as usual.
        Add-FakeComment -Issue 44 -Body '1B — the fonts are in the repository now.'
        Add-EngineResult -Task Refine -Answer (New-AnswerCheckAnswer -Answers @([ordered]@{ id = 1; status = 'answered'; decision = 'The fonts are in the repository — build it.' }))
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)
        $null = Invoke-Orchestration -IssueNumber 44 -From comment

        Get-FakeStateLabel 44 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 44)
        @((Get-CarrierState 44).open_questions).Count | Should -Be 0
        Assert-JourneyClean
    }

    It 'splits an issue estimated as an epic into child issues written in the template''s shape, tracked by them and never queued itself' {
        $threshold = Get-OrchestratorSetting -Name DecomposeThreshold
        Add-FakeIssue -Number 13 -Title 'Greet visitors on every page' -Body (New-IssueBody) -Estimate $threshold -Priority 'P2'
        # An unrelated open issue: the duplicate search before each child must not match it.
        Add-FakeIssue -Number 20 -Title 'Export the report as a spreadsheet' -Body 'The monthly report can be downloaded.'
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        $children = @('Greet by name on the home page', 'Greet by name on the about page', 'Greet by name on the contact page')
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PrdAnswer -Titles $children)

        $null = Invoke-Orchestration -IssueNumber 13 -From refine

        $headings = Get-FakeCommentHeadings 13
        $headings | Should -Contain '🤖 Plan — Lean PRD published' -Because (Get-JourneyStory 13)
        $headings | Should -Contain '🤖 Plan — decomposition complete'
        (Get-FakeIssue 13).Body | Should -Match '## Lean PRD'
        $created = @($global:FakeGitHub.Issues.Values | Where-Object { $_.Number -notin 13, 20 })
        @($created.Title) | Should -Be $children
        foreach ($child in $created) {
            foreach ($name in $script:Headings.Name) { $child.Body | Should -Match ([regex]::Escape("**$name**:")) }
            # Only the template's headings: no label, estimate or priority line — refine sizes a child.
            $child.Body | Should -Not -Match '(?m)^(LABELS|ESTIMATE|PRIORITY):'
            $child.Body | Should -Match ('\A' + [regex]::Escape("**$($script:Headings[0].Name)**:"))
            $child.Body.TrimEnd() | Should -Match 'Parent: #13\z'
            # A child carries no label: it is refined on open like any issue.
            Get-FakeStateLabel $child.Number | Should -BeNullOrEmpty
            @($child.Labels) | Should -BeNullOrEmpty
        }
        # No implementation plan of its own: the children are the plan.
        (Get-FakeIssue 13).Body | Should -Not -Match '## Implementation Plan'

        # The parent is tracked by its children: agent:split, never agent:backlog, with the
        # children's numbers in its carrier and named in one signal comment.
        Get-FakeStateLabel 13 | Should -Be 'agent:split' -Because (Get-JourneyStory 13)
        @(Get-FakeTransitions | Where-Object { $_.Issue -eq 13 -and $_.To -eq 'agent:backlog' }) | Should -BeNullOrEmpty
        @(Get-FakeRuns) | Should -BeNullOrEmpty -Because 'no agent:backlog label event starts an implement run of the parent'
        @((Get-CarrierState 13).children) | Should -Be @($created.Number)
        $headings[-1] | Should -BeLike '🤖🧩 Split — this issue is tracked by its child issues*'
        $split = (Get-FakeComments 13)[-1].Body
        foreach ($child in $created) { $split | Should -Match "#$($child.Number)\b" }

        # The children are refined and queued on their own; the queue takes the first child.
        foreach ($child in $created) { Add-FakeLabel -Number $child.Number -Label 'agent:backlog' }
        Get-NextQueuedIssue | Should -Be ($created[0].Number)

        # Once every child is closed, the recovery pass closes the parent with one note.
        foreach ($child in $created) { Close-FakeIssue -Number $child.Number }
        $null = Invoke-Reconciliation -AfterRun
        Get-FakeStateLabel 13 | Should -BeNullOrEmpty -Because (Get-JourneyStory 13)
        (Get-FakeIssue 13).State | Should -Be 'CLOSED'
        $done = @(Get-FakeComments 13 | Where-Object { $_.Body -like '🤖⏹ Closed without a merge*' })
        $done.Count | Should -Be 1
        $done[0].Body | Should -Match 'every child is now closed'
        foreach ($child in $created) { $done[0].Body | Should -Match ([regex]::Escape("#$($child.Number) — $($child.Title) (completed)")) }
        # The owner decided nothing: no child carries inherited decisions.
        foreach ($child in $created) { $child.Body | Should -Not -Match 'INHERITED-DECISIONS' }
        Assert-JourneyClean
    }

    It 'splits an epic the owner decided on into children that each hold the owner''s decision and the parent''s number, never refine''s' {
        $threshold = Get-OrchestratorSetting -Name DecomposeThreshold
        # The owner decided the time limit on the parent before it was split (an answer the
        # answer check recorded under their login); the questioning adds refine's own.
        $owner = [ordered]@{ text = 'Time limit per test?'; raised_by = 'refine'; decided_by = 'owner-login'
            decision = '5 seconds'; timestamp = '2026-12-20T10:00:00Z' }
        Add-FakeIssue -Number 13 -Title 'Greet visitors on every page' -Estimate $threshold -Priority 'P2' `
            -Body (New-PlannedIssueBody -Number 13 -Unplanned -State @{ decided_questions = @($owner) })
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        $children = @('Greet by name on the home page', 'Greet by name on the about page', 'Greet by name on the contact page')
        Add-EngineResult -Task Plan -Answer (New-PrdAnswer -Titles $children)

        $null = Invoke-Orchestration -IssueNumber 13 -From refine

        # Both decisions are in the parent's carrier: the owner's and refine's.
        @((Get-CarrierState 13).decided_questions.decided_by) | Should -Contain 'owner-login'
        @((Get-CarrierState 13).decided_questions.decided_by) | Should -Contain 'refine'

        Get-FakeStateLabel 13 | Should -Be 'agent:split' -Because (Get-JourneyStory 13)
        $created = @($global:FakeGitHub.Issues.Values | Where-Object { $_.Number -ne 13 })
        @($created.Title) | Should -Be $children
        foreach ($child in $created) {
            $body = $child.Body
            $begin = $body.IndexOf('<!-- INHERITED-DECISIONS:BEGIN -->')
            $begin | Should -BeGreaterThan $body.IndexOf("**$($script:Headings[-1].Name)**:") -Because 'the decisions follow the template sections'
            $body.IndexOf('<!-- INHERITED-DECISIONS:END -->') | Should -BeLessThan $body.IndexOf('Parent: #13')
            $body | Should -Match ([regex]::Escape('Decided by the owner on parent #13; they apply where they concern this issue:'))
            $body | Should -Match ([regex]::Escape('- Time limit per test? → 5 seconds (#13)'))
            $body | Should -Not -Match ([regex]::Escape('Where is the name read from?')) -Because 'refine''s own decision is not copied'
            $body.TrimEnd() | Should -Match 'Parent: #13\z'
        }
        Assert-JourneyClean
    }

    It 'asks the open question of an epic before it is split, and splits it after the answer into children that each hold the decision' {
        $threshold = Get-OrchestratorSetting -Name DecomposeThreshold
        Add-FakeIssue -Number 13 -Title 'Greet visitors on every page' -Body (New-IssueBody) -Estimate $threshold -Priority 'P2'
        $question = [ordered]@{
            text = 'Greet by first name or full name?'; raised_by = 'refine'
            decision = 'First name — because it reads friendlier'
            alternatives = @('Full name — formal', 'Whatever the visitor typed — no parsing')
        }
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer -Open @($question))
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)

        $null = Invoke-Orchestration -IssueNumber 13 -From refine

        # Held on the question: asked, and no child opened, no PRD synthesised.
        Get-FakeStateLabel 13 | Should -Be 'human:decision' -Because (Get-JourneyStory 13)
        (Get-FakeCommentHeadings 13)[-1] | Should -Be '🤖⏸ Needs your decision — 1 question(s) before this can be built:'
        @($global:FakeGitHub.Issues.Keys).Count | Should -Be 1 -Because 'no child is opened while a question is open'
        @(Get-FakeEngineCalls -Task Plan) | Should -BeNullOrEmpty
        (Get-CarrierState 13).readiness.planned.done | Should -Not -BeTrue
        @((Get-CarrierState 13).children) | Should -BeNullOrEmpty

        # The owner answers; the epic is split, and every child holds the decision.
        Add-FakeComment -Issue 13 -Body '1A'
        Add-EngineResult -Task Refine -Answer (New-AnswerCheckAnswer -Answers @([ordered]@{ id = 1; status = 'answered'; decision = 'Greet by first name.' }))
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        $children = @('Greet by name on the home page', 'Greet by name on the about page', 'Greet by name on the contact page')
        Add-EngineResult -Task Plan -Answer (New-PrdAnswer -Titles $children)

        $null = Invoke-Orchestration -IssueNumber 13 -From comment

        Get-FakeStateLabel 13 | Should -Be 'agent:split' -Because (Get-JourneyStory 13)
        $created = @($global:FakeGitHub.Issues.Values | Where-Object { $_.Number -ne 13 })
        @($created.Title) | Should -Be $children
        foreach ($child in $created) {
            $child.Body | Should -Match ([regex]::Escape('<!-- INHERITED-DECISIONS:BEGIN -->'))
            $child.Body | Should -Match ([regex]::Escape('- Greet by first name or full name? → Greet by first name. (#13)'))
            $child.Body | Should -Not -Match 'Planner note' -Because 'no question is open at the split'
            $child.Body.TrimEnd() | Should -Match 'Parent: #13\z'
        }
        Assert-JourneyClean
    }

    # The PRD synthesis's result is its checked answer, whatever text the reply around it holds.
    It 'splits an epic into the children of the PRD''s checked answer when the reply text <Case>' -ForEach @(
        @{ Case = 'is empty';                         Reply = '' }
        @{ Case = 'is prose';                         Reply = 'Here is the PRD you asked for: three children, home page first.' }
        @{ Case = 'is fenced JSON with other children'; Reply = "``````json`n{`"problem_statement`":`"x`",`"children`":[{`"title`":`"Something else`",`"needs_owner`":true,`"sections`":{}}]}`n``````" }
    ) {
        $threshold = Get-OrchestratorSetting -Name DecomposeThreshold
        Add-FakeIssue -Number 13 -Title 'Greet visitors on every page' -Body (New-IssueBody) -Estimate $threshold -Priority 'P2'
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        $children = @('Greet by name on the home page', 'Greet by name on the about page', 'Greet by name on the contact page')
        Add-EngineResult -Task Plan -Reply $Reply -Answer (New-PrdAnswer -Titles $children)

        $null = Invoke-Orchestration -IssueNumber 13 -From refine

        Get-FakeStateLabel 13 | Should -Be 'agent:split' -Because (Get-JourneyStory 13)
        $created = @($global:FakeGitHub.Issues.Values | Where-Object { $_.Number -ne 13 })
        @($created.Title) | Should -Be $children
        foreach ($child in $created) { $child.Body | Should -Not -Match 'Planner note' }
        (Get-FakeIssue 13).Body | Should -Match '\*\*Problem Statement\*\*\s+Visitors want to be greeted by name on every page\.'
        # The call asks for the plan skill's PRD answer; the prompt still names the template's headings.
        $call = @(Get-FakeEngineCalls -Task Plan | Where-Object Label -eq 'PRD synthesis')
        $call.Count | Should -Be 1
        $call[0].Schema | Should -Be (Get-Content -Raw (Join-Path $PSScriptRoot '../../.agents/skills/plan/prd.schema.json') | ConvertFrom-Json | ConvertTo-Json -Depth 20 -Compress)
        $call[0].Prompt | Should -Not -Match 'Return ONLY valid JSON'
        foreach ($name in $script:Headings.Name) { $call[0].Prompt | Should -Match ([regex]::Escape("`"$name`"")) }
        Assert-JourneyClean
    }

    It 'retries a split whose PRD synthesis gives no checked answer, and opens no child' {
        $threshold = Get-OrchestratorSetting -Name DecomposeThreshold
        $retries   = Get-OrchestratorSetting -Name MaxRetries
        Add-FakeIssue -Number 13 -Title 'Greet visitors on every page' -Body (New-IssueBody) -Estimate $threshold -Priority 'P2'
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        foreach ($i in 1..$retries) { Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer) }
        # A valid PRD in the reply text is never read in place of the checked answer.
        $text = New-PrdAnswer -Titles @('Home page', 'About page', 'Contact page') | ConvertTo-Json -Depth 8 -Compress
        foreach ($i in 1..$retries) { Add-EngineResult -Task Plan -Outcome no_answer -Reply "``````json`n$text`n``````" }

        $null = Invoke-Orchestration -IssueNumber 13 -From refine

        Get-FakeStateLabel 13 | Should -Be 'agent:failed' -Because (Get-JourneyStory 13)
        (Get-FakeComments 13)[-1].Body | Should -Match 'PRD synthesis gave no checked answer'
        @($global:FakeGitHub.Issues.Keys).Count | Should -Be 1 -Because 'no child is opened'
        (Get-CarrierState 13).readiness.planned.done | Should -Not -BeTrue
        @(Get-FakeTransitions | Where-Object { $_.Issue -eq 13 -and $_.To -in 'agent:backlog', 'agent:split' }) | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    # Plan decides the blast radius on the carrier's record, never on the wording of the
    # Architecture Impact section: -During rewrites the issue while the PRD synthesis runs,
    # before plan reads the blast radius.
    It 'flags every child for the owner only when the carrier''s blast radius is wide: <Case>' -ForEach @(
        @{ Case = 'the section reworded to read wide, the record narrow'; Change = 'markdown'; NeedsOwner = $false }
        @{ Case = 'the section unchanged, the record a failed analysis';  Change = 'record';   NeedsOwner = $true }
    ) {
        $threshold = Get-OrchestratorSetting -Name DecomposeThreshold
        Add-FakeIssue -Number 13 -Title 'Greet visitors on every page' -Body (New-IssueBody) -Estimate $threshold -Priority 'P2'
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        $during = if ($Change -eq 'markdown') {
            { $issue = Get-FakeIssue 13
              $issue.Body = $issue.Body -replace '\*\*At-risk:\*\*[^\n]*', '**At-risk:** greeting (fan-in=9)' -replace '\*\*Recommendation:\*\*[^\n]*', '**Recommendation:** refactor first' }
        } else {
            { $issue = Get-FakeIssue 13
              $issue.Body = $issue.Body -replace '"failed":\s*false', '"failed": true' }
        }
        Add-EngineResult -Task Plan -Answer (New-PrdAnswer -Titles @('Home page', 'About page', 'Contact page')) -During $during

        $null = Invoke-Orchestration -IssueNumber 13 -From refine

        Get-FakeStateLabel 13 | Should -Be 'agent:split' -Because (Get-JourneyStory 13)
        $record = (Get-CarrierState 13).blast_radius
        $record.failed | Should -Be ($Change -eq 'record')
        if ($Change -eq 'markdown') { (Get-FakeIssue 13).Body | Should -Match '\*\*At-risk:\*\* greeting \(fan-in=9\)' }
        $created = @($global:FakeGitHub.Issues.Values | Where-Object { $_.Number -ne 13 })
        $created.Count | Should -Be 3
        foreach ($child in $created) {
            if ($NeedsOwner) { $child.Body | Should -Match 'Planner note: wide blast radius' }
            else             { $child.Body | Should -Not -Match 'Planner note' }
        }
        Assert-JourneyClean
    }

    It 'creates no second set of children when the plan runs again on a split parent' {
        $threshold = Get-OrchestratorSetting -Name DecomposeThreshold
        # The run that split it stopped before it labelled the parent: still agent:refining,
        # with the children recorded and planned.
        $body = New-PlannedIssueBody -Number 13 -State @{ children = @(31, 32, 33) }
        Add-FakeIssue -Number 13 -Title 'Greet visitors on every page' -Body $body -Labels @('agent:refining') -Estimate $threshold -Priority 'P2'
        foreach ($n in 31..33) { Add-FakeIssue -Number $n -Title "Child $n" -Body "Parent: #13" }
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)

        $null = Invoke-Orchestration -IssueNumber 13 -From refine

        Get-FakeStateLabel 13 | Should -Be 'agent:split' -Because (Get-JourneyStory 13)
        @($global:FakeGitHub.Issues.Keys).Count | Should -Be 4
        Get-FakeEngineCalls -Task Plan | Should -BeNullOrEmpty
        @((Get-CarrierState 13).children) | Should -Be @(31, 32, 33)
        Assert-JourneyClean
    }

    It 'retries a split that could create no child issue, and never marks the parent planned' {
        $threshold = Get-OrchestratorSetting -Name DecomposeThreshold
        $retries   = Get-OrchestratorSetting -Name MaxRetries
        Add-FakeIssue -Number 13 -Title 'Greet visitors on every page' -Body (New-IssueBody) -Estimate $threshold -Priority 'P2'
        $global:FakeGitHub.RefuseIssueCreate = $true
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        foreach ($i in 1..$retries) { Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer) }
        foreach ($i in 1..$retries) { Add-EngineResult -Task Plan -Answer (New-PrdAnswer -Titles @('Home page', 'About page', 'Contact page')) }

        $null = Invoke-Orchestration -IssueNumber 13 -From refine

        Get-FakeStateLabel 13 | Should -Be 'agent:failed' -Because (Get-JourneyStory 13)
        @(Get-FakeCommentHeadings 13)[-1] | Should -BeLike "🤖❌ Refine failed after $retries attempts at plan*"
        (Get-FakeComments 13)[-1].Body | Should -Match 'no child issue could be created'
        (Get-CarrierState 13).readiness.planned.done | Should -Not -BeTrue
        (Get-CarrierState 13).PSObject.Properties['children'] | Should -BeNullOrEmpty
        @(Get-FakeTransitions | Where-Object { $_.Issue -eq 13 -and $_.To -in 'agent:backlog', 'agent:split' }) | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'retries a split whose PRD synthesis gives zero children, and never hands the epic on to a build' {
        $threshold = Get-OrchestratorSetting -Name DecomposeThreshold
        $retries   = Get-OrchestratorSetting -Name MaxRetries
        Add-FakeIssue -Number 13 -Title 'Greet visitors on every page' -Body (New-IssueBody) -Estimate $threshold -Priority 'P2'
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        foreach ($i in 1..$retries) { Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer) }
        foreach ($i in 1..$retries) { Add-EngineResult -Task Plan -Answer (New-PrdAnswer -Titles @()) }

        $null = Invoke-Orchestration -IssueNumber 13 -From refine

        Get-FakeStateLabel 13 | Should -Be 'agent:failed' -Because (Get-JourneyStory 13)
        (Get-FakeComments 13)[-1].Body | Should -Match 'PRD synthesis returned zero children'
        (Get-CarrierState 13).readiness.planned.done | Should -Not -BeTrue
        @(Get-FakeTransitions | Where-Object { $_.Issue -eq 13 -and $_.To -in 'agent:backlog', 'agent:split' }) | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'splits an epic whose estimate only the carrier records, when the board read fails' {
        $threshold = Get-OrchestratorSetting -Name DecomposeThreshold
        # Refine estimated it at the threshold before; this run the board cannot be read.
        Add-FakeIssue -Number 40 -Title 'Greet visitors on every page' -Body (New-PlannedIssueBody -Number 40 -Unplanned -State @{ estimate = $threshold })
        Set-JourneyBoard
        $global:FakeGitHub.RefuseBoard = $true
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        $children = @('Greet by name on the home page', 'Greet by name on the about page', 'Greet by name on the contact page')
        Add-EngineResult -Task Plan -Answer (New-PrdAnswer -Titles $children)

        $null = Invoke-Orchestration -IssueNumber 40 -From refine

        Get-FakeStateLabel 40 | Should -Be 'agent:split' -Because (Get-JourneyStory 40)
        $created = @($global:FakeGitHub.Issues.Values | Where-Object { $_.Number -ne 40 })
        @($created.Title) | Should -Be $children
        @((Get-CarrierState 40).children) | Should -Be @($created.Number)
        (Get-CarrierState 40).estimate | Should -Be $threshold
        @(Get-FakeRuns) | Should -BeNullOrEmpty -Because 'no implement run of the epic is queued'
        @(Get-FakeTransitions | Where-Object { $_.Issue -eq 40 -and $_.To -eq 'agent:backlog' }) | Should -BeNullOrEmpty
        (Get-FakeIssue 40).Body | Should -Not -Match '## Implementation Plan'
        # The failed card read is tried its attempts once and never again this run: every lane
        # move and field write is skipped, and nothing is added to a board it could not read.
        $attempts = & (Get-Module Orchestrator) { $script:GhRetryMaxAttempts }
        $global:FakeGitHub.CardReads.Count | Should -Be $attempts
        @($global:FakeGitHub.CardEdits) + @($global:FakeGitHub.CardAdds) | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'splits an epic when an open issue shares its key terms but covers none of its requirements' {
        $threshold = Get-OrchestratorSetting -Name DecomposeThreshold
        Add-FakeIssue -Number 41 -Title 'Greet visitors on every page' -Body (New-IssueBody) -Estimate $threshold -Priority 'P2'
        Add-FakeIssue -Number 42 -Title 'Greet visitors every morning with the weather' -Body 'The home page shows the weather.'
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer ([pscustomobject]@{ overlaps = @() })
        Add-EngineResult -Task Plan -Answer (New-PrdAnswer -Titles @('Home page', 'About page', 'Contact page'))

        $null = Invoke-Orchestration -IssueNumber 41 -From refine

        Get-FakeStateLabel 41 | Should -Be 'agent:split' -Because (Get-JourneyStory 41)
        # The candidate was judged against the requirements, in one checked call.
        $judged = @(Get-FakeEngineCalls -Task Plan | Where-Object Label -eq 'Plan dedupe')
        $judged.Count | Should -Be 1
        $judged[0].Schema | Should -Be (Get-Content -Raw (Join-Path $PSScriptRoot '../../.agents/skills/plan/dedupe.schema.json') | ConvertFrom-Json | ConvertTo-Json -Depth 20 -Compress)
        $judged[0].Prompt | Should -Match ([regex]::Escape('issue #42: Greet visitors every morning with the weather'))
        $judged[0].Prompt | Should -Match ([regex]::Escape('1. The greeting names the visitor when the request carries a name.'))
        @(Get-FakeCommentHeadings 41 | Where-Object { $_ -like '🤖❌*' -or $_ -like '🤖⏸*' }) | Should -BeNullOrEmpty
        Get-FakeIssue 42 | ForEach-Object State | Should -Be 'OPEN'
        Assert-JourneyClean
    }

    It 'holds an epic at human:decision when an open issue covers one of its requirements, and runs nothing after plan' {
        $threshold = Get-OrchestratorSetting -Name DecomposeThreshold
        Add-FakeIssue -Number 41 -Title 'Greet visitors on every page' -Body (New-IssueBody) -Estimate $threshold -Priority 'P2'
        Add-FakeIssue -Number 42 -Title 'Greet visitors by name on every page' -Body 'The greeting names the visitor.'
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-DedupeOverlap -Ref 42)

        $null = Invoke-Orchestration -IssueNumber 41 -From refine

        Get-FakeStateLabel 41 | Should -Be 'human:decision' -Because (Get-JourneyStory 41)
        $asks = @(Get-FakeComments 41 | Where-Object { $_.Body -like '🤖⏸*' })
        $asks.Count | Should -Be 1
        $ask = $asks[0].Body
        $ask | Should -Match ([regex]::Escape('#42 Greet visitors by name on every page — The greeting names the visitor when the request carries a name.'))
        $ask | Should -Match ([regex]::Escape('**A — recommended:** Fold into #42'))
        $ask | Should -Match ([regex]::Escape('**B:** Split anyway'))
        $ask | Should -Match ([regex]::Escape('**C:** Drop'))
        $state = Get-CarrierState 41
        $state.readiness.planned.done | Should -Not -BeTrue
        @($state.open_questions).Count | Should -Be 1
        $state.open_questions[0].raised_by | Should -Be 'plan'
        # No PRD, no child, no build: plan was the last stage that ran.
        @(Get-FakeEngineCalls -Task Plan).Label | Should -Be @('Plan dedupe')
        @($global:FakeGitHub.Issues.Keys).Count | Should -Be 2
        @(Get-FakeRuns) | Should -BeNullOrEmpty
        @(Get-FakeTransitions | Where-Object { $_.Issue -eq 41 -and $_.To -in 'agent:backlog', 'agent:split' }) | Should -BeNullOrEmpty
        @(Get-FakeCommentHeadings 41 | Where-Object { $_ -like '🤖❌*' }) | Should -BeNullOrEmpty
        (Get-FakeIssue 41).Body | Should -Match '### Waiting on you'
        Assert-JourneyClean
    }

    It 'judges the out-of-scope ledger of the run''s own repository in the epic''s dedupe gate' {
        $heading = 'Greet visitors on every page with a banner'
        Set-Content -LiteralPath (Join-Path $script:repo.Work '.out-of-scope.md') -Value "# Out of scope`n`n## $heading`n`nRejected: no banners."
        $null = Save-FakeRepoWork -Repo $script:repo -Message 'docs: out-of-scope ledger'
        $threshold = Get-OrchestratorSetting -Name DecomposeThreshold
        Add-FakeIssue -Number 41 -Title 'Greet visitors on every page' -Body (New-IssueBody) -Estimate $threshold -Priority 'P2'
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer ([pscustomobject]@{ overlaps = @([pscustomobject]@{
            source = 'out_of_scope'; ref = $heading
            requirement = 'The greeting names the visitor when the request carries a name.'
            covered_by  = 'Rejected: no banners.'
        }) })

        $null = Invoke-Orchestration -IssueNumber 41 -From refine

        Get-FakeStateLabel 41 | Should -Be 'human:decision' -Because (Get-JourneyStory 41)
        $judged = @(Get-FakeEngineCalls -Task Plan)
        @($judged.Label) | Should -Be @('Plan dedupe')
        $judged[0].Prompt | Should -Match ([regex]::Escape("- out_of_scope: $heading"))
        $state = Get-CarrierState 41
        $state.readiness.planned.done | Should -Not -BeTrue
        @($state.open_questions).Count | Should -Be 1
        @($state.open_questions[0].dedupe.choices) | Should -Be @('drop', 'split')
        $state.open_questions[0].decision | Should -Match 'out-of-scope ledger'
        @($global:FakeGitHub.Issues.Keys).Count | Should -Be 1 -Because 'no child is opened'
        Assert-JourneyClean
    }

    It 'carries out the owner''s choice <Choice> on the held epic: <Ends>' -ForEach @(
        @{ Choice = 'A (fold into #42)'; Reply = 'ok';  Option = 'A'; Ends = 'closed as a duplicate of #42' }
        @{ Choice = 'B (split anyway)';  Reply = '1B';  Option = 'B'; Ends = 'split into its children' }
        @{ Choice = 'C (drop)';          Reply = '1C';  Option = 'C'; Ends = 'closed as not planned' }
    ) {
        $threshold = Get-OrchestratorSetting -Name DecomposeThreshold
        Set-JourneyBoard
        Add-FakeIssue -Number 41 -Title 'Greet visitors on every page' -Body (New-IssueBody) -Estimate $threshold -Priority 'P2'
        Add-FakeIssue -Number 42 -Title 'Greet visitors by name on every page' -Body 'The greeting names the visitor.'
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-DedupeOverlap -Ref 42)
        $null = Invoke-Orchestration -IssueNumber 41 -From refine
        Get-FakeStateLabel 41 | Should -Be 'human:decision' -Because (Get-JourneyStory 41)

        Add-FakeComment -Issue 41 -Body $Reply
        Add-EngineResult -Task Refine -Answer (New-AnswerCheckAnswer -Answers @([ordered]@{ id = 1; status = 'answered'; decision = "Option $Option."; option = $Option }))
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        if ($Option -eq 'B') { Add-EngineResult -Task Plan -Answer (New-PrdAnswer -Titles @('Home page', 'About page', 'Contact page')) }
        $null = Invoke-Orchestration -IssueNumber 41 -From comment

        # The question is answered once: it is never judged or asked again.
        @(Get-FakeEngineCalls -Task Plan | Where-Object Label -eq 'Plan dedupe').Count | Should -Be 1
        @(Get-FakeComments 41 | Where-Object { $_.Body -like '🤖⏸*' }).Count | Should -Be 1
        $decided = @((Get-CarrierState 41).decided_questions | Where-Object raised_by -eq 'plan')
        $decided.Count | Should -Be 1
        $decided[0].chosen_option | Should -Be $Option
        if ($Option -eq 'B') {
            Get-FakeStateLabel 41 | Should -Be 'agent:split' -Because (Get-JourneyStory 41)
            @((Get-CarrierState 41).children).Count | Should -Be 3
            (Get-FakeIssue 41).State | Should -Be 'OPEN'
        } else {
            $issue = Get-FakeIssue 41
            $issue.State | Should -Be 'CLOSED' -Because (Get-JourneyStory 41)
            Get-FakeStateLabel 41 | Should -BeNullOrEmpty
            (Get-FakeBoardItem 41).status | Should -Be 'Shipped'
            $notes = @(Get-FakeComments 41 | Where-Object { $_.Body -like '🤖⏹ Closed without a merge*' })
            $notes.Count | Should -Be 1
            if ($Option -eq 'A') {
                $issue.StateReason | Should -Be 'duplicate'
                $issue.DuplicateOf | Should -Be 42
                $notes[0].Body | Should -Match 'folded into #42'
            } else {
                $issue.StateReason | Should -Be 'not_planned'
                $notes[0].Body | Should -Match 'dropped'
            }
            @($global:FakeGitHub.Issues.Keys).Count | Should -Be 2 -Because 'no child is opened'
            (Get-FakeIssue 42).State | Should -Be 'OPEN'
        }
        @(Get-FakeRuns) | Should -BeNullOrEmpty
        @(Get-FakeTransitions | Where-Object { $_.Issue -eq 41 -and $_.To -eq 'agent:backlog' }) | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'keeps the dedupe question open, asking for one of the three choices, when the owner answers it in their own words' {
        $threshold = Get-OrchestratorSetting -Name DecomposeThreshold
        Add-FakeIssue -Number 41 -Title 'Greet visitors on every page' -Body (New-IssueBody) -Estimate $threshold -Priority 'P2'
        Add-FakeIssue -Number 42 -Title 'Greet visitors by name on every page' -Body 'The greeting names the visitor.'
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-DedupeOverlap -Ref 42)
        $null = Invoke-Orchestration -IssueNumber 41 -From refine

        Add-FakeComment -Issue 41 -Body '1: keep the greeting part and move the rest into #42'
        Add-EngineResult -Task Refine -Answer (New-AnswerCheckAnswer -Answers @([ordered]@{ id = 1; status = 'answered'; decision = 'Keep the greeting part, move the rest into #42.' }))
        $null = Invoke-Orchestration -IssueNumber 41 -From comment

        Get-FakeStateLabel 41 | Should -Be 'human:decision' -Because (Get-JourneyStory 41)
        $open = @((Get-CarrierState 41).open_questions)
        $open.Count | Should -Be 1
        $open[0].follow_up | Should -Match 'Pick one of the three choices'
        (Get-FakeComments 41)[-1].Body | Should -Match 'Pick one of the three choices'
        @(Get-FakeEngineCalls -Task Plan).Count | Should -Be 1
        (Get-FakeIssue 41).State | Should -Be 'OPEN'
        Assert-JourneyClean
    }

    It 'plans with read-only tools on the plan turn budget, writes the checked plan, and posts the proposal note for its paths that wait' {
        $outside = '.github/workflows/orchestrator.yml'
        @(Get-OrchestratorSetting -Name WritablePaths | Where-Object { $outside -like $_ }) | Should -BeNullOrEmpty -Because "the journey needs a path outside WritablePaths"
        Add-FakeIssue -Number 14 -Title 'Run the orchestrator on a schedule' -Body (New-IssueBody)
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        $plan = "1. Add a schedule trigger to the workflow.`n2. Test the trigger."
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer -Plan $plan -Paths @('src/main.py', $outside))

        $null = Invoke-Orchestration -IssueNumber 14 -From refine

        Get-FakeStateLabel 14 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 14)
        # The plan reads the repository and answers in the fields the plan skill's schema defines.
        $call = @(Get-FakeEngineCalls -Task Plan)
        $call.Count | Should -Be 1
        $call[0].Tools | Should -Be @('Read', 'Glob', 'Grep')
        $call[0].MaxTurns | Should -Be (Get-OrchestratorSetting -Name MaxTurns_Plan)
        $call[0].Prompt | Should -Match 'Issue-Type Index of CONTEXT\.md \(the project''s paths\) and TEMPLATE\.md \(the\s+template-owned paths\)'
        $schema = Get-Content -Raw (Join-Path $PSScriptRoot '../../.agents/skills/plan/answer.schema.json') | ConvertFrom-Json | ConvertTo-Json -Depth 20 -Compress
        $call[0].Schema | Should -Be $schema
        (Get-FakeIssue 14).Body | Should -Match ([regex]::Escape("## Implementation Plan`n`n$plan"))
        $headings = Get-FakeCommentHeadings 14
        $headings | Should -Contain '🤖 Proposal — this plan changes files that wait for your approval'
        @($headings | Where-Object { $_ -like '🤖⏸*' }) | Should -BeNullOrEmpty
        $note = @(Get-FakeComments 14 | Where-Object { $_.Body -like '🤖 Proposal*' })[0].Body
        $note | Should -Match ([regex]::Escape("- ``$outside`` — protected in every mode"))
        $note | Should -Not -Match 'src/main\.py'
        @((Get-CarrierState 14).proposed_paths) | Should -Be @($outside)
        Assert-JourneyClean
    }

    It 'announces in the proposal note only what the merge mode <Mode> makes ship hold' -ForEach @(
        @{ Mode = 'auto';   Waits = @('.github/workflows/ci.yml') }
        @{ Mode = 'manual'; Waits = @('src/main.py', 'README.md', '.github/workflows/ci.yml') }
    ) {
        $null = Push-RemoteCommit -Repo $script:repo -Branch main -Message 'chore: set the merge mode' -Files @{ '.github/orchestrator.conf' = "MERGE_MODE=$Mode`n" }
        Add-FakeIssue -Number 16 -Title 'Run the orchestrator on a schedule' -Body (New-IssueBody)
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer -Paths @('src/main.py', 'README.md', '.github/workflows/ci.yml'))

        $null = Invoke-Orchestration -IssueNumber 16 -From refine

        Get-FakeStateLabel 16 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 16)
        @((Get-CarrierState 16).proposed_paths) | Should -Be $Waits
        $note = @(Get-FakeComments 16 | Where-Object { $_.Body -like '🤖 Proposal*' })[0].Body
        @([regex]::Matches($note, '(?m)^- `(.+?)`') | ForEach-Object { $_.Groups[1].Value }) | Should -Be $Waits
        $note -match '`MERGE_MODE` is `manual`' | Should -Be ($Mode -eq 'manual')
        Assert-JourneyClean
    }

    It 'places the new logic with one read-only architect call over the whole repository, and writes the placement under the fan-in lines' {
        Add-FakeIssue -Number 15 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 15 -From refine

        Get-FakeStateLabel 15 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 15)
        # One agentic call: the read tools, the architect turn budget, the architect skill's schema.
        $call = @(Get-FakeEngineCalls -Task Architect)
        $call.Count | Should -Be 1
        $call[0].Tools | Should -Be @('Read', 'Glob', 'Grep')
        $call[0].MaxTurns | Should -Be (Get-OrchestratorSetting -Name MaxTurns_Architect)
        $schema = Get-Content -Raw (Join-Path $PSScriptRoot '../../.agents/skills/architect/answer.schema.json') | ConvertFrom-Json | ConvertTo-Json -Depth 20 -Compress
        $call[0].Schema | Should -Be $schema
        # It reads both Module Maps and covers the orchestrator as well as src/, with the
        # fan-in result as an input.
        $call[0].Prompt | Should -Match 'Issue-Type Index of CONTEXT\.md \(the project''s paths\) and of TEMPLATE\.md \(the\s+template-owned paths\)'
        $call[0].Prompt | Should -Match '\.github/orchestrator/'
        $call[0].Prompt | Should -Match 'FAN-IN ANALYSIS \(Python sources in src/ only\): not computed — 0 \.py file\(s\) in src/, below the analysis threshold'
        $call[0].Prompt | Should -Match 'ISSUE TITLE: Greet the visitor by name'
        # The Architect call runs between refine and plan.
        $tasks = @(Get-FakeEngineCalls | Where-Object Task -ne 'EngineCheck').Task
        [array]::IndexOf($tasks, 'Architect') | Should -BeLessThan ([array]::IndexOf($tasks, 'Plan'))

        # The fan-in lines plan's narrow-blast test reads stay; the placement is rendered
        # from the checked answer's fields below them.
        $body = (Get-FakeIssue 15).Body
        # The count is of the run's own repository, which holds no src/ — never the module's.
        $body | Should -Match '\*\*At-risk:\*\* none \(0 \.py file\(s\) in src/ — below the analysis threshold\)'
        $body | Should -Match '\*\*Safe:\*\* all modules'
        $body | Should -Match '\*\*Recommendation:\*\* proceed'
        $body | Should -Match ([regex]::Escape("**Placement:**`n- Read the name from the query → main, ``src/main.py``, reuse: parse_qs (``src/utils/m_query.py``)"))
        $body | Should -Match ([regex]::Escape("**Purpose risks:**`n- ``src/main.py`` — Building the greeting text beside the HTTP handling — split: A greeting function in src/greeting/"))
        $body | Should -Match '(?s)<!-- ARCH-IMPACT:BEGIN -->.*\*\*Placement:\*\*.*<!-- ARCH-IMPACT:END -->'
        (Get-CarrierState 15).readiness.architected.done | Should -BeTrue
        # Beside the section, the record plan decides on: below the threshold, nothing analysed or at risk.
        $record = (Get-CarrierState 15).blast_radius
        $record.analysed | Should -BeFalse
        $record.failed   | Should -BeFalse
        @($record.at_risk) | Should -BeNullOrEmpty
        @(Get-FakeCommentHeadings 15 | Where-Object { $_ -like '🤖⚠️*' }) | Should -BeNullOrEmpty
        # The plan is told the placement binds its paths.
        (Get-FakeEngineCalls -Task Plan)[0].Prompt | Should -Match 'Architecture Impact section above is binding'
        Assert-JourneyClean
    }

    It 'counts the Python sources of the run''s own repository: six in src/ are analysed' {
        $src = Join-Path $script:repo.Work 'src'
        $null = New-Item -ItemType Directory -Path $src -Force
        foreach ($n in 1..6) { Set-Content -LiteralPath (Join-Path $src "m_$n.py") -Value "VALUE_$n = $n" }
        $null = Save-FakeRepoWork -Repo $script:repo -Message 'feat: six sources'
        Add-FakeIssue -Number 17 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 17 -From refine

        Get-FakeStateLabel 17 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 17)
        $prompt = @(Get-FakeEngineCalls -Task Architect)[0].Prompt
        $prompt | Should -Match 'FAN-IN ANALYSIS \(Python sources in src/ only\): fan-in per module of 6 \.py file\(s\) in src/'
        $prompt | Should -Not -Match 'below the analysis threshold'
        $body = (Get-FakeIssue 17).Body
        $body | Should -Match '\*\*Recommendation:\*\* proceed'
        $body | Should -Not -Match 'below the analysis threshold'
        @(Get-FakeCommentHeadings 17 | Where-Object { $_ -like '🤖⚠️*' }) | Should -BeNullOrEmpty -Because 'the analysis reads the same src/ it counted'
        $record = (Get-CarrierState 17).blast_radius
        $record.analysed | Should -BeTrue
        $record.failed   | Should -BeFalse
        @($record.at_risk) | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'records a module with a high fan-in as at risk, and plan flags every child of the epic for the owner' {
        $src = Join-Path $script:repo.Work 'src'
        $null = New-Item -ItemType Directory -Path $src -Force
        Set-Content -LiteralPath (Join-Path $src 'm_core.py') -Value 'VALUE = 0'
        foreach ($n in 1..5) { Set-Content -LiteralPath (Join-Path $src "m_$n.py") -Value "import m_core`nVALUE_$n = m_core.VALUE" }
        $null = Save-FakeRepoWork -Repo $script:repo -Message 'feat: five users of one module'
        $threshold = Get-OrchestratorSetting -Name DecomposeThreshold
        Add-FakeIssue -Number 13 -Title 'Greet visitors on every page' -Body (New-IssueBody) -Estimate $threshold -Priority 'P2'
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PrdAnswer -Titles @('Home page', 'About page', 'Contact page'))

        $null = Invoke-Orchestration -IssueNumber 13 -From refine

        Get-FakeStateLabel 13 | Should -Be 'agent:split' -Because (Get-JourneyStory 13)
        (Get-FakeIssue 13).Body | Should -Match '\*\*At-risk:\*\* m_core \(fan-in=5\)'
        $record = (Get-CarrierState 13).blast_radius
        $record.analysed | Should -BeTrue
        $record.failed   | Should -BeFalse
        @($record.at_risk) | Should -Be @('m_core')
        $created = @($global:FakeGitHub.Issues.Values | Where-Object { $_.Number -ne 13 })
        $created.Count | Should -Be 3
        foreach ($child in $created) { $child.Body | Should -Match 'Planner note: wide blast radius' }
        Assert-JourneyClean
    }

    It 'writes "none" for purpose risks when the architect names no file at risk, and a reuse of none' {
        Add-FakeIssue -Number 16 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        $placement = [pscustomobject]@{ logic = 'The greeting text'; module_map_row = 'main'; file = 'src/main.py'; reuse = @() }
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer -Placements @($placement) -PurposeRisks @())
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 16 -From refine

        $body = (Get-FakeIssue 16).Body
        $body | Should -Match ([regex]::Escape("- The greeting text → main, ``src/main.py``, reuse: none"))
        $body | Should -Match '\*\*Purpose risks:\*\* none'
        Assert-JourneyClean
    }

    It 'reports the placement as unknown, never as clean, when the architect call ends without a checked answer, and plans on' {
        $outcomes = @('no_answer', 'max_turns', 'failed')
        $n = 40
        foreach ($outcome in $outcomes) {
            $n++
            Add-FakeIssue -Number $n -Title 'Greet the visitor by name' -Body (New-IssueBody)
            Add-RefineEstimate
            Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
            Add-EngineResult -Task Architect -Outcome $outcome
            Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

            $null = Invoke-Orchestration -IssueNumber $n -From refine

            Get-FakeStateLabel $n | Should -Be 'agent:backlog' -Because "$outcome — $(Get-JourneyStory $n)"
            $body = (Get-FakeIssue $n).Body
            $body | Should -Match '\*\*Placement:\*\* unknown'
            $body | Should -Match '\*\*Purpose risks:\*\* unknown'
            $body | Should -Not -Match '\*\*Placement:\*\* none'
            $body | Should -Not -Match '\*\*Purpose risks:\*\* none'
            # The fan-in lines still come from the fan-in analysis.
            $body | Should -Match '\*\*Recommendation:\*\* proceed'
            $warn = @(Get-FakeComments $n | Where-Object { $_.Body -like '🤖⚠️ Architecture placement unknown*' })
            $warn.Count | Should -Be 1 -Because $outcome
            $warn[0].Body | Should -Match ([regex]::Escape(@(Get-FakeEngineCalls -Task Architect)[-1].Label))
            $warn[0].Body | Should -Match $(switch ($outcome) { 'no_answer' { 'no checked answer' } 'max_turns' { 'ran out of turns' } default { 'failed' } })
            (Get-CarrierState $n).readiness.architected.done | Should -BeTrue
            (Get-CarrierState $n).readiness.architected.populated_by | Should -Match 'placement unknown'
            $body | Should -Match '## Implementation Plan'
            (Get-FakeEngineCalls -Task Plan)[-1].Prompt | Should -Match 'When Placement reads `unknown`'
        }
        Assert-JourneyClean
    }

    It 'reports the placement as unknown when the architect call throws' {
        Add-FakeIssue -Number 17 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -During { throw 'The engine CLI stopped: broken pipe' }
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 17 -From refine

        Get-FakeStateLabel 17 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 17)
        (Get-FakeIssue 17).Body | Should -Match '\*\*Placement:\*\* unknown'
        $warn = @(Get-FakeComments 17 | Where-Object { $_.Body -like '🤖⚠️ Architecture placement unknown*' })
        $warn.Count | Should -Be 1
        $warn[0].Body | Should -Match 'broken pipe'
        Assert-JourneyClean
    }

    It 'fails a plan that ends without a checked answer, and writes no plan to the issue' {
        $retries = Get-OrchestratorSetting -Name MaxRetries
        Add-FakeIssue -Number 22 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        # The model writes its plan as text: a finished call with a schema and no checked answer.
        foreach ($i in 1..$retries) {
            Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
            Add-EngineResult -Task Plan -Reply '{"plan_markdown":"1. Guess.","paths_to_modify":["lib/State.ps1"]}'
        }

        $null = Invoke-Orchestration -IssueNumber 22 -From refine

        Get-FakeStateLabel 22 | Should -Be 'agent:failed' -Because (Get-JourneyStory 22)
        @(Get-FakeCommentHeadings 22)[-1] | Should -BeLike "🤖❌ Refine failed after $retries attempts at plan*"
        (Get-FakeComments 22)[-1].Body | Should -Match 'no checked answer'
        $body = (Get-FakeIssue 22).Body
        $body | Should -Not -Match '## Implementation Plan'
        (Get-CarrierState 22).readiness.planned.done | Should -Not -BeTrue
        @((Get-CarrierState 22).proposed_paths) | Should -BeNullOrEmpty
        Get-FakeCommentHeadings 22 | Should -Not -Contain '· planned — implementation plan written to issue body'
        Assert-JourneyClean
    }

    It 'writes the Docs read entries of the checked plan as a subsection of the Implementation Plan' {
        $docsHost = 'docs.pydantic.dev'
        @(Get-EngineSetting -Name AllowedWebDomains) | Should -Contain $docsHost -Because 'the journey needs an approved documentation site'
        $url   = "https://$docsHost/2.16/concepts/pydantic_settings/"
        $entry = [pscustomobject]@{ package = 'pydantic-settings'; version = '2.16.4'; url = $url; practice = 'Declare the setting as a typed field.' }
        Add-FakeIssue -Number 26 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer -DocsRead ([pscustomobject]@{ entries = @($entry) }))

        $null = Invoke-Orchestration -IssueNumber 26 -From refine

        Get-FakeStateLabel 26 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 26)
        (Get-FakeIssue 26).Body | Should -Match ([regex]::Escape("### Docs read`n`n- pydantic-settings 2.16.4 — $url — Declare the setting as a typed field."))
        (Get-FakeEngineCalls -Task Plan)[0].Prompt | Should -Match 'from the approved documentation sites only'
        Assert-JourneyClean
    }

    It 'writes "none" and its reason as the Docs read subsection when no package needed reading' {
        Add-FakeIssue -Number 27 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer -DocsRead ([pscustomobject]@{ none_reason = 'A text change; no package is involved.' }))

        $null = Invoke-Orchestration -IssueNumber 27 -From refine

        Get-FakeStateLabel 27 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 27)
        (Get-FakeIssue 27).Body | Should -Match ([regex]::Escape("### Docs read`n`nnone — A text change; no package is involved."))
        Assert-JourneyClean
    }

    It 'fails a plan whose Docs read link is not on an approved documentation site, and writes no plan' {
        $retries = Get-OrchestratorSetting -Name MaxRetries
        $entry   = [pscustomobject]@{ package = 'pydantic-settings'; version = 'latest'; url = 'https://example.org/settings'; practice = 'Use typed fields.' }
        Add-FakeIssue -Number 28 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        foreach ($i in 1..$retries) { Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer) }
        foreach ($i in 1..$retries) { Add-EngineResult -Task Plan -Answer (New-PlanAnswer -DocsRead ([pscustomobject]@{ entries = @($entry) })) }

        $null = Invoke-Orchestration -IssueNumber 28 -From refine

        Get-FakeStateLabel 28 | Should -Be 'agent:failed' -Because (Get-JourneyStory 28)
        (Get-FakeComments 28)[-1].Body | Should -Match "Docs read link host 'example\.org' is not an approved documentation site"
        (Get-FakeIssue 28).Body | Should -Not -Match '## Implementation Plan'
        (Get-CarrierState 28).readiness.planned.done | Should -Not -BeTrue
        Assert-JourneyClean
    }

    It 'questions with read-only tools on the refine turn budget' {
        Add-FakeIssue -Number 15 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer)
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 15 -From refine

        $questioning = @(Get-FakeEngineCalls -Task Refine | Where-Object Label -eq 'Questioning')
        $questioning.Count | Should -Be 1 -Because (Get-JourneyStory 15)
        $questioning[0].Tools | Should -Be @('Read', 'Glob', 'Grep')
        $questioning[0].MaxTurns | Should -Be (Get-EngineSetting -Name MaxTurns_Refine)
        Assert-JourneyClean
    }

    It 'reports a questioning that ends on its turn budget, and hands the issue over after the attempts' {
        $retries = Get-OrchestratorSetting -Name MaxRetries
        $turns   = Get-EngineSetting -Name MaxTurns_Refine
        Add-FakeIssue -Number 16 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-RefineEstimate
        foreach ($i in 1..$retries) { Add-EngineResult -Task Refine -Outcome max_turns -Reply 'Still reading the handlers…' }

        $null = Invoke-Orchestration -IssueNumber 16 -From refine

        Get-FakeStateLabel 16 | Should -Be 'agent:failed' -Because (Get-JourneyStory 16)
        @(Get-FakeCommentHeadings 16)[-1] | Should -BeLike "🤖❌ Refine failed after $retries attempts at refine*"
        (Get-FakeComments 16)[-1].Body | Should -Match ([regex]::Escape("turn budget ($turns turn(s))"))
        $body = (Get-FakeIssue 16).Body
        $body | Should -Match '## Attempts'
        ([regex]::Matches($body, '\*\*Attempt \d+/\d+\*\* · refine · [^\n]*turn budget')).Count | Should -Be $retries
        $body | Should -Not -Match '## Agent Brief'
        Get-FakeEngineCalls -Task Plan | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'ends the run red with the label as it was and nothing decided when the issue cannot be read mid-refine' {
        Add-FakeIssue -Number 17 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        Add-RefineEstimate
        # GitHub stops answering the issue read while the questioning runs, on every attempt.
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer) -During {
            Set-FakeGhFailure -Match 'issues/17 --jq .*title' -Times 99 -Message 'gh: Bad Gateway (HTTP 502)'
        }

        { Invoke-Orchestration -IssueNumber 17 -From refine } | Should -Throw '*Could not read issue #17*after 3 attempts:*HTTP 502*'

        Get-FakeStateLabel 17 | Should -Be 'agent:refining' -Because (Get-JourneyStory 17)
        $body = (Get-FakeIssue 17).Body
        $body | Should -Not -Match '## Agent Brief'
        $carrier = Get-CarrierState 17
        [bool]$carrier.readiness.refined.done | Should -BeFalse
        @($carrier.attempts | Where-Object { $_ }) | Should -BeNullOrEmpty -Because 'a failed read is not a refine attempt'
        Get-FakeEngineCalls -Task Architect | Should -BeNullOrEmpty
        @(Get-FakeCommentHeadings 17 | Where-Object { $_ -like '🤖❌*' -or $_ -like '🤖⏸*' -or $_ -like '🤖✅*' }) | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'goes from refine to agent:backlog and records the owner''s reply while every GraphQL call fails, the board''s included' {
        Set-JourneyBoard
        Add-FakeIssue -Number 18 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        $global:FakeGitHub.RefuseGraphql = $true
        $question = [ordered]@{
            text = 'Greet by first name or full name?'; raised_by = 'refine'
            decision = 'First name — because it reads friendlier'
            alternatives = @('Full name — formal', 'Whatever the visitor typed — no parsing')
        }
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer -Open @($question))
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 18 -From refine

        Get-FakeStateLabel 18 | Should -Be 'human:decision' -Because (Get-JourneyStory 18)
        (Get-FakeCommentHeadings 18)[-1] | Should -Be '🤖⏸ Needs your decision — 1 question(s) before this can be built:'

        Add-FakeComment -Issue 18 -Body 'ok'
        Add-EngineResult -Task Refine -Answer (New-AnswerCheckAnswer -Answers @([ordered]@{ id = 1; status = 'answered'; decision = 'Greet by first name.' }))
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)

        $null = Invoke-Orchestration -IssueNumber 18 -From comment

        Get-FakeStateLabel 18 | Should -Be 'agent:backlog' -Because (Get-JourneyStory 18)
        $decided = @((Get-CarrierState 18).decided_questions | Where-Object { $_.text -eq $question.text })
        $decided.Count | Should -Be 1
        $decided[0].decision | Should -Be 'Greet by first name.'
        (Get-FakeIssue 18).Body | Should -Match 'Greet by first name or full name\? → Greet by first name\.'
        (Get-FakeCommentHeadings 18)[-1] | Should -BeLike '🤖✅ Ready — refined, architected and planned*'
        @(Get-FakeCommentHeadings 18 | Where-Object { $_ -like '🤖❌*' -or $_ -like '🤖⚠️*' }) | Should -BeNullOrEmpty
        # Every GraphQL call was refused — the board's too — and none of them was an issue or comment call.
        $refused = @($global:FakeGitHub.Calls | Where-Object { $_ -match '^gh (issue|pr|project) |^gh api graphql' })
        $refused | Should -Not -BeNullOrEmpty
        @($refused | Where-Object { $_ -match '^gh (issue (view|edit|comment)|pr comment) ' }) | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'asks nobody and changes no label when the decision request cannot be posted, and asks on the next run' {
        Add-FakeIssue -Number 19 -Title 'Greet the visitor by name' -Body (New-IssueBody)
        $question = [ordered]@{
            text = 'Greet by first name or full name?'; raised_by = 'refine'
            decision = 'First name — because it reads friendlier'
            alternatives = @('Full name — formal', 'Whatever the visitor typed — no parsing')
        }
        Add-RefineEstimate
        Add-EngineResult -Task Refine -Answer (New-QuestioningAnswer -Open @($question))
        Add-EngineResult -Task Architect -Answer (New-ArchitectAnswer)
        Add-EngineResult -Task Plan -Answer (New-PlanAnswer)
        Set-FakeGhFailure -Match 'POST repos/.*/issues/19/comments' -Body '^🤖⏸' -Times 3 -Message 'gh: Bad Gateway (HTTP 502)'

        { Invoke-Orchestration -IssueNumber 19 -From refine } | Should -Throw '*Could not post a comment on #19 after 3 attempts:*HTTP 502*'

        Get-FakeStateLabel 19 | Should -Be 'agent:refining' -Because (Get-JourneyStory 19)
        $carrier = Get-CarrierState 19
        @($carrier.open_questions).text | Should -Be @($question.text) -Because 'the question is kept for the next run'
        $carrier.PSObject.Properties['questions_asked_at'] | Should -BeNullOrEmpty -Because 'nothing was asked'
        @(Get-FakeCommentHeadings 19 | Where-Object { $_ -like '🤖⏸*' -or $_ -like '🤖❌*' }) | Should -BeNullOrEmpty

        # The hourly check or the next event runs refine again: no reply yet, so it asks.
        $null = Invoke-Orchestration -IssueNumber 19 -From refine

        Get-FakeStateLabel 19 | Should -Be 'human:decision' -Because (Get-JourneyStory 19)
        @(Get-FakeCommentHeadings 19 | Where-Object { $_ -like '🤖⏸*' }) | Should -Be @('🤖⏸ Needs your decision — 1 question(s) before this can be built:')
        (Get-CarrierState 19).questions_asked_at | Should -Not -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'starts nothing for an issue whose author is not trusted' {
        Add-FakeIssue -Number 9 -Title 'Please add my feature' -Body (New-IssueBody) -AuthorAssociation 'NONE'

        $null = Invoke-Orchestration -IssueNumber 9 -From refine

        Get-FakeStateLabel 9 | Should -BeNullOrEmpty
        Get-FakeComments 9 | Should -BeNullOrEmpty
        Get-FakeEngineCalls | Should -BeNullOrEmpty
        Get-FakeTransitions | Should -BeNullOrEmpty
        Assert-JourneyClean
    }

    It 'answers an owner comment on an untrusted issue with a noise line, and starts nothing' {
        Add-FakeIssue -Number 10 -Title 'Please add my feature' -Body (New-IssueBody) -AuthorAssociation 'CONTRIBUTOR'
        Add-FakeComment -Issue 10 -Body 'Looks useful — can the orchestrator take this?'

        $null = Invoke-Orchestration -IssueNumber 10 -From comment

        Get-FakeStateLabel 10 | Should -BeNullOrEmpty
        (Get-FakeCommentHeadings 10) | Should -Be @('· not processed — opened by an outside contributor; open your own issue to adopt it')
        Get-FakeEngineCalls | Should -BeNullOrEmpty
        Assert-JourneyClean
    }
}
