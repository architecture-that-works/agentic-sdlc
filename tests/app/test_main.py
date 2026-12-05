"""The sample HTTP server (src/main.py), by what it answers."""

import json
import threading
from http.server import HTTPServer
from importlib.metadata import PackageNotFoundError, distribution, distributions
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import urlopen

import pytest

import src.main
from src.main import HelloHandler


@pytest.fixture(scope="module")
def live_server():
    server = HTTPServer(("127.0.0.1", 0), HelloHandler)
    port = server.server_address[1]
    t = threading.Thread(target=server.serve_forever, daemon=True)
    t.start()
    yield server, port
    server.shutdown()


class _FakeDistribution:
    """A distribution that answers direct_url.json with the text it is given."""

    def __init__(self, direct_url: str | None) -> None:
        self._direct_url = direct_url

    def read_text(self, filename: str) -> str | None:
        return self._direct_url if filename == "direct_url.json" else None


def test_root_shows_the_installed_projects_name_and_version(
    live_server: tuple[HTTPServer, int],
) -> None:
    _, port = live_server
    with urlopen(f"http://127.0.0.1:{port}/") as resp:
        assert resp.status == 200
        body = resp.read().decode()
    # The project as uv sync installs it: the distribution whose editable install is
    # the folder that holds src/ — the template's in the template, a project's in it.
    project = Path(src.main.__file__).resolve().parent.parent
    own = [d for d in distributions() if src.main._editable_from(d) == project]
    assert len(own) == 1
    meta = own[0].metadata
    assert f"{meta['Name']} v{meta['Version']}" in body


def test_healthz_returns_ok(live_server: tuple[HTTPServer, int]) -> None:
    _, port = live_server
    with urlopen(f"http://127.0.0.1:{port}/healthz") as resp:
        assert resp.status == 200
        body = resp.read().decode()
    assert body == "ok"


def test_unknown_path_returns_404(live_server: tuple[HTTPServer, int]) -> None:
    _, port = live_server
    with pytest.raises(HTTPError) as exc_info:
        urlopen(f"http://127.0.0.1:{port}/unknown")
    assert exc_info.value.code == 404


def test_identity_of_an_installed_package_comes_from_the_distribution_holding_it(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(
        src.main, "packages_distributions", lambda: {src.main._PACKAGE: ["pytest"]}
    )
    assert src.main._identity() == ("pytest", f"v{distribution('pytest').version}")


def test_identity_falls_back_to_the_package_when_no_distribution_provides_it(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(src.main, "packages_distributions", dict)
    monkeypatch.setattr(src.main, "distributions", list)
    name, version = src.main._identity()
    assert (name, version) == (src.main._PACKAGE, "v0.0.0")


def test_identity_fallback_when_the_lookup_raises(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    def raise_not_found() -> None:
        raise PackageNotFoundError(src.main._PACKAGE)

    monkeypatch.setattr(src.main, "_own_distribution", raise_not_found)
    assert src.main._identity() == (src.main._PACKAGE, "v0.0.0")


@pytest.mark.parametrize(
    "direct_url",
    [
        None,
        json.dumps({"url": "file:///somewhere", "dir_info": {}}),
        json.dumps({"url": "https://example.com/x.whl", "archive_info": {}}),
    ],
    ids=["no direct_url", "not editable", "not a folder"],
)
def test_a_distribution_that_is_no_editable_folder_points_nowhere(
    direct_url: str | None,
) -> None:
    assert src.main._editable_from(_FakeDistribution(direct_url)) is None  # type: ignore[arg-type]
