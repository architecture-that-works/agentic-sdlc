#Requires -Version 7.0
<#
    The template record and the Pester decision, shared by update.ps1, test.ps1, the module and
    check-label-set.ps1. No git, gh, file or console: the callers read those.

    The record: { "template": "<owner>/<name>", "commit": "<40-hex sha>", "files": { "<path>": "<blob id>" } }.
    It sits outside every template-owned path, so an update neither deletes nor replaces it.
#>

$TemplateRecordPath = '.github/template-record.json'

# The list is parsed, never run: it comes from another version of the template. -Optional is for a
# version that never declared it.
function Read-TemplateOwnedPaths {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][string]$Ref,
        [string]$Name = 'TemplateOwnedPaths',
        [switch]$Optional
    )
    $where = "$Ref declares no readable `$$Name in .github/orchestrator/update.ps1"
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) { throw "${where}: it does not parse ($($errors[0].Message))" }
    $assign = @($ast.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        $_.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
        $_.Left.VariablePath.UserPath -eq $Name
    }) | Select-Object -First 1
    if (-not $assign) {
        if ($Optional) { return @() }
        throw "${where}: no top-level assignment to it"
    }
    $right = $assign.Right
    if ($right -is [System.Management.Automation.Language.PipelineAst] -and $right.PipelineElements.Count -eq 1) { $right = $right.PipelineElements[0] }
    $array = if ($right -is [System.Management.Automation.Language.CommandExpressionAst]) { $right.Expression }
    if ($array -isnot [System.Management.Automation.Language.ArrayExpressionAst]) { throw "${where}: it is not assigned an @( ... ) array" }
    $paths = foreach ($statement in $array.SubExpression.Statements) {
        $element = if ($statement -is [System.Management.Automation.Language.PipelineAst] -and $statement.PipelineElements.Count -eq 1) { $statement.PipelineElements[0] }
        $expr = if ($element -is [System.Management.Automation.Language.CommandExpressionAst]) { $element.Expression }
        $items = if ($expr -is [System.Management.Automation.Language.ArrayLiteralAst]) { @($expr.Elements) } else { @($expr) }
        foreach ($item in $items) {
            if ($item -isnot [System.Management.Automation.Language.StringConstantExpressionAst]) {
                throw "${where}: an element is not a string literal ($($statement.Extent.Text))"
            }
            $item.Value
        }
    }
    $paths = @($paths | Where-Object { $_ })
    if ($paths.Count -eq 0 -and -not $Optional) { throw "${where}: the list is empty" }
    return $paths
}

function Test-TemplateOwnedPath {
    param([AllowEmptyString()][string]$Path, [string[]]$Owned = @())
    if (-not $Path) { return $false }
    foreach ($entry in @($Owned | Where-Object { $_ })) {
        if ($(if ($entry.EndsWith('/')) { $Path.StartsWith($entry, [StringComparison]::Ordinal) } else { $Path -ceq $entry })) { return $true }
    }
    return $false
}

# A tree line that is not a blob (a submodule) is left out.
function ConvertTo-TemplateRecord {
    param([Parameter(Mandatory)][string]$Template, [Parameter(Mandatory)][string]$Commit, [string[]]$TreeLines = @())
    $files = [ordered]@{}
    foreach ($line in @($TreeLines | Where-Object { $_ })) {
        if ($line -match '^\d+ blob ([0-9a-f]+)\t(.+)$') { $files[$Matches[2]] = $Matches[1] }
    }
    return [ordered]@{ template = $Template; commit = $Commit; files = $files }
}

function Format-TemplateRecordText {
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Record)
    return ($Record | ConvertTo-Json -Depth 4) + "`n"
}

# Matches the Command's own commit, and its squash merge with ` (#<n>)` after it.
function Get-TakenTemplateCommit {
    param([string[]]$Subjects = @(), [Parameter(Mandatory)][string]$Prefix)
    foreach ($subject in @($Subjects | Where-Object { $_ })) {
        if ($subject.StartsWith($Prefix, [StringComparison]::Ordinal) -and $subject -match ' at ([0-9a-f]{7,40})(?: \(#\d+\))?$') { return $Matches[1] }
    }
    return $null
}

# A record that cannot be read counts as none, which runs every test.
function Read-TemplateRecord {
    param([AllowEmptyString()][AllowNull()][string]$Text)
    if (-not "$Text".Trim()) { return $null }
    try { $data = $Text | ConvertFrom-Json -AsHashtable -ErrorAction Stop } catch { return $null }
    if ($data -isnot [System.Collections.IDictionary]) { return $null }
    $commit = "$($data['commit'])"
    $files  = $data['files']
    if ($commit -notmatch '^[0-9a-f]{40}$' -or $files -isnot [System.Collections.IDictionary]) { return $null }
    $blobs = [hashtable]::new([StringComparer]::Ordinal)
    foreach ($key in $files.Keys) { $blobs["$key"] = "$($files[$key])" }
    return [pscustomobject]@{ Template = "$($data['template'])"; Commit = $commit; Files = $blobs }
}

function Get-OriginBaseRef {
    param([string[]]$SymrefLines = @())
    foreach ($line in $SymrefLines) {
        if ("$line".Trim() -match '^refs/remotes/origin/(.+)$') { return "origin/$($Matches[1])" }
    }
    return $null
}

function Get-PesterDecision {
    param([switch]$Full, [object]$Record, [bool]$BaseResolved, [string[]]$Touched = @(), [string[]]$Owned = @(),
        [hashtable]$TreeBlobs = @{})
    $decide = { param($Run, $Reason) [pscustomobject]@{ Run = [bool]$Run; Reason = $Reason } }
    if ($Full) { return & $decide $true 'requested' }
    if (-not $Record) { return & $decide $true 'no template record' }
    if (-not $BaseResolved) { return & $decide $true 'no base ref' }
    $owned = @($Touched | Where-Object { Test-TemplateOwnedPath -Path $_ -Owned $Owned } | Sort-Object -Unique -CaseSensitive)
    if ($owned.Count -eq 0) { return & $decide $false 'no template file touched' }
    $short = $Record.Commit.Substring(0, 7)
    $differ = @($owned | Where-Object {
        $recorded = if ($Record.Files.ContainsKey($_)) { $Record.Files[$_] } else { $null }
        $inTree   = if ($TreeBlobs.ContainsKey($_)) { $TreeBlobs[$_] } else { $null }
        $recorded -ne $inTree
    })
    if ($differ.Count -gt 0) { return & $decide $true "template files differ from ${short}: $($differ -join ', ')" }
    return & $decide $false "template files match $short"
}
