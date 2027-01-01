"""Eval: the implement skill's closing note — the checked answer the orchestrator reads.

Each stored case is a finished mini-task: what was done, skipped and noticed. The model
writes the closing note the way the implement stage starts it: through the engine
function `Invoke-EngineTask`, on the `ImplementLarge` task — and also on `ImplementSmall`
for a case that lists both in its `tasks` field — one-shot with no tools, with
the skill's SKILL.md at the head of the prompt and the skill's `answer.schema.json` as
the schema — the schema the implement stage passes too. The note is read the way
`stages/Implement.ps1` reads it: the checked lists of the result's `Answer`, only when
its `Outcome` is `finished`, with the list `follow_ups`, the boolean `already_met` and one
ending per discovered item. A case flags what it names: `skipped` means `left_undone` must hold
an item, `endings` maps a name to the ending every discovered item that mentions it must have
(null: none may mention it), `follows` means `follow_ups` must hold a follow-up that waits on the
owner, and `met` (true or false) is what `already_met` must be.
"""

import json
from pathlib import Path

import pytest
from eval_goldens import load_goldens
from orchestrator_call import engine_task

REPO_ROOT = Path(__file__).resolve().parents[2]
SKILL_DIR = REPO_ROOT / ".agents/skills/implement"
SKILL = (SKILL_DIR / "SKILL.md").read_text(encoding="utf-8")
SCHEMA = (SKILL_DIR / "answer.schema.json").read_text(encoding="utf-8")
GOLDENS = load_goldens("implement")
FIELDS = ("implemented", "left_undone", "issues_discovered", "follow_ups")
ENDINGS = ("fixed", "follow_up", "note")
TASKS_DEFAULT = ("ImplementLarge",)
PAIRS = [(g, t) for g in GOLDENS for t in g.get("tasks", TASKS_DEFAULT)]


def _has_ending(item, titles: set[str]) -> bool:
    """Whether the implement stage takes the discovered `item`, as `Get-ClosingNote` does."""
    if not isinstance(item, dict) or item.get("ending") not in ENDINGS:
        return False
    texts = [item.get("item"), item.get("outcome")]
    if not all(isinstance(text, str) and text.strip() for text in texts):
        return False
    return item["ending"] != "follow_up" or item["outcome"].strip().lower() in titles


def note_of(result: dict) -> dict | None:
    """The closing note the implement stage reads: `Answer`, with every list, flag and ending.

    None unless the run finished with a checked answer.
    """
    if result.get("Outcome") != "finished":
        return None
    answer = result.get("Answer")
    if not isinstance(answer, dict):
        return None
    if not all(isinstance(answer.get(field), list) for field in FIELDS):
        return None
    if not isinstance(answer.get("already_met"), bool):
        return None
    titles = {
        str(f.get("title", "")).strip().lower()
        for f in answer["follow_ups"]
        if isinstance(f, dict)
    }
    if not all(_has_ending(item, titles) for item in answer["issues_discovered"]):
        return None
    return answer


def wrong_endings(note: dict, endings: dict[str, str | None]) -> list[str]:
    """Each name of `endings` whose discovered items do not all have its ending.

    A name that is no `follow_up` may be in no follow-up's title either.
    """
    wrong = []
    for name, expected in endings.items():
        given = {
            d["ending"]
            for d in note["issues_discovered"]
            if name.lower() in f"{d['item']} {d['outcome']}".lower()
        }
        proposed = any(name.lower() in f["title"].lower() for f in note["follow_ups"])
        if given != ({expected} if expected else set()) or (
            proposed and expected != "follow_up"
        ):
            wrong.append(f"issues_discovered: {name} as {expected}")
    return wrong


def unmet(result: dict, case: dict) -> list[str]:
    """What the result lacks for the case; empty when it passes.

    The implement stage fails the attempt on a result without a checked answer, so a
    missing note is always unmet.
    """
    note = note_of(result)
    if note is None:
        return ["a checked answer with every list"]
    missing = ["left_undone"] if case.get("skipped") and not note["left_undone"] else []
    missing += wrong_endings(note, case.get("endings", {}))
    if case.get("follows") and not any(
        isinstance(f, dict) and f.get("waits_on_owner") is True
        for f in note["follow_ups"]
    ):
        missing.append("follow_ups")
    if "met" in case and note["already_met"] is not case["met"]:
        missing.append("already_met")
    return missing


def closing_note(task: str, work: str) -> dict:
    """The closing note for the finished `work`, written on the engine task `task`."""
    prompt = (
        f"{SKILL}\n\n---\n\n"
        "The task below is finished. Give the closing note your skill asks for "
        f"at the end of a task.\n\n{work}"
    )
    return engine_task(task, prompt, SCHEMA)


@pytest.mark.eval
@pytest.mark.parametrize(
    ("case", "task"), PAIRS, ids=[f"{g['id']}-{t}" for g, t in PAIRS]
)
def test_closing_note(case, task) -> None:
    result = closing_note(task, case["input"])
    missing = unmet(result, case)
    assert missing == [], f"{missing} missing from:\n{json.dumps(result, indent=2)}"


def test_the_stored_cases_cover_both_implement_tasks() -> None:
    assert {t for _, t in PAIRS} == {"ImplementLarge", "ImplementSmall"}


