"""Guards for .github/workflows/orchestrator.yml — the orchestrator, run unattended.

Static checks (no gh/pwsh needed) so they run on every CI runner.
"""

import re
from pathlib import Path

from workflow_text import without_comments

ROOT = Path(__file__).parents[2]
WORKFLOW = ROOT / ".github" / "workflows" / "orchestrator.yml"
CONFIG = ROOT / ".github" / "orchestrator" / "lib" / "Config.ps1"
JOBS = (
    "refine",
    "comment",
    "implement",
    "ship",
    "pr-closed",
    "issue-closed",
    "conflict-rounds",
    "reconcile",
    "pr-resolve",
    "pr-feedback",
)
# The one job that signs in as nobody: it runs the PR's own workflow, so it holds no secret.
RELAY = "pr-review-relay"
TOKEN_ACTION = re.compile(
    r"uses: actions/create-github-app-token@[0-9a-f]{40} # v\d+\.\d+\.\d+$",
    re.MULTILINE,
)


def _job(name: str) -> str:
    """Text of one top-level job, up to the next job header or its section divider.

    Every job in orchestrator.yml is introduced by a `  # ── Name ──` divider. Stopping at
    one matters: without it a job absorbed the *next* job's leading comment, so
    describing one job's rules in prose made assertions about the job above it
    fail — which is what adding the reconcile job's comment block did to
    test_any_feature_pr_close_reconciles_the_issue (#278).
    """
    text = WORKFLOW.read_text(encoding="utf-8")
    match = re.search(
        rf"^  {name}:\n(.*?)(?=^  [\w-]+:\n|^  # ──|\Z)",
        text,
        re.MULTILINE | re.DOTALL,
    )
    assert match, f"job {name!r} not found"
    return match.group(1)


def _run_name() -> str:
    """The top-level `run-name:` value, its folded lines included."""
    text = WORKFLOW.read_text(encoding="utf-8")
    match = re.search(r"^run-name:(.*?)(?=^\S)", text, re.MULTILINE | re.DOTALL)
    assert match, "orchestrator.yml sets no run-name"
    return match.group(1)


def test_each_run_is_named_for_its_stage():
    """The Actions list reads like the state machine: a run is named for the job its
    trigger starts and the issue it works on, not only the issue's title (#442)."""
    run_name = _run_name()
    for stage in (
        "refine",
        "implement",
        "comment",
        "pr-comment",
        "pr-review",
        "feedback",
        "closed",
        "pr-closed",
        "reconcile",
    ):
        assert f"'{stage}" in run_name, stage
    assert "github.event.issue.number" in run_name
    assert "github.event.pull_request.number" in run_name
    assert "inputs.stage" in run_name and "inputs.issue_number" in run_name


def test_agent_backlog_label_starts_implementation():
    """agent:backlog is the go signal: adding the label runs implement → review → ship."""
    implement = _job("implement")
    assert "github.event.action == 'labeled'" in implement
    assert "github.event.label.name == 'agent:backlog'" in implement


def test_every_new_issue_is_refined():
    refine = _job("refine")
    assert "github.event.action == 'opened'" in refine
    assert "!contains(github.event.issue.labels.*.name, 'human:decision')" not in refine


def test_a_strangers_issue_never_starts_refine():
    """On a public repo anyone can open an issue, so the opened trigger checks the author
    like the comment job does (#312). It lets a bot through, because the orchestrator's
    App opens an epic's child issues; the module's door turns away any other bot."""
    refine = _job("refine")
    assert '["OWNER","MEMBER","COLLABORATOR"]' in refine
    assert "github.event.issue.author_association" in refine
    assert "github.event.issue.user.type == 'Bot'" in refine


def test_no_bot_comment_starts_a_run():
    """The App writes every orchestrator comment in a workflow, as a bot: the comment
    router never runs on a bot's comment, so the orchestrator never starts itself."""
    comment = _job("comment")
    assert "github.event.comment.user.type != 'Bot'" in comment


