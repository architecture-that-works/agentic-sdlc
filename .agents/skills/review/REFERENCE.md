# Review — Reference

Deep-dive reference for the `review` skill. See [SKILL.md](SKILL.md) for the method and the
output shape. See [EXAMPLES.md](EXAMPLES.md) for worked review sessions.

---

## Finding categories

Severity follows what happens if the finding ships, not how big the fix is. It is the reviewer's
rule for the verdict line and for what `architect`'s repo audit turns into an issue; it is never
printed on a finding.

### BLOCK — merge prohibited

Any of:

- **Bug:** wrong result, crash, missed edge case (empty, zero, last item, rounding, time zones),
  a caller broken by a changed signature or return value, a fix applied in one caller while the
  shared function stays broken
- **Risk:** injection, weak randomness, a hardcoded secret or credential (any literal string),
  missing checks on input from users or other trust boundaries, data loss through a defect
  (errors swallowed, writes in the wrong order, no transaction). A deliberate change that is hard
  to undo is a `needs_owner` entry, not a finding (SKILL § Step 4)
- **Scale:** breaks at the expected load — a check-then-write race, state that must be shared
  but is per-process, lists or caches that only grow, a query per item on a big input
- An acceptance criterion in the linked issue not met, not proven, or listed under `Left undone:`
- A removed test or an added silenced check with no good reason
- Governance (automatic elevation, see below): violates a `TEMPLATE.md` or `CONTEXT.md` Architectural
  Constraint; introduces a circular dependency (`architect` report); mocks an internal
  collaborator; adds a `src/<domain>/` without a Module Map row; adds an unpinned or unvetted
  dependency; missing `Closes #N`; a bounded context owns logic `CONTEXT.md` or `TEMPLATE.md` says it does not;
  a test not traceable to an acceptance criterion or a `fixed` item
- **Placement:** logic the diff places in a file other than the owning file its Architecture
  Impact § Placement line names, or a file that takes on a second purpose — unless a
  `Placement deviation:` item in the PR's Issues discovered gives a reason review accepts. No self-waiver by
  implement: only review clears it
- **Discovered items:** an item the PR lists as `fixed` whose fix is not in the diff, or a real
  fault it lists as `note`. The repair is to fix it, or to make it a `follow_up`

### WARN — fix, or waive with a one-line reason

- **Missing test:** in a pull request, only what SKILL § Step 2 calls a missing test. In
  `architect`'s repo audit, which has no criteria: risky logic (a branch, a parser, money,
  security, a data write) with no test that fails when it breaks. Ask for one good test, not
  coverage
- **Speed:** a real slowdown on the expected load
- **Lean:** code that breaks `implement`'s rules — it should not exist or should be smaller —
  - *delete:* dead code, unused options, flags and config, speculative features — never the fix
    of a `fixed` item
  - *reuse:* the repo already has this helper (name the path)
  - *stdlib / native:* the standard library or platform already does it; a new dependency for
    a few lines
  - *yagni:* an interface with one implementation (beyond the I/O port the Architectural
    Constraints require), a factory with one product, a wrapper that only passes calls through
  - *merge:* near-copies that must change together
  - *split:* one function doing several unrelated jobs, so it is hard to read or test — split
    by job, never by line count, never into helpers that exist only to make a function shorter
  - *duplicate test:* a new test that repeats a class of input an existing test already covers,
    or a new test file where a row in an existing table would do
    (`.agents/skills/implement/REFERENCE.md` § Test Strategy). The Case names the existing test
    or table and the duplicated class; the Fix deletes the test or moves its case into a row.
    New tests of different classes added to an existing file are not a finding
- The public interface grew during REFACTOR (adds a method; tests still pass) — elevate to
  BLOCK when the method traces to no acceptance criterion and no `fixed` item
- Moved or merged code lost its error handling or validation
- A comment explains WHAT the code does instead of WHY

### INFO — no gate

A small fault with a concrete case. It never changes the verdict; it goes on `fix_now` or
`follow_ups` (SKILL § Step 4):

- A small slowdown (work repeated in a hot loop)
- A name, comment or document that says something untrue
- A `### Docs read` practice the code does not follow, with what goes wrong because of it

### What is not a finding

- Style and formatting — the `ruff` gate owns them
- "Consider…", "might…", "could be cleaner" — no concrete case, no finding
- Taste: a shorter form, a better name when the current one is not wrong, `parametrize` without
  `ids`, a fixture used by one module, missing documentation where tests cover the behaviour
- One more test where each criterion and `fixed` item has one (SKILL § Step 2, missing test):
  "someone may break this later" is not a wrong result
- Something the implementation declared under `Left undone:` that no acceptance criterion
  requires
- Code simpler than the reviewer would have written, when it meets the acceptance criteria and
  `implement`'s rules — the team holds one standard, and review does not undo a choice made by it

### Automatic elevation to BLOCK

If a finding maps to a constraint in `TEMPLATE.md` or `CONTEXT.md`, or an ADR, elevate to BLOCK regardless of
initial severity. Constraints established in `refine` are not negotiable.

---

## Verdict rule

| Findings | `verdict` | `report` opens with |
|---|---|---|
| Any BLOCK, a `fixed` item without its fix and a real fault listed as `note` included | `rejected` | `Fix <numbers>.` |
| A WARN that is not waived | `rejected` | `Fix <numbers>.` |
| Only waived WARN and INFO | `approved` | `What this change does:`; each finding is on `fix_now` or `follow_ups` |
| Only real faults the issue did not ask about (SKILL § Step 4) | `approved` | `What this change does:`; each is on `fix_now` or `follow_ups` |
| None | `approved` | `What this change does:`, then `Looks good.` |

