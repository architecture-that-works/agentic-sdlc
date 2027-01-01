# Testing the orchestrator: journeys and decision tables

The guide to the orchestrator's tests: the journeys in this folder, the decision tables in
`tests/decisions/`, the fakes in `tests/fakes/` and the gates of the Pester run. The
template owns these folders and every project carries them; the map of all the tests is
`tests/README.md`.

## Where the files are

Every journey, decision table and fake is mapped once, with its entry points, in the Module
Map of `TEMPLATE.md` (the template tests row and the orchestrator journeys and decisions row); the
Issue-Type → Files Index there names the journey or table to read first for each kind of
orchestrator work. This guide says how they are written and run. Together they test
`.github/orchestrator/` — a journey per path through `Invoke-Orchestration`, a table per
decision — the repository as a project, and `.github/checks/`, a table per check.

## The Pester run

The one test command (`tests/README.md` § Running each kind) runs pytest, then — always in
the template, in a project only on a template change (`tests/README.md` § When Pester runs) — one
Pester run over every decision table and every journey with the line coverage Pester
measures for `.github/orchestrator/`, the state-machine report last.
The project journey's copy runs pytest and every check but no Pester, so the run
tests the orchestrator once.
The copy takes the template's shape (a licence line naming no project, and no template record),
so the template-update journeys start from the template's own state in any project.
It prints the Pester version it runs on, before the run and on Pester's summary line, so a
difference between a machine and the runner shows in the output. It needs Pester 5; without it,
it stops and prints the line that installs it:

```powershell
Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser -Force
```

The Pester run holds four gates, so what the tables and journeys reached cannot slip back
unnoticed. The measured values are in the command's output; each limit is set in one place:

| Gate | Fails when | Set in |
|---|---|---|
| Coverage floor | the line coverage of the orchestrator module (`Orchestrator.psm1`, `lib/`, `stages/`, `engines/`) is below the floor, even when every test passed | `$CoverageFloor` in `.github/orchestrator/test.ps1` |
| Export reach | a function in `FunctionsToExport` had no command run by any table or journey | `FunctionsToExport` in `.github/orchestrator/Orchestrator.psd1`, checked by `.github/orchestrator/test.ps1` |
| Complete state machine | a designed transition — an `AllowedFrom` entry of `$StateLabels` — was exercised by no table or journey | `$StateLabels` in `.github/orchestrator/lib/Config.ps1`, checked by `tests/journeys/StateMachine.Tests.ps1` |
| Time budget | the run takes longer than the step allows | `timeout-minutes` of the step of the `test` job in `.github/workflows/ci.yml` that runs the command — the `TEST_TIMEOUT_MINUTES` repository variable when the project sets it, otherwise the workflow's default |

## Journeys and decision tables

Whether a test is a journey, a row in a decision table, or neither follows
`.agents/skills/implement/REFERENCE.md` § Test Strategy.

The orchestrator is tested the way an issue travels through it. A **journey** is a Pester 5
file in `tests/journeys/`, named after the path it follows, and holds the cases of that path;
which journey follows which path is in the Module Map and the Issue-Type → Files Index of
`TEMPLATE.md`.

A Command journey runs one of the Commands a person runs by hand, in-process with the call
operator and its `-Root` pointing at the journey's temporary repository, so it reads and
writes that repository's files, never this one's. One journey starts
a Command in a PowerShell process of its own, from a folder outside any repository, with no `-Root`,
no `GITHUB_REPOSITORY` and the module not imported yet, as a person starts it.

