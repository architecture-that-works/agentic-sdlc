#Requires -Version 7.0
<#
    Which card is an issue's on the configured board, which listed items are closed strays (#650), and how a board call is made
    and refused (#721). A card that is not there ({ onBoard = $false }) is told apart from a read that failed ($null).
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')

    $script:Board = [pscustomobject]@{
        StatusFieldId = 'FIELD_status'; EstimateFieldId = 'FIELD_estimate'; PriorityFieldId = 'FIELD_priority'
    }

    function New-CardNode {
        param([string]$Id, [string]$Project = 'PROJECT_FAKE', [bool]$Archived = $false,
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
            project = [pscustomobject]@{ id = $Project }
            fieldValues = [pscustomobject]@{ nodes = $values }
        }
    }

    function Invoke-SelectBoardCard {
        param([object[]]$Nodes)
        InModuleScope Orchestrator -Parameters @{ Nodes = $Nodes; Board = $script:Board } {
            param($Nodes, $Board)
            Select-BoardCard -Nodes $Nodes -Board $Board -ProjectId 'PROJECT_FAKE'
        }
    }
}

Describe 'Decision: an issue''s card on the configured board' {
    It 'finds the card of an issue on a board of more than 200 items, read from the issue itself' {
        # The issue's own cards are all it reads, so the board's size never reaches the answer.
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
        @{ Case = 'a card on another board';        Nodes = { @(New-CardNode -Id 'ITEM_12' -Project 'PROJECT_OTHER') } }
        @{ Case = 'a card that names no board';     Nodes = { @(New-CardNode -Id 'ITEM_12' -Project '') } }
    ) {
        $card = Invoke-SelectBoardCard -Nodes (& $Nodes)
        $card.onBoard | Should -BeFalse
        $card.PSObject.Properties['id'] | Should -BeNullOrEmpty
    }

    It 'picks the configured board''s card of an issue on two boards, past the other board''s and an archived one' {
        $card = Invoke-SelectBoardCard -Nodes @(
            New-CardNode -Id 'ITEM_other' -Project 'PROJECT_OTHER' -Status 'Done'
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

Describe 'Decision: how a board call is made' {
    It 'lists the items of a board owned by "<OwnerType>" at <Path>' -ForEach @(
        @{ OwnerType = 'User';         Path = 'users/octo/projectsV2/5/items' }
        @{ OwnerType = 'Organization'; Path = 'orgs/octo/projectsV2/5/items' }
        @{ OwnerType = '';             Path = 'orgs/octo/projectsV2/5/items' }
    ) {
        InModuleScope Orchestrator -Parameters @{ OwnerType = $OwnerType } { param($OwnerType)
            Get-BoardItemsPath -OwnerType $OwnerType -Owner 'octo' -Number 5 -Query 'is:issue -status:Shipped'
        } | Should -BeExactly "$Path`?per_page=100&q=is%3Aissue%20-status%3AShipped"
    }

    It 'token <HasToken>, owner "<OwnerType>", on <Runtime> → <SignIn>' -ForEach @(
        @{ HasToken = $true;  OwnerType = 'User';         Runtime = 'github-actions'; SignIn = 'token' }
        @{ HasToken = $true;  OwnerType = 'Organization'; Runtime = 'github-actions'; SignIn = 'token' }
        @{ HasToken = $true;  OwnerType = '';             Runtime = 'laptop';         SignIn = 'token' }
        @{ HasToken = $false; OwnerType = 'User';         Runtime = 'github-actions'; SignIn = 'missing' }
        @{ HasToken = $false; OwnerType = 'User';         Runtime = 'laptop';         SignIn = 'current' }
        @{ HasToken = $false; OwnerType = 'Organization'; Runtime = 'github-actions'; SignIn = 'current' }
        @{ HasToken = $false; OwnerType = '';             Runtime = 'github-actions'; SignIn = 'current' }
    ) {
        InModuleScope Orchestrator -Parameters @{ Arguments = @{ HasToken = $HasToken; OwnerType = $OwnerType; Runtime = $Runtime } } {
            param($Arguments) Get-BoardSignIn @Arguments
        } | Should -Be $SignIn
    }

    It '<Case> → <Verdict>' -ForEach @(
        @{ Case = 'HTTP 401';                              Status = '401 Unauthorized';        Headers = @();                                          Verdict = 'refused' }
        @{ Case = 'accepted without a scopes header';      Status = '200 OK';                  Headers = @();                                          Verdict = 'refused' }
        @{ Case = 'accepted with an empty scopes header';  Status = '200 OK';                  Headers = @('X-Oauth-Scopes: ');                        Verdict = 'refused' }
        @{ Case = 'accepted without project';              Status = '200 OK';                  Headers = @('X-Oauth-Scopes: repo');                    Verdict = 'refused' }
        @{ Case = 'accepted without repo';                 Status = '200 OK';                  Headers = @('X-Oauth-Scopes: project, public_repo');    Verdict = 'refused' }
        @{ Case = 'accepted with read:project only';       Status = '200 OK';                  Headers = @('X-Oauth-Scopes: read:project, repo');      Verdict = 'refused' }
        @{ Case = 'accepted with both scopes';             Status = '200 OK';                  Headers = @('X-Oauth-Scopes: gist, project, repo');     Verdict = 'temporary' }
        @{ Case = 'both scopes, the header in lower case'; Status = '200 OK';                  Headers = @('x-oauth-scopes: project, repo');           Verdict = 'temporary' }
        @{ Case = 'the scopes named by another header';    Status = '200 OK';                  Headers = @('X-Accepted-Oauth-Scopes: project, repo');  Verdict = 'refused' }
        @{ Case = 'a server error';                        Status = '502 Bad Gateway';         Headers = @();                                          Verdict = 'temporary' }
        @{ Case = 'a rate limit';                          Status = '403 Forbidden';           Headers = @();                                          Verdict = 'temporary' }
        @{ Case = 'no answer';                             Status = '';                        Headers = @();                                          Verdict = 'temporary' }
    ) {
        foreach ($newline in "`n", "`r`n") {
            $probe = if ($Status) { (@("HTTP/2.0 $Status") + $Headers + @('Date: Tue', '', '{"login":"owner"}')) -join $newline } else { 'error connecting to api.github.com' }
            InModuleScope Orchestrator -Parameters @{ Probe = $probe } { param($Probe) Get-BoardTokenVerdict -Probe $Probe } | Should -Be $Verdict
        }
    }
}
