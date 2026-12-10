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
         description), and planning, enhancement and bug.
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

function Set-EnvVar([string]$Path, [string]$Key, [string]$Value) {
    $lines  = if (Test-Path $Path) { @(Get-Content $Path) } else { @() }
    $found  = $false
    $result = @(foreach ($line in $lines) {
        if ($line -match "^\s*$([regex]::Escape($Key))\s*=") {
            "$Key=$Value"
            $found = $true
        } else {
            $line
        }
    })
    if (-not $found) { $result += "$Key=$Value" }
    $result | Out-File $Path -Encoding utf8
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

# ── The board ─────────────────────────────────────────────────────────────────

$ProjectNumber = if ($env:KANBAN_PROJECT_NUMBER) { [int]$env:KANBAN_PROJECT_NUMBER } else { 0 }
$ProjectOwner  = if ($env:KANBAN_PROJECT_OWNER)  { $env:KANBAN_PROJECT_OWNER }       else { '' }
$ProjectNodeId = $null

if ($ProjectNumber -eq 0 -and $ProjectOwner) {
    Write-Error "KANBAN_PROJECT_OWNER is set in .env but KANBAN_PROJECT_NUMBER is not. Set both to use that board, or remove both and setup creates one."
    exit 1
}
if ($ProjectNumber -ne 0 -and -not $ProjectOwner) {
    Write-Error "KANBAN_PROJECT_NUMBER is set in .env but KANBAN_PROJECT_OWNER is not. Set both to use that board, or remove both and setup creates one."
    exit 1
}

if ($ProjectNumber -eq 0) {
    # No board named: create one titled with the repository's name under its owner, both
    # from the run context, and record it in .env before anything else can fail, so a
    # second run uses it instead of creating another.
    $_slug = "$((Get-OrchestratorContext).Repo)"
    if ($_slug -notmatch '^([^/]+)/([^/]+)$') {
        Write-Error "No board is named in .env and the repository could not be resolved from the run context to create one."
        exit 1
    }
    $ProjectOwner = $Matches[1]
    $_title       = $Matches[2]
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

$fields      = ($fieldsJson | ConvertFrom-Json).fields
$statusField = $fields | Where-Object { $_.type -eq 'ProjectV2SingleSelectField' -and $_.name -eq 'Status' } | Select-Object -First 1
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
            $ProjectNodeId = ($_projectListJson | ConvertFrom-Json).projects |
                Where-Object { $_.number -eq $ProjectNumber } |
                Select-Object -ExpandProperty id -First 1
        } catch {}
    }
}
if ($ProjectNodeId) {
    Write-Host "  KANBAN_PROJECT_ID: $ProjectNodeId" -ForegroundColor Green
} else {
    Write-Host "  ⚠️  Could not resolve project node ID for #$ProjectNumber — KANBAN_PROJECT_ID will not be set." -ForegroundColor Yellow
}

$estimateField = $fields | Where-Object { $_.name -match '^estimate$' } | Select-Object -First 1
$priorityField = $fields | Where-Object { $_.type -eq 'ProjectV2SingleSelectField' -and $_.name -match '^priority$' } | Select-Object -First 1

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
        $fields        = ($fieldsJson | ConvertFrom-Json).fields
        $estimateField = $fields | Where-Object { $_.name -match '^estimate$' } | Select-Object -First 1
        $priorityField = $fields | Where-Object { $_.type -eq 'ProjectV2SingleSelectField' -and $_.name -match '^priority$' } | Select-Object -First 1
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
$missing = @($Lanes.Keys | Where-Object { $_ -notin @($options.name) })

if ($missing) {
    Write-Host ""
    Write-Host "  Adding the lanes the board lacks to Status: $($missing -join ', ')..." -ForegroundColor Yellow
    $current = Invoke-BoardGraphQL -Variables @{ field = $statusField.id } -Query @'
query($field: ID!) {
  node(id: $field) { ... on ProjectV2SingleSelectField { options { id name color description } } }
}
'@
    $sent = @(@($current.node.options) | ForEach-Object {
            @{ id = $_.id; name = $_.name; color = $_.color; description = "$($_.description)" }
        }) + @($missing | ForEach-Object { @{ name = $_; color = 'GRAY'; description = '' } })
    $updated = Invoke-BoardGraphQL -Variables @{ field = $statusField.id; options = $sent } -Query @'
mutation($field: ID!, $options: [ProjectV2SingleSelectFieldOptionInput!]!) {
  updateProjectV2Field(input: { fieldId: $field, singleSelectOptions: $options }) {
    projectV2Field { ... on ProjectV2SingleSelectField { options { id name } } }
  }
}
'@
    $options = @($updated.updateProjectV2Field.projectV2Field.options)
}

