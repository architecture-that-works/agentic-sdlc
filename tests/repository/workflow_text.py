"""The workflow files read as plain text (no YAML library), shared by their guards."""

import re
from pathlib import Path

CONFIG = Path(__file__).parents[2] / ".github" / "orchestrator" / "lib" / "Config.ps1"


def without_comments(text: str) -> str:
    return "\n".join(
        line for line in text.splitlines() if not line.lstrip().startswith("#")
    )


def top_level(text: str, key: str) -> str:
    match = re.search(rf"^{key}:\n(.*?)(?=^\S|\Z)", text, re.MULTILINE | re.DOTALL)
    assert match, f"no top-level {key!r}"
    return match.group(1)


def job_names(text: str) -> list[str]:
    jobs = text.split("\njobs:\n", 1)[1]
    return re.findall(r"^  ([A-Za-z0-9_-]+):\s*$", jobs, re.MULTILINE)


def job_text(text: str, name: str) -> str:
    jobs = text.split("\njobs:\n", 1)[1]
    match = re.search(
        rf"^  {re.escape(name)}:\s*\n(.*?)(?=^  [A-Za-z0-9_-]+:\s*$|\Z)",
        jobs,
        re.MULTILINE | re.DOTALL,
    )
    assert match, f"no job named {name!r}"
    return match.group(1)


def required_checks() -> list[str]:
    """The one list of required checks (#373)."""
    text = CONFIG.read_text(encoding="utf-8")
    match = re.search(r"^\s*RequiredChecks\s*=\s*@\(([^)]*)\)", text, re.MULTILINE)
    assert match, "no RequiredChecks list in lib/Config.ps1"
    return re.findall(r"'([^']+)'", match.group(1))
