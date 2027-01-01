#Requires -Version 7.0
<#
    MergeRules.ps1 — what merges without the owner: the merge mode, and what it makes of a
    changed path and of a changed project manifest.

    The owner sets the mode once, as MERGE_MODE in the committed file
    .github/orchestrator.conf: `manual`, `controlled` or `auto` (guide:
    .github/orchestrator/README.md § What merges without you). Ship decides the hold from these rules (stages/Ship.ps1), and plan
    and the commit step warn from the same ones, so they never announce another outcome.

    The path lists are settings (lib/Config.ps1), and who owns a path is answered beside the
    other code-owner decisions (lib/GitHub.ps1). Every function here is a pure decision but
    Read-MergeMode. Loaded after lib/GitHub.ps1; declares no top-level param().
#>

# The merge modes, strictest first.
$MergeModes = @('manual', 'controlled', 'auto')

# The project's committed settings file. In GovernancePaths, so only the owner merges a change to it.
$MergeModeFile = '.github/orchestrator.conf'

# Why a path waits for the owner, by reason name, in the order they are given: the words the
# hold comment and the plan's proposal show. `manual` has none: it is said once, for the
# whole pull request (Format-MergeModeReason).
$PathHoldReasons = [ordered]@{
    fixed      = 'protected in every mode'
    owner      = 'has a code owner'
    denied     = 'on the secrets denylist'
    controlled = 'waits in `controlled`'
    outside    = 'outside the paths that merge in `controlled`'
    manual     = ''
}

# Decision: the merge mode a raw MERGE_MODE value sets, { Mode; Invalid }. Whitespace around it
# is dropped and the match is exact lower case. Nothing set is `controlled`; any other value is
# `manual`, with the value as Invalid ('' otherwise), so a typing error never merges anything.
function Get-MergeMode {
    param([string]$Raw = '')
    $value = $Raw.Trim()
    if (-not $value) { return [pscustomobject]@{ Mode = 'controlled'; Invalid = '' } }
    if ($MergeModes -ccontains $value) { return [pscustomobject]@{ Mode = $value; Invalid = '' } }
    return [pscustomobject]@{ Mode = 'manual'; Invalid = $value }
}

# Decision: the raw MERGE_MODE value -Text (the settings file's text) holds, '' when the file is
# missing or does not set it: one `KEY=value` line, `#` lines skipped; the last one wins.
function Get-MergeModeSetting {
    param([string]$Text = '')
    $lines = [regex]::Matches($Text, '(?m)^[ \t]*MERGE_MODE[ \t]*=(.*)$')
    if ($lines.Count -eq 0) { return '' }
    return $lines[-1].Groups[1].Value.Trim()
}

# Decision: where the settings file is read: the commit this run started on (-Sha, when the run's
# -Ref is the default branch), so a switch counts from the next run; else the default branch,
# so no run started on another branch brings a mode of its own.
function Get-MergeModeRef {
    param([string]$Sha = '', [string]$Ref = '', [Parameter(Mandatory)][string]$DefaultBranch)
    if ($Sha -and $Ref -ceq "refs/heads/$DefaultBranch") { return $Sha }
    return $DefaultBranch
}

# The merge mode of this run, read over REST and never from the work tree, which an agent
# writes. A missing file sets nothing; a failed read throws read_failed (Read-RepositoryFile).
# GitHub lets no step replace GITHUB_SHA or GITHUB_REF.
function Read-MergeMode {
    $ref = Get-MergeModeRef -Sha "$env:GITHUB_SHA" -Ref "$env:GITHUB_REF" -DefaultBranch $KanbanDefaultBranch
    return Get-MergeMode -Raw (Get-MergeModeSetting -Text (Read-RepositoryFile -Path $MergeModeFile -Ref $ref))
}

# Decision: the sentence that gives the mode as the reason everything waits; '' when -Mode
# (Get-MergeMode) is not `manual`.
function Format-MergeModeReason {
    param([Parameter(Mandatory)]$Mode)
    if ($Mode.Invalid) {
        $valid = @($MergeModes | ForEach-Object { "``$_``" }) -join ', '
        return "``MERGE_MODE`` is set to ``$($Mode.Invalid)``, which is none of $valid, so every pull request waits for you (``$MergeModeFile``)."
    }
    if ($Mode.Mode -eq 'manual') { return "``MERGE_MODE`` is ``manual``, so every pull request waits for you (``$MergeModeFile``)." }
    return ''
}

# Decision: what each changed path of -Paths means for the merge in -Mode (a mode's name),
# with -CodeOwners the text of the default branch's CODEOWNERS: { Path; Waits; Reasons }, the
# reasons as names of $PathHoldReasons. The fixed list, a code-owned path and a denylisted
# file wait in every mode; `controlled` adds ControlledPaths and what is outside
# WritablePaths; `manual` adds everything.
function Get-PathHold {
    param([string[]]$Paths = @(), [Parameter(Mandatory)][string]$Mode, [string]$CodeOwners = '')
    foreach ($path in @($Paths | Where-Object { "$_".Trim() })) {
        $class = Get-PathClass -Path $path
        $holds = @{
            fixed      = $class.Governance
            owner      = @(Get-PathOwners -Text $CodeOwners -Path $path).Count -gt 0
            denied     = $class.Denied
            controlled = $Mode -eq 'controlled' -and @($OrchestratorConfig.ControlledPaths | Where-Object { $path -like $_ }).Count -gt 0
            outside    = $Mode -eq 'controlled' -and $class.Proposal
            manual     = $Mode -eq 'manual'
        }
        $reasons = @($PathHoldReasons.Keys | Where-Object { $holds[$_] })
        [pscustomobject]@{ Path = $path; Waits = $reasons.Count -gt 0; Reasons = $reasons }
    }
}

