"""Guards for .github/workflows/ci.yml — the one rule for .github/checks/.

The `checks` job runs every `check-*.ps1` in the folder by pattern, so a new
check is a new file and no check is named in the workflow. Static text checks
(no YAML library, no pwsh) so they run on every CI runner and in every
project.
"""

import re
from pathlib import Path

ROOT = Path(__file__).parents[2]
WORKFLOW = ROOT / ".github" / "workflows" / "ci.yml"
CHECKS = ROOT / ".github" / "checks"
CONFIG = ROOT / ".github" / "orchestrator" / "lib" / "Config.ps1"


def _code() -> str:
    """The workflow without comment lines."""
    text = WORKFLOW.read_text(encoding="utf-8")
    return "\n".join(
        line for line in text.splitlines() if not line.lstrip().startswith("#")
    )


def _job_names() -> list[str]:
    jobs = _code().split("\njobs:\n", 1)[1]
    return re.findall(r"^  ([A-Za-z0-9_-]+):\s*$", jobs, re.MULTILINE)


def _job(name: str) -> str:
    """Text of one top-level job, up to the next job header."""
    jobs = _code().split("\njobs:\n", 1)[1]
    match = re.search(
        rf"^  {re.escape(name)}:\s*\n(.*?)(?=^  [A-Za-z0-9_-]+:\s*$|\Z)",
        jobs,
        re.MULTILINE | re.DOTALL,
    )
    assert match, f"no job named {name!r} in ci.yml"
    return match.group(1)


def test_no_job_is_named_guards() -> None:
    assert "guards" not in _job_names()


def test_checks_job_runs_the_folder_by_pattern() -> None:
    job = _job("checks")
    assert ".github/checks" in job
    assert "'check-*.ps1'" in job
    assert job.count("- name:") + job.count("- run:") + job.count("- uses:") == 2, (
        "the checks job is one checkout and one step that runs the folder"
    )


def test_no_check_is_named_in_the_workflow() -> None:
    """A hand-written list drifts from the folder; the pattern cannot."""
    code = _code()
    named = [c.name for c in CHECKS.glob("*.ps1") if c.name in code]
    assert not named, f"ci.yml names {named}; run them by pattern instead"


def test_checks_job_has_full_history_on_pull_requests() -> None:
    """check-module-map compares the pull request with its base branch."""
    job = _job("checks")
    assert "github.event_name == 'pull_request'" in job
    assert "fetch-depth: 0" in job


def test_test_job_has_full_history_and_origin_head() -> None:
    """test.ps1 scopes Pester by the merge-base with origin/HEAD, from local git only.

    Without either, every project pull request falls back to the full Pester run.
    """
    job = _job("test")
    steps = re.split(r"^      - ", job, flags=re.MULTILINE)[1:]
    checkout = next(s for s in steps if s.startswith("uses: actions/checkout@"))
    assert "fetch-depth: 0" in checkout
    set_head = [s for s in steps if "git remote set-head origin" in s]
    assert set_head, "the test job sets origin/HEAD before the full test command"
    assert "github.event.repository.default_branch" in set_head[0]
    test_step = next(i for i, s in enumerate(steps) if "test.ps1" in s)
    assert steps.index(set_head[0]) < test_step, "origin/HEAD is set before the run"


def test_folder_holds_only_checks() -> None:
    """Anything in the folder that is not a check-*.ps1 would never run."""
    stray = [
        p.name for p in CHECKS.iterdir() if not re.fullmatch(r"check-.+\.ps1", p.name)
    ]
    assert not stray, f".github/checks/ holds files CI never runs: {stray}"


def test_every_check_says_what_it_guards() -> None:
    """Line 1 is #Requires; the SYNOPSIS opens with the one sentence on what it guards."""
    for check in sorted(CHECKS.glob("check-*.ps1")):
        lines = check.read_text(encoding="utf-8").splitlines()
        assert lines[0] == "#Requires -Version 7.0", check.name
        synopsis = lines.index(".SYNOPSIS")
        assert lines[synopsis + 1].strip().startswith("Guards "), check.name


def _required_checks() -> list[str]:
    """RequiredChecks in lib/Config.ps1 — the one list (#373), read as plain text."""
    text = CONFIG.read_text(encoding="utf-8")
    match = re.search(r"^\s*RequiredChecks\s*=\s*@\(([^)]*)\)", text, re.MULTILINE)
    assert match, "no RequiredChecks list in lib/Config.ps1"
    return re.findall(r"'([^']+)'", match.group(1))


def test_required_checks_are_jobs_of_the_workflow() -> None:
    """A required status no job reports blocks every merge on main."""
    required = _required_checks()
    assert required, "RequiredChecks in lib/Config.ps1 is empty"
    assert "checks" in required
    missing = [name for name in required if name not in _job_names()]
    assert not missing, f"RequiredChecks names checks no job reports: {missing}"


