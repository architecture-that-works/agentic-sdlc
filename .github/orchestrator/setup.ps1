#Requires -Version 7.0
<#
.SYNOPSIS
    Bootstrap — make or read the GitHub Project board, map its lanes, and write the ids
    to .env + GitHub Actions variables.

.DESCRIPTION
    Uses the board KANBAN_PROJECT_NUMBER and KANBAN_PROJECT_OWNER in .env name, as it is.
    When .env names no board, it creates one titled with the repository's name under the
    repository's owner (both from the run context) and writes its number and owner to
    .env first, so a second run uses it. Then:
      1. Finds the board's Status field and maps each lane (the LaneName values of
         $StateLabels, Get-LaneVariables) to the option with exactly that name. A lane
         the board lacks is added to Status; every other option keeps its id, colour
         and description. It asks nothing.
      2. Creates a missing Estimate or Priority field — Priority with the options of
         Get-PriorityScale. An existing field keeps its options; only those on the
         scale are mapped.
      3. Writes the discovered IDs back to .env for local use, and sets the matching
         GitHub Actions repository variables for orchestrator.yml (the Orchestrator
         library's Move-ToLane reads them via env to move board lanes).
      4. Provisions the labels: the state labels from $StateLabels (their colour and
         description), and nothing else.
      5. Makes a repository created from the template the project's own, once: reads
         its name and description from GitHub (REST) and writes them into
         pyproject.toml, the lock file's root package, the licence line and the
         project's README, and replaces the template's .github/CODEOWNERS. In the
         template repository itself, and once the project is its own, it writes none
         of these.
      6. Writes .github/CODEOWNERS from GovernancePaths when the project has none.

    Run once after creating the repository from the template on GitHub; it needs a .env
    (copy .env.example) and nothing typed into it. Running it again is safe.
    It runs on your own `gh` login (it writes repository variables and may create a
    board, so the login needs the project scope); the App's private key is an Actions
    secret only and never belongs in .env (SECURITY.md § Secrets).

.PARAMETER Root
    The repository root whose .env is read and written, and whose project files and
    .github/CODEOWNERS are written. Default: the repository this script is in.

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/setup.ps1
#>
param([string]$Root = '')

$ErrorActionPreference = 'Stop'

# This script is two levels below the repo root (.github/orchestrator/).
$_Root    = if ($Root) { $Root } else { (Resolve-Path "$PSScriptRoot\..\..").ProviderPath }
$_EnvPath = Join-Path $_Root '.env'

# ── Load .env ─────────────────────────────────────────────────────────────────
# Setup writes the board's ids back into .env, so the file must exist.

. "$PSScriptRoot\Settings.ps1"
Import-Settings -Root $_Root -Required

# The run context gives the repository slug without GraphQL; GovernancePaths
# give the code owners.
if (-not (Get-Module Orchestrator)) { Import-Module "$PSScriptRoot\Orchestrator.psd1" }

# ── .env ──────────────────────────────────────────────────────────────────────

# Pure: a .env file's lines with KEY set to VALUE — the line that sets KEY replaced, or one
# appended when no line sets it.
function Update-EnvLines {
    param([string[]]$Lines = @(), [string]$Key, [string]$Value)
    $found  = $false
    $result = @(foreach ($line in $Lines) {
        if ($line -match "^\s*$([regex]::Escape($Key))\s*=") {
            "$Key=$Value"
            $found = $true
        } else {
            $line
        }
    })
    if (-not $found) { $result += "$Key=$Value" }
    return $result
}

function Set-EnvVar([string]$Path, [string]$Key, [string]$Value) {
    $lines = if (Test-Path $Path) { @(Get-Content $Path) } else { @() }
    Update-EnvLines -Lines $lines -Key $Key -Value $Value | Out-File $Path -Encoding utf8
}

# One Projects v2 GraphQL call (no REST equivalent): the request body goes through a
# file, so the options travel as JSON. Stops with gh's own message when it fails.
function Invoke-BoardGraphQL([string]$Query, [hashtable]$Variables) {
    $file = [IO.Path]::GetTempFileName()
    try {
        @{ query = $Query; variables = $Variables } | ConvertTo-Json -Depth 8 -Compress |
            Set-Content -LiteralPath $file -Encoding utf8NoBOM -NoNewline
        $out = gh api graphql --input $file 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { Write-Error "Failed to add the missing lanes to the board's Status field: $($out.Trim())" }
        return ($out | ConvertFrom-Json).data
    } finally {
        Remove-Item -LiteralPath $file -ErrorAction SilentlyContinue
    }
}

# ── Decisions ─────────────────────────────────────────────────────────────────

# Pure: which board .env names, from its KANBAN_PROJECT_NUMBER and KANBAN_PROJECT_OWNER
# values. Verdict: 'owner-only' or 'number-only' (one without the other: stop), 'create'
# (neither: setup creates one), 'use' (both).
function Resolve-BoardChoice {
    param([string]$NumberSetting = '', [string]$OwnerSetting = '')
    $number = if ($NumberSetting) { [int]$NumberSetting } else { 0 }
    $owner  = if ($OwnerSetting)  { $OwnerSetting }       else { '' }
    $verdict = if ($number -eq 0 -and $owner) { 'owner-only' }
        elseif ($number -ne 0 -and -not $owner) { 'number-only' }
        elseif ($number -eq 0) { 'create' }
        else { 'use' }
    return [pscustomobject]@{ Verdict = $verdict; Number = $number; Owner = $owner }
}

# Pure: the owner and the name of an owner/name repository slug, or $null when it is not one.
function Split-RepoSlug {
    param([string]$Slug = '')
    if ($Slug -notmatch '^([^/]+)/([^/]+)$') { return $null }
    return [pscustomobject]@{ Owner = $Matches[1]; Title = $Matches[2] }
}

# Pure: the board's Status, Estimate and Priority fields from its field list — Status and
# Priority single-select, Estimate of any type; $null for a field the board lacks.
function Get-BoardFieldPicks {
    param([object[]]$Fields = @())
    return [pscustomobject]@{
        Status   = $Fields | Where-Object { $_.type -eq 'ProjectV2SingleSelectField' -and $_.name -eq 'Status' } | Select-Object -First 1
        Estimate = $Fields | Where-Object { $_.name -match '^estimate$' } | Select-Object -First 1
        Priority = $Fields | Where-Object { $_.type -eq 'ProjectV2SingleSelectField' -and $_.name -match '^priority$' } | Select-Object -First 1
    }
}

# Pure: the node id of board -Number among the owner's -Projects, or $null.
function Find-ProjectNodeId {
    param([object[]]$Projects = @(), [int]$Number)
    return $Projects | Where-Object { $_.number -eq $Number } | Select-Object -ExpandProperty id -First 1
}

# Pure: the lanes (the keys of -Lanes) no Status option is named for.
function Get-MissingLanes {
    param([System.Collections.IDictionary]$Lanes, [object[]]$Options = @())
    return @($Lanes.Keys | Where-Object { $_ -notin @($Options.name) })
}

# Pure: the Status options to send back — every current one as it is, with its id, colour
# and description, then each missing lane as a new grey option.
function Get-StatusOptionsToSend {
    param([object[]]$Current = @(), [string[]]$Missing = @())
    return @(@($Current) | ForEach-Object {
            @{ id = $_.id; name = $_.name; color = $_.color; description = "$($_.description)" }
        }) + @($Missing | ForEach-Object { @{ name = $_; color = 'GRAY'; description = '' } })
}

# Pure: each lane's variable (the values of -Lanes) mapped to the id of the Status option
# with exactly the lane's name, in lane order. Missing names the first lane with no
# option ('' when every lane has one); Ids then holds only the lanes before it.
function Get-LaneIdMap {
    param([System.Collections.IDictionary]$Lanes, [object[]]$Options = @())
    $ids = [ordered]@{}
    foreach ($lane in $Lanes.Keys) {
        $option = $Options | Where-Object { $_.name -eq $lane } | Select-Object -First 1
        if (-not $option) { return [pscustomobject]@{ Ids = $ids; Missing = $lane } }
        $ids[$Lanes[$lane]] = $option.id
    }
    return [pscustomobject]@{ Ids = $ids; Missing = '' }
}

# Pure: the options of the Priority field that are on the priority scale (case-sensitive);
# none when the board has no Priority field. Any other (an old P0) is never offered, set
# or read.
function Select-ScaleOptions {
    param([object]$Field, [string[]]$Scale = @())
    return @(if ($Field) { $Field.options | Where-Object { $_.name -cin $Scale } })
}

# Pure: the .env settings setup writes, as Key/Value records in write order — the Status
# field, each lane, then the project node id, the Estimate field, the Priority field and
# its scale options, each only when there is one.
function Get-BoardEnvPairs {
    param([string]$StatusFieldId, [System.Collections.IDictionary]$LaneIds, [object]$ProjectNodeId,
        [object]$EstimateField, [object]$PriorityField, [object[]]$ScaleOptions = @())
    $pair = { param($Key, $Value) [pscustomobject]@{ Key = $Key; Value = $Value } }
    & $pair 'KANBAN_STATUS_FIELD_ID' $StatusFieldId
    foreach ($kv in $LaneIds.GetEnumerator()) { & $pair $kv.Key $kv.Value }
    if ($ProjectNodeId) { & $pair 'KANBAN_PROJECT_ID' $ProjectNodeId }
    if ($EstimateField) { & $pair 'KANBAN_ESTIMATE_FIELD_ID' $EstimateField.id }
    if ($PriorityField) {
        & $pair 'KANBAN_PRIORITY_FIELD_ID' $PriorityField.id
        foreach ($opt in $ScaleOptions) { & $pair "KANBAN_PRIORITY_OPT_$($opt.name)" $opt.id }
    }
}

# Pure: the GitHub Actions repository variables setup sets — the board's number and owner,
# the Status field, the hosted runner profile, then every .env setting (-EnvPairs) in order.
function Get-RepositoryVariableMap {
    param([int]$Number, [string]$Owner, [string]$StatusFieldId, [object[]]$EnvPairs = @())
    $vars = @{
        KANBAN_PROJECT_NUMBER   = "$Number"
        KANBAN_PROJECT_OWNER    = $Owner
        KANBAN_STATUS_FIELD_ID  = $StatusFieldId
        KANBAN_RUNNER_PROFILE   = 'hosted'
    }
    foreach ($pair in $EnvPairs) { $vars[$pair.Key] = $pair.Value }
    return $vars
}

# ── The board ─────────────────────────────────────────────────────────────────

$board         = Resolve-BoardChoice -NumberSetting $env:KANBAN_PROJECT_NUMBER -OwnerSetting $env:KANBAN_PROJECT_OWNER
$ProjectNumber = $board.Number
$ProjectOwner  = $board.Owner
$ProjectNodeId = $null

if ($board.Verdict -eq 'owner-only') {
    Write-Error "KANBAN_PROJECT_OWNER is set in .env but KANBAN_PROJECT_NUMBER is not. Set both to use that board, or remove both and setup creates one."
    exit 1
}
if ($board.Verdict -eq 'number-only') {
    Write-Error "KANBAN_PROJECT_NUMBER is set in .env but KANBAN_PROJECT_OWNER is not. Set both to use that board, or remove both and setup creates one."
    exit 1
}

if ($board.Verdict -eq 'create') {
    # No board named: create one titled with the repository's name under its owner, both
    # from the run context, and record it in .env before anything else can fail, so a
    # second run uses it instead of creating another.
    $_slug = Split-RepoSlug -Slug "$((Get-OrchestratorContext).Repo)"
    if (-not $_slug) {
        Write-Error "No board is named in .env and the repository could not be resolved from the run context to create one."
        exit 1
    }
    $ProjectOwner = $_slug.Owner
    $_title       = $_slug.Title
    Write-Host ""
    Write-Host "🗂️  No board named in .env — creating '$_title' under $ProjectOwner..." -ForegroundColor Cyan
    $createdJson = gh project create --owner $ProjectOwner --title $_title --format json 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Error "Failed to create the board: $createdJson"
        exit 1
    }
    $created       = $createdJson | ConvertFrom-Json
    $ProjectNumber = [int]$created.number
    $ProjectNodeId = $created.id
    Set-EnvVar $_EnvPath 'KANBAN_PROJECT_NUMBER' "$ProjectNumber"
    Set-EnvVar $_EnvPath 'KANBAN_PROJECT_OWNER'  $ProjectOwner
    Write-Host "  ✅ Created board #$ProjectNumber" -ForegroundColor Green
}