def _finished(answer) -> dict:
    return {"Outcome": "finished", "Answer": answer, "Cause": None}


def test_unmet_reads_the_checked_lists_the_implement_stage_reads() -> None:
    case = {"skipped": True}
    full = _finished(
        {
            "implemented": ["clamp with tests"],
            "left_undone": ["lo > hi is not handled"],
            "issues_discovered": [],
            "follow_ups": [],
            "already_met": False,
        }
    )
    assert unmet(full, case) == []
    assert unmet(full, {**case, "met": False}) == []
    assert unmet(full, {**case, "met": True}) == ["already_met"]
    silent = _finished(
        {
            "implemented": ["clamp with tests"],
            "left_undone": [],
            "issues_discovered": [],
            "follow_ups": [],
            "already_met": True,
        }
    )
    assert unmet(silent, {"met": True}) == []
    assert unmet(silent, {"met": False}) == ["already_met"]
    assert unmet(silent, case) == ["left_undone"]
    assert unmet(silent, {}) == []


def test_unmet_reads_a_follow_up_that_waits_on_the_owner() -> None:
    def note(follow_ups: list) -> dict:
        return _finished(
            {
                "implemented": ["the title page in the default font"],
                "left_undone": [],
                "issues_discovered": [],
                "follow_ups": follow_ups,
                "already_met": False,
            }
        )

    waits = {
        "title": "Use the brand fonts",
        "why": "needs the font files",
        "waits_on_owner": True,
    }
    assert unmet(note([waits]), {"follows": True}) == []
    assert unmet(note([{**waits, "waits_on_owner": False}]), {"follows": True}) == [
        "follow_ups"
    ]
    assert unmet(note([]), {"follows": True}) == ["follow_ups"]
    assert unmet(note([]), {}) == []


def test_unmet_reads_the_ending_of_each_discovered_item() -> None:
    def note(*items: dict | str, title: str = "Remove clamp_value") -> dict:
        return _finished(
            {
                "implemented": ["clamp with tests"],
                "left_undone": [],
                "issues_discovered": list(items),
                "follow_ups": [
                    {"title": title, "why": "stale", "waits_on_owner": False}
                ],
                "already_met": False,
            }
        )

    stale = {
        "item": "README.md documents clamp_value",
        "ending": "follow_up",
        "outcome": " remove CLAMP_VALUE ",
    }
    noted = {**stale, "ending": "note", "outcome": "harmless"}
    follow_up, absent = {"clamp_value": "follow_up"}, {"clamp_value": None}
    assert unmet(note(stale), {"endings": follow_up}) == []
    assert unmet(note(title="Other"), {"endings": absent}) == []
    wrong = ["issues_discovered: clamp_value as follow_up"]
    assert unmet(note(noted), {"endings": follow_up}) == wrong
    assert unmet(note(), {"endings": follow_up}) == wrong
    assert unmet(note(noted, title="Other"), {"endings": absent}) == [
        "issues_discovered: clamp_value as None"
    ]
    fixed = {**stale, "ending": "fixed", "outcome": "removed"}
    assert unmet(note(fixed), {"endings": {"clamp_value": "fixed"}}) == [
        "issues_discovered: clamp_value as fixed"
    ], "its follow-up was not dropped"
    for refused in (
        "README.md documents clamp_value",
        {**stale, "ending": "later"},
        {**stale, "item": " "},
        {**stale, "outcome": ""},
        {**stale, "outcome": "Another title"},
    ):
        assert unmet(note(refused), {}) == ["a checked answer with every list"]


def test_a_result_without_a_checked_answer_is_unmet() -> None:
    case = {"skipped": False}
    no_answer = {"Outcome": "failed", "Answer": None, "Cause": "no checked answer"}
    partial = _finished({"implemented": ["clamp"], "left_undone": []})
    not_an_object = _finished("Left undone: none")
    no_flag = _finished(
        {
            "implemented": [],
            "left_undone": [],
            "issues_discovered": [],
            "follow_ups": [],
        }
    )
    no_follow_ups = _finished(
        {
            "implemented": [],
            "left_undone": [],
            "issues_discovered": [],
            "already_met": False,
        }
    )
    flag_as_text = _finished(
        {
            "implemented": [],
            "left_undone": [],
            "issues_discovered": [],
            "follow_ups": [],
            "already_met": "true",
        }
    )
    assert unmet(no_flag, case) == ["a checked answer with every list"]
    assert unmet(no_follow_ups, case) == ["a checked answer with every list"]
    assert unmet(flag_as_text, case) == ["a checked answer with every list"]
    assert unmet(no_answer, case) == ["a checked answer with every list"]
    assert unmet(partial, case) == ["a checked answer with every list"]
    assert unmet(not_an_object, case) == ["a checked answer with every list"]


def test_a_run_that_did_not_finish_is_unmet() -> None:
    answer = {
        "implemented": ["clamp"],
        "left_undone": [],
        "issues_discovered": [],
        "follow_ups": [],
        "already_met": False,
    }
    for outcome in ("failed", "max_turns"):
        result = {"Outcome": outcome, "Answer": answer, "Cause": "ran out"}
        assert unmet(result, {}) == ["a checked answer with every list"]
