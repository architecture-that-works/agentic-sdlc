import json
from http.server import BaseHTTPRequestHandler, HTTPServer
from importlib.metadata import (
    Distribution,
    PackageNotFoundError,
    distribution,
    distributions,
    packages_distributions,
)
from pathlib import Path
from typing import Any
from urllib.parse import urlparse
from urllib.request import url2pathname

from src.config import settings
from src.utils.m_log import f_log, setup_logging

_PACKAGE = (__spec__.name if __spec__ else __name__).partition(".")[0]
_PROJECT_DIR = Path(__file__).resolve().parent.parent


def _editable_dir(raw: str | None) -> Path | None:
    """The unresolved folder a direct_url.json text points at, if it is an editable install."""
    if not raw:
        return None
    info = json.loads(raw)
    url = urlparse(info.get("url", ""))
    if url.scheme != "file" or not info.get("dir_info", {}).get("editable"):
        return None
    return Path(url2pathname(url.path))


def _editable_from(dist: Distribution) -> Path | None:
    """The folder an editable install of ``dist`` points at, if it is one."""
    folder = _editable_dir(dist.read_text("direct_url.json"))
    return folder.resolve() if folder else None


def _is_project(folder: Path | None, project: Path) -> bool:
    """Whether an editable install's folder is the project folder."""
    return folder == project


def _own_distribution() -> Distribution:
    """The installed distribution that provides this package: one whose files hold it,
    or the editable install of the project folder it lives in (uv sync)."""
    for name in packages_distributions().get(_PACKAGE, []):
        return distribution(name)
    for dist in distributions():
        if _is_project(_editable_from(dist), _PROJECT_DIR):
            return dist
    raise PackageNotFoundError(_PACKAGE)


def _identity_from(meta: tuple[str, str] | None, package: str) -> tuple[str, str]:
    """The name and version on the page, given the metadata name and version, if any."""
    if meta is None:
        return package, "v0.0.0"
    name, version = meta
    return name, f"v{version}"


def _identity() -> tuple[str, str]:
    """The name and version on the page, from the installed project's metadata, so the
    template shows its own and a project shows its own."""
    try:
        meta = _own_distribution().metadata
        found: tuple[str, str] | None = (meta["Name"], meta["Version"])
    except PackageNotFoundError:
        found = None
    return _identity_from(found, _PACKAGE)


def _route(path: str, identity: tuple[str, str]) -> tuple[int, str, bytes]:
    """The status, content type and body that answer a GET of ``path``."""
    if path == "/":
        name, version = identity
        page = f"<html><body><h1>{name} {version}</h1></body></html>"
        return 200, "text/html", page.encode()
    if path == "/healthz":
        return 200, "text/plain", b"ok"
    return 404, "text/plain", b"Not Found"


class HelloHandler(BaseHTTPRequestHandler):
    def do_GET(self) -> None:
        self._respond(*_route(self.path, _identity()))

    def _respond(self, status: int, content_type: str, body: bytes) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format: str, *args: Any) -> None:
        f_log(f"{self.address_string()} - {format % args}")


def main() -> None:
    setup_logging()
    server = HTTPServer(("0.0.0.0", settings.port), HelloHandler)
    f_log(f"Serving on port {settings.port}", level="start")
    server.serve_forever()


if __name__ == "__main__":
    main()
