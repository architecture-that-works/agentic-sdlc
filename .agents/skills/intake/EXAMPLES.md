---
name: intake-examples
description: End-to-end example sequences for the intake skill — an idea sent from the phone, an edit, a drop, several ideas
---

# Intake — Examples

## Example 1 — An idea sent from the phone

This is the tracer-bullet sequence. The owner starts a Claude Code session on the repository from the Claude mobile app and sends one idea. It is challenged, researched, drafted, approved with `go` and opened over REST.

---

**Owner input (from the phone):**

> CI should cancel the older run when I push to the same branch again

---

**Agent — Step 1, Challenge:**

```
Idea 1 of 1: cancel superseded CI runs. Four questions — reply `ok` to take every recommendation, or e.g. `1B`, `2: own words`.

1. Who has the problem?
   A (recommended) The owner: a quick second push leaves two CI runs queued and the older one wastes runner minutes
   B Every contributor's fork
   C Only the orchestrator's own workflow

2. Smallest version worth doing?
   A (recommended) A concurrency group per workflow and branch on the CI workflow, cancelling the older run
   B The same for every workflow in .github/workflows/
   C A scheduled job that cancels stale runs

3. What is left out?
   A (recommended) Runs on the default branch: they are never cancelled, so every merge is checked
   B Nothing, cancel on every branch
   C Pull-request runs from forks

4. Already covered? No open or closed issue matches "concurrency" or "cancel run". Clash with the constraints or .out-of-scope.md: none found.
   A (recommended) New issue
   B Fold it into an existing CI issue (name it)
```

**Owner reply:**

> ok, 2B

---

**Agent — Step 2, Research brief:**

The agent reads the hosts from `.github/allowed-web-domains.txt`, passes them as web search's allowed domains and fetches the GitHub Actions page from `docs.github.com`.

```
**Research brief**

Repository
- The CI workflow has no `concurrency` key today — .github/workflows/ci.yml
- The orchestrator workflow already uses a `concurrency` group — .github/workflows/orchestrator.yml
- No ADR covers CI run policy — docs/adr/

Web
- A `concurrency` group with `cancel-in-progress: true` cancels the older queued or running run in the same group — https://docs.github.com/en/actions/writing-workflows/choosing-what-your-workflow-does/control-the-concurrency-of-workflows-and-jobs
- `cancel-in-progress` accepts an expression, so the default branch can be exempted — https://docs.github.com/en/actions/writing-workflows/workflow-syntax-for-github-actions#concurrency

Recommendation: do — a few lines per workflow, documented behaviour, no new tool.
```

---

**Agent — Step 3, Draft:**

```
**Title:** Cancel a superseded CI run when the same branch is pushed again

---

**Goal**: A second push to a branch stops the run for the first, so runner minutes go to the latest commit only.
**Description**: A quick second push leaves two runs of the same workflow on one branch, and the older one's result no longer matters. GitHub Actions cancels the older run when both share a `concurrency` group with `cancel-in-progress: true`, and the setting accepts an expression, so the default branch can be exempted ([concurrency](https://docs.github.com/en/actions/writing-workflows/choosing-what-your-workflow-does/control-the-concurrency-of-workflows-and-jobs), [syntax](https://docs.github.com/en/actions/writing-workflows/workflow-syntax-for-github-actions#concurrency)). Touches every workflow in `.github/workflows/`. Runs on the default branch are left out.
**Requirements**:
1. Every workflow in `.github/workflows/` declares a concurrency group per workflow and branch.
2. The older run is cancelled on any branch except the default branch.
**Acceptance Criteria**:
- [ ] Two pushes to a feature branch in a row leave only the second run going.
- [ ] Two merges to the default branch in a row both run to completion.

---

go / drop / or tell me what to change
```

---

**Owner reply:**

> go

---

**Agent — Step 5, Create:**

