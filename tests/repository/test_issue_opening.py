"""Every issue an agent's work leads to is opened through one path (#536).

The orchestrator's stages and library open an issue only through `New-AgentIssue`
(`lib/GitHub.ps1`): one REST POST with a title and a body, never a label. No agent opens
one: the plan skill teaches no `gh issue create` and no `--label`. The hand-run sync
Command, which pushes the owner's own ISSUES.md blocks, is outside this rule.
"""

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
ORCHESTRATOR = ROOT / ".github" / "orchestrator"
PLAN_SKILL = ROOT / ".agents" / "skills" / "plan"
ISSUE_POST = re.compile(r"repos/\$KanbanRepo/issues\"\s+--method\s+POST")


def _module_sources() -> list[Path]:
    return [
        ORCHESTRATOR / "Orchestrator.psm1",
        *sorted((ORCHESTRATOR / "lib").glob("*.ps1")),
        *sorted((ORCHESTRATOR / "stages").glob("*.ps1")),
        *sorted((ORCHESTRATOR / "engines").glob("*.ps1")),
    ]


def _function_holding(text: str, index: int) -> str:
    names = re.findall(r"^function\s+([\w-]+)", text[:index], re.MULTILINE)
    return names[-1] if names else ""


def test_the_module_opens_an_issue_only_through_new_agent_issue() -> None:
    posts = []
    for path in _module_sources():
        text = path.read_text(encoding="utf-8")
        assert "gh issue create" not in text, (
            f"{path.name} opens an issue with gh issue create"
        )
        posts += [
            (path.name, _function_holding(text, m.start()))
            for m in ISSUE_POST.finditer(text)
        ]
    assert posts == [("GitHub.ps1", "New-AgentIssue")]


def test_new_agent_issue_sends_a_title_and_a_body_only() -> None:
    text = (ORCHESTRATOR / "lib" / "GitHub.ps1").read_text(encoding="utf-8")
    post = next(line for line in text.splitlines() if ISSUE_POST.search(line))
    fields = re.findall(r"-[fF] \"(\w+)=", post)
    assert fields == ["title", "body"]
    assert "label" not in post.lower()


def test_no_plan_skill_file_teaches_labelling_or_opening_an_issue() -> None:
    for path in sorted(PLAN_SKILL.glob("*")):
        text = path.read_text(encoding="utf-8")
        assert "--label" not in text, f"{path.name} shows --label"
        assert "gh issue create" not in text, f"{path.name} shows gh issue create"
