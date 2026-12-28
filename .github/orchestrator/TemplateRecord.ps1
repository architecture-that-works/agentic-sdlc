#Requires -Version 7.0
<#
    The template record and the Pester decision, dot-sourced by update.ps1 and test.ps1 (and,
    for the owned-list parser, by .github/checks/check-label-set.ps1), loaded by the module
    (Orchestrator.psm1) for setup's claim, and called by their decision table
    (tests/decisions/PesterDecision.Tests.ps1). Pure: no git, no gh, no file, no console — the
    callers read those at their edges and hand the lines in.

    The template record ($TemplateRecordPath) is a JSON document in a project:
    { "template": "<owner>/<name>", "commit": "<40-hex sha>", "files": { "<path>": "<blob id>" } },
    every file under the template-owned paths. Setup's claim writes the first one — the
    commit of the template's newest release, whose files it puts into the project, or the
    template default branch's head when there is no release — so every project holds one from setup on (#639). The
    template-update Command renews it, in the same commit as the template-owned files it
    takes. Both write the one text form, Format-TemplateRecordText. It sits outside every
    template-owned folder and is not on the list, so the mirroring step never deletes it and
    no update replaces it with the template's copy. The template repository never holds one.

    The full test run reads it to decide whether to run Pester: only when the change touches
    a template-owned file that differs from the recorded commit (Get-PesterDecision).
#>

# The template record's one path, from the repository root.
$TemplateRecordPath = '.github/template-record.json'

# A path list a copy of the template-update Command declares, read as data: -Text is
# parsed, never run, and the literal array assigned to the variable -Name (default
# TemplateOwnedPaths) at the top level is returned. Anything else — a parse error, no such
# assignment, an element that is not a string literal, an empty list — throws, naming -Ref
# and the cause. With -Optional, a copy with no such assignment, or an empty list, gives an
# empty list: an older template that never declared the list.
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

# Pure: whether the repository path -Path falls under one of -Owned — the very file, or a
# file under a folder (an entry ending in '/').
function Test-TemplateOwnedPath {
    param([AllowEmptyString()][string]$Path, [string[]]$Owned = @())
    if (-not $Path) { return $false }
    foreach ($entry in @($Owned | Where-Object { $_ })) {
        if ($(if ($entry.EndsWith('/')) { $Path.StartsWith($entry, [StringComparison]::Ordinal) } else { $Path -ceq $entry })) { return $true }
    }
    return $false
}

# Pure: the template record of the template -Template at -Commit, from the lines
# `git ls-tree -r <commit> -- <owned paths>` printed (`<mode> blob <id><TAB><path>`): an
# ordered { template; commit; files { path → blob id } }, in the listing's order. A line
# that is not a blob (a submodule) is left out.
function ConvertTo-TemplateRecord {
    param([Parameter(Mandatory)][string]$Template, [Parameter(Mandatory)][string]$Commit, [string[]]$TreeLines = @())
    $files = [ordered]@{}
    foreach ($line in @($TreeLines | Where-Object { $_ })) {
        if ($line -match '^\d+ blob ([0-9a-f]+)\t(.+)$') { $files[$Matches[2]] = $Matches[1] }
    }
    return [ordered]@{ template = $Template; commit = $Commit; files = $files }
}

# Pure: the template record's one text form — -Record (ConvertTo-TemplateRecord) as JSON,
# with one trailing newline. The caller writes it as UTF-8 without BOM, with no newline of
# its own.
function Format-TemplateRecordText {
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Record)
    return ($Record | ConvertTo-Json -Depth 4) + "`n"
}

# Pure: the short sha of the template commit a branch took, for the record the
# template-update Command writes with -RecordOnly — read from the newest of -Subjects
# (`git log --first-parent --format=%s`, newest first) that is the Command's own commit,
# `<-Prefix><name> at <sha>`, or its squash merge with ` (#<n>)` after it — or $null when
# none is.
function Get-TakenTemplateCommit {
    param([string[]]$Subjects = @(), [Parameter(Mandatory)][string]$Prefix)
    foreach ($subject in @($Subjects | Where-Object { $_ })) {
        if ($subject.StartsWith($Prefix, [StringComparison]::Ordinal) -and $subject -match ' at ([0-9a-f]{7,40})(?: \(#\d+\))?$') { return $Matches[1] }
    }
    return $null
}

# Pure: the template record in -Text (the record file's content; empty when there is
# none), as { Template; Commit; Files (path → blob id) }. No text, text that is not JSON,
# or a record without a 40-hex commit or a files object gives $null: no record, which
# runs every test.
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

# Pure: the ref to compare a change with — origin/<default branch>, read from the lines
# `git symbolic-ref -q refs/remotes/origin/HEAD` printed — or $null when it printed none.
function Get-OriginBaseRef {
    param([string[]]$SymrefLines = @())
    foreach ($line in $SymrefLines) {
        if ("$line".Trim() -match '^refs/remotes/origin/(.+)$') { return "origin/$($Matches[1])" }
    }
    return $null
}

# Pure: whether the full test run runs Pester, and why — { Run; Reason }. Inputs: -Full (the
# owner asked for it), the template -Record (Read-TemplateRecord; $null when there is
# none), whether the base the change is compared with resolved (-BaseResolved), the files
# the change touches since that base (-Touched), the template-owned paths (-Owned) and the
# blob id of each touched template-owned file in the tree (-TreeBlobs; a file the change
# removed has none). In this order:
#   requested                                   — -Full: always Run
#   no template record                          — the template itself, or a project set up before #639: Run
#   no base ref                                 — the change cannot be scoped: Run
#   no template file touched                    — no Run
#   template files differ from <short>: <paths> — a touched owned file changed, added or removed against the record: Run
#   template files match <short>                — every touched owned file equals the record: no Run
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
