#Requires -Version 7.0

<#
.SYNOPSIS
    Set up the repository: its board, its Actions variables, its labels and, in a new project,
    its own files.

.DESCRIPTION
    Run it once after creating the repository from the template, and again to change the board;
    running it again is safe. It asks nothing and:
      - uses the board -Board names, or else the one the repository's Actions variables name.
        With neither it creates a board in an organization; on a personal account the project
        then has none. It adds only the lanes and fields the board lacks;
      - writes the board's ids to the Actions variables and deletes the repository's own board
        variables that this board has no value for;
      - creates the state labels and deletes every other label, except Dependabot's;
      - makes a repository created from the template the project's own, once: the files of the
        template's newest release, the project's name and description, its code owners,
        MERGE_MODE=controlled and the first template record. When a read fails or an
        uncommitted change would be lost, it claims nothing and says so; run it again.

    It runs on your own `gh` login, which needs the project scope for a board
    (.github/orchestrator/README.md § The `gh` login).

    Exit codes: 0 when setup finished, also when it printed a warning; non-zero when it stopped,
    with the reason.

.PARAMETER Board
    The board to use, as <owner>/<number>, such as acme-org/5; @me is your login, quoted in
    PowerShell: '@me/5'. It replaces the board the variables name.

.PARAMETER Root
    The repository to act on. Default: the repository this script is in.

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/setup.ps1

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/setup.ps1 -Board acme-org/5
#>
param([string]$Root = '', [string]$Board = '')

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot\TargetFolder.ps1"
$_Root = Set-TargetFolder -Root $Root

if (-not (Get-Module Orchestrator)) { Import-Module "$PSScriptRoot\Orchestrator.psd1" }

# Projects v2 has no REST equivalent. The body goes through a file, so the options travel as JSON.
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

function Split-RepoSlug {
    param([string]$Slug = '')
    if ($Slug -notmatch '^([^/]+)/([^/]+)$') { return $null }
    return [pscustomobject]@{ Owner = $Matches[1]; Title = $Matches[2] }
}

function Get-BoardFieldPicks {
    param([object[]]$Fields = @())
    return [pscustomobject]@{
        Status   = $Fields | Where-Object { $_.type -eq 'ProjectV2SingleSelectField' -and $_.name -eq 'Status' } | Select-Object -First 1
        Estimate = $Fields | Where-Object { $_.name -match '^estimate$' } | Select-Object -First 1
        Priority = $Fields | Where-Object { $_.type -eq 'ProjectV2SingleSelectField' -and $_.name -match '^priority$' } | Select-Object -First 1
    }
}

# Names compare exactly, as GitHub keeps them.
function Get-StrayLabels {
    param([string[]]$Names = @(), [string[]]$DependabotLabels = @())
    $keep = @(Get-StateLabelTable | ForEach-Object { $_.Name }) + @('dependencies') + @($DependabotLabels)
    return @($Names | Where-Object { $_ -and $_ -cnotin $keep } | Select-Object -Unique)
}

# The board's number and owner always have a value, so they are never stale.
function Get-StaleBoardVariables {
    param([string[]]$Existing = @(), [string[]]$BoardNames = @(), [System.Collections.IDictionary]$Ids = @{})
    $valued = @('KANBAN_PROJECT_NUMBER', 'KANBAN_PROJECT_OWNER') + @($Ids.Keys)
    return @($Existing | Where-Object { $_ -in $BoardNames -and $_ -notin $valued })
}

# Each current option goes back with its id, so the issues on the board keep their status.
function Get-StatusOptionsToSend {
    param([object[]]$Current = @(), [string[]]$Missing = @())
    return @(@($Current) | ForEach-Object {
            @{ id = $_.id; name = $_.name; color = $_.color; description = "$($_.description)" }
        }) + @($Missing | ForEach-Object { @{ name = $_; color = 'GRAY'; description = '' } })
}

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

