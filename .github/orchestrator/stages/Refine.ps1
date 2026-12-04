#Requires -Version 7.0
<#
.SYNOPSIS
    Refine stage — structure the issue, question it, and ask the owner what the
    codebase cannot answer.

.DESCRIPTION
    Orchestrator library — loaded by Orchestrator.psm1, whose orchestrator runs
    refine → architect → plan (Invoke-Orchestration -From refine) and grants
    agent:backlog when the readiness gate clears (refined + architected + planned,
    zero open questions).

        Invoke-Refine        structure the body, estimate and priority, then the
                             questioning: Agent Brief plus open / decided questions
        Request-Decisions    ask the open questions in the issue (human:decision)
        Invoke-AnswerCheck   read the owner's reply back into decided_questions
        Invoke-Questioning   refine's questioning: the RefineResult for the issue

    Every artefact lives in the issue body, the only cross-runtime state; there are no local planning files.
#>

$ErrorActionPreference = 'Stop'
# Module-internal library -- loaded by Orchestrator.psm1 (which loads Config.ps1 first).
# Not dot-sourced individually; declares no top-level param(): dot-sourcing runs it in the caller's scope.

# -- Refine (Backlog toll-gate) ------------------------------------------------
function Invoke-Refine {
    param([int]$Number)
    Write-Log "  Refine -- issue #$Number" -Color Yellow

    $issue    = gh issue view $Number --repo $KanbanRepo --json title,body,comments | ConvertFrom-Json
    # The issue template is the one source of an issue's headings (#369). A missing or
    # empty template throws here, out of Invoke-Refine, before anything is written.
    $template = Get-IssueTemplate

    # Determine what needs work: the body is missing a heading when it lacks **<Name>**.
    $missing         = @(@(Get-IssueHeadings).Name | Where-Object { "$($issue.body)" -notmatch [regex]::Escape("**$_**") })
    $needsBodyRefine = $missing.Count -gt 0

    # Short-circuit: a prior pass that completed refinement posts a "· refined —" comment
    # AND injects the AGENT-BRIEF marker via refine's questioning. Both must
    # be present — the marker proves the questioning ran on the current
    # carrier, the comment proves estimate/priority were addressed.
    $hasRefinedMarker = @($issue.comments | Where-Object { $_.body -like '* refined*' }).Count -gt 0
    $hasBriefMarker   = $issue.body -like "*$KanbanBriefBeginMarker*"
    if (-not $needsBodyRefine -and $hasRefinedMarker -and $hasBriefMarker) {
        Write-Log "  Issue already fully refined (body + Agent Brief present) — skipping." -Color DarkGray
        return
    }

    # Estimate and Priority are GitHub Project fields — not labels.
    # Get-ProjectFieldValues returns $null for two distinct cases:
    #   1. gh call failed (rate limit, network, missing scope) — we DON'T know the current values
    #   2. Issue is not on the project board — we can't write back anyway
    # In either case, refining estimate/priority via LLM would either overwrite
    # known-good manual values (case 1) or write to a board the issue isn't on
    # (case 2). Treat null as "skip field refine" — body refine still runs.
    $projectFields = Get-ProjectFieldValues -IssueNumber $Number
    if ($null -eq $projectFields) {
        Write-Log "  ⚠️ Could not read project fields — skipping estimate/priority refine (any manual values preserved)." -Color Yellow
        $needsEstimate = $false
        $needsPriority = $false
    } else {
        $needsEstimate = -not ($null -ne $projectFields.estimate -and "$($projectFields.estimate)" -ne '')
        $needsPriority = -not $projectFields.priority
    }

    # If body/estimate/priority are all set, skip the structured-output Claude
    # pass but still drive the questioning so the Agent Brief gets
    # populated. The questioning runs at the bottom of this function — fall
    # through to it.
    $needsClaudeStructureCall = $needsBodyRefine -or $needsEstimate -or $needsPriority
    $parsed = $null

    if ($needsClaudeStructureCall) {
        $bodyInstruction = if ($needsBodyRefine) {
            "REWRITE the body to match this field structure exactly (fill all fields from the raw issue — do not invent requirements):`n`n$template"
        } else {
            "Body is already structured — copy it unchanged into the 'body' field."
        }

        $estimateInstruction = if ($needsEstimate) {
            'ASSIGN estimate: Fibonacci SP — 1=trivial single-file, 2=small bounded, 3=moderate multi-file, 5=clear multi-component, 8=complex architectural, 13=large multi-area, 21=epic requiring human collaboration.'
        } else {
            'Estimate already set — output null.'
        }

        # Discover the actual priority option names configured in this project.
        $priorityOpts = @([System.Environment]::GetEnvironmentVariables('Process').Keys) |
            Where-Object { $_ -match '^KANBAN_PRIORITY_OPT_' } |
            ForEach-Object { $_ -replace '^KANBAN_PRIORITY_OPT_', '' } |
            Sort-Object
        $priorityOptsStr = if ($priorityOpts) { $priorityOpts -join ', ' } else { 'P0, P1, P2, P3, P4' }

        $priorityInstruction = if ($needsPriority) {
            "ASSIGN priority using exactly one of the project's configured values: $priorityOptsStr"
        } else {
            'Priority already set — output null.'
        }

        $prompt = @"
You are refining a GitHub issue so it is fully specified before implementation begins.

ISSUE TITLE: $($issue.title)
CURRENT BODY:
$($issue.body)

TASKS:
1. Body: $bodyInstruction
2. Estimate: $estimateInstruction
3. Priority: $priorityInstruction

Return ONLY valid JSON — no markdown fences, no explanation:
{"body":"<full issue body>","estimate":<number or null>,"priority":"<one of the allowed values or null>"}
"@

        $run = Invoke-EngineTask -Task 'Refine' -Prompt $prompt -Label 'Refine body'
        Stop-StageOnUsageLimit -Run $run -Label 'Refine body'
        if ($run.Outcome -ne 'finished') { throw "The engine's refinement failed: $($run.Cause)`n$($run.Output)" }
        $raw = $run.Reply

        $json = $raw.Trim()
        if ($json -match '(?s)```(?:json)?\s*(\{.+\})\s*```') { $json = $Matches[1] }
        $parsed = $json | ConvertFrom-Json -ErrorAction SilentlyContinue
        if (-not $parsed) {
            Write-Log "  ⚠️ Refine: could not parse structured-output response — falling through to the questioning." -Color Yellow
        }

        if ($parsed -and $needsBodyRefine -and $parsed.body) {
            $tmp = New-TemporaryFile
            try {
                $parsed.body.Trim() | Out-File $tmp.FullName -Encoding utf8
                gh issue edit $Number --repo $KanbanRepo --body-file $tmp.FullName 2>&1 | Out-Null
            } finally {
                Remove-Item $tmp.FullName -ErrorAction SilentlyContinue
            }
        }

        if ($parsed -and $needsEstimate -and $null -ne $parsed.estimate -and $parsed.estimate -ne 'null') {
            Set-ProjectEstimate -IssueNumber $Number -Estimate ([int]$parsed.estimate)
        }

        if ($parsed -and $needsPriority -and $parsed.priority -and $parsed.priority -ne 'null') {
            Set-ProjectPriority -IssueNumber $Number -Priority $parsed.priority
        }
    }

    $changes = @()
    if ($needsBodyRefine -and $parsed -and $parsed.body)                                                  { $changes += 'body structured' }
    if ($needsEstimate -and $parsed -and $null -ne $parsed.estimate -and $parsed.estimate -ne 'null')     { $changes += "estimate=$($parsed.estimate)" }
    if ($needsPriority -and $parsed -and $parsed.priority -and $parsed.priority -ne 'null')               { $changes += "priority=$($parsed.priority)" }

    # ── Refine's questioning — AFK alignment phase (issue #85) ────────────────
    # The questioning reads the codebase, writes the Agent Brief and splits the issue's
    # decisions into decided and open questions. Without it nobody has checked what
    # the owner must decide, so a failure fails this refine attempt (the orchestrator
    # retries it, then marks the issue agent:failed) — it never marks the issue refined.
    Write-Log "  ▶ Questioning issue #$Number" -Color DarkGray
    $refreshed         = gh issue view $Number --repo $KanbanRepo --json title,body | ConvertFrom-Json
    $questioningResult = Invoke-Questioning -Title $refreshed.title `
        -Body ($refreshed.body + (Format-OwnerComments -IssueNumber $Number))
    if (-not $questioningResult.agent_brief) { throw 'The questioning returned no Agent Brief.' }

    Set-AgentBrief -IssueNumber $Number -Brief $questioningResult.agent_brief -PopulatedBy 'refine'
    $open    = @($questioningResult.open_questions)
    $decided = @($questioningResult.decided_questions)
    # Open questions stay IN this issue — the orchestrator renders them into the body
    # and asks the owner in a comment; no separate decision issues.
    Set-PlanningQuestions -IssueNumber $Number -Open $open -Decided $decided
    $changes += "open_questions=$($open.Count)"

    # Mark readiness.refined in the issue-carried state block (cross-runtime carrier).
    Set-PlanningReadiness -IssueNumber $Number -Stage 'refined' -StageLabel 'refine' -PopulatedBy 'refine'

    Add-Comment -Number $Number -Body "· refined — $($changes -join ', ')"
    Write-Log "  Issue #$Number refined: $($changes -join ', ')" -Color Green
}

# ── Asking the owner ──────────────────────────────────────────────────────────
# Puts the open questions to the owner IN the issue: stamps questions_asked_at (only
# later comments count as answers), renders the "## Decisions" body section, labels
# the issue human:decision and posts one 🤖⏸ comment listing what is needed.
function Request-Decisions {
    param([int]$IssueNumber, [int]$Answered = 0)

    $state = Get-IssueState -IssueNumber $IssueNumber
    if ($null -eq $state) { return }
    $open = @($state.open_questions | Where-Object { $_ })
    $state | Add-Member -NotePropertyName questions_asked_at `
        -NotePropertyValue (Get-Date).ToUniversalTime().ToString('o') -Force
    Set-PlanningState   -IssueNumber $IssueNumber -State $state
    Set-DecisionSection -IssueNumber $IssueNumber -State $state
    Set-AgentState -IssueNumber $IssueNumber -Label 'human:decision'

    $head = if ($Answered -gt 0) { "🤖⏸ Thanks — $Answered answer(s) recorded. Still needed:" }
            else { "🤖⏸ Needs your decision — $($open.Count) question(s) before this can be built:" }
    Add-Comment -Number $IssueNumber -Body "$head`n`n$(Format-DecisionQuestions -Questions $open)`n`n$KanbanReplyGuide"
}

