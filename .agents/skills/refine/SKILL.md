---
name: refine
description: Use when starting a new feature or task and alignment on requirements, interfaces, and architectural boundaries is needed before any code is written
---

# Refine

## Overview

Prevents premature implementation by forcing full alignment on domain language, architectural boundaries, and interface contracts before a single line of code is written. The agent plays an adversarial Senior Architect — relentless, codebase-first, and always opinionated.

**Primary artifact:** `CONTEXT.md` (the project's glossary + boundaries), `TEMPLATE.md` (the template's, in the template repository only) and Agent Brief (interface-first specification)

## Scope

**Owns:** The questioning protocol, shared language construction, the `CONTEXT.md` / `TEMPLATE.md` schema, `AGENTS.md` persistence rules, ADR creation (MADR format), Agent Brief synthesis, context window initialisation.

**Does not own:** Architecture mapping and static analysis (→ `architect`), PRD and issue creation (→ `plan`), code implementation (→ `implement`).

**Interfaces with:** `architect` — topology validates boundaries declared in `CONTEXT.md` (`TEMPLATE.md` for a template-owned path). `plan` — Agent Brief is the direct input to Lean PRD synthesis.

## When to Use

- Starting any new feature, service, or significant refactor
- Shared language is ambiguous or missing
- Architectural boundaries haven't been agreed before coding begins

**Do NOT use for:** Architecture mapping or dependency analysis (→ `architect`), decomposing requirements into issues (→ `plan`).

## Required Inputs

- Existing codebase (read before asking any questions)
- Raw user request or problem statement
- Current `CONTEXT.md` (if it exists) and the inherited constraints in `TEMPLATE.md` § Architectural Constraints; the rest of `TEMPLATE.md` only when the work touches a template-owned path
- `.out-of-scope.md` (if it exists) — the ledger of rejected and deferred concepts

## Primary Outputs

- `CONTEXT.md` with the project's glossary, bounded contexts, and architectural constraints; a glossary term lands where § Glossary Destination Rule sends it
- `.out-of-scope.md` entries for rejected concepts
- `AGENTS.md` persistence rules (one-time setup; updated only in `refine` sessions)
- ADRs (one per architectural decision made during the questioning)
- Agent Brief (interface-first specification; input to `plan`)

## Core Pattern

### The Questioning Protocol

Run relentlessly. Walk every branch of the decision tree. Resolve dependencies between decisions one by one before moving on.

**Rule 1 — Codebase first.** If a question can be answered by reading the codebase, read it. Never ask the human what the code already says. Exception: when the issue or an Architectural Constraint reserves a choice for the owner — it asks to "decide", or says the choice is the owner's decision — that choice is never yours, however clearly the code points one way. Refine always asks when an issue names a managed cloud resource, even when a container or package can stand in, and recommends the stand-in when there is one (`TEMPLATE.md` § Local first): neither the issue naming the resource nor Local first preferring a container settles that choice; only an owner's decision already recorded for that resource, on the issue, inherited from its parent or in an ADR, does. A choice the issue needs but leaves open is also the owner's when it is costly to change later or a user sees it: how stored data is named, laid out or structured; the names and shape of a command, page or file the user works with; which outside service or package is used. So is a choice that needs the owner's judgement on taste, policy, strategy or deadlines, also when it falls outside those three groups: for example what counts as the owner's decision, or when a new mode takes effect. Such a left-open choice counts as answered, and is not asked again, when the issue, an ADR, `CONTEXT.md` or an Architectural Constraint settles it, or when the project's existing code already does the same kind of thing one way: follow that and record it in `decided_questions[]` with the evidence. Ask only when the choice is new or would depart from the pattern. Put every choice you ask in `open_questions[]` with your recommendation; the evidence goes there. Every other choice stays with you, and a choice inside the code that no user sees is never a question. When the issue asks for something an entry of `.out-of-scope.md` rejects, ask the owner in one open question that names the entry by its heading and recommends leaving it out as option A, unless a recorded owner decision on that entry settles it.

