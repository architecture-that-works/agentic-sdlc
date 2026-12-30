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
    map of itself, is template-owned and taken like any other path on the list. The one
    project-owned file an update adds to is .github/CODEOWNERS: a line for each protected
    path without a code owner (step 2).

    The Command reads the repository over REST (repos/{slug}). When it has no
    template_repository — the template itself, or any repository not created from a
    template — it says so and stops, with no git or gh write. Otherwise it:

      1. fetches the template's default branch from its clone_url and the project's
         default branch from origin, lists the template's tags from the same address
         (never stored under the project's refs/tags), and picks the version to take
         (Read-TemplateVersion, which setup's claim shares; TemplateVersion.ps1): the
         template's highest published release — no draft, no pre-release — tagged
         v<major>.<minor>.<patch> on its default branch, whose commit has a push run of
         the template's CI workflow (TemplateCiWorkflow in lib/Config.ps1) that concluded
         success, read per commit from the workflow-runs API fields head_sha and
         conclusion. A tag without a published release is never taken; a person releases
         a version by publishing a GitHub Release on a green commit (orchestrator guide
         § Take a newer template). With no version, it says so and exits 0, changing
         nothing; releases it cannot read stop it with a non-zero exit. When the project's template record names
         that commit or one after it, it says the project is already at or past the
         version and exits 0, changing nothing: unnamed, a project is never moved back.
         With -Version the release of exactly that name is taken and never another, also
         when it is older than what the project holds — the pull request then says it
         moves the project back, and from which template commit. When that version has no
         published release, its commit is not on the template's default branch, or the
         commit has no passing CI push run, the run stops with a non-zero exit naming which, changing nothing; so it does when
         the open pull request's branch carries a person's commit;
      2. builds, in a temporary worktree at the tip of origin's default branch (never
         the caller's checkout), the default branch with the template-owned paths
         checked out from that commit, as one commit
         `chore(template): take <template name> <version> at <short sha>`. The same commit writes
         the template record (.github/template-record.json, TemplateRecord.ps1): the
         commit taken and the blob id of every template-owned file there, which the
         full test run (test.ps1) compares a change with to decide whether to run
         Pester. Setup's claim wrote the first record; this Command renews it only when
         template-owned files change. It also appends to the project's
         .github/CODEOWNERS one line for each protected path (GovernancePaths) of the
         version taken that has no code owner, naming the owner or owners the file gives
         for itself. That version's own module, in a process of its own, says which paths
         those are; when it cannot, or the file is missing or gives no owner for itself,
         nothing is added and check-codeowners.ps1 names the paths on the pull request.
         No existing line changes. The paths taken are the ones
         the fetched template's own copy of this Command lists in $TemplateOwnedPaths,
         read as data and never run, so a path the template newly owns arrives with the
         checks that need it; when that list cannot be read, the run stops with a
         non-zero exit before any push;
         A template-owned folder is mirrored: a file the project's copy of it holds and
         the template no longer has is deleted on the branch, and listed as deleted;
      3. when those paths do not differ from the default branch, does nothing;
      4. pushes the branch `template-update` and opens one pull request — or, with one
         already open: rebuilds and force-pushes it (with lease) when every commit on it
         is this Command's own, pushing nothing when its tree would not change; leaves a
         branch that carries a person's commit alone and adds one line to the pull
         request saying a newer template exists.

    The pull request links the notes of the release it takes and the list of all the
    template's releases. It lists the changed paths, each code owner added with its path, and the
    template rows still left in the
    project's CONTEXT.md (from before TEMPLATE.md held them): under each '## ' heading, a
    table row whose first cell, or a bullet whose bold lead, also appears under the same
    heading of the template's TEMPLATE.md. Each is listed for a person to remove with a
    commit on the branch; the Command never writes CONTEXT.md. When the branch's own
    context-budget check finds CONTEXT.md over its budget, the pull request says that check
    fails until the rows are removed. It belongs to no issue and gets no label, and its
    branch is not a feature/ branch, so the orchestrator leaves it alone; a person
    merges it once the required checks are green.

    The project files the template has retired — the paths the fetched template's copy of
    this Command lists in $TemplateRetiredPaths, read as data like the owned list; an
    older template without that list retires none — are listed in the pull request when
    the project still has them, for a person to delete. The Command never deletes a
    project-owned file, and a retired file alone opens no pull request.

    Run by hand or by .github/workflows/template-update.yml (weekly, and by hand), the
    same way:  pwsh -NoProfile -File .github/orchestrator/update.ps1

    With -RecordOnly it takes nothing and writes only the template record, for a project
    that has none: one set up before setup wrote the first record (#639), whose first
    template update was made by an older copy of this Command, which wrote no record. Run it on the template-update branch: it reads the template
    commit that branch took from its newest `chore(template): take <name> [<version>] at
    <short sha>` commit, fetches the template, and writes .github/template-record.json for that commit
    — the template-owned paths its own copy of this Command lists, with the same
    ConvertTo-TemplateRecord — into the working tree. It commits and pushes nothing:
    commit the record on the branch and push, so it merges with the update pull request,
    which then runs no Pester (tests/README.md § When Pester runs). It stops with a
    non-zero exit, writing nothing, when no such commit is on HEAD or the template's
    default branch does not hold it.

.PARAMETER Root
    The root of the repository this Command acts on, from any folder: its .env and git
    repository are used. Default: the repository this script is in.

.PARAMETER RecordOnly
    Write only the template record of the template commit the checked-out branch took.

.PARAMETER Version
    The template version to take, as v<major>.<minor>.<patch>: one with a published
    release. Default: empty, the newest release with green CI. Any other form stops the run with a non-zero exit before any
    git or gh call.

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/update.ps1

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/update.ps1 -Version v0.1.0

.EXAMPLE
    git switch template-update
    pwsh -NoProfile -File .github/orchestrator/update.ps1 -RecordOnly
    git add .github/template-record.json
    git commit -m "chore(template): record the template commit taken"
    git push
#>
param([string]$Root = '', [switch]$RecordOnly, [string]$Version = '')

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot\TargetFolder.ps1"
$_Root = Set-TargetFolder -Root $Root

. "$PSScriptRoot\Settings.ps1"
Import-Settings -Root $_Root

if (-not (Get-Module Orchestrator)) { Import-Module "$PSScriptRoot\Orchestrator.psd1" }

# The template record and the owned-list parser: $TemplateRecordPath, Read-TemplateOwnedPaths,
# Test-TemplateOwnedPath, ConvertTo-TemplateRecord, Format-TemplateRecordText,
# Get-TakenTemplateCommit.
. "$PSScriptRoot/TemplateRecord.ps1"
# The template's versions: ConvertTo-TemplateVersion, Get-MoveBackVerdict.
. "$PSScriptRoot/TemplateVersion.ps1"

# The version the owner named, read as text and checked against the one version pattern
# before any git or gh call; $Version is later the version chosen.
$NamedVersion = "$Version".Trim()
if ($NamedVersion -and -not (ConvertTo-TemplateVersion $NamedVersion)) {
    Write-Error "-Version '$NamedVersion' is no template version: it must look like v<major>.<minor>.<patch> — nothing is taken."
    exit 1
}

# The template-owned paths — the one list (TEMPLATE.md: "The template has one copy of each file").
# A contract across template versions: every later version of this Command reads this
# variable as data from the template ref's copy of this file (Read-TemplateOwnedPaths), never
# running it, so keep its name and its form — one array of single string literals.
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

# The project-owned files the template has retired — the one list. Read as data from the
# template ref's copy of this file like $TemplateOwnedPaths, in the same form; an entry
# still in the project is listed in the pull request for a person to delete (#539).
$TemplateRetiredPaths = @(
    'ISSUES.md'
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

# Runs git in -Dir against the template, with no credential: the template is public
# (SECURITY.md § GitHub App), and the empty credential.helper, given last, clears every
# helper configured before it — gh's from `gh auth setup-git` included — so the App's
# token, limited to this repository, is never offered to the template's address; with no
# prompt, a private template fails here.
function Invoke-TemplateGit {
    param([Parameter(Mandatory)][string]$Dir, [Parameter(Mandatory)][string[]]$GitArgs)
    $prompt = $env:GIT_TERMINAL_PROMPT
    $env:GIT_TERMINAL_PROMPT = '0'
    try {
        return Invoke-Git $Dir (@('-c', 'credential.helper=') + $GitArgs)
    } finally { $env:GIT_TERMINAL_PROMPT = $prompt }
}

# Whether commit -Ancestor is -Descendant or an ancestor of it, read from the exit code of
# `git merge-base --is-ancestor`; a commit git does not hold gives $false.
function Test-GitAncestor {
    param([Parameter(Mandatory)][string]$Ancestor, [Parameter(Mandatory)][string]$Descendant)
    $null = Invoke-Git $_Root @('merge-base', '--is-ancestor', $Ancestor, $Descendant) -AllowFail
    $is = $LASTEXITCODE -eq 0
    $global:LASTEXITCODE = 0
    return $is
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

# Pure: the project files under a template-owned folder (an -Owned path ending in '/')
# that the template's tree (-TemplateFiles) no longer has, in -ProjectFiles order. Template-
# owned paths are never edited in a project, so mirroring the folder loses no project work.
function Get-RemovedOwnedFiles {
    param([string[]]$Owned = @(), [string[]]$ProjectFiles = @(), [string[]]$TemplateFiles = @())
    $folders  = @($Owned | Where-Object { $_ -and $_.EndsWith('/') })
    $template = [System.Collections.Generic.HashSet[string]]::new([string[]]@($TemplateFiles | Where-Object { $_ }))
    return @($ProjectFiles | Where-Object {
        $_ -and -not $template.Contains($_) -and (Test-TemplateOwnedPath -Path $_ -Owned $folders)
    })
}

# Pure: the -Retired paths the project still has — a file by its path, a folder (ending
# in '/') by any file under it — in -Retired order.
function Get-RetiredLeftovers {
    param([string[]]$Retired = @(), [string[]]$ProjectFiles = @())
    $files = @($ProjectFiles | Where-Object { $_ })
    return @($Retired | Where-Object {
        $path = $_
        $path -and @($files | Where-Object { Test-TemplateOwnedPath -Path $_ -Owned @($path) }).Count -gt 0
    })
}

# Pure: the sha of the one branch `git ls-remote --heads` printed, or $null when it printed none.
function Select-RemoteBranchSha {
    param([string[]]$Lines = @())
    return @($Lines | Where-Object { $_ -match '^[0-9a-f]{40}\s' } | ForEach-Object { ($_ -split '\s+')[0] }) | Select-Object -First 1
}

# Writes the template record of the template -Template at -Sha — every file under -Paths
# there, with its blob id (ConvertTo-TemplateRecord) — into the tree at -Dir, in the
# record's one text form (Format-TemplateRecordText).
function Write-TemplateRecord {
    param([Parameter(Mandatory)][string]$Dir, [Parameter(Mandatory)][string]$Template, [Parameter(Mandatory)][string]$Sha, [string[]]$Paths)
    $treeLines = @(Invoke-Git $_Root (@('-c', 'core.quotePath=false', 'ls-tree', '-r', $Sha, '--') + $Paths))
    $record    = ConvertTo-TemplateRecord -Template $Template -Commit $Sha -TreeLines $treeLines
    $file      = Join-Path $Dir $TemplateRecordPath
    $null = New-Item -ItemType Directory -Force -Path (Split-Path $file)
    Set-Content -LiteralPath $file -Value (Format-TemplateRecordText -Record $record) -Encoding utf8NoBOM -NoNewline
}

# Pure: the template-owned paths the template has — each -Listings record (Path, and the
# Lines `git ls-tree` printed for it) that listed anything, in order. A path the template
# lacks is no change.
function Select-PresentPaths {
    param([object[]]$Listings = @())
    return @($Listings | Where-Object { @($_.Lines).Count -gt 0 } | ForEach-Object { $_.Path })
}

# Pure: the pull request's line for each path `git diff --name-status` printed, with its
# change in words.
function Format-ChangedPathLines {
    param([string[]]$NameStatus = @())
    $status = @{ A = 'added'; M = 'modified'; D = 'deleted'; T = 'type changed' }
    return @($NameStatus | Where-Object { $_ } | ForEach-Object {
        $letter, $path = $_ -split "`t", 2
        $word = if ($status.ContainsKey($letter)) { $status[$letter] } else { $letter }
        "- ``$path`` — $word"
    })
}

# Pure: the pull request's line for each row key (Get-ContextKeys) CONTEXT.md still holds
# that TEMPLATE.md now carries, once each.
function Format-ContextLeftovers {
    param([string[]]$ProjectKeys = @(), [string[]]$TemplateKeys = @())
    return @($ProjectKeys | Where-Object { $TemplateKeys -contains $_ } | Select-Object -Unique | ForEach-Object {
        $heading, $key = $_ -split "`t", 2
        "- $heading — $key"
    })
}

# Pure: whether the branch's context-budget check found CONTEXT.md over its budget — it
# failed, and said so for CONTEXT.md.
function Test-ContextOverBudget {
    param([int]$ExitCode, [string[]]$Output = @())
    return $ExitCode -ne 0 -and [bool]($Output | Where-Object { $_ -match 'CONTEXT\.md: \d+ words' })
}

# Pure: the text that appends -Lines to a file holding -Text, in that file's own line
# ending, on a line of their own when its last line has no ending.
function Get-AppendText {
    param([string]$Text = '', [Parameter(Mandatory)][string[]]$Lines)
    $eol  = if ($Text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $lead = if ($Text -and -not $Text.EndsWith("`n")) { $eol } else { '' }
    return $lead + (@($Lines | ForEach-Object { "$_$eol" }) -join '')
}

# Pure: the pull request's section naming each code-owner line added to the project's
# .github/CODEOWNERS (-Lines: '<pattern> <owner> [<owner>...]'); nothing when none was. In
# backticks, so no owner is mentioned by it.
function Format-AddedOwners {
    param([string[]]$Lines = @())
    if ($Lines.Count -eq 0) { return }
    '## Code owners added'
    ''
    "This version protects paths that had no code owner here. These lines were added at the end of the project's ``.github/CODEOWNERS``, for the owner the file gives for itself; to choose another, change them with a commit on the branch."
    ''
    foreach ($line in $Lines) {
        $pattern, $owners = $line -split ' ', 2
        "- ``$pattern`` — ``$owners``"
    }
    ''
}

# Pure: the template-update pull request's body — the links to the notes of the release
# taken (-ReleaseUrl) and to all releases (-ReleasesUrl), the changed paths, the code-owner
# lines added (-AddedOwners), the CONTEXT.md rows
# to remove (-Leftover) and whether the budget check fails until they go, and the retired
# project files the project still has (-Retired). With -MoveBackFrom (the template commit
# the project's record names) it says the pull request moves the project back from it.
function Format-UpdateBody {
    param([string]$TemplateName, [string]$Version, [string]$TemplateSha, [string]$Branch, [string[]]$ChangedLines = @(),
        [string[]]$Leftover = @(), [bool]$OverBudget, [string[]]$Retired = @(), [string]$MoveBackFrom = '',
        [string[]]$AddedOwners = @(), [string]$ReleaseUrl, [string]$ReleasesUrl)
    $moveBack = if ($MoveBackFrom) {
        @("**This pull request moves the project back**: from template commit ``$MoveBackFrom`` to **$TemplateName** $Version at ``$TemplateSha``, the version named by hand.", '')
    } else { @() }
    $retiredLines = @($Retired | ForEach-Object { "- ``$_``" })
    $retiredPart = if ($retiredLines.Count -gt 0) {
        @(
            "The template no longer has these files. They are the project's own, so this pull request leaves them as they are; delete each that the project no longer needs with a commit on the ``$Branch`` branch — a branch that carries your commit is never rebuilt."
            ''
            $retiredLines
        ) -join "`n"
    } else {
        'The project holds no file the template retired — none to delete.'
    }
    $failing = if ($OverBudget) { ': the context-budget check fails until they are removed, and' } else { ';' }
    $contextPart = if ($Leftover.Count -gt 0) {
        @(
            "``CONTEXT.md`` is the project's own, and this pull request leaves it as it is. It still holds the template rows below, which ``TEMPLATE.md`` now carries. " +
            "Remove each from ``CONTEXT.md`` with a commit on the ``$Branch`` branch$failing a branch that carries your commit is never rebuilt."
            ''
            $Leftover
            ''
            "Also trim the Module Map's ``tests`` row to ``tests/README.md``, ``tests/conftest.py`` and ``tests/app/``: the template's test folders now sit in ``TEMPLATE.md``'s ``template tests`` row, which has a different key, so the list above cannot name them."
        ) -join "`n"
    } else {
        "``CONTEXT.md`` holds no template rows — none left to remove."
    }
    return @(
        "Takes the template-owned paths from **$TemplateName** $Version at ``$TemplateSha``."
        ''
        $moveBack
        "What is new: [the notes of $Version]($ReleaseUrl). When the project skipped versions, see [all releases]($ReleasesUrl)."
        ''
        'Opened by the template-update Command (`.github/orchestrator/update.ps1`). It belongs to no issue; merge it once the required checks are green.'
        ''
        '## Changed paths'
        ''
        $ChangedLines
        ''
        Format-AddedOwners -Lines $AddedOwners
        '## CONTEXT.md: template rows to remove'
        ''
        $contextPart
        ''
        '## Project files the template retired'
        ''
        $retiredPart
    ) -join "`n"
}

# Pure: the message when the template-owned paths already match the template — Text and
# Color, naming the open pull request when there is one (-PrNumber 0: none).
function Get-UnchangedNote {
    param([int]$PrNumber, [string]$TemplateName, [string]$Version, [string]$ShortSha)
    if ($PrNumber) {
        return [pscustomobject]@{ Text = "ℹ️  The template-owned paths match $TemplateName $Version at $ShortSha; pull request #$PrNumber is left as it is."; Color = 'DarkGray' }
    }
    return [pscustomobject]@{ Text = "✅ Up to date with $TemplateName $Version at $ShortSha — nothing to take."; Color = 'Green' }
}

# Pure: what to do with the open pull request. Its branch carries only this Command's
# commits (-Subjects all start with -Prefix): 'carried' when its tree is the new one,
# else 'rebuild'. A person's commit is on it: 'notice-present' when its body already
# holds -Notice, else 'add-notice'.
function Get-OpenPrAction {
    param([string[]]$Subjects = @(), [string]$Prefix, [string]$BranchTree, [string]$NewTree,
        [AllowEmptyString()][string]$Body = '', [string]$Notice)
    $foreign = @($Subjects | Where-Object { -not $_.StartsWith($Prefix) })
    if ($foreign.Count -eq 0) {
        if ($BranchTree -eq $NewTree) { return 'carried' }
        return 'rebuild'
    }
    if ($Body.Contains($Notice)) { return 'notice-present' }
    return 'add-notice'
}

# Pure: the pull request's body with an older newer-template line (one starting with
# -Lead) dropped and -Notice added last.
function Get-NoticedBody {
    param([AllowEmptyString()][string]$Body = '', [string]$Lead, [string]$Notice)
    $kept = @($Body -split "`r?`n" | Where-Object { -not $_.StartsWith($Lead) }) -join "`n"
    return $kept.TrimEnd() + "`n`n$Notice"
}

# The protected paths of the version whose tree is at -Dir that the CODEOWNERS file there
# leaves without a code owner. That tree's own module answers, in a process of its own: this
# one has the project's current path list loaded. It runs in that tree, because a version
# before #736 finds its repository from the current folder when it is imported. A version
# that cannot answer gives none.
function Read-UncoveredPaths {
    param([Parameter(Mandatory)][string]$Dir)
    $ask = {
        param($Manifest, $File)
        $ErrorActionPreference = 'Stop'
        Import-Module $Manifest
        Get-UncoveredGovernancePaths -Text ([IO.File]::ReadAllText($File))
    }
    Push-Location -LiteralPath $Dir
    try {
        $out = @(& pwsh -NoProfile -Command $ask -args (Join-Path $Dir '.github/orchestrator/Orchestrator.psd1'), (Join-Path $Dir '.github/CODEOWNERS') 2>&1)
    } finally { Pop-Location }
    $exit = $LASTEXITCODE
    $global:LASTEXITCODE = 0
    if ($exit -ne 0) {
        Write-Host "⚠️  The version taken could not say which protected paths have no code owner — none is added: $($out -join ' ')" -ForegroundColor Yellow
        return
    }
    return @($out | Where-Object { $_ -is [string] })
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
# --no-tags: the template's tags are only listed (ls-remote below), never stored under the
# project's refs/tags, where a project's own v-tags carry meaning.
$null = Invoke-TemplateGit $_Root @('fetch', '--quiet', '--no-tags', "$($Template.clone_url)", "+refs/heads/${TemplateBranch}:$TemplateRef")

# ── -RecordOnly: the record of the commit the checked-out branch took ─────────
# Only the template record is written, into the caller's working tree; nothing is
# committed, pushed or opened.
if ($RecordOnly) {
    $short = Get-TakenTemplateCommit -Prefix $CommitPrefix -Subjects @(Invoke-Git $_Root @('log', '--first-parent', '--format=%s', 'HEAD'))
    if (-not $short) {
        Write-Error "HEAD carries no `"$CommitPrefix<name> [<version>] at <sha>`" commit — run -RecordOnly on the template-update branch."
        exit 1
    }
    $taken = @(Invoke-Git $_Root @('rev-parse', '--verify', '--quiet', "$short^{commit}") -AllowFail) | Select-Object -First 1
    $onBranch = $LASTEXITCODE -eq 0 -and $taken -and (Test-GitAncestor "$taken".Trim() $TemplateRef)
    $global:LASTEXITCODE = 0
    if (-not $onBranch) {
        Write-Error "$TemplateName's $TemplateBranch holds no commit $short, the one HEAD took — nothing is written."
        exit 1
    }
    $taken = "$taken".Trim()
    $source = Invoke-Git $_Root @('show', "${taken}:.github/orchestrator/update.ps1") -AllowFail
    try {
        if ($LASTEXITCODE -ne 0) { throw "$taken declares no readable `$TemplateOwnedPaths: .github/orchestrator/update.ps1 cannot be read there." }
        $RecordPaths = @(Read-TemplateOwnedPaths -Text ($source -join "`n") -Ref $taken)
    } catch {
        Write-Error $_.Exception.Message
        exit 1
    }
    Write-TemplateRecord -Dir $_Root -Template "$($Template.full_name)" -Sha $taken -Paths $RecordPaths
    Write-Host "✅ Wrote $TemplateRecordPath for $TemplateName at $short — commit it on this branch and push." -ForegroundColor Green
    exit 0
}

$BranchSha = Select-RemoteBranchSha -Lines @(Invoke-Git $_Root @('ls-remote', '--heads', 'origin', "refs/heads/$UpdateBranch"))
if ($BranchSha) { $null = Invoke-Git $_Root @('fetch', '--quiet', 'origin', "+refs/heads/${UpdateBranch}:$BranchRef") }

# Only a version is taken: the template's highest published release on its default branch
# whose commit passed CI (Read-TemplateVersion). No version ends the run here, changing
# nothing. A named version is taken as named or not at all: one without a published release,
# off the branch or red stops the run here, changing nothing.
$TagLines = @(Invoke-TemplateGit $_Root @('ls-remote', '--tags', "$($Template.clone_url)"))
$Chosen   = Read-TemplateVersion -Template "$($Template.full_name)" -Branch $TemplateBranch -TagLines $TagLines `
    -BranchCommits @(Invoke-Git $_Root @('rev-list', $TemplateRef)) -Version $NamedVersion
if (-not $Chosen) {
    Write-Host "ℹ️  No release (v<major>.<minor>.<patch>) on $TemplateName's $TemplateBranch has a passing CI push run — nothing is taken." -ForegroundColor DarkGray
    exit 0
}
switch ("$($Chosen.Reason)") {
    'no-release' {
        Write-Error "$NamedVersion has no published release on $($Template.full_name) — nothing is taken."
        exit 1
    }
    'not-on-branch' {
        Write-Error "$TemplateName's $TemplateBranch does not hold the commit of $NamedVersion — nothing is taken."
        exit 1
    }
    'not-green' {
        Write-Error "$NamedVersion on $TemplateName's $TemplateBranch has no passing CI push run — nothing is taken."
        exit 1
    }
}
$TemplateSha = $Chosen.Sha
$Version     = $Chosen.Version
$ShortSha    = @(Invoke-Git $_Root @('rev-parse', '--short=7', $TemplateSha))[0].Trim()
$Title       = "$CommitPrefix$TemplateName $Version at $ShortSha"

# Unnamed, a project is never moved back: the template commit its record names (usable only
# when the fetched template holds it) at or past the version leaves it as it is. With no
# usable record the version is taken. A named version past which the record lies moves the
# project back, from the record's commit, and the pull request says so.
$recordText = (Invoke-Git $_Root @('show', "${OriginRef}:$TemplateRecordPath") -AllowFail) -join "`n"
$record     = if ($LASTEXITCODE -eq 0) { Read-TemplateRecord -Text $recordText } else { $null }
$global:LASTEXITCODE = 0
$Base = ''
if ($record) {
    $null = Invoke-Git $_Root @('rev-parse', '--verify', '--quiet', "$($record.Commit)^{commit}") -AllowFail
    if ($LASTEXITCODE -eq 0 -and (Test-GitAncestor $record.Commit $TemplateRef)) { $Base = $record.Commit }
    $global:LASTEXITCODE = 0
}
$BaseHasTag = [bool]$Base -and (Test-GitAncestor $TemplateSha $Base)
$MoveBackFrom = ''
switch (Get-MoveBackVerdict -TagSha $TemplateSha -BaseSha $Base -BaseHasTag $BaseHasTag -Named:([bool]$NamedVersion)) {
    'at-or-past' {
        Write-Host "✅ $Repo is already at or past $TemplateName $Version — nothing is taken." -ForegroundColor Green
        exit 0
    }
    'move-back' { $MoveBackFrom = $Base }
}

# The paths taken are the ones the template being taken owns: its own copy of this Command
# declares them, read as data. A path it newly owns so arrives with the checks that need it.
# An unreadable list stops the run here, before any worktree, push or pull request.
$source = Invoke-Git $_Root @('show', "${TemplateSha}:.github/orchestrator/update.ps1") -AllowFail
if ($LASTEXITCODE -ne 0) {
    Write-Error "$TemplateRef declares no readable `$TemplateOwnedPaths: .github/orchestrator/update.ps1 cannot be read there ($($source -join ' '))."
    exit 1
}
try {
    $TakenPaths   = @(Read-TemplateOwnedPaths -Text ($source -join "`n") -Ref $TemplateRef)
    $RetiredPaths = @(Read-TemplateOwnedPaths -Text ($source -join "`n") -Ref $TemplateRef -Name 'TemplateRetiredPaths' -Optional)
} catch {
    Write-Error $_.Exception.Message
    exit 1
}

$OpenPr = @((Invoke-Gh @('pr', 'list', '--repo', $Repo, '--head', $UpdateBranch, '--state', 'open', '--json', 'number,body', '--limit', '1')) |
    ConvertFrom-Json) | Select-Object -First 1

# ── Build the branch in a worktree of its own ────────────────────────────────

$Work     = Join-Path ([IO.Path]::GetTempPath()) "template-update-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
$BodyFile = $null
try {
    $null = Invoke-Git $_Root @('worktree', 'add', '--quiet', '--detach', $Work, $OriginRef)

    # Only the template-owned paths the template has: a path it lacks is no change.
    $Listings = @(foreach ($path in $TakenPaths) {
        [pscustomobject]@{ Path = $path; Lines = @(Invoke-Git $Work @('ls-tree', '--name-only', $TemplateSha, '--', $path)) }
    })
    $Present = @(Select-PresentPaths -Listings $Listings)
    if ($Present.Count -gt 0) { $null = Invoke-Git $Work (@('checkout', $TemplateSha, '--') + $Present) }

    # A template-owned folder is mirrored: what the template removed from it goes too.
    $ProjectFiles  = @(Invoke-Git $_Root @('-c', 'core.quotePath=false', 'ls-tree', '-r', '--name-only', $OriginRef) | Where-Object { $_ })
    $TemplateFiles = @(Invoke-Git $_Root @('-c', 'core.quotePath=false', 'ls-tree', '-r', '--name-only', $TemplateSha) | Where-Object { $_ })
    $Removed = @(Get-RemovedOwnedFiles -Owned $TakenPaths -ProjectFiles $ProjectFiles -TemplateFiles $TemplateFiles)
    if ($Removed.Count -gt 0) { $null = Invoke-Git $Work (@('rm', '--quiet', '--') + $Removed) }

    $null = Invoke-Git $Work @('diff', '--cached', '--quiet') -AllowFail
    $Changed = $LASTEXITCODE -ne 0
    if (-not $Changed) {
        $global:LASTEXITCODE = 0
        $note = Get-UnchangedNote -PrNumber $(if ($OpenPr) { $OpenPr.number } else { 0 }) -TemplateName $TemplateName -Version $Version -ShortSha $ShortSha
        Write-Host $note.Text -ForegroundColor $note.Color
        exit 0
    }

    $ChangedLines = @(Format-ChangedPathLines -NameStatus @(Invoke-Git $Work @('diff', '--cached', '--name-status', '--no-renames')))
    # The template record, in the same commit as the files it names: the commit taken and
    # the blob id of every file under the template-owned paths there. Written only when
    # template-owned files change — a record alone never opens a pull request.
    Write-TemplateRecord -Dir $Work -Template "$($Template.full_name)" -Sha $TemplateSha -Paths $TakenPaths
    $null = Invoke-Git $Work @('add', '--', $TemplateRecordPath)
    # CODEOWNERS is the project's own: only appended to, so every existing byte stays.
    $OwnersFile  = Join-Path $Work '.github/CODEOWNERS'
    $AddedOwners = @()
    if (Test-Path -LiteralPath $OwnersFile -PathType Leaf) {
        $OwnersText  = [IO.File]::ReadAllText($OwnersFile)
        $AddedOwners = @(Get-MissingCodeOwnersLines -Text $OwnersText -Uncovered @(Read-UncoveredPaths -Dir $Work))
        if ($AddedOwners.Count -gt 0) {
            [IO.File]::AppendAllText($OwnersFile, (Get-AppendText -Text $OwnersText -Lines $AddedOwners))
            $null = Invoke-Git $Work @('add', '--', '.github/CODEOWNERS')
        }
    }
    $null = Invoke-Git $Work @('commit', '--quiet', '--no-verify', '-m', $Title)
    $NewTree = @(Invoke-Git $Work @('rev-parse', 'HEAD^{tree}'))[0].Trim()

    # CONTEXT.md is the project's own: never written here. Its rows that TEMPLATE.md now
    # carries are listed for a person to remove.
    $TemplateText = (Invoke-Git $_Root @('show', "${TemplateSha}:TEMPLATE.md") -AllowFail) -join "`n"
    $TemplateKeys = if ($LASTEXITCODE -eq 0) { @(Get-ContextKeys $TemplateText) } else { @() }
    $ProjectText  = (Invoke-Git $_Root @('show', "${OriginRef}:CONTEXT.md") -AllowFail) -join "`n"
    $ProjectKeys  = if ($LASTEXITCODE -eq 0) { @(Get-ContextKeys $ProjectText) } else { @() }
    $global:LASTEXITCODE = 0
    $Leftover = @(Format-ContextLeftovers -ProjectKeys $ProjectKeys -TemplateKeys $TemplateKeys)
    # Whether CONTEXT.md is over its budget is the branch's own context-budget check's
    # verdict — the budgets are declared there, once.
    $BudgetCheck = Join-Path $Work '.github/checks/check-context-budget.ps1'
    $OverBudget  = $false
    if (Test-Path -LiteralPath $BudgetCheck -PathType Leaf) {
        $verdict = @(& pwsh -NoProfile -File $BudgetCheck 2>&1 | ForEach-Object { "$_" })
        $OverBudget = Test-ContextOverBudget -ExitCode $LASTEXITCODE -Output $verdict
        $global:LASTEXITCODE = 0
    }
    # A project-owned file the template retired is listed, never deleted.
    $Retired = @(Get-RetiredLeftovers -Retired $RetiredPaths -ProjectFiles $ProjectFiles)
    $Body = Format-UpdateBody -TemplateName $TemplateName -Version $Version -TemplateSha $TemplateSha -Branch $UpdateBranch `
        -ChangedLines $ChangedLines -Leftover $Leftover -OverBudget $OverBudget -Retired $Retired -MoveBackFrom $MoveBackFrom -AddedOwners $AddedOwners `
        -ReleaseUrl $Chosen.Url -ReleasesUrl "$($Template.html_url)/releases"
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

    # A person's commit on the branch is never rewritten.
    $Subjects   = @(Invoke-Git $_Root @('log', '--format=%s', "$OriginRef..$BranchRef") | Where-Object { $_ })
    $BranchTree = @(Invoke-Git $_Root @('rev-parse', "$BranchRef^{tree}"))[0].Trim()
    $Notice     = "$NewerNotice **$TemplateName** $Version at ``$ShortSha``. This branch carries hand edits, so it was not rebuilt; merge or close this pull request and a later run takes the newer template."
    $OldBody    = "$($OpenPr.body)"
    $Action     = Get-OpenPrAction -Subjects $Subjects -Prefix $CommitPrefix -BranchTree $BranchTree -NewTree $NewTree -Body $OldBody -Notice $Notice
    # A named version is delivered or the run fails: a branch with a person's commit is
    # left as it is, with no notice (a newer-template line would be wrong for an older one).
    if ($NamedVersion -and $Action -in @('notice-present', 'add-notice')) {
        Write-Error "Pull request #$($OpenPr.number) carries hand edits, so $NamedVersion was not taken — merge or close it, then run again."
        exit 1
    }
    switch ($Action) {
        'carried' {
            Write-Host "ℹ️  Pull request #$($OpenPr.number) already carries $TemplateName $Version at $ShortSha — nothing to push." -ForegroundColor DarkGray
            exit 0
        }
        'rebuild' {
            $null = Invoke-Git $Work @('push', '--quiet', "--force-with-lease=refs/heads/${UpdateBranch}:$BranchSha", 'origin', "HEAD:refs/heads/$UpdateBranch")
            Set-Content -LiteralPath $BodyFile -Value $Body -Encoding utf8NoBOM -NoNewline
            $null = Invoke-Gh @('pr', 'edit', "$($OpenPr.number)", '--repo', $Repo, '--title', $Title, '--body-file', $BodyFile)
            Write-Host "✅ Rebuilt pull request #$($OpenPr.number): $Title" -ForegroundColor Green
            exit 0
        }
        'notice-present' {
            Write-Host "ℹ️  Pull request #$($OpenPr.number) carries hand edits and already says a newer template exists." -ForegroundColor DarkGray
            exit 0
        }
        'add-notice' {
            Set-Content -LiteralPath $BodyFile -Value (Get-NoticedBody -Body $OldBody -Lead $NewerNotice -Notice $Notice) -Encoding utf8NoBOM -NoNewline
            $null = Invoke-Gh @('pr', 'edit', "$($OpenPr.number)", '--repo', $Repo, '--body-file', $BodyFile)
            Write-Host "⚠️  Pull request #$($OpenPr.number) carries hand edits; it now says $TemplateName $Version at $ShortSha exists." -ForegroundColor Yellow
            exit 0
        }
    }
} finally {
    if ($BodyFile) { Remove-Item -LiteralPath $BodyFile -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $Work) { $null = & git -C $_Root worktree remove --force $Work 2>&1 }
    $null = & git -C $_Root worktree prune 2>&1
}
