"""Guards for .github/workflows/build.yml — the image is built on a release or by hand.

They also guard the registry sign-in: a plain `docker login` inside the gated push
step, fed the token through stdin, so build-only runs never touch the token.

Static text checks (no YAML library) so they run in every project.
"""

from pathlib import Path

WORKFLOW = Path(__file__).parents[2] / ".github" / "workflows" / "build.yml"


def _code() -> str:
    """The workflow without comment lines."""
    text = WORKFLOW.read_text(encoding="utf-8")
    return "\n".join(
        line for line in text.splitlines() if not line.lstrip().startswith("#")
    )


def test_starts_on_a_version_tag_or_by_hand_only() -> None:
    trigger = _code().split("\non:\n", 1)[1].split("\npermissions:", 1)[0]
    assert "tags: ['v*']" in trigger
    assert "workflow_dispatch:" in trigger
    assert "push_image:" in trigger
    assert "branches" not in trigger


def test_push_gate_is_a_version_tag_or_a_manual_push_image() -> None:
    step = _code().split("- name: Push image", 1)[1]
    condition = next(ln for ln in step.splitlines() if ln.strip().startswith("if:"))
    assert "github.event.inputs.push_image == 'true'" in condition
    assert "startsWith(github.ref, 'refs/tags/v')" in condition


def test_ghcr_sign_in_is_in_the_push_step_and_reads_the_token_from_stdin() -> None:
    code = _code()
    assert "docker/login-action" not in code
    assert "- name: Log in" not in code
    before, step = code.split("- name: Push image", 1)
    assert "docker login" not in before
    assert "GITHUB_TOKEN" not in before
    lines = step.splitlines()
    assert any(ln.strip().startswith("if:") for ln in lines)
    run = step.split("run: |", 1)[1]
    env = step.split("run: |", 1)[0]
    login = next(ln for ln in run.splitlines() if "docker login" in ln)
    assert "docker login ghcr.io" in login
    assert "--password-stdin" in login
    assert "${{ secrets." not in run
    assert " -p " not in run
    assert "--password " not in run
    assert "env:" in env
    assert "REGISTRY_TOKEN: ${{ secrets.GITHUB_TOKEN }}" in env
    assert '"$REGISTRY_TOKEN"' in login
