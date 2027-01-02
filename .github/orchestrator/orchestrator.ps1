#Requires -Version 7.0

<#
.SYNOPSIS
    Start the orchestrator by hand.

.DESCRIPTION
    Starts the same runs as GitHub does through orchestrator.yml, from a terminal, in four modes:

      refine     refine → architect → plan: one issue, or every open issue with no agent:* label.
      implement  implement → review → ship, in this terminal: one issue, or one you pick from a
                 list.
      retry      a new round of attempts on an issue, as your comment on a failed issue starts.
      reconcile  the hourly check: re-enters every issue a run stopped working on.

    It acts on the repository of the current folder, or the one GITHUB_REPOSITORY names, on your
    own `gh` login. It reads the board and the App's slug from that repository's Actions
    variables, and stops when it cannot.

    Exit codes: 0 when the mode ran, also when there was nothing to do; 1 when it stopped, with
    the reason. How an issue came out of its run is on the issue.

.PARAMETER Mode
    refine | implement | retry | reconcile.

.PARAMETER Issue
    The issue to run on: optional for refine and implement, required for retry.

.PARAMETER WhatIf
    reconcile only: show what it would do and change nothing.

.EXAMPLE
    pwsh -NoProfile -File .github/orchestrator/orchestrator.ps1 refine -Issue 87   # refine one issue
    pwsh -NoProfile -File .github/orchestrator/orchestrator.ps1 refine             # refine every issue with no agent:* label
    pwsh -NoProfile -File .github/orchestrator/orchestrator.ps1 implement          # pick an issue and build it here
    pwsh -NoProfile -File .github/orchestrator/orchestrator.ps1 implement -Issue 13
    pwsh -NoProfile -File .github/orchestrator/orchestrator.ps1 retry -Issue 25
    pwsh -NoProfile -File .github/orchestrator/orchestrator.ps1 reconcile -WhatIf
#>
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateSet('refine', 'implement', 'retry', 'reconcile')]
    [string]$Mode,
    [int]$Issue = 0,
    [switch]$WhatIf
)

$ErrorActionPreference = 'Stop'
# An earlier Command may have left its target folder in this session, and the module fixes its
# repository when it is imported.
if ($env:KANBAN_TARGET_FOLDER) {
    Remove-Item -LiteralPath 'Env:KANBAN_TARGET_FOLDER'
    Remove-Module Orchestrator -ErrorAction SilentlyContinue
}
if (-not (Get-Module Orchestrator)) { Import-Module "$PSScriptRoot\Orchestrator.psd1" }
$KanbanRepo = (Get-OrchestratorContext).Repo

# A name without a value is cleared, whatever this terminal held.
if (-not $env:GITHUB_ACTIONS) {
    $settings = Select-HandRunSettings -Variables (Get-RepositoryVariables -Repo $KanbanRepo)
    foreach ($name in $settings.Unset) { [Environment]::SetEnvironmentVariable($name, $null) }
    foreach ($name in $settings.Values.Keys) { [Environment]::SetEnvironmentVariable($name, $settings.Values[$name]) }
}

