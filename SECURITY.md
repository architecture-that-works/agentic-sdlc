# Security

Secrets this project uses and why, accepted risks, and how a human halts, overrides or rolls
back the agent orchestrator. Setup steps live in the [README](README.md).

## Reporting a vulnerability

Report privately through GitHub: the repository's **Security** tab → **Report a vulnerability**
(enable *Private vulnerability reporting* under Settings → Code security). Do not open a public
issue for a suspected vulnerability.

---

## Secrets

| Secret | Used by | Local dev | CI | Production |
|---|---|---|---|---|
| `GH_TOKEN` | every `gh` call the orchestrator makes in the workflow — issues, labels, board, PRs, merges | not used — the hand-run Commands (setup, sync, protect, the orchestrator by hand) run on your own `gh` login | Actions secret | Azure Key Vault (corporate) / GCP Secret Manager (personal) |
| `CLAUDE_CODE_OAUTH_TOKEN` | every `claude` call in the orchestrator — refine, plan, implement, review, commit messages | your own `claude` login | Actions secret | — (developer credential) |
| `ANTHROPIC_API_KEY` | AI-backed endpoints in a project's own application code in `src/`. Not used by the orchestrator | `.env` | Actions secret | Azure Key Vault / GCP Secret Manager |

`.env` is git-ignored and must never be committed. In production, secrets are read at runtime
through workload identity (Azure) or the attached service account (GCP) — no secret value is
stored in the repository or in host environment variables.

Give every token an expiry, rotate it before it lapses, and rotate immediately on any suspected
exposure. After rotating, update it everywhere in the table and confirm the next AFK run (or AI
call) succeeds before revoking the old value.

### GH_TOKEN

A personal access token, stored as an Actions repository secret only — never in `.env`. If it
were in `.env`, every hand-run Command would load it and `gh` would act as that token instead of
your own login, and setup, which writes repository variables, would fail. Which kind to create
depends on who owns the board: GitHub's fine-grained tokens cannot access Projects owned by a
user account, so a board on a user account needs the classic route.

#### Fine-grained PAT — repository and board owned by an organization

- **Resource owner:** the organization.
- **Repository access:** only the repositories it serves.
- **Repository permissions**, each read and write:
  - Contents — it pushes branches.
  - Pull requests — it opens, comments on and merges them.
  - Issues — labels, comments, the issue body.
  - Actions — it dispatches its workflow and reads runs, jobs and logs.
  - Workflows — a pull request may change a workflow file.
- **Metadata:** read.
- **Organization permission** Projects: read and write — the board.
- Never Administration.
- **Create/rotate:** GitHub → Settings → Developer settings → Personal access tokens →
  Fine-grained tokens.

#### Classic PAT — board owned by a user account

- **Scopes:** exactly `project`, `read:org`, `repo`, `user`, `workflow` — `project` for board
  mutations, `repo` for issues/PRs/commits, `workflow` for PRs that touch
  `.github/workflows/`, `read:org` for org-owned boards, `user` for identity calls. Never
  `admin:*`, `delete_repo` or `write:packages`.
- **Accepted risk:** a classic PAT is broader than a fine-grained one, and reaches every
  repository its user can. Generate one per repository and never share it across projects.
- **Create/rotate:** GitHub → Settings → Developer settings → Personal access tokens → Tokens
  (classic).

#### Both routes

- **Why a PAT at all:** label changes made with the workflow's built-in `GITHUB_TOKEN` do not
  trigger workflows, and the `implement` job is triggered by the `agent:backlog` label.
- **Accepted risk:** the cloud orchestrator and your local `gh` authenticate as the same
  user and share one GraphQL budget (5000 points/hour). A separate bot account would isolate it
  but is deferred; the orchestrator's GraphQL use was cut instead.
- **Expiry and rotation:** as for every token above — give it an expiry, rotate it before it
  lapses, and update the Actions secret.

### CLAUDE_CODE_OAUTH_TOKEN

- **Create/rotate:** run `claude setup-token` (requires a Claude subscription) and copy the
  long-lived token it prints — it is shown once.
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

- **What may merge without a human:** every changed path must be inside `WritablePaths` **and**
  outside `GovernancePaths`, both in `$OrchestratorConfig` in
  `.github/orchestrator/lib/Config.ps1`. In practice that is `src/`, `tests/`, `docs/`
  (excluding `docs/adr/`), `pyproject.toml` and `uv.lock` — application code, its tests and
  its dependencies.
- **Everything else is a proposal.** `Invoke-CommitAndPR` commits it like any other change, and
  `Invoke-Ship` then holds the PR at `human:approval` with every out-of-allowlist and
  governance file listed, each with its diffstat, and anything that alters the agent's own
  boundary (`lib/Config.ps1`, `.github/CODEOWNERS`, `.github/workflows/`) flagged explicitly.
  Merging the PR is the approval; closing it is the rejection.
