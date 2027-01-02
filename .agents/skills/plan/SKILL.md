---
name: plan
description: Use when synthesising a Lean PRD from an Agent Brief, decomposing requirements into GitHub Issues, or checking scope against existing issues and out-of-scope decisions
---

# Plan

## Overview

Prevents unbounded scope and re-proposed rejected ideas by turning the Agent Brief into a structured Lean PRD, then breaking it into child issues — opened by the orchestrator, unlabelled — before any code is written.

**Primary artifact:** Lean PRD published as a GitHub Issue, decomposed into grabbable child issues.

## Scope

**Owns:** Lean PRD synthesis, tracer bullet framing, user story format, issue decomposition and the needs-the-owner hint of each child, deduplication against open issues and `.out-of-scope.md`, testing decisions per behaviour.

**Does not own:** Domain glossary or shared language (→ `refine`), static analysis or blast-radius data (→ `architect`), code implementation (→ `implement`), PR creation or branch naming (the orchestrator).

**Interfaces with:** `refine` — Agent Brief is the primary input. `architect` — blast-radius findings gate scope decisions. `implement` — testing decisions in the PRD define acceptance criteria for the RED phase.

## When to Use

- Agent Brief has been signed off by `refine`
- Architecture map and blast-radius report are available from `architect`
- Ready to break work into trackable, executable issues

**Do NOT use for:** Glossary or boundary decisions (→ `refine`), topology or dependency analysis (→ `architect`), writing any code (→ `implement`).

## Required Inputs

- Signed-off Agent Brief (from `refine`)
- Blast-radius report (from `architect`)
- Architecture Impact § Placement and § Purpose risks (from `architect`) — binding for `paths_to_modify` (§ Placement)
- Access to `gh` CLI for deduplication (read-only: plan never opens an issue itself)
- `.out-of-scope.md` knowledge base (flat file — one `## ` heading per rejected concept)

## Primary Outputs

- Lean PRD published into the parent issue's body
- Decomposed child issues, each a title, sections and `needs_owner` hint (refine sizes and prioritises each) — the orchestrator opens them, unlabelled, and refine runs on each when it opens
- `.out-of-scope.md` entries for explicitly deferred concepts
- For an issue below the epic size: the Implementation Plan, and its `docs_read` field (§ Docs read)

## Placement

The architect stage writes, in the issue's Architecture Impact section, a **Placement** list (each piece of new logic → its owning Module Map row, file and the functions to reuse) and a **Purpose risks** list (files the change would give a second purpose, each with a proposed split).

- **Binding:** `paths_to_modify` includes each Placement line's owning file, and the plan never puts that logic in another file. Reuse the functions it names instead of writing them again.
- **Purpose risks:** plan the proposed split for each file named, or keep the second purpose out of that file.
- **`unknown`:** the placement was not decided (the call failed). Place the logic by the Module Maps of `CONTEXT.md` and `TEMPLATE.md` yourself — never read `unknown` as "anywhere".
- **Deviation is implement's, not plan's:** when the code proves a placement wrong, implement records it in its answer's `placement_deviations` and review judges the reason. Plan does not override a placement.

## Docs read

The implementation plan of an issue below the epic size records which official docs it was built from, so implement follows them and review checks the code against them.

- **Which packages:** each package that is new to the repository or central to the change. When none qualifies, read nothing and give `none_reason` — one line saying why. Small issues pay no extra reading.
- **Where:** only the hosts in `.github/allowed-web-domains.txt`, with the web tool. The orchestrator fails the plan when an entry's link is on any other host.
- **Which version:** the one `uv.lock` pins, where the site versions its docs. Otherwise `latest` — an unversioned site, or a component outside `uv.lock` (Pester, Docker).
- **What to record:** per entry `package`, `version`, `url` (the page read) and `practice` (the one practice from it the change follows). No quoted or cached page text.
- **Who writes it:** the orchestrator renders `### Docs read` under the plan from the checked `docs_read` field — `- <package> <version> — <url> — <practice>` per entry, or `none — <reason>`. Do not repeat it in `plan_markdown`.
- **Epics:** no Docs read — PRD synthesis has no tools; each child issue gets its own plan and Docs read.

## Core Pattern

### Step 1 — Deduplicate

Before writing a single word of PRD:
```bash
gh issue list --search "<key terms>" --json number,title,state
```
Also check `.out-of-scope.md` for rejected concepts. If the idea was rejected before, it does not get re-proposed — reference the original rejection instead.

### Step 2 — Lean PRD

Write the PRD as a GitHub Issue with this structure:

```markdown
## Problem Statement
One paragraph from the user's perspective. No implementation detail.

## User Stories
- As a [role], I want [action], so that [value].
(Minimum 3; cover the happy path and the two most likely failure modes)

## Tracer Bullet
The single narrowest vertical slice that proves the pipe works:
schema change → API endpoint → consumer response.
This is Issue #1 in decomposition.

## Implementation Decisions
Schema changes and API contracts only. No file paths.

## Testing Decisions
Per behaviour: the existing table or test (named by the behaviour it holds) that gains rows, at the lowest level that can catch the bug; a new test only for new behaviour — `.agents/skills/implement/REFERENCE.md` § Test Strategy. Drives the RED phase in `implement`.

## Out of Scope
Anything explicitly deferred. Feeds `.out-of-scope.md` after merge.
```

### Step 3 — Issue Decomposition

Break the PRD into individual GitHub Issues. Rules:

- **Tracer bullet first** — always Issue #1
- Each issue is independently mergeable
- **No labels at creation.** Every issue is refined on open, and the orchestrator sets
  the labels: refine sets `agent:backlog` or `human:decision` (open questions), and
  ship sets `human:approval` when the merge mode or a protected change keeps the PR for the owner.
- **The orchestrator opens every child.** One function, `New-AgentIssue` (`lib/GitHub.ps1`),
  opens plan's children and the follow-ups of implement and review: one REST call with a title and a body,
  ending with `Parent: #<n>`. A child that needs the owner says so with `needs_owner`, never a label.

```json
{
  "title": "feat(<scope>): <title>",
  "needs_owner": false,
  "sections": { "<heading of the issue template>": "<text, or a list of items>" }
}
```

## Quick Reference

| Step | Action | Tool |
|---|---|---|
| Deduplicate | Search open issues + `.out-of-scope.md` | `gh issue list` |
| PRD | Publish into the parent issue body (between `<!-- AGENT-PRD:BEGIN -->` markers) | `gh issue edit` |
| Decompose | One child per vertical slice, opened by the orchestrator | `New-AgentIssue` |

**Context sensitivity:** Medium. PRD synthesis requires coherent reasoning — run in Smart Zone when possible. Deduplication queries are stateless and safe at any fill level.

## Unattended Invocation

The orchestrator runs the plan stage non-interactively via `Invoke-Plan` in `.github/orchestrator/stages/Plan.ps1`. Plan is the **third readiness stage** (refine → architect → plan) — it is not a board lane and there is no `agent:planning` label. The GitHub issue is the cross-runtime state carrier:

- Architecture / blast-radius and placement are read from the issue (the `## Architecture Impact` body section the architect stage writes between `<!-- ARCH-IMPACT:BEGIN -->` markers), never from a local file.
- The Lean PRD is written into the parent issue body between `<!-- AGENT-PRD:BEGIN -->` / `<!-- AGENT-PRD:END -->` markers.

Standalone invocation:

```pwsh
# For an epic (the carrier's estimate ≥ DecomposeThreshold): dedupe → PRD synthesis →
# child emission. Returns how the plan ended: split, held (on an open question) or
# closed (the owner chose fold or drop) — never done for an epic.
Import-Module .github/orchestrator/Orchestrator.psd1
Invoke-Plan -IssueNumber 42
```

The orchestrator (`Invoke-Orchestration -From refine`) calls the same function directly. On success the function marks `readiness.planned` in the issue-carried AGENT-STATE block. Sharing key terms with an open issue or an `.out-of-scope.md` heading aborts nothing: one checked call (`dedupe.schema.json` beside this skill) judges whether a candidate covers one of the epic's requirements. A covered requirement holds the epic at `human:decision` through one open question — fold into #N (A), split anyway, or drop — without flipping readiness; the owner's chosen option is carried out on the next run and never asked again. An epic whose carrier still holds an open question is held the same way: the owner is asked first, and the epic is split only once every question is answered, so each child gets the owner's decisions. A PRD with zero children fails the attempt.

## Planner note — when a child needs a human

The orchestrator reads the blast radius from the issue carrier (`## Architecture Impact`'s
record). No question is open at a split. When the blast radius is wide, the child
gets a *Planner note* in its body asking refine to confirm the decisions with the owner. It is a
note, not a label: refine decides whether a question is genuinely open.

## Common Mistakes

**Skipping deduplication.**
A concept rejected in `.out-of-scope.md` will be re-proposed without this check. Always search before writing.

**Horizontal slices in decomposition.**
"Implement the data layer" is a horizontal slice — it delivers nothing observable end-to-end. Every issue must cut through all layers from schema to consumer.

**File paths in PRD.**
The PRD must reference interfaces and contracts only. File paths rot. An agent reading a stale path will implement in the wrong location.

**Missing testing decisions.**
If the PRD has no testing decisions, the `implement` RED phase has no acceptance criteria. Every PRD must state, per behaviour, which existing table or test gains rows, or the new test new behaviour needs.
