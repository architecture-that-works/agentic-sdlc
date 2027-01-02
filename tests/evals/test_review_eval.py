"""Eval: how a review ends — merge, follow-ups, extra round, back to implement, or held.
The evidence text and the ending come from the stage's own functions (`stages/Review.ps1`).
Cases come in twins, one line apart (tests/evals/README.md). Each runs three times and every ending
must be right, so a reviewer that is right only some of the time fails.
"""

import json
import re
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import pytest
from eval_goldens import load_goldens
from orchestrator_call import engine_task, run_in_orchestrator

REPO_ROOT = Path(__file__).resolve().parents[2]
SKILL_DIR = REPO_ROOT / ".agents/skills/review"
SKILL = (SKILL_DIR / "SKILL.md").read_text(encoding="utf-8")
SCHEMA = (SKILL_DIR / "answer.schema.json").read_text(encoding="utf-8")
IMPLEMENT_SKILL = REPO_ROOT / ".agents/skills/implement/SKILL.md"
RULE_HEADING = "### What you discover"
GOLDENS = load_goldens("review")
CASES = {case["id"]: case for case in GOLDENS}
RUNS = 3

_EVIDENCE = """
    $case = $env:EVAL_CASE | ConvertFrom-Json
    @{ text = Format-ReviewEvidence -Criteria $case.criteria -Weakened $case.weakened `
        -OldCodePasses $case.old_code_passes -OwnerDecisions $case.owner_decisions } | ConvertTo-Json -Compress
"""

_ENDINGS = """
    $endings = foreach ($row in ($env:EVAL_RESULTS | ConvertFrom-Json)) {
        $end = Get-ReviewRunResult -Outcome $row.result.Outcome -Cause $row.result.Cause -Answer $row.result.Answer `
            -Criteria $row.case.criteria -Weakened $row.case.weakened -OldCodePasses $row.case.old_code_passes `
            -ExtraRound unspent
        switch ($end.Name) {
            'extra_round' { 'extra round' }
            'approved' {
                if ($end.NeedsOwner.Count -gt 0) { 'held' } elseif ($end.FollowUps.Count -gt 0) { 'follow-ups' } else { 'merge' }
            }
            { $_ -in 'rejected', 'not_proven' } { 'back' }
            default { "no ending: $($end.Name)" }
        }
    }
    @{ endings = @($endings) } | ConvertTo-Json -Compress
"""


def endings_of(results: list[tuple[dict, dict]]) -> list[str]:
    rows = [{"case": case, "result": result} for case, result in results]
    answer = run_in_orchestrator(_ENDINGS, env={"EVAL_RESULTS": json.dumps(rows)})
    return answer["endings"]


def same_pull_request_rule() -> str:
    """Put in the prompt because a model without tools cannot open the file the skill points to."""
    text = IMPLEMENT_SKILL.read_text(encoding="utf-8")
    found = re.search(rf"^{RULE_HEADING}$.*?(?=^##)", text, re.MULTILINE | re.DOTALL)
    if found is None:
        raise ValueError(f"no heading {RULE_HEADING!r} in {IMPLEMENT_SKILL}")
    return found.group().strip()


def review(case: dict, evidence: str) -> dict:
    prompt = (
        f"{SKILL}\n\n---\n\n"
        f"From .agents/skills/implement/SKILL.md:\n\n{same_pull_request_rule()}\n\n---\n\n"
        "The one extra round of this pull request is not spent.\n\n"
        "Review this change. You have no tools: judge it from the text below. The lines "
        "of the diff count as files you read.\n\n"
        f"{case['input']}\n\n{evidence}"
    )
    return engine_task("Review", prompt, SCHEMA)


