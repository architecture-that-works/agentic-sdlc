#Requires -Version 7.0
<#
    Decision table — check-token-scope.ps1: no secret sits in orchestrator.yml's workflow-level
    env, and no installer step runs after a checkout that stored credentials in the same
    job, or with a secret in its own env; the App's private key is named only in a step
    that makes the token, however many such steps a job has; GH_TOKEN is never read from
    the secrets — in orchestrator.yml and in template-update.yml; the board token is named only
    in the env of a run step of orchestrator.yml. Each row writes one
    workflow, runs the check, and asserts the exit code and the violation it names.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
    $script:Check = 'check-token-scope.ps1'

    function New-Workflow {
        param([string]$Env = "  LOG: info`n", [string]$Steps)
        return "name: afk`non: push`nenv:`n$Env" + "jobs:`n  build:`n    runs-on: ubuntu-latest`n    steps:`n$Steps"
    }
    $script:Install  = "      - name: Install`n        run: uv sync`n"
    $script:Checkout = "      - uses: actions/checkout@v4`n"
    $script:Clean    = "      - uses: actions/checkout@v4`n        with:`n          persist-credentials: false`n"
    $script:Token    = "      - id: app-token`n        uses: actions/create-github-app-token@0123456789abcdef0123456789abcdef01234567 # v3`n" +
                       "        with:`n          client-id: `${{ vars.GH_APP_CLIENT_ID }}`n" +
                       "          private-key: `${{ secrets.GH_APP_PRIVATE_KEY }}`n"
    $script:UseToken = "      - name: Comment`n        env:`n          GH_TOKEN: `${{ steps.app-token.outputs.token }}`n        run: gh issue comment 1 --body hi`n"
    $script:StoredToken = "      - name: Comment`n        env:`n          GH_TOKEN: `${{ secrets.GH_TOKEN }}`n        run: gh issue comment 1 --body hi`n"
    $script:Board    = "      - name: Move`n        env:`n          GH_BOARD_TOKEN: `${{ secrets.GH_BOARD_TOKEN }}`n        run: pwsh move.ps1`n"
}

