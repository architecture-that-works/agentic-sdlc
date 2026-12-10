# agentic-sdlc

## Purpose

Python template for a fully agentic software development life cycle. Your idea's in, merged Pull Requests out. AI Engineering project scaffold.

A GitHub template repository: a Python 3.14 + UV project scaffold with typed config, structured logging, test
parity, GitHub Actions CI, and an agentic orchestrator that takes a GitHub issue from idea to merged
PR. This page explains the six stages an issue goes through, then walks you from the template to a
first issue the orchestrator has picked up.

## How it works

You write an issue with no label. The orchestrator takes it through six stages, in order, and
writes what it knows into the issue body. It stops for you in only two places: `human:decision`
when it has a question, and `human:approval` when a finished pull request needs your merge.
Labels, the board lanes and the flowchart are in
[the orchestrator guide](.github/orchestrator/README.md) § How the orchestrator works. Each stage
is a skill in `.agents/skills/` and a stage file in `.github/orchestrator/stages/`.

### 1. Refine

Starts when you open the issue. It reads the issue and settles its language, boundaries and
open questions. **Writes:** the Agent Brief (problem, interfaces, constraints, out of scope) and
the Decisions section into the issue body, and adds the issue to the board in Backlog.
**Waits:** when a question is open, it lists each one with a recommended answer and labels the
issue `human:decision`. Reply in a plain comment: `ok` accepts every recommendation, `1B` picks
an option, `2: own words` gives your own answer. Your reply starts refine again. When nothing is
open, the flow goes straight on to architect.

### 2. Architect

Measures the blast radius of the change across `src/`. **Writes:** the Architecture Impact
section (the modules at risk, the safe ones, a recommendation). **Waits:** never.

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

Judges the pull request against the issue: requirements, constraints, tests. **Writes:** its
verdict on the issue, as a 🤖✅ Review Approved or 🤖❌ Review Rejected comment. A rejection counts as a failed attempt and goes back to
implement. **Waits:** never.

### 6. Ship

Waits for CI on the pull request, then squash-merges it and closes the issue as
`agent:shipped`. **Waits:** when the change touches a governance file or a path outside what the
agent may merge alone, ship holds the green pull request, labels the issue `human:approval`
and posts a 🤖⏸ comment naming the files. You then do one of three things: merge the pull request,
and the issue ships; comment on the issue, and a revision round changes that same pull request;
or close the pull request to reject it, and the issue goes to `agent:failed`, where your next
comment starts a new round.

## Set it up

Six steps take you from the template to a first issue. A secret's value is always typed at a
prompt, never put on a command line.

### Step 1 — Install the tools and sign in

