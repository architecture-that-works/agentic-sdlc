#Requires -Version 7.0
<#
.SYNOPSIS
    Take a newer template: open, or update, one pull request that carries the template's
    newer template-owned files.

.DESCRIPTION
    A project is a repository created from the template on GitHub. The template owns the
    paths listed in $TemplateOwnedPaths below — written here and nowhere else — and the
    project owns everything else (its README, CONTEXT.md, site list, code owners,
    pyproject.toml, uv.lock, src/, tests/app/ and the rest). TEMPLATE.md, the template's
    map of itself, is template-owned and taken like any other path on the list.

    The Command reads the repository over REST (repos/{slug}). When it has no
    template_repository — the template itself, or any repository not created from a
    template — it says so and stops, with no git or gh write. Otherwise it:

      1. fetches the template's default branch from its clone_url and the project's
         default branch from origin;
      2. builds, in a temporary worktree at the tip of origin's default branch (never
         the caller's checkout), the default branch with the template-owned paths
         checked out from the template, as one commit
         `chore(template): take <template name> at <short sha>`;
      3. when those paths do not differ from the default branch, does nothing;
      4. pushes the branch `template-update` and opens one pull request — or, with one
         already open: rebuilds and force-pushes it (with lease) when every commit on it
         is this Command's own, pushing nothing when its tree would not change; leaves a
         branch that carries a person's commit alone and adds one line to the pull
         request saying a newer template exists.

    The pull request lists the changed paths and the template rows still left in the
    project's CONTEXT.md (from before TEMPLATE.md held them): under each '## ' heading, a
    table row whose first cell, or a bullet whose bold lead, also appears under the same
    heading of the template's TEMPLATE.md. Each is listed for a person to remove with a
    commit on the branch; the Command never writes CONTEXT.md. When the branch's own
    context-budget check finds CONTEXT.md over its budget, the pull request says that check
    fails until the rows are removed. It belongs to no issue and gets no label, and its
    branch is not a feature/ branch, so the orchestrator leaves it alone; a person
    merges it once the required checks are green. A file the template deleted stays in
    the project until a person removes it.

    Run by hand or by .github/workflows/template-update.yml (weekly, and by hand), the
    same way:  pwsh -NoProfile -File .github/orchestrator/update.ps1

.PARAMETER Root
    The repository root whose .env and git repository are used. Default: the repository
    this script is in.

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/update.ps1
#>
param([string]$Root = '')

$ErrorActionPreference = 'Stop'

$_Root = if ($Root) { (Resolve-Path -LiteralPath $Root).ProviderPath } else { (Resolve-Path "$PSScriptRoot\..\..").ProviderPath }

. "$PSScriptRoot\Settings.ps1"
Import-Settings -Root $_Root

if (-not (Get-Module Orchestrator)) { Import-Module "$PSScriptRoot\Orchestrator.psd1" }

# The template-owned paths — the one list (TEMPLATE.md: "The template has one copy of each file").
$TemplateOwnedPaths = @(
    'AGENTS.md'
    'TEMPLATE.md'
    '.agents/skills/'
    '.devcontainer/'
    '.github/orchestrator/'
    '.github/checks/'
    '.github/workflows/'
    'tests/journeys/'
    'tests/decisions/'
    'tests/fakes/'
    'tests/evals/'
    'tests/repository/'
)

$UpdateBranch  = 'template-update'
$CommitPrefix  = 'chore(template): take '
$NewerNotice   = 'A newer template exists:'

