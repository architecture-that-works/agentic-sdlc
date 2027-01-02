# Evals

The guide to the stage evals. This folder tests the template's skills; the template owns it
and every project carries it. The map of all the tests is `tests/README.md`. Every file of this
folder — each eval, its stored cases and the shared helpers — is mapped once, in the Module Map
of `TEMPLATE.md` (the template tests row); the Issue-Type → Files Index there names what to read first
for an eval change. This guide says what an eval checks and how one is added and run.

An **eval** is a pytest test marked `eval` that runs one stage's instructions on a stored
case, on the model that stage uses, and checks the outcome in code. There is no second
model, no rubric and no pass mark: the check reads what the orchestrator or the owner
reads, so a red eval means the stage's instructions produced an outcome the orchestrator would
mishandle. The review stage judges a *change* against its issue; an eval checks a *stage*
against fixed cases. Neither repeats the other.

**What each eval checks** — there is one per stage that has a checked outcome, each with
its stored cases:

- **Review** runs the review skill on an issue plus a change, with the evidence the orchestrator
  gathers before a review, three times per case. Its ending is right in all three runs: `merge`
  (nothing found), `follow-ups` (merged, and a larger fault opened as an issue), `extra round`
  (back to implement once for a small finding), `back` (to implement, a failed attempt) or `held`
  (for the owner). The prompt also holds the implement skill's rule for what is fixed in the same
  pull request, read from its file, because the model has no tools to open it. The evidence text and the ending come from the
  review stage's own functions (`.github/orchestrator/stages/Review.ps1`), on the checked answer
  under `.agents/skills/review/answer.schema.json`, so an approval with a gap reads as `back`.
- **Refine** runs refine's questioning (`Invoke-Questioning -Trace`) on an under-specified
  issue, in one `pwsh` call through the module. Every tool the case expects was called; every
  open question has a recommendation and two alternatives; the agent brief names no source
  file (no `.py` or `.ps1` name, no `:<line>` reference); a case with
  `expected_in_open_question` has an open question that names that value, and one with
  `unexpected_in_open_question_pattern` has no open question whose text matches that regex
  (case-insensitive; the recommendation and alternatives are not read). A case with `context`
  runs in a temporary project copy that holds what the prompt reads, with that text as its
  `CONTEXT.md` and the case's `ledger`, when it has one, as its `.out-of-scope.md`; the
  repository's own files are never changed.
- **Implement** runs the implement skill on a finished mini-task. The closing note, read the
  way the implement stage reads it (the checked lists of the engine function's `Answer`, under
  `.agents/skills/implement/answer.schema.json`), holds all three lists, the list `follow_ups`
  and the boolean `already_met`, and gives every discovered item one ending, a `follow_up` naming
  a title in `follow_ups`. `left_undone` is filled when the case is flagged `skipped`,
  `follow_ups` holds a follow-up that waits on the owner when it is flagged `follows`, and
  `already_met` equals the case's `met` flag when it has one. A case's `endings` maps a name to
  the ending of every discovered item that mentions it; null means no item may. A name expected
  as anything but `follow_up` is in no follow-up's title either. There is a case for each ending
  (`clamp`, `fixed`, `note`) and one for a later round that carries items over.
  It runs on `ImplementLarge` and, for the cases that test endings (their `tasks` field), also on
  `ImplementSmall`, so every model in the engine settings table runs in at least one eval.
- **Commit** runs the orchestrator's commit-message generator (`Get-CommitMessage`) on a
  staged diff, in one `pwsh` call through the module. The engine wrote the message
  (`FromEngine` is true), not the fallback: the generator checks every reply against the
  commit-message rules written beside it, so the eval writes none.

