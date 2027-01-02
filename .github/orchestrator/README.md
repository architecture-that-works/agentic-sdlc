# The orchestrator

The guide to the agentic orchestrator that takes a GitHub issue from idea to merged PR —
refine → architect → plan → implement → review → ship. It belongs to the template and travels
with the orchestrator: taking a newer template (§ Take a newer template) renews it together
with the code it describes.

---

## Set up the orchestrator

One command starts a project, set up, protected and ready for its first issue. Run it in a
clone of the template, or of any project created from it, on your own `gh` login (the scopes of
§ The `gh` login, admin on the new repository):

```bash
pwsh -NoProfile -File .github/orchestrator/start.ps1 -Name <name> [-Owner <org>] [-Description <text>] [-Private] [-Board <owner>/<number>] -Path <folder>
```

- **The template** is the repository it runs in when that is a template repository (the
  **Template repository** checkbox in its Settings → General); otherwise it is the template that
  repository was created from, so a project can start the next one.
- **The new repository** is `<owner>/<name>`. `-Owner` is your own account, the default, or an
  organization; the orchestrator signs in as that account's GitHub App
  ([`SECURITY.md` § GitHub App](../../SECURITY.md#github-app)). When GitHub refuses to create it
  under that owner, the command stops with GitHub's message before anything is created. Before it
  creates anything, it stops and says which when `<folder>` is not empty, when `-Board` is not
  written as `<owner>/<number>`, when the template is not a template repository, when the owner is
  another person's user account or its account type cannot be read, when the name is taken, or
  when `-Board` names a board of another account than the new repository's owner.
- **The board:** `-Board <owner>/<number>` puts the project on an existing board of the new
  repository's owner, and creates none (`@me` is your login; PowerShell needs quotes around
  `'@me/5'`). Without it, a new project in an organization gets a board of its own, named after the
  repository, and one on your own account has none: setup never creates a board there, says so in
  one line, and the issue list with its labels shows the state. The board of the repository you
  run `start.ps1` in never reaches the new project.
- **What it starts from:** the files of the template's newest release (§ Take a newer template,
  *Versions*), at version `0.1.0` whatever the template's own version is. GitHub creates the
  repository from the template's main; setup then takes back what is not released yet. When the
  template has no release to take, the project starts from its main and setup says so.
- **The steps, in order:** create the repository from the template (its default branch, one
  commit); clone it into `<folder>`; run setup (step 3 below); commit what setup wrote and
  push it to the default branch; run protect (step 4 below); in an organization, make you a direct
  admin collaborator of the new repository; name the secrets. The push comes first because
  protection then requires a pull request for every change, admins included. On your own account
  GitHub reports you as the owner, so the collaborator step is skipped. In an organization you are
  made a direct collaborator so the orchestrator recognises you from your first issue, whether your
  membership of the organization is public or private (§ Who the orchestrator acts for). As a
  member of the organization you are added at once, with no invitation; when GitHub refuses, or
  sends an invitation instead, the command stops at that step and names the fix:
  `gh api --method PUT repos/<owner>/<name>/collaborators/<login> -f permission=admin`, or accept
  the invitation, then `-Resume`.
- **When a step fails** it names the step and prints the command that finishes the job: the same
  command with `-Resume`, the same `-Path`, and the same `-Owner` and `-Board` when you gave them. Every step is safe to run again, so it changes
  nothing that is already done. It never deletes the repository it created. It also stops at
  setup, before the push and the protection, when setup claimed nothing (a read failed, or an
  uncommitted change or a file git does not track would be lost): fix the cause setup named, then `-Resume` finishes the job.
