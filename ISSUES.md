# ISSUES.md

Local improvement backlog. Add improvements as Agile User Story blocks below the ISSUES sentinel.

Run `pwsh -NoProfile -File .github/orchestrator/sync.ps1` to push pending blocks to GitHub Issues and the project board.
Run `pwsh -NoProfile -File .github/orchestrator/sync.ps1 -DryRun` to preview without making changes.

---

## Block Format

Every block must follow this structure exactly so `pwsh -NoProfile -File .github/orchestrator/sync.ps1` can parse it:

```
ISSUE: [Action-oriented Issue Title]
LABELS: / ESTIMATE: / PRIORITY: (optional header lines)
<body — the issue template's headings>
END_ISSUE
```

The body is the issue template's: copy the headings of [`.github/ISSUE_TEMPLATE/issue.md`](.github/ISSUE_TEMPLATE/issue.md) (everything below its front matter) and fill them in. The template is the one place the headings are written. Sync refuses the whole run, dry run included, when a block's body lacks one of them, and names the block and the heading.

Header fields — all optional, must appear before the body, in any order:

- `LABELS:` — comma-separated subset of the allowed label set. Agents must not create new labels. Allowed values:
  - *(no label)* — the **default, and almost always right**: labels are set by the orchestrator, not when writing issues
  - `human:approval` — only to force a merge hold on a change that does not touch governance files (those are held automatically)
  - `human:decision` — set by refine, never by hand: the issue waits on questions listed in it
  - `agent:refining` `agent:backlog` `agent:implementing` `agent:reviewing` `agent:shipped` `agent:failed` `agent:paused` — orchestrator state machine; set by the orchestrator, never by humans or agents writing issues
- `ESTIMATE:` — Fibonacci story point integer (see scale below). Synced to the **Estimate** field on the GitHub Project board. **Do not use the project board's Size field** (XS/S/M/L/XL) — it is not populated by any script and conflicts with Estimate as the single sizing signal.
- `PRIORITY:` — one of `P1 | P2 | P3 | P4` (`P1` is the highest) (see definitions below). Synced to the **Priority** field on the GitHub Project board.

After `pwsh -NoProfile -File .github/orchestrator/sync.ps1`, each processed block is removed from this file and lives as a GitHub Issue on the project board.

---

## Estimate

Estimates use the Fibonacci series: **1 · 2 · 3 · 5 · 8 · 13 · 21**. Points measure complexity, risk, and effort relative to the 1-point anchor — not calendar hours.

**Anchor — what is a 1?**

A 1-point issue is a single-file additive edit where correctness is verifiable by one command without running the test suite.

- *Update `Status: Proposed → Accepted` in one ADR file. Verified by `grep 'Status: Accepted' docs/adr/ADR-001-your-decision.md`.*
- *Add a single `.gitignore` pattern as a standalone issue. Verified by `git check-ignore -v <pattern>`.*

A true 1 is rare as a standalone issue — in practice issues bundle and land at 2 minimum because AC always includes `uv run pytest`.

**Scale:**

| Points | Definition | Typical examples |
|--------|-----------|-----------------|
| 1 | Single-file additive edit; correctness verified by one command, no test run | Update one ADR status; add a single `.gitignore` pattern |
| 2 | Mechanical multi-file change; verifiable by CLI commands; no design decisions | Add a CI workflow file; add devcontainer config; update dependency pins |
| 3 | New document or single function with a clear spec; no architectural decision required | Add a `SECURITY.md`; write a multi-stage `Dockerfile`; add a coverage gate to CI |
| 5 | New cross-cutting behaviour touching multiple modules; tests required; path is clear | Add a new config field propagated through config, tests, and docs; port a script to a new runtime |
| 8 | Significant feature spanning multiple subsystems or requiring an explicit design decision | A new orchestrator stage spanning several modules; template restructure affecting generation output |
| 13 | Major system creation or replacement; end-to-end behaviour must be verified | Replace a polling-based scheduler with an event-driven one; introduce a new orchestration layer |
| 21 | Spans every bounded context; compounding unknowns. **Decompose before implementation.** | A PRD tackled as a single issue rather than decomposed child issues |

