#Requires -Version 7.0
<#
.SYNOPSIS
    Backlog gate, Architect step -- the placement written into the issue.

.DESCRIPTION
    Orchestrator library -- loaded by Orchestrator.psm1; Invoke-Architect is called by
    the orchestrator (Invoke-Orchestration -From refine) between Refine and Plan, as part of the
    pre-backlog alignment that grants agent:backlog.

    Decides where the change's new logic lives and records it as the
    `## Architecture Impact` section IN the issue body (the issue is the single
    cross-runtime carrier; there is no .planning/ directory). Then marks
    readiness.architected in the issue-carried state so Test-Readiness can clear.

      1. Placement: one agentic Architect call over the whole repository (src/ and
         .github/orchestrator/ alike), checked against
         .agents/skills/architect/answer.schema.json. Format-ArchitectPlacement
         renders its fields as the Placement and Purpose risks lists. A call that ends
         without a checked answer writes `unknown`, never `none`; a usage limit pauses.
      2. Upsert the `## Architecture Impact` body section (Set-IssueBodySection).
      3. Mark readiness.architected (Set-PlanningReadiness).

    Decisions are pure and private (Coding Principle 4): Get-PlacementPrompt,
    Get-PlacementOutcome, Get-ArchitectReadinessNote and Format-ArchitectPlacement take
    inputs and return a value. Invoke-PlacementCall and Invoke-Architect are the edges:
    they do the I/O and switch only on the values those decisions return.
#>

$ErrorActionPreference = 'Stop'
# Module-internal library -- loaded by Orchestrator.psm1 (which loads Config.ps1 first).
# Not dot-sourced individually; declares no top-level param(): dot-sourcing runs it in the caller's scope.

# ── Placement (rendered from the checked answer) ─────────────────────────────

