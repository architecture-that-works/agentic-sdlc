# The repository's files

The guide to the tests that read the repository's own files. This folder stays in the
template (`copier.yml` `_exclude`); the tests guide every repository carries is
`tests/README.md`. What these tests read, and their files, are mapped once, in the Module
Map of `CONTEXT.md` (the tests row).

```bash
uv run pytest                              # every pytest test; evals deselected
```
