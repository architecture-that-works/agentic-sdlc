# Testing Guide

The map of what is tested where and how, then how to run each kind of test. Referenced
from `AGENTS.md` § Conditional Context.

Tests follow behaviour: a journey per path an issue takes, a table per decision the
orchestrator makes, the application by what it does. A source file needs no test file of
its own; a test is named after the behaviour it holds.

## Test strategy

Which tests a change adds, at what level, and when a case is a row rather than a new test is
stated once, for every test in every project, in `.agents/skills/implement/REFERENCE.md`
§ Test Strategy. This guide does not restate it; it holds only this project's additions.

## The map

One folder per kind of test. Each folder of the repository, and where it is tested:

| Folder of the repository | Tested in | How |
|---|---|---|
| `src/` (`main.py`, `config.py`), `src/utils/` | `tests/app/` | pytest, by what the code does: the HTTP server answers requests, the schema accepts and rejects states. Counted by the 80% coverage gate for `src/` |
| `docs/adr/`, `AGENTS.md`, `TEMPLATE.md`, `CONTEXT.md` and the other documents | `.github/checks/` | the checks job, not a test |
| the PowerShell scripts as source: the Library/Runnable contract, the GraphQL budget, the engine boundary, the settings table | `.github/checks/` | the checks job, not a test |
| the size of the Python code: a module under `src/`, and every function's complexity, arguments and statements | `.github/checks/`; the `[tool.ruff.lint]` section of `pyproject.toml` | the checks job and the lint job, not a test |
| `.github/orchestrator/` — the scripts beside the module, and the whole repository as a project: a copy set up by `setup.ps1`, its pytest and every check, and the template-update Command (`update.ps1`) | `tests/journeys/` | Pester, on the fake GitHub |
| the orchestrator, its checks, workflows and skills | `tests/journeys/`, `tests/decisions/`, `tests/fakes/`, `tests/repository/`, `tests/evals/` | each folder's guide beside it: `tests/journeys/README.md`, `tests/repository/README.md`, `tests/evals/README.md` |

Each check, and what it guards, and each file of those last folders are mapped once, in the
Module Map of `TEMPLATE.md` (the checks, template tests and orchestrator journeys and decisions
rows); `tests/app/` and `tests/conftest.py`, the project's own, in the tests row of `CONTEXT.md`.

The template owns those last folders: every project carries and runs them, and takes them
anew with the orchestrator (`.github/orchestrator/README.md` § Take a newer template).

`tests/conftest.py` holds the fixtures every pytest test shares (§ conftest.py).

## Running each kind

One command runs every test — pytest, then Pester when § When Pester runs says so — and is
the command CI's `test` job, the implement stage's verification and ship's local CI all run,
with no argument:

```bash
pwsh -NoProfile -File .github/orchestrator/test.ps1
pwsh -NoProfile -File .github/orchestrator/test.ps1 -Full    # Pester whatever the change touches
```

It runs `uv run pytest --cov=src --cov-report=term-missing --cov-fail-under=80` first.
It ends with one line per runner: passed or failed, how long it took, and for Pester the
measured line coverage, the floor and why it ran (`ran: <reason>`) — or
`Pester  skipped  <reason>` — and exits non-zero when a runner that ran failed. After Pester's
line it prints one line for each skipped Pester test with the reason for the skip; a skip never
changes the exit code.

### When Pester runs

The Pester run tests only template-owned code, against the template's own fakes, so in a
project it repeats a run that already passed on the template's main unless the change alters
a template file. The rule, decided by the command itself with local git only:

- **The record.** `.github/template-record.json` names a template commit and the blob id of
  every template-owned file. Every project holds one from setup on: setup's claim writes the
  first, for the release the project starts from (the template's default-branch head when it
  has none).
  The template-update Command renews it in the same commit as the template files it takes —
  the highest template version whose CI passed (orchestrator guide § Take a newer template) — and only when template-owned
  files change. Its `-RecordOnly` switch stays the step for a project set up before setup
  wrote the record: it writes the first record on an update branch an older copy made
  without one (`.github/orchestrator/README.md` § Take a newer template).
- **The change.** The files that differ between the merge-base of `HEAD` and
  `origin/<default branch>` (read from `origin/HEAD`) and the working tree, plus untracked
  files. Pester runs when one of them is under a template-owned path (the list in
  `.github/orchestrator/update.ps1`) and differs from the record — changed, added or removed.
  A change that touches no template file, or only template files equal to the record (the
  template-update pull request), runs pytest alone; its exit code is pytest's and the Pester
  coverage floor does not apply.