- **It ends** with one line for each secret and variable the orchestrator needs and the new
  repository cannot read yet: `Add the Actions secret <NAME> to <owner>/<name> — SECURITY.md §
  Secrets`, or `Add the Actions variable <NAME> to <owner>/<name> — SECURITY.md § GitHub App`.
  One the repository can already read, such as one its organization shares with it, gets no
  line. Where they live, how a new project gets them and how one is replaced:
  [`SECURITY.md` § Secrets](../../SECURITY.md#secrets).

### The `gh` login

Every hand-run Command, and every `gh secret set` and `gh variable set` you run, uses your own
`gh` login, not the App's token. This is the one list of the scopes it needs; add a missing one
with `gh auth refresh -s <scope>`. The clone `start.ps1` makes signs in to GitHub through this
login too: its own git configuration names gh's credential helper (`gh auth git-credential`) for
`https://github.com`, and your global git configuration is left alone.

| Scope | Needed for |
|---|---|
| `repo` | start, setup and protect: creating the repository, its variables, labels and branch rules; the orchestrator by hand: reading the repository's variables |
| `project` | start and setup of a project with a board: creating it in an organization, and its lanes and fields anywhere. Not needed without a board |
| `workflow` | start, and pushing what setup wrote: going from the template's main to its newest release may change files in `.github/workflows/`, and GitHub refuses that push without it |
| `admin:org` | registering or deleting an organization secret or variable (`gh secret set <NAME> --org <org>`, `gh variable set <NAME> --org <org>`); without it GitHub answers 403 |
| `read:packages` | pulling a private image from GHCR ([`SECURITY.md` § Running the GHCR image locally](../../SECURITY.md#running-the-ghcr-image-locally)) |

What the orchestrator's GitHub App may do is a separate list, in
[`SECURITY.md` § GitHub App](../../SECURITY.md#github-app).

### A repository created by hand

**Use this template** on the template repository creates a repository of your own with the
template's files. Keep its hash algorithm on SHA-1, the default: the template does not work with
SHA-256, and GitHub can't change the algorithm later. The start command with `-Resume` finishes
it. Run it in a clone of the template with the repository's own name and owner, and an empty
folder or your clone of it:

```bash
pwsh -NoProfile -File .github/orchestrator/start.ps1 -Name <name> [-Owner <org>] -Path <folder> -Resume
```

It clones the repository when the folder is empty and runs every step after the creation (§ Set
up the orchestrator). To do the same by hand instead, clone it, then:

1. **Install the App.** The orchestrator's GitHub App must be installed on the repository
   ([`SECURITY.md` § GitHub App](../../SECURITY.md#github-app)). The hand-run Commands below run
   on your own `gh` login.
2. **Add what it cannot read yet.** The secrets `GH_APP_PRIVATE_KEY` and
   `CLAUDE_CODE_OAUTH_TOKEN` and the variable `GH_APP_CLIENT_ID` are needed; add each
   to the repository (Settings → Secrets and variables → Actions) only when the repository
   cannot already read it from its organization. Where they live, how a new repository is
   included and how one is replaced: [`SECURITY.md` § Secrets](../../SECURITY.md#secrets). A
   project with a board on a personal account needs one more secret (§ A board on a personal
   account).
3. **Run `pwsh -NoProfile -File .github/orchestrator/setup.ps1`** on your own `gh` login. It asks
   nothing and needs no file of settings. Add `-Board <owner>/<number>` to use an existing GitHub
   Project (v2) of the same owner as it is; without it setup uses the board the repository's
   Actions variables name. When they name none, the owner's account type decides: in an
   organization it creates one titled with the repository's name under that owner, and records its
   number and owner in those variables at once, so a second run uses it; on a personal account it
   leaves out the board, its fields and their IDs, says so in one line and does the rest. When it
   cannot read the variables or the type it stops before any change, and when a variable of the
   board is not saved, or a stale one cannot be listed or deleted, it stops and prints the command
   that finishes the job. On either
   board, named or created, it adds
   the lanes `Backlog`, `Implementing`, `Review` and `Shipped` that the **Status** field lacks. It
   keeps every other option of that field, and creates any missing Estimate and Priority fields. It
   writes the IDs to the repository's Actions variables, then deletes each of the repository's own
   board variables the board has no value for (such as a missing `P4` option's), naming each one;
   organization variables and all others are left alone. It provisions the labels (the `agent:*` /
   `human:*` ones from `$StateLabels`, with their colour and description) and deletes every other
   label but Dependabot's own (`dependencies` and the labels on Dependabot's pull requests), naming
   each one it deletes, and sets `KANBAN_RUNNER_PROFILE=hosted`. In a repository created from the
   template it also makes the copy the project's own, once. It gives every file the template
   provides the content of the template's newest release, and removes a file that is only on the
   template's unreleased main; a file you added stays. Commit your own changes first: it claims
   nothing while an uncommitted one, or a file git does not track (an ignored one too), would be
   lost, or when a read fails, and names which — run it again then. It names each file before it
   removes it. On top it writes, with the repository's name and description read from GitHub: the
   name, the description and the version `0.1.0` in `pyproject.toml` and the lock file (so the page
   at `/` shows the project's name and version), an MIT `LICENSE` in `<name> contributors`, a
   `README.md` of the project's own, `MERGE_MODE=controlled` in .github/orchestrator.conf, and a
   `.github/CODEOWNERS` written from `GovernancePaths` for your login. A second run, or a run in the template itself, writes none of them;
   `.github/checks/check-codeowners.ps1` fails CI when a governance path has no code owner in that
   file. Commit what it wrote. A login without a scope of § The `gh` login stops it with gh's own
   message, which names the fix.
4. **Run `pwsh -NoProfile -File .github/orchestrator/protect.ps1`** on your own `gh` login
   (repository admin rights) — sets the branch rules and the merge settings. The branch rules
   require a code owner's approving review, so GitHub blocks a pull request that changes a
   governance path, or any other path you gave a code owner, until you approve it; any other one
   needs no review, and the merge mode (§ What merges without you) decides whether it waits. A private repository on GitHub's Free plan has no branch protection: protect
   warns, applies the merge settings and goes on, and the `human:approval` label is the only hold.

---

## How the orchestrator works

**The issue is the interface.** You write issues and comments, from a phone if you like; the
orchestrator does the rest and writes everything it knows — brief, questions, decisions, plan,
attempts — into the issue body.

```mermaid
flowchart LR
    N([issue opened]) --> R([refine → architect → plan])
    R -- open questions --> D([human:decision])
    D -- your comment --> R
    R -- nothing open --> B([agent:backlog])
    R -- split into child issues --> P([agent:split])
    P -- last child closes --> C([closed without a merge: no label, Shipped lane])
    B -- starts automatically --> I([implement → review → ship])
    I -- failed attempt, up to 3 --> I
    I -- approved with small findings, once --> I
    I -- merged --> S([agent:shipped])
    I -- human:approval --> H([held: you approve and merge the PR])
    H -- you approve and merge --> S
    H -- you close it and comment --> I
    I -- 3 attempts failed --> F([agent:failed])
    F -- your comment --> I
```

| When the issue has… | The orchestrator is… | You… |
|---|---|---|
| no label | refining it (starts when the issue is opened) | nothing |
| `human:decision` | waiting on questions listed in the issue, each with a recommended answer (A), two alternatives (B, C) and "other" | reply in a comment: `ok` accepts every recommendation; `1B`, `2C` or `2: your own words` answer one question |
| `agent:backlog` → `agent:implementing` → `agent:reviewing` | building, reviewing and shipping it — `agent:backlog` starts it | nothing; comments you add are passed to the agent |
| `human:approval` (a held PR) | done and green, but the merge mode, a protected file, a new package, a package from another source or a change that is hard to undo keeps it for you (§ What merges without you) — set by ship, replacing `agent:reviewing` | approve and merge the PR — the issue then ships on its own; or comment on the issue or the PR, or review the PR (§ Feedback on a pull request) — a revision round changes the same PR; or close the PR to reject it — the issue goes to `agent:failed` and your next comment starts a new round |
| `agent:failed` | stopped after 3 failed attempts, each listed in the issue's **Attempts** section | fix it hands-on or explain what to change, then comment — any comment (e.g. `retry`) starts a new round of 3 attempts |
| `agent:paused` | waiting for the Claude usage allowance to reset; resumes on its own within 5 hours (checked hourly), no attempt counted | nothing |
| `agent:split` | not building it: the issue was split into child issues, and the children are built instead (§ After a split) | nothing; work on the children |
| `agent:shipped` | done: its pull request merged and the issue closed — `agent:shipped` alone means a merged PR | nothing |
| no `agent:*` or `human:*` label, closed, in the Shipped lane | done without a merge: you closed it by hand (completed, not planned or duplicate), or it was already built and the orchestrator closed it. Its labels are cleared, it moves to Shipped, and one `🤖⏹ Closed without a merge` note gives GitHub's close reason (or the orchestrator's own), who closed it and that no pull request was merged. The hourly check repairs a close the event missed; nothing here starts a run | nothing — reopen it to start again |

- **Your comment is the trigger.** Only comments from the people it acts for count (§ Who the
  orchestrator acts for), and never the orchestrator's own: in a workflow it writes as its GitHub App, a bot, and no bot's
  comment counts; run by hand on your login, its comments start with 🤖 or ·. No @-mention or
  keyword is needed. Edits to
  the issue body do not trigger anything — add a short comment after editing.
- **You never comment twice.** A label moves to you only after the message that says so is
  posted: when GitHub fails that post, the run ends red and the issue keeps its `agent:*`
  label until the recovery pass posts it. And a reply that nothing answered — GitHub failed,
  or the run died, before it was read — is taken up by the recovery pass once the issue has
  been quiet for `StuckAfterMinutes`, at `human:decision`, `human:approval` or `agent:failed`
  alike, up to `MaxReconcile` times, then `agent:failed` with a message. In a rare case a
  message arrives twice; it never stays away.
- **Failures retry themselves.** Test failures, review rejections, approvals that are not proven, red CI (with its log) and
  refine errors (a questioning that gives no usable answer included) each count as one attempt; the next attempt re-implements with every earlier
  failure in view. After 3 (`MaxRetries` in `lib/Config.ps1`) the issue lands on `agent:failed`.
- **An approval with small findings goes back once.** When the review approves a change and still
  names small faults that belong in the same pull request (`fix_now` in its answer), implement
  fixes them in one extra round and the review runs again. The `🤖 One extra round` comment names
  each one. It happens at most once per pull request and is not a failed attempt; a failure inside
  the round is retried like any other.
- **Labels are the orchestrator's, not yours.** Write issues without labels. Refine sets
  `agent:backlog`, `human:decision` or `agent:split`; ship sets `human:approval`. The label
  set is `$StateLabels` in `lib/Config.ps1`: a new label is a change to that table, held at
  `human:approval`. Setup creates these state labels and deletes every other one — GitHub's
  defaults, an old `planning` — except Dependabot's, which Dependabot keeps applying to its
  own pull requests. The label-set check (`.github/checks/check-label-set.ps1`) fails a
  skill, workflow or script that names any other label. A label you add by hand afterwards
  is yours: nothing removes it, unless you run setup again.
- **A discovered fault is fixed or becomes an issue.** Every item the implementing agent found
  shows its ending first under the pull request's `Issues discovered`: `fixed` (repaired in the
  same pull request), `follow_up` (needs its own build or your choice, so it is opened as an
  issue) or `note` (nothing to do). The review sends a real fault listed as `note` back.
- **No agent opens an issue.** The implementing agent proposes each follow-up in its closing
  note: a title, why it is needed, and whether it waits on you. The review lists the same for a
  larger fault it still finds in a change it approves (`follow_ups` in its answer); a title on both
  lists opens one issue. Once the pull request merges
  (by the workflow or by you), or the issue is closed as already implemented, the orchestrator
  opens each one without labels, ending with `Parent: #N`, and posts one `🤖 Follow-ups opened`
  note on the parent. Plan's child issues are opened the same way. A follow-up that waits on you
  carries a note that makes refine ask you about it, so it stops at `human:decision` and is
  never queued by itself.
- **Ideas come in through intake.** The `intake` skill
  ([`.agents/skills/intake/SKILL.md`](../../.agents/skills/intake/SKILL.md)) challenges an
  idea, researches it, drafts the issue under the template's headings and, on your go, opens
  it over the API with no label — it works in a cloud session too. However an issue is opened
  (intake, the web UI, the API, or plan's child issues), refine gives its body every heading
  of the issue template, `.github/ISSUE_TEMPLATE/issue.md`, in template order, with a
  placeholder under any it could not fill.

### A board on a personal account

A project on a personal account can use a GitHub project that account already has; nothing
creates one. Name it with `-Board <owner>/<number>`: on `start.ps1` for a new project, or on
`setup.ps1` at any time for one that has no board yet. Setup adds only the lanes and fields the
board lacks. Then add the board's own token, which the App's cannot replace:
[`SECURITY.md` § Board token](../../SECURITY.md#board-token) says how it is made and what it
reaches. `start.ps1` names the secret when it is missing.

Without that token, or once GitHub refuses it, every issue still ships by its labels. The log of
each run holds one warning that names the secret to add or renew, and the cards stay where they
are.

### Estimate and priority

Every issue on a board carries two fields, and refine sets both — for an issue opened by
hand, through intake or by plan alike — whenever one is unset or off its scale. Each scale is
written once, in [`lib/Config.ps1`](lib/Config.ps1), and read from there by refine, plan and
setup; nothing else copies the values. Without a board refine still sets the
estimate, kept in the issue alone, and no priority is set.

- **Priority** — `$PriorityScale`: `P1` to `P4`, `P1` the highest. Setup creates the board's
  Priority field with these options; an older option such as `P0` is never offered or set.
- **Estimate** — `$EstimatePoints`: Fibonacci story points. Each row gives a value, what it
  means (from a trivial single-file change to an epic that needs you) and the turn budget the
  implement stage gets for it. Refine records the estimate in the issue's carrier (`estimate`)
  as well as on the board, and plan, implement and review read the carrier — never the board,
  so a failed board read cannot let an epic through. An issue at `DecomposeThreshold` points or more is an epic: plan
  splits it into child issues instead of building it (§ After a split), and refine sizes each
  child in turn.

**What needs you:**
[`human:decision`](../../../../issues?q=is%3Aopen+label%3Ahuman%3Adecision) ·
[held PRs](../../../../issues?q=is%3Aopen+label%3Ahuman%3Aapproval+label%3Aagent%3Areviewing) ·
[`agent:failed`](../../../../issues?q=is%3Aopen+label%3Aagent%3Afailed). To halt, override or roll back
anything, see [`SECURITY.md` § Human Oversight](../../SECURITY.md#human-oversight).

### Feedback on a pull request

Review a held pull request where it lives: what you write on a `feature/<n>-…` pull request is an
owner comment on issue n, routed by the same rules as a comment on the issue (#537).

| On an open `feature/<n>-…` PR, you… | The orchestrator… |
|---|---|
| write a comment in its conversation | routes it as your comment on issue n: on `human:approval` a revision round changes the same PR; on another label it answers as it would on the issue |
| submit a review — **Comment** or **Request changes** — with a body or inline comments | the same, once per review |
| comment on a line of the diff (an inline comment) | reads it in the revision round under its `path:line`, a suggestion block word for word; it is part of its review, which is what starts the round |
| submit an **Approve** review | nothing — merging the PR stays the one approval |

- **The record stays on the issue.** Its acknowledgement, the round and the hold are on issue n;
  the PR gets one line, `· Feedback routed to #n, see the issue.`
- **Ignored:** a closed or merged PR, a Dependabot, `template-update` or fork PR, and any other
  branch than `feature/<n>-…` in this repository; and feedback from a bot, from anyone outside
  § Who the orchestrator acts for, or from the orchestrator itself (🤖/·). Edits, deletions and
  dismissals of comments and reviews start nothing.
- **A review never runs the PR's own workflow with a secret.** GitHub runs a review event on
  the PR's merge ref, so a held PR could change the job it starts. That job, `pr-review-relay`,
  holds no secret and no checkout: it only dispatches the orchestrator (`stage=feedback`) on the
  default branch, which checks the review again over GitHub's API before it routes it. A PR
  conversation comment always runs the default branch's workflow.

### What merges without you

You set once, per project, what merges without you: `MERGE_MODE` in the committed file
.github/orchestrator.conf.

| `MERGE_MODE` | Merges by itself when CI and review pass | Waits for you at `human:approval` |
|---|---|---|
| `manual` | nothing | every pull request |
| `controlled` (the default, also when nothing is set) | changes inside `WritablePaths`: `src/`, `tests/`, `docs/`, `pyproject.toml`, `uv.lock` | the rest, plus `CONTEXT.md`, `.out-of-scope.md` and `docs/adr/`, and what waits in every mode |
| `auto` | everything else | only what waits in every mode |

**What waits in every mode:**

- the fixed list, which sets the agent's own limits: `AGENTS.md`, `CLAUDE.md`, `TEMPLATE.md`,
  `SECURITY.md`, `.mcp.json`, `.claude/`, `.agents/skills/`, `.github/CODEOWNERS`,
  `.github/allowed-web-domains.txt`, `.github/audit-accepted.txt`, .github/orchestrator.conf,
  `.github/workflows/`, `.github/orchestrator/` and `.github/checks/`;
- every path with an owner in the default branch's `.github/CODEOWNERS`. This is your own list:
  add a line for a path you want to see. A catch-all `*` line holds every pull request;
- a new package: any name that neither `pyproject.toml` nor `uv.lock` held before, one that another
  package brings in included. A version bump waits only when it brings in a new one;
- a package that was already there and now comes from another source: its `source` in `uv.lock`
  changes, the host its files are downloaded from in `uv.lock` changes, or its entry in
  `pyproject.toml` gets or changes a direct address (`name @ ...`). A version bump from the same
  source does not wait for this; for a package taken from git or a direct URL the version is part
  of the source, so its bump does wait;
- a changed `[tool.*]` table in `pyproject.toml`, or a `pyproject.toml` or `uv.lock` that cannot be
  parsed;
- a file on the secrets denylist ([`SECURITY.md` § Agent permission model](../../SECURITY.md#agent-permission-model));
- a change the review finds hard to undo (below), an issue you labelled `human:approval`, and a
  pull request whose CI ran locally.

A moved file counts under its old and its new name. The hold comment names each file with its
reason, each new package, each package from another source with its old and new source, and each
tool table.

**To switch**, change one line in .github/orchestrator.conf and merge it to the default branch:

```ini
MERGE_MODE=auto
```

Write the value in lower case with nothing behind it. Any other value counts as `manual`, and so
does a line that is not written as `MERGE_MODE=<value>`, such as `MERGE_MODE: auto`; the hold
comment names it. A project without the file has `controlled`; add the file to choose another
mode. No agent can switch it: the file is on the fixed list, so only you merge a change to it, and
a run reads it from the default branch, never from a pull request. A hand run reads the same file,
and a template update never touches it. A new project starts at `controlled`, whatever the template's own
file says.

- **A switch counts from the next run.** A run keeps the mode of the commit it was started on,
  also when it waited in the queue first. To stop a build that is running, add `human:approval`
  to its issue or cancel the run.
- **A pull request already held stays held.** You merge it; the new mode counts for the next ones.
- **A project from before the modes that moves to `auto`** still has `CONTEXT.md`,
  `.out-of-scope.md` and `docs/adr/` in its `.github/CODEOWNERS`, so they keep waiting. Open an
  issue in the project to remove those three lines.
- **Pull requests the orchestrator did not build** (Dependabot's, the template update's) wait for
  you in every mode.

Whatever the mode, a green pull request merges by itself only when its changes are proven. The
orchestrator decides that, and what is hard to undo, from the lists in the review's checked answer
(`.agents/skills/review/answer.schema.json`), never from the words of its report.

- **Before the review** it gathers what a reviewer cannot see in the diff: every test the change
  removes and every silenced check it adds (`noqa`, `type: ignore`, a skipped test), and which of
  the changed tests under `tests/app/` also pass on the default branch's `src/`. A comparison that
  cannot be made fails the attempt; `OldCodeTestTimeoutSeconds` in `lib/Config.ps1` is its limit.
- **An approval goes back to implement** (`🤖❌ Review Not Proven`, one failed attempt) when an
  acceptance criterion has no proof or is left out, when its only proof is a test that also passes
  on the old code — unless the criterion asks for behaviour to stay the same — or when a listed
  test or check has no reason. The comment names each one.
- **A proven approval with a small finding goes back once** (`🤖 One extra round`, no failed
  attempt) before it is held or merged, and the next approval decides.
- **An approval is held at `human:approval`** when the change is hard to undo: stored data is
  deleted or can no longer be read; something is sent, published or paid outside the project;
  access, sign-in or permissions change; or a feature goes that no criterion asks to remove. The
  hold comment names it beside any protected file.
- **What you decided is not asked twice.** Your comments, your answers, and the requirements and
  criteria of an issue you opened count as your decision. What an agent wrote does not: refine's own
  decisions, the brief, the plan, or an issue the orchestrator opened.

### After a split

An issue estimated at `DecomposeThreshold` story points or more (13, in `lib/Config.ps1`) is too
large to build in one pull request. The plan stage writes a Lean PRD into it and splits it into
child issues, each written under the issue template's headings alone and ending with
`Parent: #N` — no label, estimate or priority: refine sizes each child like any issue. The parent records the child numbers in its carrier
(`children`) and ends at `agent:split`. Its 🤖 comment names every child.

- **A split that looks like a duplicate asks you first.** Before it splits, plan has the open
  issues and `.out-of-scope.md` headings that share the epic's key terms judged against its
  requirements. Shared words alone split as usual; a requirement already covered holds the epic
  at `human:decision` with the overlaps listed and three choices: fold into #N (closed as a
  duplicate of #N), split anyway, or drop (closed as not planned). Your choice is carried out
  on the next run.
- **The parent is never built.** `agent:split` starts no run and has no route to `agent:backlog`.
  The implement queue takes the lowest-numbered `agent:backlog` issue (`Get-NextQueuedIssue`),
  so it takes the children and never the parent.
- **Each child is refined, answered and built on its own.** Answer the questions on the
  child that asks them. A child waiting at `human:decision` holds only itself: its queued
  siblings are built meanwhile.
- **A comment on the parent starts nothing.** It is acknowledged (`· comment noted`). Put
  guidance on the child it concerns.
- **The parent closes by itself.** Once its last child is closed — shipped, or closed by you
  as completed, not planned or duplicate — the recovery pass closes the parent as completed.
  No pull request of its own merged, so it ends like any issue closed without a merge: no
  `agent:*` or `human:*` label, the Shipped lane, and one `🤖⏹ Closed without a merge` note
  whose reason lists each child with how it closed. The pass runs hourly, after every
  implement run and after every closed feature-branch pull request. While any child is open
  the parent is left as it is.

**A parent split before this change** sits at `agent:backlog` with no `children` in its carrier,
and the queue would build it whole. Recognise it by its planned readiness `plan-decomposition`
and its "🤖 Plan — decomposition complete" comment. Close it by hand, or remove its state label.
Nothing migrates it for you.

### Who the orchestrator acts for

It processes an issue, and reads a comment, only when GitHub reports its author's association
with the repository as `OWNER`, `MEMBER` or `COLLABORATOR` (`TrustedAuthors` in `lib/Config.ps1`,
matched again by the `orchestrator.yml` gates), or when its author is the orchestrator's own GitHub
App. Everyone else — `CONTRIBUTOR` or `NONE`, and any other bot — is never processed (#312).
GitHub reports the association the public sees: an organization member whose membership is
private reads as `CONTRIBUTOR`, even the organization's owner. That is why `start.ps1` makes the
person who starts a project in an organization a direct collaborator.

**A second person** needs one of these before their issues and comments are processed: be a direct
collaborator of the repository with write access (Settings → Collaborators, or
`gh api --method PUT repos/<owner>/<name>/collaborators/<login> -f permission=write`), or make
their membership of the organization public. Write access through a team or the organization's
base role alone is not enough.

### Commands

Nothing needs a command day to day. These are for setup, backfill and local runs; what each
script is for is in the Module Map of [`TEMPLATE.md`](../../TEMPLATE.md#module-map). Run one with
`pwsh -NoProfile -File .github/orchestrator/<name>.ps1`:

```bash
start.ps1 -Name <name> [-Owner <owner>] [-Board <owner>/<number>] -Path <folder>  # a new project from the template: create, clone, setup, push, protect; in an organization also owner access; on the board -Board names, or else a new one in an organization and none on your own account
setup.ps1 [-Board <owner>/<number>]    # once, after creating the repository; again to change the board
orchestrator.ps1 refine [-Issue N]     # one issue, or every issue with no agent:* label
orchestrator.ps1 implement [-Issue N]  # one issue in this terminal; without -Issue, pick one an implement run may start from
orchestrator.ps1 retry -Issue N        # same as commenting on a failed issue
orchestrator.ps1 reconcile [-WhatIf]   # -WhatIf previews
protect.ps1                            # once, after setup
update.ps1                             # take a newer template as a pull request (also weekly)
test.ps1                               # no arguments
audit.ps1                              # no arguments; the dependency audit, as CI's audit job runs it
```

`start.ps1`, `setup.ps1`, `protect.ps1` and `update.ps1` act on the repository they belong to, or
the one `-Root` names, from any folder. `orchestrator.ps1` acts on the repository of the folder you
run it in, and reads its board and the App's slug from that repository's Actions variables (§ Where
a setting lives); when it cannot read them it stops. `GITHUB_REPOSITORY`, when set, wins for all of them.

The cloud backfill — refine every open issue with no `agent:*` label, on GitHub, then walk
away — is one command:

```bash
gh workflow run orchestrator.yml --field stage=refine --field issue_number=0
```

Actions → **Orchestrator** → **Run workflow** runs one stage — `refine` (issue `0` = backfill),
`implement` or `ship` — as a manual override.

### Take a newer template

The template owns the orchestrator, its skills, checks and workflows, `AGENTS.md`,
`TEMPLATE.md`, the Dev Container and the tests of all of them; a project takes them from a newer template, never
edits them. The list of those paths is written once, in the template-update Command, which
takes them. It takes the list of the template version it fetches, read from that version's
copy of the Command as data and never run, so a path the template newly owns arrives in the
same pull request as the checks that need it; when that list cannot be read, the run stops
with no push. The update that first brings this behaviour still runs on your older list.

A template-owned folder is mirrored: a file your copy of it holds that the template no longer
has is deleted on the branch and listed as deleted. The same copy of the Command also lists
the project files the template has retired (`$TemplateRetiredPaths`); the ones still in your
project are listed in the pull request for you to delete. The Command never deletes a file you
own, and a retired file alone opens no pull request. Both arrive one update late: the update
that first brings them runs on your older Command, so the next run deletes and lists.

```bash
pwsh -NoProfile -File .github/orchestrator/update.ps1
```

`.github/workflows/template-update.yml` runs the same Command weekly, and by hand from the
Actions tab, signed in as the orchestrator's GitHub App with a token limited to the project, so
the template must be a public repository: it fetches the template with no credential. It reads the
template's address from GitHub and builds the
branch `template-update` from your default branch, with the template-owned paths checked out
from the template version it takes, in one commit titled
`chore(template): take <name> <version> at <sha>`. In the same commit it writes the template record, .github/template-record.json: the commit taken and the blob id of every
template-owned file there. The full test run compares a change with it, and runs the template's
Pester tests only when the change touches a template file that differs from it
([`tests/README.md` § When Pester runs](../../tests/README.md#when-pester-runs)). Every
project holds a record from setup on: setup's claim writes the first one, naming the
commit of the release the project starts from (the template's default-branch head when there is
none) with the blob ids of the template-owned files there. The Command renews it only when template-owned files change, so no
pull request carries a record alone.

**Versions.** A project takes only the template's versions, never its unfinished main. A
version is a published GitHub Release with a tag `v<major>.<minor>.<patch>` (no suffix such as
`-rc1`). A draft, a pre-release and a tag without a release are no versions. The Command reads
the releases over REST, lists the template's tags with no credential, never storing them in your
project, and takes the highest version on the template's main whose commit has a passing push run of its CI workflow (asked
per commit from the workflow-runs API); a red version falls back to the next lower one.
Versions compare part by part as numbers, so `v0.10.0` is newer than `v0.9.0`. A project is
never moved back: when its template record names that version's commit or one after it — a
project copied from a newer main — the Command changes nothing and says it is already at or
past the version. A project without a usable record takes the version. When no version
qualifies, it changes nothing, says so and exits 0. The pull request links the notes of the
release it takes and the list of all releases, for a project that skipped some.

**Releasing a version** (in the template). Publish a GitHub Release on a green commit of main:
**Releases** → **Draft a new release**, type the new tag `v<major>.<minor>.<patch>`, choose the
commit as its target, write a title and notes, and **Publish release**, which also makes the
tag. The notes say in plain words what is new for someone who uses the template. GitHub Releases
is the only changelog.

**Choosing a version.** Which version to take is your project's choice; the newest is the
advised one.

- *The newest*: the weekly run does it, as does a run that names no version — by hand
  `pwsh -NoProfile -File .github/orchestrator/update.ps1`, or **Run workflow** on *Take a newer
  template* in the Actions tab with the `version` field left empty.
- *Another version*: name it — `pwsh -NoProfile -File .github/orchestrator/update.ps1 -Version v0.1.0`,
  or the same tag in the `version` field. It is taken as named, also when it is older than
  what the project holds; the pull request then says that it moves the project back, and from
  which template commit. When it has no published release, its commit is not on the template's
  main, or that commit has no passing CI push run, the run fails saying which, and changes nothing — it never takes
  another version instead. So it does when the open `template-update` pull request carries a
  person's commit: merge or close it, then run again.
- The next weekly run offers the newest version again: it rebuilds an open pull request that
  carries only the Command's own commits.

**The first record.** A project set up before setup wrote the record has none. Its first
update after this rule arrived is made by its older copy of the Command, which writes no
record, so that pull request and every one after it would still run the full Pester run. Write the record on that branch, for the template commit it took,
and it merges with the update:

```bash
git switch template-update
pwsh -NoProfile -File .github/orchestrator/update.ps1 -RecordOnly
git add .github/template-record.json
git commit -m "chore(template): record the template commit taken"
git push
```

`-RecordOnly` reads the commit from the branch's `chore(template): take <name> [<version>] at <sha>` commit,
fetches the template and writes the record of that commit, with nothing else changed; it stops
without writing when the branch carries no such commit or the template's default branch does
not hold it. Your commit on the branch means a later run leaves the branch alone; merge it.

When they changed it opens one pull request, or updates
the open one: a branch that holds only its own commit is rebuilt; a branch you added a commit
to is left alone, and the pull request gets one line saying a newer template exists. When
nothing changed, and in a repository not created from a template (the template itself), it
does nothing. The pull request belongs to no issue and gets no label, so the orchestrator
leaves it alone; merge it once the required checks are green. The pull request body lists the
template-owned paths that changed.

When the version taken protects a path (`GovernancePaths`) that has no code owner in your
`.github/CODEOWNERS`, the update adds a line for it at the end of that file, naming the owner
the file gives for `.github/CODEOWNERS` itself, and the pull request lists each line added. When
the file gives no owner for itself, nothing is added and `check-codeowners.ps1` names the path.

Everything else stays the project's own, and those lines are all the update adds to it: its `README.md`, `CONTEXT.md`,
`.github/allowed-web-domains.txt`, .github/orchestrator.conf, `.github/CODEOWNERS`,
`pyproject.toml`, `uv.lock`, `src/`,
`tests/app/` and the rest. The one map of the template-owned files is `TEMPLATE.md`, which
arrives with the update like any template-owned file; `CONTEXT.md` is your own map, and the
Command never writes it. When your `CONTEXT.md` still holds template rows (from before
`TEMPLATE.md` held them), the pull request lists each under its heading for removal (a row is recognised when its first
cell, or a constraint's bold lead, also appears under the same heading in `TEMPLATE.md`): remove
them with a commit on its branch; a branch that carries your commit is not rebuilt. When your
`CONTEXT.md` is over its word budget, the pull request also says the context-budget check fails
until you do.

### Where a setting lives

Every setting a project may change has one home. Everything else in the orchestrator is the
template's own (`lib/Config.ps1`, `lib/EngineConfig.ps1`) and is not edited in a project.

| Setting | Where | Default | How to change it |
|---|---|---|---|
| `PORT`, `LOG_PROFILE`, `LOG_SEPARATOR_WIDTH`, `LOG_LINE_WIDTH`, `LOG_DIR` — the application's settings | `src/config.py` | the value written there | edit the default there; on one machine or container, set an environment variable of the same name |
| `MERGE_MODE` — what merges without you (§ What merges without you) | .github/orchestrator.conf, committed | `controlled` | change the line and merge it to the default branch |
| The board: `KANBAN_PROJECT_NUMBER`, `KANBAN_PROJECT_OWNER` and the ids of its fields and options | Actions variables of the repository, written by setup | a new board in an organization, none on a personal account | `setup.ps1 -Board <owner>/<number>` |
| `TEST_TIMEOUT_MINUTES` — the minutes the CI `test` step may run | Actions variable | the number written in `.github/workflows/ci.yml`, sized for the template's own suite | `gh variable set TEST_TIMEOUT_MINUTES --body <n>`, when the project's tests outgrow it; no Command writes it |
| `KANBAN_RUNNER_PROFILE` — where the refine and implement jobs run: `hosted` (`ubuntu-latest`) or `self-hosted` | Actions variable | `hosted`, which every run of setup sets again | `gh variable set KANBAN_RUNNER_PROFILE --body self-hosted`, after the conditions below |
| `GH_APP_CLIENT_ID` — the orchestrator's GitHub App | Actions variable, of the repository or its organization | none; it is required | [`SECURITY.md` § Secrets](../../SECURITY.md#secrets) |
| `GH_APP_SLUG` — the same App by its slug, read only when you run the orchestrator by hand | Actions variable, of the repository or its organization | none; it is optional | `gh variable set GH_APP_SLUG --body <slug>` ([`SECURITY.md` § GitHub App](../../SECURITY.md#github-app)) |
| Secrets | `.env` on your machine, Actions secrets on GitHub; never a committed file or a variable | none | [`SECURITY.md` § Secrets](../../SECURITY.md#secrets) |

`.env` holds only secrets: a board, `GH_APP_SLUG` or any other orchestrator setting left in one is
ignored.

**A self-hosted runner** is one you register with the label `gha-project`, with `uv`, `claude`,
`git`, `gh` and `pwsh` installed. Dispatching the backfill does not start it. While the repository
is public, do not switch to self-hosted — a self-hosted runner on a public repo allows fork pull
request workflows to execute code on your machine.

---

## Files

Every project carries the same six stages, each a skill in `.agents/skills/` and a stage file
in `.github/orchestrator/stages/`. A person invokes the skills interactively in this order, or
the orchestrator runs the stage files unattended. Each stage prevents a class of agent failure:

| Stage | Prevents |
|---|---|
| refine | Implementing before language and boundaries are agreed |
| architect | Changes with an unknown blast radius, and new logic landing in a file that does not own it |
| plan | Coding without acceptance criteria, or re-proposing rejected ideas |
| implement | Untested code and shallow module design (method: TDD) |
| review | Regressions and principle violations reaching the merge |
| ship | Security gaps, supply-chain risk, lost architectural decisions |

Every file of the orchestrator — its stages, library, engine adapter, Commands, workflows,
checks and skills — is mapped once, with what it is for and its entry points, in the Module Map
of [`TEMPLATE.md`](../../TEMPLATE.md#module-map). Read it there; this guide repeats none of it.
In a project, § Take a newer template brings the template's changes to that map across;
the project's own files are mapped in [`CONTEXT.md`](../../CONTEXT.md#module-map).