Write-Host ""
Write-Host "🔍 Querying project #$ProjectNumber (owner: $ProjectOwner)..." -ForegroundColor Cyan

# ── Fetch field list ──────────────────────────────────────────────────────────
# The first call on a board named in .env: a login without access to the board stops
# here, and gh's own message, passed through unchanged, names the missing scope and its fix.

$fieldsJson = gh project field-list $ProjectNumber --owner $ProjectOwner --format json 2>&1 | Out-String
if ($LASTEXITCODE -ne 0) {
    Write-Error "Failed to list project fields: $fieldsJson"
    exit 1
}

$picks       = Get-BoardFieldPicks -Fields @(($fieldsJson | ConvertFrom-Json).fields)
$statusField = $picks.Status
if (-not $statusField) {
    Write-Error "Project #$ProjectNumber has no single-select field named Status. Every GitHub Project has one; restore it and re-run."
    exit 1
}
Write-Host "  Found field: '$($statusField.name)' (ID: $($statusField.id))" -ForegroundColor Green

# ── Resolve project node ID ───────────────────────────────────────────────────
if (-not $ProjectNodeId) {
    Write-Host ""
    Write-Host "  Resolving project node ID (KANBAN_PROJECT_ID)..." -ForegroundColor Cyan
    $_projectListJson = gh project list --owner $ProjectOwner --format json 2>&1 | Out-String
    if ($LASTEXITCODE -eq 0) {
        try {
            $ProjectNodeId = Find-ProjectNodeId -Projects @(($_projectListJson | ConvertFrom-Json).projects) -Number $ProjectNumber
        } catch {}
    }
}
if ($ProjectNodeId) {
    Write-Host "  KANBAN_PROJECT_ID: $ProjectNodeId" -ForegroundColor Green
} else {
    Write-Host "  ⚠️  Could not resolve project node ID for #$ProjectNumber — KANBAN_PROJECT_ID will not be set." -ForegroundColor Yellow
}

