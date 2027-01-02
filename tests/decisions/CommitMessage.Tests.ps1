#Requires -Version 7.0
<#
    Decision table — the commit message, also a new pull request's title: the one line
    Format-CommitMessage (stages/Implement.ps1) makes of a change's type and description,
    or of `feat` and the issue's title for a commit without an answer. One row per input.
#>

BeforeAll { . (Join-Path $PSScriptRoot '../journeys/Journey.ps1') }

Describe 'Decision: the commit message' {
    It '<Case>' -ForEach @(
        @{ Case = 'a valid description is used as it is'; Text = 'ignore unknown settings'; Line = 'fix(#42): ignore unknown settings' }
        @{ Case = 'a long description is cut at a word'; Text = 'ignore every unknown setting so that an old environment file still loads'
           Line = 'fix(#42): ignore every unknown setting so that an old environment file' }
        @{ Case = 'a long description of one word is cut at the limit'; Text = 'x' * 80; Line = "fix(#42): $('x' * 62)" }
        @{ Case = 'a final period is removed'; Text = 'ignore unknown settings. '; Line = 'fix(#42): ignore unknown settings' }
        @{ Case = 'a line break becomes a space'; Text = "ignore unknown`r`n`n  settings"; Line = 'fix(#42): ignore unknown settings' }
        @{ Case = 'a markdown fence is removed'; Text = "``````text`nignore unknown settings`n``````"; Line = 'fix(#42): ignore unknown settings' }
        @{ Case = 'a trailer is removed'; Text = "ignore unknown settings`n`nco-authored-by: A <a@example.com>`nSigned-off-by: A <a@example.com>"
           Line = 'fix(#42): ignore unknown settings' }
        @{ Case = 'no text left names the issue'; Text = " .`n``````"; Line = 'fix(#42): implement issue #42' }
        @{ Case = 'a long issue title is cut at a word'; Type = 'feat'; Text = 'Keep one commit-message generator, used by the orchestrator and its eval.'
           Line = 'feat(#42): Keep one commit-message generator, used by the orchestrator' }
    ) {
        $change = @{ Number = 42; Type = ($Type ? $Type : 'fix'); Description = $Text }
        $made = InModuleScope Orchestrator -Parameters @{ Change = $change } { param($Change) Format-CommitMessage @Change }

        $made | Should -BeExactly $Line
        $made.Length | Should -BeLessOrEqual 72
    }
}