The seven fields are defined once, in [answer.schema.json](answer.schema.json); the review
stage and the review eval both pass it to the engine, which checks the answer.

What an `approved` verdict leads to is decided from the lists (`stages/Review.ps1`):

| `criteria`, `accounted` | `fix_now` | `needs_owner` | Ending |
|---|---|---|---|
| A criterion `not_proven`, left out, or proven only by a test that also passes on the old code; or a listed item left out | any | any | back to `implement`, a failed attempt |
| All proven and accounted for | an entry, the extra round not spent | any | back to `implement` for the one extra round of the pull request; no failed attempt, no approval recorded |
| All proven and accounted for | empty, or the extra round spent | an entry | held at `human:approval`, the entry named |
| All proven and accounted for | empty, or the extra round spent | empty | merged, unless `ship` holds it for another reason |

After the merge, the orchestrator opens the last approval's `follow_ups` with `implement`'s; a
title on both lists opens one issue. A `fix_now` entry given after the extra round is spent is
opened as a follow-up too. A rejection or an approval that is not proven acts on neither list: the
next review gives its lists again.

A waiver is one line inside the finding — `Waived: the fix is a new module for a two-line
gain` — never a silent drop.

---

## Fix loop

The loop is the orchestrator's implement ↔ review bounce; there is no separate fixer agent.

1. `rejected` posts the report to the issue as a signal comment and sets `agent:implementing`;
   so does an approval that is not proven, with a comment that names each gap.
   A run that ends without a valid answer is a failed attempt, not a rejection.
   A proven approval with a `fix_now` entry goes back once too, with a `🤖 One extra round`
   comment that names each entry; that round is not a failed attempt.
2. `implement` reads the signal history, fixes the root cause once (`implement` § Before you
   write), runs the suite, pushes.
3. Review runs again against the **current** diff. Resolved findings are not repeated; new
   ones are numbered on.
4. Each rejection is one attempt in the issue's `attempts[]`. After `MaxRetries` (3, in
   `.github/orchestrator/lib/Config.ps1`) the issue lands on `agent:failed`.

**HITL variant.** Fix on the feature branch — or an isolated worktree when the main checkout
must stay clean — then re-run the review against the current diff:

```bash
uv run pytest -x
gh pr diff <number>     # re-read, then re-apply Steps 1–4 of SKILL.md
```

---

## Escalation

When the budget is spent (orchestrator: `agent:failed`, set by the orchestrator; HITL: three
unresolved rounds):

1. Post the escalation comment on the PR:

   ```bash
   gh pr comment <number> --body "$(cat << 'EOF'
   ## Review Escalation

   **Finding:** <number and title>
   **Root cause hypothesis:** <what blocks the fix — usually a boundary decision>
   **Rounds attempted:** 3
   **Status:** UNRESOLVED — merge blocked

   **Action required:** a human decides; answer in the issue.
   EOF
   )"
   ```

2. Stop fixing that finding. Set no label — labels are the orchestrator's output.
3. Continue with independent findings that do not depend on the escalated one.
4. Do not merge.

---

## Senior Architect Standard — Enforcement Checklist

Apply this checklist against every PR diff before generating findings:

| Standard | Check | Severity if violated |
|----------|-------|----------------------|
| Bounded context integrity | New logic belongs to the correct `Owns` context in `CONTEXT.md` (`TEMPLATE.md` for a template-owned path) | BLOCK |
| Module Map completeness | Every new `src/<domain>/` has a Module Map row | BLOCK |
| Placement | New logic sits in the file Architecture Impact § Placement names, and no file takes on a second purpose — or a `Placement deviation:` item in the PR gives a reason review accepts | BLOCK |
| Circular dependency absence | No import cycle introduced (cross-check `architect` report) | BLOCK |
| Mocking rule | Tests mock only at system boundaries | BLOCK |
| Decision / I/O split | Every added or changed function is a pure decision, a thin edge or a composing edge (`.agents/skills/implement/REFERENCE.md` § Coding Principles 4) | BLOCK |
| Secret hygiene | No hardcoded credentials, API keys, tokens | BLOCK |
| Test traceability | Every test traces to a PRD criterion, an acceptance criterion or a `fixed` item in the PR | BLOCK |
| Deep module | Public interface is minimal; no leaking implementation details | WARN |
| Duplicate logic | No logic duplicated across two or more modules | WARN |
| Duplicate test | No new test repeats a class an existing test covers; no new test file where a row in an existing table would do (`.agents/skills/implement/REFERENCE.md` § Test Strategy) | WARN |
| Naming clarity | No identifier says something untrue about what it names | INFO |

---

## Drift-Risk Heuristics

Findings in these categories are highest-drift-risk — prioritise them during review:

1. **Interface width growth during REFACTOR** — The most common drift. A REFACTOR phase that
   adds a public method is scope creep masquerading as cleanup. Flag as WARN; elevate to
   BLOCK if the method is not traced to any acceptance criterion or `fixed` item.

2. **Internal mocking** — Agents default to mocking internal collaborators when tests are
   hard to write. Every internal mock is a test that cannot catch regressions. Flag as BLOCK.

3. **Bounded context bleed** — Logic added to the wrong context because the correct context
   "didn't exist yet" or "was too far away." Flag as BLOCK.

4. **Silent WARN drops** — WARN findings that are not fixed and not waived accumulate as
   silent debt. Every WARN has a fix or a one-line waiver inside the finding.

5. **Stale diff review** — Always review the current diff, not the diff at review start. A
   fix in round 2 may have already resolved a finding from round 1.

6. **Reviewer-added scope** — A review that asks for an abstraction, option or config the
   issue did not need grows the change it was meant to shrink. Every proposed fix is smaller
   than the problem, or deletes code.