$estimateField = $picks.Estimate
$priorityField = $picks.Priority

# ── Auto-provision missing custom fields ──────────────────────────────────────

# The one definition of each scale (lib/Config.ps1).
$_priorityScale = @(Get-PriorityScale)
$_estimateScale = @(Get-EstimateScale)

$_needsRefetch = $false

if (-not $estimateField) {
    Write-Host "  'Estimate' field not found — creating Number field (values $($_estimateScale -join ','))..." -ForegroundColor Yellow
    $createOut = gh project field-create $ProjectNumber --owner $ProjectOwner --name "Estimate" --data-type NUMBER 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Host "  ⚠️  Could not create 'Estimate' field: $($createOut.Trim())" -ForegroundColor Yellow
    } else {
        Write-Host "  ✅ Created 'Estimate' Number field." -ForegroundColor Green
        $_needsRefetch = $true
    }
}

if (-not $priorityField) {
    Write-Host "  'Priority' field not found — creating Single Select field with $($_priorityScale -join ',')..." -ForegroundColor Yellow
    $createOut = gh project field-create $ProjectNumber --owner $ProjectOwner --name "Priority" --data-type SINGLE_SELECT --single-select-options ($_priorityScale -join ',') 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Host "  ⚠️  Could not create 'Priority' field: $($createOut.Trim())" -ForegroundColor Yellow
    } else {
        Write-Host "  ✅ Created 'Priority' Single Select field with options $($_priorityScale -join ',')." -ForegroundColor Green
        $_needsRefetch = $true
    }
}