# Runs git in -Dir; returns its output lines. A non-zero exit stops the run unless
# -AllowFail, which leaves the exit code in $LASTEXITCODE for the caller to read.
function Invoke-Git {
    param([Parameter(Mandatory)][string]$Dir, [Parameter(Mandatory)][string[]]$GitArgs, [switch]$AllowFail)
    $out = @(& git -C $Dir @GitArgs 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0 -and -not $AllowFail) {
        throw "git $($GitArgs -join ' ') failed: $($out -join "`n")"
    }
    return $out
}

# The row keys of a context document, as "<heading>`t<key>": under each '## ' heading, a
# table row's first cell (not a header row) or a bullet's bold lead.
function Get-ContextKeys {
    param([string]$Text)
    $lines   = @($Text -split "\r?\n")
    $rule    = '^\|[\s:|-]+$'
    $heading = ''
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($line -match '^##\s+(.+?)\s*$') { $heading = $Matches[1]; continue }
        if (-not $heading) { continue }
        $key = ''
        if ($line -match '^\|') {
            if ($line -match $rule) { continue }
            if ($i + 1 -lt $lines.Count -and $lines[$i + 1] -match $rule) { continue }
            $key = ($line -split '\|')[1].Trim()
        } elseif ($line -match '^\s*-\s+\*\*(.+?)\*\*') {
            $key = $Matches[1].Trim()
        }
        if ($key) { "$heading`t$key" }
    }
}

# Runs gh; returns its text. A non-zero exit stops the run.
function Invoke-Gh {
    param([Parameter(Mandatory)][string[]]$GhArgs)
    $out = gh @GhArgs 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "gh $($GhArgs[0..1] -join ' ') failed: $($out.Trim())" }
    return $out
}

# ── The repository, and the template it came from ─────────────────────────────

$Repo = (Get-OrchestratorContext).Repo
if (-not $Repo) {
    Write-Error "Could not determine the repository — set GITHUB_REPOSITORY or add a git 'origin' remote."
    exit 1
}
$Info = (Invoke-Gh @('api', "repos/$Repo")) | ConvertFrom-Json
$Template = $Info.template_repository
if (-not $Template) {
    Write-Host "ℹ️  $Repo was not created from a template — there is no template to take." -ForegroundColor DarkGray
    exit 0
}
$DefaultBranch  = "$($Info.default_branch)"
$TemplateBranch = "$($Template.default_branch)"
$TemplateName   = "$($Template.name)"

Write-Host "🔄 Taking $TemplateName ($TemplateBranch) into $Repo ($DefaultBranch)..." -ForegroundColor Cyan

# ── Fetch both sides ───────────────────────────────────────────────────────────

$OriginRef   = "refs/remotes/origin/$DefaultBranch"
$TemplateRef = "refs/remotes/template/$TemplateBranch"
$BranchRef   = "refs/remotes/origin/$UpdateBranch"

$null = Invoke-Git $_Root @('fetch', '--quiet', 'origin', "+refs/heads/${DefaultBranch}:$OriginRef")
# The template is public (SECURITY.md § GitHub App) and is fetched with no credential: the
# empty credential.helper, given last, clears every helper configured before it — gh's
# from `gh auth setup-git` included — so the App's token, limited to this repository, is
# never offered to the template's address; with no prompt, a private template fails here.
$prompt = $env:GIT_TERMINAL_PROMPT
$env:GIT_TERMINAL_PROMPT = '0'
try {
    $null = Invoke-Git $_Root @('-c', 'credential.helper=', 'fetch', '--quiet', "$($Template.clone_url)", "+refs/heads/${TemplateBranch}:$TemplateRef")
} finally { $env:GIT_TERMINAL_PROMPT = $prompt }
$BranchSha = @(Invoke-Git $_Root @('ls-remote', '--heads', 'origin', "refs/heads/$UpdateBranch") |
    Where-Object { $_ -match '^[0-9a-f]{40}\s' } | ForEach-Object { ($_ -split '\s+')[0] }) | Select-Object -First 1
if ($BranchSha) { $null = Invoke-Git $_Root @('fetch', '--quiet', 'origin', "+refs/heads/${UpdateBranch}:$BranchRef") }

$TemplateSha = @(Invoke-Git $_Root @('rev-parse', $TemplateRef))[0].Trim()
$ShortSha    = @(Invoke-Git $_Root @('rev-parse', '--short=7', $TemplateRef))[0].Trim()
$Title       = "$CommitPrefix$TemplateName at $ShortSha"

$OpenPr = @((Invoke-Gh @('pr', 'list', '--repo', $Repo, '--head', $UpdateBranch, '--state', 'open', '--json', 'number,body', '--limit', '1')) |
    ConvertFrom-Json) | Select-Object -First 1

# ── Build the branch in a worktree of its own ────────────────────────────────