# ── Answer check: the owner's reply, read back from the issue ────────────────
# The owner answers open questions with a plain comment on the issue (edits to the
# body count too — the whole body is part of the prompt). This reads the owner's
# comments posted since the questions were last asked and has the model judge each
# question: answered (the decision is recorded in decided_questions, attributed to
# the owner), or still open with a follow-up saying exactly what is missing. It
# never invents an answer. No new comment → no model call.
#
# Returns [pscustomobject]@{ Evaluated; Answered; Open; Error; Outcome; ResumeAt }.
# Outcome is a stage outcome ($StageOutcomes, lib/Config.ps1): 'done' when the check
# ran or had nothing to check, 'usage_limit' (with the engine's ResumeAt) when its
# model call met a spent allowance, 'failed' when it could not check (Error says why).
function Invoke-AnswerCheck {
    param([int]$IssueNumber)

    $state = Get-IssueState -IssueNumber $IssueNumber
    $open  = if ($state -and $state.open_questions) { @($state.open_questions | Where-Object { $_ }) } else { @() }
    if ($open.Count -eq 0) {
        return [pscustomobject]@{ Evaluated = $false; Answered = 0; Open = 0; Error = $null; Outcome = 'done'; ResumeAt = $null }
    }
    $since = if ($state.PSObject.Properties['questions_asked_at']) { $state.questions_asked_at } else { $null }
    # A failed read is an error, never "no reply" — otherwise the owner's answer is
    # dropped silently and the issue waits forever.
    try   { $comments = @(Get-OwnerComments -IssueNumber $IssueNumber -Since $since -Strict) }
    catch { return [pscustomobject]@{ Evaluated = $false; Answered = 0; Open = $open.Count; Error = $_.Exception.Message; Outcome = 'failed'; ResumeAt = $null } }
    if ($comments.Count -eq 0) {
        return [pscustomobject]@{ Evaluated = $false; Answered = 0; Open = $open.Count; Error = $null; Outcome = 'done'; ResumeAt = $null }
    }

    $issue = gh issue view $IssueNumber --repo $KanbanRepo --json title,body | ConvertFrom-Json
    $qText = for ($i = 0; $i -lt $open.Count; $i++) {
        $q = $open[$i]
        $line = "Q$($i + 1). $($q.text)`n    A (recommended): $($q.decision)"
        $letter = [int][char]'B'
        foreach ($alt in @($q.alternatives | Where-Object { $_ })) { $line += "`n    $([char]$letter): $alt"; $letter++ }
        if ($q.PSObject.Properties['follow_up'] -and $q.follow_up) { $line += "`n    Already asked as follow-up: $($q.follow_up)" }
        $line
    }
    $cText = $comments | ForEach-Object { "[$($_.login), $($_.created_at)]`n$($_.body)" }

    $prompt = @"
You check whether the owner of a GitHub issue has answered its open questions.

ISSUE TITLE: $($issue.title)
ISSUE BODY:
$($issue.body)

OPEN QUESTIONS:
$($qText -join "`n")

OWNER'S NEW COMMENTS (oldest first):
$($cText -join "`n---`n")

The owner was asked to reply with "ok" (accept every recommendation, option A), an option per
question such as "1B" or "2C", or their own words such as "2: only for src/" — or a mix.

RULES:
- A question is "answered" only when the comments (or the issue body) give a clear decision
  an engineer can act on. Restate that decision in one or two sentences: the chosen option's
  full text, adjusted by anything the owner added.
- "ok", "agree", "all recommended" and similar accept option A for every question the reply
  does not otherwise address.
- If a reply is ambiguous, defers the choice, contradicts itself, or opens a trade-off the owner
  has not settled, the question stays "open": write a short follow_up saying exactly what is
  still needed, offering the concrete options.
- If the replies raise a new decision, add it to new_questions with your recommendation and
  two genuine alternatives.
- Never invent an answer the owner did not give.

Return ONLY JSON, no fences:
{"answers":[{"id":1,"status":"answered","decision":"..."},{"id":2,"status":"open","follow_up":"..."}],"new_questions":[{"text":"...","recommendation":"...","alternatives":["...","..."]}]}
"@

    $run    = Invoke-EngineTask -Task 'Refine' -Prompt $prompt -Label 'Answer check'
    if ($run.Outcome -eq 'usage_limit') {
        return [pscustomobject]@{ Evaluated = $false; Answered = 0; Open = $open.Count; Error = "$($run.Cause)"; Outcome = 'usage_limit'; ResumeAt = $run.ResumeAt }
    }
    $raw    = if ($run.Outcome -eq 'finished') { $run.Reply } else { "$($run.Cause)`n$($run.Output)" }
    $parsed = $null
    if ($run.Outcome -eq 'finished') {
        try { $parsed = (ConvertFrom-JsonReply -Raw $raw) | ConvertFrom-Json -ErrorAction Stop } catch { $parsed = $null }
    }
    if (-not $parsed -or $null -eq $parsed.answers) {
        return [pscustomobject]@{ Evaluated = $false; Answered = 0; Open = $open.Count; Error = "answer check returned no usable result: $($raw.Trim())"; Outcome = 'failed'; ResumeAt = $null }
    }

    $author    = $comments[-1].login
    $now       = (Get-Date).ToUniversalTime().ToString('o')
    $stillOpen = [System.Collections.Generic.List[object]]::new()
    $decided   = [System.Collections.Generic.List[object]]::new()
    foreach ($q in @($state.decided_questions)) { if ($q) { $decided.Add($q) } }

    for ($i = 0; $i -lt $open.Count; $i++) {
        $q   = $open[$i]
        $ans = @($parsed.answers) | Where-Object { [int]$_.id -eq ($i + 1) } | Select-Object -First 1
        if ($ans -and $ans.status -eq 'answered' -and $ans.decision) {
            $decided.Add([pscustomobject]@{
                text = $q.text; raised_by = $q.raised_by; decided_by = $author
                decision = "$($ans.decision)".Trim(); timestamp = $now
            })
        } else {
            if ($ans -and $ans.follow_up) {
                $q | Add-Member -NotePropertyName follow_up -NotePropertyValue "$($ans.follow_up)".Trim() -Force
            }
            $stillOpen.Add($q)
        }
    }
    foreach ($nq in @($parsed.new_questions)) {
        if ($nq -and $nq.text) {
            $stillOpen.Add([pscustomobject]@{
                text = "$($nq.text)".Trim(); raised_by = 'answer-check'; decided_by = $null
                decision = "$($nq.recommendation)".Trim(); timestamp = $null
                alternatives = @($nq.alternatives | Where-Object { $_ } | ForEach-Object { "$_".Trim() })
            })
        }
    }
    $answered = $decided.Count - @($state.decided_questions | Where-Object { $_ }).Count

    $state | Add-Member -NotePropertyName open_questions     -NotePropertyValue @($stillOpen) -Force
    $state | Add-Member -NotePropertyName decided_questions  -NotePropertyValue @($decided)   -Force
    $state | Add-Member -NotePropertyName questions_asked_at -NotePropertyValue $now          -Force
    Set-PlanningState -IssueNumber $IssueNumber -State $state
    return [pscustomobject]@{ Evaluated = $true; Answered = $answered; Open = $stillOpen.Count; Error = $null; Outcome = 'done'; ResumeAt = $null }
}

