@{
    RootModule        = 'Orchestrator.psm1'
    ModuleVersion     = '2.0.0'
    GUID              = '7b976e4f-53df-487d-ab4c-1bd36d42699e'
    Author            = 'agentic-sdlc'
    Description       = 'Agentic orchestrator: refine -> architect -> plan -> implement -> review -> ship. Run parameters flow via the KANBAN_* env transport and Get-OrchestratorContext.'
    PowerShellVersion = '7.0'

    # Listed by name, never '*': PowerShell then knows what the module provides without loading it.
    # A function that is not here is private (.github/checks/check-orchestrator-api.ps1).
    FunctionsToExport = @(
        'Get-OrchestratorContext'

        # Runs and stages
        'Invoke-Orchestration'
        'Invoke-Ship'

        # Issue + board state
        'Move-ToLane'
        'Resolve-PR'

        # Recovery and the implement queue
        'Resume-PausedIssues'
        'Invoke-Reconciliation'
        'Restart-Issue'
        'Complete-ImplementRun'
        'Get-NextQueuedIssue'

        # Pull requests and closed issues (orchestrator.yml)
        'Complete-HeldPR'
        'Get-BranchIssue'
        'Resolve-PRIssue'
        'Complete-ClosedIssue'
        'Start-UnblockedQueue'
        'Start-ConflictRounds'
        'Test-IssueShipped'

        # Shared by the scripts beside the module
        'Write-Log'
        'Get-RunStartLabels'
        'Get-StateLabelTable'
        'Get-LaneVariables'
        'Get-PriorityScale'
        'Get-EstimateScale'
        'Write-CodeOwners'
        'Get-UncoveredGovernancePaths'
        'Get-MissingCodeOwnersLines'
        'Initialize-Project'
        'Read-TemplateVersion'

        # Starting a project (start.ps1)
        'Get-ProjectStart'
        'Test-UnclaimedProject'
        'New-ProjectRepository'
        'Add-ProjectCollaborator'
        'Get-RepositorySecretNames'
        'Get-RepositoryVariables'
        'Get-OrchestratorSecretNames'
        'Get-OrchestratorVariableNames'

        # The board and the Actions variables
        'Resolve-BoardChoice'
        'ConvertFrom-BoardText'
        'Set-RepositoryVariable'
        'Get-BoardVariableNames'
        'Get-OwnRepositoryVariables'
        'Remove-RepositoryVariable'
        'Select-HandRunSettings'
        'Get-OwnerType'
        'Get-ProjectOwner'
        'Get-SlugFromRemoteUrl'
    )

    # The module's run state stays out of a caller's scope: it once ran the orchestrator on issue #0.
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()
}
