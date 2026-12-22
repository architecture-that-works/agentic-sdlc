#Requires -Version 7.0
<#
    Decision table — the drain's failure comment (#630): a GitHub call of the drain ran
    out of attempts. Format-DrainFailureComment names the step in plain words and the
    attempts made, and quotes gh's last output verbatim in the shared error block
    (Format-ErrorBlock, #467), under the operational-warning prefix 🤖⚠️ — never 🤖❌,
    which Restart-FailedIssue reads as a failed build's notes.

    Each row calls the decision in the module's scope; the Recovery journey posts it.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
}

Describe 'Decision: the drain''s failure comment' {
    It '<Step> → names <Words>' -ForEach @(
        @{ Step = 'queue';    Words = 'listing the agent:backlog queue';           ErrorText = 'Could not list the agent:backlog issues: gh: Service Unavailable (HTTP 503)' }
        @{ Step = 'dispatch'; Words = 'dispatching the next implement run';        ErrorText = ("HTTP 503: Service Unavailable`n<html>`n" + '  `code` and ``more`` backticks' + "`n</html>") }
        @{ Step = 'survey';   Words = 'listing open issues for the recovery pass'; ErrorText = '  Could not list open issues: gh: Server Error (HTTP 502)  ' }
    ) {
        $body = InModuleScope Orchestrator -Parameters @{ Step = $Step; ErrorText = $ErrorText } {
            param($Step, $ErrorText)
            Format-DrainFailureComment -Step $Step -Attempts 3 -ErrorText $ErrorText
        }
        $body | Should -BeLike '🤖⚠️*'
        $body | Should -Not -BeLike '*🤖❌*'
        $body.Contains($Words) | Should -BeTrue
        $body | Should -BeLike '*3 attempts*'
        $body.Contains("``````text`n$($ErrorText.Trim())`n``````") | Should -BeTrue -Because 'gh''s output is quoted verbatim'
    }

    It 'refuses a step it does not know' {
        { InModuleScope Orchestrator { Format-DrainFailureComment -Step 'other' -Attempts 3 -ErrorText 'x' } } | Should -Throw
    }
}