def test_test_step_takes_its_limit_from_the_repository_variable() -> None:
    """A project tunes the test limit with TEST_TIMEOUT_MINUTES, not a template edit."""
    job = _job("test")
    steps = re.split(r"^      - ", job, flags=re.MULTILINE)[1:]
    runs = [s for s in steps if ".github/orchestrator/test.ps1" in s]
    assert len(runs) == 1, "the test job runs the full test command in one step"
    limit = re.search(r"^\s+timeout-minutes:\s*(.+?)\s*$", runs[0], re.MULTILINE)
    assert limit, "the test step has no timeout-minutes"
    assert re.fullmatch(
        r"\$\{\{\s*fromJSON\(vars\.TEST_TIMEOUT_MINUTES \|\| '\d+'\)\s*\}\}",
        limit.group(1),
    ), f"timeout-minutes is {limit.group(1)!r}, not the variable with a default"
    assert not re.search(r"^    timeout-minutes:", job, re.MULTILINE), (
        "the limit is the step's, not a job-level timeout"
    )


def test_audit_job_runs_the_dependency_audit_command() -> None:
    """One definition: the audit job and local CI run audit.ps1; nothing runs pip-audit."""
    steps = re.split(r"^      - ", _job("audit"), flags=re.MULTILINE)[1:]
    runs = [s for s in steps if ".github/orchestrator/audit.ps1" in s]
    assert len(runs) == 1, "the audit job runs the dependency audit command in one step"
    direct = [name for name in _job_names() if "pip-audit" in _job(name)]
    assert not direct, f"jobs {direct} run pip-audit directly; run audit.ps1 instead"


def _eval_paths() -> dict[str, str]:
    """Every PATHS_<NAME> regex of the eval-scope job, by NAME (SHARED included)."""
    found = re.findall(
        r"^\s+PATHS_(\w+):\s*'([^']*)'", _job("eval-scope"), re.MULTILINE
    )
    assert found, "the eval-scope job names no PATHS_* regex"
    return dict(found)


def _eval_targets_fired(changed: list[str]) -> set[str]:
    """The eval targets a pull request changing these paths fires, as eval-scope decides.

    The job greps the changed paths line by line: a PATHS_SHARED match fires every
    target, and a PATHS_<TARGET> match fires that target.
    """
    paths = _eval_paths()
    targets = {name.lower() for name in paths if name != "SHARED"}

    def hit(pattern: str) -> bool:
        return any(re.search(pattern, path) for path in changed)

    if hit(paths["SHARED"]):
        return targets
    return {
        name.lower()
        for name, pattern in paths.items()
        if name != "SHARED" and hit(pattern)
    }


ENGINE_CONFIG = ".github/orchestrator/lib/EngineConfig.ps1"
GENERAL_CONFIG = ".github/orchestrator/lib/Config.ps1"


def test_paths_shared_names_the_engine_settings_file_not_the_general_one() -> None:
    """The engine settings file is the shared eval trigger; the general table is not (#636)."""
    shared = _eval_paths()["SHARED"]
    assert re.search(shared, ENGINE_CONFIG), (
        f"PATHS_SHARED does not match {ENGINE_CONFIG}"
    )
    assert not re.search(shared, GENERAL_CONFIG), (
        f"PATHS_SHARED matches {GENERAL_CONFIG}"
    )
    assert (ROOT / ENGINE_CONFIG).is_file(), f"{ENGINE_CONFIG} is missing"


def test_a_change_to_the_general_settings_alone_fires_no_eval() -> None:
    """A board, label or timeout edit runs no eval: no eval reads lib/Config.ps1."""
    assert _eval_targets_fired([GENERAL_CONFIG]) == set()


def test_a_change_to_the_engine_settings_fires_every_eval() -> None:
    """A model or tier edit in lib/EngineConfig.ps1 runs every eval target."""
    fired = _eval_targets_fired([GENERAL_CONFIG, ENGINE_CONFIG])
    assert fired == {"commit", "refine", "review", "implement"}


def _orchestrator_jobs() -> dict[str, str]:
    """Every job of orchestrator.yml by name, comment lines dropped."""
    text = (ROOT / ".github" / "workflows" / "orchestrator.yml").read_text(
        encoding="utf-8"
    )
    code = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("#"))
    jobs = code.split("\njobs:\n", 1)[1]
    parts = re.split(r"^  ([A-Za-z0-9_-]+):\s*$", jobs, flags=re.MULTILINE)
    return dict(zip(parts[1::2], parts[2::2]))


def test_orchestrator_jobs_that_run_tests_set_origin_head_after_checkout() -> None:
    """implement and ship (and any job naming test.ps1) must set origin/HEAD (#638).

    Without it test.ps1 falls back to the full Pester run in every project.
    """
    jobs = _orchestrator_jobs()
    names = {"implement", "ship"} | {n for n, t in jobs.items() if "test.ps1" in t}
    for name in sorted(names):
        assert name in jobs, f"no job named {name!r} in orchestrator.yml"
        steps = re.split(r"^      - ", jobs[name], flags=re.MULTILINE)[1:]
        checkout = next(
            i for i, s in enumerate(steps) if s.startswith("uses: actions/checkout@")
        )
        set_head = [
            i
            for i, s in enumerate(steps)
            if "git remote set-head origin" in s
            and "github.event.repository.default_branch" in s
        ]
        assert set_head, f"job {name} checks out without git remote set-head origin"
        assert checkout < set_head[0], f"job {name} sets origin/HEAD before checkout"
        later = [
            i
            for i, s in enumerate(steps)
            if "Orchestrator.psd1" in s or "test.ps1" in s
        ]
        assert all(set_head[0] < i for i in later), (
            f"job {name} runs the orchestrator before origin/HEAD is set"
        )