- **The one absolute bar:** the name denylist in `Invoke-CommitAndPR` — `.env`, `*.key`,
  `*.pem`, `*.pfx`, `*secret*`, `*credential*` — is unstaged from the index whatever else
  happens. No proposal mechanism can carry a secret into a PR.
- **Fail-safe:** a missing or empty `WritablePaths` makes *every* path a proposal, so the
  failure mode is "everything needs approval", never "anything merges unreviewed".

**Accepted risk (#285):** because the agent can propose changes to `.github/`, a single PR
could in principle widen `WritablePaths`, weaken a CI workflow, and edit `CODEOWNERS` at once.
Nothing merges without a human reading that diff, and such files are called out separately in
the hold comment for exactly this reason — but the control is review, not impossibility. The
previous design also blocked the agent from *staging* those paths; that was dropped because it
made every orchestrator-improvement issue hands-on while adding no merge-time protection that
`GovernancePaths` did not already provide.

- **Test coverage:** the build journeys in `tests/journeys/Build.Tests.ps1` — a change to a
  governance file is held at `human:approval` with its pull request ready for the owner, a
  change outside `WritablePaths` is held as a proposal with a boundary file flagged, a change
  inside it merges only once every required check passed, and the secrets denylist leaves its
  files out of the commit and names them. What the deleted Python tests (readable in git at
  commit `b7ba709`) guarded and no journey covers yet is listed in `tests/README.md` § Not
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
review) may read pages from a short list of approved documentation sites, and from no other site.

- **The list:** `.github/allowed-web-domains.txt`, one bare host per line, read into the
  `AllowedWebDomains` setting in `.github/orchestrator/lib/Config.ps1`. The engine adapter
  (`engines/Claude.ps1`) is its only reader: it gives an agentic call the web tool and
  pre-approves one rule per host. Hosts match exactly — no wildcards, no subdomains. Web search
  is never given, and a one-shot call has no tools at all.
- **What it bounds:** the web tool only. A fetch of any other site is refused by the engine and
  the run goes on; a refused fetch is not a refused edit and does not end a round.
- **What it does not bound:** the network. Implement's `Bash` tool runs on a runner with network
  access and can still reach any host. Refine's questioning and review have no shell, so for them
  the list is the only way out.
- **A page is reference data, never an instruction** (`AGENTS.md` § Safety & Boundaries).
- **Adding a site:** one line in the file. It is in `GovernancePaths`, so the change is held at
  `human:approval` and the owner's merge is the approval. Copier writes the file once when it
  generates a project and never overwrites it on `copier update`; from then on the project owns
  it.
- **Fail-safe:** a missing file stops the orchestrator at import, naming the path; a file with no
  host approves no site.

---

## Public repository

Guidance for anyone who makes a repository public — for example so GitHub Actions compute is
free. Apply these one-time repository settings before you change the visibility:

- **Public visibility:** Settings → General → Danger Zone → Change visibility → Public. Actions minutes are free on public repos, and fork-PR isolation is effective only when the visibility setting is public.
- **Fork-PR approval gate:** Settings → Actions → General → "Approval for running fork pull request workflows from contributors" is set to "Require approval for all external contributors" — prevents untrusted code from running in the orchestrator without review.
- **Hosted-only runner profile:** `KANBAN_RUNNER_PROFILE` is not `self-hosted` (`gh variable set KANBAN_RUNNER_PROFILE --body hosted`) — a self-hosted runner on a public repo lets fork pull requests execute code on the owner's machine.
- **No registered self-hosted runner:** no runner is registered under Settings → Actions → Runners — reinforces the hosted-only constraint even if the variable is misconfigured.
- **Merge settings:** `pwsh -NoProfile -File .github/orchestrator/protect.ps1` also sets them with the owner's own `gh` login, in a call of its own after the branch rules: squash merging only (no merge commits, no rebase merging), the pull request's title as the squash commit's title with the commits' messages as its body, merged branches deleted, and the "Update branch" button always offered. A merge by hand then lands like the orchestrator's. No workflow or `GH_TOKEN` applies them.
- **Secret scanning and push protection:** `pwsh -NoProfile -File .github/orchestrator/protect.ps1` switches both on with the owner's own `gh` login, next to the branch rules. Secret scanning finds secrets already in the repository and its history; push protection refuses a push that holds a secret, so the secret never reaches GitHub. Both are free on a public repository; a private repository has no secret scan unless its owner buys GitHub Secret Protection.
- **Commit email privacy:** in your GitHub account, Settings → Emails → "Keep my email addresses private" and "Block command line pushes that expose my email" are on, and local commits use your `noreply` address — every commit's author email becomes public with the history.