if ($_needsRefetch) {
    Write-Host "  Re-fetching field list after provisioning..." -ForegroundColor Cyan
    $fieldsJson = gh project field-list $ProjectNumber --owner $ProjectOwner --format json 2>&1 | Out-String
    if ($LASTEXITCODE -eq 0) {
        $picks         = Get-BoardFieldPicks -Fields @(($fieldsJson | ConvertFrom-Json).fields)
        $estimateField = $picks.Estimate
        $priorityField = $picks.Priority
    }
}

if ($estimateField) {
    Write-Host "  Found field: '$($estimateField.name)' (ID: $($estimateField.id)) — values $($_estimateScale -join ',')" -ForegroundColor Green
} else {
    Write-Host "  ⚠️  No 'Estimate' field found — Estimate sync will be skipped." -ForegroundColor Yellow
}
if ($priorityField) {
    Write-Host "  Found field: '$($priorityField.name)' (ID: $($priorityField.id))" -ForegroundColor Green
    Write-Host "  Priority options:" -ForegroundColor Cyan
    $priorityField.options | ForEach-Object { Write-Host ("    [{0}] {1}" -f $_.id, $_.name) -ForegroundColor White }
    Write-Host "  Mapped: only the options on the scale, $($_priorityScale -join ',')." -ForegroundColor DarkGray
} else {
    Write-Host "  ⚠️  No 'Priority' field found — Priority sync will be skipped." -ForegroundColor Yellow
}

