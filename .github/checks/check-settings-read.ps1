#Requires -Version 7.0

<#
.SYNOPSIS
    Guards the two settings tables: every key of $OrchestratorConfig (.github/orchestrator/
    lib/Config.ps1) and of $EngineConfig (.github/orchestrator/lib/EngineConfig.ps1) is
    read by the orchestrator or a Command.

.DESCRIPTION
    A key nothing reads changes nothing, while whoever edits it believes it does. A read is
    `$<Table>.<Key>` or `$<Table>['<Key>']` in a script under .github/orchestrator/; a comment
    or a property of another object does not count.

    Exits 0 when every key is read; exits 1 naming each key nothing reads, or a table that is
    missing.

.EXAMPLE
    pwsh .github/checks/check-settings-read.ps1
#>

$ErrorActionPreference = 'Stop'

$RepoRoot = (Resolve-Path "$PSScriptRoot/../..").ProviderPath

$Tables = @(
    @{ File = '.github/orchestrator/lib/Config.ps1';       Variable = 'OrchestratorConfig' }
    @{ File = '.github/orchestrator/lib/EngineConfig.ps1'; Variable = 'EngineConfig' }
)

function Read-Ast([string]$Path) {
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if ($errors) { throw "Cannot parse ${Path}: $($errors[0].Message)" }
    return $ast
}

function Test-TableVariable($Ast, [string]$Name) {
    $Ast -is [System.Management.Automation.Language.VariableExpressionAst] -and
        ($Ast.VariablePath.UserPath -replace '^\w+:', '') -eq $Name
}

foreach ($t in $Tables) {
    $path = Join-Path $RepoRoot $t.File
    $var  = '$' + $t.Variable
    if (-not (Test-Path -LiteralPath $path)) {
        Write-Host "❌ $($t.File) is missing — restore it; it holds the settings table $var." -ForegroundColor Red
        exit 1
    }
    $name = $t.Variable
    $assignment = (Read-Ast $path).Find({
        param($n)
        $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and (Test-TableVariable $n.Left $name)
    }, $true)
    $table = if ($assignment) { $assignment.Right.Find({ param($n) $n -is [System.Management.Automation.Language.HashtableAst] }, $true) }
    if (-not $table) {
        Write-Host "❌ $($t.File) assigns no hashtable to $var — restore the settings table." -ForegroundColor Red
        exit 1
    }
    $t.Keys = @($table.KeyValuePairs | ForEach-Object { "$($_.Item1.Value)" } | Where-Object { $_ })
    $t.Read = [System.Collections.Generic.HashSet[string]]::new()
}

$sources = @(foreach ($dir in @('.github/orchestrator')) {
    $full = Join-Path $RepoRoot $dir
    if (Test-Path -LiteralPath $full) { Get-ChildItem -LiteralPath $full -Recurse -File -Include '*.ps1', '*.psm1' }
})
foreach ($f in $sources) {
    $ast = Read-Ast $f.FullName
    foreach ($t in $Tables) {
        $name  = $t.Variable
        $found = $ast.FindAll({
            param($n)
            ($n -is [System.Management.Automation.Language.MemberExpressionAst] -and (Test-TableVariable $n.Expression $name)) -or
            ($n -is [System.Management.Automation.Language.IndexExpressionAst] -and (Test-TableVariable $n.Target $name))
        }, $true)
        foreach ($n in $found) {
            $key = if ($n -is [System.Management.Automation.Language.MemberExpressionAst]) { $n.Member } else { $n.Index }
            if ($key -is [System.Management.Automation.Language.StringConstantExpressionAst]) { [void]$t.Read.Add($key.Value) }
        }
    }
}

$unread   = 0
$keyCount = 0
foreach ($t in $Tables) {
    $keyCount += $t.Keys.Count
    $var = '$' + $t.Variable
    foreach ($k in @($t.Keys | Where-Object { -not $t.Read.Contains($_) })) {
        Write-Host "❌ The setting '$k' in $($t.File) is read by nothing — read it where it applies, or remove it from $var." -ForegroundColor Red
        $unread++
    }
}
if ($unread -gt 0) {
    Write-Host "❌ $unread of $keyCount setting(s) read by nothing." -ForegroundColor Red
    exit 1
}
Write-Host "✅ Every one of the $keyCount settings in `$OrchestratorConfig and `$EngineConfig is read." -ForegroundColor Green
exit 0
