# agentic-sdlc

![The agentic-sdlc board in motion: the orchestrator's bot, agent-that-works, carries issue #543 from Backlog (agent:refining) through Implementing and Review to Shipped, changing its label in each lane.](.github/assets/board.gif)

**[Use this template](../../generate) · [How it works](#how-it-works) · [What's in the box](#whats-in-the-box) · [How it's built](#how-its-built) · [Set it up](#set-it-up) · [Documents](#documents)**

A GitHub template repository and a working template: a Python 3.14 + UV project scaffold with typed config, structured logging, test parity, GitHub Actions CI, and an agentic orchestrator that takes a GitHub issue from idea to merged pull request.

It is built with itself: its own orchestrator takes its issues to merged pull requests, as [the closed issues labelled `agent:shipped`](../../issues?q=is%3Aissue+is%3Aclosed+label%3Aagent%3Ashipped) show.

## How it works

You write an issue with no label. The orchestrator takes it through six stages, in order, and
writes what it knows into the issue body. It stops for you in only three places: `human:decision`
when it has a question, `agent:failed` after three failed attempts, and `human:approval` when a
finished pull request needs your merge.
Labels, the board lanes and the label chart are in
[the orchestrator guide](.github/orchestrator/README.md) § How the orchestrator works. Each stage
is a skill in `.agents/skills/` and a stage file in `.github/orchestrator/stages/`.

![An issue moves left to right across the board. You open it on a laptop or a phone, in GitHub or Claude. The agent refines, builds, reviews and ships it by itself. It stops for you when questions are open, after three failed tries, when protected files are touched, or when a change is hard to undo.](.github/assets/issue-flow.svg)

## What's in the box

| Capability | What it does | Where |
|------------|--------------|-------|
| Issue-driven pipeline | An unlabelled issue goes through six stages to a merged PR with no keystrokes on the happy path | [`.github/workflows/orchestrator.yml`](.github/workflows/orchestrator.yml) |
| You act only where needed | `human:decision` for questions, `human:approval` for what your merge mode keeps for you, and a build waits for the issues it is blocked by; one state table | [`.github/orchestrator/lib/Config.ps1`](.github/orchestrator/lib/Config.ps1) |
| Self-recovery | Retries with every earlier failure in view, the red CI log fed back, a failed CI job re-run once, usage-limit pause and hourly resume, a build that outlasts its one-hour sign-in saved and restarted, stuck-state repair | [`.github/orchestrator/lib/Reconcile.ps1`](.github/orchestrator/lib/Reconcile.ps1) |
| Governance by path | One setting for what merges without you (`manual`, `controlled` or `auto`), a merge hold for protected files in every mode, code owners, App-only sign-in, secrets masked in comments | [`SECURITY.md`](SECURITY.md) |
| Blocking gates | ruff, pyright, pip-audit, coverage floors for pytest and Pester, the repository checks, secret scanning with push protection, SHA-pinned actions, Dependabot | [`.github/workflows/ci.yml`](.github/workflows/ci.yml) |
| Agent context | A routing `AGENTS.md`, constraints and a Module Map in `TEMPLATE.md`, a read-the-map-first protocol | [`AGENTS.md`](AGENTS.md) |
| Skills | A skill per stage, plus intake and diagnosis, each with SKILL, REFERENCE and EXAMPLES, stage answers checked against a schema | [`.agents/skills/`](.agents/skills/) |
| Stage evals | The refine, implement, review and commit-message instructions run on a real model against stored cases, only when a file they read changes | [`tests/evals/`](tests/evals/) |
| Ideas from your phone | Intake challenges, researches and opens the issue on your go | [`.agents/skills/intake/SKILL.md`](.agents/skills/intake/SKILL.md) |
| Template updates | A weekly pull request brings a project the newest released template version and leaves its own files alone, except that it adds a code owner for each newly protected path | [`.github/orchestrator/update.ps1`](.github/orchestrator/update.ps1) |
| Reproducible setup | uv lock, Python 3.14 pin, Dev Container, two-stage Docker image | [`pyproject.toml`](pyproject.toml) |

Left out on purpose: a generated codebase map, because the [Module Map](TEMPLATE.md#module-map) is the
one map, and everything in [`.out-of-scope.md`](.out-of-scope.md).

## How it's built

- Decisions are pure functions; I/O stays at thin edges: [`.agents/skills/implement/REFERENCE.md`](.agents/skills/implement/REFERENCE.md#coding-principles) § Coding Principles.
- Tests follow behaviour: a journey per path an issue takes, a table per decision: [`tests/README.md`](tests/README.md).
- One definition, fix at the root, standard library first: [`TEMPLATE.md`](TEMPLATE.md#architectural-constraints) § Architectural Constraints.
- One state table drives every label, lane and run: [`.github/orchestrator/lib/Config.ps1`](.github/orchestrator/lib/Config.ps1).
- What is left out on purpose, and why: [`.out-of-scope.md`](.out-of-scope.md).

## The six stages

### 1. Refine

Starts when you open the issue. It reads the issue and settles its language, boundaries and open
questions. **Writes:** the Agent Brief (problem, interfaces, constraints, out of scope) and the
Decisions section into the issue body, and adds the issue to the board, if there is one, in
Backlog. **Waits:** when a question is open, it lists each one with a recommended answer and labels
the issue `human:decision`. Reply in a plain comment: `ok` accepts every recommendation, `1B` picks
an option, `2: own words` gives your own answer. Your reply starts refine again. When nothing is
open, the flow goes straight on to architect.

### 2. Architect

Measures the blast radius of the change across `src/` and decides where its new logic lives,
reading the whole repository. **Writes:** the Architecture Impact section (the modules at risk,
the safe ones, a recommendation; for each piece of new logic its Module Map row, file and the
functions to reuse; any file the change would give a second purpose). What could not be
worked out reads `unknown`, never `none`. **Waits:** never.

### 3. Plan

Turns the brief into numbered steps and the files they touch. A large issue (an epic) is split
into child issues. **Writes:** the Implementation Plan section, and a 🤖 Proposal comment when
the plan touches files outside the paths the agent may merge on its own. **Waits:** never. The
issue gets `agent:backlog`, and implementation starts by itself.

### 4. Implement

Builds the change on a branch `feature/<n>-<slug>` by Red-Green-Refactor and runs the tests.
**Writes:** the pull request, a 🤖 Implementation comment, and one entry per attempt in the
Attempts section. A failed attempt is retried with every earlier failure in view; after 3
attempts the issue is labelled `agent:failed` and waits for your comment.

### 5. Review

Judges the pull request against the issue: requirements, constraints, tests. An approval counts
only when every acceptance criterion is proven and every removed test or silenced check has a
reason; a new test that also passes on the old code proves nothing. **Writes:** its verdict on
the issue, as a 🤖✅ Review Approved, 🤖❌ Review Rejected or 🤖❌ Review Not Proven comment. The last
two count as a failed attempt and go back to implement. An approval that still finds small faults
goes back once as well, with a 🤖 One extra round comment; that is not a failed attempt. A larger
fault becomes its own issue after the merge. **Waits:** never.

### 6. Ship

Waits for CI on the pull request, then squash-merges it and closes the issue as
`agent:shipped`. **Waits:** when your merge mode (`MERGE_MODE`: `manual`, `controlled` or `auto`,
[what merges without you](.github/orchestrator/README.md#what-merges-without-you)) keeps the change
for you, or it touches a protected file or adds a package or takes one from another source, or the review found something in it that is hard to undo and that you did
not decide (stored data deleted, something sent or paid, access changed, a feature removed), ship
holds the green pull request, labels the issue `human:approval` and posts a 🤖⏸ comment naming
the files and the changes. You then do one of three things: merge the pull request,
and the issue ships; comment on the issue, and a revision round changes that same pull request;
or close the pull request to reject it, and the issue goes to `agent:failed`, where your next
comment starts a new round.

## Set it up

### Choose where it lives

**Recommended: a public repository in an organization.** A free organization with you as its only
member is enough. A personal account works too. Both sign in through a GitHub App of their own.

| | Organization (recommended) | Personal account |
|---|---|---|
| GitHub App | Made once, for all its repositories | Made once, for all your repositories |
| Secrets | Stored once and shared; a private repository on GitHub Free needs its own | Stored in each repository |
| Board | Made by setup and kept up to date by the App | Optional: one you already have, with a personal token that reaches all your private repositories. Without it, labels show the progress |

| | Public | Private |
|---|---|---|
| Build minutes | [Free on standard runners](https://docs.github.com/en/billing/concepts/product-billing/github-actions) | GitHub Free [includes $12 a month](https://docs.github.com/en/billing/concepts/product-billing/github-actions) for the whole account, about 2,000 minutes at $0.006 each. An issue takes roughly an hour of job minutes (measured in this template), and the hourly recovery check uses at least one billed minute a run: about 720 a month even with no issue open |
| Branch protection | Included | Needs [GitHub Pro (personal account) or Team (organization)](https://docs.github.com/en/get-started/learning-about-github/githubs-plans); without it, only the `human:approval` label holds a merge |
| Secret scanning | Included | [Not included](https://docs.github.com/en/code-security/secret-scanning/introduction/about-secret-scanning) |
| Who can read it | Everyone, with the issues and the agent's comments. Only the owner, public organization members and collaborators can start the agent | You and the people you give access; in an organization, also the members its settings let in |

More in `SECURITY.md`: [the GitHub App](SECURITY.md#github-app), [the secrets](SECURITY.md#secrets)
and [private repositories](SECURITY.md#private-repository-on-github-free).

Six steps then take you from the template to a first issue. A secret's value is always typed at a
prompt or read from a file, never put on a command line.

### Step 1 — Install the tools and sign in

- [uv](https://docs.astral.sh/uv/).
- PowerShell 7+ with [Pester 5](https://pester.dev) for the orchestrator's tests:
  `Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser -Force`.
- The GitHub CLI, [`gh`](https://cli.github.com/).
- The Claude Code CLI, [`claude`](https://code.claude.com/docs/en/setup), which makes the Claude
  token in step 3.

Sign in to GitHub and add the workflow scope, and for a project with a board its scope too:

```bash
gh auth login
gh auth refresh -s workflow          # on your own account, without a board
gh auth refresh -s project,workflow  # in an organization, or with a board of your own
```

Which `gh` scope each later step needs, and why, is listed once in
[the orchestrator guide](.github/orchestrator/README.md) § The `gh` login.

### Step 2 — Start the project

In a clone of this template, run:

```bash
pwsh -NoProfile -File .github/orchestrator/start.ps1 -Name <name> [-Owner <org>] -Description <text> -Path <folder>
```

Leave `-Owner` out to start on your own account; give it to start in an organization. The command
creates `<owner>/<name>` from the template, clones it into `<folder>`, runs setup, pushes the
commit setup wrote and protects the default branch. The project starts from the template's newest
release, at version `0.1.0`. Add `-Private` for a private repository; on GitHub's Free plan its
protect step then warns and the start still finishes (`SECURITY.md` § Private repository on GitHub
Free). It stops before creating anything when the owner is another person's account, the name is
taken, or the `.env` of the clone you run it in names a board of another account.
To put a project on your own account on a board you already have, set `KANBAN_PROJECT_NUMBER` and
`KANBAN_PROJECT_OWNER` in that `.env` first; with both empty it has no board.
When a later step fails, it prints the same command with `-Resume`, which finishes the job.

It ends with one line for each secret and variable the new repository cannot read yet:
`Add the Actions secret <NAME> to <owner>/<name> — SECURITY.md § Secrets`, or
`Add the Actions variable <NAME> to <owner>/<name> — SECURITY.md § GitHub App`. Steps 3 to 5
resolve those lines.

You already made the repository with **Use this template** on GitHub? The same command with
`-Resume` finishes it: give its name and owner, and an empty folder or your clone of it. When you
make one there, keep the hash algorithm on SHA-1, the default; the reason and the steps by hand are
in the guide's § A repository created by hand.

Setup makes the copy the project's own, with the name and description read from GitHub:
`pyproject.toml`, an MIT `LICENSE`, a `README.md` of its own and a code-owners file. Taking a
newer template (the guide's § Take a newer template) never overwrites them.

### Step 3 — Make the App and the Claude token

You make both for your personal account, or an owner of the organization makes them for the
organization.

- **The GitHub App:** create it and install it on the account's repositories as
  [`SECURITY.md`](SECURITY.md) § GitHub App says — it starts with a link that fills in GitHub's
  form. Then make its private key (§ GitHub App › Its key), which downloads a `.pem` file, and
  copy its **Client ID** from the settings page for your GitHub App.
- **`CLAUDE_CODE_OAUTH_TOKEN`:** run `claude setup-token` and approve in the browser. It prints
  a one-year token once and saves it nowhere, so keep the terminal open for step 4.

### Step 4 — Register them

Run one command per name. Leave out `--body` for a secret: `gh` then asks for the value, and you
paste it at the prompt; the key is read from its file. Delete the `.pem` file afterwards.

- **In an organization** (shared with all its repositories):

  ```bash
  gh secret set GH_APP_PRIVATE_KEY --org <org> --visibility all < <key>.pem
  gh secret set CLAUDE_CODE_OAUTH_TOKEN --org <org> --visibility all
  gh variable set GH_APP_CLIENT_ID --org <org> --visibility all --body <client-id>
  ```

  This needs one more scope on your `gh` login (the guide's § The `gh` login); without it
  GitHub answers 403. Add it first with `gh auth refresh -s admin:org`.
- **In the repository** (every repository on a personal account, and an organization's private
  repository on GitHub Free):

  ```bash
  gh secret set GH_APP_PRIVATE_KEY --repo <owner>/<name> < <key>.pem
  gh secret set CLAUDE_CODE_OAUTH_TOKEN --repo <owner>/<name>
  gh variable set GH_APP_CLIENT_ID --repo <owner>/<name> --body <client-id>
  ```

A project with a board on a personal account needs one more secret, for the board alone:
[`SECURITY.md`](SECURITY.md) § Board token says how to make it and what it reaches. No other
project needs it.

When both hold a secret of the same name, the repository's wins. In GitHub's words: "If a
secret with the same name exists at multiple levels, the secret at the lowest level takes
precedence." To move a secret from a repository to its organization, see
[`SECURITY.md`](SECURITY.md) § Secrets › How a secret moves from a repository to an organization.

### Step 5 — List what the repository can read

These are the reads `start.ps1` makes. Together the secrets must name both
`GH_APP_PRIVATE_KEY` and `CLAUDE_CODE_OAUTH_TOKEN`, and the variables
`GH_APP_CLIENT_ID`:

```bash
gh api --paginate repos/<owner>/<name>/actions/secrets --jq '.secrets[].name'
gh api --paginate repos/<owner>/<name>/actions/organization-secrets --jq '.secrets[].name'
gh api --paginate repos/<owner>/<name>/actions/variables --jq '.variables[].name'
gh api --paginate repos/<owner>/<name>/actions/organization-variables --jq '.variables[].name'
```

Of each pair, the first lists the repository's own names, the second the organization's shared with
it; on a personal account only the first of each pair applies. GitHub never shows a secret's value,
only its name.

### Step 6 — Check it with a first issue

Open an issue in the new repository, with no label. One issue tests the App and the Claude token:
its run makes the App's token and first asks Claude whether it answers. In a project with a board it
tests the board too, and puts the issue on it. Find the run under **Actions → Orchestrator**, named
`refine #<n> <title>`.

- **It works:** the run is green. The issue body holds the Agent Brief and the sections after
  it, it is labelled `agent:backlog` or `human:decision`, and every comment on it is written by
  the App (`<app-slug>[bot]`). In a project with a board the issue is also in **Backlog** there.
- **`GH_APP_CLIENT_ID` or `GH_APP_PRIVATE_KEY` is missing:** the run is red
  at **Make the App's token for this repository**: `The 'client-id' (or deprecated 'app-id')
  input must be set to a non-empty string`, or the same for `'private-key'`. Check step 5, then
  register the missing one (step 4).
- **The App is not installed on the repository, or the key is not the App's:** the run is red
  at the same step, with GitHub's answer to the token request. Check the installation
  ([`SECURITY.md`](SECURITY.md) § GitHub App › Install it) and the key.
- **`CLAUDE_CODE_OAUTH_TOKEN` is missing or refused:** the run is red. Its log shows
  `Verifying claude authentication...` followed by `claude authentication or execution failed:`
  and the CLI's output. The issue gets no label and nothing is written to it. Make the token
  again (step 3) and register it (step 4).
- **A permission is missing:** the run is red at the checkout or at the first `gh` call, before
  anything is written to the issue. Check the App's permissions.

After a fix, refine the same issue again with
`gh workflow run orchestrator.yml --field stage=refine --field issue_number=<n>`, or open a new
one.

### Then

In the new clone, `uv sync` and `pwsh -NoProfile -File .github/orchestrator/test.ps1` run every
test (pytest, then Pester — in a project only on a template change, `tests/README.md`
§ When Pester runs). To check the hello-world server:
`docker build -t app:dev . && docker run --rm -p 8000:8000 app:dev`, then open
`http://localhost:8000` (project page) and `curl http://localhost:8000/healthz` (`ok`). Replace
`HelloHandler` in `src/main.py` with your first feature.

## Documents

The orchestrator's files are mapped once, in the Module Map of [`TEMPLATE.md`](TEMPLATE.md); a
project's own files, in [`CONTEXT.md`](CONTEXT.md).

| Document | Holds |
|---|---|
| [`TEMPLATE.md`](TEMPLATE.md) | The template's map of itself — glossary, Module Map, Issue-Type Index — and the constraints every project inherits; template-owned |
| [`CONTEXT.md`](CONTEXT.md) | The project's own glossary, Module Map and constraints — what the project *is* |
| [`AGENTS.md`](AGENTS.md) | Standing instructions and skill index for AI agents |
| [`SECURITY.md`](SECURITY.md) | Secrets, the GitHub App and its permissions, accepted risks, and how to halt, override or roll back the agents |
| [`.agents/skills/intake/SKILL.md`](.agents/skills/intake/SKILL.md) | The one way to put an idea in: challenged, researched, drafted under the issue template's headings ([`.github/ISSUE_TEMPLATE/issue.md`](.github/ISSUE_TEMPLATE/issue.md)) and opened on your go; the estimate and priority scales are in the orchestrator guide's [§ Estimate and priority](.github/orchestrator/README.md#estimate-and-priority) |
| [`docs/adr/`](docs/adr/ADR-000-template-architecture-decision.md) | This project's own Architecture Decision Records — ADR-000 is the blank form; your ADRs start at ADR-001 |
| [`.github/orchestrator/README.md`](.github/orchestrator/README.md) | The orchestrator guide: setup details, labels, Commands, runner profile — every project carries it |
| [`tests/README.md`](tests/README.md) | Tests follow behaviour, not files; the map of what is tested where and how |
| [`.agents/skills/README.md`](.agents/skills/README.md) | What a skill is and how one is loaded; the full skill index is in [`AGENTS.md`](AGENTS.md) |
| `src/` | Application code: `src/main.py`, `src/config.py`, `src/utils/` (generic `m_*.py` modules) |