**Rule 2 — Always recommend.** Every question must include the agent's recommended answer. Asking without a recommendation is not questioning — it is delegating.

**Rule 3 — No branch left open.** A decision is resolved only when every alternative has been examined and rejected or accepted. Partial resolution is not resolution.

**Rule 4 — Interface before implementation.** The Agent Brief is written in terms of contracts and schemas. It must never reference file paths or line numbers — those are volatile.

**Rule 5 — Smallest complete scope.** The Agent Brief specifies the smallest version that does the core job. Every feature, option or flexibility the issue did not ask for is named in Out of Scope in one line — it is not built, and `plan` does not re-propose it. A vague issue gets the smallest version, not the most complete one.

**Pragmatic Programmer checks during the questioning:**
- Dig for real requirements, not stated desires (PP-51)
- Think like a user, not a builder (PP-52)
- Prefer long-lived abstractions over implementation details (PP-53)
- Surface broken windows — name them, don't work around them (PP-4)
- Propose options, not excuses (PP-3)

### TEMPLATE.md and CONTEXT.md Schemas

The context is two documents. `TEMPLATE.md` is template-owned: the template's map of itself, renewed by every template update and never edited in a project. `CONTEXT.md` is project-owned: the project's own map, never overwritten by an update. This section is the one definition of both; other skills point here.

`TEMPLATE.md` — headings in file order (Architectural Constraints first, so Session Initialisation can read it alone; no Out of Scope section):

```markdown
## Architectural Constraints
Invariants every project inherits.

## Glossary
| Term | Definition | Disambiguation |   ← the template's workflow terms

## Bounded Contexts
| Context | Owns | Does Not Own |   ← template-owned paths (.agents/skills/, .github/orchestrator/)

## Module Map
| Module | Path | Bounded Context | Purpose |   ← template-owned paths only

## Issue-Type → Files Index
| Working on... | Read first |   ← work on template-owned paths
```

`CONTEXT.md` — headings in file order:

```markdown
## Architectural Constraints
The project's own constraints (the inherited ones are in TEMPLATE.md).

## Glossary
| Term | Definition | Disambiguation |   ← the project's own domain terms

## Bounded Contexts
| Context | Owns | Does Not Own |   ← src/, docs/adr/ and other project-owned paths

## Module Map
| Module | Path | Bounded Context | Purpose |   ← src/ and project rows; every new top-level src/<domain>/ gets a row here

## Issue-Type → Files Index
| Working on... | Read first |   ← work on project-owned paths

## Out of Scope
Link to `.out-of-scope.md`, the one ledger of rejected and deferred concepts.
```

### Glossary Destination Rule

A term about the template's workflow — stages, lanes, the orchestrator, checks, engines, labels — goes to `TEMPLATE.md`'s Glossary, and only in the template repository: a project never edits `TEMPLATE.md`, which every template update replaces. A term of the project's own domain goes to `CONTEXT.md`'s Glossary. The same split holds for Module Map and Index rows: a template-owned path's row goes to `TEMPLATE.md`, a `src/` or other project row to `CONTEXT.md`. The `glossary_diffs` answer (`answer.schema.json`) carries no destination field; the rule decides it.

### AGENTS.md Persistence Rules

`AGENTS.md` holds standing instructions that apply to every session, whichever engine runs it. It is loaded at the top of every conversation before any task begins. Contents: style preferences, response format rules, context initialisation order, provider-specific quirks. Never modify `AGENTS.md` during implementation — changes go through a `refine` session.

### ADR Format (MADR)

Every architectural decision made during the questioning becomes a MADR:

```markdown
# ADR-NNN: Title

## Status
[Proposed | Accepted | Deprecated | Superseded by ADR-NNN]

## Context and Problem Statement
...

## Considered Options
- Option A
- Option B

## Decision Outcome
Chosen: Option A — because [justification].

### Positive Consequences
### Negative Consequences

## Pros and Cons of the Options
### Option A
- Good, because ...
- Bad, because ...
```

