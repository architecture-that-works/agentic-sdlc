"""Guards for every .github/workflows/*.yml — the action allow-list.

Every `uses:` names a GitHub-owned `actions/*` action or `astral-sh/setup-uv`,
pinned to a full commit SHA with a `# v…` version comment. Static text checks
(no YAML library) so they run in every project.
"""

import re
from pathlib import Path

import pytest

WORKFLOWS = Path(__file__).parents[2] / ".github" / "workflows"
ALLOWED = re.compile(r"^(actions/[\w.-]+|astral-sh/setup-uv)@[0-9a-f]{40}$")
VERSION = re.compile(r"#\s*v\d")


def _uses() -> list[tuple[str, str]]:
    """Every (workflow file, raw `uses:` line), comment-only lines dropped."""
    found: list[tuple[str, str]] = []
    for path in sorted(WORKFLOWS.glob("*.yml")):
        for line in path.read_text(encoding="utf-8").splitlines():
            stripped = line.strip()
            if stripped.startswith("#"):
                continue
            if stripped.removeprefix("- ").startswith("uses:"):
                found.append((path.name, stripped))
    return found


def test_workflows_use_at_least_one_action() -> None:
    assert _uses()


@pytest.mark.parametrize(("workflow", "line"), _uses())
def test_each_action_is_github_owned_or_setup_uv_and_pinned(
    workflow: str, line: str
) -> None:
    value = line.removeprefix("- ").removeprefix("uses:").split("#", 1)[0].strip()
    assert ALLOWED.match(value), f"{workflow}: {value}"
    assert VERSION.search(line), f"{workflow}: no version comment on {value}"
