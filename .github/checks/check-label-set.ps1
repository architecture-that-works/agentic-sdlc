#Requires -Version 7.0

<#
.SYNOPSIS
    Guards the closed label set: no template-owned skill, workflow or script names a label
    outside the state labels.

.DESCRIPTION
    The label set is $StateLabels in .github/orchestrator/lib/Config.ps1. GitHub creates a
    missing label the moment a name is applied, so a script that applies another name adds a
    label with no check (#642).

    A label is named by a gh label flag, by the label: search qualifier, or by a workflow
    expression that compares a label name. Variables, placeholders and comments are skipped.
    Only template-owned skill files, workflows and PowerShell scripts are read.

    Exits 0 when no such file names a label outside the set; exits 1 with one file:line line
    per label it names.

.EXAMPLE
    pwsh -NoProfile -File .github/checks/check-label-set.ps1
#>

$ErrorActionPreference = 'Stop'

if (-not (Get-Module Orchestrator)) { Import-Module "$PSScriptRoot/../orchestrator/Orchestrator.psd1" }

$RepoRoot = (Resolve-Path "$PSScriptRoot/../..").ProviderPath

. (Join-Path $RepoRoot '.github/orchestrator/TemplateRecord.ps1')

$updatePath = Join-Path $RepoRoot '.github/orchestrator/update.ps1'
if (-not (Test-Path -LiteralPath $updatePath -PathType Leaf)) {
    Write-Host "❌ .github/orchestrator/update.ps1 not found — the template-owned list is read from it." -ForegroundColor Red
    exit 1
}
$owned = @(Read-TemplateOwnedPaths -Text (Get-Content -LiteralPath $updatePath -Raw) -Ref 'working tree')
$set   = @(Get-StateLabelTable | ForEach-Object { $_.Name })

# A new file that is not yet tracked is read too.
$listed = @(& git -C $RepoRoot ls-files --cached --others --exclude-standard 2>$null)
if ($LASTEXITCODE -ne 0) {
    $listed = @(Get-ChildItem -LiteralPath $RepoRoot -Recurse -File -Force |
            ForEach-Object { [IO.Path]::GetRelativePath($RepoRoot, $_.FullName).Replace('\', '/') } |
            Where-Object { -not $_.StartsWith('.git/') })
}
$files = @($listed | Sort-Object -Unique | Where-Object {
        $_ -and -not $_.StartsWith('tests/') -and $_ -ne '.github/dependabot.yml' -and
        (Test-TemplateOwnedPath -Path $_ -Owned $owned) -and
        ($_.StartsWith('.agents/skills/') -or $_ -match '^\.github/workflows/[^/]+\.ya?ml$' -or $_ -match '\.psm?1$') -and
        (Test-Path -LiteralPath (Join-Path $RepoRoot $_) -PathType Leaf)
    })

# The capture v holds the value as written.
$forms = @(
    '(?<![\w-])--(?:add-|remove-)?label(?:\s+|=)(?<v>"[^"]*"|''[^'']*''|[^\s"''`|;)]+)'
    '(?<![\w-])label:(?<v>"[^"]*"|[^\s"''`)\]]+)'
    'label\.name\s*[!=]=\s*''(?<v>[^'']*)'''
    '''(?<v>[^'']*)''\s*[!=]=\s*[\w.\[\]*]*label\.name\b'
    'labels\.\*\.name\s*,\s*''(?<v>[^'']*)'''
)

$failures = [System.Collections.Generic.List[string]]::new()
foreach ($rel in $files) {
    $isScript = $rel -match '\.psm?1$'
    $isYaml   = $rel -match '\.ya?ml$'
    $inBlock = $false
    $lines   = @(Get-Content -LiteralPath (Join-Path $RepoRoot $rel))
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($isScript) {
            if ($inBlock) { if ($line -match '#>') { $inBlock = $false }; continue }
            if ($line -match '^\s*<#') { if ($line -notmatch '#>') { $inBlock = $true }; continue }
        }
        if (($isScript -or $isYaml) -and $line -match '^\s*#') { continue }
        foreach ($form in $forms) {
            foreach ($m in [regex]::Matches($line, $form)) {
                $value = $m.Groups['v'].Value
                if ($value.Length -ge 2 -and $value[0] -in '"', "'" -and $value[-1] -eq $value[0]) { $value = $value.Substring(1, $value.Length - 2) }
                foreach ($name in @($value -split ',' | ForEach-Object { $_.Trim() })) {
                    if (-not $name -or $name[0] -in '$', '(', '<', '-', '{') { continue }
                    if ($name -cin $set) { continue }
                    $failures.Add("❌ ${rel}:$($i + 1): '$name' is not a state label in `$StateLabels — use a state label or a search, or add it to `$StateLabels (held at human:approval).")
                }
            }
        }
    }
}

foreach ($line in $failures) { Write-Host $line -ForegroundColor Red }
if ($failures.Count -gt 0) {
    Write-Host "❌ $($failures.Count) label(s) outside the state labels named in template-owned files." -ForegroundColor Red
    exit 1
}
Write-Host "✅ Every label named in $($files.Count) template-owned file(s) is a state label." -ForegroundColor Green
exit 0