```bash
gh api repos/<owner>/<repo>/issues \
  -f title="Cancel a superseded CI run when the same branch is pushed again" \
  -f body="**Goal**: A second push to a branch stops the run for the first, so runner minutes go to the latest commit only.
**Description**: A quick second push leaves two runs of the same workflow on one branch, and the older one's result no longer matters. GitHub Actions cancels the older run when both share a \`concurrency\` group with \`cancel-in-progress: true\`, and the setting accepts an expression, so the default branch can be exempted ([concurrency](https://docs.github.com/en/actions/writing-workflows/choosing-what-your-workflow-does/control-the-concurrency-of-workflows-and-jobs), [syntax](https://docs.github.com/en/actions/writing-workflows/workflow-syntax-for-github-actions#concurrency)). Touches every workflow in \`.github/workflows/\`. Runs on the default branch are left out.
**Requirements**:
1. Every workflow in \`.github/workflows/\` declares a concurrency group per workflow and branch.
2. The older run is cancelled on any branch except the default branch.
**Acceptance Criteria**:
- [ ] Two pushes to a feature branch in a row leave only the second run going.
- [ ] Two merges to the default branch in a row both run to completion."
```

No labels, assignees, milestone or project. The agent prints the response's `html_url`:

```
Issue opened: https://github.com/<owner>/<repo>/issues/301
```

The owner authored the issue, so the orchestrator's refine job starts on it.

---

## Example 2 — Owner requests an edit before the go

Demonstrates the edit loop at the gate. The challenge and research ran as in Example 1. The owner replied `ok`, and the brief recommended `do`.

---

**Agent — Step 3, Draft:**

```
**Title:** Add PDF export for reports

---

**Goal**: Users can download any report as a PDF file to share and print offline.
**Description**: Reports can only be viewed in the browser. Stakeholders need to share snapshots offline. An export button on each report page does this without a backend change.
**Requirements**:
1. Add an "Export as PDF" button to each report page.
2. Requirements to be decomposed during refine.
**Acceptance Criteria**:
- [ ] Clicking the button downloads a PDF matching the visible report layout.
- [ ] Acceptance criteria to be defined during refine.

---

go / drop / or tell me what to change
```

---

**Owner reply:**

> Change the title to "Export reports to PDF" and add a requirement that the filename includes the report name and date

---

**Agent — revised draft (back to the gate):**

```
**Title:** Export reports to PDF

---

**Goal**: Users can download any report as a PDF file to share and print offline.
**Description**: Reports can only be viewed in the browser. Stakeholders need to share snapshots offline. An export button on each report page does this without a backend change.
**Requirements**:
1. Add an "Export as PDF" button to each report page.
2. The downloaded filename follows the format `<report-name>-<YYYY-MM-DD>.pdf`.
3. Requirements to be decomposed during refine.
**Acceptance Criteria**:
- [ ] Clicking the button downloads a PDF matching the visible report layout.
- [ ] The filename matches the `<report-name>-<YYYY-MM-DD>.pdf` pattern.
- [ ] Acceptance criteria to be defined during refine.

---

go / drop / or tell me what to change
```

---

**Owner reply:**

> file it

---

**Agent — Step 5:** runs `gh api repos/<owner>/<repo>/issues` with the revised title and body only (no labels) and prints the returned `html_url`.

---

## Example 3 — The owner drops the idea

Demonstrates the drop path, here after a `drop` recommendation.

---

**Owner input:**

> maybe add a notifications panel

---

**Agent:** asks the challenge questions. The owner replies `ok`. The brief finds a closed issue that already declined the panel and an entry in `.out-of-scope.md`, and ends with `Recommendation: drop — already decided out of scope`. The agent shows the draft anyway.

---

**Owner reply:**

> drop

---

**Agent response:**

```
Dropped — no issue was created.
```

No create call is made.

---

## Example 4 — Several ideas in one message

**Owner input:**

> two things: the README needs a quick-start for Windows, and the log file should rotate daily

**Agent:**

```
Two ideas — I'll take them one at a time.

Idea 1 of 2: a Windows quick-start in the README.
1. …(at most 5 numbered questions)…
```

Idea 1 runs through challenge, research, draft and gate. On `go` its issue is opened and its link printed. Only then does the agent start Idea 2 with its own questions, brief, draft and gate. A `drop` on one idea never drops the other, and a `go` for one never files the other.
