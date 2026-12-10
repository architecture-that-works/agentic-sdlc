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
    crons = re.findall(r"- cron: '([^']+)'", trigger)
    assert len(crons) == 1
    cron = crons[0].split()
    assert cron[2:4] == ["*", "*"] and cron[4] != "*", "one run a week"
    assert "inputs:" not in trigger


def test_signs_in_as_the_app_and_holds_no_stored_token() -> None:
    """The job makes its own App token, limited to this repository, from GitHub's own
    action pinned to a commit; the private key is in that step only, and the step that
    runs the Command takes the token's output, never a stored GH_TOKEN."""
    code = _code()
    assert set(re.findall(r"secrets\.(\w+)", code)) == {"ORCHESTRATOR_APP_PRIVATE_KEY"}
    assert not re.search(r"^env:", code, re.MULTILINE), "no workflow-level env"
    steps = re.split(
        r"(?=^      - )", code.split("    steps:", 1)[1], flags=re.MULTILINE
    )[1:]
    assert "id: app-route" in steps[0]
    assert "github.event.repository.owner.type" in steps[0]
    assert "id: app-token" in steps[1]
    assert re.search(
        r"uses: actions/create-github-app-token@[0-9a-f]{40} # v\d+\.\d+\.\d+$",
        steps[1],
        re.MULTILINE,
    )
    assert "owner:" not in steps[1] and "repositories:" not in steps[1]
    assert [s for s in steps if "ORCHESTRATOR_APP_PRIVATE_KEY" in s] == [steps[1]]
    checkout = [s for s in steps if "actions/checkout@" in s]
    assert len(checkout) == 1
    assert "persist-credentials: false" in checkout[0]
    assert "token:" not in checkout[0], "the checkout keeps no token"
    assert "GH_TOKEN: ${{ steps.app-token.outputs.token }}" in code


def test_runs_the_template_update_command() -> None:
    steps = _code().split("    steps:", 1)[1]
    assert "pwsh -NoProfile -File .github/orchestrator/update.ps1" in steps
    assert "fetch-depth: 0" in steps
    permissions = _top_level("permissions")
    assert "contents: write" in permissions
    assert "pull-requests: write" in permissions
