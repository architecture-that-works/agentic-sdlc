# The repository's files

The guide to the tests that read the repository's own files. The template owns this folder
and every project carries it; the map of all the tests is `tests/README.md`.

| Folder of the repository | Tested in | How |
|---|---|---|
| `.github/workflows/`, `Dockerfile`, `.dockerignore`, `.devcontainer/`, `.github/ISSUE_TEMPLATE/`, `.github/PULL_REQUEST_TEMPLATE.md`, `CONTRIBUTING.md` | `tests/repository/` | pytest, reading the files: a workflow job, a template heading, a Dockerfile stage, the Dev Container's image and tools |

```bash
uv run pytest                              # every pytest test; evals deselected
```
