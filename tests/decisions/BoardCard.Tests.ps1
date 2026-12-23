#Requires -Version 7.0
<#
    Decision table — an issue's card on the configured board, and the closed strays of the
    board's REST listing (#650). Select-BoardCard picks, among the projectItems of one
    GraphQL answer, the one card that is not archived and whose project's number and owner
    login are the board's, and reads its Status, Estimate and Priority by the board's
    field ids; no such card reads as "not on the board" ({ onBoard = $false }), apart from
    a read that failed ($null, Read-BoardCard). Select-ClosedStrayNumber drops, from the
    REST items, every archived card and every item that is not an issue.

    Each row runs in the module's scope with in-memory inputs; the Refine, Build and
    Recovery journeys follow the two reads on the one fake gh.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')

    $script:Board = [pscustomobject]@{
        ProjectNumber = 5; ProjectOwner = 'octo'
        StatusFieldId = 'FIELD_status'; EstimateFieldId = 'FIELD_estimate'; PriorityFieldId = 'FIELD_priority'
    }

    # One projectItems node as GraphQL gives it: its card id, its project, its field values.
    function New-CardNode {
        param([string]$Id, [int]$Number = 5, [string]$Owner = 'octo', [bool]$Archived = $false,
              [string]$Status = 'Review', $Estimate = 3, [string]$Priority = 'P2', [string]$StatusField = 'FIELD_status')
        $values = @(
            if ($Status)   { [pscustomobject]@{ name = $Status; field = [pscustomobject]@{ id = $StatusField } } }
            if ($null -ne $Estimate) { [pscustomobject]@{ number = [double]$Estimate; field = [pscustomobject]@{ id = 'FIELD_estimate' } } }
            if ($Priority) { [pscustomobject]@{ name = $Priority; field = [pscustomobject]@{ id = 'FIELD_priority' } } }
            # A value of a field type the query asks nothing of comes back empty.
            [pscustomobject]@{}
        )
        return [pscustomobject]@{
            id = $Id; isArchived = $Archived
            project = [pscustomobject]@{ number = $Number; owner = [pscustomobject]@{ login = $Owner } }
            fieldValues = [pscustomobject]@{ nodes = $values }
        }
    }

    function Invoke-SelectBoardCard {
        param([object[]]$Nodes)
        InModuleScope Orchestrator -Parameters @{ Nodes = $Nodes; Board = $script:Board } {
            param($Nodes, $Board)
            Select-BoardCard -Nodes $Nodes -Board $Board
        }
    }
}

Describe 'Decision: an issue''s card on the configured board' {
    It 'finds the card of an issue on a board of more than 200 items, read from the issue itself' {
        # The board's size never reaches the answer: the issue's own cards are all it reads.
        $card = Invoke-SelectBoardCard -Nodes @(New-CardNode -Id 'ITEM_12')
        $card.onBoard  | Should -BeTrue
        $card.id       | Should -Be 'ITEM_12'
        $card.status   | Should -Be 'Review'
        $card.estimate | Should -Be 3
        $card.estimate | Should -BeOfType [int]
        $card.priority | Should -Be 'P2'
    }

    It '<Case> → not on the board' -ForEach @(
        @{ Case = 'no card at all';                 Nodes = { @() } }
        @{ Case = 'an archived card';               Nodes = { @(New-CardNode -Id 'ITEM_12' -Archived $true) } }
        @{ Case = 'a card on another project';      Nodes = { @(New-CardNode -Id 'ITEM_12' -Number 6) } }
        @{ Case = 'a card on another owner''s board'; Nodes = { @(New-CardNode -Id 'ITEM_12' -Owner 'other') } }
    ) {
        $card = Invoke-SelectBoardCard -Nodes (& $Nodes)
        $card.onBoard | Should -BeFalse
        $card.PSObject.Properties['id'] | Should -BeNullOrEmpty
    }

    It 'picks the configured board''s card past another project''s and an archived one' {
        $card = Invoke-SelectBoardCard -Nodes @(
            New-CardNode -Id 'ITEM_other' -Number 6 -Status 'Done'
            New-CardNode -Id 'ITEM_old' -Archived $true -Status 'Shipped'
            New-CardNode -Id 'ITEM_12' -Status 'Implementing'
        )
        $card.id     | Should -Be 'ITEM_12'
        $card.status | Should -Be 'Implementing'
    }

    It 'reads <Case> as $null' -ForEach @(
        @{ Case = 'a card with no Status';                    Key = 'status';   Node = { New-CardNode -Id 'ITEM_12' -Status '' } }
        @{ Case = 'a Status of a field that is not the board''s Status'; Key = 'status'; Node = { New-CardNode -Id 'ITEM_12' -StatusField 'FIELD_other' } }
        @{ Case = 'a card with no Estimate';                  Key = 'estimate'; Node = { New-CardNode -Id 'ITEM_12' -Estimate $null } }
        @{ Case = 'a card with no Priority';                  Key = 'priority'; Node = { New-CardNode -Id 'ITEM_12' -Priority '' } }
    ) {
        $card = Invoke-SelectBoardCard -Nodes @(& $Node)
        $card.onBoard | Should -BeTrue
        $card.$Key    | Should -BeNullOrEmpty
    }
}

Describe 'Decision: the closed strays of the board''s REST listing' {
    It 'keeps <Case>: <Expected>' -ForEach @(
        @{ Case = 'an issue';                 Items = @(@{ content_type = 'Issue'; archived_at = $null; content = @{ number = 7 } });                 Expected = @(7) }
        @{ Case = 'no archived card';         Items = @(@{ content_type = 'Issue'; archived_at = '2026-12-01T00:00:00Z'; content = @{ number = 7 } }); Expected = @() }
        @{ Case = 'no pull request';          Items = @(@{ content_type = 'PullRequest'; archived_at = $null; content = @{ number = 8 } });           Expected = @() }
        @{ Case = 'no draft issue';           Items = @(@{ content_type = 'DraftIssue'; archived_at = $null; content = @{ } });                       Expected = @() }
        @{ Case = 'only the issues of a mix'; Items = @(
                @{ content_type = 'Issue'; archived_at = $null; content = @{ number = 7 } }
                @{ content_type = 'PullRequest'; archived_at = $null; content = @{ number = 8 } }
                @{ content_type = 'Issue'; archived_at = '2026-12-01T00:00:00Z'; content = @{ number = 9 } }
                @{ content_type = 'Issue'; archived_at = $null; content = @{ number = 10 } }); Expected = @(7, 10) }
    ) {
        $items = @($Items | ForEach-Object { [pscustomobject]@{ content_type = $_.content_type; archived_at = $_.archived_at; content = [pscustomobject]$_.content } })
        $numbers = InModuleScope Orchestrator -Parameters @{ Items = $items } {
            param($Items)
            , @(Select-ClosedStrayNumber -Items $Items)
        }
        @($numbers) | Should -Be $Expected
    }
}
