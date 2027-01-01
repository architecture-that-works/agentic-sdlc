"""``.env`` holds only secrets, so the example a new one is copied from sets nothing (#754)."""

import re
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]


@pytest.mark.skipif(
    (ROOT / ".github" / "template-record.json").exists(),
    reason="a project owns its .env.example; no template update reaches it",
)
def test_the_example_names_one_secret_and_sets_nothing() -> None:
    lines = (ROOT / ".env.example").read_text(encoding="utf-8").splitlines()
    assert [line for line in lines if line.strip() and not line.startswith("#")] == []
    named = [m[1] for line in lines if (m := re.match(r"#\s*(\w+)\s*=", line))]
    assert named == ["ANTHROPIC_API_KEY"]
