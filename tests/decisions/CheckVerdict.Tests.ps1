#Requires -Version 7.0
<#
    Decision table — ship's verdict on the checks of the commit it pushed: green (merge),
    failed (a failed attempt naming the checks), or not passed at the ceiling (missing or
    still running: nothing is merged). One row per class of check runs and per boundary
    (a conclusion of the same class shares a row); each row calls
    the decision, Get-CheckVerdict, in the module's scope on the commit's job records held
    in memory, and asserts the verdict. The Build journey carries each verdict end to end.

    The required check names are RequiredChecks in lib/Config.ps1; the rows name a check
    only to fail or drop it.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')
    $script:Sha = 'a' * 40

    # The jobs of commit $Sha, as GitHub lists them: every required check concludes success
    # (one job each) unless -Conclusions names another conclusion ($null: still running) or
    # -Missing drops it; each -Runs entry is one more job — Age 'older' than the required
    # jobs (a lower id; default newer), OtherCommit on another commit, Status as GitHub
    # reports it beside the conclusion, Workflow 'second' in a second workflow run (one
    # more job of the commit, like any other).
    function New-CommitJobs {
        param([hashtable]$Conclusions = @{}, [string[]]$Missing = @(), [object[]]$Runs = @())
        $i = 0
        $required = @(Get-OrchestratorSetting -Name RequiredChecks | Where-Object { $_ -notin $Missing } | ForEach-Object {
            $i++
            $conclusion = if ($Conclusions.ContainsKey($_)) { $Conclusions[$_] } else { 'success' }
            [pscustomobject]@{ id = 2000 + $i; name = $_; head_sha = $script:Sha; conclusion = $conclusion
                               status = if ($null -eq $conclusion) { 'in_progress' } else { 'completed' } }
        })
        $i = 0
        $extra = @(foreach ($r in $Runs) {
            $i++
            [pscustomobject]@{
                id = if ($r.Age -eq 'older') { 1000 + $i } else { 3000 + $i }; name = $r.Name; conclusion = $r.Conclusion
                head_sha = if ($r.OtherCommit) { 'f' * 40 } else { $script:Sha }
                status = if ($r.Status) { $r.Status } else { 'completed' }
            }
        })
        return @($extra) + @($required)
    }
}

