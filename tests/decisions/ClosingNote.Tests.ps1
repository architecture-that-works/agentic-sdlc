#Requires -Version 7.0
<#
    Whether an implement run's answer is a closing note (#751): one row per refused answer, with the reason recorded.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
    $script:module = Get-Module Orchestrator
    $script:followUp = @{ title = 'Add a docs index'; why = 'docs/ has none.'; waits_on_owner = $false }
}

Describe 'Decision: the closing note of an implement run' {
    It 'refuses <Case>' -ForEach @(
        @{ Case = 'an answer without the list';          Found = $null; Reason = "'issues_discovered' is not a list" }
        @{ Case = 'an item that is plain text';          Found = 'no index'; Reason = "discovered item 1 has no text in 'item'" }
        @{ Case = 'an item without text';                Found = @{ item = ' '; ending = 'note'; outcome = 'harmless' }; Reason = "discovered item 1 has no text in 'item'" }
        @{ Case = 'an item without an ending';           Found = @{ item = 'no index'; outcome = 'harmless' }; Reason = "the discovered item 'no index' has no ending (fixed, follow_up or note)" }
        @{ Case = 'an item with an unknown ending';      Found = @{ item = 'no index'; ending = 'later'; outcome = 'harmless' }; Reason = "the discovered item 'no index' has no ending (fixed, follow_up or note)" }
        @{ Case = 'an item without an outcome';          Found = @{ item = 'no index'; ending = 'fixed' }; Reason = "the discovered item 'no index' has no outcome" }
        @{ Case = 'a follow_up that names no follow-up'; Found = @{ item = 'no index'; ending = 'follow_up'; outcome = 'Add an index' }; Reason = "the discovered item 'no index' is a follow_up, but 'follow_ups' has no title 'Add an index'" }
        @{ Case = 'a blank description of the change';   Found = @(); Blank = 'change_description'; Reason = "'change_description' is missing or blank" }
    ) {
        $answer = New-ClosingNote -IssuesDiscovered @($Found) -FollowUps @($followUp)
        if ($null -eq $Found) { $answer.Remove('issues_discovered') }
        if ($Blank) { $answer[$Blank] = ' ' }
        { & $module { param($a) Get-ClosingNote -Answer $a } ([pscustomobject]$answer) } |
            Should -Throw "Implement produced no checked answer: $Reason"
    }

    It 'takes a follow_up whose title differs only in case and outer spaces' {
        $answer = New-ClosingNote -FollowUps @($followUp) `
            -IssuesDiscovered @{ item = ' no index '; ending = 'follow_up'; outcome = ' add a Docs index ' }
        $note = & $module { param($a) Get-ClosingNote -Answer $a } ([pscustomobject]$answer)
        $note.IssuesDiscovered | ConvertTo-Json -Compress | Should -Be '{"item":"no index","ending":"follow_up","outcome":"add a Docs index"}'
    }
}