def test_owner_comment_re_refines_or_retries():
    """A comment from someone with write access is now handled by the central comment
    router job, not the refine job. The router calls Invoke-Orchestration -From comment
    which dispatches to refine, retry, revise, or ack based on the live state label."""
    text = WORKFLOW.read_text(encoding="utf-8")
    assert re.search(r"issue_comment:\s*\n\s*types: \[created\]", text)
    comment = _job("comment")
    for guard in (
        "github.event_name == 'issue_comment'",
        "!github.event.issue.pull_request",
        '["OWNER","MEMBER","COLLABORATOR"]',
        "github.event.comment.author_association",
        "!startsWith(github.event.comment.body, '🤖')",
        "!startsWith(github.event.comment.body, '·')",
    ):
        assert guard in comment, guard
    assert "Invoke-Orchestration -From comment" in comment, (
        "comment job must call the central router"
    )


def test_no_decision_child_issues():
    text = WORKFLOW.read_text(encoding="utf-8")
    assert "options: [refine, implement, ship, feedback]" in text


def test_a_closed_issue_is_cleared_without_the_model():
    """An issue closed by hand leaves the board cleanly (#522): the closed event runs
    the issue-closed job, named `closed #<n>`, one per issue at a time. It only reads
    the issue, removes labels, moves the board item and posts one note, so it stores no
    credentials, installs no engine and holds no model token; no other job reacts to
    the closed event. A second step, run whatever the clearing did, starts the
    implement queue when the close freed a waiting agent:backlog issue (#652)."""
    text = WORKFLOW.read_text(encoding="utf-8")
    types = re.search(r"issues:\s*\n\s*types: \[([^\]]*)\]", text)
    assert types, "issues trigger not found"
    assert [t.strip() for t in types.group(1).split(",")] == [
        "opened",
        "labeled",
        "closed",
    ]
    run_name = _run_name()
    closed = run_name.index("github.event.action == 'closed'")
    assert "format('closed #{0} {1}'" in run_name
    assert closed < run_name.index("format('implement #{0} {1}'")
    job = _job("issue-closed")
    assert "if: github.event_name == 'issues' && github.event.action == 'closed'" in job
    group = re.search(r"concurrency:\s*\n\s*group: (.+)$", job, re.MULTILINE)
    assert group and group.group(1) == "issue-closed-${{ github.event.issue.number }}"
    assert "cancel-in-progress: false" in job
    checkouts = job.count("actions/checkout@")
    assert checkouts == 1
    assert job.count("persist-credentials: false") == checkouts
    assert "Complete-ClosedIssue -IssueNumber" in job
    assert "Start-UnblockedQueue -IssueNumber" in job
    start = job.index("- name: Start the queue an unblocked issue waits in")
    assert job.index("- name: Clear the closed issue") < start
    step = job[start:].split("\n      - ", 1)[0]
    assert re.search(r"^\s+if: always\(\)$", step, re.MULTILINE)
    assert "Start-UnblockedQueue -IssueNumber" in step
    assert "CLAUDE_CODE_OAUTH_TOKEN" not in job
    assert "npm install" not in job
    for other in ("refine", "implement", "comment"):
        assert "'closed'" not in _job(other), other


def test_ship_runs_only_on_the_owners_dispatch():
    """Ship once ran on the agent:reviewing label, which review sets before it
    approves — a cancelled or crashed run could then merge an unreviewed PR."""
    ship = _job("ship")
    assert (
        "if: github.event_name == 'workflow_dispatch' && inputs.stage == 'ship'" in ship
    )
    assert "agent:reviewing" not in ship


def test_any_feature_pr_close_reconciles_the_issue():
    """Any feature-branch PR's closed event reconciles its issue — merged outside
    the orchestrator, merged by Invoke-Ship, or a held PR the owner merged — so a direct
    `gh pr merge` still lands the issue on agent:shipped (#252). The job skips only
    an issue Test-IssueShipped already reports as shipped, not merely an unheld or
    a previously-failed one (#266/#275)."""
    text = WORKFLOW.read_text(encoding="utf-8")
    assert re.search(r"pull_request:\s*\n\s*types: \[closed\]", text)
    job = _job("pr-closed")
    assert "github.event.pull_request.head.repo.full_name == github.repository" in job
    assert "startsWith(github.event.pull_request.head.ref, 'feature/')" in job
    assert "Test-IssueShipped" in job
    assert "agent:failed" not in job
    assert "human:approval" not in job
    assert "Complete-HeldPR" in job


