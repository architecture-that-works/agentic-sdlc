@{
    RootModule        = 'Orchestrator.psm1'
    ModuleVersion     = '2.0.0'
    GUID              = '7b976e4f-53df-487d-ab4c-1bd36d42699e'
    Author            = 'agentic-sdlc'
    Description       = 'Agentic orchestrator: refine -> architect -> plan -> implement -> review -> ship. Run parameters flow via the KANBAN_* env transport and Get-OrchestratorContext.'
    PowerShellVersion = '7.0'

    # The public API. This is the ONLY place it is declared — a manifest is data,
    # whereas Export-ModuleMember would be logic running at import.
    #
    # Listed explicitly, never '*': with an explicit list PowerShell resolves which
    # module provides a command from this file alone, without loading or executing
    # the module. A wildcard forces a full load to answer the same question, and
    # exported all 78 functions the module defines when only these are called from
    # outside it.
    #
    # Anything absent here is private to the module automatically. No underscore
    # convention and no internal/ directory are needed — this list is the boundary.
    # checks/check-orchestrator-api.ps1 asserts it stays true.
    FunctionsToExport = @(
        # Run context
        'Get-OrchestratorContext'

        # The orchestrator
        'Invoke-Orchestration'

        # Stages invoked directly (by the workflows)
        'Invoke-Ship'

        # Issue + board state
        'Move-ToLane'
        'Resolve-PR'

        # Hourly resume of issues paused on the engine's usage limit (orchestrator.yml)
        'Resume-PausedIssues'

        # Recovery (lib/Reconcile.ps1). Invoke-Reconciliation is the hourly check
        # over states nothing is working on; Restart-Issue is the single re-entry
        # point it and `orchestrator.ps1 retry` both use.
        #
        # Collapsing the hand-run retry onto Restart-Issue took five functions out of this
        # list — Set-AgentState, Add-Comment, Reset-AttemptCount, Get-IssueState and
        # Set-IssueLabel. The retry command was their only external caller, and it had to
        # sequence all five by hand to do what Restart-Issue now does in one call.
        # That sequence was a second copy of the re-entry rule, and it had drifted:
        # it keyed on failed_at, which a killed runner never records. A narrower
        # surface keeps one state-setter — Set-AgentState in particular should not
        # be reachable from outside the module that owns every transition.
        'Invoke-Reconciliation'
        'Restart-Issue'

        # The end of every implement run — orchestrator.yml's drain step: dispatches the
        # next run while agent:backlog issues remain, then the recovery pass (#518)
        'Complete-ImplementRun'

        # The implement queue's pick: the lowest-numbered open agent:backlog issue —
        # orchestrator.yml's implement job resolves an unnamed run with it (#523)
        'Get-NextQueuedIssue'

        # The owner merged or closed a PR held for approval (orchestrator.yml)
        'Complete-HeldPR'

        # The one branch rule, feature/<n>-… → issue n (orchestrator.yml's pr-closed
        # pre-check), and the issue of an open feature PR of this repository, 0 for any
        # other — the pr-resolve job routes the owner's PR feedback to it (#537)
        'Get-BranchIssue'
        'Resolve-PRIssue'

        # An issue closed without a merge: no state label, Shipped lane, one close note
        # (orchestrator.yml issue-closed job; reconciliation calls it too, #522)
        'Complete-ClosedIssue'

        # A closed issue that freed an agent:backlog issue it blocked starts the implement
        # queue once (orchestrator.yml issue-closed job, #652)
        'Start-UnblockedQueue'

        # After every merge, start a round for each held PR that now conflicts (orchestrator.yml, #374)
        'Start-ConflictRounds'

        # The single "is this issue already shipped" rule — orchestrator.yml's pr-closed
        # cheap pre-check and Complete-HeldPR's own guard both call this (#275)
        'Test-IssueShipped'

        # Shared helper used by the scripts beside the module
        'Write-Log'

        # The state labels a run may start from, read from StartsRun in
        # $StateLabels — the implement picker of orchestrator.ps1 lists the open
        # issues that carry one
        'Get-RunStartLabels'

        # setup.ps1 creates the state labels from $StateLabels (their colour and
        # description) and maps the board's lanes by $LaneVariables (#477)
        'Get-StateLabelTable'
        'Get-LaneVariables'

        # The one definition of each issue attribute scale (#492): setup.ps1 creates the
        # Priority field from one and maps only its options, and reads the other for the
        # Estimate field
        'Get-PriorityScale'
        'Get-EstimateScale'

        # setup.ps1 writes a project's .github/CODEOWNERS from GovernancePaths (#393),
        # and makes a repository created from the template the project's own (#472)
        'Write-CodeOwners'
        # protect.ps1 and check-codeowners.ps1: the governance paths CODEOWNERS leaves
        # without a code owner (#615)
        'Get-UncoveredGovernancePaths'
        # update.ps1: the code-owner lines a template update appends for those paths (#692)
        'Get-MissingCodeOwnersLines'
        'Initialize-Project'
        # The template version to take, read from the template's published releases: one read
        # for update.ps1 and for setup's claim (#690)
        'Read-TemplateVersion'

        # start.ps1 starts a project from the template (#481): what it starts from and
        # whether it may (Get-ProjectStart), the creation (New-ProjectRepository), and
        # the creator made a direct collaborator so GitHub reports them as COLLABORATOR
        # (Add-ProjectCollaborator, #508), and the orchestrator's secrets and variables
        # the new repository cannot read yet, by name (#496); and whether the clone is still
        # the template's copy, by which it stops when setup claimed nothing (#699)
        'Get-ProjectStart'
        'Test-UnclaimedProject'
        'New-ProjectRepository'
        'Add-ProjectCollaborator'
        'Get-RepositorySecretNames'
        'Get-RepositoryVariables'
        'Get-OrchestratorSecretNames'
        'Get-OrchestratorVariableNames'

        # The one 'both or neither' rule for the board the Actions variables name
        # (KANBAN_PROJECT_NUMBER and KANBAN_PROJECT_OWNER): setup.ps1 uses or creates the
        # board by it, and start.ps1 reads by it whether the new project has one (#617)
        'Resolve-BoardChoice'
        # The one parser of the -Board value both take, and the one writer of an Actions
        # variable, for setup.ps1 (#754)
        'ConvertFrom-BoardText'
        'Set-RepositoryVariable'
        # setup.ps1 deletes the repository's own board variables the board has no value
        # for (#764): the names, the own variables and the delete
        'Get-BoardVariableNames'
        'Get-OwnRepositoryVariables'
        'Remove-RepositoryVariable'
        # orchestrator.ps1, run by hand: the settings it takes from the repository's Actions
        # variables (#754)
        'Select-HandRunSettings'
        # setup.ps1 reads the account type of the repository's owner for that rule: with no
        # board named, a user account gets none (#720)
        'Get-OwnerType'
        # start.ps1 reads the owner of the board -Board names, @me as the login (#720)
        'Get-ProjectOwner'

        # start.ps1 reads the owner and name of a resumed clone's origin (#714)
        'Get-SlugFromRemoteUrl'
    )

    # Never variables: the $Kanban* run state stays private so it cannot leak into
    # a caller's scope — the scope leak that once ran the orchestrator against issue #0.
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()
}
