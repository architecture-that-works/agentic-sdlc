"""Guards for .github/workflows/template-update.yml — a newer template, as a pull request.

Static text checks (no YAML library) so they run in every project.
"""

import re
from pathlib import Path

ROOT = Path(__file__).parents[2]
WORKFLOW = ROOT / ".github" / "workflows" / "template-update.yml"
COMMAND = ROOT / ".github" / "orchestrator" / "update.ps1"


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
    dispatch = trigger.split("  workflow_dispatch:", 1)[1]
    inputs = re.findall(r"^      ([\w-]+):", dispatch, re.MULTILINE)
    assert inputs == ["version"], "one optional input: the version to take"
    assert "required: false" in dispatch
    assert "type: string" in dispatch


def test_hands_the_version_over_through_an_environment_variable() -> None:
    """The `version` input is untrusted text: it reaches the Command only through the
    step's TEMPLATE_VERSION variable, never as an expression inside a script."""
    code = _code()
    steps = re.split(
        r"(?=^      - )", code.split("    steps:", 1)[1], flags=re.MULTILINE
    )[1:]
    command = [s for s in steps if ".github/orchestrator/update.ps1" in s]
    assert len(command) == 1
    assert re.search(
        r"^          TEMPLATE_VERSION: \$\{\{ inputs\.version \}\}$",
        command[0],
        re.MULTILINE,
    )
    assert (
        'pwsh -NoProfile -File .github/orchestrator/update.ps1 -Version "$env:TEMPLATE_VERSION"'
        in command[0]
    )
    for step in steps:
        run = step.split("run: |", 1)[1] if "run: |" in step else ""
        assert "${{" not in run, "no expression inside script text"
        assert "inputs" not in run and "github.event.inputs" not in run


def test_signs_in_as_the_app_and_holds_no_stored_token() -> None:
    """The job makes its own App token, limited to this repository, from GitHub's own
    action pinned to a commit; the private key is in that step only, and the step that
    runs the Command takes the token's output, never a stored GH_TOKEN."""
    code = _code()
    assert set(re.findall(r"secrets\.(\w+)", code)) == {"GH_APP_PRIVATE_KEY"}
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
    assert [s for s in steps if "GH_APP_PRIVATE_KEY" in s] == [steps[1]]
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


def test_reads_the_template_with_no_credential() -> None:
    """The App's token is limited to this repository and never offered to the template's
    address: every git call on the template's clone_url (its fetch and its tag listing)
    goes through the one template call, which clears every git credential helper (gh's
    from `gh auth setup-git` included) and cannot prompt."""
    code = "\n".join(
        line
        for line in COMMAND.read_text(encoding="utf-8").splitlines()
        if not line.lstrip().startswith("#")
    )
    calls = [
        line for line in code.splitlines() if "clone_url" in line and "Git " in line
    ]
    assert len(calls) == 2, "the fetch and the tag listing read the template's address"
    for line in calls:
        assert "Invoke-TemplateGit $_Root @(" in line, line
    assert re.search(
        r"Invoke-TemplateGit \$_Root @\('fetch', '--quiet', '--no-tags',", calls[0]
    )
    assert re.search(r"Invoke-TemplateGit \$_Root @\('ls-remote', '--tags',", calls[1])
    body = code[code.index("function Invoke-TemplateGit") :]
    body = body[: body.index("\n}\n")]
    assert "Invoke-Git $Dir (@('-c', 'credential.helper=') + $GitArgs)" in body
    assert "$env:GIT_TERMINAL_PROMPT = '0'" in body
    assert "finally { $env:GIT_TERMINAL_PROMPT = $prompt }" in body
