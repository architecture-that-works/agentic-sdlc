#Requires -Version 7.0

<#
.SYNOPSIS
    Take a newer template: open, or update, one pull request that carries the template's
    newer template-owned files.

.DESCRIPTION
    Takes the template's newest published release whose CI passed, or the one -Version names. It
    pushes the branch template-update and opens or updates one pull request, which a person
    merges once the required checks are green. What it takes, lists and leaves alone is in
    .github/orchestrator/README.md § Take a newer template.

    It never deletes a project-owned file: the pull request lists what a person has to remove.
    It never rebuilds a branch that carries a person's commit. In a repository that was not
    created from a template it changes nothing.

    Exit codes: 0 when the pull request is up to date or there is nothing to take; non-zero when
    the run stopped, with the reason, also when the version named with -Version cannot be taken.

.PARAMETER Root
    The repository to act on. Default: the repository this script is in.

.PARAMETER RecordOnly
    Write only the template record, for the template commit that the checked-out
    template-update branch took; commit and push it yourself. For a project set up before
    setup wrote the first record (#639).

.PARAMETER Version
    The published release to take, as v<major>.<minor>.<patch>, also when it is older than
    what the project holds. Default: the newest release with green CI.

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

if (-not (Get-Module Orchestrator)) { Import-Module "$PSScriptRoot\Orchestrator.psd1" }

. "$PSScriptRoot/TemplateRecord.ps1"
. "$PSScriptRoot/TemplateVersion.ps1"

# $Version later holds the version chosen, so the one named is kept apart.
$NamedVersion = "$Version".Trim()
if ($NamedVersion -and -not (ConvertTo-TemplateVersion $NamedVersion)) {
    Write-Error "-Version '$NamedVersion' is no template version: it must look like v<major>.<minor>.<patch> — nothing is taken."
    exit 1
}

# Later versions of this Command read this list as data from the template's copy of this file:
# keep its name and its form, one array of single string literals.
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

# The project-owned files the template retired; read as data too, so keep its name and form (#539).
$TemplateRetiredPaths = @(
    'ISSUES.md'
)

$UpdateBranch  = 'template-update'
$CommitPrefix  = 'chore(template): take '
$NewerNotice   = 'A newer template exists:'

# With -AllowFail the caller reads the exit code from $LASTEXITCODE.
function Invoke-Git {
    param([Parameter(Mandatory)][string]$Dir, [Parameter(Mandatory)][string[]]$GitArgs, [switch]$AllowFail)
    $out = @(& git -C $Dir @GitArgs 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0 -and -not $AllowFail) {
        throw "git $($GitArgs -join ' ') failed: $($out -join "`n")"
    }
    return $out
}

# The template is fetched without a credential: the empty credential.helper clears every helper
# set before it, so the App's token is never offered to the template's address.
function Invoke-TemplateGit {
    param([Parameter(Mandatory)][string]$Dir, [Parameter(Mandatory)][string[]]$GitArgs)
    $prompt = $env:GIT_TERMINAL_PROMPT
    $env:GIT_TERMINAL_PROMPT = '0'
    try {
        return Invoke-Git $Dir (@('-c', 'credential.helper=') + $GitArgs)
    } finally { $env:GIT_TERMINAL_PROMPT = $prompt }
}

# A commit git does not hold gives $false.
function Test-GitAncestor {
    param([Parameter(Mandatory)][string]$Ancestor, [Parameter(Mandatory)][string]$Descendant)
    $null = Invoke-Git $_Root @('merge-base', '--is-ancestor', $Ancestor, $Descendant) -AllowFail
    $is = $LASTEXITCODE -eq 0
    $global:LASTEXITCODE = 0
    return $is
}

# One "<heading>`t<key>" per table row (its first cell) or bullet (its bold lead) under a '## ' heading.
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

# Template-owned paths are never edited in a project, so mirroring a folder loses no project work.
function Get-RemovedOwnedFiles {
    param([string[]]$Owned = @(), [string[]]$ProjectFiles = @(), [string[]]$TemplateFiles = @())
    $folders  = @($Owned | Where-Object { $_ -and $_.EndsWith('/') })
    $template = [System.Collections.Generic.HashSet[string]]::new([string[]]@($TemplateFiles | Where-Object { $_ }))
    return @($ProjectFiles | Where-Object {
        $_ -and -not $template.Contains($_) -and (Test-TemplateOwnedPath -Path $_ -Owned $folders)
    })
}

function Get-RetiredLeftovers {
    param([string[]]$Retired = @(), [string[]]$ProjectFiles = @())
    $files = @($ProjectFiles | Where-Object { $_ })
    return @($Retired | Where-Object {
        $path = $_
        $path -and @($files | Where-Object { Test-TemplateOwnedPath -Path $_ -Owned @($path) }).Count -gt 0
    })
}

function Write-TemplateRecord {
    param([Parameter(Mandatory)][string]$Dir, [Parameter(Mandatory)][string]$Template, [Parameter(Mandatory)][string]$Sha, [string[]]$Paths)
    $treeLines = @(Invoke-Git $_Root (@('-c', 'core.quotePath=false', 'ls-tree', '-r', $Sha, '--') + $Paths))
    $record    = ConvertTo-TemplateRecord -Template $Template -Commit $Sha -TreeLines $treeLines
    $file      = Join-Path $Dir $TemplateRecordPath
    $null = New-Item -ItemType Directory -Force -Path (Split-Path $file)
    Set-Content -LiteralPath $file -Value (Format-TemplateRecordText -Record $record) -Encoding utf8NoBOM -NoNewline
}

function Format-ChangedPathLines {
    param([string[]]$NameStatus = @())
    $status = @{ A = 'added'; M = 'modified'; D = 'deleted'; T = 'type changed' }
    return @($NameStatus | Where-Object { $_ } | ForEach-Object {
        $letter, $path = $_ -split "`t", 2
        $word = if ($status.ContainsKey($letter)) { $status[$letter] } else { $letter }
        "- ``$path`` — $word"
    })
}

function Format-ContextLeftovers {
    param([string[]]$ProjectKeys = @(), [string[]]$TemplateKeys = @())
    return @($ProjectKeys | Where-Object { $TemplateKeys -contains $_ } | Select-Object -Unique | ForEach-Object {
        $heading, $key = $_ -split "`t", 2
        "- $heading — $key"
    })
}

# In the file's own line ending, and never glued to a last line that has none.
function Get-AppendText {
    param([string]$Text = '', [Parameter(Mandatory)][string[]]$Lines)
    $eol  = if ($Text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $lead = if ($Text -and -not $Text.EndsWith("`n")) { $eol } else { '' }
    return $lead + (@($Lines | ForEach-Object { "$_$eol" }) -join '')
}

# Owners stand in backticks, so the pull request mentions nobody.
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

function Get-UnchangedNote {
    param([int]$PrNumber, [string]$TemplateName, [string]$Version, [string]$ShortSha)
    if ($PrNumber) {
        return [pscustomobject]@{ Text = "ℹ️  The template-owned paths match $TemplateName $Version at $ShortSha; pull request #$PrNumber is left as it is."; Color = 'DarkGray' }
    }
    return [pscustomobject]@{ Text = "✅ Up to date with $TemplateName $Version at $ShortSha — nothing to take."; Color = 'Green' }
}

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

function Get-NoticedBody {
    param([AllowEmptyString()][string]$Body = '', [string]$Lead, [string]$Notice)
    $kept = @($Body -split "`r?`n" | Where-Object { -not $_.StartsWith($Lead) }) -join "`n"
    return $kept.TrimEnd() + "`n`n$Notice"
}

# The taken version's own module answers, in a process of its own because this one has the
# project's path list loaded, and in its tree because a version before #736 finds its repository
# from the current folder.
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
# --no-tags: under refs/tags the template's v-tags would pass for the project's own.
$null = Invoke-TemplateGit $_Root @('fetch', '--quiet', '--no-tags', "$($Template.clone_url)", "+refs/heads/${TemplateBranch}:$TemplateRef")

# ── -RecordOnly: the record of the commit the checked-out branch took ─────────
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

$BranchSha = @(Invoke-Git $_Root @('ls-remote', '--heads', 'origin', "refs/heads/$UpdateBranch") |
    Where-Object { $_ -match '^[0-9a-f]{40}\s' } | ForEach-Object { ($_ -split '\s+')[0] }) | Select-Object -First 1
if ($BranchSha) { $null = Invoke-Git $_Root @('fetch', '--quiet', 'origin', "+refs/heads/${UpdateBranch}:$BranchRef") }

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

# A record counts only when the fetched template holds its commit.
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

# The template's own copy of this Command lists the paths, so a path it newly owns arrives with
# the checks that need it.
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

    # Checking out a path the template lacks would fail.
    $Present = @($TakenPaths | Where-Object { @(Invoke-Git $Work @('ls-tree', '--name-only', $TemplateSha, '--', $_)).Count -gt 0 })
    if ($Present.Count -gt 0) { $null = Invoke-Git $Work (@('checkout', $TemplateSha, '--') + $Present) }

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
    # Written only when template-owned files change: a record alone never opens a pull request.
    Write-TemplateRecord -Dir $Work -Template "$($Template.full_name)" -Sha $TemplateSha -Paths $TakenPaths
    $null = Invoke-Git $Work @('add', '--', $TemplateRecordPath)
    # CODEOWNERS is the project's own: only appended to.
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

    # CONTEXT.md is the project's own: its template rows are listed for a person, never removed here.
    $TemplateText = (Invoke-Git $_Root @('show', "${TemplateSha}:TEMPLATE.md") -AllowFail) -join "`n"
    $TemplateKeys = if ($LASTEXITCODE -eq 0) { @(Get-ContextKeys $TemplateText) } else { @() }
    $ProjectText  = (Invoke-Git $_Root @('show', "${OriginRef}:CONTEXT.md") -AllowFail) -join "`n"
    $ProjectKeys  = if ($LASTEXITCODE -eq 0) { @(Get-ContextKeys $ProjectText) } else { @() }
    $global:LASTEXITCODE = 0
    $Leftover = @(Format-ContextLeftovers -ProjectKeys $ProjectKeys -TemplateKeys $TemplateKeys)
    # The budgets are declared in the branch's own check, once.
    $BudgetCheck = Join-Path $Work '.github/checks/check-context-budget.ps1'
    $OverBudget  = $false
    if (Test-Path -LiteralPath $BudgetCheck -PathType Leaf) {
        $verdict = @(& pwsh -NoProfile -File $BudgetCheck 2>&1 | ForEach-Object { "$_" })
        $OverBudget = $LASTEXITCODE -ne 0 -and [bool]($verdict | Where-Object { $_ -match 'CONTEXT\.md: \d+ words' })
        $global:LASTEXITCODE = 0
    }
    $Retired = @(Get-RetiredLeftovers -Retired $RetiredPaths -ProjectFiles $ProjectFiles)
    $Body = Format-UpdateBody -TemplateName $TemplateName -Version $Version -TemplateSha $TemplateSha -Branch $UpdateBranch `
        -ChangedLines $ChangedLines -Leftover $Leftover -OverBudget $OverBudget -Retired $Retired -MoveBackFrom $MoveBackFrom -AddedOwners $AddedOwners `
        -ReleaseUrl $Chosen.Url -ReleasesUrl "$($Template.html_url)/releases"
    $BodyFile = [IO.Path]::GetTempFileName()

    # ── Open or update the one pull request ───────────────────────────────────

    if (-not $OpenPr) {
        # The lease lets a push made in between fail this one instead of being lost.
        $null = Invoke-Git $Work @('push', '--quiet', "--force-with-lease=refs/heads/${UpdateBranch}:$BranchSha", 'origin', "HEAD:refs/heads/$UpdateBranch")
        Set-Content -LiteralPath $BodyFile -Value $Body -Encoding utf8NoBOM -NoNewline
        $null = Invoke-Gh @('pr', 'create', '--repo', $Repo, '--head', $UpdateBranch, '--base', $DefaultBranch, '--title', $Title, '--body-file', $BodyFile)
        Write-Host "✅ Opened a pull request from ${UpdateBranch}: $Title" -ForegroundColor Green
        exit 0
    }

    $Subjects   = @(Invoke-Git $_Root @('log', '--format=%s', "$OriginRef..$BranchRef") | Where-Object { $_ })
    $BranchTree = @(Invoke-Git $_Root @('rev-parse', "$BranchRef^{tree}"))[0].Trim()
    $Notice     = "$NewerNotice **$TemplateName** $Version at ``$ShortSha``. This branch carries hand edits, so it was not rebuilt; merge or close this pull request and a later run takes the newer template."
    $OldBody    = "$($OpenPr.body)"
    $Action     = Get-OpenPrAction -Subjects $Subjects -Prefix $CommitPrefix -BranchTree $BranchTree -NewTree $NewTree -Body $OldBody -Notice $Notice
    # No notice here: a newer-template line would be wrong for an older version.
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