function Get-BoardIdVariables {
    param([string]$StatusFieldId, [System.Collections.IDictionary]$LaneIds, [object]$ProjectNodeId,
        [object]$EstimateField, [object]$PriorityField, [object[]]$ScaleOptions = @())
    $ids = [ordered]@{ KANBAN_STATUS_FIELD_ID = $StatusFieldId }
    foreach ($kv in $LaneIds.GetEnumerator()) { $ids[$kv.Key] = $kv.Value }
    if ($ProjectNodeId) { $ids['KANBAN_PROJECT_ID'] = "$ProjectNodeId" }
    if ($EstimateField) { $ids['KANBAN_ESTIMATE_FIELD_ID'] = $EstimateField.id }
    if ($PriorityField) {
        $ids['KANBAN_PRIORITY_FIELD_ID'] = $PriorityField.id
        foreach ($opt in $ScaleOptions) { $ids["KANBAN_PRIORITY_OPT_$($opt.name)"] = $opt.id }
    }
    return $ids
}

# ── The board ─────────────────────────────────────────────────────────────────

$_Repo = (Get-OrchestratorContext).Repo
$_slug = Split-RepoSlug -Slug "$_Repo"
if (-not $_slug) {
    Write-Error "The repository could not be resolved from the run context, so its owner is unknown."
    exit 1
}
$_Given = $PSBoundParameters.ContainsKey('Board')
if ($_Given) {
    $named = ConvertFrom-BoardText -Text $Board
    if ($named.Problem) {
        Write-Error "$($named.Problem). Nothing was changed."
        exit 1
    }
    $choice = Resolve-BoardChoice -NumberSetting "$($named.Number)" -OwnerSetting $named.Owner
} else {
    $_stored = Get-RepositoryVariables -Repo $_Repo
    $choice  = Resolve-BoardChoice -NumberSetting $_stored['KANBAN_PROJECT_NUMBER'] -OwnerSetting $_stored['KANBAN_PROJECT_OWNER'] `
        -OwnerType (Get-OwnerType -Owner $_slug.Owner)
}
if ($choice.Verdict -eq 'unknown') {
    Write-Error "Could not read what kind of account $($_slug.Owner) is (gh api users/$($_slug.Owner)), so setup cannot tell whether to create a board. Nothing was changed; run it again."
    exit 1
}

# The command names -Root: without it, it would act on the repository this script is in, which for a
# start is the template.
function Stop-BoardVariables([string]$Message, [string]$Owner, [int]$Number) {
    $argument = (ConvertFrom-BoardText -Text "$Owner/$Number").Argument
    Write-Error ("$Message`nThe board $Owner/$Number exists, but its variables are not all up to date. Finish with: " +
        "pwsh -NoProfile -File .github/orchestrator/setup.ps1 -Root $(ConvertTo-FolderArgument $_Root) -Board $argument`nIn a start, run that before its start.ps1 command with -Resume, which then uses this board.")
}

function Save-BoardVariables([System.Collections.IDictionary]$Variables, [string]$Owner, [int]$Number) {
    foreach ($name in $Variables.Keys) {
        try { Set-RepositoryVariable -Repo $_Repo -Name $name -Value "$($Variables[$name])" }
        catch { Stop-BoardVariables -Message $_.Exception.Message -Owner $Owner -Number $Number }
        Write-Host "  ✅ $name = $($Variables[$name])" -ForegroundColor DarkGray
    }
}