**Rules of thumb:**
- If unsure between two values, pick the higher.
- Estimates include the full cost: implementation, tests, review, and any documentation AC requires.
- If a dependency is unresolved, do not estimate — flag for refinement first.
- `ESTIMATE: 13` or above is an epic: the plan stage decomposes it into child issues rather than implementing it directly.

---

## Priority

Priority expresses urgency and impact. Independent of size — a 1-point issue can be P2 if it blocks correct behaviour.

| Label | Name | Definition |
|-------|------|------------|
| P4 | Nice to have | Non-breaking improvement: clean-up, refactor, DX, or non-functional enhancement. No user-facing impact if deferred. |
| P3 | Normal — new work | New functionality. Application works without it, but planned and expected. |
| P2 | Priority — broken | Application not working correctly. Pick up in current or next sprint. Requires documented broken behaviour and reproduction path. |
| P1 | Application down | Completely unavailable or critically degraded. Immediate implementation. Extremely rare. |

Default new issues to **P3** (new work) or **P4** (improvement). Escalation to P2 or above requires the issue description to document the broken behaviour and a reproduction path or observable symptom.

---

<!-- ISSUES -->

```
ISSUE: Keep decisions pure in the engine adapter
ESTIMATE: 8
PRIORITY: P3
**Goal**: Anyone reading the engine adapter can find where each decision is made.
**Description**: Child of #529. `.agents/skills/implement/REFERENCE.md` § Coding Principles 4 says decisions are pure and I/O sits at the edges; this brings `.github/orchestrator/engines/Claude.ps1` in line. Its tool-output parsers become pure functions kept in the adapter, so the **A result is read from a field** rule (the pattern written once in that tool's adapter) still holds. It touches governance paths, so the PR is held at `human:approval` for the owner's merge; that is expected.
**Requirements**:
1. Every function in `.github/orchestrator/engines/Claude.ps1` is either a pure decision or a thin edge, as Coding Principle 4 defines them.
2. Extracted decision functions stay private, beside the edge that calls them; the exports in `Orchestrator.psd1` and every exported signature do not change.
3. Every observable effect (gh calls, comments, labels, files, engine calls, exit codes, HTTP responses) stays byte-for-byte the same.
4. No journey or decision table changes what it asserts, and no test file is added.
5. The ruff complexity and argument limits and PowerShell 7+ still hold.
**Acceptance Criteria**:
- [ ] No function in `.github/orchestrator/engines/Claude.ps1` both decides and does I/O.
- [ ] Every journey and decision table passes unchanged, and `pwsh -NoProfile -File .github/orchestrator/test.ps1` passes.
- [ ] `check-orchestrator-api` passes and the export list is unchanged.
END_ISSUE
```

```
ISSUE: Keep decisions pure in the GitHub library
ESTIMATE: 13
PRIORITY: P3
**Goal**: Anyone reading the GitHub library can find where each decision is made.
**Description**: Child of #529. `.agents/skills/implement/REFERENCE.md` § Coding Principles 4 says decisions are pure and I/O sits at the edges; this brings `.github/orchestrator/lib/GitHub.ps1` in line. At about 1,700 lines it is the largest group; plan may split it further by section. It touches governance paths, so the PR is held at `human:approval` for the owner's merge; that is expected.
**Requirements**:
1. Every function in `.github/orchestrator/lib/GitHub.ps1` is either a pure decision or a thin edge, as Coding Principle 4 defines them.
2. Extracted decision functions stay private, beside the edge that calls them; the exports in `Orchestrator.psd1` and every exported signature do not change.
3. Every observable effect (gh calls, comments, labels, files, engine calls, exit codes, HTTP responses) stays byte-for-byte the same.
4. No journey or decision table changes what it asserts, and no test file is added.
5. The ruff complexity and argument limits and PowerShell 7+ still hold.
**Acceptance Criteria**:
- [ ] No function in `.github/orchestrator/lib/GitHub.ps1` both decides and does I/O.
- [ ] Every journey and decision table passes unchanged, and `pwsh -NoProfile -File .github/orchestrator/test.ps1` passes.
- [ ] `check-orchestrator-api` passes and the export list is unchanged.
END_ISSUE
```

