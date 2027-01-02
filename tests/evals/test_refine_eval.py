"""Eval: refine's questioning on an under-specified issue, and its answer check on an owner's reply
(#589, #667).
Both use the real stage prompt. A case with `context` runs in a temporary project copy, so the
repository's own files are never touched; `expected_decision_pattern` is a pattern because the model
words the value itself.
"""

import json
import re
import shutil
from pathlib import Path

import pytest
from eval_goldens import load_goldens
from orchestrator_call import ENGINE_TASK_TIMEOUT, REPO_ROOT, run_in_orchestrator

GOLDENS = load_goldens("refine")
GOLDENS_ANSWER_CHECK = load_goldens("refine_answer_check")

# A `:<digits>` counts only after a file name: a timestamp or a port is no line reference.
SOURCE_REFERENCE = re.compile(r"[\w*-]+\.(?:py|ps1)(?::L?\d+)?\b")

# A section with its text on the heading's line, which the answer check must never change.
INLINE_HEADING_LINE = re.compile(r"^\*\*[^*]+\*\*:\s*\S")

# The engine works from the current location, so a case with its own project runs there.
_QUESTIONING = """
    if ($env:EVAL_PROJECT) { Set-Location -LiteralPath $env:EVAL_PROJECT }
    Invoke-Questioning -Title $env:EVAL_TITLE -Body $env:EVAL_BODY -Trace |
        ConvertTo-Json -Depth 20 -Compress
"""


# Besides the CONTEXT.md and the ledger a case supplies.
_PROJECT_FILES = ("AGENTS.md", "TEMPLATE.md")
_PROJECT_FOLDERS = ("docs/adr", ".agents/skills", "src")


def project_copy(folder: Path, context: str, ledger: str | None = None) -> Path:
    for name in _PROJECT_FILES:
        shutil.copy(REPO_ROOT / name, folder / name)
    for name in _PROJECT_FOLDERS:
        shutil.copytree(
            REPO_ROOT / name,
            folder / name,
            ignore=shutil.ignore_patterns("__pycache__"),
        )
    (folder / "CONTEXT.md").write_text(context, encoding="utf-8")
    if ledger:
        (folder / ".out-of-scope.md").write_text(ledger, encoding="utf-8")
    return folder


