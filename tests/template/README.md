# The template

The guide to the Copier smoke tests. This folder stays in the template (`copier.yml`
`_exclude`); the tests guide every repository carries is `tests/README.md`. What these
tests cover, and their files, are mapped once, in the Module Map of `CONTEXT.md` (the tests
row).

```bash
uv run pytest tests/template               # generates projects; needs pwsh
```

No Python test starts a PowerShell process except the template smoke test and the evals:
PowerShell code is tested by Pester.

## What travels to a generated project

A project generated with Copier carries the tests of its own code only: `tests/app/`,
`tests/README.md` (the project's tests guide), `tests/conftest.py` and the one test command, which runs
pytest alone there. Every other test folder tests the template — its orchestrator, its
workflows, its checks and its skills — and `copier.yml` `_exclude` keeps it home:
journeys, decisions, fakes, repository, template and evals. The orchestrator, the
commands and the checks travel; their tests do not. The template smoke test generates a
project and asserts exactly this: it holds `tests/app/` and none of the other folders, its
test command passes, the orchestrator module loads and every check passes. A project
without evals keeps a green `eval` check: an eval target whose eval file is missing never
runs.
