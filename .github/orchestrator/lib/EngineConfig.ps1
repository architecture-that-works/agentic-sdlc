#Requires -Version 7.0
<#
    EngineConfig.ps1 — the engine settings table for the orchestrator module.

    Defines $EngineConfig — the settings that reach a model through the one engine
    function, Invoke-EngineTask (engines/): the engine, its models per tier and each
    task's tier (read through Get-TaskModel, lib/Config.ps1), the attempts of an engine
    call, the approved documentation sites and refine's questioning budget. Every other
    orchestrator setting is in $OrchestratorConfig (lib/Config.ps1). Nothing overrides
    a key: to change a setting, edit it here.

    This file is the shared eval trigger: a pull request that changes it runs every
    stage eval (PATHS_SHARED in .github/workflows/ci.yml, tests/evals/README.md), so
    only a setting an eval reads belongs here.

    Reads the project-owned list of approved documentation sites
    (.github/allowed-web-domains.txt, Read-AllowedWebDomains) behind the
    AllowedWebDomains setting, when the module is imported. Loaded before
    lib/Config.ps1 by Orchestrator.psm1.
#>

# ── Approved documentation sites ──────────────────────────────────────────────
# The hosts in the project-owned list file -Path (.github/allowed-web-domains.txt), in
# file order: one bare host per line, surrounding whitespace trimmed, blank lines and
# `#` comment lines ignored. A file with no host approves no site (@()); a missing
# file is a setup error and stops the import, naming the path.
function Read-AllowedWebDomains {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Read-AllowedWebDomains: the list of approved documentation sites is missing at '$Path' — restore it (one host per line; an empty file approves no site)."
    }
    return @(Get-AllowedWebDomainHosts -Lines @(Get-Content -LiteralPath $Path))
}

# The hosts the lines of the list name (a decision): each line trimmed, blank lines and
# `#` comment lines dropped, in file order.
function Get-AllowedWebDomainHosts {
    param([string[]]$Lines)
    return @($Lines | ForEach-Object { "$_".Trim() } |
        Where-Object { $_ -and -not $_.StartsWith('#') })
}

# ── Engine settings table ─────────────────────────────────────────────────────
# Every engine setting, with its one value. Code reads $EngineConfig.<Key> where it
# uses the setting; no environment variable, module copy or parameter replaces a key.
$EngineConfig = @{
    # ── Models ────────────────────────────────────────────────────────────────
    # Every model call is a named task. TaskTiers gives each task a tier, a class
    # of work; each Engines row gives that engine's model for each tier. The tiers
    # are the same for every engine:
    #
    #   routine   mechanical, one-shot text in a fixed format
    #   standard  bounded work against a clear specification
    #   complex   judgement on open or wide work: questions, design, trade-offs, a verdict
    #
    # Changing a model is one line in Engines; moving a task to another tier is one
    # line in TaskTiers. Get-TaskModel reads both and stops the run, naming the key
    # to fill, when a value is missing — it never falls back to a default model.

    # The engine this orchestrator runs on. The only thing that chooses it: the module
    # loads the adapter in engines/ of the same name (claude → engines/Claude.ps1) and
    # stops at import when there is none.
    Engine = 'claude'

    # One row per engine: its model for each tier.
    # Model IDs — Source: Anthropic models overview, checked 2026-12-28.
    # Opus 5.6 is a Covered Model that needs Anthropic's 30-day data retention, so an organization with a zero-data-retention agreement must check its access first: https://platform.claude.com/docs/en/manage-claude/api-and-data-retention#model-specific-data-retention-requirements
    # A further engine is added as one complete definition once it fits the whole flow:
    # its row here and its adapter file in engines/, which supplies Invoke-EngineTask.
    Engines = @{
        claude = @{
            routine  = 'claude-haiku-5-5'
            standard = 'claude-sonnet-5-6'
            complex  = 'claude-opus-5-6'
        }
    }

    # Task → tier. A task is one named model call.
    TaskTiers = @{
        Refine         = 'complex'    # refine, its questioning, judging the answers to its questions
        Architect      = 'complex'    # placement of new logic over the whole repository
        Plan           = 'complex'    # the plan, and splitting an epic into child issues
        ImplementLarge = 'complex'    # implement, estimate >= ImplementLargeFrom
        ImplementSmall = 'standard'   # implement, a smaller estimate or none
        Review         = 'complex'    # review
        CommitMessage  = 'routine'    # the commit message
        EngineCheck    = 'routine'    # the check before a run that the engine answers
    }

    # Attempts for an engine call that fails on a non-zero exit (Invoke-EngineTask,
    # engines/): transient API errors — overloaded 529, rate limit, network blips —
    # exit the CLI non-zero after its own internal retries. 20s × attempt between them.
    EngineTaskMaxAttempts = 3

    # Turn budget — refine's questioning (Invoke-Questioning, stages/Refine.ps1), passed
    # to Invoke-EngineTask -MaxTurns. Here, not with the other turn budgets in
    # lib/Config.ps1, because the refine eval runs the questioning on it.
    MaxTurns_Refine = 40   # reading CONTEXT, AGENTS, the skill, ADRs and sources takes turns

    # The documentation sites an agentic call's web tool may read: bare host names,
    # matched exactly, in order. The one list. The hosts live in the project-owned file
    # .github/allowed-web-domains.txt (the template-update Command, update.ps1, never takes it; the project edits it), so
    # this template-owned table holds no host. Two readers: the engine adapter turns it into
    # its CLI's tool and permission syntax (engines/), and the plan stage (stages/Plan.ps1)
    # checks the documentation pages a plan says it read. SECURITY.md § Web access.
    AllowedWebDomains = @(Read-AllowedWebDomains -Path (Join-Path $PSScriptRoot '../../allowed-web-domains.txt'))
}