```
ISSUE: Keep decisions pure in the reconcile library
ESTIMATE: 8
PRIORITY: P3
**Goal**: Anyone reading the reconcile library can find where each decision is made.
**Description**: Child of #529. `.agents/skills/implement/REFERENCE.md` § Coding Principles 4 says decisions are pure and I/O sits at the edges; this brings `.github/orchestrator/lib/Reconcile.ps1` in line. Decisions that read the clock (stuck-issue age) take "now" as a parameter. It touches governance paths, so the PR is held at `human:approval` for the owner's merge; that is expected.
**Requirements**:
1. Every function in `.github/orchestrator/lib/Reconcile.ps1` is either a pure decision or a thin edge, as Coding Principle 4 defines them.
2. Extracted decision functions stay private, beside the edge that calls them; the exports in `Orchestrator.psd1` and every exported signature do not change.
3. Every observable effect (gh calls, comments, labels, files, engine calls, exit codes, HTTP responses) stays byte-for-byte the same.
4. No journey or decision table changes what it asserts, and no test file is added.
5. The ruff complexity and argument limits and PowerShell 7+ still hold.
**Acceptance Criteria**:
- [ ] No function in `.github/orchestrator/lib/Reconcile.ps1` both decides and does I/O.
- [ ] Every journey and decision table passes unchanged, and `pwsh -NoProfile -File .github/orchestrator/test.ps1` passes.
- [ ] `check-orchestrator-api` passes and the export list is unchanged.
END_ISSUE
```

```
ISSUE: Keep decisions pure in the config library
ESTIMATE: 5
PRIORITY: P3
**Goal**: Anyone reading the config library can find where each decision is made.
**Description**: Child of #529. `.agents/skills/implement/REFERENCE.md` § Coding Principles 4 says decisions are pure and I/O sits at the edges; this brings `.github/orchestrator/lib/Config.ps1` in line. Environment and setting reads move to edges; decisions may still read the immutable config tables (`$StateLabels`, the tiers, the path lists). It touches governance paths, so the PR is held at `human:approval` for the owner's merge; that is expected.
**Requirements**:
1. Every function in `.github/orchestrator/lib/Config.ps1` is either a pure decision or a thin edge, as Coding Principle 4 defines them.
2. Extracted decision functions stay private, beside the edge that calls them; the exports in `Orchestrator.psd1` and every exported signature do not change.
3. Every observable effect (gh calls, comments, labels, files, engine calls, exit codes, HTTP responses) stays byte-for-byte the same.
4. No journey or decision table changes what it asserts, and no test file is added.
5. The ruff complexity and argument limits and PowerShell 7+ still hold.
**Acceptance Criteria**:
- [ ] No function in `.github/orchestrator/lib/Config.ps1` both decides and does I/O.
- [ ] Every journey and decision table passes unchanged, and `pwsh -NoProfile -File .github/orchestrator/test.ps1` passes.
- [ ] `check-orchestrator-api` passes and the export list is unchanged.
END_ISSUE
```

```
ISSUE: Keep decisions pure in the util library and the module loader
ESTIMATE: 5
PRIORITY: P3
**Goal**: Anyone reading the util library and the module loader can find where each decision is made.
**Description**: Child of #529. `.agents/skills/implement/REFERENCE.md` § Coding Principles 4 says decisions are pure and I/O sits at the edges; this brings `.github/orchestrator/lib/Util.ps1` and `.github/orchestrator/Orchestrator.psm1` in line. It touches governance paths, so the PR is held at `human:approval` for the owner's merge; that is expected.
**Requirements**:
1. Every function in `.github/orchestrator/lib/Util.ps1` and `.github/orchestrator/Orchestrator.psm1` is either a pure decision or a thin edge, as Coding Principle 4 defines them.
2. Extracted decision functions stay private, beside the edge that calls them; the exports in `Orchestrator.psd1` and every exported signature do not change.
3. Every observable effect (gh calls, comments, labels, files, engine calls, exit codes, HTTP responses) stays byte-for-byte the same.
4. No journey or decision table changes what it asserts, and no test file is added.
5. The ruff complexity and argument limits and PowerShell 7+ still hold.
**Acceptance Criteria**:
- [ ] No function in `.github/orchestrator/lib/Util.ps1` and `.github/orchestrator/Orchestrator.psm1` both decides and does I/O.
- [ ] Every journey and decision table passes unchanged, and `pwsh -NoProfile -File .github/orchestrator/test.ps1` passes.
- [ ] `check-orchestrator-api` passes and the export list is unchanged.
END_ISSUE
```

