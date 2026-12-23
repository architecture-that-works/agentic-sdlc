#Requires -Version 7.0
<#
    Decision table — what a failed body write leaves behind in a refine run (#645). Refine
    writes the issue body seven times before it asks the owner: the structured body, the
    carrier's estimate, the Agent Brief, the open questions, readiness.refined, the
    Decisions section and questions_asked_at. Each goes through the one body writer
    (Write-IssueBody), retried like a read.

    A row fails one of those writes — the first whose body carries what that write adds —
    on every attempt, or once. On every attempt the run ends write_failed, naming the
    write: the issue is not queued and not failed, no open question is lost (it is in the
    carrier, or refine is not marked done and asks it again), no "0 question(s)" comment
    and no 🤖❌ comment is posted. Once: the retry saves it and the run ends as if nothing
    had failed — at human:decision, the question asked once.

    And one row for readiness that is not done with nothing open: Request-Decisions
    refuses with a plain error — the orchestrator's 🤖❌ — and asks nothing.

    Each row runs a refine through Invoke-Orchestration -From refine on the one fake gh,
    the write's failure scripted with Set-FakeGhFailure -Body.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')

    $script:Question = [ordered]@{
        text = 'Greet by first name or full name?'; raised_by = 'refine'
        decision = 'First name — because it reads friendlier'
        alternatives = @('Full name — formal', 'Whatever the visitor typed — no parsing')
    }

    # Scripts the first -Steps engine calls of a refine with one open question: the
    # structure call (body and estimate), the questioning, the architect, the plan.
    function Add-RefineSteps {
        param([int]$Steps = 4)
        $answers = @(
            @{ Task = 'Refine';    Answer = (New-StructureAnswer -Body (New-TemplateBody -Text 'Visitors are greeted by name on the home page.') -Estimate 2) }
            @{ Task = 'Refine';    Answer = (New-QuestioningAnswer -Open @($script:Question)) }
            @{ Task = 'Architect'; Answer = (New-ArchitectAnswer) }
            @{ Task = 'Plan';      Answer = (New-PlanAnswer) }
        )
        foreach ($a in @($answers | Select-Object -First $Steps)) { Add-EngineResult -Task $a.Task -Answer $a.Answer }
    }
}

