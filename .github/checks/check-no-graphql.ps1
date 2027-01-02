#Requires -Version 7.0

<#
.SYNOPSIS
    Guards the GraphQL budget: no script makes a GraphQL call where a REST call
    or the run context serves.

.DESCRIPTION
    GitHub limits GraphQL apart from REST, and every project the App is installed on shares
    that limit; once it ran out, an owner's answer was taken for no reply (#645). Six rules:

    repo view      the slug and default branch come from Get-OrchestratorContext. One fallback
                   in .github/orchestrator/lib/Config.ps1 may still use `gh repo view`.
    label write    labels change over REST, never with --add-label or --remove-label.
    issue view     an issue is read over REST, never with `gh issue view`.
    issue edit     an issue's body is written over REST, never with `gh issue edit`.
    issue comment  a comment is posted over REST, never with `gh issue comment`.
    pr comment     the same for `gh pr comment`.

    Projects v2 calls are not checked: REST cannot find an issue's card without its item id.

    Exits 0 when every rule holds; exits 1 with one line per violation.

.EXAMPLE
    pwsh .github/checks/check-no-graphql.ps1
#>

$ErrorActionPreference = 'Stop'

$RepoRoot = (Resolve-Path "$PSScriptRoot/../..").ProviderPath
$Fallback = '.github/orchestrator/lib/Config.ps1'

function Get-RelativePath([string]$FullName) {
    [IO.Path]::GetRelativePath($RepoRoot, $FullName).Replace('\', '/')
}

$sources = @(
    @{ Dir = '.github/orchestrator'; Include = @('*.ps1', '*.psm1') }
    @{ Dir = '.github/workflows';    Include = @('*.yml', '*.yaml') }
    @{ Dir = '.agents/skills';       Include = @('*.ps1') }
)
$files = @(foreach ($s in $sources) {
    $full = Join-Path $RepoRoot $s.Dir
    if (Test-Path -LiteralPath $full) { Get-ChildItem -LiteralPath $full -Recurse -File -Include $s.Include }
}) | Sort-Object FullName -Unique

$rules = @(
    @{ Name = 'repo view';   Pattern = 'gh\s+repo\s+view\b'
       Fix  = 'take the slug or default branch from Get-OrchestratorContext (.Repo, .DefaultBranch), or read the repository through gh api repos/<owner>/<repo>' }
    @{ Name = 'label write'; Pattern = '--(add|remove)-label\b'
       Fix  = 'change the label through gh api repos/<owner>/<repo>/issues/<n>/labels' }
    @{ Name = 'issue view';  Pattern = 'gh\s+issue\s+view\b'
       Fix  = 'read the issue through gh api repos/<owner>/<repo>/issues/<n> (Read-Issue), or its labels through .../labels' }
    @{ Name = 'issue edit';  Pattern = 'gh\s+issue\s+edit\b'
       Fix  = 'write the body through gh api --method PATCH repos/<owner>/<repo>/issues/<n> (Write-IssueBody)' }
    @{ Name = 'issue comment'; Pattern = 'gh\s+issue\s+comment\b'
       Fix  = 'post through gh api --method POST repos/<owner>/<repo>/issues/<n>/comments (Add-Comment)' }
    @{ Name = 'pr comment';  Pattern = 'gh\s+pr\s+comment\b'
       Fix  = 'post through gh api --method POST repos/<owner>/<repo>/issues/<pr>/comments (Add-Comment)' }
)

$failures = [System.Collections.Generic.List[string]]::new()
foreach ($f in $files) {
    $rel = Get-RelativePath $f.FullName
    $inBlock = $false
    $lines = @(Get-Content -LiteralPath $f.FullName)
    $i = 0
    while ($i -lt $lines.Count) {
        $line = $lines[$i]
        $n = $i + 1
        $i++
        if ($inBlock) { if ($line -match '#>') { $inBlock = $false }; continue }
        if ($line -match '^\s*<#') { if ($line -notmatch '#>') { $inBlock = $true }; continue }
        if ($line -match '^\s*#') { continue }
        # A call split with a backtick is read as one line, reported where it starts.
        while ($line -match '`\s*$' -and $i -lt $lines.Count) {
            $line = ($line -replace '`\s*$', ' ') + $lines[$i].TrimStart()
            $i++
        }
        foreach ($rule in $rules) {
            if ($line -notmatch $rule.Pattern) { continue }
            if ($rule.Name -eq 'repo view' -and $rel -eq $Fallback -and $line -match '2>\$null') { continue }
            $failures.Add("❌ ${rel}:${n}: $($rule.Name) is a GraphQL call — $($rule.Fix).")
        }
    }
}

foreach ($line in $failures) { Write-Host $line -ForegroundColor Red }
if ($failures.Count -gt 0) {
    Write-Host "❌ $($failures.Count) GraphQL call(s) where REST or the run context serves." -ForegroundColor Red
    exit 1
}
Write-Host "✅ No GraphQL call where REST serves, in $($files.Count) file(s)." -ForegroundColor Green
exit 0