```
ISSUE: Keep decisions pure in the refine stage
ESTIMATE: 5
PRIORITY: P3
**Goal**: Anyone reading the refine stage can find where each decision is made.
**Description**: Child of #529. `.agents/skills/implement/REFERENCE.md` § Coding Principles 4 says decisions are pure and I/O sits at the edges; this brings `.github/orchestrator/stages/Refine.ps1` in line. It touches governance paths, so the PR is held at `human:approval` for the owner's merge; that is expected.
**Requirements**:
1. Every function in `.github/orchestrator/stages/Refine.ps1` is either a pure decision or a thin edge, as Coding Principle 4 defines them.
2. Extracted decision functions stay private, beside the edge that calls them; the exports in `Orchestrator.psd1` and every exported signature do not change.
3. Every observable effect (gh calls, comments, labels, files, engine calls, exit codes, HTTP responses) stays byte-for-byte the same.
4. No journey or decision table changes what it asserts, and no test file is added.
5. The ruff complexity and argument limits and PowerShell 7+ still hold.
**Acceptance Criteria**:
- [ ] No function in `.github/orchestrator/stages/Refine.ps1` both decides and does I/O.
- [ ] Every journey and decision table passes unchanged, and `pwsh -NoProfile -File .github/orchestrator/test.ps1` passes.
- [ ] `check-orchestrator-api` passes and the export list is unchanged.
END_ISSUE
```

```
ISSUE: Keep decisions pure in the architect stage
ESTIMATE: 3
PRIORITY: P3
**Goal**: Anyone reading the architect stage can find where each decision is made.
**Description**: Child of #529. `.agents/skills/implement/REFERENCE.md` § Coding Principles 4 says decisions are pure and I/O sits at the edges; this brings `.github/orchestrator/stages/Architect.ps1` in line. It touches governance paths, so the PR is held at `human:approval` for the owner's merge; that is expected.
**Requirements**:
1. Every function in `.github/orchestrator/stages/Architect.ps1` is either a pure decision or a thin edge, as Coding Principle 4 defines them.
2. Extracted decision functions stay private, beside the edge that calls them; the exports in `Orchestrator.psd1` and every exported signature do not change.
3. Every observable effect (gh calls, comments, labels, files, engine calls, exit codes, HTTP responses) stays byte-for-byte the same.
4. No journey or decision table changes what it asserts, and no test file is added.
5. The ruff complexity and argument limits and PowerShell 7+ still hold.
**Acceptance Criteria**:
- [ ] No function in `.github/orchestrator/stages/Architect.ps1` both decides and does I/O.
- [ ] Every journey and decision table passes unchanged, and `pwsh -NoProfile -File .github/orchestrator/test.ps1` passes.
- [ ] `check-orchestrator-api` passes and the export list is unchanged.
END_ISSUE
```

```
ISSUE: Keep decisions pure in the plan stage
ESTIMATE: 5
PRIORITY: P3
**Goal**: Anyone reading the plan stage can find where each decision is made.
**Description**: Child of #529. `.agents/skills/implement/REFERENCE.md` § Coding Principles 4 says decisions are pure and I/O sits at the edges; this brings `.github/orchestrator/stages/Plan.ps1` in line. It touches governance paths, so the PR is held at `human:approval` for the owner's merge; that is expected.
**Requirements**:
1. Every function in `.github/orchestrator/stages/Plan.ps1` is either a pure decision or a thin edge, as Coding Principle 4 defines them.
2. Extracted decision functions stay private, beside the edge that calls them; the exports in `Orchestrator.psd1` and every exported signature do not change.
3. Every observable effect (gh calls, comments, labels, files, engine calls, exit codes, HTTP responses) stays byte-for-byte the same.
4. No journey or decision table changes what it asserts, and no test file is added.
5. The ruff complexity and argument limits and PowerShell 7+ still hold.
**Acceptance Criteria**:
- [ ] No function in `.github/orchestrator/stages/Plan.ps1` both decides and does I/O.
- [ ] Every journey and decision table passes unchanged, and `pwsh -NoProfile -File .github/orchestrator/test.ps1` passes.
- [ ] `check-orchestrator-api` passes and the export list is unchanged.
END_ISSUE
```