**The update from the newest version.** A project updates with the Command of the release it
took earlier, so one journey in `Commands.Tests.ps1`, 'a project on the newest version takes
the code under test', does the same: it sets a project up from the files of the newest version,
releases the code under test (this repository's files as they are on disk) as the next version
on the template's stand-in, and runs the project's own update. On the update branch, with no
commit by a person, the repository tests and every check must pass, and every job the newest
version's `RequiredChecks` names must still be a job of `ci.yml`.

- That version's Commands run in a PowerShell process of their own, on that version's own
  module. On the module the run has loaded, setup would write the project's code owners from
  today's `GovernancePaths`, and a new entry would never show as uncovered.
- The newest version is the highest version tag on the commit under test or an ancestor of it.
  No version is written in the test, so it moves on with each release. A clone with no such tag
  fails the journey with the command that fetches the tags; CI checks out with the full history
  and has them.
- In a project (a template record is present) the journey is skipped: the version tags there are
  the project's own.
- In a copy of the template that setup has not claimed yet it is skipped too: GitHub's first
  commit starts CI there, and a copy gets none of the template's tags. Such a copy is known from
  local git alone: the clone is not shallow, and every commit with no parent in the history of
  HEAD already holds `Commands.Tests.ps1`, which the template's own history began without. In the
  template itself, and in any shallow clone, a missing tag still fails the journey with the fetch
  command.
- The fake GitHub keeps answering the calls the newest version's Commands make, also after
  today's Commands change theirs.
- A required job is retired in two releases: first release a version whose `RequiredChecks` no
  longer lists it while the job still exists, then remove the job. A project's branch
  protection asks for the old name until protect is run there again.

A journey enters only through a public entry point the workflow calls — the orchestrator,
`Invoke-Orchestration -IssueNumber <n> -From refine|implement|comment`, or the function a
workflow step calls itself: `Complete-HeldPR -PRNumber <n> -Branch <branch> -Merged <bool>`
(orchestrator.yml `pr-closed`), `Start-ConflictRounds -MergedPR <n>` (orchestrator.yml `conflict-rounds`), and the
hourly job's `Invoke-Reconciliation` and `Resume-PausedIssues` (orchestrator.yml `reconcile`), the drain
step's `Complete-ImplementRun -ResolvedIssue <n> -BuildOutcome <outcome>` (orchestrator.yml `implement`) and pr-closed's
`Invoke-Reconciliation -AfterRun`. Time passes
through the fakes, not a clock: Set-FakeIssueIdle puts an issue's last activity in the past,
and a pause is seeded with its resume time (`New-PlannedIssueBody -State @{ paused_until = … }`). It
asserts only what the owner sees: the issue's label, the kind of comments posted (a 🤖 signal
and its heading, or a · noise line), the pull request's state, draft flag and timeline, and what
was pushed to the remote. Nothing in a journey reaches into a private function.

