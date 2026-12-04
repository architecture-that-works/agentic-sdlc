# agentic-sdlc

## Purpose

Python Copier template for a fully agentic software development life cycle. Your idea's in, merged Pull Requests out. AI Engineering project scaffold.

Copier-based Python 3.14 + UV project scaffold with typed config, structured logging, test
parity, GitHub Actions CI, and an agentic orchestrator that takes a GitHub issue from idea to merged
PR — refine → architect → plan → implement → review → ship.

## Run it

Generate a project. Prerequisites: [uv](https://docs.astral.sh/uv/),
PowerShell 7+ with [Pester 5](https://pester.dev) (the orchestrator's tests;
`Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser -Force`), and the GitHub CLI (`gh`).

```bash
uvx copier copy gh:architecture-that-works/agentic-sdlc path/to/new-project
```

Copier prompts for `project_name` and `description`. Then `uv sync` and `pwsh -NoProfile -File .github/orchestrator/test.ps1` (every test: pytest, then Pester).
A project starts with an MIT `LICENSE` in its own name (`<project_name> contributors`) and gets a code-owners file from setup (`pwsh -NoProfile -File .github/orchestrator/setup.ps1`), written from `GovernancePaths` and owned by whoever runs it.
It also starts with a `README.md` of its own, carrying its name and description; that README is
the project's from then on, and a template update never overwrites it.

To check the hello-world server: `docker build -t app:dev . && docker run --rm -p 8000:8000 app:dev`,
then open `http://localhost:8000` (project page) and `curl http://localhost:8000/healthz` (`ok`).
Replace `HelloHandler` in `src/main.py` with your first feature.

## How it works

The orchestrator — how to set it up, how it works, its Commands and its runner profile — is
described in [the orchestrator guide](.github/orchestrator/README.md), which every generated
project carries. Its files — stages, library, Commands, workflows, checks and skills — are
mapped once, in the Module Map of [`CONTEXT.md`](CONTEXT.md).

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
