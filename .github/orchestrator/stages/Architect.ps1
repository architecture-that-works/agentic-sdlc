#Requires -Version 7.0
<#
.SYNOPSIS
    Backlog gate, Architect step -- blast-radius impact and placement written into the issue.

.DESCRIPTION
    Orchestrator library -- loaded by Orchestrator.psm1; Invoke-Architect is called by
    the orchestrator (Invoke-Orchestration -From refine) between Refine and Plan, as part of the
    pre-backlog alignment that grants agent:backlog.

    Computes the architectural blast radius for the change, decides where its new logic
    lives, and records both as the `## Architecture Impact` section IN the issue body (the
    issue is the single cross-runtime carrier; there is no .planning/ directory). Then marks
    readiness.architected in the issue-carried state so Test-Readiness can clear.

      1. Fan-in: if src/ has > 5 .py files, run AST analysis for fan-in / fan-out
         metrics. For trivial codebases (<= 5 files) emit a one-liner so small forks do
         not get fake graphs -- per architect/SKILL.md. These give the At-risk / Safe /
         Recommendation lines that plan's Test-NarrowBlast reads.
      2. Placement: one agentic Architect call over the whole repository (src/ and
         .github/orchestrator/ alike), the fan-in result as one of its inputs, checked
         against .agents/skills/architect/answer.schema.json. Format-ArchitectPlacement
         renders its fields as the Placement and Purpose risks lists. A call that ends
         without a checked answer writes `unknown`, never `none`; a usage limit pauses.
      3. Upsert the `## Architecture Impact` body section (Set-IssueBodySection).
      4. Set readiness.architected (Set-PlanningReadiness), whatever the analysis gave.
#>

$ErrorActionPreference = 'Stop'
# Module-internal library -- loaded by Orchestrator.psm1 (which loads Config.ps1 first).
# Not dot-sourced individually; declares no top-level param(): dot-sourcing runs it in the caller's scope.

# ── AST-based codebase analysis ───────────────────────────────────────────────

# Runs a Python inline script to collect fan-in / fan-out metrics for every
# .py file in src/. Returns the parsed data object for the blast-radius report, or
# throws with the reason. stderr is kept apart from the JSON: on a cold runner uv
# prints download progress there, and merged into stdout it broke the parse (#222).
function Invoke-CodebaseAnalysis {
    param([string]$SrcPath)

    $pyScript = @'
import ast, json, pathlib, collections, sys

src = pathlib.Path("src")
if not src.exists():
    print(json.dumps({"modules": [], "fan_out": {}, "fan_in": {}}))
    sys.exit(0)

fan_out = {}
for f in sorted(src.rglob("*.py")):
    rel = str(f.relative_to(src).with_suffix("")).replace("\\", ".").replace("/", ".")
    try:
        tree = ast.parse(f.read_text(encoding="utf-8", errors="replace"))
        deps = set()
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                for alias in node.names:
                    deps.add(alias.name)
            elif isinstance(node, ast.ImportFrom) and node.module:
                if node.level > 0 or node.module.startswith("src"):
                    deps.add(node.module)
        fan_out[rel] = sorted(deps - {""})
    except Exception:
        fan_out[rel] = []

fan_in: dict = collections.defaultdict(list)
for mod, deps in fan_out.items():
    for dep in deps:
        fan_in[dep].append(mod)

print(json.dumps({
    "modules": sorted(fan_out.keys()),
    "fan_out": fan_out,
    "fan_in": dict(fan_in)
}))
'@

    $pyTmp  = New-TemporaryFile
    $errTmp = New-TemporaryFile
    try {
        $pyScript | Out-File $pyTmp.FullName -Encoding utf8
        $jsonOut = uv run python $pyTmp.FullName 2> $errTmp.FullName | Out-String
        $exit    = $LASTEXITCODE
        $stderr  = "$(Get-Content $errTmp.FullName -Raw -ErrorAction SilentlyContinue)".Trim()
        if ($exit -ne 0 -or -not $jsonOut.Trim()) {
            throw "static analysis exited $exit with no result: $stderr"
        }
        try   { return $jsonOut.Trim() | ConvertFrom-Json -ErrorAction Stop }
        catch { throw "static analysis output is not JSON: $($jsonOut.Trim())" }
    } finally {
        Remove-Item $pyTmp.FullName, $errTmp.FullName -ErrorAction SilentlyContinue
    }
}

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