```
ISSUE: Keep decisions pure in the implement stage
ESTIMATE: 8
PRIORITY: P3
**Goal**: Anyone reading the implement stage can find where each decision is made.
**Description**: Child of #529. `.agents/skills/implement/REFERENCE.md` § Coding Principles 4 says decisions are pure and I/O sits at the edges; this brings `.github/orchestrator/stages/Implement.ps1` in line. It touches governance paths, so the PR is held at `human:approval` for the owner's merge; that is expected.
**Requirements**:
1. Every function in `.github/orchestrator/stages/Implement.ps1` is either a pure decision or a thin edge, as Coding Principle 4 defines them.
2. Extracted decision functions stay private, beside the edge that calls them; the exports in `Orchestrator.psd1` and every exported signature do not change.
3. Every observable effect (gh calls, comments, labels, files, engine calls, exit codes, HTTP responses) stays byte-for-byte the same.
4. No journey or decision table changes what it asserts, and no test file is added.
5. The ruff complexity and argument limits and PowerShell 7+ still hold.
**Acceptance Criteria**:
- [ ] No function in `.github/orchestrator/stages/Implement.ps1` both decides and does I/O.
- [ ] Every journey and decision table passes unchanged, and `pwsh -NoProfile -File .github/orchestrator/test.ps1` passes.
- [ ] `check-orchestrator-api` passes and the export list is unchanged.
END_ISSUE
```

```
ISSUE: Keep decisions pure in the review stage
ESTIMATE: 3
PRIORITY: P3
**Goal**: Anyone reading the review stage can find where each decision is made.
**Description**: Child of #529. `.agents/skills/implement/REFERENCE.md` § Coding Principles 4 says decisions are pure and I/O sits at the edges; this brings `.github/orchestrator/stages/Review.ps1` in line. It touches governance paths, so the PR is held at `human:approval` for the owner's merge; that is expected.
**Requirements**:
1. Every function in `.github/orchestrator/stages/Review.ps1` is either a pure decision or a thin edge, as Coding Principle 4 defines them.
2. Extracted decision functions stay private, beside the edge that calls them; the exports in `Orchestrator.psd1` and every exported signature do not change.
3. Every observable effect (gh calls, comments, labels, files, engine calls, exit codes, HTTP responses) stays byte-for-byte the same.
4. No journey or decision table changes what it asserts, and no test file is added.
5. The ruff complexity and argument limits and PowerShell 7+ still hold.
**Acceptance Criteria**:
- [ ] No function in `.github/orchestrator/stages/Review.ps1` both decides and does I/O.
- [ ] Every journey and decision table passes unchanged, and `pwsh -NoProfile -File .github/orchestrator/test.ps1` passes.
- [ ] `check-orchestrator-api` passes and the export list is unchanged.
END_ISSUE
```

```
ISSUE: Keep decisions pure in the ship stage
ESTIMATE: 8
PRIORITY: P3
**Goal**: Anyone reading the ship stage can find where each decision is made.
**Description**: Child of #529. `.agents/skills/implement/REFERENCE.md` § Coding Principles 4 says decisions are pure and I/O sits at the edges; this brings `.github/orchestrator/stages/Ship.ps1` in line. It touches governance paths, so the PR is held at `human:approval` for the owner's merge; that is expected.
**Requirements**:
1. Every function in `.github/orchestrator/stages/Ship.ps1` is either a pure decision or a thin edge, as Coding Principle 4 defines them.
2. Extracted decision functions stay private, beside the edge that calls them; the exports in `Orchestrator.psd1` and every exported signature do not change.
3. Every observable effect (gh calls, comments, labels, files, engine calls, exit codes, HTTP responses) stays byte-for-byte the same.
4. No journey or decision table changes what it asserts, and no test file is added.
5. The ruff complexity and argument limits and PowerShell 7+ still hold.
**Acceptance Criteria**:
- [ ] No function in `.github/orchestrator/stages/Ship.ps1` both decides and does I/O.
- [ ] Every journey and decision table passes unchanged, and `pwsh -NoProfile -File .github/orchestrator/test.ps1` passes.
- [ ] `check-orchestrator-api` passes and the export list is unchanged.
END_ISSUE
```

