#Requires -Version 7.0

<#
.SYNOPSIS
    Guards every reference a workflow, an agent document (AGENTS.md, CONTEXT.md, TEMPLATE.md,
    the skills), the README or the orchestrator guide makes: each script, path and orchestrator
    function it names exists.

.DESCRIPTION
    A stale reference fails silently: a workflow step calls a script that moved, or a document
    sends an agent to a file that is gone. Three rules:

    script    script paths named in a workflow exist.
    path      paths in backticks or a link target exist, in AGENTS.md, TEMPLATE.md, CONTEXT.md,
              README.md, the orchestrator guide and the skills. Only text that starts at a known
              top-level folder and holds nothing but path characters counts as a path.
    function  Verb-Noun names in backticks are defined in .github/orchestrator/, in AGENTS.md,
              the README.md files under tests/ and the skills.

    Exits 0 when every reference resolves; exits 1 with one line per missing target.

.EXAMPLE
    pwsh .github/checks/check-references.ps1
#>

$ErrorActionPreference = 'Stop'

$RepoRoot = (Resolve-Path "$PSScriptRoot/../..").ProviderPath

function Get-RelativePath([string]$FullName) {
    [IO.Path]::GetRelativePath($RepoRoot, $FullName).Replace('\', '/')
}

# EXAMPLES.md is left out: a worked example describes a fictional feature.
$skillDocs = @(
    Get-ChildItem -Path (Join-Path $RepoRoot '.agents/skills') -Filter '*.md' -File -Recurse -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ne 'EXAMPLES.md' }
)

function Get-Docs([string[]]$RelativePaths) {
    foreach ($rel in $RelativePaths) {
        Get-Item -Path (Join-Path $RepoRoot $rel) -ErrorAction SilentlyContinue
    }
}

$failures = [System.Collections.Generic.List[object]]::new()
$checked  = @{ script = 0; path = 0; function = 0 }

function Add-Failure([string]$Source, [string]$Kind, [string]$Target) {
    $failures.Add([pscustomobject]@{ Source = $Source; Kind = $Kind; Target = $Target })
}

# ── Rule 1: script paths in the workflows ─────────────────────────────────────

$scriptSources = @(
    Get-ChildItem -Path (Join-Path $RepoRoot '.github/workflows') -Filter '*.yml' -File -ErrorAction SilentlyContinue
) | Where-Object { $_ }

$scriptShape = '(?:\.github|src)[/\w\-\.]+\.(?:ps1|psd1|psm1|py)'
$seenScripts = @{}

foreach ($file in $scriptSources) {
    $source  = Get-RelativePath $file.FullName
    $content = Get-Content -Path $file.FullName -Raw
    if (-not $content) { continue }
    foreach ($m in [regex]::Matches($content, $scriptShape)) {
        $path = $m.Value.Replace('\', '/')
        if ($seenScripts.ContainsKey($path)) { continue }
        $seenScripts[$path] = $true
        $checked.script++
        if (-not (Test-Path -Path (Join-Path $RepoRoot $path))) {
            Add-Failure $source 'script' $path
        }
    }
}

# ── Rule 2: repo-relative paths cited in agent documents, the README and the guide ─

$pathSources = @(
    Get-Docs @('AGENTS.md', 'TEMPLATE.md', 'CONTEXT.md', 'README.md', '.github/orchestrator/README.md')
    $skillDocs
) | Where-Object { $_ }

$citationPatterns = @(
    '`([^`\r\n]+)`'
    '\]\(([^)\r\n]+)\)'
)

# `.claude` is left out: it is a machine's local settings folder.
$pathShape = '^(src|tests|docs|\.github|\.agents|\.devcontainer)/[\w\-./]*$'

# A naming template spelled with letters, such as `docs/adr/ADR-NNN-kebab-title.md`.
$placeholderShape = 'NNN'

foreach ($doc in $pathSources) {
    $source  = Get-RelativePath $doc.FullName
    $content = Get-Content -Path $doc.FullName -Raw
    if (-not $content) { continue }

    $seen = @{}
    foreach ($pattern in $citationPatterns) {
        foreach ($m in [regex]::Matches($content, $pattern)) {
            $candidate = $m.Groups[1].Value.Trim()
            if ($candidate -notmatch $pathShape) { continue }
            if ($candidate -match $placeholderShape) { continue }
            if ($seen.ContainsKey($candidate)) { continue }
            $seen[$candidate] = $true
            $checked.path++
            if (-not (Test-Path -Path (Join-Path $RepoRoot $candidate))) {
                Add-Failure $source 'path' $candidate
            }
        }
    }
}

# ── Rule 3: orchestrator function names cited in agent documents ──────────────

$orchestratorDir   = Join-Path $RepoRoot '.github/orchestrator'
$orchestratorFiles = @(
    Get-ChildItem -Path $orchestratorDir -Filter '*.psm1' -File -ErrorAction SilentlyContinue
    Get-ChildItem -Path $orchestratorDir -Filter '*.ps1'  -File -Recurse -ErrorAction SilentlyContinue
)
$knownFunctions = @{}
foreach ($file in $orchestratorFiles) {
    $content = Get-Content $file.FullName -Raw
    foreach ($m in [regex]::Matches($content, '(?m)^\s*function\s+([A-Z][a-z]+-[A-Z][\w-]*)')) {
        $knownFunctions[$m.Groups[1].Value] = $true
    }
}

# CONTEXT.md and TEMPLATE.md are left out: they cite core cmdlets such as Import-Module.
$functionSources = @(
    Get-Docs @('AGENTS.md')
    Get-ChildItem -Path (Join-Path $RepoRoot 'tests') -Filter 'README.md' -File -Recurse -ErrorAction SilentlyContinue
    $skillDocs
) | Where-Object { $_ }

$verbNounShape = '^[A-Z][a-z]+-[A-Z][\w-]*$'

foreach ($doc in $functionSources) {
    $source  = Get-RelativePath $doc.FullName
    $content = Get-Content -Path $doc.FullName -Raw
    if (-not $content) { continue }

    $seen = @{}
    foreach ($m in [regex]::Matches($content, '`([^`\r\n]+)`')) {
        $token = $m.Groups[1].Value.Trim()
        if ($token -cnotmatch $verbNounShape) { continue }
        if ($seen.ContainsKey($token)) { continue }
        $seen[$token] = $true
        $checked.function++
        if (-not $knownFunctions.ContainsKey($token)) {
            Add-Failure $source 'function' $token
        }
    }
}

# ── Result ────────────────────────────────────────────────────────────────────

$fixFor = @{
    script   = 'fix the path in the workflow, or restore the script'
    path     = 'fix the path in the document (or the Module Map row that should list it), or restore the file'
    function = 'name the current orchestrator function in the document, or define the function in .github/orchestrator/'
}

foreach ($f in $failures) {
    Write-Host "❌ $($f.Source): $($f.Kind) does not exist — $($f.Target) — $($fixFor[$f.Kind])." -ForegroundColor Red
}

$total = $checked.script + $checked.path + $checked.function
if ($failures.Count -gt 0) {
    Write-Host ''
    $sourceCount = ($failures | Select-Object -ExpandProperty Source -Unique).Count
    Write-Host "❌ $($failures.Count) of $total reference(s) point at nothing, across $sourceCount source(s)." -ForegroundColor Red
    exit 1
}

Write-Host "✅ All $total reference(s) resolve: $($checked.script) script(s), $($checked.path) path(s), $($checked.function) function(s)." -ForegroundColor Green
exit 0
