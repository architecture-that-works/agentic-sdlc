#Requires -Version 7.0
<#
    Decision table — what happens to a path the agent changes: merged without the owner
    (inside WritablePaths, outside GovernancePaths), held for the owner (a governance
    file, or a proposal outside WritablePaths), never staged (the secrets denylist), or
    reverted (the retired ISSUES.md, never an implement run's stand-in for follow-ups).
    One row per class of path and per boundary, named in the row (an exact name or a glob
    of a list, a near-miss of the denylist); each row calls the decision, Get-PathClass,
    in the module's scope on one path of its class, and asserts what it is. The Build
    journey carries each outcome end to end: the label, the hold comment, the denylist
    comment, and what reached the default branch.

    The paths lists are written once, in lib/Config.ps1 ($OrchestratorConfig); the rows
    assert outcomes, never the lists.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')

    # What -Path is, as Get-PathClass decides it: its Governance, Proposal, Denied and Backlog flags.
    function Get-PathOutcome {
        param([Parameter(Mandatory)][string]$Path)
        return InModuleScope Orchestrator -Parameters @{ Path = $Path } { param($Path) Get-PathClass -Path $Path }
    }
}

Describe 'Decision: a changed path' {
    It '<Class> (<Path>) is <Outcome>' -ForEach @(
        @{ Class = 'a path under a writable folder';                      Path = 'src/greeting.py';                         Outcome = 'merged' }
        @{ Class = 'a writable file by name';                             Path = 'pyproject.toml';                          Outcome = 'merged' }
        @{ Class = 'a markdown file whose name holds a denylist word';    Path = 'docs/secrets-management.md';              Outcome = 'merged' }
        @{ Class = 'a writable governance file by name';                  Path = 'CONTEXT.md';                              Outcome = 'held as a governance file' }
        @{ Class = 'a governance folder inside a writable folder';        Path = 'docs/adr/ADR-002-secrets-management.md';  Outcome = 'held as a governance file' }
        @{ Class = 'a path outside every list';                           Path = 'README.md';                               Outcome = 'held as a proposal' }
        @{ Class = 'a governance file by name outside the writable paths'; Path = 'TEMPLATE.md';                            Outcome = 'held as both' }
        @{ Class = 'a path nested under a governance folder outside the writable paths'; Path = '.github/orchestrator/lib/Config.ps1'; Outcome = 'held as both' }
        @{ Class = 'the accepted-advisories list, a governance file outside the writable paths'; Path = '.github/audit-accepted.txt'; Outcome = 'held as both' }
        @{ Class = 'a denylisted name';                                   Path = '.env';                                    Outcome = 'never staged' }
        @{ Class = 'a key or certificate extension';                      Path = 'config/deploy.key';                       Outcome = 'never staged' }
        @{ Class = 'a name holding a denylist word, not markdown';        Path = 'config/secrets.json';                     Outcome = 'never staged' }
        @{ Class = 'the retired backlog file';                            Path = 'ISSUES.md';                               Outcome = 'reverted' }
        @{ Class = 'a backlog file below the root';                       Path = 'docs/ISSUES.md';                          Outcome = 'merged' }
    ) {
        $expected = @{
            'merged'                    = @{ Governance = $false; Proposal = $false; Denied = $false; Backlog = $false }
            'held as a governance file' = @{ Governance = $true;  Proposal = $false; Denied = $false; Backlog = $false }
            'held as a proposal'        = @{ Governance = $false; Proposal = $true;  Denied = $false; Backlog = $false }
            'held as both'              = @{ Governance = $true;  Proposal = $true;  Denied = $false; Backlog = $false }
        }[$Outcome]

        $class = Get-PathOutcome -Path $Path

        $because = "Get-PathClass said $($class | ConvertTo-Json -Compress)"
        if ($Outcome -eq 'never staged') {
            # Never staged, so what ship would make of it does not arise.
            $class.Denied | Should -BeTrue -Because $because
        } elseif ($Outcome -eq 'reverted') {
            # Reverted before staging, so what ship would make of it does not arise either.
            $class.Backlog | Should -BeTrue -Because $because
        } else {
            foreach ($flag in 'Governance', 'Proposal', 'Denied', 'Backlog') {
                $class.$flag | Should -Be $expected[$flag] -Because "$flag — $because"
            }
        }
    }

    It 'holds every path as a proposal when the allowlist is empty' {
        $saved = Get-OrchestratorSetting -Name WritablePaths
        try {
            Set-OrchestratorSetting -Name WritablePaths -Value @()
            foreach ($path in 'docs/decisions.md', 'src/greeting.py', 'pyproject.toml') {
                (Get-PathOutcome -Path $path).Proposal | Should -BeTrue -Because "$path is outside an empty allowlist"
            }
        } finally {
            Set-OrchestratorSetting -Name WritablePaths -Value $saved
        }
    }
}
