#Requires -Version 7.0
<#
.SYNOPSIS
    Bootstrap — make or read the project's board, map its lanes, write the ids
    to .env + GitHub Actions variables, and provision the labels.

.DESCRIPTION
    Uses the board KANBAN_PROJECT_NUMBER and KANBAN_PROJECT_OWNER in .env name, as it is.
    When .env names no board, it creates one titled with the repository's name under the
    organization that owns the repository (both from the run context) and writes its number
    and owner to .env first, so a second run uses it. It never creates one on a personal
    account. Then:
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
      4. Provisions the labels: creates the state labels from $StateLabels (their colour
         and description), then deletes every other label on the repository except
         Dependabot's own ('dependencies' and each label a Dependabot pull request
         carries), naming each one it deletes.
      5. Makes a repository created from the template the project's own, once. It gives
         every file the template provides the content of the template's newest release
         and removes a file that is only on the template's unreleased main; a file you
         added is kept. With no release to take it keeps the copy of main and says so.
         It reads the name and description from GitHub (REST) and writes them into
         pyproject.toml, the lock file's root package, the licence line and the
         project's README, sets the version to 0.1.0 (ProjectStartVersion in
         lib/Config.ps1), and replaces the template's .github/CODEOWNERS. It also
         writes the first template record, .github/template-record.json: the release's
         commit (or the head of the template's default branch) and the blob id of every
         template-owned file there, so the full test run skips the template's Pester
         tests on a change that touches no template file. When a read fails, or an
         uncommitted change would be lost, it names it and claims nothing; run it again.
         In the template repository itself, and once the project is its own, it writes
         none of these.
      6. Writes .github/CODEOWNERS from GovernancePaths when the project has none.

    On a personal account whose .env names no board there is none. Setup then skips steps 1
    and 2, writes nothing to .env, sets KANBAN_RUNNER_PROFILE as the only variable, says so
    in one line and does the rest. When .env names no board and setup cannot read the owner's
    account type, it stops before any change. The unattended runs reach a personal account's
    board with a token of its own (SECURITY.md § Board token).

    Run once after creating the repository from the template on GitHub; it needs a .env
    (copy .env.example) and nothing typed into it. Running it again is safe.
    It runs on your own `gh` login (it writes repository variables and reads, changes or, in
    an organization, creates a board, which needs the project scope); the App's private key is an Actions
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

# Pure: the repository's labels (-Names) to delete — every one that is not a state label,
# except Dependabot's own: 'dependencies' and each label a Dependabot pull request carries
# (-DependabotLabels). Names compare exactly, as GitHub keeps them.
function Get-StrayLabels {
    param([string[]]$Names = @(), [string[]]$DependabotLabels = @())
    $keep = @(Get-StateLabelTable | ForEach-Object { $_.Name }) + @('dependencies') + @($DependabotLabels)
    return @($Names | Where-Object { $_ -and $_ -cnotin $keep } | Select-Object -Unique)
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

# Pure: the GitHub Actions repository variables setup sets — the hosted runner profile and,
# with a board (-Number above 0), its number and owner, the Status field, then every .env
# setting (-EnvPairs) in order.
function Get-RepositoryVariableMap {
    param([int]$Number = 0, [string]$Owner = '', [string]$StatusFieldId = '', [object[]]$EnvPairs = @())
    $vars = @{ KANBAN_RUNNER_PROFILE = 'hosted' }
    if ($Number -le 0) { return $vars }
    $vars['KANBAN_PROJECT_NUMBER']  = "$Number"
    $vars['KANBAN_PROJECT_OWNER']   = $Owner
    $vars['KANBAN_STATUS_FIELD_ID'] = $StatusFieldId
    foreach ($pair in $EnvPairs) { $vars[$pair.Key] = $pair.Value }
    return $vars
}

# ── The board ─────────────────────────────────────────────────────────────────
# The board .env names, whatever the owner's account type. With none named the type decides,
# before any change, whether setup creates one (Resolve-BoardChoice).

$_slug = Split-RepoSlug -Slug "$((Get-OrchestratorContext).Repo)"
if (-not $_slug) {
    Write-Error "The repository could not be resolved from the run context, so its owner is unknown."
    exit 1
}
$board = Resolve-BoardChoice -NumberSetting $env:KANBAN_PROJECT_NUMBER -OwnerSetting $env:KANBAN_PROJECT_OWNER `
    -OwnerType (Get-OwnerType -Owner $_slug.Owner)
if ($board.Verdict -eq 'unknown') {
    Write-Error "Could not read what kind of account $($_slug.Owner) is (gh api users/$($_slug.Owner)), so setup cannot tell whether to create a board. Nothing was changed; run it again."
    exit 1
}

$_boardVars = @{}
if ($board.Verdict -eq 'none') {
    Write-Host ""
    Write-Host "ℹ️  $($_slug.Owner) is a personal account and .env names no board, so the project has none: the issue list with its labels shows the state." -ForegroundColor Cyan
} else {
    $ProjectNumber = $board.Number
    $ProjectOwner  = $board.Owner
    $ProjectNodeId = $null

    if ($board.Verdict -eq 'owner-only') {
        Write-Error "KANBAN_PROJECT_OWNER is set in .env but KANBAN_PROJECT_NUMBER is not. Set both to use that board, or remove both: setup then creates one in an organization, and uses none on a personal account."
        exit 1
    }
    if ($board.Verdict -eq 'number-only') {
        Write-Error "KANBAN_PROJECT_NUMBER is set in .env but KANBAN_PROJECT_OWNER is not. Set both to use that board, or remove both: setup then creates one in an organization, and uses none on a personal account."
        exit 1
    }

    if ($board.Verdict -eq 'create') {
        # No board named: create one titled with the repository's name under its owner, both
        # from the run context, and record it in .env before anything else can fail, so a
        # second run uses it instead of creating another.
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

    $_boardVars = @{ Number = $ProjectNumber; Owner = $ProjectOwner; StatusFieldId = $statusField.id; EnvPairs = $_envPairs }
}

# ── Set GitHub Actions repository variables ───────────────────────────────────

Write-Host "  Setting GitHub Actions repository variables..." -ForegroundColor Cyan

$ghVars = Get-RepositoryVariableMap @_boardVars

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
    # The label set is the state labels, from $StateLabels (lib/Config.ps1) with their
    # colour and description: setup creates them, then deletes every other label but
    # Dependabot's own. Issues are written without labels (#536).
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

    # Every other label goes, read over REST by name. Dependabot's are kept: a failed read
    # of its pull requests deletes nothing, so none of its labels is removed by mistake.
    $_names = @(gh api "repos/$_LabelRepo/labels" --paginate --jq '.[].name' 2>&1)
    $_namesOk = $LASTEXITCODE -eq 0
    $_dependabot = @(gh api "repos/$_LabelRepo/pulls?state=all&per_page=100" --paginate --jq '.[] | select(.user.login == "dependabot[bot]") | .labels[].name' 2>&1)
    $_dependabotOk = $LASTEXITCODE -eq 0
    if (-not $_namesOk) {
        Write-Host "  ⚠️  Could not read the repository's labels — deleting none: $(($_names -join ' ').Trim())" -ForegroundColor Yellow
    } elseif (-not $_dependabotOk) {
        Write-Host "  ⚠️  Could not read Dependabot's pull requests — deleting no label: $(($_dependabot -join ' ').Trim())" -ForegroundColor Yellow
    } else {
        $_stray = @(Get-StrayLabels -Names @($_names | Where-Object { $_ -is [string] }) -DependabotLabels @($_dependabot | Where-Object { $_ -is [string] }))
        if (-not $_stray) { Write-Host "  No label outside the set — nothing deleted." -ForegroundColor DarkGray }
        foreach ($name in $_stray) {
            $out = gh api --method DELETE "repos/$_LabelRepo/labels/$([uri]::EscapeDataString($name))" 2>&1 | Out-String
            if ($LASTEXITCODE -ne 0) {
                Write-Host "  ⚠️  Failed to delete label '$name': $($out.Trim())" -ForegroundColor Yellow
            } else {
                Write-Host "  🗑️  Deleted label '$name'" -ForegroundColor DarkGray
            }
        }
    }
}

# ── The project's own files ───────────────────────────────────────────────────
# Only in a repository created from the template and not yet claimed (Initialize-Project),
# the template record among them.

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