# The Placement and Purpose risks lines of the Architecture Impact section, rendered
# only from the Architect call's checked answer (.agents/skills/architect/answer.schema.json).
# No answer ($null) renders both as unknown: a placement that was never decided must not
# read as one with nothing to place or no file at risk.
function Format-ArchitectPlacement {
    param($Answer = $null)
    if ($null -eq $Answer) {
        return (@('**Placement:** unknown', '**Purpose risks:** unknown') -join "`n")
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $placements = @($Answer.placements | Where-Object { $_ })
    if ($placements.Count -eq 0) {
        $lines.Add('**Placement:** none — the change adds no new logic')
    } else {
        $lines.Add('**Placement:**')
        foreach ($p in $placements) {
            $reuse = @($p.reuse | Where-Object { $_ } | ForEach-Object { "$($_.function) (``$($_.path)``)" })
            $reuseText = if ($reuse.Count -gt 0) { $reuse -join ', ' } else { 'none' }
            $lines.Add("- $($p.logic) → $($p.module_map_row), ``$($p.file)``, reuse: $reuseText")
        }
    }
    $risks = @($Answer.purpose_risks | Where-Object { $_ })
    if ($risks.Count -eq 0) {
        $lines.Add('**Purpose risks:** none')
    } else {
        $lines.Add('**Purpose risks:**')
        foreach ($r in $risks) { $lines.Add("- ``$($r.file)`` — $($r.second_purpose) — split: $($r.proposed_split)") }
    }
    return ($lines -join "`n")
}

# The Architect call's prompt, from the issue's title and body and the rendered owner
# comments.
function Get-PlacementPrompt {
    param($Title, $Body, $OwnerComments)
    return @"
You are the architect of this repository. Decide where the new logic of this GitHub
issue lives, before anyone plans or writes it. Follow the architect skill's
§ Placement (.agents/skills/architect/SKILL.md).

ISSUE TITLE: $Title
ISSUE BODY:
$Body
$OwnerComments

Read the repository with your tools before you answer: first the Module Map and the
Issue-Type Index of CONTEXT.md (the project's paths) and of TEMPLATE.md (the
template-owned paths), then the files those rows name. Cover the whole repository —
the application in src/ and the PowerShell orchestrator in .github/orchestrator/
alike.

For each piece of new logic the issue adds, name the Module Map row that owns it and
the file it goes in, and every existing function it should reuse, with that
function's path. Name every file whose one purpose the change would blur, with a
proposed split.

Consolidate similar code only on the third repeat (Rule of Three), or earlier when
two functions are clearly one concept — they change for the same reason. Below that,
name the function to reuse rather than proposing a new shared helper.

Your answer is checked against the architect skill's answer.schema.json:
- ``placements``: one item per piece of new logic — ``logic`` (one line),
  ``module_map_row`` (the owning row's Module name), ``file`` (the relative path that
  owns it) and ``reuse`` (``{function, path}`` items; empty when none).
- ``purpose_risks``: one item per file at risk — ``file``, ``second_purpose``,
  ``proposed_split``; empty when no file takes on a second purpose.
"@
}

# The one Architect call: where each piece of the issue's new logic lives. Returns the
# engine's run ({ Outcome; Answer; Cause; ... }); a usage limit pauses the stage here.
# Reads the issue and its owner comments, builds the prompt with Get-PlacementPrompt,
# and calls the engine against the architect answer schema.
function Invoke-PlacementCall {
    param([Parameter(Mandatory)][int]$IssueNumber)
    # Everything up to the engine call fails before the agent runs (#565). The schema is
    # the copy read when the module was imported, never the branch's.
    try {
        $issue  = Read-Issue -IssueNumber $IssueNumber -What 'architect'
        $owner  = Format-OwnerComments -IssueNumber $IssueNumber
        $prompt = Get-PlacementPrompt -Title $issue.title -Body $issue.body -OwnerComments $owner
        $schema = Get-StageSchema -Stage architect -Name Answer
    } catch { Set-BeforeAgent -ErrorRecord $_; throw }

    $run = Invoke-EngineTask -Task 'Architect' -Prompt $prompt -Label 'Architect' `
        -Tools 'Read', 'Glob', 'Grep' -MaxTurns $OrchestratorConfig.MaxTurns_Architect -Schema $schema
    Stop-StageOnUsageLimit -Run $run -Label 'Architect'
    return $run
}

# What the Architect call's run gave: { Answer; Cause }. The checked answer when the
# call finished with one; otherwise no answer and the cause it ended without one.
function Get-PlacementOutcome {
    param($Run = $null)
    if ($Run.Outcome -eq 'finished' -and $null -ne $Run.Answer) {
        return [pscustomobject]@{ Answer = $Run.Answer; Cause = $null }
    }
    $cause = if ($Run.Cause) { "$($Run.Cause)" } else { "the call ended on $($Run.Outcome) without a checked answer" }
    return [pscustomobject]@{ Answer = $null; Cause = $cause }
}

# The populated_by text of readiness.architected: whether the placement was decided.
function Get-ArchitectReadinessNote {
    param($Answer = $null)
    return "architecture ($(if ($Answer) { 'placement' } else { 'placement unknown' }))"
}

# ── Architect step entry point ────────────────────────────────────────────────

function Invoke-Architect {
    param([int]$IssueNumber)
    Write-Log "  Architect — placement for issue #$IssueNumber" -Color Yellow

    # ── Placement: one Architect call over the whole repository ────────────────
    # A usage limit pauses the stage (Invoke-PlacementCall stops it). Any other end
    # without a checked answer — an error, the turn budget, no answer — is reported as
    # unknown with its cause, and the stage goes on: placement is never read as clean.
    $answer = $null; $placementCause = $null
    try {
        $run     = Invoke-PlacementCall -IssueNumber $IssueNumber
        $outcome = Get-PlacementOutcome -Run $run
        $answer  = $outcome.Answer
        $placementCause = $outcome.Cause
    } catch {
        if ((Get-StageOutcome -ErrorRecord $_).Follows -eq 'pause') { throw }
        $placementCause = "the call failed: $($_.Exception.Message)"
    }
    if ($placementCause) {
        Write-Log "  ⚠️ Architect placement unknown — $placementCause" -Color Yellow
        Add-Comment -Number $IssueNumber -Body ("🤖⚠️ Architecture placement unknown — $placementCause. " +
            "Plan places the logic by the Module Map instead.")
    }

    # ── Write the impact INTO the issue body (no .planning/) ───────────────────
    $section = "## Architecture Impact`n`n$(Format-ArchitectPlacement -Answer $answer)"
    Set-IssueBodySection -IssueNumber $IssueNumber `
        -BeginMarker $KanbanArchBeginMarker -EndMarker $KanbanArchEndMarker -Markdown $section
    Write-Log "  Architecture Impact written to issue #$IssueNumber body." -Color DarkGray

    Set-PlanningReadiness -IssueNumber $IssueNumber -Stage 'architected' -StageLabel 'architect' `
        -PopulatedBy (Get-ArchitectReadinessNote -Answer $answer)

    Add-Comment -Number $IssueNumber -Body '· architected — placement written to issue body'
    Write-Log "  Issue #$IssueNumber — readiness.architected ✓" -Color Green
}