Describe 'Decision: the checks on the pushed commit' {
    It '<Case>: <Verdict>' -ForEach @(
        @{ Case = 'every required check passed';                       Verdict = 'merged' }
        @{ Case = 'eval skipped, every other passed';                  Verdict = 'merged'; Conclusions = @{ eval = 'skipped' } }
        @{ Case = 'an older failed run, the newest passed';            Verdict = 'merged'; Runs = @(@{ Name = 'test'; Conclusion = 'failure'; Age = 'older' }) }
        @{ Case = 'a run reported in progress with a success';         Verdict = 'merged'; Missing = @('lint'); Runs = @(@{ Name = 'lint'; Conclusion = 'success'; Status = 'in_progress' }) }
        @{ Case = 'a required check passed in a second workflow run';  Verdict = 'merged'; Missing = @('eval'); Runs = @(@{ Name = 'eval'; Conclusion = 'success'; Workflow = 'second' }) }
        @{ Case = 'a failed run on another commit';                    Verdict = 'merged'; Runs = @(@{ Name = 'audit'; Conclusion = 'failure'; OtherCommit = $true }) }
        @{ Case = 'required checks failed, were cancelled or timed out'; Verdict = 'failed: test, lint, audit'; Conclusions = @{ test = 'failure'; lint = 'cancelled'; audit = 'timed_out' } }
        @{ Case = 'a check that is not required failed';               Verdict = 'failed: docs'; Runs = @(@{ Name = 'docs'; Conclusion = 'failure' }) }
        @{ Case = 'an older passed run, the newest failed';            Verdict = 'failed: typecheck'; Runs = @(@{ Name = 'typecheck'; Conclusion = 'failure' }); Conclusions = @{ typecheck = 'success' } }
        @{ Case = 'a required check has no run';                       Verdict = 'not passed: eval (not reported)'; Missing = @('eval') }
        @{ Case = 'a required check passed only on another commit';    Verdict = 'not passed: checks (not reported)'; Missing = @('checks'); Runs = @(@{ Name = 'checks'; Conclusion = 'success'; OtherCommit = $true }) }
        @{ Case = 'required checks still running or neutral';          Verdict = 'not passed: audit, typecheck (not passed)'; Conclusions = @{ audit = $null; typecheck = 'neutral' } }
    ) {
        $jobs = @{}
        if ($Conclusions) { $jobs.Conclusions = $Conclusions }
        if ($Missing)     { $jobs.Missing = $Missing }
        if ($Runs)        { $jobs.Runs = $Runs }
        $call = @{ RequiredNames = @(Get-OrchestratorSetting -Name RequiredChecks); CheckRuns = @(New-CommitJobs @jobs); Sha = $script:Sha }

        $result = InModuleScope Orchestrator -Parameters $call { param($RequiredNames, $CheckRuns, $Sha)
            Get-CheckVerdict -RequiredNames $RequiredNames -CheckRuns $CheckRuns -Sha $Sha }

        $because = "the verdict was $($result | Select-Object State, Failed, Missing, Pending | ConvertTo-Json -Compress)"
        # The check names a verdict holds, in any order.
        $names = { param($List) @($List -split ',\s*' | Sort-Object) }
        switch -Regex ($Verdict) {
            '^merged$' {
                $result.State | Should -Be 'green' -Because $because
            }
            '^failed: (?<name>.+)$' {
                $expected = & $names $Matches.name
                $result.State | Should -Be 'failed' -Because $because
                @($result.Failed | Sort-Object) | Should -Be $expected -Because $because
            }
            '^not passed: (?<name>[^(]+) \(not reported\)$' {
                $expected = & $names $Matches.name
                $result.State | Should -Be 'missing' -Because $because
                @($result.Missing | Sort-Object) | Should -Be $expected -Because $because
            }
            '^not passed: (?<name>[^(]+) \(not passed\)$' {
                $expected = & $names $Matches.name
                $result.State | Should -Be 'pending' -Because $because
                @($result.Pending | Sort-Object) | Should -Be $expected -Because $because
            }
            default { throw "No outcome for the verdict '$Verdict'." }
        }
    }
}

Describe 'Decision: jobs a re-run superseded are ignored' {
    It '<Case>: <State>' -ForEach @(
        @{ Case = 'a superseded failed job alone';                    State = 'missing'; Extra = @();                                                         Superseded = @(9001) }
        @{ Case = 'a superseded failed job and a newer passing job';  State = 'green';   Extra = @(@{ id = 9100; conclusion = 'success' });                  Superseded = @(9001) }
        @{ Case = 'a superseded failed job and a newer failing job';  State = 'failed';  Extra = @(@{ id = 9100; conclusion = 'failure' });                  Superseded = @(9001) }
        @{ Case = 'a failed job and no superseded ids';               State = 'failed';  Extra = @();                                                         Superseded = @() }
    ) {
        $required = @(Get-OrchestratorSetting -Name RequiredChecks)
        $jobs = @(foreach ($name in ($required | Select-Object -Skip 1)) {
            [pscustomobject]@{ id = 2000 + $required.IndexOf($name); name = $name; head_sha = $script:Sha; conclusion = 'success'; status = 'completed' } })
        $jobs += [pscustomobject]@{ id = 9001; name = $required[0]; head_sha = $script:Sha; conclusion = 'failure'; status = 'completed' }
        foreach ($e in $Extra) { $jobs += [pscustomobject]@{ id = $e.id; name = $required[0]; head_sha = $script:Sha; conclusion = $e.conclusion; status = 'completed' } }
        $call = @{ RequiredNames = $required; CheckRuns = $jobs; Sha = $script:Sha; Superseded = [long[]]$Superseded }

        $result = InModuleScope Orchestrator -Parameters $call { param($RequiredNames, $CheckRuns, $Sha, $Superseded)
            Get-CheckVerdict -RequiredNames $RequiredNames -CheckRuns $CheckRuns -Sha $Sha -SupersededJobIds $Superseded }

        $result.State | Should -Be $State
    }
}
