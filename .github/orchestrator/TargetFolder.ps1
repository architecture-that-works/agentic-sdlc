#Requires -Version 7.0
<#
    TargetFolder.ps1 — the folder a Command acts on, and its name in a printed command.
    Dot-sourced by start, setup, protect and update.
#>

# Call it before the module is imported: the import already resolves the repository from this folder.
function Set-TargetFolder {
    param([string]$Root = '')
    $folder = if ($Root) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Root) }
              else { [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..')) }
    if (-not (Test-Path -LiteralPath $folder -PathType Container)) { throw "-Root names no folder: $folder does not exist." }
    $env:KANBAN_TARGET_FOLDER = $folder
    return $folder
}

function ConvertTo-FolderArgument {
    param([string]$Folder)
    if ($Folder -match "[\s'`"]") { return "'$($Folder.Replace("'", "''"))'" }
    return $Folder
}
