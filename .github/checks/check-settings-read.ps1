#Requires -Version 7.0
<#
.SYNOPSIS
    Guards the two settings tables: every key of $OrchestratorConfig (.github/orchestrator/
    lib/Config.ps1) and of $EngineConfig (.github/orchestrator/lib/EngineConfig.ps1) is
    read by the orchestrator or a Command.

.DESCRIPTION
    $OrchestratorConfig and $EngineConfig are the one place every orchestrator setting has
    its value — $EngineConfig holds the settings that reach a model through
    Invoke-EngineTask, the shared eval trigger. A key nothing reads is a setting that
    changes nothing: whoever edits it believes they changed the orchestrator. A read is
    `$<Table>.<Key>` or `$<Table>['<Key>']` on that table's variable in a .ps1 or .psm1
    under .github/orchestrator/ (the module and the Commands beside it), found with
    PowerShell's own parser — so a comment, the `Key = ...` line of the table and a
    property of another object (`$ctx.Engine`) do not count.

    Exits 0 when every key of both tables is read; exits 1 naming each key nothing reads
    and the file of its table, or naming a table file that is missing or assigns no
    hashtable to its variable.

.EXAMPLE
    pwsh .github/checks/check-settings-read.ps1
#>

$ErrorActionPreference = 'Stop'

$RepoRoot = (Resolve-Path "$PSScriptRoot/../..").ProviderPath

# The settings tables: the file that assigns each and the variable it is assigned to.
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

# Each table's keys: the hashtable assigned to its variable in its file.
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

# Every key of either table read anywhere in the orchestrator and the Commands.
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
