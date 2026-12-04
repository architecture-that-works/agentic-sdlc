# agentic-sdlc

Python Copier template for a fully agentic software development life cycle. Your idea's in, merged Pull Requests out. AI Engineering project scaffold.

Copier-based Python 3.14 + UV project scaffold with typed config, structured logging, test
parity, GitHub Actions CI, and an agentic orchestrator that takes a GitHub issue from idea to merged
PR — refine → architect → plan → implement → review → ship.

| Document | Holds |
|---|---|
| [`CONTEXT.md`](CONTEXT.md) | Glossary, Module Map, architectural constraints — what the project *is* |
| [`AGENTS.md`](AGENTS.md) | Standing instructions and skill index for AI agents |
| [`SECURITY.md`](SECURITY.md) | Secrets, accepted risks, and how to halt, override or roll back the agents |
| [`ISSUES.md`](ISSUES.md) | Issue format, estimate and priority scales, local backlog |
| [`docs/adr/`](docs/adr/ADR-000-template-architecture-decision.md) | This project's own Architecture Decision Records — ADR-000 is the blank form; your ADRs start at ADR-001 |

---

## Generate a project

Prerequisites: [uv](https://docs.astral.sh/uv/),
PowerShell 7+ with [Pester 5](https://pester.dev) (the orchestrator's tests;
`Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser -Force`), and the GitHub CLI (`gh`).

```bash
uvx copier copy gh:architecture-that-works/agentic-sdlc path/to/new-project
```

Copier prompts for `project_name` and `description`. Then `uv sync` and `pwsh -NoProfile -File .github/orchestrator/test.ps1` (every test: pytest, then Pester).
A project starts with an MIT `LICENSE` in its own name (`<project_name> contributors`) and gets a code-owners file from setup (`pwsh -NoProfile -File .github/orchestrator/setup.ps1`), written from `GovernancePaths` and owned by whoever runs it.

To check the hello-world server: `docker build -t app:dev . && docker run --rm -p 8000:8000 app:dev`,
then open `http://localhost:8000` (project page) and `curl http://localhost:8000/healthz` (`ok`).
Replace `HelloHandler` in `src/main.py` with your first feature.

---

## Set up the orchestrator

1. **Create a GitHub Project (v2)** with a single-select **Status** field: `Backlog`,
   `Implementing`, `Review`, `Shipped`. Setup creates the **Estimate** and **Priority** fields
   when the board lacks them. Who owns the board decides the token: an organization-owned board
   takes a fine-grained token, a board on a user account a classic one
   ([`SECURITY.md` § Secrets](SECURITY.md#secrets)).
2. **Fill `.env`** (copy `.env.example`): `KANBAN_PROJECT_NUMBER` and `KANBAN_PROJECT_OWNER`
   only. The hand-run Commands below run on your own `gh` login.
3. **Add two repository secrets** (Settings → Secrets and variables → Actions): `GH_TOKEN` and
   `CLAUDE_CODE_OAUTH_TOKEN`. Which token, what it needs and how to rotate it:
   [`SECURITY.md`](SECURITY.md).
4. **Run `pwsh -NoProfile -File .github/orchestrator/setup.ps1`** on your own `gh` login —
   discovers the board's field IDs, creates any missing Estimate and Priority fields, writes the
   IDs to `.env` and to repository variables, provisions the `agent:*` / `human:*` labels, and
   sets `KANBAN_RUNNER_PROFILE=hosted`. A login without the `project` scope stops it with gh's
   own message, which names the fix: `gh auth refresh -s project`.
5. **Run `pwsh -NoProfile -File .github/orchestrator/protect.ps1`** on your own `gh` login
   (repository admin rights) — sets the branch rules and the merge settings.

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
    B -- starts automatically --> I([implement → review → ship])
    I -- failed attempt, up to 3 --> I
    I -- merged --> S([agent:shipped])
    I -- human:approval --> H([held: you merge the PR])
    H -- you merge --> S
    H -- you close it and comment --> I
    I -- 3 attempts failed --> F([agent:failed])
    F -- your comment --> I
```

| When the issue has… | The orchestrator is… | You… |
|---|---|---|
| no label | refining it (starts when the issue is opened) | nothing |
| `human:decision` | waiting on questions listed in the issue, each with a recommended answer (A), two alternatives (B, C) and "other" | reply in a comment: `ok` accepts every recommendation; `1B`, `2C` or `2: your own words` answer one question |
| `agent:backlog` → `agent:implementing` → `agent:reviewing` | building, reviewing and shipping it — `agent:backlog` starts it | nothing; comments you add are passed to the agent |
| `human:approval` (a held PR) | done and green, but the change touches governance files (agent instructions, CI, ADRs, security, skills) — set by ship, replacing `agent:reviewing`; comments here do not restart the orchestrator | review and merge the PR — the issue then ships on its own; or close the PR and comment what should change |
| `agent:failed` | stopped after 3 failed attempts, each listed in the issue's **Attempts** section | fix it hands-on or explain what to change, then comment — any comment (e.g. `retry`) starts a new round of 3 attempts |
| `agent:paused` | waiting for the Claude usage allowance to reset; resumes on its own within 5 hours (checked hourly), no attempt counted | nothing |
| `agent:shipped` | done: merged and closed | nothing |

- **Your comment is the trigger.** Only comments from people with write access count, and
  never the orchestrator's own (they start with 🤖 or ·). No @-mention or keyword is needed. Edits to
  the issue body do not trigger anything — add a short comment after editing.
- **Refine** writes an Agent Brief, Architecture Impact and Implementation Plan into the body,
  adds the issue to the board (in Backlog until it starts), and grants `agent:backlog` only
  when no question is open.
- **Failures retry themselves.** Test failures, review rejections, red CI (with its log) and
  refine errors (a questioning that gives no usable answer included) each count as one attempt; the next attempt re-implements with every earlier
  failure in view. After 3 (`MaxRetries` in `lib/Config.ps1`) the issue lands on `agent:failed`.
- **Labels are the orchestrator's, not yours.** Write issues without labels. Refine sets
  `agent:backlog` or `human:decision`; ship sets `human:approval`.
- **Ship** waits for CI, then squash-merges and updates `CONTEXT.md` — unless the PR touches a
  governance file (the list is `GovernancePaths` in `lib/Config.ps1`), in which case it holds
  the PR for you and labels the issue `human:approval`. Adding that label yourself forces a hold.

**What needs you:**
[`human:decision`](../../issues?q=is%3Aopen+label%3Ahuman%3Adecision) ·
[held PRs](../../issues?q=is%3Aopen+label%3Ahuman%3Aapproval+label%3Aagent%3Areviewing) ·
[`agent:failed`](../../issues?q=is%3Aopen+label%3Aagent%3Afailed). To halt, override or roll back
anything, see [`SECURITY.md` § Human Oversight](SECURITY.md#human-oversight).

### Commands

Nothing needs a command day to day. These are for setup, backfill and local runs; what each
script is for is in § Repository structure. Run one with
`pwsh -NoProfile -File .github/orchestrator/<name>.ps1`:

```bash
setup.ps1                              # once, after generating; needs .env filled
sync.ps1                               # after editing ISSUES.md
orchestrator.ps1 refine [-Issue N]     # one issue, or every issue with no agent:* label
orchestrator.ps1 implement [-Issue N]  # one issue in this terminal; without -Issue, pick one an implement run may start from
orchestrator.ps1 retry -Issue N        # same as commenting on a failed issue
orchestrator.ps1 reconcile [-WhatIf]   # -WhatIf previews
protect.ps1                            # once, after setup
test.ps1                               # no arguments
```

The cloud backfill — refine every open issue with no `agent:*` label, on GitHub, then walk
away — is one command:

```bash
gh workflow run orchestrator.yml --field stage=refine --field issue_number=0
```

Actions → **Orchestrator** → **Run workflow** runs one stage — `refine` (issue `0` = backfill),
`implement` or `ship` — as a manual override.

### Runner profile

`KANBAN_RUNNER_PROFILE` (a repository variable) selects where the refine and implement jobs run:
`hosted` (default, `ubuntu-latest`) or `self-hosted` (a runner you register with the label
`gha-project`, with `uv`, `claude`, `git`, `gh` and `pwsh` installed). Switch with
`gh variable set KANBAN_RUNNER_PROFILE --body self-hosted`. Dispatching the backfill does not
start a self-hosted runner. While the repository is public, do not switch to self-hosted — a self-hosted runner on a public repo allows fork pull request workflows to execute code on your machine.

---

## Repository structure

How the files relate. Every generated project ships the same six stages, each a skill in
`.agents/skills/` and a stage file in `.github/orchestrator/stages/`. A person invokes the skills
interactively in this order, or the orchestrator runs the stage files unattended. Each stage
prevents a class of agent failure:

| Stage | Skill | Stage file | Prevents |
|---|---|---|---|
| refine | `.agents/skills/refine/SKILL.md` | `.github/orchestrator/stages/Refine.ps1` | Implementing before language and boundaries are agreed |
| architect | `.agents/skills/architect/SKILL.md` | `.github/orchestrator/stages/Architect.ps1` | Changes with an unknown blast radius |
| plan | `.agents/skills/plan/SKILL.md` | `.github/orchestrator/stages/Plan.ps1` | Coding without acceptance criteria, or re-proposing rejected ideas |
| implement | `.agents/skills/implement/SKILL.md` | `.github/orchestrator/stages/Implement.ps1` | Untested code and shallow module design (method: TDD) |
| review | `.agents/skills/review/SKILL.md` | `.github/orchestrator/stages/Review.ps1` | Regressions and principle violations reaching the merge |
| ship | `.agents/skills/ship/SKILL.md` | `.github/orchestrator/stages/Ship.ps1` | Security gaps, supply-chain risk, lost architectural decisions |

The orchestrator's other files:

| File | For |
|---|---|
| `.github/orchestrator/Orchestrator.psd1` | The module manifest: the explicit list of exported functions, the orchestrator's public surface |
| `.github/orchestrator/Orchestrator.psm1` | The module loader: loads the library and the engine adapter, and runs the stages through one function, `Invoke-Orchestration` |
| `.github/orchestrator/Settings.ps1` | The one library beside the module and the one reader of `.env`; every command but `test.ps1` loads it |
| `.github/orchestrator/engines/Claude.ps1` | The engine adapter: the one place a model is started and its CLI is known; chosen by the `Engine` setting |
| `.github/orchestrator/lib/Config.ps1` | Settings and tables: the state labels and their transitions, how a stage ends, the model for each task, the governance and writable paths |
| `.github/orchestrator/lib/GitHub.ps1` | Every GitHub call: labels and state transitions, comments, branches, the board, the issue-body state, and a project's code-owners file |
| `.github/orchestrator/lib/Util.ps1` | Local utilities: logging, the run lock, the issue template and the pull request template |
| `.github/orchestrator/lib/Reconcile.ps1` | Re-entry of states nothing is working on, and the hourly check that resumes an issue paused on the usage limit |

What starts the orchestrator and the gates — GitHub, on an event, or a person, by hand (usage in
§ Commands):

| Started by | File | For |
|---|---|---|
| GitHub | `.github/workflows/ci.yml` | The CI gates on every pull request and push to main: lint, typecheck, tests, audit, the checks, and the evals when a file they read changes |
| GitHub | `.github/workflows/orchestrator.yml` | The orchestrator, on issue events (opened, `agent:backlog` added, an owner comment), the hourly reconcile, and the manual stage dispatch |
| GitHub | `.github/workflows/build.yml` | Builds the container image on a push to main or a tag, and pushes it to GHCR |
| GitHub | `.github/workflows/deploy.yml` | Deploys the container image to the cloud chosen by `DEPLOY_TARGET`, by manual dispatch |
| A person | `.github/orchestrator/orchestrator.ps1` | Starts the orchestrator by hand: refine, implement, retry or reconcile |
| A person | `.github/orchestrator/setup.ps1` | One-time setup: the board's field IDs, labels, repository variables, and a code-owners file when none exists |
| A person | `.github/orchestrator/sync.ps1` | Pushes `ISSUES.md` blocks to GitHub Issues, where each is then refined |
| A person | `.github/orchestrator/protect.ps1` | Branch protection on main, merge settings (squash only, PR title, branch deleted), secret scanning and push protection |
| A person | `.github/orchestrator/test.ps1` | The one full test run: pytest, then Pester (pytest alone where no Pester tests exist, as in a generated project); also run by CI, implement and ship |

The checks — the `checks` job of `.github/workflows/ci.yml` runs every file in
`.github/checks/`, so a new check is a new file:

| Check | Guards |
|---|---|
| `.github/checks/check-module-map.ps1` | Every new top-level `src/<domain>/` has a Module Map row in `CONTEXT.md` |
| `.github/checks/check-references.ps1` | Every script a workflow runs, every path `AGENTS.md`, `CONTEXT.md`, this README and the skills cite, and every orchestrator function the agent documents name exists |
| `.github/checks/check-orchestrator-api.ps1` | Code outside the module calls only exported functions, and every export has an outside caller |
| `.github/checks/check-token-scope.ps1` | No secret in the workflow-level env of the orchestrator workflow, and no installer step after a checkout that kept credentials |
| `.github/checks/check-script-contract.ps1` | A library declares no top-level `param()`, a runnable is never dot-sourced, every script requires PowerShell 7 and resolves paths from `$PSScriptRoot` |
| `.github/checks/check-no-graphql.ps1` | No `gh repo view` or GraphQL label call where REST or the run context serves |
| `.github/checks/check-engine-adapter.ps1` | Only the engine adapter knows the model's CLI |
| `.github/checks/check-source-size.ps1` | No Python module under `src/` is longer than 300 lines |
| `.github/checks/check-settings-read.ps1` | Every orchestrator setting is read somewhere |

The rest:

| Path | For |
|---|---|
| `.agents/skills/diagnosis/SKILL.md` | Cross-cutting skill: find the root cause when implementation or CI fails and the cause is unclear, before a fix |
| `.agents/skills/intake/SKILL.md` | Cross-cutting skill: turn raw owner thoughts into a ready-to-refine issue |
| `.agents/skills/README.md` | What a skill is and how one is loaded; the full skill index is in [`AGENTS.md`](AGENTS.md) |
| `src/` | Application code: `src/main.py`, `src/config.py`, `src/utils/` (generic `m_*.py` modules) |
| `docs/adr/` | This project's own ADRs — ADR-000 is the blank form; add ADR-001 onwards |
| `tests/README.md` | Tests follow behaviour, not files; this is the map of what is tested where and how |

The Module Map in [`CONTEXT.md`](CONTEXT.md) is the authoritative index for agents.