# Decision: a held path's reasons (Get-PathHold) in words, for a list line.
function Format-PathReasons {
    param([string[]]$Reasons = @())
    return (@($Reasons | ForEach-Object { $PathHoldReasons[$_] } | Where-Object { $_ }) -join ', ')
}

# ── The project manifest ──────────────────────────────────────────────────────
# pyproject.toml and uv.lock, each parsed by ship's TOML edge (ConvertFrom-TomlText) into
# { Parsed; Data }: Data is a table, empty for a file that does not exist. A table's own keys are
# read through PSBase, since a key named `Keys` or `Values` would hide the property.

# Decision: one value of a parsed table by its -Keys, $null when a step is not there.
function Get-TableValue {
    param($Table, [Parameter(Mandatory)][string[]]$Keys)
    foreach ($key in $Keys) {
        if ($Table -isnot [System.Collections.IDictionary]) { return $null }
        $Table = $Table[$key]
    }
    return $Table
}

# Decision: every package name a parsed manifest declares (project, optional, group and build
# dependencies) or its parsed lock file holds, normalised as PEP 503 says.
function Get-PackageNames {
    param($Manifest, $Lock)
    $declared = @(
        Get-TableValue -Table $Manifest -Keys 'project', 'dependencies'
        Get-TableValue -Table $Manifest -Keys 'build-system', 'requires'
        foreach ($groups in @(Get-TableValue -Table $Manifest -Keys 'project', 'optional-dependencies'), @(Get-TableValue -Table $Manifest -Keys 'dependency-groups')) {
            if ($groups[0] -is [System.Collections.IDictionary]) { $groups[0].PSBase.Values | ForEach-Object { $_ } }
        }
    ) | Where-Object { $_ -is [string] }   # a group may include another by a table
    $locked = @(Get-TableValue -Table $Lock -Keys 'package') | ForEach-Object { Get-TableValue -Table $_ -Keys 'name' }
    return @(@($declared) + @($locked) | Where-Object { $_ } | ForEach-Object {
        $name = if ($_ -match '^\s*([A-Za-z0-9][A-Za-z0-9._-]*)') { $Matches[1] } else { $_ }
        ($name -replace '[-_.]+', '-').ToLowerInvariant()
    } | Sort-Object -Unique)
}

# Decision: a parsed value as JSON with every table's keys in one order, so two values are
# equal exactly when their text is: comments, formatting and key order do not count.
function ConvertTo-SortedJson {
    param($Value)
    if ($Value -is [System.Collections.IDictionary]) {
        $keys = [string[]]@($Value.PSBase.Keys)
        [array]::Sort($keys, [System.StringComparer]::Ordinal)
        return '{' + (@($keys | ForEach-Object { "$(ConvertTo-Json -InputObject $_ -Compress):$(ConvertTo-SortedJson -Value $Value[$_])" }) -join ',') + '}'
    }
    if ($Value -is [System.Collections.IList]) {
        return '[' + (@($Value | ForEach-Object { ConvertTo-SortedJson -Value $_ }) -join ',') + ']'
    }
    return ConvertTo-Json -InputObject $Value -Compress
}

# Decision: what a pull request changes in the project manifest that waits for the owner in
# every mode, from both files parsed on the default branch (-Base) and on the pull request
# (-Head), each { Manifest; Lock }: { AddedPackages; ChangedTools; Unparsable }. A package
# counts as added when its name is in neither of the default branch's two files, so a version
# bump is none; a tool's table counts as changed when any value in it was added, changed or
# removed. Unparsable names each file that could not be parsed on either side.
function Compare-ProjectManifest {
    param([Parameter(Mandatory)]$Base, [Parameter(Mandatory)]$Head)
    $unparsable = @(
        if (-not ($Base.Manifest.Parsed -and $Head.Manifest.Parsed)) { 'pyproject.toml' }
        if (-not ($Base.Lock.Parsed -and $Head.Lock.Parsed)) { 'uv.lock' }
    )
    $known = @(Get-PackageNames -Manifest $Base.Manifest.Data -Lock $Base.Lock.Data)
    $added = @(Get-PackageNames -Manifest $Head.Manifest.Data -Lock $Head.Lock.Data | Where-Object { $known -cnotcontains $_ })

    $sides = @(foreach ($side in $Base, $Head) {
        $tables = Get-TableValue -Table $side.Manifest.Data -Keys 'tool'
        $text   = [hashtable]::new([System.StringComparer]::Ordinal)   # TOML keys keep their case
        if ($tables -is [System.Collections.IDictionary]) { foreach ($key in $tables.PSBase.Keys) { $text["$key"] = ConvertTo-SortedJson -Value $tables[$key] } }
        $text
    })
    $tools = @(@($sides[0].PSBase.Keys) + @($sides[1].PSBase.Keys) | Sort-Object -Unique -CaseSensitive | Where-Object { $sides[0][$_] -cne $sides[1][$_] })
    return [pscustomobject]@{ AddedPackages = $added; ChangedTools = $tools; Unparsable = $unparsable }
}