- [uv](https://docs.astral.sh/uv/).
- PowerShell 7+ with [Pester 5](https://pester.dev) for the orchestrator's tests:
  `Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser -Force`.
- The GitHub CLI, [`gh`](https://cli.github.com/).
- The Claude Code CLI, [`claude`](https://code.claude.com/docs/en/setup), which makes the second
  token in step 3.

Sign in to GitHub and add the board scope:

```bash
gh auth login
gh auth refresh -s project
```

Which `gh` scope each later step needs, and why, is listed once in
[the orchestrator guide](.github/orchestrator/README.md) § The `gh` login.

### Step 2 — Start the project

In a clone of this template, run:

```bash
pwsh -NoProfile -File .github/orchestrator/start.ps1 -Name <name> -Description <text> -Path <folder>
```

It creates `<your login>/<name>` from the template, clones it into `<folder>`, runs setup,
pushes the commit setup wrote and protects the default branch. Add `-Owner <org>` to create the
repository in an organization, and `-Private` for a private one. It stops before creating
anything when the name is taken. When a later step fails, it prints the same command with
`-Resume`, which finishes the job.

It ends with one line for each secret the new repository cannot read yet:
`Add the Actions secret <NAME> to <owner>/<name> — SECURITY.md § Secrets`. Steps 3 to 5 resolve
those lines. For a repository you created with **Use this template** on GitHub, follow the
guide's § A repository created by hand instead.

Setup makes the copy the project's own, with the name and description read from GitHub:
`pyproject.toml`, an MIT `LICENSE`, a `README.md` of its own and a code-owners file. Taking a
newer template (the guide's § Take a newer template) never overwrites them.

### Step 3 — Make the two tokens

Where a secret lives decides which `GH_TOKEN` to make. An organization holds it once for all its
repositories. A repository on a user account, or a private repository on GitHub Free, holds its
own copy. See [`SECURITY.md`](SECURITY.md) § Secrets.

- **`GH_TOKEN`, organization:** a fine-grained token. GitHub → Settings → Developer settings →
  Personal access tokens → Fine-grained tokens. Set **Resource owner** to the organization,
  **Repository access** to all repositories, and the permissions listed in
  [`SECURITY.md`](SECURITY.md) § GH_TOKEN.
- **`GH_TOKEN`, user account:** a classic token. GitHub → Settings → Developer settings →
  Personal access tokens → Tokens (classic). Tick exactly the scopes listed in
  [`SECURITY.md`](SECURITY.md) § GH_TOKEN, and set an expiry.
- **`CLAUDE_CODE_OAUTH_TOKEN`:** run `claude setup-token` and approve in the browser. It prints
  a one-year token once and saves it nowhere, so keep the terminal open for step 4.

### Step 4 — Register them

Run one command per secret. Leave out `--body`: `gh` then asks for the value, and you paste it at
the prompt.

- **In an organization** (shared with all its repositories):

  ```bash
  gh secret set GH_TOKEN --org <org> --visibility all
  gh secret set CLAUDE_CODE_OAUTH_TOKEN --org <org> --visibility all
  ```

  This needs one more scope on your `gh` login (the guide's § The `gh` login); without it
  GitHub answers 403. Add it first with `gh auth refresh -s admin:org`.
- **In the repository:**

  ```bash
  gh secret set GH_TOKEN --repo <owner>/<name>
  gh secret set CLAUDE_CODE_OAUTH_TOKEN --repo <owner>/<name>
  ```

When both hold a secret of the same name, the repository's wins. In GitHub's words: "If a
secret with the same name exists at multiple levels, the secret at the lowest level takes
precedence." To move a secret from a repository to its organization, see
[`SECURITY.md`](SECURITY.md) § Secrets › How a secret moves from a repository to an organization.

### Step 5 — List what the repository can read

These are the two reads `start.ps1` makes. Together they must name both `GH_TOKEN` and
`CLAUDE_CODE_OAUTH_TOKEN`:

```bash
gh api --paginate repos/<owner>/<name>/actions/secrets --jq '.secrets[].name'
gh api --paginate repos/<owner>/<name>/actions/organization-secrets --jq '.secrets[].name'
```

The first lists the repository's own secrets, the second the organization secrets shared with
it. GitHub never shows a value, only the names.

### Step 6 — Check it with a first issue

Open an issue in the new repository, with no label. One issue tests both secrets and the
board: its run signs in with `GH_TOKEN`, first asks Claude whether it answers, and puts the
issue on the board. Find the run under **Actions → Orchestrator**, named `refine #<n> <title>`.

- **It works:** the run is green. The issue body holds the Agent Brief and the sections after
  it, the issue is in **Backlog** on the board, and it is labelled `agent:backlog` or
  `human:decision`.
- **`CLAUDE_CODE_OAUTH_TOKEN` is missing or refused:** the run is red. Its log shows
  `Verifying claude authentication...` followed by `claude authentication or execution failed:`
  and the CLI's output. The issue gets no label and nothing is written to it. Make the token
  again (step 3) and register it (step 4).
- **`GH_TOKEN` is missing or refused:** the run is red and stops at the checkout or at the first
  `gh` call, before anything is written to the issue. Check step 5, then the token's
  permissions.

After a fix, refine the same issue again with
`gh workflow run orchestrator.yml --field stage=refine --field issue_number=<n>`, or open a new
one.

### Then

In the new clone, `uv sync` and `pwsh -NoProfile -File .github/orchestrator/test.ps1` run every
test (pytest, then Pester). To check the hello-world server:
`docker build -t app:dev . && docker run --rm -p 8000:8000 app:dev`, then open
`http://localhost:8000` (project page) and `curl http://localhost:8000/healthz` (`ok`). Replace
`HelloHandler` in `src/main.py` with your first feature.

## Documents

The orchestrator's files are mapped once, in the Module Map of [`CONTEXT.md`](CONTEXT.md).

| Document | Holds |
|---|---|
| [`CONTEXT.md`](CONTEXT.md) | Glossary, Module Map, architectural constraints — what the project *is* |
| [`AGENTS.md`](AGENTS.md) | Standing instructions and skill index for AI agents |
| [`SECURITY.md`](SECURITY.md) | Secrets, token permissions, accepted risks, and how to halt, override or roll back the agents |
| [`ISSUES.md`](ISSUES.md) | Issue format, estimate and priority scales, local backlog |
| [`docs/adr/`](docs/adr/ADR-000-template-architecture-decision.md) | This project's own Architecture Decision Records — ADR-000 is the blank form; your ADRs start at ADR-001 |
| [`.github/orchestrator/README.md`](.github/orchestrator/README.md) | The orchestrator guide: setup details, labels, Commands, runner profile — every project carries it |
| [`tests/README.md`](tests/README.md) | Tests follow behaviour, not files; the map of what is tested where and how |
| [`.agents/skills/README.md`](.agents/skills/README.md) | What a skill is and how one is loaded; the full skill index is in [`AGENTS.md`](AGENTS.md) |
| `src/` | Application code: `src/main.py`, `src/config.py`, `src/utils/` (generic `m_*.py` modules) |

## Status

A working template, used to build itself: each change is an issue taken from idea to merged PR by its own orchestrator.
