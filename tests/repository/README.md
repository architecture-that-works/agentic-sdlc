# The repository's files

The guide to the tests that read the repository's own files. This folder stays in the
template (`copier.yml` `_exclude`); the tests guide every repository carries is
`tests/README.md`.

| Folder of the repository | Tested in | How |
|---|---|---|
| `.github/workflows/`, `Dockerfile`, `.dockerignore`, `.github/ISSUE_TEMPLATE/`, `.github/PULL_REQUEST_TEMPLATE.md`, `CONTRIBUTING.md` | `tests/repository/` | pytest, reading the files: a workflow job, a template heading, a Dockerfile stage |

```bash
uv run pytest                              # every pytest test; evals deselected
```
