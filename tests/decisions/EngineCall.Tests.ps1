#Requires -Version 7.0
<#
    Decision table — the engine call: how Invoke-EngineTask (engines/Claude.ps1) starts
    the Claude CLI, how it reads the way a run ended (finished, out of turns, a spent
    usage allowance with the time the engine says work may resume, no checked answer,
    failed — retried or not), and what it reports the run did (the reply, the checked
    answer, the tools called, the edits the engine refused).

    Every journey replaces this function with the fake engine, so here it runs for real
    against the stand-in CLI (tests/fakes/Cli.ps1), entered at the seam itself
    (Invoke-EngineAtSeam). Each row scripts what the CLI prints and asserts the command
    line it was started with (an agentic call with the web tool, bounded to the approved
    documentation sites of the AllowedWebDomains setting), how many times, the back-off
    between starts, and the returned object. The model a task runs on is the model table's (ModelTier.Tests.ps1).
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
}

Describe 'Decision: the engine call' {
    BeforeEach { $script:repo = Start-Journey -Name "Decision: $($____Pester.CurrentTest.Name)" -RealEngine }
    AfterEach {
        Remove-FakeCli
        Stop-Journey $script:repo
    }

    Context 'how the CLI is started' {
        It 'an agentic call names the model, the tools twice with the web tool, the turn budget and the schema' {
            $null = New-FakeCli -Attempts @(@{ Lines = @(New-CliResult @{ subtype = 'success'; result = 'done'; structured_output = @{} }) })
            Install-FakeCli

            $run = Invoke-EngineAtSeam @{ Task = 'Review'; Prompt = 'look at this'; Label = 'Review'; Tools = @('Read', 'Glob', 'Grep'); MaxTurns = 35; Schema = '{"type":"object"}' }

            @(Get-FakeCliCalls).Count | Should -Be 1
            $call = (Get-FakeCliCalls)[0]
            $call.Argv[0] | Should -Be '-p'
            Get-FakeCliFlag $call '--model' | Should -Not -BeNullOrEmpty
            # The approved sites are the setting's (read from its list file), never copied here.
            $sites = @(Get-EngineSetting -Name AllowedWebDomains)
            $sites | Should -Not -BeNullOrEmpty
            $rules = @($sites | ForEach-Object { "WebFetch(domain:$_)" })
            Get-FakeCliFlag $call '--tools' | Should -Be 'Read,Glob,Grep,WebFetch'
            Get-FakeCliFlag $call '--allowedTools' | Should -Be ((@('Read', 'Glob', 'Grep') + $rules) -join ',')
            $allowed = @((Get-FakeCliFlag $call '--allowedTools') -split ',')
            $allowed | Should -Not -Contain 'WebFetch' -Because 'the web tool is approved per site only'
            @($allowed | Where-Object { $_ -like 'WebFetch(*' }) | Should -HaveCount $sites.Count
            $call.Argv -join ' ' | Should -Not -Match 'WebSearch'
            Get-FakeCliFlag $call '--max-turns' | Should -Be '35'
            Get-FakeCliFlag $call '--json-schema' | Should -Be '{"type":"object"}'
            Get-FakeCliFlag $call '--output-format' | Should -Be 'stream-json'
            $call.Argv | Should -Contain '--verbose'
            $call.Prompt | Should -Be 'look at this'
            $run.Outcome | Should -Be 'finished'
            $run.Reply | Should -Be 'done'
        }

        It 'a one-shot call starts with no tools, no turn budget and no schema' {
            $null = New-FakeCli -Attempts @(@{ Lines = @(New-CliResult @{ subtype = 'success'; result = 'feat: x' }) })
            Install-FakeCli

            $run = Invoke-EngineAtSeam @{ Task = 'CommitMessage'; Prompt = 'diff'; Label = 'Commit message' }

            $call = (Get-FakeCliCalls)[0]
            Get-FakeCliFlag $call '--tools' | Should -Be '' -Because 'a one-shot call gets no web tool either'
            $call.Argv | Should -Not -Contain '--allowedTools'
            $call.Argv | Should -Not -Contain '--max-turns'
            $call.Argv | Should -Not -Contain '--json-schema'
            $run.Reply | Should -Be 'feat: x'
            $run.Answer | Should -BeNullOrEmpty
        }

        It 'a one-shot call with a schema starts with no tools and no turn budget, and returns the checked answer' {
            $null = New-FakeCli -Attempts @(@{ Lines = @(New-CliResult @{ subtype = 'success'; result = ''; structured_output = @{ answers = @() } }) })
            Install-FakeCli

            $run = Invoke-EngineAtSeam @{ Task = 'Refine'; Prompt = 'reply'; Label = 'Answer check'; Schema = '{"type":"object"}' }

            $call = (Get-FakeCliCalls)[0]
            Get-FakeCliFlag $call '--tools' | Should -Be ''
            $call.Argv | Should -Not -Contain '--max-turns'
            Get-FakeCliFlag $call '--json-schema' | Should -Be '{"type":"object"}'
            $run.Outcome | Should -Be 'finished'
            $run.Answer | Should -Not -BeNullOrEmpty
        }

        It 'refuses <Case> before the CLI starts' -ForEach @(
            @{ Case = 'one of tools and a turn budget without the other'; Arguments = @{ Tools = @('Read') }; Message = '*-Tools and -MaxTurns come together*' }
            @{ Case = 'a turn budget of 0';          Arguments = @{ Tools = @('Read'); MaxTurns = 0 };  Message = '*-MaxTurns must be a positive turn budget*' }
        ) {
            $null = New-FakeCli
            Install-FakeCli

            { Invoke-EngineAtSeam (@{ Task = 'Review'; Prompt = 'p'; Label = 'Review' } + $Arguments) } | Should -Throw $Message

            Get-FakeCliCalls | Should -BeNullOrEmpty
        }
    }

    Context 'how a run ends' {
        It '<Case>: <Outcome> after <Starts> start(s)' -ForEach @(
            @{ Case = 'a successful run'; Outcome = 'finished'; Starts = 1; Sleeps = @(); Cause = $null
               Attempts = @(@{ Result = @{ subtype = 'success'; result = 'done' } }) }
            @{ Case = 'a run that ends on its turn budget'; Outcome = 'max_turns'; Starts = 1; Sleeps = @(); Cause = '*ran out of turns (30)*'
               Attempts = @(@{ Result = @{ subtype = 'error_max_turns'; is_error = $true }; Exit = 1 }) }
            @{ Case = 'a failed start, then an answer'; Outcome = 'finished'; Starts = 2; Sleeps = @(20); Cause = $null
               Attempts = @(@{ Lines = @('API Error: 529 overloaded'); Exit = 1 }, @{ Result = @{ subtype = 'success'; result = 'done' } }) }
            @{ Case = 'a CLI that keeps failing'; Outcome = 'failed'; Starts = 3; Sleeps = @(20, 40); Cause = '*exited 1 after 3 attempt(s)*'
               Attempts = @(@{ Lines = @('boom'); Exit = 1 }) }
            @{ Case = 'a spent usage allowance'; Outcome = 'usage_limit'; Starts = 1; Sleeps = @(); Cause = '*usage limit*'
               Attempts = @(@{ Result = @{ subtype = 'success'; is_error = $true; result = 'Claude AI usage limit reached|1900000000' }; Exit = 1 }) }
            @{ Case = 'a CLI that cannot start'; Outcome = 'failed'; Starts = 1; Sleeps = @(); Cause = '*the engine CLI could not run*'
               Attempts = @(@{ Throw = "The term 'claude' is not recognized" }) }
            @{ Case = 'a run that gives no result'; Outcome = 'failed'; Starts = 1; Sleeps = @(); Cause = '*the engine gave no result*'
               Attempts = @(@{ Lines = @('just prose'); Exit = 0 }) }
        ) {
            $null = New-FakeCli -Attempts $Attempts
            Install-FakeCli

            $run = Invoke-EngineAtSeam @{ Task = 'Review'; Prompt = 'p'; Label = 'Review'; Tools = @('Read'); MaxTurns = 30 }

            $run.Outcome | Should -Be $Outcome -Because "$($run.Cause)"
            @(Get-FakeCliCalls).Count | Should -Be $Starts
            @(Get-FakeCliSleeps) | Should -Be $Sleeps
            if ($Cause) { $run.Cause | Should -BeLike $Cause } else { $run.Cause | Should -BeNullOrEmpty }
            if ($Outcome -ne 'usage_limit') { $run.ResumeAt | Should -BeNullOrEmpty }
        }

        It '"<Kind>" is a spent allowance: usage_limit, resuming at <Resume>' -ForEach @(
            @{ Kind = '<usage limit text>|<epoch in 2h>';                Resume = 'the epoch' }
            @{ Kind = 'limit reached · resets <hour>';                   Resume = 'that hour' }
            @{ Kind = 'Usage limit reached. Resets at <hh:mm>';          Resume = 'that minute' }
            @{ Kind = 'your session limit resets <hour>';                Resume = 'that hour' }
            @{ Kind = "You've hit your team's limit · resets <hour>";    Resume = 'that hour' }
            @{ Kind = 'rate_limit_error';                                Resume = 'no time' }
        ) {
            $now  = (Get-Date).ToUniversalTime()
            $hour = $now.AddHours(3)
            $at   = $now.AddMinutes(90)
            $h12  = $hour.Hour % 12; if ($h12 -eq 0) { $h12 = 12 }
            $text = $Kind.Replace('<usage limit text>|<epoch in 2h>', (Get-CliUsageLimitText -ResetsAt $now.AddHours(2))).
                          Replace('<usage limit text>', (Get-CliUsageLimitText)).
                          Replace('<hour>', "$h12$(if ($hour.Hour -lt 12) { 'am' } else { 'pm' })").
                          Replace('<hh:mm>', $at.ToString('HH:mm'))
            $null = New-FakeCli -Attempts @(@{ Lines = @($text); Result = @{ subtype = 'success'; is_error = $true; result = $text }; Exit = 1 })
            Install-FakeCli

            $run = Invoke-EngineAtSeam @{ Task = 'ImplementSmall'; Prompt = 'p'; Label = 'Implement'; Tools = @('Edit'); MaxTurns = 5 }

            $run.Outcome | Should -Be 'usage_limit' -Because "the engine said '$text'"
            @(Get-FakeCliCalls).Count | Should -Be 1 -Because 'a spent allowance is not retried'
            $expected = switch ($Resume) {
                'the epoch'   { $now.AddHours(2) }
                'that hour'   { $hour.Date.AddHours($hour.Hour) }
                'that minute' { $at.Date.AddHours($at.Hour).AddMinutes($at.Minute) }
                'no time'     { $null }
            }
            if ($null -eq $expected) {
                $run.ResumeAt | Should -BeNullOrEmpty -Because 'the engine named no time; how long to wait is the orchestrator''s'
            } else {
                [math]::Abs(($run.ResumeAt - $expected).TotalMinutes) | Should -BeLessOrEqual 1 -Because "the engine said '$text'"
                $run.ResumeAt.Kind | Should -Be 'Utc'
            }
        }

        It '"<Text>" is not a spent allowance: failed' -ForEach @(
            @{ Text = 'Error: Invalid API key · Please run /login' }
            @{ Text = 'Could not hit your endpoint. Retrying later. Note: the request size limit is 10MB' }
        ) {
            $null = New-FakeCli -Attempts @(@{ Lines = @($Text); Exit = 0 })
            Install-FakeCli

            $run = Invoke-EngineAtSeam @{ Task = 'EngineCheck'; Prompt = 'ping'; Label = 'Engine check' }

            $run.Outcome | Should -Be 'failed'
            $run.ResumeAt | Should -BeNullOrEmpty
        }

        It 'reads no usage-limit wording from a run that <Case>' -ForEach @(
            @{ Case = 'succeeded';                 Outcome = 'finished'
               Event = @{ subtype = 'success'; result = 'The usage limit page now says: limit reached' }; Exit = 0 }
            @{ Case = 'ended on its turn budget'; Outcome = 'max_turns'
               Event = @{ subtype = 'error_max_turns'; is_error = $true; result = 'Claude AI usage limit reached' }; Exit = 1 }
        ) {
            $null = New-FakeCli -Attempts @(@{ Result = $Event; Exit = $Exit })
            Install-FakeCli

            $run = Invoke-EngineAtSeam @{ Task = 'Review'; Prompt = 'p'; Label = 'Review'; Tools = @('Read'); MaxTurns = 30 }

            $run.Outcome | Should -Be $Outcome
            $run.ResumeAt | Should -BeNullOrEmpty
        }

        It 'a call that keeps failing keeps what the CLI printed' {
            $null = New-FakeCli -Attempts @(@{ Lines = @('boom'); Exit = 1 })
            Install-FakeCli

            $run = Invoke-EngineAtSeam @{ Task = 'Plan'; Prompt = 'p'; Label = 'Plan' }

            $run.Output | Should -Match 'boom'
        }

        It 'a call for a checked answer ends on no_answer, once, when <Case>' -ForEach @(
            @{ Case = 'the result holds no answer'; Exit = 0; Cause = '*no structured_output*'
               Event = @{ subtype = 'success'; result = 'APPROVED' } }
            @{ Case = 'the engine gave up on the answer'; Exit = 1; Cause = '*error_max_structured_output_retries*'
               Event = @{ subtype = 'error_max_structured_output_retries'; is_error = $true } }
        ) {
            $null = New-FakeCli -Attempts @(@{ Result = $Event; Exit = $Exit })
            Install-FakeCli

            $run = Invoke-EngineAtSeam @{ Task = 'Review'; Prompt = 'p'; Label = 'Review'; Tools = @('Read'); MaxTurns = 30; Schema = '{}' }

            $run.Outcome | Should -Be 'no_answer'
            $run.Cause | Should -BeLike $Cause
            @(Get-FakeCliCalls).Count | Should -Be 1
            $run.Answer | Should -BeNullOrEmpty
        }
    }

    Context 'what the run did' {
        It 'reports the refused file edits, repo-relative, and no refused command or fetch' {
            $denials = @(
                @{ tool_name = 'Bash'; tool_input = @{ command = 'rm -rf .claude' } }
                @{ tool_name = 'WebFetch'; tool_input = @{ url = 'https://example.com/'; prompt = 'read it' } }
                @{ tool_name = 'Edit'; tool_input = @{ file_path = (Join-Path (Get-Location).ProviderPath '.devcontainer/x.json') } }
                @{ tool_name = 'Write'; tool_input = @{ file_path = '.mcp.json' } }
                @{ tool_name = 'NotebookEdit'; tool_input = @{ notebook_path = './nb.ipynb' } }
                @{ tool_name = 'Edit'; tool_input = @{ file_path = '.mcp.json' } }
            )
            $null = New-FakeCli -Attempts @(@{ Lines = @(New-CliResult @{ subtype = 'success'; result = 'done'; permission_denials = $denials }) })
            Install-FakeCli

            $run = Invoke-EngineAtSeam @{ Task = 'ImplementSmall'; Prompt = 'p'; Label = 'Implement'; Tools = @('Edit'); MaxTurns = 5 }

            @($run.RefusedEdits) | Should -Be @('.devcontainer/x.json', '.mcp.json', 'nb.ipynb')
            $run.Outcome | Should -Be 'finished' -Because 'a refused fetch does not end the run'
        }

        It 'reports no refused edit when the run has no result' {
            $null = New-FakeCli -Attempts @(@{ Lines = @(); Exit = 0 })
            Install-FakeCli

            $run = Invoke-EngineAtSeam @{ Task = 'ImplementSmall'; Prompt = 'p'; Label = 'Implement'; Tools = @('Edit'); MaxTurns = 5 }

            @($run.RefusedEdits) | Should -BeNullOrEmpty
        }

        It 'passes each tool call to the caller as it streams, without the engine''s own answer tool' {
            $null = New-FakeCli -Attempts @(@{ Lines = @(
                (@{ type = 'system'; subtype = 'init' } | ConvertTo-Json -Compress)
                (New-CliAssistant @(@{ type = 'text'; text = 'Reading first.' }, (New-CliToolUse Read @{ file_path = 'AGENTS.md' }), (New-CliToolUse Bash @{ command = 'uv run pytest' })))
                (New-CliAssistant @((New-CliToolUse StructuredOutput @{ verdict = 'approved' })))
                (New-CliResult @{ subtype = 'success'; structured_output = @{ verdict = 'x' } })
            ) })
            Install-FakeCli
            $global:EngineCallSeen = [System.Collections.Generic.List[string]]::new()

            $run = Invoke-EngineAtSeam @{ Task = 'Review'; Prompt = 'p'; Label = 'Review'; Tools = @('Read', 'Bash'); MaxTurns = 5; Schema = '{}'
                OnToolCall = { param($call) $global:EngineCallSeen.Add("$($call.Name)=$($call.Input.file_path)$($call.Input.command)"); 'ignored output' } }

            @($run.ToolsCalled) | Should -Be @('Read', 'Bash')
            @($global:EngineCallSeen) | Should -Be @('Read=AGENTS.md', 'Bash=uv run pytest')
            $run.Answer.verdict | Should -Be 'x'
        }

        It 'starts without the board token on every attempt, readable meanwhile, and puts it back when the CLI <Case>' -ForEach @(
            @{ Case = 'fails, then finishes'; Attempts = { @{ Lines = @(New-CliAssistant (New-CliToolUse 'Read')); Exit = 1 }; @{ Result = @{ subtype = 'success'; result = 'done' } } }; Starts = 2 }
            @{ Case = 'cannot start';         Attempts = { @{ Throw = 'claude: command not found' } }; Starts = 1 }
        ) {
            $env:GH_BOARD_TOKEN = 'board-token'
            $null = New-FakeCli -Attempts @(& $Attempts)
            $seen = [System.Collections.Generic.List[string]]::new()

            $null = Invoke-EngineAtSeam @{
                Task = 'ImplementSmall'; Prompt = 'p'; Label = 'L'; Tools = @('Read'); MaxTurns = 3
                OnToolCall = { $seen.Add("$(& (Get-Module Orchestrator) { Get-SecretValue -Name 'GH_BOARD_TOKEN' })") }
            }

            $calls = @(Get-FakeCliCalls)
            $calls.Count | Should -Be $Starts
            foreach ($call in $calls) { $call.Withheld | Should -BeNullOrEmpty }
            if ($Starts -eq 2) { @($seen) | Should -Be @('board-token') -Because 'the orchestrator still needs it in a callback' }
            $env:GH_BOARD_TOKEN | Should -Be 'board-token'
        }

        It 'drops the CLI''s workspace-trust noise from what it printed, and keeps a real warning' {
            $null = New-FakeCli -Attempts @(@{ Lines = @(
                'Warning: permissions.allow entries are ignored on an untrusted workspace'
                'set hasTrustDialogAccepted to trust it'
                'a real warning'
                (New-CliResult @{ subtype = 'success'; result = 'feat: y' })
            ) })
            Install-FakeCli

            $run = Invoke-EngineAtSeam @{ Task = 'CommitMessage'; Prompt = 'p'; Label = 'Commit' }

            $run.Output | Should -Not -Match 'permissions\.allow|hasTrustDialogAccepted'
            $run.Output | Should -Match 'a real warning'
            $run.Reply | Should -Be 'feat: y'
        }
    }
}
