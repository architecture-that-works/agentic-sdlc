#Requires -Version 7.0
<#
.SYNOPSIS
    Guards the orchestrator's tokens in orchestrator.yml and template-update.yml: no secret
    sits in the workflow-level env, no installer step runs after a checkout that stored
    credentials in the same job, the App's private key reaches only its token step, no
    token is read from a secret that is not stored, and the board token reaches only the env
    of a run step of orchestrator.yml.

.DESCRIPTION
    The secrets are the one list, Secrets in .github/orchestrator/lib/Config.ps1, read
    through Get-OrchestratorSecretNames. For each workflow (template-update.yml when present):
    1. The top-level env: block must not contain an orchestrator secret.
    2. For each job, every step whose run block contains 'uv' or 'npm install' must
       appear before every actions/checkout step that does NOT include
       'persist-credentials: false' (a credentialed checkout), and carries no secret.
    3. A secret with a Step (the App's private key) is named only inside a step that
       uses that action — never in another step, a job's env or the workflow-level env.
    4. A secret that is not Stored (GH_TOKEN, filled from the App's token step) is never
       read as secrets.<name>.
    5. A Withheld secret (the board token) is named only as a key in the env of a step that
       runs a script (run:) — never at job level, in a step that uses an action, or in
       template-update.yml.
    Comment lines are not read.

    Exits 0 when every check passes; exits 1 with a descriptive message on failure.
#>

$ErrorActionPreference = 'Stop'

# The secret names come from the orchestrator module, imported only when it is not loaded yet.
if (-not (Get-Module Orchestrator)) { Import-Module "$PSScriptRoot/../orchestrator/Orchestrator.psd1" }
$secrets     = @(Get-OrchestratorSecretNames -Rows)
$secretNames = @($secrets | ForEach-Object { $_.Name })

# Resolve relative to repo root regardless of CWD
$repo = git rev-parse --show-toplevel 2>$null
if (-not $repo) { $repo = $PSScriptRoot | Split-Path -Parent | Split-Path -Parent | Split-Path -Parent }
$workflowPath = Join-Path $repo '.github' 'workflows' 'orchestrator.yml'

if (-not (Test-Path $workflowPath)) {
    Write-Error "orchestrator.yml not found at $workflowPath — restore .github/workflows/orchestrator.yml."
    exit 1
}

$failures = [System.Collections.Generic.List[string]]::new()
$workflows = @($workflowPath) + @(Join-Path $repo '.github' 'workflows' 'template-update.yml' | Where-Object { Test-Path $_ })

foreach ($path in $workflows) {
    $file  = Split-Path $path -Leaf
    # Comment lines are blanked, keeping the line numbers: a comment may name a secret.
    $lines = @(Get-Content $path | ForEach-Object { if ($_ -match '^\s*#') { '' } else { $_ } })

    # ── Check 1: no secret in the workflow-level env block ───────────────────────
    # The workflow-level env block starts at a line that is exactly "env:" (no indent)
    # and ends at the first line that starts a top-level key (also no indent, e.g. "jobs:").
    $inTopEnv = $false

    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($line -match '^env:\s*$') { $inTopEnv = $true; continue }
        if ($inTopEnv) {
            # A non-indented line ends the block
            if ($line -match '^[a-zA-Z]') { $inTopEnv = $false; continue }
            foreach ($secret in $secretNames) {
                if ($line -match "^\s+${secret}\s*:") {
                    $failures.Add("${file}: workflow-level env contains '$secret' at line $($i + 1) — move it to the env of the step that uses it")
                }
            }
        }
    }

    # ── Check 2: no installer step after a credentialed checkout in the same job ─
    # Parse jobs as ordered lists of steps, then verify relative ordering.
    #
    # A "credentialed checkout" is an actions/checkout step block that does NOT
    # contain the text "persist-credentials: false" within its own step block.
    # An "installer step" is any step whose run: block contains "uv" or "npm install".
    #
    # We parse by scanning for job and step boundaries in the YAML text.

    # Split into job sections (lines between job-name: and the next sibling or EOF).
    $jobPattern   = [regex]'^  (?!#)([a-zA-Z][a-zA-Z0-9_-]*):\s*$'
    $jobBoundaries = @()
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($jobPattern.IsMatch($lines[$i])) {
            $jobBoundaries += [pscustomobject]@{ Name = $jobPattern.Match($lines[$i]).Groups[1].Value; Start = $i }
        }
    }

    for ($j = 0; $j -lt $jobBoundaries.Count; $j++) {
        $jobName  = $jobBoundaries[$j].Name
        $jobStart = $jobBoundaries[$j].Start
        $jobEnd   = if ($j + 1 -lt $jobBoundaries.Count) { $jobBoundaries[$j + 1].Start - 1 } else { $lines.Count - 1 }
        $jobLines = $lines[$jobStart..$jobEnd]

        # Find step boundaries within the job (lines that match "      - " with 6 spaces).
        $stepPattern = [regex]'^      - '
        $stepStarts  = @()
        for ($k = 0; $k -lt $jobLines.Count; $k++) {
            if ($stepPattern.IsMatch($jobLines[$k])) { $stepStarts += $k }
        }

        $credentialedCheckoutIndices = [System.Collections.Generic.List[int]]::new()
        $installerIndices            = [System.Collections.Generic.List[int]]::new()

        for ($s = 0; $s -lt $stepStarts.Count; $s++) {
            $stepStart = $stepStarts[$s]
            $stepEndEx = if ($s + 1 -lt $stepStarts.Count) { $stepStarts[$s + 1] } else { $jobLines.Count }
            $stepBlock = $jobLines[$stepStart..($stepEndEx - 1)] -join "`n"

            $isCheckout       = $stepBlock -match 'actions/checkout'
            $hasNoCreds       = $stepBlock -match 'persist-credentials:\s*false'
            $isInstaller      = $stepBlock -match '\buv\b' -or $stepBlock -match 'npm install'

            if ($isCheckout -and -not $hasNoCreds) { $credentialedCheckoutIndices.Add($s) }
            if ($isInstaller) {
                $installerIndices.Add($s)
                # Check 2b: no known secret in an installer step's env block.
                foreach ($secret in $secretNames) {
                    if ($stepBlock -match "\b${secret}\s*:") {
                        $failures.Add(
                            "${file}: job '$jobName': installer step (index $s) has secret '$secret' in its env — remove it; an installer needs no secret"
                        )
                    }
                }
            }
        }

        foreach ($instIdx in $installerIndices) {
            foreach ($coIdx in $credentialedCheckoutIndices) {
                if ($instIdx -gt $coIdx) {
                    $failures.Add(
                        "${file}: job '$jobName': installer step (index $instIdx) appears after credentialed checkout (index $coIdx) — move the installer before the checkout, or set 'persist-credentials: false' on the checkout"
                    )
                }
            }
        }
    }

    # ── Check 3: a secret with a Step is named only inside a step using that action ─
    # Each line naming the secret must sit in a step block (from "      - " to the next one,
    # within a job) whose text uses the action. Outside any step — a job's env, the
    # workflow-level env — it is always out of place.
    $stepOf = @{}
    $current = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^      - ') { $current = $i }
        elseif ($lines[$i] -match '^ {0,4}\S') { $current = -1 }
        $stepOf[$i] = $current
    }
    # The text of the step line -Index sits in, '' outside any step.
    $stepText = {
        param([int]$Index)
        $start = $stepOf[$Index]
        if ($start -lt 0) { return '' }
        $end = $start + 1
        while ($end -lt $lines.Count -and $stepOf[$end] -eq $start) { $end++ }
        return $lines[$start..($end - 1)] -join "`n"
    }
    foreach ($secret in @($secrets | Where-Object { $_.Step })) {
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -notmatch "\b$($secret.Name)\b") { continue }
            if ((& $stepText $i) -notmatch "uses:\s*$([regex]::Escape($secret.Step))@") {
                $failures.Add("${file}: '$($secret.Name)' at line $($i + 1) is outside the $($secret.Step) step — only the step that makes the token may hold it")
            }
        }
    }

    # ── Check 4: a secret that is not stored is never read from the secrets ───────
    foreach ($secret in @($secrets | Where-Object { -not $_.Stored })) {
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match "secrets\.$($secret.Name)\b") {
                $failures.Add("${file}: line $($i + 1) reads secrets.$($secret.Name) — it is no stored secret: take it from the App's token step (steps.app-token.outputs.token)")
            }
        }
    }

    # ── Check 5: a withheld secret is only a key in the env of a run step ─────────
    # A step's env keys are the lines ten spaces deep under its `        env:`; the first
    # line at eight spaces or fewer ends the block.
    $inStepEnv = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^(        |      - )env:\s*$') { $inStepEnv = $true; continue }
        if ($lines[$i] -match '^ {0,8}\S') { $inStepEnv = $false }
        foreach ($secret in @($secrets | Where-Object { $_.Withheld -and $lines[$i] -match "\b$($_.Name)\b" })) {
            $step = & $stepText $i
            $allowed = $file -eq 'orchestrator.yml' -and $inStepEnv -and $lines[$i] -match "^          $($secret.Name)\s*:" -and
                $step -match '(?m)^(        |      - )run:' -and $step -notmatch '(?m)^(        |      - )uses:'
            if (-not $allowed) {
                $failures.Add("${file}: '$($secret.Name)' at line $($i + 1) is outside the env of a run step of orchestrator.yml — only a step that runs the orchestrator may hold it")
            }
        }
    }
}

if ($failures.Count -gt 0) {
    foreach ($msg in $failures) { Write-Host "FAIL: $msg" }
    exit 1
}

Write-Host 'check-token-scope: all assertions passed.'
exit 0