# ── Lanes ─────────────────────────────────────────────────────────────────────
# Each lane is the Status option with exactly its name. A lane the board lacks is added;
# the board's other options are sent back as they are, with their ids, so issues on the
# board keep their status.

$Lanes   = Get-LaneVariables
$options = @($statusField.options)
$missing = @(Get-MissingLanes -Lanes $Lanes -Options $options)

if ($missing) {
    Write-Host ""
    Write-Host "  Adding the lanes the board lacks to Status: $($missing -join ', ')..." -ForegroundColor Yellow
    $current = Invoke-BoardGraphQL -Variables @{ field = $statusField.id } -Query @'
query($field: ID!) {
  node(id: $field) { ... on ProjectV2SingleSelectField { options { id name color description } } }
}
'@
    $sent = @(Get-StatusOptionsToSend -Current @($current.node.options) -Missing $missing)
    $updated = Invoke-BoardGraphQL -Variables @{ field = $statusField.id; options = $sent } -Query @'
mutation($field: ID!, $options: [ProjectV2SingleSelectFieldOptionInput!]!) {
  updateProjectV2Field(input: { fieldId: $field, singleSelectOptions: $options }) {
    projectV2Field { ... on ProjectV2SingleSelectField { options { id name } } }
  }
}
'@
    $options = @($updated.updateProjectV2Field.projectV2Field.options)
}

$laneMap = Get-LaneIdMap -Lanes $Lanes -Options $options
if ($laneMap.Missing) {
    Write-Error "The Status field of project #$ProjectNumber has no '$($laneMap.Missing)' option after setup added it."
    exit 1
}
$laneIds = $laneMap.Ids

Write-Host ""
Write-Host "  Lanes:" -ForegroundColor Cyan
foreach ($lane in $Lanes.Keys) { Write-Host ("    {0} [{1}]" -f $lane, $laneIds[$Lanes[$lane]]) -ForegroundColor White }

# ── Write .env ────────────────────────────────────────────────────────────────