# ── Refine's questioning ──────────────────────────────────────────────────────
# Reads the codebase, writes the Agent Brief and splits the issue's decisions into
# decided and open questions, as a RefineResult (src/utils/m_planning.py). It runs the
# Refine task through the engine adapter's Invoke-EngineTask with the read tools
# only and the turn budget $OrchestratorConfig.MaxTurns_Refine. Invoke-Refine calls
# it; the refine eval calls it with -Trace from inside the module.
#
# Rules 1-5 from refine/SKILL.md are enforced by the system prompt below:
#     1. Codebase first — read before asking
#     2. Always recommend — every question carries the agent's position
#     3. No branch left open — partial resolution is not resolution
#     4. Interface before implementation — no file paths or line numbers
#     5. Smallest complete scope — the core job; everything else goes to out_of_scope

$QuestioningSystemPrompt = @'
You are the adversarial Senior Architect from the `refine` skill running the
refine skill's questioning protocol against a single GitHub issue. You operate AFK — there is no
human in this loop. Your job is to surface every alignment risk hidden in the
issue body and resolve as many as you can from the codebase. The remainder
are asked to the issue owner, in the issue, as multiple-choice decisions.

You MUST obey these rules from .agents/skills/refine/SKILL.md:

  Rule 1 — CODEBASE FIRST. If a question can be answered by reading the code,
           read it. Never push a question to a human that the code already
           answers. Decided questions go in `decided_questions[]` with the
           file/symbol evidence summarised in `decision`.
           EXCEPTION: when the issue or an Architectural Constraint reserves a
           choice for the owner — it asks to "decide", or says the choice is the
           owner's decision — that choice is never yours, however clearly the code
           points one way. Put it in `open_questions[]` with your recommendation;
           the evidence goes there.

  Rule 2 — ALWAYS RECOMMEND, WITH ALTERNATIVES. Every open question carries
           your recommended answer in `decision` ("<option> — because <reason>")
           and exactly two genuine alternatives in `alternatives`, each
           "<option> — <its trade-off>". The owner answers by picking A (the
           recommendation), B or C, or writing their own — so each option must be
           concrete enough to act on without further explanation. A question
           without a recommendation is delegation, not questioning.

  Rule 3 — NO BRANCH LEFT OPEN. Walk every alternative for every decision. If
           you cannot pick between alternatives without human judgement (taste,
           policy, strategy, deadline trade-offs), the question is genuinely
           open and stays in `open_questions[]`.

  Rule 4 — INTERFACE BEFORE IMPLEMENTATION. The Agent Brief describes
           contracts, schemas, and event shapes. NEVER reference file paths,
           module names, or line numbers in the brief — those are volatile.

  Rule 5 — SMALLEST COMPLETE SCOPE. The Agent Brief specifies the smallest
           version that does the core job. Every feature, option or flexibility
           the issue did not ask for goes in `out_of_scope`, one line each — it
           is not built. A vague issue gets the smallest version, not the most
           complete one.

