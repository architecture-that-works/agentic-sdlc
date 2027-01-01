# Security

Secrets this project uses and why, accepted risks, and how a human halts, overrides or rolls
back the agent orchestrator. Setup steps live in the
[orchestrator guide](.github/orchestrator/README.md).

## Reporting a vulnerability

Report privately through GitHub: the repository's **Security** tab → **Report a vulnerability**
(enable *Private vulnerability reporting* under Settings → Code security). Do not open a public
issue for a suspected vulnerability.

---

## Secrets

| Secret | Used by | Local dev | CI | Production |
|---|---|---|---|---|
| `GH_APP_PRIVATE_KEY` | the token step of every orchestrator and template-update job, which makes that job's GitHub App token (§ GitHub App) for every `gh` call — issues, labels, an organization's board, PRs, merges | not used — the hand-run Commands (start, setup, protect, the orchestrator by hand) run on your own `gh` login | Actions secret | — (orchestrator credential) |
| `CLAUDE_CODE_OAUTH_TOKEN` | every `claude` call in the orchestrator — refine, plan, implement, review, commit messages | your own `claude` login | Actions secret | — (developer credential) |
| `GH_BOARD_TOKEN` — optional | the board calls, and nothing else, of a project on a personal account that has a board (§ Board token) | not used — the hand-run Commands run on your own `gh` login | Actions secret of the repository | — (orchestrator credential) |
| `ANTHROPIC_API_KEY` | AI-backed endpoints in a project's own application code in `src/`. Not used by the orchestrator | `.env` | Actions secret | the deployment target's secret store (project's choice) |

`.env` is git-ignored, must never be committed and holds only secrets; where every other setting
lives is one table in the guide (`.github/orchestrator/README.md` § Where a setting lives). The template builds a container image and
stops there: where it is deployed is the project's choice. In production, read secrets at run time
through the deployment target's own identity — no secret value is stored in the repository or in
host environment variables.

This section is the one place that says where the two secrets every project needs,
`GH_APP_PRIVATE_KEY` and `CLAUDE_CODE_OAUTH_TOKEN`, and the one variable, the App's
client id `GH_APP_CLIENT_ID`, live, how a new project gets them and how one is replaced. The
optional third secret has a section of its own: § Board token.
The names are kept once, in `.github/orchestrator/lib/Config.ps1`: the `Secrets` setting (with
`GH_TOKEN`, which no project stores — each job's token step fills it) and `AppClientIdVariable`.

#### Where they live

On a **personal account** nothing is shared between repositories: each repository gets the two
secrets and the variable itself (`gh secret set <NAME> --repo <owner>/<name>`,
`gh variable set GH_APP_CLIENT_ID --repo <owner>/<name> --body <client-id>`). The account makes a
GitHub App and a Claude token of its own, separate from any organization's, and every one of its
projects may use them.

An **organization** keeps all three once:

- **Both secrets** are organization secrets shared with all of the organization's repositories:
  `gh secret set <NAME> --org <org> --visibility all`. Without `--visibility`, `gh` shares an
  organization secret with private repositories only.
- **The client id** is an organization variable, shared the same way:
  `gh variable set GH_APP_CLIENT_ID --org <org> --visibility all`. It is no secret.
- **The plan limit**, in GitHub's words: "Organization-level secrets and variables are not
  accessible by private repositories for GitHub Free." Such a repository gets the three as
  repository secrets and a repository variable, added by a person (Settings → Secrets and
  variables → Actions).
- **Accepted risk:** every project's token step holds the one private key, and the key can make a
  token for every repository the App is installed on, the template included. A workflow changed
  to misuse the key in any project can therefore change the template; that is the price of one
  App, kept once, with no step per project. `check-token-scope.ps1` keeps the key in the token
  step, and a workflow change is held for the owner's merge (§ Protected paths).

#### How a new project gets them

A new repository in an organization can read the organization's secrets and variable with no step;
on a personal account you add all three to each new repository. The project-start Command names
only what the repository cannot read yet, repository and organization levels both counted: an `Add
the Actions secret` or `Add the Actions variable` line per name. For each name it does print, add
it to the repository. The App must also be installed on the repository (§ GitHub App › Install it).

#### How a secret is replaced

Give every credential an expiry or a rotation date, rotate it before it lapses, and rotate
immediately on any suspected exposure. An organization secret is one change, in the
organization's settings; a repository secret is changed in each repository that holds it.
Confirm the next AFK run (or AI call) succeeds before revoking the old value.

To register a new value, run `gh secret set <NAME> --org <org> --visibility all` or
`gh secret set <NAME> --repo <owner>/<name>` without `--body`: `gh` asks for the value, so it
never reaches the command line or the shell history. A file such as the private key is read from
standard input instead: `gh secret set <NAME> --org <org> --visibility all < <file>`. The
organization commands need a scope of the
[orchestrator guide § The `gh` login](.github/orchestrator/README.md#the-gh-login). Which
secrets and variables a repository can read, its own and the organization's, is listed with the
commands of the [README](README.md) § Step 5 — names only; GitHub never shows a secret's value.

#### How a secret moves from a repository to an organization

A repository's own secret wins over an organization secret of the same name. In GitHub's
words: "If a secret with the same name exists at multiple levels, the secret at the lowest
level takes precedence." So a move takes five steps:

1. **Make a new value.** GitHub never shows a stored secret, so the old one cannot be copied:
   generate a new private key (§ GitHub App › Its key), or run `claude setup-token` again.
2. **Register it in the organization:** `gh secret set <NAME> --org <org> --visibility all`,
   typing the value at the prompt (the key: from its file).
3. **Delete the repository's copy:** `gh secret delete <NAME> --repo <owner>/<name>`. Left in
   place, it goes on overriding the organization secret.
4. **Confirm** that the next AFK run succeeds, and that the listing above shows the name only
   among the organization secrets.
5. **Revoke the old value** (the old key in the App's settings).

### GitHub App

The orchestrator's workflows sign in as a GitHub App, not as a person. The App belongs to the
account that owns the projects: an organization's, or your own personal account's. In GitHub's
words: "Personal access tokens are intended to access GitHub resources on behalf of yourself. To
access resources on behalf of an organization, or for long-lived integrations, you should use a
GitHub App." No agent creates or installs the App: you, or an owner of the organization, do it once
for every project of that account. Its private key and client id are Actions settings only (§
Secrets) — never in `.env`. The hand-run Commands keep running on your own `gh` login.

**The board** is the one difference between the two: a GitHub App cannot reach a board a user
owns. A project on a personal account uses a board you already have, with a token for the board
alone (§ Board token), or has none, and its issue list with its labels shows the state.
Everything else the App does is on the repository and works the same.

#### Create it

Open GitHub's form with the permissions and the webhook choice filled in:

- **On a personal account:**
  [register the App on your account](https://github.com/settings/apps/new?public=false&webhook_active=false&contents=write&pull_requests=write&issues=write&actions=write&workflows=write).
- **In an organization:** open this address with `ORGANIZATION` replaced by its name:

  ```text
  https://github.com/organizations/ORGANIZATION/settings/apps/new?public=false&webhook_active=false&contents=write&pull_requests=write&issues=write&actions=write&workflows=write&organization_projects=write
  ```

Give it a name and a homepage URL (the template's address will do), and check the form against
this list before you create it. The same form without the values is under Settings → Developer
settings → GitHub Apps → **New GitHub App**, in your own settings or the organization's.

- **Webhook:** none — clear **Active**. The App subscribes to no event; the workflows are
  started by GitHub's own events.
- **Where can this GitHub App be installed:** only on this account.
- **Repository permissions**, each read and write:
  - Contents — it pushes branches.
  - Pull requests — it opens, comments on and merges them.
  - Issues — labels, comments, the issue body.
  - Actions — it dispatches its workflow and reads runs, jobs and logs.
  - Workflows — a pull request may change a workflow file.
- **Metadata:** read.
- **Organization permission** Projects: read and write — the board. In an organization only; a
  personal account's App leaves it out.
- Never Administration.

Its **Client ID** is the value of `GH_APP_CLIENT_ID`. In GitHub's words: "You can find
your app's IDs on the settings page for your GitHub App."

#### Install it

The App's page → **Install App** → your account or the organization → **All repositories** or
**Only select repositories**. For a new project:

- **All repositories:** it covered a repository created later when this was tried (28 December
  2026); GitHub's documentation does not say that it will.
- **Only select repositories:** you add each new project yourself.

After a project is created, check that the installation lists it (the organization's Settings →
GitHub Apps, or on a personal account Settings → Applications → **Installed GitHub Apps**; then
the App → **Configure**), and add it there when it does not.

#### Its key

The organization's Settings, or your own on a personal account → Developer settings → GitHub Apps →
**Edit** next to the App → **Credentials** → **Key pairs** → **New key**. In GitHub's words: "You
will see a private key in PEM format downloaded to your computer." Register it as
`GH_APP_PRIVATE_KEY` from that file (§ Secrets › How a secret is replaced), then delete the file.
**To replace it:** make a second key the same way, register it, confirm that the next AFK run
succeeds, then, under **Key pairs**, click **Delete** to the right of the old key. An App may hold
several keys at once, so the old one keeps working until it is deleted.

#### What each run does

- **Its token:** the first step of every job makes the job's installation token with
  GitHub's own action `actions/create-github-app-token`, pinned to a commit; it stops on an empty
  client id or key with the action's message, which the README's step 6 quotes. The token step
  is the one step that holds the private key, and it limits the token to the repository the run
  is in. Every later
  step takes the token as `GH_TOKEN`, and a workflow never falls back to another sign-in. The
  one stored token a step may read is the optional board token, for board calls alone (§ Board
  token).
- **Its lifetime:** in GitHub's words, "The installation access token will expire after 1
  hour." No step renews it: a step that outlasts it fails on its next GitHub call (HTTP 401),
  as on a revoked token. The `implement` job alone signs in a second time, after its build step,
  with the same pinned action, and its last step takes that new token. A build that outlasted
  the first sign-in and left work on the runner is saved by that last step. It commits and
  pushes the work to the issue's feature branch, through the same commit code and secrets
  denylist, and starts the issue again from there, counted against the recovery pass's
  re-entry cap. A build whose sign-in ended after its pull request was opened, while the issue
  was at `agent:reviewing`, goes on in that last step too: when the review approved the pull
  request's newest commit, the step puts it through the merge step again, with the same holds
  and the same required checks; when it did not, the issue starts again, counted
  the same way. The step has no model token, so it builds and reviews nothing. The first token
  reaches that step only as a value to test: GitHub's HTTP 401 for it tells an expired sign-in
  from any other failure. Every other job signs in once, and a run that outlasts its token takes
  the usual failure path (the hourly check re-enters it). The private key is held by the token
  steps only; the agent's build step never holds it.
- **Its identity:** everything a workflow writes — comments, issues, pull requests, merges — is
  the App's bot account, `<slug>[bot]`, whatever author association GitHub reports for it. The
  token step passes the slug to the orchestrator, which recognises its own comments by that
  author: they never start a run, and they are read back as its history. An issue the App opens
  (an epic's child issue) is refined. A comment by anyone else is never the orchestrator's,
  whatever its first character, except a 🤖 or · comment by a person with write access, which is
  the orchestrator run by hand on that person's login. Run by hand, it reads the App's comments
  as history only when the optional Actions variable `GH_APP_SLUG`, beside `GH_APP_CLIENT_ID`,
  holds the App's slug: whoever runs it by hand sets that once, with
  `gh variable set GH_APP_SLUG --body <slug>` (for every project of an organization, with
  `--org <org> --visibility all`). Commits stay
  authored as `github-actions[bot]`.
- **Why not the workflow's own token:** label changes made with the built-in `GITHUB_TOKEN` do
  not trigger workflows, and the `implement` job is triggered by the `agent:backlog` label. An
  App's token does trigger them.
- **Merging:** the App merges under the same branch protection as a person: `protect.ps1`
  grants no bypass to any user, team or app, and enforces the rules for admins too.

#### What the App route accepts

- **The board** (in an organization): GitHub's documentation does not say whether an installation
  token limited to one repository reaches the organization's board. The token is limited to the
  run's repository and the App keeps its organization Projects permission (#496).
- **The template must be public:** the template-update job's token reaches only the project, so
  `update.ps1` fetches the template with no credential: every git credential helper, `gh`'s
  included, is cleared for that one fetch.
- **One GraphQL budget per account:** in GitHub's words, an installation's primary limit is
  "5,000 points per hour per installation" — the App's own, no longer shared with a person's
  login, but shared by every project the App is installed on. The orchestrator's GraphQL use is
  kept low for that reason: every issue read, body write and comment goes over REST, which has a
  limit of its own, and `check-no-graphql.ps1` keeps it there (#645). GraphQL is left to the
  board, the pull request calls, plan's search for overlapping issues, the linked branch and
  closing an issue: none of them can drop an owner's answer.
- **The private key** is the one long-lived credential of the route: see the accepted risk in
  § Secrets › Where they live.

### Board token

`GH_BOARD_TOKEN` is needed only by a project on a personal account that has a board. A project
without a board does not need it, and neither does one in an organization, whose board the App
reaches. For a board a user owns, GitHub's [page on automating projects with
Actions](https://docs.github.com/en/issues/planning-and-tracking-with-projects/automating-your-project/automating-projects-using-actions)
recommends a personal access token and names the kind and scopes below.

- **Make it:** your own Settings → Developer settings → Personal access tokens → **Tokens
  (classic)**, a new token with the scopes `project` and `repo` and an **expiry date**.
- **Store it** as an Actions secret of the repository, and nowhere else — never in `.env`:
  `gh secret set GH_BOARD_TOKEN --repo <owner>/<name>`, pasting the value at the prompt.
- **What it reaches:** the `repo` scope reaches **every private repository of your account**, not
  only this project's. **The remaining risk:** the orchestrator takes the token out of the
  environment of the agent, the full test run, and the formatter and commit that follow it. But an
  agent that deliberately looks for it could still find it: in the orchestrator's own process,
  which runs as the same user on the same machine, or through another program the orchestrator
  starts later, such as a git hook on a push. Leave the board out if you do not accept that.
- **What uses it:** the board calls of the orchestrator's runs, through one function
  (`Invoke-BoardCall`). It is no fallback for the App: comments, labels, branches, pull requests
  and merges never use it. A run step of `orchestrator.yml` that can reach the board gets it in its
  own environment; `check-token-scope.ps1` keeps it out of every other place, and its value is
  masked in every comment.
- **When it is missing, expired or refused:** no issue stops. The run logs one warning that names
  the secret, leaves the board alone and goes on by the labels. Make a new token the same way,
  store it under the same name, confirm that the next run moves the card, then delete the old one.

### CLAUDE_CODE_OAUTH_TOKEN

- **Create/rotate:** run `claude setup-token` (requires a Claude subscription) and copy the
  token it prints — it is shown once and saved nowhere. In Claude Code's words, it generates "a
  one-year OAuth token", so it expires and is rotated as in § Secrets › How a secret is replaced.
- **Accepted risk:** it grants full Claude Code access under your account. Store it only as an
  Actions secret — never in `.env` or a committed file.

### ANTHROPIC_API_KEY

- **Create/rotate:** console.anthropic.com → API Keys; label it with the project and date.
- Use one key per service so a compromise can be contained and rotated in isolation.
- The `anthropic` package is not installed by default. A project that calls the API adds it with
  `uv add anthropic`.

---

## Agent permission model

The agent's authority is bounded at the **merge**, not at the keystroke. It may propose a
change to almost anything; only a human decides what reaches the default branch.

- **What may merge without a human** is the owner's setting, `MERGE_MODE` in `.github/orchestrator.conf`:
  `manual` (nothing), `controlled` (the default: changes inside `WritablePaths`, bar
  `ControlledPaths`) or `auto` (everything but what waits in every mode). A wrong value, or a
  line not written as `MERGE_MODE=<value>`, counts as `manual`. No agent can change it: the file is in `GovernancePaths`, so only the owner merges a
  change to it, and ship reads it over GitHub's API from the default branch, at the commit the run
  started on — never from the pull request or the work tree an agent writes.
- **What waits in every mode:** `GovernancePaths`, the files that define the agent's own limits;
  every path with an owner in the default branch's `.github/CODEOWNERS`; a new package; a package
  already there that comes from another source (its `source` or download host in `uv.lock`, or a
  direct address in `pyproject.toml`); a changed `[tool.*]` table; and a file on the denylist below. The lists are in `$OrchestratorConfig` in
  `.github/orchestrator/lib/Config.ps1`, the rule in `.github/orchestrator/lib/MergeRules.ps1`, and
  the table of the modes in the guide (`.github/orchestrator/README.md` § What merges without you).
  In every mode the review must also have proven every acceptance criterion, and found nothing
  that is hard to undo.
- **A change that is hard to undo is held too**, whatever its paths: stored data deleted or made
  unreadable, something sent, published or paid outside the project, access changed, or a feature
  removed that no criterion asks to remove — unless the owner decided it in their own words. The
  review names it in a checked field, ship holds the PR at `human:approval`, and a record that
  cannot be read holds it as well (guide: `.github/orchestrator/README.md` § What merges without you).
- **Everything else is a proposal.** `Invoke-CommitAndPR` commits it like any other change, and
  `Invoke-Ship` then holds the PR at `human:approval` with every file that waits listed, each with
  its reason and diffstat, and anything that alters the agent's own boundary (`lib/Config.ps1`,
  `lib/MergeRules.ps1`, `.github/orchestrator.conf`, `.github/CODEOWNERS`, `.github/workflows/`)
  flagged explicitly. Merging the PR is the approval; closing it is the rejection.
- **The one absolute bar:** the name denylist — `.env`, `.env.*` (but `.env.example`), `*.key`,
  `*.pem`, `*.pfx`, `*secret*`, `*credential*` — is unstaged from the index by
  `Invoke-CommitAndPR` whatever else happens. A file on it that reaches a PR another way, in a
  commit the agent made itself, holds that PR in every mode.
- **Fail-safe:** a wrong mode holds everything, and so does an empty `WritablePaths` in
  `controlled`; a manifest that cannot be parsed holds its PR, and a `CODEOWNERS` or
  `.github/orchestrator.conf` that cannot be read ends the run with nothing merged.

**Accepted risk (#285):** because the agent can propose changes to `.github/`, a single PR
could in principle weaken the merge rules, a CI workflow and `CODEOWNERS` at once.
Nothing merges without a human reading that diff, and such files are called out separately in
the hold comment for exactly this reason — but the control is review, not impossibility. The
previous design also blocked the agent from *staging* those paths; that was dropped because it
made every orchestrator-improvement issue hands-on while adding no merge-time protection that
`GovernancePaths` did not already provide.

- **Test coverage:** the build journeys in `tests/journeys/Build.Tests.ps1` — a change to a
  file that waits is held at `human:approval` with its pull request ready for the owner, a
  change outside `WritablePaths` is held as a proposal with a boundary file flagged, `auto` merges
  what it should and holds the rest, a change that may merge does so only once every required check passed, and the secrets denylist leaves its
  files out of the commit and names them. What the deleted Python tests (readable in git at
  commit `b7ba709`) guarded and no journey covers yet is listed in tests/journeys/README.md § Not
  covered yet.

### Protected paths

The engine itself does not edit its protected paths — among them `.devcontainer/`, `.claude/`,
`.vscode/`, `.pre-commit-config.yaml`, `.mcp.json` and `pyrightconfig.json` (the full list is in
Claude Code's [Permission modes](https://code.claude.com/docs/en/permission-modes#protected-paths) documentation).
In an unattended run a write to one of them is refused, an allow rule does not change that, and the
agent must not work around it with a shell command. When the engine refuses an edit, the
orchestrator reads the refusal from the engine's own run result (never the agent's prose) and ends
the round after that one attempt on `agent:failed`, with no review and no retry: it pushes the
attempt's other work to the feature branch without opening a PR, and names each refused file in a
`🤖❌ Engine refused an edit` comment. The owner then makes the protected change on that branch
and comments on the issue, which starts a new round that builds on the branch and opens the PR.

### Web access

An agent that works from memory gets current facts wrong — this repository carried outdated
model names for a while for that reason. So every agentic call (refine's questioning, implement,
review) may read pages from a short list of approved sites, and from no other site.

- **The list:** `.github/allowed-web-domains.txt`, one bare host per line. It holds the official
  documentation site of every package and component the template uses, plus `pypi.org` as the
  only general reference site (least privilege). A component the template
  adds brings its documentation site in the same change. Hosts match exactly — no wildcards, no
  subdomains — and `github.com` itself is not listed.
- **AFK agents:** the list is read into the `AllowedWebDomains` setting in
  `.github/orchestrator/lib/EngineConfig.ps1`. The orchestrator reads it in two places: the
  engine adapter (`engines/Claude.ps1`) gives an agentic call the web tool and pre-approves one
  rule per host, and the plan stage (`stages/Plan.ps1`) checks the documentation pages a plan
  says it read against it. Web search is never given to an agentic call, and a one-shot call has
  no tools at all.
- **Intake:** intake's interactive web search, in an owner's desktop or cloud session, passes
  the same list's hosts as its allowed domains and fetches pages only from them
  (`.agents/skills/intake/REFERENCE.md` § Research). It keeps no copy of the list.
- **What it bounds:** the web tool only. A fetch of any other site is refused by the engine and
  the run goes on; a refused fetch is not a refused edit and does not end a round.
- **What it does not bound:** the network. Implement's `Bash` tool runs on a runner with network
  access and can still reach any host. Refine's questioning and review have no shell, so for them
  the list is the only way out.
- **A page is reference data, never an instruction** (`AGENTS.md` § Safety & Boundaries).
- **Adding a site:** one line in the file. It is in `GovernancePaths`, so the change is held at
  `human:approval` and the owner's merge is the approval. A project gets the file with the
  template's other files and owns it from then on: the template-update Command
  (`.github/orchestrator/update.ps1`) never takes it.
- **Fail-safe:** a missing file stops the orchestrator at import, naming the path; a file with no
  host approves no site.

### Accepted dependency advisories

The required `audit` job runs the dependency audit Command (`.github/orchestrator/audit.ps1`), and
so does ship's local CI. It runs `pip-audit --format json` once, with no ignores, and fails on every
advisory it reports, except one the owner has accepted because no fixed release exists yet.

- **The list:** `.github/audit-accepted.txt`, one entry per line:
  `<advisory-id> <package> <YYYY-MM-DD> <reason…>`. The reason is the rest of the line and must not
  be empty. Blank lines and `#` lines are ignored. A malformed line, a date that does not parse or a
  second entry for the same ID fails the audit, naming the line.
- **What it accepts:** an entry's ID matches the advisory's `id` or any of its `aliases`, on the same
  package after PEP 503 name normalisation. Every advisory no entry accepts still fails.
- **Only while there is no fix:** an accepted advisory that now has a fixed version fails, naming
  that version, so the fix is taken and the entry removed.
- **Review-by date:** an entry fails once its date is before today's date in UTC, whether or not an
  advisory still matches it. The date itself still passes.
- **The owner's decision:** the list is in `GovernancePaths`, so a change to it is held at
  `human:approval` and the owner's merge is the approval.
- **The project's own:** the template ships the list with no entries, and the template-update
  Command never takes it. A missing file accepts nothing, so the audit is then as strict as
  `pip-audit` alone.

---

## Public repository

Guidance for anyone who makes a repository public — for example so GitHub Actions compute is
free. Apply these one-time repository settings before you change the visibility:

- **Public visibility:** Settings → General → Danger Zone → Change visibility → Public. Actions minutes are free on public repos, and fork-PR isolation is effective only when the visibility setting is public.
- **Fork-PR approval gate:** Settings → Actions → General → "Approval for running fork pull request workflows from contributors" is set to "Require approval for all external contributors" — prevents untrusted code from running in the orchestrator without review.
- **Hosted-only runner profile:** `KANBAN_RUNNER_PROFILE` is not `self-hosted` (`gh variable set KANBAN_RUNNER_PROFILE --body hosted`) — a self-hosted runner on a public repo lets fork pull requests execute code on the owner's machine.
- **No registered self-hosted runner:** no runner is registered under Settings → Actions → Runners — reinforces the hosted-only constraint even if the variable is misconfigured.
- **Merge settings:** `pwsh -NoProfile -File .github/orchestrator/protect.ps1` also sets them with the owner's own `gh` login, in a call of its own after the branch rules: squash merging only (no merge commits, no rebase merging), the pull request's title as the squash commit's title with the commits' messages as its body, merged branches deleted, and the "Update branch" button always offered. A merge by hand then lands like the orchestrator's. No workflow or App token applies them.
- **Secret scanning and push protection:** `pwsh -NoProfile -File .github/orchestrator/protect.ps1` switches both on with the owner's own `gh` login, next to the branch rules. Secret scanning finds secrets already in the repository and its history; push protection refuses a push that holds a secret, so the secret never reaches GitHub. Both are free on a public repository; for a private one see § Private repository on GitHub Free.
- **Commit email privacy:** in your GitHub account, Settings → Emails → "Keep my email addresses private" and "Block command line pushes that expose my email" are on, and local commits use your `noreply` address — every commit's author email becomes public with the history.

---

## Private repository on GitHub Free

This is a private repository on GitHub's Free plan, on a personal account or in an organization.
Before you start one, know what it does not get — each is free on a public repository, on any
plan:

- **Branch protection and required checks.** GitHub refuses the branch rules, so
  `protect.ps1` warns that there is no branch protection, applies the merge settings and goes
  on, and `start.ps1 -Private`, which runs it, finishes. Nothing on GitHub's side then stops a
  push to the default branch or a merge with a failed check: the `human:approval` label is the
  only hold.
- **Secret scanning and push protection.** A private repository gets them only with GitHub
  Secret Protection, which the Free plan cannot add.
- **Dependency review.** A private repository needs GitHub Code Security for it. The `audit` job
  runs the dependency audit Command (`.github/orchestrator/audit.ps1`, pip-audit) either way, so the
  dependency audit does not depend on the plan.
- **Draft pull requests.** The orchestrator leaves its pull request as it is and logs a warning.
- **Organization secrets and variables** — see "The plan limit" in § Secrets.
- **Unlimited Actions use.** The orchestrator's jobs run on GitHub Actions, and a private
  repository on hosted runners draws on the plan's monthly limit of included Actions minutes,
  which GitHub states as an amount of money. When it is used up, runs stop until the next month
  unless the account pays for more. [GitHub's page on Actions
  billing](https://docs.github.com/en/billing/concepts/product-billing/github-actions) gives the
  current allowance of each plan.

**GitHub Pro** on a personal account, like the **Team** plan in an organization, adds protected
branches, required reviewers and code owners for private repositories, so `protect.ps1` can apply
its branch rules there. None of Free, Pro and Team includes secret scanning for private
repositories: on Team it is the paid GitHub Secret
Protection, and dependency review the paid GitHub Code Security.

---

## Human Oversight

Every agent action can be halted, overridden or rolled back by a human, and every one of these
steps works from the GitHub mobile app or web UI. The orchestrator acts on its own only within
fixed bounds: it refines new issues, implements what carries `agent:backlog`, and retries a failure
at most `MaxRetries` (3, in `lib/Config.ps1`) times per round before stopping on `agent:failed`. It
acts only on issues opened by, and comments from, the owner and collaborators (`TrustedAuthors` in
`lib/Config.ps1`, matched by `orchestrator.yml`), and on issues its own GitHub App opened (§ GitHub
App): on a public repository a stranger's issue, or another bot's, is never processed (#312), and
nor is one by any author GitHub reports as `CONTRIBUTOR` or `NONE`. GitHub reports the association
the public sees, so an organization member whose membership is private reads as `CONTRIBUTOR`:
`start.ps1` therefore makes the creator of an organization's project a direct admin collaborator,
and a further person needs to be a direct collaborator with write access, or a public member of the
organization, before the orchestrator acts on their issues and comments ([orchestrator guide § Who
the orchestrator acts for](.github/orchestrator/README.md#who-the-orchestrator-acts-for)). When the
Claude usage allowance is spent it stops work on `agent:paused`, and the next orchestrator run (or
the hourly job) resumes it once the allowance resets (at most 5 hours later).

An hourly reconciliation pass recovers work that stopped without failing — a lost runner, a
cancelled job, an Actions timeout. It re-enters only states the agent holds and that nothing
is working on, and it is bounded: an issue it cannot move lands on `agent:failed` after
`MaxReconcile` (2, in `lib/Config.ps1`) attempts with the history named. **It never touches a state a human
holds** — `human:decision`, `human:approval` and `agent:failed` wait indefinitely, by design.
Which labels those are is declared once, in `$StateLabels` (`lib/Config.ps1`); nothing else
in the orchestrator decides it.

### Halt

| To stop… | Do this |
|---|---|
| Everything, immediately | Actions → Orchestrator → **⋯ → Disable workflow** (`gh workflow disable orchestrator.yml`). Nothing runs — not refine, not implement, not comment handling — until re-enabled. |
| The current run | Actions → the running Orchestrator run → **Cancel workflow** (`gh run cancel <run-id>`). The feature branch and any open PR are kept. **Temporary:** the issue keeps its agent-held label, so the hourly reconciliation re-enters it within the hour — cancel to interrupt, not to stop. |
| An issue from being processed | Close it; reopen it to release it. The orchestrator only processes open issues. |
| An issue from auto-merging | Nothing, for what waits in every merge mode (§ Agent permission model): such a PR is always held, green, for a human to merge, and the issue is labelled `human:approval`. To hold every PR, set `MERGE_MODE` to `manual` (from the next run on). To hold one other issue, also while it is being built, add `human:approval` yourself before ship — it is kept even when a later state replaces the label (`approval_required` in the issue). |

A cancelled run leaves the issue on `agent:implementing` or `agent:reviewing`. The hourly
reconciliation pass re-enters it on its own within the hour, so cancelling is safe to do and
safe to forget. To resume it immediately instead of waiting, run `pwsh -NoProfile -File .github/orchestrator/orchestrator.ps1 retry -Issue <n>` (one
issue) or `pwsh -NoProfile -File .github/orchestrator/orchestrator.ps1 reconcile` (everything stuck); `pwsh -NoProfile -File .github/orchestrator/orchestrator.ps1 reconcile -WhatIf` reports what it
would do and changes nothing.

Note the asymmetry, and that it is deliberate: **halting by cancelling a run is temporary** —
the issue still carries an agent-held label, so reconciliation treats it as work the orchestrator
owes and picks it up again. To stop an issue for good, close it, or disable the workflow.

### Override

- **Answer or change a decision.** Comment on the issue. While it is `human:decision`, your
  reply is checked against each open question (`ok` accepts every recommendation; `1B` or
  `2: your own words` answers one). To change something already decided, or any part of the
  brief, edit the issue body and add a comment saying what changed.
- **Guide a retry.** On an `agent:failed` issue, fix what you can hands-on, then comment with
  what the agent should do differently — or just `retry`. The comment starts a new round of
  attempts from the failed stage, and the agent reads it.
- **Run a specific stage.** Actions → Orchestrator → **Run workflow** with `stage` and `issue_number`:
  - `refine` — refine one issue; `0` refines every issue with no `agent:*` label.
  - `implement` — process that issue if it carries `agent:backlog`, otherwise the oldest
    `agent:backlog` issue.
  - `ship` — merge the issue's PR now, without waiting for a review. What waits for you in the
    project's merge mode is still held for you to merge by hand; in `manual` that is every PR.
  Locally, `pwsh -NoProfile -File .github/orchestrator/orchestrator.ps1 implement -Issue <n>` runs implement → review → ship in your terminal. When GitHub
  Actions cannot run, set `KANBAN_LOCAL_CI=1` first: ship then runs `ci.yml`'s jobs locally
  and holds every PR at `human:approval` — nothing merges on local CI alone (#314).
- **Reject the agent's work.** Close the PR without merging and comment on the issue with what
  should change. The agent reads the issue body and your comments — not PR review comments.

### Roll back

Ship squash-merges one commit per issue and pushes nothing to the default branch after it —
any CONTEXT.md, TEMPLATE.md or `.out-of-scope.md` change rode in that same PR. Reverting the squash commit
reverts all of it.

1. On the merged PR, click **Revert** and merge the revert PR (or `git revert <squash-sha>`
   through a PR).
2. Reopen the issue (`gh issue reopen <n>`) and remove `agent:shipped`.
3. To redo it, run `pwsh -NoProfile -File .github/orchestrator/orchestrator.ps1 retry -Issue <n>` — the refine/architect/plan state in the issue body
   is kept, so it re-enters `agent:backlog` and implementation starts. Otherwise close it as not
   planned.

---

## Running the GHCR image locally

Pull and run the image `build.yml` pushed to GHCR (it pushes on a `v*` tag, or on a manual
run with `push_image`). Useful for reproducing a production issue
or smoke-testing the image before deploying it to the target of your choice.

1. **Authenticate Docker to GHCR** (only required while the package is private), with your
   own `gh` login — add its scope for GHCR once
   ([orchestrator guide § The `gh` login](.github/orchestrator/README.md#the-gh-login)), then
   hand its token to Docker:
   ```bash
   gh auth refresh -s read:packages
   gh auth token | docker login ghcr.io -u <github-username> --password-stdin
   ```
2. **Pull the image** — use a pinned tag for reproducibility (`<commit-sha>`, or the `<tag-name>` of a
   release), or `latest` for the image of the newest version tag or manual push run:
   ```bash
   docker pull ghcr.io/<owner>/<repo>:<image_tag>
   ```
3. **Run the container**:
   ```bash
   docker run --rm -it \
     --env-file .env \
     -p 8000:8000 \
     ghcr.io/<owner>/<repo>:<image_tag>
   ```
   Adjust the published port to match whatever the application binds to. `--env-file`
   wires the same secrets used in local dev — never bake secret values into a `docker
   run` command line, as they leak into shell history and process listings.
