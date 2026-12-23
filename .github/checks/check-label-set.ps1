#Requires -Version 7.0
<#
.SYNOPSIS
    Guards the closed label set: no template-owned skill, workflow or script names a label
    outside the state labels.

.DESCRIPTION
    The label set is the state-label table, $StateLabels in .github/orchestrator/lib/Config.ps1,
    read through Get-StateLabelTable and nowhere else; a new label is a change to that table,
    held at human:approval. GitHub creates a missing label the moment a name is applied, so
    a skill step or a script that applies any other name adds a label with no check (#642).

    A label is named by:
      flag        the value of a gh label flag (--label, --add-label, --remove-label),
                  quoted or bare, a comma list split into its names
      qualifier   the label: search qualifier, quoted or bare, a comma list split
      comparison  a workflow expression that compares a label name with a string literal
                  (label.name == '...' or != '...', either side; contains(... labels.*.name, '...'))

    A value that is not a literal is skipped: a $variable (and ${{ ... }}), a
    (subexpression), a <placeholder>. Full-line comments and comment blocks of a
    PowerShell script, and comment lines of a workflow, are skipped.

    Reads only the template-owned files — the list in .github/orchestrator/update.ps1, read
    as data through TemplateRecord.ps1 — that are a skill file (any file under
    .agents/skills/), a workflow (.github/workflows/*.yml) or a PowerShell script (*.ps1,
    *.psm1). A file the project added, anything under tests/, and .github/dependabot.yml
    (Dependabot keeps its own labels) are never read.

    Exits 0 when no such file names a label outside the set; exits 1 with one
    file:line line per label it names.

.EXAMPLE
    pwsh -NoProfile -File .github/checks/check-label-set.ps1
#>

$ErrorActionPreference = 'Stop'

# The label set comes from the orchestrator module, imported only when it is not loaded yet.
if (-not (Get-Module Orchestrator)) { Import-Module "$PSScriptRoot/../orchestrator/Orchestrator.psd1" }

$RepoRoot = (Resolve-Path "$PSScriptRoot/../..").ProviderPath

# The owned-list parser: Read-TemplateOwnedPaths, Test-TemplateOwnedPath.
. (Join-Path $RepoRoot '.github/orchestrator/TemplateRecord.ps1')

$updatePath = Join-Path $RepoRoot '.github/orchestrator/update.ps1'
if (-not (Test-Path -LiteralPath $updatePath -PathType Leaf)) {
    Write-Host "❌ .github/orchestrator/update.ps1 not found — the template-owned list is read from it." -ForegroundColor Red
    exit 1
}
$owned = @(Read-TemplateOwnedPaths -Text (Get-Content -LiteralPath $updatePath -Raw) -Ref 'working tree')
$set   = @(Get-StateLabelTable | ForEach-Object { $_.Name })

# The files to read: tracked or new (not ignored), template-owned, and of a scanned kind.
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

# Each form that names a label; the capture v holds the value as written.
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