- **The safe fallbacks.** No record — the template repository, or a project set up before
  setup wrote the record — or a base that cannot be resolved runs the full Pester run.
- **On demand.** `-Full` runs it whatever the change touches.

In the template repository, which never holds a record, every run is the full Pester run.
CI's `test` job, implement's independent verification and ship's local CI (the orchestrator workflow's `implement` and `ship` jobs) each check out the full history and set `origin/HEAD` so the base resolves.

**The application** (pytest):

```bash
uv run pytest tests/app                                              # quick pass
uv run pytest tests/app --cov=src --cov-report=term-missing --cov-fail-under=80
uv run pytest tests/app --cov=src --cov-context=test                 # per-test coverage: each test recorded as its own context
uv run pytest -x tests/app/test_main.py                              # one file, stop on first failure
```

The coverage floor is 80% (`--cov-fail-under=80`); the `test` job fails below it.

## conftest.py — Shared Fixtures

`tests/conftest.py` defines fixtures available to every test in the suite. Add project-wide fixtures here; keep module-local fixtures in the test file itself.

**`reset_logging` (autouse=True)**
Clears logging state between every test — prevents handler accumulation when tests run in the same process. This fixture runs unconditionally; never disable it.

**`mock_settings` (on demand)**
Overrides pydantic-settings values via `monkeypatch` to prevent tests from reading `.env` from disk:

```python
def test_something(mock_settings):
    # settings.log_profile == "TEST"
    # settings.google_api_key == "test-key"
    ...
```

Use `mock_settings` in any test that exercises code paths gated on `Settings` fields. Do not load real `.env` values in tests — that breaks CI on clean runners.

## Fixture Patterns

**`monkeypatch` for env vars and module state**
`monkeypatch` is the standard way to swap config values, environment variables, and module-level singletons for a single test:

```python
def test_with_custom_env(monkeypatch):
    monkeypatch.setenv("LOG_PROFILE", "DEBUG")
    monkeypatch.setattr("src.config.settings.log_profile", "DEBUG")
    ...
```

Prefer `monkeypatch` over `unittest.mock.patch` for settings overrides — the attribute is restored automatically after the test.

**Mocking at system boundaries only**
Per the `implement` skill: mock only at system boundaries — external APIs, databases, `datetime.now`, and filesystem I/O. Never mock internal collaborators. Tests that mock collaborators pass without proving behaviour.

```python
# ✅ Mock at the HTTP boundary
def test_handler_returns_200(monkeypatch):
    # patch the external call, test through the real handler
    ...


# ❌ Mock an internal collaborator
def test_handler(monkeypatch):
    monkeypatch.setattr("src.main.SomeInternalHelper", FakeHelper)
    ...
```

**`tmp_path` for filesystem tests**
Use pytest's built-in `tmp_path` fixture for tests that write or read files. Never write to the repository root or a hardcoded `/tmp` path — it races when tests run in parallel.

## Test Naming and Structure

- Test files: `test_<module>.py`
- Test functions: `test_<behaviour>` — describe what the test asserts, not what it calls
- Group related tests in a class only when shared setup (e.g. a `setup_method`) justifies it; otherwise use plain functions

```python
# ✅ Describes behaviour
def test_order_total_includes_tax(): ...


# ❌ Describes a call
def test_order_total(): ...
```

## Parametrize for Data-Driven Tests

Use `@pytest.mark.parametrize` when the same assertion applies across multiple inputs:

```python
@pytest.mark.parametrize(
    "profile,level",
    [
        ("DEBUG", logging.DEBUG),
        ("INFO", logging.INFO),
        ("TEST", logging.WARNING),
    ],
)
def test_log_level_from_profile(profile, level, monkeypatch):
    monkeypatch.setattr("src.config.settings.log_profile", profile)
    ...
```

Avoid copy-pasting similar test functions — parametrize instead; a new case is a row in an
existing table before it is a new test (`.agents/skills/implement/REFERENCE.md` § Test Strategy).

## The local gate

Five commands, all clean, before any push — the last runs every check, as the checks job does:

```powershell
pwsh -NoProfile -File .github/orchestrator/test.ps1 ; uv run ruff check . ; uv run ruff format . ; uv run pyright
Get-ChildItem .github/checks -Filter 'check-*.ps1' | ForEach-Object { pwsh -NoProfile -File $_.FullName }
```

Self-review is not a gate. It approved two changes CI then rejected (#154, #192): a
reviewer reads the diff, it never executes it.
