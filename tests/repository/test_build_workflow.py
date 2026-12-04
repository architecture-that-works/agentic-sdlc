"""Guards for .github/workflows/build.yml — the image is built on a release or by hand.

Static text checks (no YAML library) so they run in every generated project.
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
