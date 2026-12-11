# CONTEXT.md

This project's own map: its constraints, glossary, bounded contexts, Module Map and Issue-Type
Index. Project-owned. The template's map of itself, and the constraints every project inherits,
are in `TEMPLATE.md` under the same headings.

---

## Architectural Constraints

This project's own constraints. The inherited ones are in `TEMPLATE.md` § Architectural
Constraints.

## Glossary

| Term | Definition | Disambiguation |
|------|------------|----------------|

## Bounded Contexts

| Context | Owns | Does Not Own |
|---------|------|--------------|
| `src/` | Application logic, config, utilities | Developer tooling |
| `src/utils/` | Generic transferable modules (`m_*.py`) | Project-specific logic |
| `docs/adr/` | This project's own Architecture Decision Records (MADR); ADR-000 is the blank form; this project's ADRs start at ADR-001 | Live documentation |

## Module Map

Navigation index for agents — how to use it is the Context Protocol in `AGENTS.md`. A new top-level `src/<domain>/` adds a row here in the same PR.

| Module | Path | Bounded Context | Entry points |
|---|---|---|---|
| main | `src/main.py` | `src/` | `HelloHandler` (HTTPServer entry point) |
| config | `src/config.py` | `src/` | `Settings` (pydantic-settings) |
| utils | `src/utils/` | `src/utils/` | `m_*.py` modules — generic only |
| tests | `tests/` | (cross-cutting) | `tests/README.md` — the map of the tests a project has and how to run them; `tests/conftest.py` — shared pytest fixtures; `tests/app/` — the sample application in `src/` by what it does (pytest, counted by the `src/` coverage gate); the template's own test folders are mapped in `TEMPLATE.md` |
| ADRs (this project) | `docs/adr/` | `docs/adr/` | ADR-000 is the blank form; this project's ADRs start at ADR-001 |
| `<domain>` | `src/<domain>/` | declared on first feature | declared on first feature |

## Issue-Type → Files Index

For each kind of work, read these files before opening anything else. If an unexpected file matters, add it to the Module Map *before* finishing the task.

| Working on... | Read first (nothing else unless surprised) |
|---|---|
| `src/utils/` change | `src/utils/m_*.py`, the tests of the behaviour in `tests/app/` |
| ADR addition (this project's application) | `docs/adr/ADR-000-template-architecture-decision.md` (the blank form) |
| new `src/<domain>/` | `CONTEXT.md` Module Map (extend first), `AGENTS.md` Rules, then proceed |
| dependency / config | `pyproject.toml`, `uv.lock`, `.devcontainer/`, `Dockerfile`, tests/repository/test_dockerfile.py |

## Out of Scope

Rejected and deferred concepts live in one ledger, [`.out-of-scope.md`](.out-of-scope.md) — search it
before proposing anything new.