A **decision table** is a Pester 5 file in `tests/decisions/`, named after one decision the
orchestrator makes. Each row is one class of input or one boundary — a path under a writable
folder, say — named in the row, and the outcome of the decision for it, each row one test
result. Two inputs with one entry point and one outcome are one row, unless a row is the only
cause of a designed transition. **A decision table calls the function that makes
the decision, in the module's scope, with in-memory inputs: no git repository and no
implement → review → ship round; a journey enters only through the public surface and asserts
only what the owner sees.** The call is Pester's `InModuleScope Orchestrator -Parameters
@{ … } { param(…) <decision> … }`: the decision function stays private, never exported for its
table, and the row's data goes in through `-Parameters`, since the test file's variables are
not seen inside the module. A row that reads the fake GitHub's in-memory state — an issue's
comments, a comment it posts — starts the fakes with no repository, `Start-Journey -NoRepo`.
A test that calls `Invoke-Orchestration` never starts with `-NoRepo`: it keeps a temporary
repository, because the orchestrator resets the working tree it runs in to origin, and with
`-NoRepo` that is the clone the tests run from.
The engine call's table and the commit message's call the engine adapter the same way, at
its seam against the stand-in CLI, because every journey replaces Invoke-EngineTask with the
fake engine. Each outcome a table decides is also carried end to end by one journey case: the
table names the decision that broke, the journey shows what the owner sees. A table written
before this rule may still enter through the public surface or a Command, and keeps that
entry until it is converted. A table asserts what the decision produces, never the rows of
`$StateLabels` or any other setting: those are written once, in `lib/Config.ps1`, read from
there (Get-OrchestratorSetting), and a second copy is removed, not guarded by a test. A
table dot-sources `tests/journeys/Journey.ps1` and runs on the same fakes.

**Test budgets** — the most one test result may take; where a new test goes is
`.agents/skills/implement/REFERENCE.md` § Test Strategy. The test command's output ends with
one outlier report per runner, pytest then Pester, naming every test over its budget in this
table, read as data; the report is information, not a gate.

| Runner | Tests in | Budget a test |
|---|---|---|
| Pester | `tests/decisions/` | 0.2 s |
| Pester | `tests/journeys/` | 3 s |
| pytest | every test pytest runs | 1 s |

The orchestrator has three outside seams — the `gh` command, the engine and the repository —
and each has one fake in `tests/fakes/`; a fourth file stands in for the engine's CLI, below
the fake engine, for the engine adapter's own tables only.

- **The fake GitHub** holds issues, labels, comments, pull requests, the jobs of each commit's
  workflow runs and their logs in memory, records what changed, and records every label change
  as a transition. It serves a commit's checks as the Actions API does — the workflow runs of
  the commit, then the jobs of each run. Each issue has a last-activity time every change moves
  forward, served in the open-issues listing the hourly check reads; Set-FakeIssueIdle ages it.
  Set-FakeChecks sets what every pushed commit's required checks conclude (failed, still
  running, missing) and each failed job's log, and a `-Runs` entry with `Workflow` puts a job in
  a second workflow run of the commit. Complete-FakePullRequest is the owner merging or closing
  a PR by hand and returns the arguments `Complete-HeldPR` gets; Get-FakePrTimeline reads what
  happened to a PR (opened as draft, marked ready, back to draft, merged).
  Close-FakeIssue is a person closing an issue by hand, with GitHub's close reason and the
  closer; Open-FakeIssue reopens it (a `reopened` event); Add-FakeMergedPullRequest states a
  pull request that merged before the journey began (#522).
  `Add-FakeIssue -Estimate -Priority` puts the issue on the board with those fields and states that board, as Set-JourneyBoard does; `issue
  create` opens an issue (an epic's children); Get-FakeDispatches reads the workflow dispatches
  as { Stage; Issue }. It holds the orchestrator's workflow runs: a dispatch and an
  `agent:backlog` label event each queue one, named as the workflow names it, and while a run of
  the implement-ship group is in progress a newer queued run cancels the one waiting
  (Add-FakeRun, Start-FakeRun, Complete-FakeRun, Get-FakeRuns); the liveness check counts every
  run not completed. `RefuseRuns` and `RefuseSurvey` make the runs listing and the open-issues
  listing fail. Set-FakeGhFailure makes the next N calls that match a pattern fail with an
  exit code and gh's message (`HTTP 503` by default) before they answer as usual, and every
  Start-Sleep is recorded in `Sleeps`, never waited, so a retry's back-off costs no time; `-After`
  lets that many matching calls answer first, so one body write among several can fail. Set-FakeSignInEnd ends a token's hour at a
  chosen call: from then on GitHub refuses that token. Issues
  and comments are read and written over REST only, and `BodyWrites` keeps every body write in
  order. `RefuseGraphql` fails every GraphQL call — `gh issue`, `gh pr`, `gh project`, `gh repo
  view`, `gh api graphql`, the board's included — while REST still answers: the App's GraphQL
  limit used up. A call that names no repository acts on the one of the current folder's `origin`,
  and fails as `gh` does in a folder with none. A `gh` call it does not know fails the test and names the call.
- **The fake engine** replaces `Invoke-EngineTask` and replays what each Task is scripted to
  return, in order: an outcome, a reply, a checked answer (a call with a schema that finishes
  without one ends on `no_answer`, as the adapter's does; a spent allowance is the outcome
  `usage_limit`, with the engine's `-ResumeAt`), refused edits, and for an implement task the
  files it edits; `-During` is what someone else does while that call runs (the owner merging
  the PR, a change reaching the default branch). Each call is recorded with its Task, Label,
  Prompt, Tools and turn budget (MaxTurns). A Task with nothing scripted fails the test and
  names it.
- **The fake repository** is a temporary git repository with a bare remote; git runs for real,
  so the test asks the remote what was pushed. Each distinct starting repository — its files,
  its branch, and whether this repository's own files are in it (`Start-Journey -Template`, the
  project journeys; `-TemplateCommit` takes them from a commit instead of the disk) — is built once per run as an original, and every test gets its own copy
  of the working tree and the remote, its `origin` pointing at its own remote, so no test sees
  another's changes; the originals are removed when the process that built them exits. The
  stand-in full test command reports one exit code per run (`Start-Journey -TestExit 1, 0`). It
  runs inside the test's own process; one journey, the implement → review → ship happy path in
  `Build.Tests.ps1`, keeps the real PowerShell process (`Start-Journey -RealTestProcess`), so
  the command line the implement stage starts stays tested. Push-RemoteCommit pushes someone
  else's commit; Push-RepositoryFiles pushes this repository's files as one commit; Sync-FakeRepo fetches every branch, as a workflow's full checkout does.
  New-CheckRepo and Invoke-CheckScript give a check's table a repository of its own.
- **The stand-in CLI** replaces `claude` for the engine adapter's own tables: it records each
  start's arguments and piped prompt and replays the lines and exit code each attempt prints; a
  retry's back-off is recorded, not waited. Get-CliUsageLimitText is the CLI's spent-allowance
  message, taken from the adapter's wording, with a reset time when asked.

No journey writes its own stand-in for `gh`: every one uses the fake GitHub. It replaces `gh`
with a plain global function, which the module and a Command run with `&` both find before the
CLI; the fake engine replaces `Invoke-EngineTask` in the module's scope with a Pester mock. So
the orchestrator's own code runs unchanged and the `Engine` setting is not touched. In a process
with no Pester run, Install-FakeGitHub takes `-NoPester`.

**A test runs with the settings it states and none of the machine's.** Importing the module
reads no settings file, and neither does a Command: the board and the App's slug are the
repository's Actions variables, which the fake GitHub holds. The module reads the board's settings from the process
environment when it uses them, so Start-Journey clears every `KANBAN_*` variable of the
machine (and the CI run id, commit, ref and job summary), forgets the board an earlier journey read, and
Stop-Journey puts them back. The run context is read from the environment each time, so
Start-Journey also points `GITHUB_REPOSITORY` and `GITHUB_DEFAULT_BRANCH` at the fake
GitHub's repository. A journey or table that needs a board states it:
Set-JourneyBoard puts the fake GitHub's board (its project, Status field and lanes, Estimate
and Priority) into the environment, as a run has it; Set-FakeBoardVariables names
a board in the repository's variables, for a Command that reads them; Set-JourneyUserBoard makes
it a user's board in an unattended run, with the App's token and the board token, and
Get-JourneyWrongSignIns names every call that carried the wrong one. While `BoardTokenScopes`
lacks `read:org`, the fake refuses the board token what GitHub refuses it: every `gh project …
--owner <login>` ("unknown owner type") and a query for an organization's login. No test reads or
writes this repository's own `.env`.
Before the review the orchestrator runs changed application tests on the old code. A journey gets a
stand-in for that one run, which names no test; `Start-Journey -RealOldCodeRun` keeps the real one,
for the Build journey that tests it.
`tests/journeys/Journey.ps1` loads the module once per run (only when it is not loaded yet)
and starts each journey with a fresh set of fakes. `Start-Journey -ChecksTimeoutSeconds 0` lowers
ship's ceiling on the wait for the required checks for that journey, so "not passed at the
ceiling" ends at once; Get-OrchestratorSetting reads `MaxRetries` and the other settings from
the orchestrator, never from a copy:

```powershell
BeforeAll   { . (Join-Path $PSScriptRoot 'Journey.ps1') }
BeforeEach  { $script:repo = Start-Journey -Name 'Build: held for the owner' }
AfterEach   { Stop-Journey $script:repo }
It 'holds a change to the glossary for the owner' {
    Add-FakeIssue -Number 12 -Title 'Name the journeys' -Body (New-PlannedIssueBody -Number 12) -Labels 'agent:backlog'
    Add-EngineResult -Task ImplementSmall -Edits @{ 'CONTEXT.md' = '...' } -Answer (New-ClosingNote -Implemented 'Named the journeys')
    Add-EngineResult -Task CommitMessage -Reply 'docs(#12): name the journeys'
    Add-ReviewVerdict    # approved, its one criterion proven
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

Every function in `FunctionsToExport` must be reached by some test. The full test command reads
this from the coverage result: an export is reached when at least one command of its own ran,
whoever called it — a journey, a table, a Command or the module itself. A call to a mock does not
count. The summary names each export not reached, and the run fails. Running Pester directly does
not check it.

Pester alone, without pytest or coverage:

```powershell
Invoke-Pester tests/journeys                               # every file, in file-name order
Invoke-Pester tests/journeys/Build.Tests.ps1 -Output Detailed
Invoke-Pester tests/decisions -Output Detailed             # every decision table
```

Run alone, a journey or table file passes on its own. Only `.github/orchestrator/test.ps1` is sure to
run the state-machine report after every table and journey: it lists them first, sorted by name,
and the report last.
`Invoke-Pester tests/journeys` runs the files in file-name order, so a journey whose name sorts
after the report runs after it, and the report misses it. `$env:JOURNEY_LOG = 1` shows the orchestrator's own
log lines while a journey runs. The Python tests the journeys and tables replaced stay
readable in git at commit `b7ba709` (the folders tests/orchestrator and tests/checks); a static rule they
held that still matters is a check in `.github/checks/`, and one that no longer matters is
listed under [Not covered yet](#not-covered-yet).

**Never widen `FunctionsToExport` to make a test pass**, and never write a test that calls a
function for its own sake. Widening is how an explicit API
list decays back to `'*'`; `check-orchestrator-api.ps1` fails the build if an export goes
uncalled or a private function is called from outside.

### Not covered yet

This section lists the static rules that the deleted Python tests (commit `b7ba709`,
in the folders tests/orchestrator and tests/checks) held and that no longer matter, each with the
reason it was dropped.

| Static rule (deleted test file) | Why it is dropped |
|---|---|
| The orchestrator runs refine, architect and plan and grants agent:backlog; the old architect stub is gone; implement runs no alignment step; no `.planning/` file is written; the architecture impact is written into the issue body (`test_script_contract.py`) | Source scans of behaviour the Refine and Build journeys show: refine → architect → plan writes its sections into the issue body and queues it, and implement starts from agent:backlog |
| The questioning's library exists and declares no param() (`test_script_contract.py`) | The questioning is in `stages/Refine.ps1`: the module does not load without it, and `check-script-contract.ps1` holds the no-param() rule for every library |
| The default branch is cached in `lib/Config.ps1`, and the stages name the cached value (`test_graphql_budget.py`) | A scan for a variable's name; `check-no-graphql.ps1` refuses the GraphQL call it guarded, and every journey runs on the default branch the run context gives |
| The label helpers call the REST labels endpoint (`test_graphql_budget.py`) | The fake GitHub answers label reads and writes only through REST, so a journey fails on any other; `check-no-graphql.ps1` refuses the GraphQL forms |
| setup's base labels: their number, a colour in hex, a description, `--force` (`test_setup_labels.py`) | The setup journey shows every state label created with `--force`; a colour's format is GitHub's to refuse |
| setup calls the code-owners step (`test_setup_codeowners.py`) | A scan; the setup journey shows the file written |
| sync strips the header fields, matches the sentinel on its own line, uses the fenced-block pattern and resolves the root two levels up (`test_sync_issues.py`) | The sync Command and its backlog file are retired (#539): an issue comes in through `intake`, the Refine journeys show refine giving any body the template's headings, and `check-script-contract.ps1` holds every `$PSScriptRoot` path |
| The settings keep the values a change gave them (`test_config_table.py`) | It pins values — a second copy of the settings table; `check-settings-read.ps1` holds the rule that every setting is read |
| No path merges without the required checks — a scan of the source (`test_ship.py`) | A source scan, not behaviour: the build journeys show that nothing merges with a red, missing or pending check, and the check-verdict table gives each shape of check runs its verdict |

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
| A failing resume does not stop the run (`test_usage_limit.py`) | The Recovery journey 'goes on with the pass when a paused issue fails to resume' |
| The answer check: no new reply calls no model; the `since` format (`test_refine.py`) | A Refine journey; the `since` format is dropped — the fake reads it as GitHub does |
| A held issue (planned, on `human:approval`) never re-enters refine; the attempt loop recovers on a second attempt (`test_refine.py`) | A Refine journey each |
| An issue missing from the board is added and cached; an unreadable board adds nothing (`test_refine.py`) | A Refine journey on a board stated with Set-JourneyBoard; each issue's own card is read once per process (the fake records every read in `CardReads`, every add by the board's and the issue's id in `CardAdds` and every field edit in `CardEdits`), never the whole board, a card on a second board (`Add-FakeBoardItem -Board`) is not its card, and an archived card (`Add-FakeBoardItem -Archived`) reads as not on the board — the `BoardCard` table and the Recovery journey's closed issues |
| An unreadable author is untrusted (`test_trusted_author.py`) | A Refine journey once the fake GitHub can fail the association read |
| The architect's file-count gate, the trivial impact, the section upsert, a failed analysis flagged and never reported as safe (`test_architect.py`) | A Refine journey with an analysis that fails; the gate and formatting are dropped as unit tests |
| The epic's dedupe gate (shared key terms split, a covered requirement holds at `human:decision`, each owner choice), the planner note on a wide blast radius, zero children; key terms, out-of-scope overlap (`test_plan.py`) | A Refine journey each, and the `EpicSplit` table; the key-term and formatting helpers are dropped as unit tests — the epic journey shows the children's shape |
| An unreadable carrier does not stop the plan (`test_plan_writable_gate.py`) | Dropped as a unit test; the writable-path journey shows the note and the queue (an empty allowlist making every path a proposal is a row of `Paths.Tests.ps1`) |