# The one Architect call: where each piece of the issue's new logic lives. Returns the
# engine's run ({ Outcome; Answer; Cause; ... }); a usage limit pauses the stage here.
# -FanIn is the fan-in analysis's result in one line (the figures, the below-threshold
# note or the analysis error) — an input, never the answer.
function Invoke-PlacementCall {
    param([Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][string]$FanIn)
    $issue = gh issue view $IssueNumber --repo $KanbanRepo --json title,body | ConvertFrom-Json

    $prompt = @"
You are the architect of this repository. Decide where the new logic of this GitHub
issue lives, before anyone plans or writes it. Follow the architect skill's
§ Placement (.agents/skills/architect/SKILL.md).

ISSUE TITLE: $($issue.title)
ISSUE BODY:
$($issue.body)
$(Format-OwnerComments -IssueNumber $IssueNumber)
FAN-IN ANALYSIS (Python sources in src/ only): $FanIn

Read the repository with your tools before you answer: first the Module Map and the
Issue-Type Index of CONTEXT.md (the project's paths) and of TEMPLATE.md (the
template-owned paths), then the files those rows name. Cover the whole repository —
the application in src/ and the PowerShell orchestrator in .github/orchestrator/
alike; the fan-in figures above cover only src/.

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

    $schema = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '../../../.agents/skills/architect/answer.schema.json') |
              ConvertFrom-Json | ConvertTo-Json -Depth 20 -Compress

    $run = Invoke-EngineTask -Task 'Architect' -Prompt $prompt -Label 'Architect' `
        -Tools 'Read', 'Glob', 'Grep' -MaxTurns $OrchestratorConfig.MaxTurns_Architect -Schema $schema
    Stop-StageOnUsageLimit -Run $run -Label 'Architect'
    return $run
}

# ── Architect step entry point ────────────────────────────────────────────────

function Invoke-Architect {
    param([int]$IssueNumber)
    Write-Log "  Architect — blast-radius and placement for issue #$IssueNumber" -Color Yellow

    # ── Fan-in (src/ only): the At-risk / Safe / Recommendation lines ──────────
    $pyCount = @(Get-ChildItem "$_Root\src" -Recurse -Filter '*.py' -ErrorAction SilentlyContinue).Count

    if ($pyCount -le 5) {
        # Trivial codebase — no fake graphs.
        $impact = @(
            "**At-risk:** none ($pyCount .py file(s) in src/ — below the analysis threshold)"
            '**Safe:** all modules'
            ''
            '**Recommendation:** proceed'
        ) -join "`n"
        $fanIn = "not computed — $pyCount .py file(s) in src/, below the analysis threshold of 6."
        Write-Log "  Trivial codebase ($pyCount .py files) — one-liner impact." -Color DarkGray

    } else {
        # Non-trivial codebase — run static analysis.
        Write-Log "  Non-trivial codebase ($pyCount .py files) — running static analysis..." -Color DarkGray

        # A failed analysis is reported as unknown, never as "At-risk: none": an empty
        # blast radius must not read as a clean one.
        $mapData = $null; $analysisError = $null
        try   { $mapData = Invoke-CodebaseAnalysis -SrcPath 'src' }
        catch { $analysisError = $_.Exception.Message }

        $atRisk  = [System.Collections.Generic.List[string]]::new()
        $safe    = [System.Collections.Generic.List[string]]::new()
        $figures = [System.Collections.Generic.List[string]]::new()

        if ($mapData -and $mapData.modules) {
            foreach ($mod in $mapData.modules) {
                $fi = if ($mapData.fan_in.$mod) { @($mapData.fan_in.$mod).Count } else { 0 }
                $figures.Add("$mod=$fi")
                if ($fi -gt 3) {
                    $atRisk.Add("$mod (fan-in=$fi)")
                } else {
                    $safe.Add($mod)
                }
            }
        }

        $atRiskStr = if ($atRisk.Count -gt 0) { $atRisk -join ', ' } else { 'none' }
        if ($safe.Count -gt 0) {
            $safeStr = ($safe | Select-Object -First 5) -join ', '
            if ($safe.Count -gt 5) { $safeStr += " … +$($safe.Count - 5) more" }
        } else {
            $safeStr = 'none'
        }
        $rec = if ($atRisk.Count -gt 0) { 'refactor first — high fan-in modules detected' } else { 'proceed' }

        $impact = @(
            "**At-risk:** $atRiskStr"
            "**Safe:** $safeStr"
            ''
            "**Recommendation:** $rec"
        ) -join "`n"
        $fanIn = "fan-in per module of $pyCount .py file(s) in src/ (above 3 is at risk): " +
            $(if ($figures.Count -gt 0) { $figures -join ', ' } else { 'no module found' })

        if ($analysisError) {
            Write-Log "  ⚠️ Codebase analysis failed — blast radius unknown. $analysisError" -Color Yellow
            $impact = @(
                '**At-risk:** unknown — the static analysis failed, so no module was checked'
                '**Safe:** unknown'
                ''
                '**Recommendation:** review the change''s fan-in by hand before implementing'
            ) -join "`n"
            $fanIn = "unknown — the static analysis failed: $analysisError"
            Add-Comment -Number $IssueNumber -Body ("🤖⚠️ Architecture Impact unknown — the static analysis failed, " +
                "so the blast radius could not be computed.`n``````text`n$analysisError`n``````")
        }
    }

    # ── Placement: one Architect call over the whole repository ────────────────
    # A usage limit pauses the stage (Invoke-PlacementCall stops it). Any other end
    # without a checked answer — an error, the turn budget, no answer — is reported as
    # unknown with its cause, and the stage goes on: placement is never read as clean.
    $answer = $null; $placementCause = $null
    try {
        $run = Invoke-PlacementCall -IssueNumber $IssueNumber -FanIn $fanIn
        if ($run.Outcome -eq 'finished' -and $null -ne $run.Answer) {
            $answer = $run.Answer
        } else {
            $placementCause = if ($run.Cause) { "$($run.Cause)" } else { "the call ended on $($run.Outcome) without a checked answer" }
        }
    } catch {
        if ((Get-StageOutcome -ErrorRecord $_).Follows -eq 'pause') { throw }
        $placementCause = "the call failed: $($_.Exception.Message)"
    }
    if ($placementCause) {
        Write-Log "  ⚠️ Architect placement unknown — $placementCause" -Color Yellow
        Add-Comment -Number $IssueNumber -Body ("🤖⚠️ Architecture placement unknown — $placementCause. " +
            "Plan places the logic by the Module Map instead.")
    }
    $impact += "`n`n" + (Format-ArchitectPlacement -Answer $answer)

    # ── Write the impact INTO the issue body (no .planning/) ───────────────────
    $section = "## Architecture Impact`n`n$impact"
    $ok = Set-IssueBodySection -IssueNumber $IssueNumber `
        -BeginMarker $KanbanArchBeginMarker -EndMarker $KanbanArchEndMarker -Markdown $section
    if ($ok) {
        Write-Log "  Architecture Impact written to issue #$IssueNumber body." -Color DarkGray
    }

    # ── Mark readiness.architected in the issue-carried state ──────────────────
    $placed = if ($answer) { 'placement' } else { 'placement unknown' }
    Set-PlanningReadiness -IssueNumber $IssueNumber -Stage 'architected' -StageLabel 'architect' `
        -PopulatedBy "architecture (blast-radius, $pyCount files; $placed)"

    Add-Comment -Number $IssueNumber -Body '· architected — blast-radius impact and placement written to issue body'
    Write-Log "  Issue #$IssueNumber — readiness.architected ✓" -Color Green
}
