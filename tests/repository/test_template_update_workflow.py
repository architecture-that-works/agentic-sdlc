"""Guards for .github/workflows/template-update.yml — a newer template, as a pull request.

Static text checks (no YAML library) so they run in every project.
"""

import re
from pathlib import Path

WORKFLOW = Path(__file__).parents[2] / ".github" / "workflows" / "template-update.yml"


def _code() -> str:
    """The workflow without comment lines."""
    text = WORKFLOW.read_text(encoding="utf-8")
    return "\n".join(
        line for line in text.splitlines() if not line.lstrip().startswith("#")
    )


def _top_level(key: str) -> str:
    """The text of one top-level key, up to the next top-level key."""
    match = re.search(rf"^{key}:\n(.*?)(?=^\S|\Z)", _code(), re.MULTILINE | re.DOTALL)
    assert match, f"no top-level {key!r}"
    return match.group(1)


def test_starts_weekly_or_by_hand_only() -> None:
    trigger = _top_level("on")
    events = re.findall(r"^  ([\w-]+):", trigger, re.MULTILINE)
    assert events == ["schedule", "workflow_dispatch"]
    assert len(re.findall(r"- cron: '([^']+)'", trigger)) == 1
    cron = re.search(r"- cron: '([^']+)'", trigger).group(1).split()
    assert cron[2:4] == ["*", "*"] and cron[4] != "*", "one run a week"
    assert "inputs:" not in trigger


def test_gh_token_is_the_only_secret_and_only_in_a_step() -> None:
    code = _code()
    assert set(re.findall(r"secrets\.(\w+)", code)) == {"GH_TOKEN"}
    assert not re.search(r"^env:", code, re.MULTILINE), "no workflow-level env"
    steps = code.split("    steps:", 1)[1]
    assert "GH_TOKEN: ${{ secrets.GH_TOKEN }}" in steps
    assert "token:" not in steps, "the checkout keeps no token"
    assert "persist-credentials: false" in steps


def test_runs_the_template_update_command() -> None:
    steps = _code().split("    steps:", 1)[1]
    assert "pwsh -NoProfile -File .github/orchestrator/update.ps1" in steps
    assert "fetch-depth: 0" in steps
    permissions = _top_level("permissions")
    assert "contents: write" in permissions
    assert "pull-requests: write" in permissions
