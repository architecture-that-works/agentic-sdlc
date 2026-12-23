---
name: architect
description: Use when mapping dependencies, identifying structural anti-patterns, computing blast radius of a proposed change, validating topology against boundaries declared in CONTEXT.md (TEMPLATE.md for template-owned paths), or auditing the whole repo for bugs, risk and bloat before any issue exists
---

# Architect

## Overview

Prevents structural drift and unplanned side-effects by making the dependency topology visible before changes are committed. Every proposed change gets a blast-radius computation; findings that violate the boundaries in `CONTEXT.md` (`TEMPLATE.md` for a template-owned path) block progress. Standalone, the same eye audits the whole repo and drafts what it finds as issues for the owner to file.

**Primary artifact:** Architecture map with dependency metrics and blast-radius report posted as a PR comment; for an audit, ranked findings, each drafted in the report under the issue template's headings.

## Scope

**Owns:** Placement of an issue's new logic (which Module Map row and file own it, what it reuses, which file's purpose it would blur), dependency graph generation and visualisation, circular dependency and layer-violation detection, deep/shallow module identification, fragility and coupling metric interpretation, blast-radius computation, GitHub Issue cross-reference loop, refactoring demand enforcement, the standalone repo audit.

**Does not own:** Domain model design decisions (→ `refine`), judging a single change (→ `review`), infrastructure, deployment topology and CI/CD configuration (`.github/workflows/`).

**Interfaces with:** `refine` — topology validates the boundaries declared in `CONTEXT.md`, or in `TEMPLATE.md` for template-owned paths. `plan` — blast-radius findings gate scope decisions in the Lean PRD, and `paths_to_modify` follows Architecture Impact § Placement. `implement` — puts logic where § Placement says, or records a `placement_deviations` item (owning row and reason) in its answer. `review` — logic placed against § Placement, or a file that takes on a second purpose, is a BLOCK finding unless review accepts the deviation's reason. `review` — blast-radius report is posted as a PR comment for reviewer visibility; the repo audit reuses `review`'s finding categories and severities.

## When to Use

- Before committing any change that touches more than one module
- When a `refine` session declares a new boundary that needs structural validation
- When fragility or coupling signals suggest a refactoring is overdue
- When `review` surfaces a pattern-grade failure
- When asked to audit the repo, find bloat, or say what can be deleted — standalone, no issue yet

**Do NOT use for:** Domain modelling or glossary decisions (→ `refine`), writing implementation code (→ `implement`), reviewing one PR (→ `review`).

## Required Inputs

- Current codebase — `src/` and `.github/orchestrator/` alike
- The issue (orchestrated): its title, body and owner comments
- `CONTEXT.md` bounded contexts (defines the layer boundaries to validate against); `TEMPLATE.md`'s for template-owned paths
- PR diff or list of proposed changed modules

## Primary Outputs

- Placement (orchestrated): the checked answer of [answer.schema.json](answer.schema.json) — `placements[]` and `purpose_risks[]` — rendered by the orchestrator into the issue's Architecture Impact section
- Dependency graph (written to filesystem — never loaded into context in full)
- Blast-radius report (posted as a PR comment via `gh pr comment`)
- List of blocked / at-risk / safe modules
- Refactoring recommendation (proceed | refactor first | block)
- Repo audit: at most 20 ranked findings; each one but the small suggestions drafted as an issue in the report

## Core Pattern

### Placement (orchestrated)

The architect stage (`.github/orchestrator/stages/Architect.ps1`) makes one judgement call per issue, before plan, over the whole repository: the application in `src/` and the PowerShell orchestrator in `.github/orchestrator/`. Its fan-in figures — computed only over `src/`'s Python, and only above five files — are one input; the Module Maps decide.