def test_the_pr_closed_job_stores_no_credentials_and_runs_no_model():
    """Reconciling a closed PR only sets labels and posts comments through gh, so
    the job never pushes (#349): every checkout is credential-free, and nothing that
    existed only for the old post-merge CONTEXT.md update — a second credentialed
    checkout, the Claude CLI, a git identity, the Claude token — is left."""
    job = _job("pr-closed")
    checkouts = job.count("actions/checkout@")
    assert checkouts >= 1
    assert job.count("persist-credentials: false") == checkouts
    assert "token: ${{ secrets.GH_TOKEN }}" not in job
    assert "CLAUDE_CODE_OAUTH_TOKEN" not in job
    assert "npm install" not in job
    assert "git config" not in job


def test_every_merge_checks_the_held_prs_for_a_conflict():
    """After every merged feature-branch PR, whoever merged it, the conflict-rounds
    job starts a round for each held PR that now conflicts (#374). It is a job of
    its own, not a step behind pr-closed's shipped-issue gate, so the orchestrator's own
    merge — whose issue is already agent:shipped — runs it too."""
    job = _job("conflict-rounds")
    pr_closed = _job("pr-closed")
    for guard in (
        "github.event_name == 'pull_request'",
        "github.event.pull_request.merged == true",
        "github.event.pull_request.head.repo.full_name == github.repository",
        "startsWith(github.event.pull_request.head.ref, 'feature/')",
    ):
        assert guard in job
    assert "always()" in job and "needs: pr-closed" in job
    assert "Start-ConflictRounds -MergedPR" in job
    assert "steps.reconcile" not in job
    # pr-closed is unchanged: its gate still guards only Complete-HeldPR.
    assert "Start-ConflictRounds" not in pr_closed
    assert "github.event.pull_request.merged == true" not in pr_closed


def test_conflict_checks_run_one_at_a_time_and_store_no_credentials():
    """Two merges close together must not both see an issue at human:approval and
    start two rounds, so every run shares one group, whatever the PR. The probe only
    reads fetched refs, so git stores no credentials (#349)."""
    job = _job("conflict-rounds")
    group = re.search(r"concurrency:\s*\n\s*group: (\S+)", job)
    assert group and group.group(1) == "conflict-rounds"
    assert "cancel-in-progress: false" in job
    assert "fetch-depth: 0" in job
    checkouts = job.count("actions/checkout@")
    assert checkouts == 1
    assert job.count("persist-credentials: false") == checkouts
    assert "token: ${{ secrets.GH_TOKEN }}" not in job
    assert "CLAUDE_CODE_OAUTH_TOKEN" not in job
    assert "npm install" not in job


def _step(job: str, name: str) -> str:
    """Text of one step of a job's text, from its `- name:` line to the next step."""
    match = re.search(
        rf"^      - name: {re.escape(name)}\n(.*?)(?=^      - |\Z)",
        job,
        re.MULTILINE | re.DOTALL,
    )
    assert match, f"step {name!r} not found"
    return match.group(1)


def test_recovery_runs_after_every_drain_and_closed_pr_without_the_model():
    """Recovery does not wait on the hourly schedule alone, which GitHub drops or
    delays: the drain at the end of every implement run and every closed feature-branch
    PR end with the recovery pass, whatever the steps before them did (#518). Neither
    resumes a pause, so neither holds the model token or installs the engine."""
    drain = _step(_job("implement"), "Drain remaining backlog")
    assert "always()" in drain
    assert "Complete-ImplementRun -ResolvedIssue" in drain
    pr_closed = _job("pr-closed")
    after = _step(pr_closed, "Re-enter what nothing is working on")
    assert "if: always()" in after
    assert "Invoke-Reconciliation -AfterRun" in after
    for step in (drain, after):
        assert "CLAUDE_CODE_OAUTH_TOKEN" not in step
        assert "npm install" not in step
    # The drain takes the implement job's second sign-in (#665); pr-closed signs in once.
    assert "GH_TOKEN: ${{ steps.app-token-save.outputs.token }}" in drain
    assert "GH_TOKEN: ${{ steps.app-token.outputs.token }}" in after
    # pr-closed's gate still guards only Complete-HeldPR.
    assert "steps.reconcile" not in after


def test_implement_and_ship_share_one_concurrency_group():
    """An implement run ships in-process and the owner's manual ship dispatch merges too,
    so the two jobs wait in one serial queue: neither starts while the other runs."""
    groups = {}
    for name in ("implement", "ship"):
        job = _job(name)
        group = re.search(r"concurrency:\s*\n\s*group: (\S+)", job)
        assert group, f"job {name!r} declares no concurrency group"
        assert "cancel-in-progress: false" in job
        groups[name] = group.group(1)
    assert groups["implement"] == groups["ship"]


