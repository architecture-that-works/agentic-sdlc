"""Logging for all modules: call setup_logging() once at start-up, then f_log().
The profile decides what the console shows: PRD stage markers, warnings and errors; TEST every INFO
message; DEBUG everything, with module names.
"""

import logging
import textwrap
import time
from enum import StrEnum
from functools import wraps

from src.config import settings

# Between INFO=20 and WARNING=30
STAGE = 25
logging.addLevelName(STAGE, "STAGE")


class LogLevel(StrEnum):
    DEBUG = "debug"
    INFO = "info"
    WARNING = "warning"
    ERROR = "error"
    CRITICAL = "critical"
    START = "start"
    PROCESS = "process"
    SUCCESS = "success"
    STORE = "store"
    REGISTER = "register"
    COMPLETE = "complete"
    GATE_FAIL = "gate_fail"


STAGE_EMOJI: dict[LogLevel, str] = {
    LogLevel.START: "🚀",
    LogLevel.PROCESS: "⚙️",
    LogLevel.SUCCESS: "✅",
    LogLevel.STORE: "💾",
    LogLevel.REGISTER: "📦",
    LogLevel.COMPLETE: "🎉",
    LogLevel.GATE_FAIL: "🚫",
}

_STAGE_LEVELS: set[LogLevel] = set(STAGE_EMOJI)

_PROFILE_LEVELS: dict[str, int] = {
    "PRD": STAGE,
    "TEST": logging.INFO,
    "DEBUG": logging.DEBUG,
}

_PROFILE_FORMATS: dict[str, str] = {
    "PRD": "%(message)s",
    "TEST": "%(asctime)s - %(levelname)s - %(message)s",
    "DEBUG": "%(asctime)s - %(levelname)s - %(name)s - %(message)s",
}

_is_configured: bool = False

# Replace "app" with your project name
_logger = logging.getLogger("app")


class IndentedFormatter(logging.Formatter):
    """For the log file, where a long line is hard to read."""

    def format(self, record: logging.LogRecord) -> str:
        return _wrap(super().format(record), settings.log_line_width)


def _wrap(formatted: str, width: int) -> str:
    parts = formatted.split(" - ", 2)
    if len(parts) < 3 or len(formatted) <= width:
        return formatted

    prefix = f"{parts[0]} - {parts[1]} - "
    wrapped = textwrap.fill(
        parts[2],
        width=width - len(prefix),
        initial_indent="",
        subsequent_indent=" " * len(prefix),
        break_long_words=False,
        break_on_hyphens=False,
    )
    lines = wrapped.split("\n")
    lines[0] = prefix + lines[0]
    return "\n".join(lines)


def _active_profile(requested: str | None, configured: str) -> str:
    active = requested or configured
    return active if active in _PROFILE_LEVELS else "PRD"


def setup_logging(profile: str | None = None) -> None:
    """Runs once: a later call changes nothing. The file always records DEBUG, whatever the profile."""
    global _is_configured
    if _is_configured:
        return

    active_profile = _active_profile(profile, settings.log_profile)

    for handler in _logger.handlers[:]:
        _logger.removeHandler(handler)
    _logger.setLevel(logging.DEBUG)
    _logger.propagate = True

    console_handler = logging.StreamHandler()
    console_handler.setLevel(_PROFILE_LEVELS[active_profile])
    console_handler.setFormatter(
        logging.Formatter(fmt=_PROFILE_FORMATS[active_profile], datefmt="%H:%M:%S")
    )
    _logger.addHandler(console_handler)

    settings.log_dir.mkdir(parents=True, exist_ok=True)
    file_handler = logging.FileHandler(
        filename=settings.log_dir / "application.log",
        mode="a",
        encoding="utf-8",
    )
    file_handler.setLevel(logging.DEBUG)
    file_handler.setFormatter(
        IndentedFormatter(
            fmt="%(asctime)s - %(levelname)s - %(name)s - %(message)s",
            datefmt="%Y-%m-%d %H:%M:%S",
        )
    )
    _logger.addHandler(file_handler)

    for noisy in ("httpx", "urllib3", "git"):
        logging.getLogger(noisy).setLevel(logging.WARNING)

    _is_configured = True


def _ensure_setup() -> None:
    """Lets f_log() work without an explicit setup_logging() call."""
    if not _is_configured:
        setup_logging()


def _log_plan(
    message: str,
    level: str | LogLevel,
    sep_before: str | None,
    sep_after: str | None,
    width: int,
) -> tuple[int, list[str], bool]:
    try:
        level = LogLevel(level)
    except ValueError:
        level = LogLevel.INFO

    if level in _STAGE_LEVELS:
        log_level = STAGE
        formatted = f"{STAGE_EMOJI[level]} {message}"
    else:
        log_level = logging.getLevelName(level.upper())
        formatted = message

    lines = [sep_before * width] if sep_before is not None else []
    lines.append(formatted)
    if sep_after is not None:
        lines.append(sep_after * width)
    return log_level, lines, level in (LogLevel.ERROR, LogLevel.CRITICAL)


def f_log(
    message: str,
    level: str | LogLevel = LogLevel.INFO,
    raise_exc: bool = False,
    sep_before: str | None = None,
    sep_after: str | None = None,
) -> None:
    """``raise_exc`` raises only for "error" and "critical"; a separator fills the line."""
    _ensure_setup()
    log_level, lines, raisable = _log_plan(
        message, level, sep_before, sep_after, settings.log_separator_width
    )
    for line in lines:
        _logger.log(log_level, line)
    if raise_exc and raisable:
        raise RuntimeError(message)


def f_log_calls(separator: str = "-"):
    def decorator(func):
        @wraps(func)
        def wrapper(*args, **kwargs):
            f_log(f"Start {func.__name__}()", sep_before=separator)
            result = func(*args, **kwargs)
            f_log(f"End   {func.__name__}()", sep_after=separator)
            return result

        return wrapper

    return decorator


_start_times: dict[str, float] = {}

_ReportLine = tuple[str, LogLevel, str | None, str | None]


def _execution_report(
    project: str, start: bool, started: float | None, now: float
) -> list[_ReportLine]:
    name = project.upper()
    if start:
        return [(f"Start of {name}.", LogLevel.INFO, "=", "=")]
    end: _ReportLine = (f"End of {name}.", LogLevel.INFO, "=", "-")
    if started is None:
        warning = "No start time recorded. Call f_log_execution(start=True) first."
        return [end, (warning, LogLevel.WARNING, None, "=")]
    elapsed = now - started
    total = f"Total execution time: {elapsed:.2f}s ({elapsed / 60:.2f} min)"
    return [end, (total, LogLevel.INFO, None, "=")]


def f_log_execution(project: str, start: bool = True) -> None:
    """Call with ``start=True`` first; the later call logs the time since then."""
    now = time.time()
    if start:
        _start_times[project] = now
    started = None if start else _start_times.pop(project, None)
    for message, level, before, after in _execution_report(
        project, start, started, now
    ):
        f_log(message, level=level, sep_before=before, sep_after=after)
