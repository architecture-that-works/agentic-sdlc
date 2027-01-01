"""Where an application setting comes from: its default in ``Settings``, an environment
variable of the same name over it, and ``.env`` for the secrets (#754)."""

from pathlib import Path

import pytest

from src.config import Settings

DEFAULTS = {
    "port": 8000,
    "log_profile": "PRD",
    "log_separator_width": 80,
    "log_line_width": 120,
    "log_dir": Path("logs"),
}


@pytest.fixture(autouse=True)
def own_folder(monkeypatch, tmp_path):
    """A folder with no ``.env``, and none of the machine's own settings."""
    monkeypatch.chdir(tmp_path)
    for name in DEFAULTS:
        monkeypatch.delenv(name.upper(), raising=False)
    return tmp_path


def test_every_setting_has_its_default_in_the_class():
    assert Settings().model_dump(include=set(DEFAULTS)) == DEFAULTS


@pytest.mark.parametrize(
    ("name", "given", "value"),
    [
        ("port", "9000", 9000),
        ("log_profile", "DEBUG", "DEBUG"),
        ("log_separator_width", "40", 40),
        ("log_line_width", "100", 100),
        ("log_dir", "elsewhere", Path("elsewhere")),
    ],
)
def test_an_environment_variable_overrides_the_default(monkeypatch, name, given, value):
    monkeypatch.setenv(name.upper(), given)
    found = Settings().model_dump(include=set(DEFAULTS))
    assert found == DEFAULTS | {name: value}


def test_a_secret_is_read_from_env_file_and_unknown_keys_are_ignored(
    monkeypatch, own_folder
):
    class WithSecret(Settings):
        anthropic_api_key: str = ""

    monkeypatch.delenv("ANTHROPIC_API_KEY", raising=False)
    monkeypatch.setenv("UNKNOWN_VARIABLE", "ignored")
    (own_folder / ".env").write_text(
        "ANTHROPIC_API_KEY=from-file\nKANBAN_PROJECT_NUMBER=5\n", encoding="utf-8"
    )
    assert WithSecret().anthropic_api_key == "from-file"