Tooling: you may read CONTEXT.md, AGENTS.md, docs/adr/, .agents/skills/, and
any src/ file. You must not write, edit, or commit anything — your only output
is a single JSON object printed on stdout. No prose, no Markdown fences.

Output schema (must validate against src/utils/m_planning.py::RefineResult):

{
  "agent_brief": {
    "feature_name":      "<short slug>",
    "problem_statement": "<one paragraph, user perspective>",
    "interfaces":        ["<contract 1>", "<contract 2>"],
    "constraints":       ["<ADR-NNN: ...>", "<invariant from CONTEXT.md>"],
    "out_of_scope":      ["<deferred concept>"],
    "tracer_bullet":     "<single narrowest vertical slice>"
  },
  "open_questions": [
    {
      "text":         "<the unresolved alignment question, one sentence>",
      "raised_by":    "refine",
      "decision":     "<recommended option> — because <reason>",
      "alternatives": ["<option B> — <trade-off>", "<option C> — <trade-off>"]
    }
  ],
  "decided_questions": [
    {
      "text":      "<question the codebase answered>",
      "raised_by": "refine",
      "decided_by":"refine",
      "decision":  "<answer> — evidence: <symbol/file summary, no line numbers>"
    }
  ],
  "glossary_diffs": [
    { "term": "<X>", "definition": "<Y>", "disambiguation": "<Z or null>", "action": "add" }
  ]
}