Describe 'Decision: check-token-scope' {
    AfterEach { Remove-CheckRepo $script:root }

    It '<Case> — exit <Exit>' -ForEach @(
        @{ Case = 'the installer runs before the checkout'; Exit = 0; Shape = 'install,checkout' }
        @{ Case = 'the installer runs after a checkout without credentials'; Exit = 0; Shape = 'clean,install' }
        @{ Case = 'the installer runs after a credentialed checkout'; Exit = 1; Shape = 'checkout,install'
           Line = "job 'build': installer step (index 1) appears after credentialed checkout (index 0)" }
        @{ Case = 'a secret (GH_TOKEN) in the workflow-level env'; Exit = 1; Shape = 'install,checkout'; Env = "  GH_TOKEN: x`n"
           Line = "workflow-level env contains 'GH_TOKEN'" }
        @{ Case = 'an installer step with a secret in its env'; Exit = 1; Shape = 'secret-install,checkout'
           Line = "installer step (index 0) has secret 'GH_TOKEN' in its env" }
        @{ Case = 'the private key only in the step that makes the token, its token passed on'; Exit = 0; Shape = 'token,install,clean,use-token' }
        # The implement job signs in a second time after its build step (#665).
        @{ Case = 'two token steps in one job, a build between them, each token passed on'; Exit = 0; Shape = 'token,install,clean,use-token,token-again,use-token-again' }
        @{ Case = 'two token steps in one job and the private key in the build between them'; Exit = 1; Shape = 'token,key-elsewhere,token-again'
           Line = "'GH_APP_PRIVATE_KEY' at line 16 is outside the actions/create-github-app-token step" }
        @{ Case = 'the private key in another step''s env'; Exit = 1; Shape = 'token,key-elsewhere'
           Line = "'GH_APP_PRIVATE_KEY' at line 16 is outside the actions/create-github-app-token step" }
        @{ Case = 'the private key in the workflow-level env'; Exit = 1; Shape = 'token'; Env = "  GH_APP_PRIVATE_KEY: x`n"
           Line = "workflow-level env contains 'GH_APP_PRIVATE_KEY'" }
        @{ Case = 'the private key in a job''s env'; Exit = 1; Shape = 'token'; JobEnv = 'GH_APP_PRIVATE_KEY'
           Line = "'GH_APP_PRIVATE_KEY' at line 9 is outside the actions/create-github-app-token step" }
        @{ Case = 'GH_TOKEN read from the secrets'; Exit = 1; Shape = 'token,stored-token'
           Line = 'reads secrets.GH_TOKEN — it is no stored secret' }
        @{ Case = 'GH_TOKEN read from the secrets in template-update.yml'; Exit = 1; Shape = 'token,use-token'; Update = 'stored-token'
           Line = 'template-update.yml: line 9 reads secrets.GH_TOKEN' }
        @{ Case = 'the board token in the env of a run step'; Exit = 0; Shape = 'token,install,clean,board' }
        @{ Case = 'the board token in the workflow-level env'; Exit = 1; Shape = 'token'; Env = "  GH_BOARD_TOKEN: x`n"
           Line = "workflow-level env contains 'GH_BOARD_TOKEN'" }
        @{ Case = 'the board token in a job''s env'; Exit = 1; Shape = 'token'; JobEnv = 'GH_BOARD_TOKEN'
           Line = "'GH_BOARD_TOKEN' at line 9 is outside the env of a run step" }
        @{ Case = 'the board token in an installer step'; Exit = 1; Shape = 'board-install'
           Line = "installer step (index 0) has secret 'GH_BOARD_TOKEN' in its env" }
        @{ Case = 'the board token in a step that uses an action'; Exit = 1; Shape = 'board-token-step'
           Line = "'GH_BOARD_TOKEN' at line 12 is outside the env of a run step" }
        @{ Case = 'the board token written into a run step''s script'; Exit = 1; Shape = 'board-script'
           Line = "'GH_BOARD_TOKEN' at line 10 is outside the env of a run step" }
        @{ Case = 'the board token in template-update.yml'; Exit = 1; Shape = 'token'; Update = 'board'
           Line = "template-update.yml: 'GH_BOARD_TOKEN' at line 9 is outside the env of a run step" }
        @{ Case = 'a comment naming the private key and GH_TOKEN''s secret'; Exit = 0; Shape = 'token'
           Env = "  # GH_APP_PRIVATE_KEY and secrets.GH_TOKEN are named in a comment only`n  LOG: info`n" }
    ) {
        $steps = @($Shape -split ',' | ForEach-Object {
            switch ($_) {
                'install'        { $script:Install }
                'checkout'       { $script:Checkout }
                'clean'          { $script:Clean }
                'secret-install' { "      - name: Install`n        env:`n          GH_TOKEN: x`n        run: uv sync`n" }
                'token'          { $script:Token }
                'use-token'      { $script:UseToken }
                'token-again'    { $script:Token.Replace('id: app-token', 'id: app-token-save') }
                'use-token-again' { $script:UseToken.Replace('steps.app-token.', 'steps.app-token-save.') }
                'key-elsewhere'  { "      - name: Sign`n        env:`n          KEY: `${{ secrets.GH_APP_PRIVATE_KEY }}`n        run: echo signed`n" }
                'stored-token'   { $script:StoredToken }
                'board'          { $script:Board }
                'board-install'  { $script:Board.Replace('run: pwsh', 'run: uv sync; pwsh') }
                'board-token-step' { "      - id: board`n        uses: actions/create-github-app-token@0123456789abcdef0123456789abcdef01234567 # v3`n        env:`n          GH_BOARD_TOKEN: `${{ secrets.GH_BOARD_TOKEN }}`n" }
                'board-script'   { "      - name: Move`n        run: echo `${{ secrets.GH_BOARD_TOKEN }}`n" }
            }
        }) -join ''
        $workflow = if ($Env) { New-Workflow -Env $Env -Steps $steps } else { New-Workflow -Steps $steps }
        if ($JobEnv) { $workflow = $workflow.Replace("    runs-on: ubuntu-latest`n", "    runs-on: ubuntu-latest`n    env:`n      KEY: `${{ secrets.$JobEnv }}`n") }
        $files = @{ '.github/workflows/orchestrator.yml' = $workflow }
        if ($Update) {
            $files['.github/workflows/template-update.yml'] = "name: update`non: push`njobs:`n  update:`n    runs-on: ubuntu-latest`n    steps:`n" +
                $(if ($Update -eq 'board') { $script:Board } else { $script:StoredToken })
        }
        $script:root = New-CheckRepo -Check $script:Check -Files $files

        $run = Invoke-CheckScript -Root $script:root -Check $script:Check

        $run.Exit | Should -Be $Exit -Because $run.Output
        if ($Line) { $run.Output | Should -Match ([regex]::Escape($Line)) }
    }

    It 'stops, naming the file, when orchestrator.yml is missing' {
        $script:root = New-CheckRepo -Check $script:Check

        $run = Invoke-CheckScript -Root $script:root -Check $script:Check

        $run.Exit | Should -Be 1
        $run.Output | Should -Match 'orchestrator\.yml not found'
    }
}