def test_a_comment_on_a_held_issue_does_not_trigger_refine():
    """The refine job no longer handles issue_comment events at all — the central
    comment router job is the sole issue_comment consumer. A comment on a
    human:approval issue triggers the router, which dispatches to 'revise' via
    Invoke-Orchestration -From comment, never to refine directly."""
    refine = _job("refine")
    assert "github.event_name == 'issue_comment'" not in refine, (
        "refine job if: must not condition on issue_comment — the comment job handles all comments"
    )


def test_comment_job_routes_owner_comment():
    """The comment job is the sole issue_comment consumer and calls the central router."""
    comment = _job("comment")
    assert "github.event_name == 'issue_comment'" in comment
    assert "Invoke-Orchestration -From comment" in comment
    assert '["OWNER","MEMBER","COLLABORATOR"]' in comment
    assert "github.event.comment.author_association" in comment
    assert "!startsWith(github.event.comment.body, '🤖')" in comment
    assert "!startsWith(github.event.comment.body, '·')" in comment
    assert "KANBAN_ISSUE" in comment


def test_refine_job_has_no_issue_comment_trigger():
    """After moving all comment routing to the comment job, the refine job must
    not trigger on issue_comment — that path is gone (#297)."""
    refine = _job("refine")
    assert "github.event_name == 'issue_comment'" not in refine, (
        "refine job if: must not use issue_comment — the comment job is the sole consumer"
    )


def test_orchestrator_comment_skipped_in_comment_job():
    """The 🤖/· prefix filter prevents the orchestrator from reacting to its own
    comments and must be present in the comment job's if: condition."""
    comment = _job("comment")
    assert "startsWith(github.event.comment.body, '🤖')" in comment
    assert "startsWith(github.event.comment.body, '·')" in comment


def test_no_secret_in_workflow_level_env():
    """GH_TOKEN and CLAUDE_CODE_OAUTH_TOKEN must not appear in the workflow-level
    env block — they must be scoped to the individual steps that use them."""
    text = WORKFLOW.read_text(encoding="utf-8")
    # Extract lines between the top-level "env:" key and the first "jobs:" line.
    top_env_lines: list[str] = []
    in_top_env = False
    for line in text.splitlines():
        if re.match(r"^env:\s*$", line):
            in_top_env = True
            continue
        if in_top_env:
            if re.match(r"^[a-zA-Z]", line):
                break
            top_env_lines.append(line)

    top_env = "\n".join(top_env_lines)
    assert "GH_TOKEN" not in top_env, (
        "GH_TOKEN must not appear in the workflow-level env block"
    )
    assert "CLAUDE_CODE_OAUTH_TOKEN" not in top_env, (
        "CLAUDE_CODE_OAUTH_TOKEN must not appear in the workflow-level env block"
    )


def test_installer_steps_precede_credentialed_checkouts():
    """Every uv or npm install step must appear before any actions/checkout step
    that stores credentials (i.e. one without persist-credentials: false).

    pr-closed and reconcile use a credential-free checkout, so their installs
    never run with a PAT stored in git config.
    """
    text = WORKFLOW.read_text(encoding="utf-8")

    # Split into job blocks (text between "  <job>:" headers).
    job_blocks = re.split(r"^  # ──.*$", text, flags=re.MULTILINE)

    # Match each block to its job name via its first "  <name>:" line.
    job_name_re = re.compile(r"^\s{2}([a-zA-Z][a-zA-Z0-9_-]*):\s*$", re.MULTILINE)

    for block in job_blocks:
        m = job_name_re.search(block)
        if not m:
            continue
        job_name = m.group(1)

        # Split the block into individual steps at "      - " boundaries (6 spaces).
        steps = re.split(r"(?=^      - )", block, flags=re.MULTILINE)

        credentialed_checkout_indices: list[int] = []
        installer_indices: list[int] = []

        _secret_names = (
            "GH_TOKEN",
            "CLAUDE_CODE_OAUTH_TOKEN",
        )

        for idx, step in enumerate(steps):
            is_checkout = "actions/checkout" in step
            has_no_creds = "persist-credentials: false" in step
            is_installer = bool(re.search(r"\buv\b", step)) or "npm install" in step

            if is_checkout and not has_no_creds:
                credentialed_checkout_indices.append(idx)
            if is_installer:
                installer_indices.append(idx)
                # Installer steps must not carry any known secret in their env block.
                for secret in _secret_names:
                    assert secret not in step, (
                        f"job '{job_name}': installer step (index {idx}) "
                        f"has secret '{secret}' in its env"
                    )

        for inst_idx in installer_indices:
            for co_idx in credentialed_checkout_indices:
                assert inst_idx < co_idx, (
                    f"job '{job_name}': installer step (index {inst_idx}) appears "
                    f"after credentialed checkout (index {co_idx})"
                )