$Work     = Join-Path ([IO.Path]::GetTempPath()) "template-update-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
$BodyFile = $null
try {
    $null = Invoke-Git $_Root @('worktree', 'add', '--quiet', '--detach', $Work, $OriginRef)

    # Only the template-owned paths the template has: a path it lacks is no change.
    $Present = @($TemplateOwnedPaths | Where-Object { @(Invoke-Git $Work @('ls-tree', '--name-only', $TemplateRef, '--', $_)).Count -gt 0 })
    if ($Present.Count -gt 0) { $null = Invoke-Git $Work (@('checkout', $TemplateRef, '--') + $Present) }

    $null = Invoke-Git $Work @('diff', '--cached', '--quiet') -AllowFail
    $Changed = $LASTEXITCODE -ne 0
    if (-not $Changed) {
        $global:LASTEXITCODE = 0
        if ($OpenPr) {
            Write-Host "ℹ️  The template-owned paths match $TemplateName at $ShortSha; pull request #$($OpenPr.number) is left as it is." -ForegroundColor DarkGray
        } else {
            Write-Host "✅ Up to date with $TemplateName at $ShortSha — nothing to take." -ForegroundColor Green
        }
        exit 0
    }

    $Status = @{ A = 'added'; M = 'modified'; D = 'deleted'; T = 'type changed' }
    $ChangedLines = @(Invoke-Git $Work @('diff', '--cached', '--name-status', '--no-renames') | Where-Object { $_ } | ForEach-Object {
        $letter, $path = $_ -split "`t", 2
        $word = if ($Status.ContainsKey($letter)) { $Status[$letter] } else { $letter }
        "- ``$path`` — $word"
    })
    $null = Invoke-Git $Work @('commit', '--quiet', '--no-verify', '-m', $Title)
    $NewTree = @(Invoke-Git $Work @('rev-parse', 'HEAD^{tree}'))[0].Trim()

    # CONTEXT.md is the project's own: never written here. Its rows that TEMPLATE.md now
    # carries are listed for a person to remove.
    $TemplateText = (Invoke-Git $_Root @('show', "${TemplateRef}:TEMPLATE.md") -AllowFail) -join "`n"
    $TemplateKeys = if ($LASTEXITCODE -eq 0) { @(Get-ContextKeys $TemplateText) } else { @() }
    $ProjectText  = (Invoke-Git $_Root @('show', "${OriginRef}:CONTEXT.md") -AllowFail) -join "`n"
    $ProjectKeys  = if ($LASTEXITCODE -eq 0) { @(Get-ContextKeys $ProjectText) } else { @() }
    $global:LASTEXITCODE = 0
    $Leftover = @($ProjectKeys | Where-Object { $TemplateKeys -contains $_ } | Select-Object -Unique | ForEach-Object {
        $heading, $key = $_ -split "`t", 2
        "- $heading — $key"
    })
    # Whether CONTEXT.md is over its budget is the branch's own context-budget check's
    # verdict — the budgets are declared there, once.
    $BudgetCheck = Join-Path $Work '.github/checks/check-context-budget.ps1'
    $OverBudget  = $false
    if (Test-Path -LiteralPath $BudgetCheck -PathType Leaf) {
        $verdict = @(& pwsh -NoProfile -File $BudgetCheck 2>&1 | ForEach-Object { "$_" })
        $OverBudget = $LASTEXITCODE -ne 0 -and [bool]($verdict | Where-Object { $_ -match 'CONTEXT\.md: \d+ words' })
        $global:LASTEXITCODE = 0
    }
    $Failing = if ($OverBudget) { ': the context-budget check fails until they are removed, and' } else { ';' }
    $ContextPart = if ($Leftover.Count -gt 0) {
        @(
            "``CONTEXT.md`` is the project's own, and this pull request leaves it as it is. It still holds the template rows below, which ``TEMPLATE.md`` now carries. " +
            "Remove each from ``CONTEXT.md`` with a commit on the ``$UpdateBranch`` branch$Failing a branch that carries your commit is never rebuilt."
            ''
            $Leftover
            ''
            "Also trim the Module Map's ``tests`` row to ``tests/README.md``, ``tests/conftest.py`` and ``tests/app/``: the template's test folders now sit in ``TEMPLATE.md``'s ``template tests`` row, which has a different key, so the list above cannot name them."
        ) -join "`n"
    } else {
        "``CONTEXT.md`` holds no template rows — none left to remove."
    }
    $Body = @(
        "Takes the template-owned paths from **$TemplateName** at ``$TemplateSha``."
        ''
        'Opened by the template-update Command (`.github/orchestrator/update.ps1`). It belongs to no issue; merge it once the required checks are green.'
        ''
        '## Changed paths'
        ''
        $ChangedLines
        ''
        '## CONTEXT.md: template rows to remove'
        ''
        $ContextPart
    ) -join "`n"
    $BodyFile = [IO.Path]::GetTempFileName()

    # ── Open or update the one pull request ───────────────────────────────────

    if (-not $OpenPr) {
        # A branch left behind by a closed pull request is replaced; any other push in
        # between makes the lease fail rather than lose it.
        $null = Invoke-Git $Work @('push', '--quiet', "--force-with-lease=refs/heads/${UpdateBranch}:$BranchSha", 'origin', "HEAD:refs/heads/$UpdateBranch")
        Set-Content -LiteralPath $BodyFile -Value $Body -Encoding utf8NoBOM -NoNewline
        $null = Invoke-Gh @('pr', 'create', '--repo', $Repo, '--head', $UpdateBranch, '--base', $DefaultBranch, '--title', $Title, '--body-file', $BodyFile)
        Write-Host "✅ Opened a pull request from ${UpdateBranch}: $Title" -ForegroundColor Green
        exit 0
    }

    $Subjects = @(Invoke-Git $_Root @('log', '--format=%s', "$OriginRef..$BranchRef") | Where-Object { $_ })
    $Foreign  = @($Subjects | Where-Object { -not $_.StartsWith($CommitPrefix) })
    if ($Foreign.Count -eq 0) {
        $BranchTree = @(Invoke-Git $_Root @('rev-parse', "$BranchRef^{tree}"))[0].Trim()
        if ($BranchTree -eq $NewTree) {
            Write-Host "ℹ️  Pull request #$($OpenPr.number) already carries $TemplateName at $ShortSha — nothing to push." -ForegroundColor DarkGray
            exit 0
        }
        $null = Invoke-Git $Work @('push', '--quiet', "--force-with-lease=refs/heads/${UpdateBranch}:$BranchSha", 'origin', "HEAD:refs/heads/$UpdateBranch")
        Set-Content -LiteralPath $BodyFile -Value $Body -Encoding utf8NoBOM -NoNewline
        $null = Invoke-Gh @('pr', 'edit', "$($OpenPr.number)", '--repo', $Repo, '--title', $Title, '--body-file', $BodyFile)
        Write-Host "✅ Rebuilt pull request #$($OpenPr.number): $Title" -ForegroundColor Green
        exit 0
    }

    # A person's commit is on the branch: never rewrite it.
    $Notice = "$NewerNotice **$TemplateName** at ``$ShortSha``. This branch carries hand edits, so it was not rebuilt; merge or close this pull request and a later run takes the newer template."
    $OldBody = "$($OpenPr.body)"
    if ($OldBody.Contains($Notice)) {
        Write-Host "ℹ️  Pull request #$($OpenPr.number) carries hand edits and already says a newer template exists." -ForegroundColor DarkGray
        exit 0
    }
    $Kept = @($OldBody -split "`r?`n" | Where-Object { -not $_.StartsWith($NewerNotice) }) -join "`n"
    Set-Content -LiteralPath $BodyFile -Value ($Kept.TrimEnd() + "`n`n$Notice") -Encoding utf8NoBOM -NoNewline
    $null = Invoke-Gh @('pr', 'edit', "$($OpenPr.number)", '--repo', $Repo, '--body-file', $BodyFile)
    Write-Host "⚠️  Pull request #$($OpenPr.number) carries hand edits; it now says $TemplateName at $ShortSha exists." -ForegroundColor Yellow
    exit 0
} finally {
    if ($BodyFile) { Remove-Item -LiteralPath $BodyFile -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $Work) { $null = & git -C $_Root worktree remove --force $Work 2>&1 }
    $null = & git -C $_Root worktree prune 2>&1
}