if ($choice.Verdict -eq 'none') {
    Write-Host ""
    Write-Host "ℹ️  $($_slug.Owner) is a personal account and the Actions variables of $_Repo name no board, so the project has none: the issue list with its labels shows the state." -ForegroundColor Cyan
} else {
    $ProjectNumber = $choice.Number
    $ProjectOwner  = $choice.Owner
    $ProjectNodeId = $null

    if ($choice.Verdict -in 'owner-only', 'number-only') {
        $set, $unset = if ($choice.Verdict -eq 'owner-only') { 'KANBAN_PROJECT_OWNER', 'KANBAN_PROJECT_NUMBER' } else { 'KANBAN_PROJECT_NUMBER', 'KANBAN_PROJECT_OWNER' }
        Write-Error "The Actions variable $set of $_Repo is set but $unset is not. Name the board with -Board <owner>/<number>, or delete ${set}: setup then creates a board in an organization, and uses none on a personal account."
        exit 1
    }

    if ($choice.Verdict -eq 'create') {
        # The board is recorded before anything else can fail, so a second run uses it.
        $ProjectOwner = $_slug.Owner
        $_title       = $_slug.Title
        Write-Host ""
        Write-Host "🗂️  No board named — creating '$_title' under $ProjectOwner..." -ForegroundColor Cyan
        $createdJson = gh project create --owner $ProjectOwner --title $_title --format json 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            Write-Error "Failed to create the board: $createdJson"
            exit 1
        }
        $created       = $createdJson | ConvertFrom-Json
        $ProjectNumber = [int]$created.number
        $ProjectNodeId = $created.id
        Write-Host "  ✅ Created board #$ProjectNumber" -ForegroundColor Green
        Save-BoardVariables -Owner $ProjectOwner -Number $ProjectNumber -Variables ([ordered]@{ KANBAN_PROJECT_NUMBER = $ProjectNumber; KANBAN_PROJECT_OWNER = $ProjectOwner })
    }

    Write-Host ""
    Write-Host "🔍 Querying project #$ProjectNumber (owner: $ProjectOwner)..." -ForegroundColor Cyan

    # ── Fetch field list ──────────────────────────────────────────────────────────
    # gh's own message is passed through: it names a missing scope and its fix.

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

    # Recorded only now that the board answered, so a mistyped -Board never is.
    if ($_Given) {
        Save-BoardVariables -Owner $ProjectOwner -Number $ProjectNumber -Variables ([ordered]@{ KANBAN_PROJECT_NUMBER = $ProjectNumber; KANBAN_PROJECT_OWNER = $ProjectOwner })
    }

    # ── Resolve project node ID ───────────────────────────────────────────────────
    if (-not $ProjectNodeId) {
        Write-Host ""
        Write-Host "  Resolving project node ID (KANBAN_PROJECT_ID)..." -ForegroundColor Cyan
        $_projectListJson = gh project list --owner $ProjectOwner --limit 200 --format json 2>&1 | Out-String
        if ($LASTEXITCODE -eq 0) {
            try {
                $ProjectNodeId = @(($_projectListJson | ConvertFrom-Json).projects) | Where-Object { $_.number -eq $ProjectNumber } | Select-Object -ExpandProperty id -First 1
            } catch {}
        }
    }
    if ($ProjectNodeId) {
        Write-Host "  KANBAN_PROJECT_ID: $ProjectNodeId" -ForegroundColor Green
    } else {
        Write-Host "  ⚠️  Could not resolve project node ID for #$ProjectNumber — KANBAN_PROJECT_ID will not be set, and an old value is deleted." -ForegroundColor Yellow
    }

    $estimateField = $picks.Estimate
    $priorityField = $picks.Priority

    # ── Auto-provision missing custom fields ──────────────────────────────────────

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

    Write-Host ""
    Write-Host "  Setting the board's ids as GitHub Actions repository variables..." -ForegroundColor Cyan

    # Move-ToLane reads these ids from a run's environment to move a card.
    # An older option such as P0 is never mapped.
    $_scaleOptions = @(if ($priorityField) { $priorityField.options | Where-Object { $_.name -cin $_priorityScale } })
    $boardIds = Get-BoardIdVariables -StatusFieldId $statusField.id -LaneIds $laneIds -ProjectNodeId $ProjectNodeId `
        -EstimateField $estimateField -PriorityField $priorityField -ScaleOptions $_scaleOptions
    Save-BoardVariables -Owner $ProjectOwner -Number $ProjectNumber -Variables $boardIds

    # An id this board has no value for would still be the previous board's.
    try {
        $own = @(Get-OwnRepositoryVariables -Repo $_Repo | ForEach-Object { $_.name })
        foreach ($name in Get-StaleBoardVariables -Existing $own -BoardNames (Get-BoardVariableNames) -Ids $boardIds) {
            Remove-RepositoryVariable -Repo $_Repo -Name $name
            Write-Host "  🗑️  Deleted variable $name" -ForegroundColor DarkGray
        }
    } catch {
        Stop-BoardVariables -Message $_.Exception.Message -Owner $ProjectOwner -Number $ProjectNumber
    }
}

# ── The runner profile ────────────────────────────────────────────────────────
# Hosted is also what the workflow takes when the variable is not set, so a failed write only warns.

try {
    Set-RepositoryVariable -Repo $_Repo -Name 'KANBAN_RUNNER_PROFILE' -Value 'hosted'
    Write-Host "  ✅ KANBAN_RUNNER_PROFILE = hosted" -ForegroundColor DarkGray
} catch {
    Write-Host "  ⚠️ $($_.Exception.Message)" -ForegroundColor Yellow
}

# ── Provision labels ──────────────────────────────────────────────────────────

Write-Host ""
Write-Host "🏷️  Provisioning labels..." -ForegroundColor Cyan

$BaseLabels = @(Get-StateLabelTable | ForEach-Object { @{ Name = $_.Name; Color = $_.Color; Description = $_.Description } })
foreach ($lbl in $BaseLabels) {
    $out = gh label create $lbl.Name `
        --color $lbl.Color `
        --description $lbl.Description `
        --repo $_Repo `
        --force 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Host "  ⚠️  Failed to create label '$($lbl.Name)': $($out.Trim())" -ForegroundColor Yellow
    } else {
        Write-Host "  ✅ Label '$($lbl.Name)'" -ForegroundColor DarkGray
    }
}

# A failed read of Dependabot's pull requests deletes nothing: its labels could not be told apart.
$_names = @(gh api "repos/$_Repo/labels" --paginate --jq '.[].name' 2>&1)
$_namesOk = $LASTEXITCODE -eq 0
$_dependabot = @(gh api "repos/$_Repo/pulls?state=all&per_page=100" --paginate --jq '.[] | select(.user.login == "dependabot[bot]") | .labels[].name' 2>&1)
$_dependabotOk = $LASTEXITCODE -eq 0
if (-not $_namesOk) {
    Write-Host "  ⚠️  Could not read the repository's labels — deleting none: $(($_names -join ' ').Trim())" -ForegroundColor Yellow
} elseif (-not $_dependabotOk) {
    Write-Host "  ⚠️  Could not read Dependabot's pull requests — deleting no label: $(($_dependabot -join ' ').Trim())" -ForegroundColor Yellow
} else {
    $_stray = @(Get-StrayLabels -Names @($_names | Where-Object { $_ -is [string] }) -DependabotLabels @($_dependabot | Where-Object { $_ -is [string] }))
    if (-not $_stray) { Write-Host "  No label outside the set — nothing deleted." -ForegroundColor DarkGray }
    foreach ($name in $_stray) {
        $out = gh api --method DELETE "repos/$_Repo/labels/$([uri]::EscapeDataString($name))" 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            Write-Host "  ⚠️  Failed to delete label '$name': $($out.Trim())" -ForegroundColor Yellow
        } else {
            Write-Host "  🗑️  Deleted label '$name'" -ForegroundColor DarkGray
        }
    }
}

# ── The project's own files ───────────────────────────────────────────────────

Write-Host ""
Write-Host "📦 Making the repository the project's own..." -ForegroundColor Cyan
$null = Initialize-Project -Root $_Root

# ── Code owners ───────────────────────────────────────────────────────────────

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
