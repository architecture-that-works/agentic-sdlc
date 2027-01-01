#Requires -Version 7.0
<#
.SYNOPSIS
    Start the orchestrator by hand — the one script a person runs for it.

.DESCRIPTION
    GitHub starts the orchestrator through orchestrator.yml, on issue events and every hour. This
    script starts the same runs from a terminal, in four modes named for what they start:

      refine     refine → architect → plan. With -Issue N, that one issue. Without an
                 issue (or -Issue 0), every open issue with no agent:* label, one after
                 the other, and a summary of how many came out ready (agent:backlog) and
                 how many wait on the owner (human:decision). orchestrator.yml's backfill runs
                 this mode with no issue.
      implement  implement → review → ship, in this terminal. With -Issue N, that one
                 issue. Without, a picker of the open issues an implement run may start
                 from — the labels whose StartsRun is 'implement' in $StateLabels
                 (lib/Config.ps1), read through Get-RunStartLabels. The orchestrator checks
                 the start rule again at its door.
      retry      -Issue N is required. Starts a new round of attempts on the issue from
                 where it got to (Restart-Issue), as an owner's comment on an
                 agent:failed issue does.
      reconcile  re-enters every agent-held state nothing has worked on for longer than
                 the grace period (Invoke-Reconciliation), as orchestrator.yml does every hour.
                 -WhatIf reports the verdict for every issue and changes nothing.

    It takes the repository from Get-OrchestratorContext — the current folder's, where the
    stages do their git work, unless GITHUB_REPOSITORY names it — and its board and the App's
    slug from that repository's Actions variables, read on your own `gh` login
    (Select-HandRunSettings; on GitHub Actions the workflow passes them instead). When they
    cannot be read it stops before any mode starts. It sets no label itself: the orchestrator
    sets every state label.

    The cloud backfill — refine every open issue with no agent:* label, on GitHub —
    is one command: gh workflow run orchestrator.yml --field stage=refine --field issue_number=0

.PARAMETER Mode
    refine | implement | retry | reconcile.

.PARAMETER Issue
    The issue to run on. Optional for refine and implement, required for retry, not
    used by reconcile.

.PARAMETER WhatIf
    reconcile only: report the verdicts and change nothing.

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
# A target folder an earlier Command left in this session is not this one's: the stages work
# in the current folder, and the module fixes its repository when it is imported.
if ($env:KANBAN_TARGET_FOLDER) {
    Remove-Item -LiteralPath 'Env:KANBAN_TARGET_FOLDER'
    Remove-Module Orchestrator -ErrorAction SilentlyContinue
}
if (-not (Get-Module Orchestrator)) { Import-Module "$PSScriptRoot\Orchestrator.psd1" }
$KanbanRepo = (Get-OrchestratorContext).Repo

# Run by hand, the board and the App's slug come from the repository's Actions variables, and
# from nowhere else: a name without a value is cleared, whatever this terminal held.
if (-not $env:GITHUB_ACTIONS) {
    $settings = Select-HandRunSettings -Variables (Get-RepositoryVariables -Repo $KanbanRepo)
    foreach ($name in $settings.Unset) { [Environment]::SetEnvironmentVariable($name, $null) }
    foreach ($name in $settings.Values.Keys) { [Environment]::SetEnvironmentVariable($name, $settings.Values[$name]) }
}

# The open issues, with their labels — one read; a failed read stops, never counts as none.
function Get-OpenIssues {
    $raw = gh issue list --repo $KanbanRepo --state open --json number,title,labels --limit 200 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Failed to read open issues (gh exited $LASTEXITCODE):`n$raw" }
    return @($raw | ConvertFrom-Json | Sort-Object number)
}

# Pure: the issues that carry no agent:* label — the ones a refine pass has never touched.
function Select-UnlabelledIssues {
    param([object[]]$Issues = @())
    return @($Issues | Where-Object { -not (@($_.labels.name) | Where-Object { $_ -like 'agent:*' }) })
}

# Pure: a refine pass's tally from each issue's result (true: granted agent:backlog), and
# its Ending — 'held' when any issue waits on the owner's decisions, else 'granted'.
function Get-RefinePassTally {
    param([bool[]]$Results = @())
    $granted = @($Results | Where-Object { $_ }).Count
    $held    = $Results.Count - $granted
    return [pscustomobject]@{ Granted = $granted; Held = $held; Ending = $(if ($held -gt 0) { 'held' } else { 'granted' }) }
}

# Pure: the picker's rows — each issue that carries one of -StartLabels, in -Issues order,
# with the first of -StartLabels it carries.
function Select-StartableIssues {
    param([object[]]$Issues = @(), [string[]]$StartLabels = @())
    foreach ($item in $Issues) {
        $names = @($item.labels.name)
        $label = @($StartLabels | Where-Object { $names -contains $_ })
        if ($label.Count -gt 0) { [pscustomobject]@{ Number = $item.number; Title = $item.title; Label = $label[0] } }
    }
}

# Pure: the issue number the picker's raw answer picks from -Numbers (1-based), or $null
# when the answer is not a number from 1 to the count.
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
        $unaligned = @(Select-UnlabelledIssues -Issues @(Get-OpenIssues))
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
