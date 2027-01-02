---
name: review
description: Use when validating a pull request, running the fix loop on review findings, or enforcing architectural standards before a PR is approved for merge
---

# Review

## Overview

Prevents defects, architectural drift and bloat from reaching `main`. Review a change like the senior developer who will be paged when it breaks: read the connected code, not only the diff; report only findings with a concrete case; propose the smallest fix. Order of importance: correct, safe, holds under load, tested, fast, lean. Lean still matters — every extra line must be read, tested and fixed later. Implement and review share one standard — `.agents/skills/implement/REFERENCE.md` § Coding Principles. Review catches what breaks them or the correctness bar; it never undoes a choice made by them.

**Primary artifact:** A verdict a busy human understands in one read, with numbered findings that each carry their own fix — all resolved or escalated before `ship` — and the lists that prove it: a change merges without a person only on proof.

See [REFERENCE.md](REFERENCE.md) for the finding categories and their severities, the verdict
rule, the fix loop and escalation. See [EXAMPLES.md](EXAMPLES.md) for worked reviews (a BLOCK
fixed in one round, a clean approval, an approval with one finding on each list, escalation after three rejections).

## Scope

**Owns:** PR review execution, the finding method (understand → look for → check → report), the fix loop and its rejection budget, Senior Architect standard enforcement against the principles in `TEMPLATE.md` and `CONTEXT.md`, escalation to a human when the budget is spent.

**Does not own:** Code implementation and fixing findings (→ `implement`), static topology analysis and the repo-wide audit (→ `architect`), merge and security governance (→ `ship`), lint and format (the `ruff` gate in CI).

**Interfaces with:** `implement` — review validates that GREEN and REFACTOR produced code compliant with `implement`'s own rules, the team's one standard; a rejection hands the numbered findings back to `implement`. `architect` — the blast-radius report is surfaced in the review; the repo audit reuses the finding categories defined here. `ship` — a clean review is the gate for `ship`.

## When to Use

- A PR is open and ready for review
- An `implement` cycle has completed and findings need independent validation
- An `architect` blast-radius report flagged at-risk modules that need code-level inspection

**Do NOT use for:** Writing implementation code (→ `implement`), running topology analysis or auditing the whole repo (→ `architect`), merging or closing issues (→ `ship`), style — lint and format are CI's job.

## Required Inputs

