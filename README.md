# agentic-sdlc

## Purpose

Python template for a fully agentic software development life cycle. Your idea's in, merged Pull Requests out. AI Engineering project scaffold.

A GitHub template repository: a Python 3.14 + UV project scaffold with typed config, structured logging, test
parity, GitHub Actions CI, and an agentic orchestrator that takes a GitHub issue from idea to merged
PR — refine → architect → plan → implement → review → ship.

## Run it

Start a project. Prerequisites: [uv](https://docs.astral.sh/uv/),
PowerShell 7+ with [Pester 5](https://pester.dev) (the orchestrator's tests;
`Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser -Force`), and the GitHub CLI (`gh`).

On GitHub, **Use this template** → **Create a new repository**, with the project's name and
description. Clone it, then `uv sync` and `pwsh -NoProfile -File .github/orchestrator/test.ps1`
(every test: pytest, then Pester). Setup (`pwsh -NoProfile -File .github/orchestrator/setup.ps1`,
[the orchestrator guide](.github/orchestrator/README.md) § Set up the orchestrator) makes the
copy the project's own, with the name and description read from GitHub: `pyproject.toml`, an MIT
`LICENSE` in `<name> contributors`, a `README.md` of its own and a code-owners file written from
`GovernancePaths` for whoever runs it. Those files are the project's from then on; taking a newer
template (the guide's § Take a newer template) never overwrites them.

To check the hello-world server: `docker build -t app:dev . && docker run --rm -p 8000:8000 app:dev`,
then open `http://localhost:8000` (project page) and `curl http://localhost:8000/healthz` (`ok`).
Replace `HelloHandler` in `src/main.py` with your first feature.

## How it works

The orchestrator — how to set it up, how it works, its Commands and its runner profile — is
described in [the orchestrator guide](.github/orchestrator/README.md), which every project
carries. Its files — stages, library, Commands, workflows, checks and skills — are mapped once,
in the Module Map of [`CONTEXT.md`](CONTEXT.md).

| Document | Holds |
|---|---|
| [`CONTEXT.md`](CONTEXT.md) | Glossary, Module Map, architectural constraints — what the project *is* |
| [`AGENTS.md`](AGENTS.md) | Standing instructions and skill index for AI agents |
| [`SECURITY.md`](SECURITY.md) | Secrets, accepted risks, and how to halt, override or roll back the agents |
| [`ISSUES.md`](ISSUES.md) | Issue format, estimate and priority scales, local backlog |
| [`docs/adr/`](docs/adr/ADR-000-template-architecture-decision.md) | This project's own Architecture Decision Records — ADR-000 is the blank form; your ADRs start at ADR-001 |
| [`.github/orchestrator/README.md`](.github/orchestrator/README.md) | The orchestrator guide |
| [`tests/README.md`](tests/README.md) | Tests follow behaviour, not files; the map of what is tested where and how |
| [`.agents/skills/README.md`](.agents/skills/README.md) | What a skill is and how one is loaded; the full skill index is in [`AGENTS.md`](AGENTS.md) |
| `src/` | Application code: `src/main.py`, `src/config.py`, `src/utils/` (generic `m_*.py` modules) |

## Status

A working template, used to build itself: each change is an issue taken from idea to merged PR by its own orchestrator.