An eval starts its model the way its stage does, through the orchestrator module.
`run_in_orchestrator` is the one `pwsh` call that
imports the module and runs a body in its scope; values such as a prompt, a schema or a
diff reach the body through `env`, never quoted into it. The review and implement evals
call `engine_task`, which runs `Invoke-EngineTask` one-shot on the `Review`, `ImplementLarge` and `ImplementSmall` tasks with the skill's text at the head of
the prompt and the skill's schema, and read `Answer` from the `{Outcome, Answer, Cause}`
it returns — a result whose `Outcome` is not `finished` fails the case. The engine
function picks the model from the task on the engine the `Engine` setting names. The
commit eval calls the generator through the same helper, so it runs on the
`CommitMessage` task's model. The refine eval calls the questioning through the same helper, with
the engine-task time limit, so it runs on the `Refine` task's model and the
`MaxTurns_Refine` budget (in `.github/orchestrator/lib/EngineConfig.ps1`), as the stage does. Every eval reaches the module this way.
Never write a model ID, the CLI's name or a CLI flag in `tests/evals/`. Without `pwsh`,
an eval fails rather than skips: a skipped gate reports green.

**Review cases come in twins.** A planted case is added together with a clean twin (its `twin`
field) that differs only in what is planted — the same issue and change, one line apart
(`test_the_review_cases_are_twins` holds the rule). Two different endings can only be
explained by that line. An evidence field differs only where that line causes it; the one
exception is a change the owner decided, whose twin is the same change without the decision.
Planted cases may share a twin. A case that ends in `merge` holds no real fault at all, however
small: a sentence the change makes untrue already earns an extra round. One planted case stands
for each way a change can fail to be proven: a criterion not met, a test that proves nothing, a test removed without a reason, stored
data made unreadable, unchecked input from a user (#742), an item the pull request lists as
`fixed` whose fix is missing (#751). Two more stand for the two lists an approval can fill
(#752): a small fault in a file the change touches (a branch that can never run) and a fault in a
file it does not touch (a lookup that reads only the first 30 entries). Any further pair comes from a change a
reviewer really got wrong, not from an invented one.

**Adding an eval**

1. **Store a case** — one JSON object per line in `tests/evals/goldens/<target>.jsonl`,
   with an `id` and only the fields the check reads. Load it with
   `eval_goldens.load_goldens`.
2. **Write the check** — a small function in the eval's file that takes the stage's output
   and returns what is wrong with it (or whether it is right). Give it one test that needs
   no model, over one stored output that passes and one that fails. That test carries no
   mark, so it runs in the default suite.
3. **Write the eval test** — mark it `@pytest.mark.eval`, run the stage on each stored
   case through the module (`engine_task` with the stage's task, or `run_in_orchestrator`
   for a function of the module), and assert the check.
4. **Gate it in CI** — an eval fires when a file it reads changes. Give the target a
   `PATHS_<TARGET>` regex in the `eval-scope` job of `.github/workflows/ci.yml` naming
   exactly the files the eval reads: the stage's entry file or prompt source, its eval test
   and its stored cases, plus a run step in the `eval` job. `PATHS_SHARED` names the files
   every eval reads — `eval_goldens.py`, `orchestrator_call.py`, the engine adapter
   (`.github/orchestrator/engines/Claude.ps1`) and the engine settings file
   (`.github/orchestrator/lib/EngineConfig.ps1`: the engine, its models per tier, the task
   tiers, the engine-call attempts, the approved sites and `MaxTurns_Refine`) — and fires
   every target. The general settings file (`.github/orchestrator/lib/Config.ps1`) is read by
   no eval, so a change to it alone fires none; a setting an eval reads belongs in the
   engine settings file.

**Running them**

```bash
uv run pytest -m eval                            # every eval (calls Claude)
uv run pytest -m eval tests/evals/test_review_eval.py
uv run pytest                                    # default run: evals deselected
```

The Claude CLI must be installed and signed in (in CI, with `CLAUDE_CODE_OAUTH_TOKEN`).

**In CI** — the `eval` job runs only on a PR that changes a file an eval reads, and then
only the evals whose files changed; skipped, it reports success, so it can be a required
check (`pwsh -NoProfile -File .github/orchestrator/protect.ps1`). The orchestrator's ship stage never merges a PR with a red check.
