"""The Dev Container is the environment spec (TEMPLATE.md § Architectural Constraints).

Read as files: its base image follows `requires-python`, it installs the tools the
orchestrator runs on, and the compose stub keeps its local stand-ins.
"""

import re
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DEVCONTAINER = ROOT / ".devcontainer" / "devcontainer.json"
COMPOSE = ROOT / ".devcontainer" / "docker-compose.devcontainer.yml"


def test_base_image_follows_requires_python() -> None:
    requires = tomllib.loads((ROOT / "pyproject.toml").read_text())["project"][
        "requires-python"
    ]
    version = re.search(r"\d+\.\d+", requires)
    assert version, f"requires-python names no version: {requires}"
    image = f"mcr.microsoft.com/devcontainers/python:{version.group()}-bookworm"
    assert image in DEVCONTAINER.read_text()


def test_installs_the_tools_the_orchestrator_runs_on() -> None:
    content = DEVCONTAINER.read_text()
    for feature in (
        "ghcr.io/devcontainers/features/github-cli:1",
        "ghcr.io/devcontainers/features/powershell:1",
        "ghcr.io/devcontainers/features/docker-in-docker:2",
        "ghcr.io/anthropics/devcontainer-features/claude-code:1.0",
    ):
        assert feature in content, f"devcontainer.json lacks {feature}"
    assert "uv sync" in content, "the post-create step must run uv sync"
    assert "npm install" not in content, "the Claude Code Feature installs the CLI"
    assert "GitHub.Copilot" not in content


def test_compose_stub_keeps_its_local_stand_ins() -> None:
    content = COMPOSE.read_text().lower()
    assert "postgres" in content
    assert "ollama" in content