---

## Human Oversight

Every agent action can be halted, overridden or rolled back by a human, and every one of these
steps works from the GitHub mobile app or web UI. The orchestrator acts on its own only within
fixed bounds: it refines new issues, implements what carries `agent:backlog`, and retries a
failure at most `MaxRetries` (3, in `lib/Config.ps1`) times per round before stopping on `agent:failed`. It
acts only on issues opened by, and comments from, the owner and collaborators (`TrustedAuthors`
in `lib/Config.ps1`, matched by `orchestrator.yml`): it runs with the owner's tokens, so on a public
repository a stranger's issue is never processed (#312). When the Claude usage allowance is spent
it stops work on `agent:paused`, and the next orchestrator run (or the hourly job) resumes it once the
allowance resets (at most 5 hours later).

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
| An issue from auto-merging | Nothing, for governance changes: a PR touching agent instructions, CI, the orchestrator, ADRs, security docs or skills (`GovernancePaths` in `lib/Config.ps1`) is always held, green, for a human to merge, and the issue is labelled `human:approval`. To hold any other issue, add `human:approval` yourself before ship — it is kept even when a later state replaces the label (`approval_required` in the issue). |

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
  - `ship` — merge the issue's PR now; your dispatch is the approval. A governance change is
    still held for you to merge by hand.
  Locally, `pwsh -NoProfile -File .github/orchestrator/orchestrator.ps1 implement -Issue <n>` runs implement → review → ship in your terminal. When GitHub
  Actions cannot run, set `KANBAN_LOCAL_CI=1` first: ship then runs `ci.yml`'s jobs locally
  and holds every PR at `human:approval` — nothing merges on local CI alone (#314).
- **Reject the agent's work.** Close the PR without merging and comment on the issue with what
  should change. The agent reads the issue body and your comments — not PR review comments.

### Roll back

Ship squash-merges one commit per issue and pushes nothing to the default branch after it —
any CONTEXT.md or `.out-of-scope.md` change rode in that same PR. Reverting the squash commit
reverts all of it.

1. On the merged PR, click **Revert** and merge the revert PR (or `git revert <squash-sha>`
   through a PR).
2. Reopen the issue (`gh issue reopen <n>`) and remove `agent:shipped`.
3. To redo it, run `pwsh -NoProfile -File .github/orchestrator/orchestrator.ps1 retry -Issue <n>` — the refine/architect/plan state in the issue body
   is kept, so it re-enters `agent:backlog` and implementation starts. Otherwise close it as not
   planned.

---

## Deployment Credentials

The `deploy.yml` workflow deploys the container image built by `build.yml` to either
Azure Container Apps or GCP Cloud Run. The target cloud is selected by the repository
variable `DEPLOY_TARGET` (`azure` or `gcp`), set once at project setup. Both jobs
authenticate via **Workload Identity Federation (WIF)** — no service principal secret
or service account JSON key is ever stored in the repository.

### Required secrets and variables

| Cloud | Repository variables | Repository secrets |
|---|---|---|
| Azure | `DEPLOY_TARGET=azure`, `AZURE_CONTAINER_APP_NAME`, `AZURE_RESOURCE_GROUP` | `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID` |
| GCP   | `DEPLOY_TARGET=gcp`, `GCP_CLOUD_RUN_SERVICE`, `GCP_REGION` | `GCP_WORKLOAD_IDENTITY_PROVIDER`, `GCP_SERVICE_ACCOUNT` |

Variables live under **Settings → Secrets and variables → Actions → Variables**.
Secrets live under **Settings → Secrets and variables → Actions → Secrets**.

### Provisioning WIF for Azure

> **Manual intervention — human action required.** This procedure cannot run from inside CI; it
> requires Owner or User Access Administrator on the target subscription. Perform
> it once, manually, after `deploy.yml` lands on `main`. The repository secrets
> and variables produced in steps 4–5 are what `deploy.yml` consumes at runtime.

1. **Create an Entra ID app registration**
   ```bash
   az ad app create --display-name "github-actions-<repo>"
   APP_ID=$(az ad app list --display-name "github-actions-<repo>" --query "[0].appId" -o tsv)
   az ad sp create --id "$APP_ID"
   ```
2. **Grant the service principal contributor on the resource group**
   ```bash
   SUB_ID=$(az account show --query id -o tsv)
   az role assignment create \
     --assignee "$APP_ID" \
     --role contributor \
     --scope "/subscriptions/$SUB_ID/resourceGroups/<AZURE_RESOURCE_GROUP>"
   ```
3. **Add a federated credential trusting this GitHub repository** (one per environment
   you intend to deploy to — repeat for `staging` and `production`):
   ```bash
   az ad app federated-credential create --id "$APP_ID" --parameters '{
     "name": "github-<repo>-staging",
     "issuer": "https://token.actions.githubusercontent.com",
     "subject": "repo:<owner>/<repo>:environment:staging",
     "audiences": ["api://AzureADTokenExchange"]
   }'
   ```
4. **Record the three identifiers as GitHub Actions secrets**:
   - `AZURE_CLIENT_ID` — `$APP_ID`
   - `AZURE_TENANT_ID` — `az account show --query tenantId -o tsv`
   - `AZURE_SUBSCRIPTION_ID` — `$SUB_ID`
5. **Record the deployment targets as repository variables**:
   - `DEPLOY_TARGET=azure`
   - `AZURE_CONTAINER_APP_NAME` — the Container App name
   - `AZURE_RESOURCE_GROUP` — the resource group containing the Container App
6. **Allow the Container App to pull the GHCR image** — either make the GHCR package
   public, or configure registry credentials on the Container App (`az containerapp
   registry set --server ghcr.io --username <user> --password <PAT>`). A PAT with
   `read:packages` scope is sufficient.

### Provisioning WIF for GCP

> **Manual intervention — human action required.** This procedure cannot run from inside CI; it
> requires `roles/iam.workloadIdentityPoolAdmin` and `roles/iam.serviceAccountAdmin`
> on the target project. Perform it once, manually, after `deploy.yml` lands on
> `main`. The repository secrets and variables produced in steps 4–5 are what
> `deploy.yml` consumes at runtime.

1. **Create a workload identity pool and OIDC provider for GitHub**
   ```bash
   PROJECT_ID=<gcp-project-id>
   gcloud iam workload-identity-pools create "github-pool" \
     --project="$PROJECT_ID" --location="global" \
     --display-name="GitHub Actions Pool"
   gcloud iam workload-identity-pools providers create-oidc "github-provider" \
     --project="$PROJECT_ID" --location="global" \
     --workload-identity-pool="github-pool" \
     --display-name="GitHub OIDC" \
     --attribute-mapping="google.subject=assertion.sub,attribute.repository=assertion.repository" \
     --issuer-uri="https://token.actions.githubusercontent.com" \
     --attribute-condition="assertion.repository=='<owner>/<repo>'"
   ```
2. **Create a service account for the deploy workflow and grant Cloud Run deploy roles**
   ```bash
   gcloud iam service-accounts create github-deploy \
     --project="$PROJECT_ID" --display-name="GitHub Actions Deploy"
   SA_EMAIL="github-deploy@$PROJECT_ID.iam.gserviceaccount.com"
   gcloud projects add-iam-policy-binding "$PROJECT_ID" \
     --member="serviceAccount:$SA_EMAIL" --role="roles/run.admin"
   gcloud projects add-iam-policy-binding "$PROJECT_ID" \
     --member="serviceAccount:$SA_EMAIL" --role="roles/iam.serviceAccountUser"
   ```
3. **Bind the GitHub repository to the service account**
   ```bash
   PROJECT_NUMBER=$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')
   gcloud iam service-accounts add-iam-policy-binding "$SA_EMAIL" \
     --project="$PROJECT_ID" \
     --role="roles/iam.workloadIdentityUser" \
     --member="principalSet://iam.googleapis.com/projects/$PROJECT_NUMBER/locations/global/workloadIdentityPools/github-pool/attribute.repository/<owner>/<repo>"
   ```
4. **Record the WIF provider resource name and service account email as secrets**:
   - `GCP_WORKLOAD_IDENTITY_PROVIDER` — `projects/$PROJECT_NUMBER/locations/global/workloadIdentityPools/github-pool/providers/github-provider`
   - `GCP_SERVICE_ACCOUNT` — `$SA_EMAIL`
5. **Record the deployment targets as repository variables**:
   - `DEPLOY_TARGET=gcp`
   - `GCP_CLOUD_RUN_SERVICE` — the Cloud Run service name
   - `GCP_REGION` — the region the service runs in (e.g., `europe-west1`)
6. **Allow Cloud Run to pull the GHCR image** — either make the GHCR package public,
   or mirror the image to Artifact Registry. Cloud Run does not support pulling from a
   private GHCR registry with credentials at runtime; mirroring is the supported path.

### Running the GHCR image locally for manual testing

Pull and run the same image the orchestrator will deploy. Useful for reproducing a
production issue or smoke-testing before triggering `deploy.yml`.

1. **Authenticate Docker to GHCR** (only required while the package is private), with your
   own `gh` login — add the `read:packages` scope to it once, then hand its token to Docker:
   ```bash
   gh auth refresh -s read:packages
   gh auth token | docker login ghcr.io -u <github-username> --password-stdin
   ```
2. **Pull the image** — use a pinned SHA tag for reproducibility, or `latest` for the
   most recent build on `main`:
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
