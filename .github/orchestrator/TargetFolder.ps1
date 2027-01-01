#Requires -Version 7.0
<#
    TargetFolder.ps1 — which repository's folder a Command acts on, and how a printed command
    names it.

    Not a Command: a Library beside the Commands, dot-sourced by start, setup, protect and
    update, which act on the repository they belong to or the one -Root names, whatever
    folder they are run from. Set-TargetFolder states that folder in the process
    environment, where the run context reads it on every call (lib/Config.ps1). A Command
    calls it before it imports the module, whose import resolves the repository already.
    orchestrator.ps1 does not: its stages work in the current folder.

    No top-level param(): dot-sourcing runs it in the caller's scope.
#>

# States the target folder in KANBAN_TARGET_FOLDER and returns its full path: -Root, read
# against the current folder, or the repository this file is in when it is empty. Stops,
# naming the full path, when there is no such folder.
function Set-TargetFolder {
    param([string]$Root = '')
    $folder = if ($Root) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Root) }
              else { [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..')) }
    if (-not (Test-Path -LiteralPath $folder -PathType Container)) { throw "-Root names no folder: $folder does not exist." }
    $env:KANBAN_TARGET_FOLDER = $folder
    return $folder
}

# Pure: -Folder as an argument of a printed command, quoted when it holds a space or quote.
function ConvertTo-FolderArgument {
    param([string]$Folder)
    if ($Folder -match "[\s'`"]") { return "'$($Folder.Replace("'", "''"))'" }
    return $Folder
}