```
ISSUE: Keep decisions pure in the hand-run Commands and the settings loader
ESTIMATE: 8
PRIORITY: P3
**Goal**: Anyone reading the hand-run Commands and the settings loader can find where each decision is made.
**Description**: Child of #529. `.agents/skills/implement/REFERENCE.md` § Coding Principles 4 says decisions are pure and I/O sits at the edges; this brings `orchestrator.ps1`, `setup.ps1`, `start.ps1`, `sync.ps1`, `protect.ps1`, `update.ps1`, `test.ps1` and `Settings.ps1` in `.github/orchestrator/` in line. Each Command keeps its `param()` and the Library/Runnable contract. It touches governance paths, so the PR is held at `human:approval` for the owner's merge; that is expected.
**Requirements**:
1. Every function in `orchestrator.ps1`, `setup.ps1`, `start.ps1`, `sync.ps1`, `protect.ps1`, `update.ps1`, `test.ps1` and `Settings.ps1` in `.github/orchestrator/` is either a pure decision or a thin edge, as Coding Principle 4 defines them.
2. Extracted decision functions stay private, beside the edge that calls them; the exports in `Orchestrator.psd1` and every exported signature do not change.
3. Every observable effect (gh calls, comments, labels, files, engine calls, exit codes, HTTP responses) stays byte-for-byte the same.
4. No journey or decision table changes what it asserts, and no test file is added.
5. The ruff complexity and argument limits and PowerShell 7+ still hold.
**Acceptance Criteria**:
- [ ] No function in `orchestrator.ps1`, `setup.ps1`, `start.ps1`, `sync.ps1`, `protect.ps1`, `update.ps1`, `test.ps1` and `Settings.ps1` in `.github/orchestrator/` both decides and does I/O.
- [ ] Every journey and decision table passes unchanged, and `pwsh -NoProfile -File .github/orchestrator/test.ps1` passes.
- [ ] `check-orchestrator-api` passes and the export list is unchanged.
END_ISSUE
```

```
ISSUE: Keep decisions pure in the rest of the application package
ESTIMATE: 3
PRIORITY: P3
**Goal**: Anyone reading the rest of the application package can find where each decision is made.
**Description**: Child of #529. `.agents/skills/implement/REFERENCE.md` § Coding Principles 4 says decisions are pure and I/O sits at the edges; this brings `src/main.py` (`_own_distribution`, `_editable_from`, `_identity`), `src/config.py` and `src/utils/` in line. The request handler was split in #529; this covers the rest. Python I/O stays behind an interface declared in `src/`, and the application's responses (`/`, `/healthz`, 404) and `Settings` contract stay unchanged. It touches governance paths, so the PR is held at `human:approval` for the owner's merge; that is expected.
**Requirements**:
1. Every function in `src/main.py` (`_own_distribution`, `_editable_from`, `_identity`), `src/config.py` and `src/utils/` is either a pure decision or a thin edge, as Coding Principle 4 defines them.
2. Extracted decision functions stay private, beside the edge that calls them; the exports in `Orchestrator.psd1` and every exported signature do not change.
3. Every observable effect (gh calls, comments, labels, files, engine calls, exit codes, HTTP responses) stays byte-for-byte the same.
4. No journey or decision table changes what it asserts, and no test file is added.
5. The ruff complexity and argument limits and PowerShell 7+ still hold.
**Acceptance Criteria**:
- [ ] No function in `src/main.py` (`_own_distribution`, `_editable_from`, `_identity`), `src/config.py` and `src/utils/` both decides and does I/O.
- [ ] Every journey and decision table passes unchanged, and `pwsh -NoProfile -File .github/orchestrator/test.ps1` passes.
- [ ] `check-orchestrator-api` passes and the export list is unchanged.
END_ISSUE
```