If the issue body is fully specified and the codebase resolves every branch,
return an empty `open_questions[]` — that is the green light for AFK execution.
If even one decision genuinely needs human judgement, that question MUST appear
in `open_questions[]`; the orchestrator asks the owner in the issue and waits.
'@

function Get-QuestioningPrompt {
    param([string]$Title, [string]$Body)
    @"
ISSUE TITLE: $Title

ISSUE BODY:
$Body

TASK:
1. Read CONTEXT.md, AGENTS.md, .agents/skills/refine/SKILL.md, the relevant
   ADRs, and the source files implied by the issue body.
2. For every architectural decision the issue raises, decide whether the
   codebase already resolves it. If yes, record it in decided_questions[].
   If no, record it in open_questions[] with your recommended position.
3. Write the Agent Brief in contract terms only — no file paths. Name the
   component the issue is about by its role and public interface (a function
   signature, CLI command, schema or event), never by its source path — even
   when the issue itself names the file.
4. Before printing, scan every agent_brief field for source-code paths
   (src/, tests/, .github/, *.py, *.ps1) and rewrite each one in contract terms.
5. Print the JSON object and nothing else.
"@
}

# Strips Markdown code fences from a model's reply. The questioning and the answer
# check ask for raw JSON but a model occasionally wraps it; trim defensively so the
# pydantic validator never sees fence garbage.
function ConvertFrom-JsonReply {
    param([string]$Raw)
    $text = $Raw.Trim()
    if ($text -match '(?s)```(?:json)?\s*(\{.+\})\s*```') {
        return $Matches[1]
    }
    # Prose around the object ("Here is the result: {...}") — keep the object.
    $first = $text.IndexOf('{'); $last = $text.LastIndexOf('}')
    if ($first -gt 0 -and $last -gt $first) { return $text.Substring($first, $last - $first + 1) }
    return $text
}

