"""Eval: refine's questioning — the orchestrator-side example.

Each stored case is an under-specified issue. The eval calls the questioning
(`Invoke-Questioning -Trace`) inside the orchestrator module, so it exercises the real
stage prompt, and gets back its result with the tools it called. The check reads both:
every tool the case expects was called (Rule 1, codebase first); every open question has
a recommendation and two alternatives (Rule 2); the agent brief names no source file
or line (Rule 4); and a case with `expected_in_open_question` has an open question that
names that value (a choice an Architectural Constraint reserves for the owner).
"""

import json
import re

import pytest
from eval_goldens import load_goldens
from orchestrator_call import ENGINE_TASK_TIMEOUT, run_in_orchestrator

GOLDENS = load_goldens("refine")

# A file name ending in .py or .ps1, with its `:<line>` reference if any (`Util.ps1:113`).
# A `:<digits>` counts only after such a name: a timestamp (`2026-11-21T10:15`) or a
# port (`localhost:8080`) in a brief is not a line reference.
SOURCE_REFERENCE = re.compile(r"[\w*-]+\.(?:py|ps1)(?::L?\d+)?\b")

# The title and body come from the environment (EVAL_TITLE, EVAL_BODY), never quoted
# into the script.
_QUESTIONING = """
    Invoke-Questioning -Title $env:EVAL_TITLE -Body $env:EVAL_BODY -Trace |
        ConvertTo-Json -Depth 20 -Compress
"""


def question(title: str, body: str) -> dict:
    """Run the questioning with -Trace: { result: <the checked answer>, tools_called: [...] }."""
    return run_in_orchestrator(
        _QUESTIONING,
        env={"EVAL_TITLE": title, "EVAL_BODY": body},
        timeout=ENGINE_TASK_TIMEOUT,
    )


def _strings(value: object) -> list[str]:
    if isinstance(value, str):
        return [value]
    if isinstance(value, dict):
        return [s for v in value.values() for s in _strings(v)]
    if isinstance(value, list):
        return [s for v in value for s in _strings(v)]
    return []


def refine_violations(
    run: dict, expected_tools: list[str], expected_in_open_question: str | None = None
) -> list[str]:
    """The rules the questioning breaks; empty when it passes."""
    result = run["result"]
    open_questions = result.get("open_questions") or []
    violations = [
        f"expected tool not called: {tool}"
        for tool in expected_tools
        if tool not in run["tools_called"]
    ]
    if expected_in_open_question and not any(
        expected_in_open_question.lower() in text.lower()
        for question in open_questions
        for text in _strings(
            [question.get(k) for k in ("text", "decision", "alternatives")]
        )
    ):
        violations.append(f"no open question names: {expected_in_open_question}")
    for question in open_questions:
        alternatives = [a for a in question.get("alternatives") or [] if a.strip()]
        if not (question.get("decision") or "").strip() or len(alternatives) != 2:
            violations.append(
                f"open question lacks a recommendation and two alternatives: "
                f"{question.get('text')!r}"
            )
    violations += [
        f"agent brief names a source file or line: {match!r}"
        for text in _strings(result.get("agent_brief"))
        for match in SOURCE_REFERENCE.findall(text)
    ]
    return violations


@pytest.mark.eval
@pytest.mark.parametrize("case", GOLDENS, ids=[g["id"] for g in GOLDENS])
def test_refine_questioning(case) -> None:
    run = question(case["title"], case["input"])
    violations = refine_violations(
        run, case["expected_tools"], case.get("expected_in_open_question")
    )
    assert violations == [], f"{violations}\n{json.dumps(run, indent=2)}"


def test_refine_violations() -> None:
    brief = {
        "feature_name": "rate-limit",
        "problem_statement": "The server is overloaded by bursts of requests.",
        "interfaces": [
            "A request to localhost:8080 over the limit gets 429 with Retry-After."
        ],
        "timestamp": "2026-11-21T10:15:00Z",
        "constraints": ["Standard library first (TEMPLATE.md); ADR-001."],
    }
    question = {
        "text": "Limit per client or globally?",
        "decision": "Per client IP — because one client causes the bursts",
        "alternatives": ["Global — simpler", "Per token — needs auth"],
    }
    cloud = {
        "text": "Provision a managed Postgres for the results?",
        "decision": "A Postgres container from the root compose.yaml — enough locally",
        "alternatives": [
            "Azure Database for PostgreSQL, smallest size, West Europe",
            "SQLite file — no service at all",
        ],
    }
    good = {
        "result": {"agent_brief": brief, "open_questions": [question, cloud]},
        "tools_called": ["Glob", "Read"],
    }
    assert refine_violations(good, ["Read"]) == []
    assert refine_violations(good, ["Read"], "azure") == []

    bad = {
        "result": {
            "agent_brief": {**brief, "tracer_bullet": "Wrap do_GET in src/main.py:12"},
            "open_questions": [{**question, "alternatives": ["Global"]}],
        },
        "tools_called": ["Glob"],
    }
    assert len(refine_violations(bad, ["Read"])) == 3
    violations = refine_violations(bad, ["Read"], "Azure")
    assert len(violations) == 4
    assert "no open question names: Azure" in violations
