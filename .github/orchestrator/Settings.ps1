#Requires -Version 7.0
<#
    Settings.ps1 — the one reader and writer of a repository's settings file (.env).

    Not a Command: a Library beside the Commands, dot-sourced at the top of every
    Command a person runs, before it imports the orchestrator. Import-Settings, the edge,
    copies each `KEY=value` line of <Root>/.env into the process environment, where the
    orchestrator reads its board settings when it uses them; ConvertFrom-SettingsLines,
    the pure decision it calls, reads the lines. Set-EnvVar, the edge, writes one
    `KEY=value` line into a .env file (setup writes the board's ids; start writes the
    board for a new project); Update-EnvLines, the pure decision it calls, sets the line.
    Importing the orchestrator module reads no file; a workflow passes the same
    settings as repository variables, and a test states them in the process
    environment.

    No top-level param(): dot-sourcing runs it in the caller's scope.
#>

# Pure: the settings a .env file's lines hold, in file order, as Key/Value records: `#`
# lines skipped, a line that is not `KEY=value` ignored, surrounding quotes dropped. A key
# given twice gives two records; the later one wins when they are applied.
function ConvertFrom-SettingsLines {
    param([string[]]$Lines = @())
    foreach ($line in $Lines) {
        if ($line -match '^\s*#') { continue }
        if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.+?)\s*$') {
            [pscustomobject]@{ Key = $Matches[1]; Value = $Matches[2].Trim('"').Trim("'") }
        }
    }
}

# Reads <Root>/.env into the process environment: one `KEY=value` line per setting
# (ConvertFrom-SettingsLines). A value in the file replaces the one the process has.
# -Root is the repository root (default: the one this file is in). A missing file is no
# error — the settings may come from the environment — unless -Required, which stops the
# run and names where the file should be.
function Import-Settings {
    param([string]$Root = '', [switch]$Required)
    if (-not $Root) { $Root = Join-Path $PSScriptRoot '../..' }
    $path = Join-Path $Root '.env'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        if ($Required) { throw ".env not found at $([System.IO.Path]::GetFullPath($path)) — copy .env.example to .env and run setup again." }
        return
    }
    foreach ($setting in @(ConvertFrom-SettingsLines -Lines @(Get-Content -LiteralPath $path))) {
        [System.Environment]::SetEnvironmentVariable($setting.Key, $setting.Value, 'Process')
    }
}

# Pure: a .env file's lines with KEY set to VALUE — the line that sets KEY replaced, or one
# appended when no line sets it.
function Update-EnvLines {
    param([string[]]$Lines = @(), [string]$Key, [string]$Value)
    $found  = $false
    $result = @(foreach ($line in $Lines) {
        if ($line -match "^\s*$([regex]::Escape($Key))\s*=") {
            "$Key=$Value"
            $found = $true
        } else {
            $line
        }
    })
    if (-not $found) { $result += "$Key=$Value" }
    return $result
}

function Set-EnvVar([string]$Path, [string]$Key, [string]$Value) {
    $lines = if (Test-Path $Path) { @(Get-Content $Path) } else { @() }
    Update-EnvLines -Lines $lines -Key $Key -Value $Value | Out-File $Path -Encoding utf8
}