def _steps(job: str) -> list[str]:
    """The steps of one job, in order, without comment lines."""
    body = without_comments(job).split("    steps:\n", 1)[1]
    return [step for step in re.split(r"(?=^      - )", body, flags=re.MULTILINE)[1:]]


def test_every_job_signs_in_as_the_app_first():
    """Every job calls GitHub, so each starts with the token step: the token is made from
    the App's client id and key by GitHub's own action, pinned to a commit."""
    client_id = re.search(r"AppClientIdVariable = '(\w+)'", CONFIG.read_text("utf-8"))
    assert client_id, "AppClientIdVariable not found in Config.ps1"
    for name in JOBS:
        steps = _steps(_job(name))
        assert "id: app-token" in steps[0], name
        assert TOKEN_ACTION.search(steps[0]), name
        assert f"client-id: ${{{{ vars.{client_id.group(1)} }}}}" in steps[0], name
        assert "private-key: ${{ secrets.GH_APP_PRIVATE_KEY }}" in steps[0]
        # No owner or repositories input: the token reaches this repository only.
        assert "owner:" not in steps[0] and "repositories:" not in steps[0], name


def _token_steps(job: str) -> list[str]:
    """The steps of one job that make an App token, in order."""
    return [step for step in _steps(job) if TOKEN_ACTION.search(step)]


def test_the_private_key_is_named_in_the_token_steps_only():
    """The App's private key reaches only the steps that make a token: one per job, and
    in the implement job a second after its build step (#665)."""
    for name in JOBS:
        for step in _steps(_job(name)):
            if "GH_APP_PRIVATE_KEY" in step:
                assert TOKEN_ACTION.search(step), f"{name}: {step.splitlines()[0]}"
    code = without_comments(WORKFLOW.read_text(encoding="utf-8"))
    tokens = sum(len(_token_steps(_job(name))) for name in JOBS)
    assert code.count("GH_APP_PRIVATE_KEY") == tokens
    for name in JOBS:
        expected = 2 if name == "implement" else 1
        assert len(_token_steps(_job(name))) == expected, name


def test_the_implement_job_signs_in_again_after_its_build():
    """A build may outlast the first token's hour: after the build step, whatever its
    outcome, the implement job makes a second token with the same action, client id and
    key, and its last step takes it. The first token reaches that step only as the value
    it tests, and the build's outcome tells it whether to save (#665)."""
    job = _job("implement")
    steps = _steps(job)
    names = [step.splitlines()[0] for step in steps]
    build = next(i for i, n in enumerate(names) if "Run implement" in n)
    again = next(i for i, step in enumerate(steps) if "id: app-token-save" in step)
    drain = next(i for i, n in enumerate(names) if "Drain remaining backlog" in n)
    assert build < again < drain
    assert "id: build" in steps[build]
    first, second = _token_steps(job)
    assert first == steps[0]
    assert second == steps[again]
    assert "always()" in steps[again]
    assert "steps.resolve.outputs.issue_number != ''" in steps[again]
    for line in ("client-id:", "private-key:"):
        value = [ln for ln in first.splitlines() if line in ln]
        assert value and value == [ln for ln in second.splitlines() if line in ln], line
    assert "owner:" not in second and "repositories:" not in second
    assert "CLAUDE_CODE_OAUTH_TOKEN" not in steps[again]
    stored = set(re.findall(r"secrets\.(\w+)", steps[build]))
    assert stored == {"CLAUDE_CODE_OAUTH_TOKEN", "GH_BOARD_TOKEN"}
    last = steps[drain]
    assert "GH_TOKEN: ${{ steps.app-token-save.outputs.token }}" in last
    assert "GH_APP_SLUG: ${{ steps.app-token-save.outputs.app-slug }}" in last
    assert "FIRST_TOKEN: ${{ steps.app-token.outputs.token }}" in last
    assert "BUILD_OUTCOME: ${{ steps.build.outcome }}" in last
    assert "-BuildOutcome $env:BUILD_OUTCOME" in last


