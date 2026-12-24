#Requires -Version 7.0
<#
    Decision table — whether an issue a person holds has an owner reply nothing answered
    (#655), which the recovery pass takes up again. First Test-UnansweredReply: one row per
    case, the comments as Read-IssueComments gives them (login, type, association,
    created_at, body) and the pull request feedback as Select-PRFeedback gives it, at a
    fixed now with the setting's grace period. Then the route a reply starts
    (Get-PickUpRoute), one row per held label, and the count it is retried under
    (Get-ReconcileCount -Reply): per reply, and 0 for a carrier from before #655.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
    $script:module = Get-Module Orchestrator
    $script:Now    = [datetime]::new(2026, 12, 23, 12, 0, 0, [DateTimeKind]::Utc)
    $script:Grace  = Get-OrchestratorSetting -Name StuckAfterMinutes

    # A comment -Ago minutes before now: the owner's, the orchestrator's (the App), or an
    # outsider's (a person without write access).
    function New-ReplyComment {
        param([ValidateSet('owner', 'orchestrator', 'outsider')][string]$By, [int]$Ago)
        $who = @{
            owner        = @{ login = 'owner';        type = 'User'; association = 'OWNER';       body = 'ok' }
            orchestrator = @{ login = 'agentic[bot]'; type = 'Bot';  association = 'NONE';        body = '· comment noted' }
            outsider     = @{ login = 'passer-by';    type = 'User'; association = 'CONTRIBUTOR'; body = 'any news?' }
        }[$By]
        return [pscustomobject](@{ created_at = $script:Now.AddMinutes(-$Ago).ToString('yyyy-MM-ddTHH:mm:ssZ') } + $who)
    }
}

Describe 'Decision: an owner reply nothing answered' {
    It '<Case> → <Expect>' -ForEach @(
        @{ Case = 'the owner''s comment is last';            Comments = @(@{ By = 'orchestrator'; Ago = 300 }, @{ By = 'owner'; Ago = 200 }); Expect = $true }
        @{ Case = 'an orchestrator comment is last';         Comments = @(@{ By = 'owner'; Ago = 300 }, @{ By = 'orchestrator'; Ago = 200 }); Expect = $false }
        @{ Case = 'no owner comment';                        Comments = @(@{ By = 'orchestrator'; Ago = 300 });                                Expect = $false }
        @{ Case = 'the reply is younger than the grace period'; Comments = @(@{ By = 'orchestrator'; Ago = 300 }, @{ By = 'owner'; Ago = 1 }); Expect = $false }
        @{ Case = 'an outsider''s comment is last';          Comments = @(@{ By = 'orchestrator'; Ago = 300 }, @{ By = 'owner'; Ago = 250 }, @{ By = 'outsider'; Ago = 200 }); Expect = $true }
        @{ Case = 'an approving review is the only feedback'; Comments = @(@{ By = 'orchestrator'; Ago = 300 }); Approve = $true;            Expect = $false }
    ) {
        $comments = @($Comments | ForEach-Object { New-ReplyComment @_ })
        # An Approve is not feedback: Select-PRFeedback gives none for it.
        $review   = [pscustomobject]@{ id = 1; state = 'APPROVED'; login = 'owner'; type = 'User'; association = 'OWNER'; created_at = $script:Now.AddMinutes(-200).ToString('o'); body = 'Looks good' }
        $reply = & $script:module {
            param($c, $r, $approve, $now, $grace)
            $feedback = if ($approve) { @(Select-PRFeedback -Reviews @($r) -AppSlug 'agentic') } else { @() }
            Test-UnansweredReply -Comments $c -Feedback $feedback -Now $now -StuckAfterMinutes $grace -AppSlug 'agentic'
        } $comments $review ([bool]$Approve) $script:Now $script:Grace

        $reply.Unanswered | Should -Be $Expect
        if ($Expect) { [datetime]$reply.ReplyAt | Should -Be ([datetime]$comments[1].created_at) }
    }

    It 'the route a reply at <Label> starts is <Route>' -ForEach @(
        @{ Label = 'human:decision'; Route = 'restart' }
        @{ Label = 'agent:failed';   Route = 'restart' }
        @{ Label = 'human:approval'; Route = 'revise' }
    ) {
        & $script:module { param($l) Get-PickUpRoute -Label $l } $Label | Should -Be $Route
    }

    It 'a reply counted in a carrier that <Case> is retried at count <Expect>' -ForEach @(
        @{ Case = 'counted that reply twice';           Carrier = @{ reconcile_count = 2; reconciled_from = 'human:decision'; reconciled_reply = '2026-12-23T08:00:00Z' }; Expect = 2 }
        @{ Case = 'counted another reply';              Carrier = @{ reconcile_count = 2; reconciled_from = 'human:decision'; reconciled_reply = '2026-12-23T07:00:00Z' }; Expect = 0 }
        @{ Case = 'is from before #655 (no reply key)'; Carrier = @{ reconcile_count = 2; reconciled_from = 'human:decision' };                                          Expect = 0 }
    ) {
        $state = [pscustomobject]$Carrier
        & $script:module { param($s) Get-ReconcileCount -State $s -Label 'human:decision' -Reply '2026-12-23T08:00:00Z' } $state | Should -Be $Expect
    }
}
