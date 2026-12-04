# Testing the orchestrator: journeys and decision tables

The guide to the orchestrator's tests: the journeys in this folder, the decision tables in
`tests/decisions/`, the fakes in `tests/fakes/` and the gates of the Pester run. The
template owns these folders and every project carries them; the map of all the tests is
`tests/README.md`.

## The map

| Folder of the repository | Tested in | How |
|---|---|---|
| `.github/orchestrator/` | `tests/journeys/` | Pester 5: a journey per path through `Invoke-Orchestration`, asserting what the owner sees (§ Journeys and decision tables) |
| `.github/orchestrator/` — its decisions | `tests/decisions/` | Pester 5: a table per decision, a row per input, asserting the outcome through the module (§ Journeys and decision tables) |
| `.github/orchestrator/lib/Config.ps1` — `$StateLabels` | `tests/journeys/StateMachine.Tests.ps1` | Pester 5: runs last, checks every label transition the tables and journeys caused, and that each designed transition was caused |
| `.github/orchestrator/Orchestrator.psd1` — `FunctionsToExport` | `tests/journeys/ExportReach.Tests.ps1` | Pester 5: runs last and fails, naming it, on each exported function no journey or table reached |
| the orchestrator's outside seams (`gh`, the engine, the repository) | `tests/fakes/` | the fakes the journeys and tables run on — not tests themselves |
| `.github/orchestrator/` — the scripts beside the module | `tests/journeys/Commands.Tests.ps1` (`orchestrator.ps1` in each mode, reaching the module function it starts, and its implement picker; sync, setup, protect — each run in-process on the fake GitHub); `tests/journeys/` (the stages `orchestrator.ps1` starts) | Pester |
| the repository as a project | `tests/journeys/Commands.Tests.ps1` (the project journeys: a copy of the repository's files made the project's own by setup, a second run that changes nothing, the template itself left alone, the update recipe of the orchestrator guide, and the copy's full test command and every check — that run skips its own end-to-end journey, `ORCHESTRATOR_PROJECT_COPY`) | Pester |
| `.github/checks/` | `tests/decisions/` (`Check<Name>.Tests.ps1`, one per check) | Pester 5: a table per check, running it on a temporary repository and asserting its exit code and the violation lines it prints |

## The Pester run

The one test command (`tests/README.md` § Running each kind) runs pytest, then one
Pester run over every decision table and every journey with the line coverage Pester
measures for `.github/orchestrator/`, the state-machine report last.
It prints the Pester version it runs on, before the run and on Pester's summary line, so a
difference between a machine and the runner shows in the output. It needs Pester 5; without it,
it stops and prints the line that installs it:

```powershell
Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser -Force
```

The Pester run holds three gates, so what the tables and journeys reached cannot slip back
unnoticed. The measured values are in the command's output; each limit is set in one place:

| Gate | Fails when | Set in |
|---|---|---|
| Coverage floor | the line coverage of the orchestrator module (`Orchestrator.psm1`, `lib/`, `stages/`, `engines/`) is below the floor, even when every test passed | `$CoverageFloor` in `.github/orchestrator/test.ps1` |
| Complete state machine | a designed transition — an `AllowedFrom` entry of `$StateLabels` — was exercised by no table or journey | `$StateLabels` in `.github/orchestrator/lib/Config.ps1`, checked by `tests/journeys/StateMachine.Tests.ps1` |
| Time budget | the run takes longer than the step allows | `timeout-minutes` of the step of the `test` job in `.github/workflows/ci.yml` that runs the command |

## Journeys and decision tables

The orchestrator is tested the way an issue travels through it. A **journey** is a Pester 5
file in `tests/journeys/`, named after the path it follows:

| File | Path |
|------|------|
| `Refine.Tests.ps1` | refine → architect → plan: nothing open, a question answered or left open with a follow-up, a body brought into the template's shape, an epic split into child issues, a plan proposing paths outside the writable ones, the questioning's tools and turn budget, an outsider's issue |
| `Build.Tests.ps1` | a queued issue through implement → review → ship: merged, held, failed verification, red or missing checks, a refused edit, the secrets denylist, a proposal, an issue shipped mid-round, the closing note carried in full and an implement run without a checked answer |
| `Conflict.Tests.ps1` | a branch that conflicts with the default branch: the post-merge conflict rounds, the agent settling the conflict, markers left behind, the default branch moving during a round |
| `Held.Tests.ps1` | a pull request held for the owner, or left by a failed issue: a revision started by a comment, the owner's merge or close |
| `Recovery.Tests.ps1` | a stalled issue moving again: re-entered after the stuck time and handed to the owner after the allowed re-entries (an issue without a carrier too), a state a person holds left alone, a pause on a spent usage allowance and its resume, an owner's comment on a failed issue or on one the agent holds |
| `RunStart.Tests.ps1` | the orchestrator's door: a run whose issue's label starts no such run stops and changes nothing (an implement run on a shipped issue, one held for the owner's merge, one waiting on a decision, a refine run on a closed issue), and a refine run on a failed issue re-enters it once — its error notes in one code block — then hands it to the owner |
| `Commands.Tests.ps1` | the Commands a person runs by hand: sync turns an ISSUES.md block into an issue on the board with its estimate and priority, refuses a block without a heading of the issue template or without its fence, and changes nothing in a dry run; setup writes the board's ids to `.env` and the Actions variables, the base labels and the code owners; protect applies the required checks, the branch rules and the merge settings, then verifies them |

A Command journey runs the Command itself, in-process with the call operator and its
`-Root` pointing at the journey's temporary repository, so it reads and writes that
repository's `.env`, `ISSUES.md` and code-owners file, never this one's.

A journey enters only through a public entry point the workflow calls — the orchestrator,
`Invoke-Orchestration -IssueNumber <n> -From refine|implement|comment`, or the function a
workflow step calls itself: `Complete-HeldPR -PRNumber <n> -Branch <branch> -Merged <bool>`
(orchestrator.yml `pr-closed`), `Start-ConflictRounds -MergedPR <n>` (orchestrator.yml `conflict-rounds`), and the
hourly job's `Invoke-Reconciliation` and `Resume-PausedIssues` (orchestrator.yml `reconcile`). Time passes
through the fakes, not a clock: Set-FakeIssueIdle puts an issue's last activity in the past,
and a pause is seeded with its resume time (`New-PlannedIssueBody -State @{ paused_until = … }`). It
asserts only what the owner sees: the issue's label, the kind of comments posted (a 🤖 signal
and its heading, or a · noise line), the pull request's state, draft flag and timeline, and what
was pushed to the remote. Nothing in a journey reaches into a private function.

A **decision table** is a Pester 5 file in `tests/decisions/`, named after one decision the
orchestrator makes. Each row is one input — a state label, say — and the outcome the owner
sees for it, each row one test result, entered through the module's public surface or a
Command. A table asserts what the decision produces, never the rows of `$StateLabels` or
any other setting: those are written once, in `lib/Config.ps1`, and a second copy is removed,
not guarded by a test. A table dot-sources `tests/journeys/Journey.ps1` and runs on the same
fakes.

| File | Decision |
|------|----------|
| `OwnerComment.Tests.ps1` | what an owner's comment leads to in each state label |
| `StateLabel.Tests.ps1` | where an issue goes from each label: re-entered (Restart-Issue) or left alone, and what the hourly check does with a quiet issue (Invoke-Reconciliation) |
| `Paths.Tests.ps1` | a changed path: merged, held as a governance file or a proposal, or never staged (the secrets denylist) |
| `CheckVerdict.Tests.ps1` | ship's verdict on the pushed commit's checks: green, failed, or not passed at the ceiling |
| `UsageLimit.Tests.ps1` | how long a spent allowance pauses the issue (the engine's resume time, one hour when it names none, never more than the longest pause), a stage's call that meets it pausing the run alone, and when a paused issue resumes |
| `ModelTier.Tests.ps1` | task → tier → model, the missing value that stops a run, the engine the setting names, and the estimate that chooses the implement task |
| `IssueHeadings.Tests.ps1` | the issue template's headings and the style of each section |
| `CommentKinds.Tests.ps1` | orchestrator history, owner comment or neither; the secrets an orchestrator comment never shows |
| `ErrorBlock.Tests.ps1` | the comment a failing verification run posts: the run's full output, verbatim, in one fenced block |
| `EngineCall.Tests.ps1` | the engine call against a stand-in CLI: its flags (an agentic call's web tool, one rule per approved site), retries, turn budget, checked answer (`no_answer` without one), which words are a spent allowance (`usage_limit`) and the resume time they name, tool calls and refused edits |
| `AllowedWebDomains.Tests.ps1` | the approved documentation sites: the hosts the project-owned list file approves, in order, and the missing file that stops the import |
| `CommitMessage.Tests.ps1` | the commit message against a stand-in CLI: a reply used, its trailers removed, asked once more naming the broken rule, or the fallback cut to fit |
| `Check<Name>.Tests.ps1` | one per check in `.github/checks/`: its exit code and the violation lines it prints, on a temporary repository |

The engine call's table and the commit message's are the ones that enter below the public
surface: every journey replaces Invoke-EngineTask with the fake engine, so their tables call
the engine adapter at that seam, against the stand-in CLI.

The orchestrator has three outside seams, and each has one fake in `tests/fakes/`; a fourth
file stands in for the engine's CLI, below the fake engine, for the engine adapter's own tables:

| Fake | Stands in for | What a test does with it |
|------|---------------|--------------------------|
| `tests/fakes/GitHub.ps1` | the `gh` command | Seeds issues and comments, reads labels, comments and pull requests back. It holds issues, labels, comments, pull requests, the jobs of each commit's workflow runs and job logs in memory, records what changed, and records every label change as a transition. It serves a commit's checks as the Actions API does: the workflow runs of the commit, then the jobs of each run. Set-FakeChecks sets what every pushed commit's required checks conclude (failed, still running, missing) and each failed job's log, and a `-Runs` entry with `Workflow` puts a job in a second workflow run of the commit; Complete-FakePullRequest is the owner merging or closing a PR by hand and returns the arguments `Complete-HeldPR` gets; Get-FakePrTimeline reads what happened to a PR (opened as draft, marked ready, back to draft, merged). Each issue has a last-activity time every change moves forward, served in the open-issues listing the hourly check reads; Set-FakeIssueIdle ages it. `Add-FakeIssue -Estimate -Priority` puts the issue on the board with those fields; `issue create` opens an issue (an epic's children); Get-FakeDispatches reads the workflow dispatches as { Stage; Issue }; the orchestrator runs listing answers no live run unless `LiveRuns` (a count) is set. A `gh` call it does not know fails the test and names the call. |
| `tests/fakes/Engine.ps1` | `Invoke-EngineTask`, the one function that starts a model | Scripts what each Task returns, in order: an outcome, a reply, a checked answer (the implement tasks' closing note, the review's verdict — a call with a schema that finishes without one ends on `no_answer`, as the adapter's does; a spent allowance is the outcome `usage_limit` of the call that met it, with the engine's `-ResumeAt`), refused edits, and for an implement task the files it edits; `-During` is what someone else does while that call runs (the owner merging the PR, a change reaching the default branch). Each call is recorded with its Task, Label, Prompt, Tools and turn budget (MaxTurns). A Task with nothing scripted fails the test and names it. |
| `tests/fakes/Repo.ps1` | the repository | Gives the journey a temporary git repository with a bare remote; git runs for real, so the test asks the remote what was pushed. The stand-in full test command reports one exit code per run (`Start-Journey -TestExit 1, 0`); Push-RemoteCommit pushes someone else's commit; Sync-FakeRepo fetches every branch, as a workflow's full checkout does. New-CheckRepo and Invoke-CheckScript give a check's table a repository of its own. |
| `tests/fakes/Cli.ps1` | the Claude CLI | Only for the engine adapter's own tables: stands in for `claude`, records each start's arguments and piped prompt, and replays the lines and exit code each attempt prints; a retry's back-off is recorded, not waited. Get-CliUsageLimitText is the CLI's spent-allowance message, taken from the adapter's wording, with a reset time when asked. |

No journey writes its own stand-in for `gh`: every one uses the fake GitHub. The fakes replace
`gh` and `Invoke-EngineTask` inside the module's scope with Pester mocks — and `gh` in the
caller's scope too, which a Command run with `&` inherits — so the orchestrator's own code
runs unchanged and the `Engine` setting is not touched.

**A test runs with the settings it states and none of the machine's.** Importing the module
reads no file: the one reader of `.env` is `.github/orchestrator/Settings.ps1`, which only the
Commands a person runs dot-source; the module loader never loads it. The module reads the board's settings from the process
environment when it uses them, so Start-Journey clears every `KANBAN_*` variable of the
machine (and the CI run id and job summary), forgets the board an earlier journey read, and
Stop-Journey puts them back. A journey or table that needs a board states it:
Set-JourneyBoard puts the fake GitHub's board (its project, Status field and lanes, Estimate
and Priority) into the environment, as setup leaves it in `.env`. No test reads or
writes this repository's own `.env`.
`tests/journeys/Journey.ps1` loads the module once per run (only when it is not loaded yet)
and starts each journey with a fresh set of fakes. `Start-Journey -ChecksTimeoutSeconds 0` lowers
ship's ceiling on the wait for the required checks for that journey, so "not passed at the
ceiling" ends at once; Get-OrchestratorSetting reads `MaxRetries` and the other settings from
the orchestrator, never from a copy:

```powershell
BeforeAll   { . (Join-Path $PSScriptRoot 'Journey.ps1') }
BeforeEach  { $script:repo = Start-Journey -Name 'Build: held for the owner' }
AfterEach   { Stop-Journey $script:repo }
It 'holds a change to a governance file for the owner' {
    Add-FakeIssue -Number 12 -Title 'Name the journeys' -Body (New-PlannedIssueBody -Number 12) -Labels 'agent:backlog'
    Add-EngineResult -Task ImplementSmall -Edits @{ 'CONTEXT.md' = '...' } -Answer (New-ClosingNote -Implemented 'Named the journeys')
    Add-EngineResult -Task CommitMessage -Reply 'docs(#12): name the journeys'
    Add-EngineResult -Task Review -Answer @{ verdict = 'approved'; report = 'ok' }
    Invoke-Orchestration -IssueNumber 12 -From implement
    Get-FakeStateLabel 12 | Should -Be 'human:approval'
    Assert-JourneyClean
}
```

`tests/journeys/StateMachine.Tests.ps1` runs last in the same Pester run. It reads every label
transition the tables and journeys caused, fails — naming it — on one that `$StateLabels` in
`lib/Config.ps1` does not allow, and fails once for each designed transition (an `AllowedFrom`
entry) that no table or journey exercised, naming it. Never widen `AllowedFrom` to make it
pass. A designed transition is caused by a journey or row entered the way the real run enters;
an entry nothing in the orchestrator can cause is removed from the table, never kept on a list
of exceptions. Setting the label an issue already carries is no transition. Run alone, no
journey ran: it lists the designed transitions and those not exercised, and passes.

`tests/journeys/ExportReach.Tests.ps1` runs beside it, last. `Journey.ps1` sets a
recording-only breakpoint on every function in `FunctionsToExport` when it imports the
module, so a call counts wherever it comes from — a journey, a table, a Command, the module
itself; the report fails once for each export nothing reached, naming it. Run alone, no
journey ran, and it is skipped.

Pester alone, without pytest or coverage:

```powershell
Invoke-Pester tests/journeys                               # every file, in file-name order
Invoke-Pester tests/journeys/Build.Tests.ps1 -Output Detailed
Invoke-Pester tests/decisions -Output Detailed             # every decision table
```

Run alone, a journey or table file passes on its own. Only `.github/orchestrator/test.ps1` is sure to
run the two reports after every table and journey: it lists them first, sorted by name, and
the reports last.
`Invoke-Pester tests/journeys` runs the files in file-name order, so a journey whose name sorts
after a report runs after it, and the report misses it. `$env:JOURNEY_LOG = 1` shows the orchestrator's own
log lines while a journey runs. The Python tests the journeys and tables replaced stay
readable in git at commit `b7ba709` (`tests/orchestrator/`, `tests/checks/`); a static rule they
held that still matters is a check in `.github/checks/`, and one that no longer matters is
listed under [Not covered yet](#not-covered-yet).

**Never widen `FunctionsToExport` to make a test pass.** That is how an explicit API
list decays back to `'*'`; `check-orchestrator-api.ps1` fails the build if an export goes
uncalled or a private function is called from outside.

### Not covered yet

This section lists the static rules that the deleted Python tests (commit `b7ba709`,
`tests/orchestrator/` and `tests/checks/`) held and that no longer matter, each with the
reason it was dropped.

| Static rule (deleted test file) | Why it is dropped |
|---|---|
| The orchestrator runs refine, architect and plan and grants agent:backlog; the old architect stub is gone; implement runs no alignment step; no `.planning/` file is written; the architecture impact is written into the issue body (`test_script_contract.py`) | Source scans of behaviour the Refine and Build journeys show: refine → architect → plan writes its sections into the issue body and queues it, and implement starts from agent:backlog |
| The questioning's library exists and declares no param() (`test_script_contract.py`) | The questioning is in `stages/Refine.ps1`: the module does not load without it, and `check-script-contract.ps1` holds the no-param() rule for every library |
| The default branch is cached in `lib/Config.ps1`, and the stages name the cached value (`test_graphql_budget.py`) | A scan for a variable's name; `check-no-graphql.ps1` refuses the GraphQL call it guarded, and every journey runs on the default branch the run context gives |
| The label helpers call the REST labels endpoint (`test_graphql_budget.py`) | The fake GitHub answers label reads and writes only through REST, so a journey fails on any other; `check-no-graphql.ps1` refuses the GraphQL forms |
| setup's base labels: their number, a colour in hex, a description, `--force` (`test_setup_labels.py`) | The setup journey shows every state label created with `--force`; a colour's format is GitHub's to refuse |
| setup calls the code-owners step (`test_setup_codeowners.py`) | A scan; the setup journey shows the file written |
| sync strips the header fields, matches the sentinel on its own line, uses the fenced-block pattern and resolves the root two levels up (`test_sync_issues.py`) | Scans of the source; the sync journeys show the issue body without its header fields, the sentinel mentioned in prose above the real one, the fence refused and burned down, and `check-script-contract.ps1` holds every `$PSScriptRoot` path |
| The settings keep the values a change gave them (`test_config_table.py`) | It pins values — a second copy of the settings table; `check-settings-read.ps1` holds the rule that every setting is read |
| No path merges without the required checks — a scan of the source (`test_ship.py`) | A source scan, not behaviour: the build journeys and the check-verdict table show that nothing merges with a red, missing or pending check |

These are the behaviours the deleted Python tests of refine and recovery (`test_refine.py`,
`test_architect.py`, `test_plan.py`, `test_plan_writable_gate.py`,
`test_reconcile.py`, `test_usage_limit.py`, `test_trusted_author.py`, `test_signal_comments.py`)
guarded that no journey or table covers yet, each with where it will be covered or why it is
dropped. A journey or table that covers one removes its line.

| Behaviour (deleted test file) | Where it will be covered, or why it is dropped |
|---|---|
| `-WhatIf` reports the decision it would take, giving up included, and changes nothing; the job-summary table (`test_reconcile.py`) | Dropped from the journeys: the hourly check's survey output for a person running `orchestrator.ps1 reconcile`, not what the owner sees on the issue |
| Liveness is not asked when no in-flight state is in question, and a deferred state spends none of its re-entry budget (`test_reconcile.py`) | A Recovery journey; the deferral itself is a row of `StateLabel.Tests.ps1` |
| A failed dispatch is reported, not claimed as a re-entry (`test_reconcile.py`) | A Recovery journey once the fake GitHub can refuse `gh workflow run` |
| Pull requests are not issues in the hourly check's survey (`test_reconcile.py`) | Dropped: the fake's listing holds issues only; the filter is the `--jq` the orchestrator passes |
| The rows of `$StateLabels`: every label has a holder, a recovery, `AllowedFrom` and `OnComment`; a disallowed transition throws (`test_reconcile.py`) | Dropped: a second copy of the table. `StateMachine.Tests.ps1` checks every transition the journeys cause against it |
| The owner's `human:approval` on a new issue survives refine (`approval_required`) (`test_reconcile.py`) | A Refine journey starting from an owner-labelled issue, then a Held one |
| A failing resume does not stop the run (`test_usage_limit.py`) | A Recovery journey once the fake GitHub can fail the resume's label change |
| The answer check: an unusable model reply or a failed comment read posts `🤖⚠️ Could not check your reply`; no new reply calls no model; the `since` format (`test_refine.py`) | A Refine journey each; the `since` format is dropped — the fake reads it as GitHub does |
| A held issue (planned, on `human:approval`) never re-enters refine; the attempt loop recovers on a second attempt (`test_refine.py`) | A Refine journey each |
| An issue missing from the board is added and cached; an unreadable board adds nothing (`test_refine.py`) | A Refine journey on a board stated with Set-JourneyBoard |
| An unreadable author is untrusted (`test_trusted_author.py`) | A Refine journey once the fake GitHub can fail the association read |
| The architect's file-count gate, the trivial impact, the section upsert, a failed analysis flagged and never reported as safe (`test_architect.py`) | A Refine journey with an analysis that fails; the gate and formatting are dropped as unit tests |
| The epic's dedupe abort (`🤖❌ Plan Aborted — duplicate`), the planner note on a wide blast radius, zero children; key terms, out-of-scope overlap (`test_plan.py`) | A Refine journey each; the key-term and formatting helpers are dropped as unit tests — the epic journey shows the children's shape |
| An unreadable carrier does not stop the plan; an empty allowlist makes every path a proposal (`test_plan_writable_gate.py`) | Dropped as unit tests of the private classifier; the writable-path journey shows the note and the queue |