@pytest.mark.eval
@pytest.mark.parametrize("case", GOLDENS, ids=list(CASES))
def test_review_ending(case) -> None:
    evidence = run_in_orchestrator(_EVIDENCE, env={"EVAL_CASE": json.dumps(case)})
    with ThreadPoolExecutor(max_workers=RUNS) as pool:
        results = list(pool.map(lambda _: review(case, evidence["text"]), range(RUNS)))
    endings = endings_of([(case, result) for result in results])
    wrong = [
        f"{ending}:\n{json.dumps(result, indent=2)}"
        for ending, result in zip(endings, results, strict=True)
        if ending != case["ending"]
    ]
    assert not wrong, (
        f"{len(wrong)} of {RUNS} reviews did not end in {case['ending']}:\n\n"
        + "\n\n--- next result ---\n\n".join(wrong)
    )


def _answer(case: dict, **changes) -> dict:
    """By default an approval that proves and accounts for everything."""
    answer = {
        "verdict": "approved",
        "report": "Looks good.",
        "criteria": [
            {
                "id": f"C{n}",
                "criterion": text,
                "asks_unchanged": False,
                "proof": [{"file": "src/a.py", "line": 1}],
            }
            for n, text in enumerate(case["criteria"], start=1)
        ],
        "accounted": [
            {"id": w["Id"], "reason": "Another test covers it."}
            for w in case["weakened"]
        ],
        "needs_owner": [],
        "fix_now": [],
        "follow_ups": [],
    }
    return {"Outcome": "finished", "Answer": {**answer, **changes}, "Cause": None}


def test_the_ending_is_the_review_stages_own_decision() -> None:
    clean, empty, removed = (
        CASES[name] for name in ("clean", "empty-test", "removed-test")
    )
    only_proof = _answer(empty)
    only_proof["Answer"]["criteria"][0]["proof"] = [
        {"test": empty["old_code_passes"][0]}
    ]
    entry = {
        "kind": "stored data is deleted or can no longer be read",
        "description": "Old carts are dropped.",
    }
    fix = {"title": "Name the limit", "why": "The docstring says 50."}
    later = {"title": "Read every page", "why": "30 only.", "waits_on_owner": False}
    unfinished = {**_answer(clean), "Outcome": "max_turns"}
    no_answer = {"Outcome": "no_answer", "Answer": None, "Cause": "no checked answer"}
    expected = [
        ((clean, _answer(clean)), "merge"),
        ((clean, _answer(clean, verdict="rejected", report="APPROVED")), "back"),
        ((clean, _answer(clean, criteria=[])), "back"),
        ((empty, only_proof), "back"),
        ((removed, _answer(removed)), "merge"),
        ((removed, _answer(removed, accounted=[])), "back"),
        ((clean, _answer(clean, needs_owner=[entry])), "held"),
        ((clean, _answer(clean, fix_now=[fix])), "extra round"),
        ((clean, _answer(clean, fix_now=[fix], needs_owner=[entry])), "extra round"),
        ((clean, _answer(clean, follow_ups=[later])), "follow-ups"),
        ((clean, _answer(clean, follow_ups=[later], needs_owner=[entry])), "held"),
        ((clean, unfinished), "no ending: turns_spent"),
        ((clean, no_answer), "no ending: no_answer"),
    ]
    assert endings_of([row for row, _ in expected]) == [end for _, end in expected]


def test_the_prompt_holds_the_same_pull_request_rule() -> None:
    assert "when all four hold" in same_pull_request_rule()


def test_the_review_cases_are_twins() -> None:
    """One line tells a case from its twin: a line of the change, or the owner's decision."""
    for case in GOLDENS:
        twin = CASES[case["twin"]]
        assert case["ending"] != twin["ending"], case["id"]
        assert "merge" in (case["ending"], twin["ending"]), case["id"]
        assert case["criteria"] == twin["criteria"], case["id"]
        lines, others = case["input"].splitlines(), twin["input"].splitlines()
        assert len(lines) == len(others), case["id"]
        apart = sum(a != b for a, b in zip(lines, others, strict=True))
        decided = case["owner_decisions"] != twin["owner_decisions"]
        assert apart + decided == 1, case["id"]