Describe 'Decision: a refine body write that fails' {
    BeforeEach {
        $script:repo = Start-Journey -Name "Decision: $($____Pester.CurrentTest.Name)"
        Add-FakeIssue -Number 40 -Title 'Greet the visitor by name' -Body 'Visitors should be greeted by name on the home page.'
    }
    AfterEach { Stop-Journey $script:repo }

    It 'the <Write> write that fails every attempt ends the run write_failed, queuing nothing and losing no question' -ForEach @(
        @{ Write = 'structured body';    Body = 'Visitors are greeted by name';           What = 'structured body'; Steps = 1 }
        @{ Write = 'estimate';           Body = '"estimate":\s*2';                         What = 'planning state';  Steps = 1 }
        @{ Write = 'Agent Brief';        Body = 'AGENT-BRIEF:BEGIN';                       What = 'Agent Brief';     Steps = 2 }
        @{ Write = 'questions';          Body = '"open_questions":\s*\[\s*\{';             What = 'planning state';  Steps = 2 }
        @{ Write = 'readiness';          Body = '"refined":\s*\{\s*"done":\s*true';        What = 'planning state';  Steps = 2 }
        @{ Write = 'Decisions section';  Body = 'DECISIONS:BEGIN';                         What = 'body section';    Steps = 4 }
        @{ Write = 'questions_asked_at'; Body = '"questions_asked_at"';                    What = 'planning state';  Steps = 4 }
    ) {
        Add-RefineSteps -Steps $Steps
        Set-FakeGhFailure -Match 'PATCH repos/.*/issues/40 ' -Body $Body -Times 3 -Message 'gh: Bad Gateway (HTTP 502)'

        { Invoke-Orchestration -IssueNumber 40 -From refine } | Should -Throw "*Could not write the $What of issue #40 after 3 attempts:*HTTP 502*"

        Get-FakeStateLabel 40 | Should -Be 'agent:refining' -Because "the label is left as it was before the failed write`n$(Get-JourneyStory 40)"
        $carrier = Get-CarrierState 40
        $asked   = @($carrier.open_questions | Where-Object { $_ }).text -contains $script:Question.text
        $redo    = -not ($carrier -and $carrier.readiness.refined.done)
        ($asked -or $redo) | Should -BeTrue -Because 'the question is kept, or refine is not done and asks it again'
        $headings = @(Get-FakeCommentHeadings 40)
        @($headings | Where-Object { $_ -match '\b0 question\(s\)' }) | Should -BeNullOrEmpty
        @($headings | Where-Object { $_ -like '🤖❌*' -or $_ -like '🤖✅*' }) | Should -BeNullOrEmpty
        # Only the stamp's write follows the question's post: that question was asked once.
        @($headings | Where-Object { $_ -like '🤖⏸*' }).Count | Should -Be $(if ($Write -eq 'questions_asked_at') { 1 } else { 0 })
        Assert-JourneyClean
    }

    It 'the <Write> write that fails once is saved by its retry, and the run ends as if it had not failed' -ForEach @(
        @{ Write = 'structured body';    Body = 'Visitors are greeted by name' }
        @{ Write = 'estimate';           Body = '"estimate":\s*2' }
        @{ Write = 'Agent Brief';        Body = 'AGENT-BRIEF:BEGIN' }
        @{ Write = 'questions';          Body = '"open_questions":\s*\[\s*\{' }
        @{ Write = 'readiness';          Body = '"refined":\s*\{\s*"done":\s*true' }
        @{ Write = 'Decisions section';  Body = 'DECISIONS:BEGIN' }
        @{ Write = 'questions_asked_at'; Body = '"questions_asked_at"' }
    ) {
        Add-RefineSteps
        Set-FakeGhFailure -Match 'PATCH repos/.*/issues/40 ' -Body $Body -Times 1 -Message 'gh: Bad Gateway (HTTP 502)'

        $null = Invoke-Orchestration -IssueNumber 40 -From refine

        Get-FakeStateLabel 40 | Should -Be 'human:decision' -Because (Get-JourneyStory 40)
        $carrier = Get-CarrierState 40
        @($carrier.open_questions).text | Should -Be @($script:Question.text)
        $carrier.questions_asked_at | Should -Not -BeNullOrEmpty
        $carrier.estimate | Should -Be 2
        (Get-FakeIssue 40).Body | Should -Match '### Waiting on you'
        @(Get-FakeCommentHeadings 40 | Where-Object { $_ -like '🤖⏸*' }) | Should -Be @('🤖⏸ Needs your decision — 1 question(s) before this can be built:')
        @($global:FakeGitHub.Sleeps) | Should -Be @(10)
        Assert-JourneyClean
    }

    It 'readiness not done with no question open: Request-Decisions refuses with a plain error and asks nothing' {
        $issue = Get-FakeIssue 40
        $issue.Body = New-PlannedIssueBody -Number 40 -Unplanned
        $before = $issue.Body

        $ended = InModuleScope Orchestrator {
            try { Request-Decisions -IssueNumber 40; $null } catch { Get-StageOutcome -ErrorRecord $_ }
        }

        $ended.Outcome | Should -Be 'failed' -Because 'a plain error: Invoke-Orchestration posts 🤖❌ and sets agent:failed'
        $ended.Reason | Should -BeLike '*no question is open*'
        Get-FakeComments 40 | Should -BeNullOrEmpty
        Get-FakeStateLabel 40 | Should -BeNullOrEmpty
        (Get-FakeIssue 40).Body | Should -Be $before
        Assert-JourneyClean
    }
}