def test_the_board_token_reaches_exactly_the_steps_that_can_reach_the_board():
    """Every step that can change an issue's state or read the board takes the board token in
    its own env, and no other step does (#721)."""
    line = "\n          GH_BOARD_TOKEN: ${{ secrets.GH_BOARD_TOKEN }}\n"
    holders = [
        (name, step.splitlines()[0].split("- name: ")[-1])
        for name in (*JOBS, RELAY)
        for step in _steps(_job(name))
        if line in step
    ]
    recover = "Re-enter what nothing is working on"
    assert sorted(holders) == sorted(
        [
            (
                "refine",
                "Refine (refine → architect → plan → grant agent:backlog when ready)",
            ),
            ("comment", "Route comment"),
            ("pr-feedback", "Route the feedback"),
            ("implement", "Run implement → review loop → ship"),
            ("implement", "Drain remaining backlog"),
            ("ship", "Ship"),
            ("issue-closed", "Clear the closed issue"),
            ("pr-closed", "Ship or fail the issue"),
            ("pr-closed", recover),
            ("conflict-rounds", "Start a round for each held PR that now conflicts"),
            ("reconcile", "Is anything stuck or paused?"),
            ("reconcile", recover),
        ]
    )
    code = without_comments(WORKFLOW.read_text(encoding="utf-8"))
    assert code.count("secrets.GH_BOARD_TOKEN") == len(holders)


def test_the_merge_mode_reaches_exactly_the_steps_that_plan_commit_or_ship():
    """MERGE_MODE is set on the step itself, so nothing an earlier step wrote to the job's
    environment replaces it, and on no other step, job or the workflow (#743)."""
    line = "\n          MERGE_MODE: ${{ vars.MERGE_MODE }}\n"
    holders = [
        (name, step.splitlines()[0].split("- name: ")[-1])
        for name in (*JOBS, RELAY)
        for step in _steps(_job(name))
        if line in step
    ]
    assert sorted(holders) == sorted(
        [
            (
                "refine",
                "Refine (refine → architect → plan → grant agent:backlog when ready)",
            ),
            ("comment", "Route comment"),
            ("pr-feedback", "Route the feedback"),
            ("implement", "Run implement → review loop → ship"),
            ("implement", "Drain remaining backlog"),
            ("ship", "Ship"),
        ]
    )
    code = without_comments(WORKFLOW.read_text(encoding="utf-8"))
    assert code.count("MERGE_MODE") == 2 * len(holders)


def test_no_step_reads_a_stored_github_token():
    """Every call to GitHub takes the job's App token: no step reads GH_TOKEN from the
    secrets, and every GH_TOKEN and credentialed checkout reads a token step's output,
    with the slug of the same token step."""
    code = without_comments(WORKFLOW.read_text(encoding="utf-8"))
    assert "secrets.GH_TOKEN" not in code
    # The relay's run token may only dispatch a workflow (its own test, below).
    code = code.replace(without_comments(_job(RELAY)), "")
    tokens = re.findall(r"^\s+(?:GH_TOKEN|token): (.+)$", code, re.MULTILINE)
    assert tokens
    made = {"app-token", "app-token-save"}
    assert set(tokens) <= {f"${{{{ steps.{i}.outputs.token }}}}" for i in made}
    for name in JOBS:
        for step in _steps(_job(name)):
            if "Orchestrator.psd1" in step or "orchestrator.ps1" in step:
                slug = re.search(
                    r"GH_APP_SLUG: \$\{\{ steps\.([\w-]+)\.outputs\.app-slug \}\}",
                    step,
                )
                assert slug and slug.group(1) in made, f"{name}: {step.splitlines()[0]}"
                token = re.search(r"GH_TOKEN: \$\{\{ steps\.([\w-]+)\.", step)
                assert token and token.group(1) == slug.group(1), name