# A failed read stops the run: it never counts as no issues.
function Get-OpenIssues {
    $raw = gh issue list --repo $KanbanRepo --state open --json number,title,labels --limit 200 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Failed to read open issues (gh exited $LASTEXITCODE):`n$raw" }
    return @($raw | ConvertFrom-Json | Sort-Object number)
}

function Get-RefinePassTally {
    param([bool[]]$Results = @())
    $granted = @($Results | Where-Object { $_ }).Count
    $held    = $Results.Count - $granted
    return [pscustomobject]@{ Granted = $granted; Held = $held; Ending = $(if ($held -gt 0) { 'held' } else { 'granted' }) }
}

function Select-StartableIssues {
    param([object[]]$Issues = @(), [string[]]$StartLabels = @())
    foreach ($item in $Issues) {
        $names = @($item.labels.name)
        $label = @($StartLabels | Where-Object { $names -contains $_ })
        if ($label.Count -gt 0) { [pscustomobject]@{ Number = $item.number; Title = $item.title; Label = $label[0] } }
    }
}

function Resolve-PickerChoice {
    param([AllowEmptyString()][string]$Raw = '', [int[]]$Numbers = @())
    $idx = 0
    if (-not [int]::TryParse($Raw, [ref]$idx) -or $idx -lt 1 -or $idx -gt $Numbers.Count) { return $null }
    return $Numbers[$idx - 1]
}

switch ($Mode) {
    'refine' {
        if ($Issue -gt 0) {
            $null = Invoke-Orchestration -From refine -IssueNumber $Issue
            exit 0
        }
        $unaligned = @(Get-OpenIssues | Where-Object { -not (@($_.labels.name) | Where-Object { $_ -like 'agent:*' }) })
        if ($unaligned.Count -eq 0) {
            Write-Log "No open issue without an agent:* label — nothing to refine." -Color Yellow
            exit 0
        }
        Write-Host ""
        Write-Host "  Refining $($unaligned.Count) issue(s) with no agent:* label — $KanbanRepo" -ForegroundColor Cyan
        Write-Host "  $('─' * 60)" -ForegroundColor DarkGray
        $results = @(foreach ($item in $unaligned) { [bool](Invoke-Orchestration -From refine -IssueNumber $item.number) })
        $tally   = Get-RefinePassTally -Results $results
        Write-Host ""
        Write-Log "✅ Refine pass complete — $($tally.Granted) granted agent:backlog, $($tally.Held) held for decisions." -Color Green
        if ($tally.Ending -eq 'held') {
            Write-Log "   Answer the questions on the human:decision issue(s) with a comment." -Color DarkGray
        }
    }

    'implement' {
        if ($Issue -le 0) {
            $startLabels = @(Get-RunStartLabels -Run implement)
            $startable   = @(Select-StartableIssues -Issues @(Get-OpenIssues) -StartLabels $startLabels)
            if ($startable.Count -eq 0) {
                Write-Log "No open issue an implement run may start from ($($startLabels -join ', '))." -Color Yellow
                exit 0
            }
            Write-Host ""
            Write-Host "  Ready to implement — $KanbanRepo" -ForegroundColor Cyan
            Write-Host "  $('─' * 60)" -ForegroundColor DarkGray
            for ($i = 0; $i -lt $startable.Count; $i++) {
                $row = $startable[$i]
                Write-Host ("  {0,2}. #{1,-4} [{2}] {3}" -f ($i + 1), $row.Number, $row.Label, $row.Title)
            }
            Write-Host ""
            $raw    = Read-Host "  Pick a number (1-$($startable.Count))"
            $picked = Resolve-PickerChoice -Raw "$raw" -Numbers @($startable.Number)
            if ($null -eq $picked) {
                throw "Invalid selection '$raw' — pick a number from 1 to $($startable.Count)."
            }
            $Issue = $picked
        }
        Write-Host ""
        Write-Host "  Issue   : https://github.com/$KanbanRepo/issues/$Issue" -ForegroundColor Cyan
        Write-Host "  Runs    : implement → review → ship, in this terminal" -ForegroundColor Green
        Write-Host ""
        $null = Invoke-Orchestration -From implement -IssueNumber $Issue
    }

    'retry' {
        if ($Issue -le 0) { throw "-Issue is required. Usage: pwsh -NoProfile -File .github/orchestrator/orchestrator.ps1 retry -Issue N" }
        Write-Log "▶ Retry — resuming issue #$Issue" -Color Cyan
        $stage = Restart-Issue -IssueNumber $Issue -Reason 'retry requested'
        if (-not $stage) { throw "Could not resume issue #$Issue — see the warning above." }
        Write-Log "✅ Issue #$Issue re-entered at $stage." -Color Green
    }

    'reconcile' {
        $null = Invoke-Reconciliation -WhatIf:$WhatIf
    }
}