Write-Host ""
Write-Host "  Writing IDs to .env..." -ForegroundColor Cyan

$_scaleOptions = @(Select-ScaleOptions -Field $priorityField -Scale $_priorityScale)
$_envPairs     = @(Get-BoardEnvPairs -StatusFieldId $statusField.id -LaneIds $laneIds -ProjectNodeId $ProjectNodeId `
        -EstimateField $estimateField -PriorityField $priorityField -ScaleOptions $_scaleOptions)
foreach ($pair in $_envPairs) { Set-EnvVar $_EnvPath $pair.Key $pair.Value }

# ── Set GitHub Actions repository variables ───────────────────────────────────

Write-Host "  Setting GitHub Actions repository variables..." -ForegroundColor Cyan

$ghVars = Get-RepositoryVariableMap -Number $ProjectNumber -Owner $ProjectOwner -StatusFieldId $statusField.id -EnvPairs $_envPairs

foreach ($kv in $ghVars.GetEnumerator()) {
    $out = gh variable set $kv.Key --body $kv.Value 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Host "  ⚠️ Could not set GH variable '$($kv.Key)': $($out.Trim())" -ForegroundColor Yellow
    } else {
        Write-Host "  ✅ $($kv.Key) = $($kv.Value)" -ForegroundColor DarkGray
    }
}

# ── Provision labels ──────────────────────────────────────────────────────────

Write-Host ""
Write-Host "🏷️  Provisioning labels..." -ForegroundColor Cyan

$_LabelRepo = (Get-OrchestratorContext).Repo

if (-not $_LabelRepo) {
    Write-Host "  ⚠️  Could not resolve repo — skipping label provisioning." -ForegroundColor Yellow
} else {
    # The only labels the orchestrator uses are the state labels, from $StateLabels
    # (lib/Config.ps1) with their colour and description. Issues are written without
    # labels (#536), so setup creates no other.
    $BaseLabels = @(Get-StateLabelTable | ForEach-Object { @{ Name = $_.Name; Color = $_.Color; Description = $_.Description } })
    foreach ($lbl in $BaseLabels) {
        $out = gh label create $lbl.Name `
            --color $lbl.Color `
            --description $lbl.Description `
            --repo $_LabelRepo `
            --force 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            Write-Host "  ⚠️  Failed to create label '$($lbl.Name)': $($out.Trim())" -ForegroundColor Yellow
        } else {
            Write-Host "  ✅ Label '$($lbl.Name)'" -ForegroundColor DarkGray
        }
    }
}

# ── The project's own files ───────────────────────────────────────────────────
# Only in a repository created from the template and not yet claimed (Initialize-Project).

Write-Host ""
Write-Host "📦 Making the repository the project's own..." -ForegroundColor Cyan
$null = Initialize-Project -Root $_Root

# ── Code owners ───────────────────────────────────────────────────────────────
# One line per GovernancePaths entry (lib/Config.ps1), owned by whoever runs setup.
# Written only when the project has no .github/CODEOWNERS; an existing one is kept.

Write-Host ""
Write-Host "👤 Writing .github/CODEOWNERS from GovernancePaths..." -ForegroundColor Cyan
$null = Write-CodeOwners -Root $_Root

Write-Host ""
Write-Host "✅ Setup complete. Run 'pwsh -NoProfile -File .github/orchestrator/orchestrator.ps1 refine' to refine the open issues." -ForegroundColor Green
Write-Host ""
Write-Host "ℹ️  Runner profile: KANBAN_RUNNER_PROFILE set to 'hosted' (GHA ubuntu-latest)." -ForegroundColor Cyan
Write-Host "   To switch to a self-hosted runner: gh variable set KANBAN_RUNNER_PROFILE --body 'self-hosted'" -ForegroundColor DarkGray
Write-Host "   Note: self-hosted is excluded while the repository is public — a self-hosted runner on a public repo lets fork PRs run code on your machine." -ForegroundColor DarkGray
exit 0
