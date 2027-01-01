"""Guards for .github/workflows/devcontainer.yml — the Dev Container builds and works.

The run itself proves the container; these static text checks (no YAML library) hold
what a green run cannot show: when it starts, what it may do, and that a failure is red.
"""

import re
from pathlib import Path

import pytest
from workflow_text import (
    job_names,
    job_text,
    required_checks,
    top_level,
    without_comments,
)

WORKFLOW = Path(__file__).parents[2] / ".github" / "workflows" / "devcontainer.yml"
CODE = without_comments(WORKFLOW.read_text(encoding="utf-8"))
EXEC = "devcontainer exec --workspace-folder . "


def _commands() -> list[str]:
    """Every line of the workflow as the shell reads it, the `run:` key dropped."""
    return [
        line.strip().removeprefix("- ").removeprefix("run: ")
        for line in CODE.splitlines()
    ]


def test_starts_on_a_change_to_the_dev_container_or_by_hand_only() -> None:
    assert top_level(CODE, "on").split() == [
        "pull_request:",
        "paths:",
        *("-", "'.devcontainer/**'"),
        *("-", "'.github/workflows/devcontainer.yml'"),
        "workflow_dispatch:",
    ]


def test_reads_the_repository_only_and_holds_no_secret() -> None:
    assert top_level(CODE, "permissions").split() == ["contents:", "read"]
    assert CODE.count("permissions:") == 1, "no job widens the permissions"
    assert "secrets" not in CODE
    assert "github.token" not in CODE
    assert "persist-credentials: false" in CODE


def test_is_one_job_with_a_time_limit_and_no_required_name() -> None:
    """Ship reads the required checks by job name across every workflow of a commit."""
    names = job_names(CODE)
    assert len(names) == 1
    assert names[0] not in required_checks()
    job = job_text(CODE, names[0])
    assert not re.search(r"^    name:", job, re.MULTILINE), "a name replaces the job's"
    assert re.search(r"^    timeout-minutes: [1-9]\d*$", job, re.MULTILINE)


def test_the_cli_is_pinned_to_one_exact_version() -> None:
    assert re.findall(r"@devcontainers/cli@(.+)", CODE) == [
        "${{ env.DEVCONTAINERS_CLI_VERSION }}"
    ]
    pins = re.findall(r"DEVCONTAINERS_CLI_VERSION: (.+)", CODE)
    assert len(pins) == 1
    assert re.fullmatch(r"\d+\.\d+\.\d+", pins[0])


def test_builds_the_container_and_hides_no_failure() -> None:
    """`up` and `exec` exit non-zero on a failed post-create step or a missing tool."""
    assert "devcontainer up --workspace-folder ." in _commands()
    for mask in ("continue-on-error", "||", "set +e", "--skip-", "if:"):
        assert mask not in CODE, mask
    for command in _commands():
        if command.startswith("devcontainer "):
            assert not re.search(r"[;|&]", command), f"hides an exit code: {command}"


@pytest.mark.parametrize(
    "command",
    [
        "uv --version",
        "pwsh --version",
        "gh --version",
        "docker version",  # client and daemon: an unreachable daemon fails
        "claude --version",
        "uv run pytest tests/repository",
    ],
)
def test_runs_inside_the_container(command: str) -> None:
    assert EXEC + command in _commands()


def test_does_not_repeat_the_full_test_command() -> None:
    assert "test.ps1" not in CODE