# The end of the questioning's reply, for an error message that lands in the issue's
# Attempts section: enough to see what went wrong, never the whole transcript.
function Get-QuestioningOutputTail {
    param([string]$Raw, [int]$MaxChars = 800)
    $text = "$Raw".Trim()
    if (-not $text) { return '(empty output)' }
    if ($text.Length -le $MaxChars) { return $text }
    return '…' + $text.Substring($text.Length - $MaxChars)
}

function Test-RefineResultSchema {
    param([string]$Json)
    # Round-trip through the pydantic model so failures surface as the same
    # ValidationError messages Python callers would see. Returns the normalised
    # JSON on success; throws the last error line plus the answer's tail otherwise.
    $tmpIn  = New-TemporaryFile
    $tmpOut = New-TemporaryFile
    try {
        $Json | Out-File $tmpIn.FullName -Encoding utf8
        $py = @"
import json, pathlib, sys
sys.path.insert(0, str(pathlib.Path('src').resolve().parent))
from src.utils.m_planning import RefineResult

data = json.loads(pathlib.Path(r'$($tmpIn.FullName)').read_text(encoding='utf-8'))
result = RefineResult.model_validate(data)
pathlib.Path(r'$($tmpOut.FullName)').write_text(
    result.model_dump_json(by_alias=True), encoding='utf-8'
)
"@
        $err = $py | uv run python - 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            $why = @($err -split '\r?\n' | Where-Object { $_.Trim() })[-1]
            throw "The questioning's answer is not a valid RefineResult: $why`n$(Get-QuestioningOutputTail -Raw $Json)"
        }
        return (Get-Content $tmpOut.FullName -Raw).Trim()
    } finally {
        Remove-Item $tmpIn.FullName, $tmpOut.FullName -ErrorAction SilentlyContinue
    }
}