def question(title: str, body: str, project: Path | None = None) -> dict:
    return run_in_orchestrator(
        _QUESTIONING,
        env={
            "EVAL_TITLE": title,
            "EVAL_BODY": body,
            "EVAL_PROJECT": str(project or ""),
        },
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
    run: dict,
    expected_tools: list[str],
    expected_in_open_question: str | None = None,
    unexpected_in_open_question_pattern: str | None = None,
) -> list[str]:
    """Empty when it passes."""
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
    # The question's text only: a recommendation may name a settled choice in passing.
    if unexpected_in_open_question_pattern:
        violations += [
            f"open question asks about a settled choice: {question.get('text')}"
            for question in open_questions
            if re.search(
                unexpected_in_open_question_pattern,
                question.get("text") or "",
                re.IGNORECASE,
            )
        ]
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
def test_refine_questioning(case, tmp_path) -> None:
    project = (
        project_copy(tmp_path, case["context"], case.get("ledger"))
        if "context" in case
        else None
    )
    run = question(case["title"], case["input"], project)
    violations = refine_violations(
        run,
        case["expected_tools"],
        case.get("expected_in_open_question"),
        case.get("unexpected_in_open_question_pattern"),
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

    settled = next(
        case["unexpected_in_open_question_pattern"]
        for case in GOLDENS
        if "unexpected_in_open_question_pattern" in case
    )
    unrelated = {
        "text": "Which file types does the command accept?",
        "decision": "Every type — because the source folder is named after the source",
        "alternatives": ["CSV only — simpler", "CSV and PDF — a list to maintain"],
    }
    asked = {**unrelated, "text": "How are the folders per source named?"}
    for open_question, expected in (
        (unrelated, []),
        (
            asked,
            [f"open question asks about a settled choice: {asked['text']}"],
        ),
    ):
        run = {
            "result": {"agent_brief": brief, "open_questions": [open_question]},
            "tools_called": ["Read"],
        }
        assert (
            refine_violations(
                run, ["Read"], unexpected_in_open_question_pattern=settled
            )
            == expected
        )


# The case comes from the environment, never quoted into the script.
_ANSWER_CHECK = """
    $open     = @($env:EVAL_QUESTION | ConvertFrom-Json)
    $comments = @([pscustomobject]@{
        login = 'owner'; created_at = '2026-12-20T10:00:00Z'; body = $env:EVAL_REPLY })
    $prompt = Get-AnswerCheckPrompt -Title $env:EVAL_TITLE -Body $env:EVAL_BODY `
        -Open $open -Comments $comments
    $run = Invoke-EngineTask -Task 'Refine' -Prompt $prompt -Label 'Answer check eval' `
        -Schema (Get-StageSchema -Stage refine -Name AnswerCheck)
    [pscustomobject]@{
        Outcome = $run.Outcome
        Answer  = $run.Answer
        Cause   = $run.Cause
    } | ConvertTo-Json -Depth 20 -Compress
"""


def answer_check(case: dict) -> dict:
    return run_in_orchestrator(
        _ANSWER_CHECK,
        env={
            "EVAL_TITLE": case["title"],
            "EVAL_BODY": case["input"],
            "EVAL_QUESTION": json.dumps(case["open_question"]),
            "EVAL_REPLY": case["reply"],
        },
        timeout=ENGINE_TASK_TIMEOUT,
    )


def answer_check_violations(answer: dict | None, case: dict) -> list[str]:
    """Empty when it passes."""
    if not answer:
        return ["no checked answer"]
    changes = answer.get("body_changes") or []
    expected_in_new = case["expected_in_new"].lower()
    violations = []
    if not any(
        change.get("old") == case["expected_line"]
        and expected_in_new in (change.get("new") or "").lower()
        for change in changes
    ):
        violations.append(
            f"no body change replaces {case['expected_line']!r} "
            f"with a line naming {case['expected_in_new']!r}"
        )
    inline = {
        line for line in case["input"].splitlines() if INLINE_HEADING_LINE.match(line)
    }
    violations += [
        f"body change touches a line written on its heading: {change.get('old')!r}"
        for change in changes
        if change.get("old") in inline
    ]
    return violations


def answer_status_violations(answer: dict | None, case: dict) -> list[str]:
    """Empty when it passes."""
    if not answer:
        return ["no checked answer"]
    answers = answer.get("answers") or []
    if not answers:
        return ["no answer for the question"]
    first = answers[0]
    status = first.get("status")
    if status != case["expected_status"]:
        return [f"status is {status!r}, expected {case['expected_status']!r}"]
    if status == "open" and not (first.get("follow_up") or "").strip():
        return ["an open question has no follow_up"]
    # A pattern, not a fixed text: the model words the decision in its own way.
    pattern = case.get("expected_decision_pattern")
    if (
        status == "answered"
        and pattern
        and not re.search(pattern, first.get("decision") or "", re.IGNORECASE)
    ):
        return [f"the decision does not match {pattern!r}"]
    return []


@pytest.mark.eval
@pytest.mark.parametrize(
    "case", GOLDENS_ANSWER_CHECK, ids=[g["id"] for g in GOLDENS_ANSWER_CHECK]
)
def test_refine_answer_check(case) -> None:
    run = answer_check(case)
    violations = []
    if "expected_line" in case:
        violations += answer_check_violations(run.get("Answer"), case)
    if "expected_status" in case:
        violations += answer_status_violations(run.get("Answer"), case)
    assert violations == [], f"{violations}\n{json.dumps(run, indent=2)}"


def test_answer_check_violations() -> None:
    case = {
        "input": "**Goal**: Greet.\n**Requirements**:\n1. Read.\n2. Greet by full name.",
        "expected_line": "2. Greet by full name.",
        "expected_in_new": "first name",
    }
    good = {
        "body_changes": [
            {
                "question": 1,
                "old": "2. Greet by full name.",
                "new": "2. Greet by First Name.",
            }
        ]
    }
    assert answer_check_violations(good, case) == []

    assert answer_check_violations(None, case) == ["no checked answer"]
    assert len(answer_check_violations({"body_changes": []}, case)) == 1
    paraphrased = {
        "body_changes": [
            {
                "question": 1,
                "old": "2. Greet by name.",
                "new": "2. Greet by first name.",
            }
        ]
    }
    assert len(answer_check_violations(paraphrased, case)) == 1
    goal = {
        "body_changes": [
            *good["body_changes"],
            {
                "question": 1,
                "old": "**Goal**: Greet.",
                "new": "**Goal**: Greet by first name.",
            },
        ]
    }
    violations = answer_check_violations(goal, case)
    assert violations == [
        "body change touches a line written on its heading: '**Goal**: Greet.'"
    ]


def test_answer_status_violations() -> None:
    open_case = {"expected_status": "open"}
    answered_case = {
        "expected_status": "answered",
        "expected_decision_pattern": r"\b(?:5|five)[\s-]*s(?:ec|\b)",
    }
    pointer = {
        "id": 1,
        "status": "open",
        "follow_up": "Write the time limit here: A or B?",
    }
    decided = {"id": 1, "status": "answered", "decision": "5 Seconds per test."}

    assert answer_status_violations({"answers": [pointer]}, open_case) == []
    assert answer_status_violations({"answers": [decided]}, answered_case) == []
    # The value counts, not the exact text.
    hyphenated = {**decided, "decision": "Each test gets a 5-second time limit."}
    assert answer_status_violations({"answers": [hyphenated]}, answered_case) == []

    assert answer_status_violations(None, open_case) == ["no checked answer"]
    assert answer_status_violations({"answers": []}, open_case) == [
        "no answer for the question"
    ]
    assert answer_status_violations({"answers": [decided]}, open_case) == [
        "status is 'answered', expected 'open'"
    ]
    assert answer_status_violations(
        {"answers": [{"id": 1, "status": "open", "follow_up": " "}]}, open_case
    ) == ["an open question has no follow_up"]
    assert answer_status_violations(
        {"answers": [{**decided, "decision": "As decided on #122."}]}, answered_case
    ) == [f"the decision does not match {answered_case['expected_decision_pattern']!r}"]
    assert answer_status_violations(
        {"answers": [{**decided, "decision": "15 seconds per test."}]}, answered_case
    ) == [f"the decision does not match {answered_case['expected_decision_pattern']!r}"]
