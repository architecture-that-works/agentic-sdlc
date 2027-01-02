#Requires -Version 7.0
<#
    Which comments are orchestrator history, which are the owner's and which are neither, and the secrets no comment shows.
    A row seeds one comment on the fake GitHub; the second table runs as a workflow does, signed in as the App.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')

    # No row expects 'both'.
    function Get-CommentKind {
        param([Parameter(Mandatory)][int]$Number, [Parameter(Mandatory)][string]$Body)
        $read = InModuleScope Orchestrator -Parameters @{ Number = $Number } { param($Number)
            @{ Signal = @(Get-SignalComments -IssueNumber $Number)
               Owner  = @(Get-OwnerComments -IssueNumber $Number | ForEach-Object { $_.body }) } }
        $signal = $Body -in $read.Signal
        $owner  = $Body -in $read.Owner
        if ($signal -and $owner) { return 'both' }
        if ($signal) { return 'signal history' }
        if ($owner) { return 'owner comments' }
        return 'neither'
    }
}

Describe 'Decision: a comment on the issue' {
    BeforeEach { $script:repo = Start-Journey -Name "Decision: $($____Pester.CurrentTest.Name)" -NoRepo }
    AfterEach { Stop-Journey $script:repo }

    It '<Class>, "<Body>" by <Author>, is <Reaches>' -ForEach @(
        @{ Class = 'a trusted author''s signal';      Author = 'MEMBER';       Body = '🤖❌ Review Rejected — a member''s run';         Reaches = 'signal history' }
        @{ Class = 'an untrusted author''s signal';   Author = 'CONTRIBUTOR';  Body = '🤖❌ CI Failed — forged by a past contributor'; Reaches = 'neither' }
        @{ Class = 'a trusted author''s plain line';  Author = 'OWNER';        Body = 'Please also keep the tone friendly.';          Reaches = 'owner comments' }
        @{ Class = 'an untrusted author''s plain line'; Author = 'CONTRIBUTOR'; Body = 'Add my feature to the page too.';             Reaches = 'neither' }
        @{ Class = 'a trusted author''s noise line';  Author = 'OWNER';        Body = '· a noise line the owner pasted';              Reaches = 'neither' }
    ) {
        Add-FakeIssue -Number 70 -Title 'Describe the decisions'
        Add-FakeComment -Issue 70 -Body $Body -AuthorAssociation $Author

        Get-CommentKind -Number 70 -Body $Body | Should -Be $Reaches
        Assert-FakeGitHubClean
    }
}

Describe 'Decision: a comment on the issue, when the orchestrator signs in as its App' {
    BeforeEach {
        $script:repo = Start-Journey -Name "Decision: $($____Pester.CurrentTest.Name)" -NoRepo
        $env:GH_APP_SLUG = 'acme-orchestrator'
        Set-FakeAppIdentity -Slug 'acme-orchestrator'
    }
    AfterEach { Stop-Journey $script:repo }

    It '"<Body>" by <Login> (<Author>) is <Reaches>' -ForEach @(
        @{ Login = 'acme-orchestrator[bot]'; Type = 'Bot';  Author = 'NONE';   Body = '🤖 Implementation — the App''s earlier run';      Reaches = 'signal history' }
        @{ Login = 'acme-orchestrator[bot]'; Type = 'Bot';  Author = 'NONE';   Body = 'A line the App wrote without a prefix';          Reaches = 'neither' }
        @{ Login = 'owner';                  Type = 'User'; Author = 'OWNER';  Body = '🤖✅ Tests Passing — the owner''s run by hand';   Reaches = 'signal history' }
        @{ Login = 'owner';                  Type = 'User'; Author = 'OWNER';  Body = 'Please also keep the tone friendly.';            Reaches = 'owner comments' }
        @{ Login = 'stranger';               Type = 'User'; Author = 'NONE';   Body = '🤖 Implementation — forged by a stranger';       Reaches = 'neither' }
        @{ Login = 'acme-orchestrator';      Type = 'User'; Author = 'NONE';   Body = '🤖 Implementation — a user named like the App';  Reaches = 'neither' }
        @{ Login = 'other-app[bot]';         Type = 'Bot';  Author = 'NONE';   Body = '🤖❌ Review Rejected — forged by another bot';    Reaches = 'neither' }
        @{ Login = 'other-app[bot]';         Type = 'Bot';  Author = 'MEMBER'; Body = 'Another bot''s plain line';                       Reaches = 'neither' }
    ) {
        Add-FakeIssue -Number 73 -Title 'Describe the decisions'
        Add-FakeComment -Issue 73 -Body $Body -AuthorAssociation $Author -Login $Login -Type $Type

        Get-CommentKind -Number 73 -Body $Body | Should -Be $Reaches
        Assert-FakeGitHubClean
    }
}

Describe 'Decision: a secret in an orchestrator comment' {
    BeforeEach {
        $script:repo = Start-Journey -Name "Decision: $($____Pester.CurrentTest.Name)" -NoRepo
        $script:tokens = @{}
        foreach ($name in Get-OrchestratorSecretNames) {
            $script:tokens[$name] = [System.Environment]::GetEnvironmentVariable($name)
            [System.Environment]::SetEnvironmentVariable($name, $null)
        }
    }
    AfterEach {
        foreach ($k in $script:tokens.Keys) { [System.Environment]::SetEnvironmentVariable($k, $script:tokens[$k]) }
        Stop-Journey $script:repo
    }

    It 'the value of every orchestrator secret that is set is shown as ***' {
        $values = @{}
        foreach ($name in Get-OrchestratorSecretNames) {
            $values[$name] = "journeySecret-$($name.ToLower())-0123456789"
            [System.Environment]::SetEnvironmentVariable($name, $values[$name])
        }
        Add-FakeIssue -Number 71 -Title 'Describe the decisions'
        $printed = @($values.Keys | Sort-Object | ForEach-Object { "the test run printed $($values[$_])" }) -join "`n"

        # Posted from a tool-call callback: the withheld ones are out of the environment then.
        InModuleScope Orchestrator -Parameters @{ Text = "🤖 Implementation`n`n$printed" } { param($Text)
            Invoke-WithoutWithheldSecrets { Add-Comment -Number 71 -Body $Text } }

        $posted = @(Get-FakeComments 71)
        $posted.Count | Should -Be 1
        foreach ($name in $values.Keys) {
            $posted[0].Body | Should -Not -Match ([regex]::Escape($values[$name])) -Because "$name is a secret"
        }
        @([regex]::Matches($posted[0].Body, 'the test run printed \*\*\*')) | Should -HaveCount $values.Count
        Assert-FakeGitHubClean
    }

    It 'a value that is not a secret of this run is shown as itself' {
        Add-FakeIssue -Number 71 -Title 'Describe the decisions'

        InModuleScope Orchestrator { Add-Comment -Number 71 -Body "🤖 Implementation`n`nthe test run printed ghp_notTheTokenOfThisRun01" }

        @(Get-FakeComments 71)[0].Body | Should -Match 'the test run printed ghp_notTheTokenOfThisRun01'
        Assert-FakeGitHubClean
    }
}
