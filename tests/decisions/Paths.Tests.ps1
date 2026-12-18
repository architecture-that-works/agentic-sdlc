#Requires -Version 7.0
<#
    Decision table — what happens to a path the agent changes: merged without the owner
    (inside WritablePaths, outside GovernancePaths), held for the owner (a governance
    file, or a proposal outside WritablePaths), or never staged (the secrets denylist).
    One row per path; each row calls the decision, Get-PathClass, in the module's scope
    on the path, and asserts what it is. The Build journey carries each outcome end to
    end: the label, the hold comment, the denylist comment, and what reached the default
    branch.

    The paths lists are written once, in lib/Config.ps1 ($OrchestratorConfig); the rows
    assert outcomes, never the lists.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')

    # What -Path is, as Get-PathClass decides it: its Governance, Proposal and Denied flags.
    function Get-PathOutcome {
        param([Parameter(Mandatory)][string]$Path)
        return InModuleScope Orchestrator -Parameters @{ Path = $Path } { param($Path) Get-PathClass -Path $Path }
    }
}

Describe 'Decision: a changed path' {
    It '<Path> is <Outcome>' -ForEach @(
        @{ Path = 'src/greeting.py';                         Outcome = 'merged' }
        @{ Path = 'tests/app/test_greeting.py';              Outcome = 'merged' }
        @{ Path = 'docs/guide/journeys.md';                  Outcome = 'merged' }
        @{ Path = 'pyproject.toml';                          Outcome = 'merged' }
        @{ Path = 'docs/secrets-management.md';              Outcome = 'merged' }
        @{ Path = 'CONTEXT.md';                              Outcome = 'held as a governance file' }
        @{ Path = 'TEMPLATE.md';                             Outcome = 'held as both' }
        @{ Path = 'docs/adr/ADR-002-secrets-management.md';  Outcome = 'held as a governance file' }
        @{ Path = '.agents/skills/plan/SKILL.md';            Outcome = 'held as a governance file' }
        @{ Path = 'README.md';                               Outcome = 'held as a proposal' }
        @{ Path = 'Dockerfile';                              Outcome = 'held as a proposal' }
        @{ Path = '.github/workflows/ci.yml';                Outcome = 'held as both' }
        @{ Path = '.github/orchestrator/lib/Config.ps1';     Outcome = 'held as both' }
        @{ Path = '.github/allowed-web-domains.txt';         Outcome = 'held as both' }
        @{ Path = '.env';                                    Outcome = 'never staged' }
        @{ Path = 'config/deploy.key';                       Outcome = 'never staged' }
        @{ Path = 'certs/site.pem';                          Outcome = 'never staged' }
        @{ Path = 'certs/site.pfx';                          Outcome = 'never staged' }
        @{ Path = 'config/secrets.json';                     Outcome = 'never staged' }
        @{ Path = 'config/db_credentials.json';              Outcome = 'never staged' }
    ) {
        $expected = @{
            'merged'                    = @{ Governance = $false; Proposal = $false; Denied = $false }
            'held as a governance file' = @{ Governance = $true;  Proposal = $false; Denied = $false }
            'held as a proposal'        = @{ Governance = $false; Proposal = $true;  Denied = $false }
            'held as both'              = @{ Governance = $true;  Proposal = $true;  Denied = $false }
        }[$Outcome]

        $class = Get-PathOutcome -Path $Path

        $because = "Get-PathClass said $($class | ConvertTo-Json -Compress)"
        if ($Outcome -eq 'never staged') {
            # Never staged, so what ship would make of it does not arise.
            $class.Denied | Should -BeTrue -Because $because
        } else {
            foreach ($flag in 'Governance', 'Proposal', 'Denied') {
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
