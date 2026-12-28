"""The Dev Container is the environment spec (TEMPLATE.md § Architectural Constraints).

Read as files: its base image follows `requires-python`, it installs the tools the
orchestrator runs on.
"""

import re
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DEVCONTAINER = ROOT / ".devcontainer" / "devcontainer.json"


def test_base_image_follows_requires_python() -> None:
    requires = tomllib.loads((ROOT / "pyproject.toml").read_text())["project"][
        "requires-python"
    ]
    version = re.search(r"\d+\.\d+", requires)
    assert version, f"requires-python names no version: {requires}"
    image = f"mcr.microsoft.com/devcontainers/python:{version.group()}-bookworm"
    assert image in DEVCONTAINER.read_text()


def test_installs_the_tools_the_orchestrator_runs_on() -> None:
    # Names only: a Feature's version is written once, in devcontainer.json (Dependabot).
    content = DEVCONTAINER.read_text()
    for feature in (
        "ghcr.io/devcontainers/features/github-cli",
        "ghcr.io/devcontainers/features/powershell",
        "ghcr.io/devcontainers/features/docker-in-docker",
    ):
        assert f'"{feature}:' in content, f"devcontainer.json lacks {feature}"
    assert "uv sync" in content, "the post-create step must run uv sync"
    assert "apt-get install -y --no-install-recommends nodejs" in content, (
        "pyright needs Node.js: Debian's own package, or it downloads one itself"
    )
    assert "source " not in content, "the post-create step runs in sh, not bash"
    assert "https://claude.ai/install.sh" in content, "Claude Code's own installer"
    assert "npm install" not in content, "Claude Code needs no Node.js"
    assert "GitHub.Copilot" not in content