Store ADRs in `docs/adr/`. Reference by number in the Architectural Constraints of `TEMPLATE.md` or `CONTEXT.md`, whichever holds the constraint.

## Quick Reference

| Artefact | Owner | When written |
|---|---|---|
| `CONTEXT.md` | `refine` | Start of session; Module Map / Index rows ride in the implementing PR |
| `TEMPLATE.md` | `refine` (template repository only) | As `CONTEXT.md`, for template terms, constraints and template-owned rows; renewed in a project by every template update |
| `AGENTS.md` | `refine` | One-time setup; updated only in `refine` sessions |
| ADR (MADR) | `refine` | One per architectural decision made during the questioning |
| Agent Brief | `refine` | End of the questioning; input to `plan` |

**Context sensitivity:** High. Begin only in Smart Zone (< 100k tokens). If already in Transition Zone, compact before starting. Never begin a questioning session in the Dumb Zone (> 250k tokens).

## Unattended run (refine's questioning)

The interactive questioning has an unattended analog: refine's questioning,
`Invoke-Questioning` in `.github/orchestrator/stages/Refine.ps1`, which the
orchestrator's `Invoke-Refine` calls. It enforces Rules 1-5 above without a human
in the loop and answers in the shape `answer.schema.json` beside this skill
defines: the Agent Brief, open and decided questions, and proposed glossary diffs.

**Carrier.** The output is written into the GitHub issue body —
the single cross-runtime carrier; there are no local planning files such as `.planning/`.

- Agent Brief → Markdown section bounded by `<!-- AGENT-BRIEF:BEGIN/END -->`
  markers. Frontmatter records `populated_by: refine`.
- Open/decided questions → the `open_questions[]` / `decided_questions[]` arrays
  inside the AGENT-STATE JSON block. Open questions block backlog entry per the
  readiness gate (`Test-Readiness`).
- Every open question is multiple choice: `decision` holds the recommendation
  (option A) and `alternatives` two genuine alternatives (B, C). The orchestrator
  asks them in the issue itself — a `## Decisions` body section plus a comment,
  label `human:decision` — and the owner answers in a plain comment (`ok`, `1B`,
  `2: own words`). The answer check records each decision or asks a follow-up;
  its answer has the shape `answer-check.schema.json` beside this skill defines.

**Readiness lanes.** `refine`, `architect`, and `plan` are NOT kanban lanes —
they are pre-backlog readiness flags in the same JSON state block. The four
board lanes (Backlog, Implementing, Review, Shipped) are the only lanes the
project board surfaces.

**Running it by hand.** The questioning is private to the orchestrator module and
has no script of its own. To run it on stored cases, run the refine eval
(`uv run pytest -m eval tests/evals/test_refine_eval.py`), which calls
`Invoke-Questioning -Trace` inside the module. The whole refine stage runs on a
live issue, writing to it, with
`pwsh -NoProfile -File .github/orchestrator/orchestrator.ps1 refine -Issue <N>`.

The engine checks each answer against its schema before the orchestrator writes
anything to the issue. A questioning that ends without a checked answer raises and
aborts the refine phase — partial alignment never makes it to the issue body.

## Common Mistakes

**Asking before reading the codebase.**
If the answer is in the code, find it. Asking the human wastes alignment time and breaks trust in the agent's competence. Which choices are the owner's is the exception in Rule 1.

**Questions without recommendations.**
An agent that only asks is not a Senior Architect — it is a junior taking notes. Every question needs a stated position.

**Agent Brief contains file paths.**
File paths are volatile. The brief must reference interfaces, schemas, and contracts only. A brief with file paths will rot before it reaches `plan`.

**Starting a questioning session mid-Transition Zone.**
Alignment requires precise reasoning. A session started at 150k tokens will drift before it reaches agreement. Compact first.

**A brief that builds the most complete version.**
A vague issue invites a full-featured brief, and every downstream stage inflates with it. Specify the core job; everything else is one line in Out of Scope.