- Open PR number
- The linked issue — acceptance criteria, owner comments, signal history (test output, the implementation's `Left undone:` / `Issues discovered:` lines, prior rejections)
- `TEMPLATE.md` § Architectural Constraints (inherited) and `CONTEXT.md` (the project's own) — the constraints for Senior Architect enforcement
- Blast-radius report from `architect` (if available)
- The issue's Architecture Impact § Placement and § Purpose risks (from `architect`) and the PR description's `Placement deviation:` items under Issues discovered (from `implement`'s answer) — the placement check in Step 2
- The evidence the orchestrator gathered: the numbered acceptance criteria (`C1`…), the removed tests and added silenced checks (`W1`…), the new or edited tests that also pass on the old code, and what the owner decided. By hand, read them from the diff and the issue yourself
- The `### Docs read` list in the issue's Implementation Plan — the docs practices the change follows

## Primary Outputs

- Review answer: seven fields, defined by [answer.schema.json](answer.schema.json) — `verdict` (`approved` or `rejected`), `report` (markdown: numbered three-part findings, most important first) and the lists `criteria`, `accounted`, `needs_owner`, `fix_now` and `follow_ups` (Step 4)
- In the orchestrator: `approved` proceeds to `ship` when every criterion is proven and every listed item accounted for, and otherwise returns the issue to `implement`; a proven approval with a `fix_now` entry goes back to `implement` once per pull request, which is no failed attempt; the orchestrator opens each `follow_ups` entry as an issue after the merge; `ship` holds an approval with a `needs_owner` entry for the owner; `rejected` returns the issue to `implement` with the findings; a run that gives no valid answer is a failed attempt, never a rejection
- Escalation when the rejection budget is spent (the issue lands on `agent:failed`)

## Core Pattern

### Step 1 — Understand first

- Read the diff, then the code it touches: callers of every changed function, the functions it calls, the tests, the fixtures.
- Trace the real flow: where data comes in, what is stored, what goes out.
- A change can break code it does not touch. When a signature, return value or behaviour changes, grep every caller.
- Find the expected load in the repo (README, deploy config): one person running a script, or many users and processes at once. Judge scale against that, and say which load you assumed.
- Re-read the acceptance criteria in the issue. The signal history holds the test output and what the implementation says it left undone — nothing left undone may be an acceptance criterion.

### Step 2 — Look for, in this order

1. **Bug** — wrong result, crash, missed edge case (empty, zero, last item, rounding, time zones), a caller broken by the change, a fix in one caller while the shared function stays broken.
2. **Risk** — security (injection, weak randomness, secrets, missing checks on input from users), data loss through a defect (errors swallowed, writes in the wrong order, no transaction). A deliberate change that is hard to undo is not a finding: it is a `needs_owner` entry (Step 4).
3. **Scale** — fine for one user, wrong for many: check-then-write races, work repeated by every process, lists that only grow, a query per item, O(n²) on big input.
4. **Missing test** — a numbered acceptance criterion (`C1`…) or a `fixed` item that asks for behaviour, and no test that fails when that behaviour is missing. One such test is enough for each. A branch, an input or an older data format that this test does not reach is not a missing test, for stored data and security too: read that code instead. When it gives a wrong result, that is a bug or a risk; when it is right, there is no finding. This is about tests never written: a test the change removes needs a good reason in `accounted` (Step 4).
5. **Speed** — a big slowdown is a problem; a small one is a finding only with a concrete case.
6. **Lean** — code that breaks the shared coding principles (`.agents/skills/implement/REFERENCE.md` § Coding Principles): dead code, a helper the repo already has (name the path), stdlib doing the same, an abstraction with one implementation, near-copies that must change together, a function doing several unrelated jobs, a new test that duplicates a class an existing test covers or a new test file where a row would do (`.agents/skills/implement/REFERENCE.md` § Test Strategy). Simpler code chosen by those rules is not lean debt, nor is a repeating comment (Step 3).
7. **Decision mixed with I/O** — every function the PR adds or changes is a pure decision, a thin edge or a composing edge (`.agents/skills/implement/REFERENCE.md` § Coding Principles 4). The Case names the decision and the I/O call that share a function; the Fix names the pure function to extract.
8. **Placement** — logic the diff places in a file other than the owning file its Architecture Impact § Placement line names, or a file that takes on a second purpose (a Purpose risks file whose split was not followed, or any file given a second reason to change), is a **BLOCK** finding. The Case cites the placement line and the file the logic landed in; the Fix names the owning file or the split. A deviation listed as a `Placement deviation:` item in the PR's Issues discovered is judged on its reason: an accepted reason clears the finding (say so in the report), a rejected one keeps it BLOCK. Implement cannot waive it itself. When Placement reads `unknown`, or the issue has none, judge against the Module Maps instead.
9. **Discovered items** — the PR's Issues discovered gives each item an ending (`implement` § What you discover). A change or test that traces to a `fixed` item is traceable, like one that traces to an acceptance criterion: never a finding for being unasked for. Two things are **BLOCK** findings: a `fixed` item whose fix is not in the diff or does not repair the fault, and a real fault listed as `note`, whatever its size. The Fix for both: repair it in this change, or change its ending to `follow_up` with an entry in `follow_ups`.

Plus the governance checks — the constraints in `TEMPLATE.md` and `CONTEXT.md`, internal mocks, Module Map rows, secrets, test traceability, and each `### Docs read` practice — one the code does not follow is a numbered finding. The severity of each is in REFERENCE § Finding categories.

### Step 3 — Check before you report

- Every finding needs a concrete case: "this input or situation leads to this wrong result". No case, no finding.
- A repeating comment is a small fault (INFO): a comment or docstring that only repeats the code, on a line the pull request adds or changes (the rule: `.agents/skills/implement/SKILL.md` § Refactor). Its case is the comment beside the code it repeats, no wrong result needed; its fix is to delete it. One that gives a reason the code cannot show is no fault. It goes on `fix_now`, never on `follow_ups`; once the extra round is spent, leave it out of both lists and the report.
- Re-read the lines and confirm: the caller exists, the value can really be empty, the code really is unused (grep the whole tree, tests and fixtures included).
- Never overrule a choice `implement` made by the shared rules: simpler code, a declared `Left undone:` that no criterion requires. A finding that asks for more code than the rules require is not a finding.
- A finding whose Fix only adds a test names the criterion or `fixed` item that no test proves (Step 2, missing test). When each has such a test, drop the finding. "Without this branch the tests would still pass" is not a case: the branch is there.
- Propose the smallest fix that works. Prefer fixes that delete code. Never add layers, frameworks or config the problem does not need.
- No style taste, no "consider", no vague worries. Lint and format belong to the `ruff` gate.

### Step 4 — Prove, then report

The answer has seven fields ([answer.schema.json](answer.schema.json)); the engine checks it, and the orchestrator decides from `verdict` and the five lists, never from the report's words. Fill the lists whatever the verdict:

- `criteria` — every acceptance criterion under its id, with what proves it: a named test that fails when the criterion is not met, or a file and line you read that meets or enforces it (a setting, a check, a document). Write `not_proven` when you found neither; never name a proof you did not read. A test on the list of tests that also pass on the old code proves nothing new: look for another proof, and when there is none, name the test as it is or write `not_proven`. Never cite its lines, or the lines it was meant to test, as a file proof instead. Only a criterion that itself asks for behaviour to stay the same (`asks_unchanged`) is proven by such a test.
- `accounted` — each listed removed test or added silenced check whose reason you accept, in one line: the behaviour is gone because a criterion removes it, another test covers it (name it), the tool is wrong on that line. Look for the reason in the diff, the issue and the pull request. No good reason: leave it out, and make it a finding.
- `needs_owner` — each deliberate change that is hard to undo, by the kinds the schema lists. Ask: once this has run, can a revert bring back what was there? Leave out what the owner decided, by the section that says so; a design choice; and a defect, which is a finding. Data lost by mistake is BLOCK; data the change means to delete, or can no longer read, is an entry, and does not by itself reject the change.
- `fix_now` — each finding that does not block and meets the same-pull-request rule: the four conditions of the ending `fixed` in `.agents/skills/implement/SKILL.md` § What you discover. Read them there. A repeating comment (Step 3) goes here too. `why` gives the place, the concrete case and the smallest fix. The pull request goes back to `implement` once for these; when the prompt says its extra round is spent, leave the list empty and put what is still a real fault, except a repeating comment, in `follow_ups`.
- `follow_ups` — each real fault that does not block and does not meet that rule, one per issue, with `waits_on_owner`. You never open an issue: the orchestrator does, after the merge. Name again what an earlier review listed and is still true: only the last approval's list is opened. Leave out what the pull request already lists as a follow-up.

Each finding is on at most one of these two lists, and in an approved report every numbered finding is on exactly one. A waived WARN is a real fault that does not block, so it goes on one of them by the same rule.

And the two fields people read:

- `verdict` — `approved` or `rejected`, by the verdict rule below.
- `report` — the review in markdown, posted to the issue as written.

A rejected report opens by naming every finding that must be fixed — `Fix 1 and 3.` An approved report needs no opening line.
Then `What this change does:` in two or three sentences.
Then the findings, numbered, most important first (the order of Step 2), so the owner can say "fix 2 and 5". No severity tag on a finding — the rejected report's opening line says which numbers block; the rest are on `fix_now` or `follow_ups`. Every finding has three parts, each one or two short sentences:

```
2. **Orders land on the wrong day** (`billing/close_day.py:L40-52`)
   - **Defect:** The job takes "today" from the server clock, which runs in UTC.
   - **Case:** An order placed at 00:30 in Berlin is billed on the day before.
   - **Fix:** Compute the day once in the shop's time zone:
     `datetime.now(ZoneInfo("Europe/Berlin")).date()`. One line, nothing else changes.
```

End with `Lean: -<N> lines possible.` when lean findings exist, then `Not checked:` — a heading listing anything that mattered but you could not check.

Nothing found: `verdict` `approved`; the report is `What this change does:`, `Looks good.` and one line on what you checked.

**Verdict rule.** A finding's severity (REFERENCE § Finding categories) is the reviewer's rule, never printed: `rejected`, with the report naming every BLOCK and every WARN that is not waived. A WARN is waived only when the fix would be larger than the problem; the waiver is one line inside the finding. INFO never changes the verdict and needs no waiver. A matter of taste, or a finding without a concrete case, is on neither list, and the report does not name it.

**Do not reject for what the issue did not ask for.** An input the acceptance criteria rule out (an empty list when the criterion says the list is never empty) is not a concrete case: leave such a finding out. A real fault the issue did not ask about never changes the verdict: it goes on `fix_now` or `follow_ups`. A test the criteria do not require is no fault at all (Step 2, missing test): it never changes the verdict, is on neither list, and the report does not name it. Three kinds still block: a breach of an Architectural Constraint in `TEMPLATE.md` or `CONTEXT.md`; a Risk finding (security or data loss) on input that comes from users, because criteria cannot rule out what an attacker sends; and a discovered item with a false ending (Step 2, discovered items).

### Step 5 — Fix loop and escalation

A rejection hands the numbered findings to `implement`, which fixes the root cause and pushes; the next review re-reads the *current* diff — a fix may already have resolved an earlier finding. Each rejection is one attempt. After `MaxRetries` (3) the issue lands on `agent:failed` with every attempt listed and a human takes over; no label is set by hand. Do not attempt a fourth round.

HITL: the same loop by hand on the feature branch (an isolated worktree if the main checkout must stay clean). On the third unresolved round post the escalation comment from REFERENCE and stop.

### Senior Architect Standard Enforcement

If a finding maps to a principle from `TEMPLATE.md` or `CONTEXT.md` or a constraint established in `refine` (encapsulation leak, tracer-bullet violation, mocking rule breach), it is automatically elevated to BLOCK regardless of initial severity. These are not negotiable.

## Quick Reference

Severity is the reviewer's internal rule for the verdict and the findings it names; it is never printed on a finding.

| Severity | Holds | Gate | Resolution |
|---|---|---|---|
| BLOCK | bug, security, data loss, breaks at the expected load, a `TEMPLATE.md` or `CONTEXT.md` constraint, an unmet criterion, logic placed against Architecture Impact § Placement or a file given a second purpose (no accepted deviation), a `fixed` item without its fix, a real fault listed as `note` | Merge prohibited | `implement` fixes it, or escalate |
| WARN | a missing test (Step 2), real slowness, duplication, mixed jobs, code that should not exist | Fix, or waive with a one-line reason | Fix, or waiver inside the finding |
| INFO | a small fault with a concrete case that is neither of the above; a repeating comment (Step 3) | No gate | `fix_now` or `follow_ups`; taste is not reported |
| Budget spent (3 rejections) | — | Merge prohibited | `agent:failed`; a human takes over |

**Context sensitivity:** Low for individual commit reviews. High for the fix loop — each round should start from a compact context to avoid compounding drift.

## Common Mistakes

**An approval with a gap.**
An approval that leaves a criterion out, or an item without a reason, goes back to `implement` like a rejection. When something is not proven, reject and say in a finding what proof is missing.

**Reviewing only the diff.**
A changed signature breaks callers the diff never shows. Grep every caller before approving.

**Undoing what `implement` did on purpose.**
Simpler code or a declared `Left undone:` is a decision made by the shared rules — the same team standard the reviewer holds. One implementation needs no interface beyond what the Architectural Constraints require; three copies do (Rule of Three). The reviewer's job is to shrink the change, not to grow it.

**WARN findings silently dropped.**
Every WARN must have either a fix or a one-line waiver inside the finding. Silent drops become silent debt.

**A finding only in the words of the report.**
No code reads the report. In an approval, a fault that is on neither `fix_now` nor `follow_ups` is lost at the merge.

**Skipping blast-radius cross-reference.**
If `architect` produced a blast-radius report for this PR, it must be referenced in the review. At-risk modules flagged there get BLOCK-severity treatment.

## Self-review is not a gate

A review reads the diff; it never executes it. This review approved both #154 and #192,
which CI then rejected. Run the full local gate (`tests/README.md` § The local gate)
before pushing — do not lean on the reviewer to catch what only running the code can.