1. **Read the maps first.** The Module Map and Issue-Type Index of `CONTEXT.md` (the project's paths) and `TEMPLATE.md` (the template-owned paths), then the files the rows name. A row names its paths and each file's purpose, never a function (`.github/checks/check-module-map-names.ps1`); functions to reuse go in the placement answer, not in the map.
2. **Place each piece of new logic.** Name the Module Map row (its Module name) that owns it and the file it goes in — the file whose one purpose it shares. A new file only under the row that owns it.
3. **Reuse before writing.** Name every existing function the logic should call instead of writing again, with its path.
4. **Name purpose risks.** A file the change would give a second purpose — a second reason to change — goes in `purpose_risks` with that purpose and a proposed split. Empty when none; never invented.
5. **Rule of Three.** Consolidate similar code only on the third repeat, or earlier when two functions are clearly one concept (they change for the same reason). Below that, name the function to reuse rather than propose a shared helper. No duplicate-code tool is run.

The orchestrator renders the answer's fields — never free text — under the fan-in lines:

```
**Placement:**
- <logic> → <Module Map row>, `<file>`, reuse: <function> (`<path>`) | none
**Purpose risks:**
- `<file>` — <second purpose> — split: <proposed split>        (or: **Purpose risks:** none)
```

**Failure reads `unknown`, never clean.** A call that ends without a checked answer (an error, the turn budget, no answer) writes `**Placement:** unknown` and `**Purpose risks:** unknown`, posts a 🤖⚠️ comment naming the cause, and still marks the issue architected; plan then places by the Module Map. A failed fan-in analysis writes `unknown` the same way. A usage limit pauses the stage instead. The At-risk / Safe / Recommendation lines stay fan-in-derived.

Existing misplaced code is realigned by its own issues, not by placement: placement decides only where the issue's *new* logic lives.

### Dependency Analysis

Use whatever static analysis tool is available for the language (e.g. `pyreverse`, `pydeps`, `dependency-cruiser`, `madge`). Output to filesystem — never load raw graph data into the context window.

**What to look for:**
- Circular dependencies — flag immediately, block merge
- Layer boundary violations — flag per boundaries in `CONTEXT.md` (`TEMPLATE.md` for a template-owned path)
- God Objects — single module with high fan-in from multiple layers
- Anemic domain models — logic scattered across thin wrappers

**Module depth classification:**
- **Deep module:** Large implementation, small interface. Target state.
- **Shallow module:** Interface complexity ≈ implementation complexity. Refactoring trigger.

### Blast-Radius Computation

Run before any code is committed to a PR. Steps:

1. Identify all modules directly changed
2. Trace all callers and dependents (one level up)
3. Check each against layer boundaries in `CONTEXT.md` (`TEMPLATE.md` for a template-owned path)
4. Classify each affected module: **safe** (within boundary) or **at-risk** (crosses boundary)
5. Post the report as a PR comment using `gh pr comment`

**Blast-radius report format:**
```
## Blast-Radius Report

**Changed:** module-a, module-b
**At-risk:** module-c (crosses domain boundary defined in CONTEXT.md §Bounded Contexts; TEMPLATE.md's for a template-owned path)
**Safe:** module-d, module-e

**Recommendation:** [proceed | refactor first | block]
```

### GitHub Issue Research Loop

After generating the topology report, cross-reference findings with open GitHub Issues:
```bash
gh issue list --search "<terms> in:title,body" --state open --json number,title,body | jq '.[] | ...'
```
Flag any open issue that overlaps with the current blast-radius. Prevents duplicate work.

### Repo Audit (standalone)

Audit like the senior developer who just inherited the repo and will be paged when it breaks. Changes nothing and opens no issue; its output is a report of drafted issues.

1. **Map first.** Read the README, the build and deploy config, the dependency list, the entry points (the Module Maps in `CONTEXT.md` and `TEMPLATE.md`) and the tests. Find the expected load — one person running a script, or many users and processes at once — and say which you assumed. Trace the main flows end to end (input, storage, output) and read those paths fully: user input, auth, data writes, anything shared between processes. Big repo: go deep where a mistake costs the most, not file by file, and say what you did not read.
2. **Look for** the `review` finding categories, in order: bug, risk, scale, missing test, speed, lean (REFERENCE § Finding categories in `review`). Before calling code unused, grep the whole tree — tests, fixtures, config and string references included.
3. **Check** each finding the way `review` does: a concrete case or no finding; the smallest fix, preferably one that deletes.
4. **Dedupe** against open issues (the research loop above) and `.out-of-scope.md`.
5. **Report**, at most 20 findings, most important first, no severity tags: `What this repo does:` and the load assumed; the numbered three-part findings (defect / case / fix); `Verdict:` healthy, or the numbers to fix first; `Lean: -<N> lines, -<M> dependencies possible.`; `Not checked:`.
6. **Draft each finding as an issue in the report** — except the small suggestions (INFO in `review`'s table), which stay plain findings — one per finding, under the issue template's headings, with no label, estimate or priority line; template in [REFERENCE.md](REFERENCE.md). The owner files the ones they want through `intake` (`.agents/skills/intake/SKILL.md`), the one way in; `refine` sizes and takes it from there.

## Quick Reference

| Signal | Action |
|---|---|
| New logic in an issue | One placement: owning row, file, reuse; purpose risks |
| Placement call ended without an answer | `unknown` + 🤖⚠️ comment — never `none` |
| Circular dependency | Block — do not proceed |
| Layer boundary violation | Block — flag in blast-radius report |
| Shallow module detected | Trigger REFACTOR phase in `implement` |
| Pattern grade F | Block — raise with `refine` before `plan` |
| Blast-radius crosses boundary | Post report, await explicit approval |
| Audit finding (not a small suggestion) | One drafted issue each in the report; the owner files it through `intake` |

**Context sensitivity:** Medium. Graph outputs go to filesystem; only summary metrics enter context. Safe to run in Transition Zone if raw outputs are offloaded.

## Common Mistakes

**Placing by proximity.**
New logic goes in the file whose Module Map row owns it, not the file nearest the call site. A file that gains a second reason to change is a purpose risk, named with its split.

**Extracting a shared helper on the second copy.**
Two similar functions stay apart until a third appears — unless they are one concept and change for the same reason. Say "reuse X" instead.

**Loading raw graph output into context.**
Dependency graphs can be thousands of lines. Write to disk, read only the summary. Loading the full graph pushes the session into Transition Zone.

**Skipping blast-radius for "small" changes.**
Blast radius is non-negotiable regardless of change size. A one-line change in a high-fan-in module can have a wide blast radius.

**Blocking without a recommendation.**
Every block must include a concrete recommendation: refactor X before proceeding, or raise with `refine` to revise the boundary.

**Auditing file by file.**
A complete walk of a big repo produces two hundred nits and misses the race. Go where a mistake costs the most — input, auth, writes, shared state — and say what you did not read.

**Opening audit issues with labels.**
Labels are the orchestrator's output. Write the block without one; `refine` sets `agent:backlog` or `human:decision`.