def test_feedback_on_a_feature_pr_is_routed_as_an_owner_comment():
    """The owner reviews a held PR where it lives (#537): a conversation comment on a PR
    and a submitted review start a route; an inline comment belongs to its review, so
    pull_request_review_comment is no trigger. The comment job still ignores PR comments:
    pr-resolve takes them, with the comment job's author filters."""
    text = WORKFLOW.read_text(encoding="utf-8")
    assert re.search(r"pull_request_review:\s*\n\s*types: \[submitted\]", text)
    assert "pull_request_review_comment" not in without_comments(text)
    assert "!github.event.issue.pull_request" in _job("comment")
    resolve = _job("pr-resolve")
    for guard in (
        "(github.event_name == 'workflow_dispatch' && inputs.stage == 'feedback')",
        "github.event.issue.pull_request &&",
        "github.event.issue.state == 'open'",
        '["OWNER","MEMBER","COLLABORATOR"]',
        "github.event.comment.user.type != 'Bot'",
        "!startsWith(github.event.comment.body, '🤖')",
        "!startsWith(github.event.comment.body, '·')",
    ):
        assert guard in resolve, guard
    assert "Resolve-PRIssue -PRNumber" in resolve
    feedback = _job("pr-feedback")
    assert "needs: pr-resolve" in feedback
    assert "needs.pr-resolve.outputs.issue != '0'" in feedback
    assert (
        "Invoke-Orchestration -From comment -IssueNumber ([int]$env:KANBAN_ISSUE) "
        "-PRNumber ([int]$env:PR_NUMBER) -ReviewId" in feedback
    )


def test_a_review_only_relays_to_the_default_branch():
    """pull_request_review runs the workflow of the PR's merge ref, which a held PR may
    have changed. The job it starts holds no secret, no App token and no checkout, and
    its run token may only dispatch: it dispatches stage=feedback on the default branch.
    An Approve, a bot's, an outsider's or an orchestrator review never dispatches, nor
    does one on a Dependabot, template-update, fork or closed PR."""
    relay = _job(RELAY)
    code = without_comments(relay)
    for guard in (
        "github.event_name == 'pull_request_review'",
        "github.event.pull_request.state == 'open'",
        "github.event.review.state != 'approved'",
        "github.event.pull_request.head.repo.full_name == github.repository",
        "startsWith(github.event.pull_request.head.ref, 'feature/')",
        '\'["OWNER","MEMBER","COLLABORATOR"]\'), github.event.review.author_association)',
        "github.event.review.user.type != 'Bot'",
        "!startsWith(github.event.review.body, '🤖')",
        "!startsWith(github.event.review.body, '·')",
    ):
        assert guard in code, guard
    assert "secrets." not in code
    assert "app-token" not in code
    assert "actions/checkout" not in code
    assert "Orchestrator.psd1" not in code
    assert re.search(r"permissions:\s*\n\s*actions: write\s*\n\s*steps:", code)
    assert len(_steps(relay)) == 1
    assert "GH_TOKEN: ${{ github.token }}" in code
    assert "DEFAULT_BRANCH: ${{ github.event.repository.default_branch }}" in code
    assert (
        'gh workflow run orchestrator.yml --repo "$GITHUB_REPOSITORY" --ref "$DEFAULT_BRANCH"'
        in code
    )
    assert "-f stage=feedback" in code
    assert "REVIEW_ID: ${{ github.event.review.id }}" in code


def test_pr_feedback_runs_the_default_branchs_orchestrator_without_credentials():
    """Both jobs that handle PR feedback check out the default branch, never the PR's
    merge ref, keep no credentials (neither pushes: a revision is queued at
    agent:backlog, whose label event starts the implement run), and import the
    orchestrator from that checkout. pr-feedback joins the issue's refine group, so it
    never runs beside a refine or a comment of the same issue."""
    for name in ("pr-resolve", "pr-feedback"):
        job = without_comments(_job(name))
        checkouts = job.count("actions/checkout@")
        assert checkouts == 1, name
        assert "ref: ${{ github.event.repository.default_branch }}" in job, name
        assert job.count("persist-credentials: false") == checkouts, name
        imports = re.findall(r"Import-Module (.+)$", job, re.MULTILINE)
        assert imports == [
            '"$env:GITHUB_WORKSPACE/.github/orchestrator/Orchestrator.psd1" -Force'
        ], name
    assert "CLAUDE_CODE_OAUTH_TOKEN" not in _job("pr-resolve")
    group = re.search(
        r"concurrency:\s*\n\s*group: (.+)$",
        without_comments(_job("pr-feedback")),
        re.MULTILINE,
    )
    assert group and group.group(1) == "refine-${{ needs.pr-resolve.outputs.issue }}"
    assert "cancel-in-progress: false" in _job("pr-feedback")