$laneIds = [ordered]@{}
foreach ($lane in $Lanes.Keys) {
    $option = $options | Where-Object { $_.name -eq $lane } | Select-Object -First 1
    if (-not $option) {
        Write-Error "The Status field of project #$ProjectNumber has no '$lane' option after setup added it."
        exit 1
    }
    $laneIds[$Lanes[$lane]] = $option.id
}

Write-Host ""
Write-Host "  Lanes:" -ForegroundColor Cyan
foreach ($lane in $Lanes.Keys) { Write-Host ("    {0} [{1}]" -f $lane, $laneIds[$Lanes[$lane]]) -ForegroundColor White }

# ── Write .env ────────────────────────────────────────────────────────────────

Write-Host ""
Write-Host "  Writing IDs to .env..." -ForegroundColor Cyan

Set-EnvVar $_EnvPath 'KANBAN_STATUS_FIELD_ID'  $statusField.id
foreach ($kv in $laneIds.GetEnumerator()) { Set-EnvVar $_EnvPath $kv.Key $kv.Value }
if ($ProjectNodeId) { Set-EnvVar $_EnvPath 'KANBAN_PROJECT_ID' $ProjectNodeId }

# Only the board's options on the priority scale get a variable; any other (an old
# P0) stays on the board and is never offered, set or read.
$_scaleOptions = @(if ($priorityField) { $priorityField.options | Where-Object { $_.name -cin $_priorityScale } })

if ($estimateField) { Set-EnvVar $_EnvPath 'KANBAN_ESTIMATE_FIELD_ID' $estimateField.id }
if ($priorityField) {
    Set-EnvVar $_EnvPath 'KANBAN_PRIORITY_FIELD_ID' $priorityField.id
    foreach ($opt in $_scaleOptions) {
        Set-EnvVar $_EnvPath "KANBAN_PRIORITY_OPT_$($opt.name)" $opt.id
    }
}

# ── Set GitHub Actions repository variables ───────────────────────────────────

Write-Host "  Setting GitHub Actions repository variables..." -ForegroundColor Cyan

$ghVars = @{
    KANBAN_PROJECT_NUMBER   = "$ProjectNumber"
    KANBAN_PROJECT_OWNER    = $ProjectOwner
    KANBAN_STATUS_FIELD_ID  = $statusField.id
    KANBAN_RUNNER_PROFILE   = 'hosted'
}
foreach ($kv in $laneIds.GetEnumerator()) { $ghVars[$kv.Key] = $kv.Value }
if ($ProjectNodeId)  { $ghVars['KANBAN_PROJECT_ID']      = $ProjectNodeId }
if ($estimateField) { $ghVars['KANBAN_ESTIMATE_FIELD_ID'] = $estimateField.id }
if ($priorityField) {
    $ghVars['KANBAN_PRIORITY_FIELD_ID'] = $priorityField.id
    foreach ($opt in $_scaleOptions) { $ghVars["KANBAN_PRIORITY_OPT_$($opt.name)"] = $opt.id }
}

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
    # The state labels come from $StateLabels (lib/Config.ps1), with their colour and
    # description; only the three labels that are no state are listed here.
    $BaseLabels = @(
        @{ Name = 'planning';    Color = 'c5def5'; Description = 'Planning artifact — PRD or Agent Brief' }
        @{ Name = 'enhancement'; Color = 'a2eeef'; Description = 'New feature or request' }
        @{ Name = 'bug';         Color = 'd73a4a'; Description = 'Something is not working' }
    ) + @(Get-StateLabelTable | ForEach-Object { @{ Name = $_.Name; Color = $_.Color; Description = $_.Description } })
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