function Invoke-Questioning {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$Body,
        # Also return the tools the questioning called, in order: { result; tools_called }.
        # The refine eval's Tool Correctness metric reads it (#155); refine does not.
        [switch]$Trace
    )

    $userPrompt = Get-QuestioningPrompt -Title $Title -Body $Body
    $fullPrompt = "$QuestioningSystemPrompt`n`n---`n`n$userPrompt"

    # The questioning is the Refine task, on the Engine setting like every model call.
    $MaxTurns = $OrchestratorConfig.MaxTurns_Refine   # the one questioning budget

    # The questioning is read-only — only the read tools exist, so it cannot write to
    # the working tree; the orchestrator alone owns mutations. The run's ending says
    # whether there is an answer: a run that stops on its turn budget has none.
    $run = Invoke-EngineTask -Task 'Refine' -Prompt $fullPrompt -Label 'Questioning' `
        -Tools 'Read', 'Glob', 'Grep' -MaxTurns $MaxTurns

    # A spent allowance is the orchestrator's to pause on, never a failed questioning.
    Stop-StageOnUsageLimit -Run $run -Label 'Questioning'
    if ($run.Outcome -eq 'max_turns') {
        throw "The questioning stopped with 'error_max_turns' after its turn budget ($MaxTurns turn(s)):`n$(Get-QuestioningOutputTail -Raw $run.Reply)"
    }
    if ($run.Outcome -ne 'finished') {
        throw "The questioning gave no result ($($run.Cause)):`n$(Get-QuestioningOutputTail -Raw "$($run.Output)`n$($run.Reply)")"
    }

    $validated = Test-RefineResultSchema -Json (ConvertFrom-JsonReply -Raw $run.Reply)
    $result    = $validated | ConvertFrom-Json
    if ($Trace) { return [pscustomobject]@{ result = $result; tools_called = @($run.ToolsCalled) } }
    return $result
}
