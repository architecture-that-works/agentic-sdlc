#Requires -Version 7.0
<#
    Decision table — the dependency audit's decision (.github/orchestrator/AuditDecision.ps1,
    dot-sourced by audit.ps1): reading the accepted-advisories list, reading pip-audit's
    `--format json` report, and which findings and entries fail the audit. Each row hands the
    pure functions in-memory input: the lines of a list, the text of a stored report, today's
    date. The decision is not in the module, so the table needs neither the module nor the fakes.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../../.github/orchestrator/AuditDecision.ps1')

    # A stored pip-audit 2.10 report: one pillow finding with no fixed release, a clean
    # dependency, and one pip-audit could not audit.
    $script:Report = @'
{"dependencies": [
  {"name": "agentic-sdlc", "skip_reason": "Dependency not found on PyPI and could not be audited"},
  {"name": "certifi", "version": "2026.10.23", "vulns": []},
  {"name": "pillow", "version": "13.0.0", "vulns": [
    {"id": "PYSEC-2026-1", "fix_versions": [], "aliases": ["CVE-2026-137940", "GHSA-abcd-efgh-ijkl"], "description": "x"}
  ]}
], "fixes": []}
'@
    $script:Fixed = $script:Report.Replace('"fix_versions": []', '"fix_versions": ["13.0.1"]')
    $script:Today = [datetime]'2026-12-22'

    function Get-Findings { param([string]$Text) (ConvertFrom-PipAuditJson -Text $Text).Findings }
    function Get-Entries  { param([string[]]$Lines) (ConvertFrom-AuditAcceptedLines -Lines $Lines).Entries }
}

Describe 'Decision: reading the accepted-advisories list' {
    It '<Case>' -ForEach @(
        @{ Case = 'empty input gives no entries'; Lines = @(); Entries = ''; Failures = '' }
        @{ Case = 'blank and # lines are dropped'; Lines = @('', '   ', '# a comment', '  # indented comment'); Entries = ''; Failures = '' }
        @{ Case = 'a valid line gives its entry, trimmed'
           Lines = @('# header', '  CVE-2026-137940 pillow 2027-01-31 no fixed release yet  ')
           Entries = 'CVE-2026-137940|pillow|2027-01-31|no fixed release yet|2'; Failures = '' }
        @{ Case = 'a reason with spaces is kept whole'
           Lines = @("GHSA-1 Some_Pkg 2027-01-31 waits on`tupstream, see #12")
           Entries = "GHSA-1|Some_Pkg|2027-01-31|waits on`tupstream, see #12|1"; Failures = '' }
        @{ Case = 'fewer than three fields fails, naming the line'
           Lines = @('', 'CVE-1 pillow'); Entries = ''
           Failures = "line 2: expected '<advisory-id> <package> <YYYY-MM-DD> <reason>': CVE-1 pillow" }
        @{ Case = 'a date that does not parse fails, naming the line'
           Lines = @('CVE-1 pillow 31-01-2027 a reason'); Entries = ''
           Failures = "line 1: review-by date '31-01-2027' is not YYYY-MM-DD: CVE-1 pillow 31-01-2027 a reason" }
        @{ Case = 'an empty reason fails, naming the line'
           Lines = @('CVE-1 pillow 2027-01-31   '); Entries = ''
           Failures = 'line 1: the entry has no reason: CVE-1 pillow 2027-01-31' }
        @{ Case = 'a second entry with the same ID fails, naming both lines'
           Lines = @('CVE-1 pillow 2027-01-31 first', 'cve-1 pillow 2027-02-28 second')
           Entries = 'CVE-1|pillow|2027-01-31|first|1'
           Failures = 'line 2: advisory cve-1 is already listed on line 1' }
    ) {
        $parsed = ConvertFrom-AuditAcceptedLines -Lines ([string[]]$Lines)
        (@($parsed.Entries) | ForEach-Object { '{0}|{1}|{2:yyyy-MM-dd}|{3}|{4}' -f $_.Id, $_.Package, $_.ReviewBy, $_.Reason, $_.Line }) -join ';' |
            Should -BeExactly $Entries
        @($parsed.Failures) -join ';' | Should -BeExactly $Failures
    }
}

Describe 'Decision: reading pip-audit''s report' {
    It 'a report with a dependencies wrapper gives one finding per advisory' {
        $read = ConvertFrom-PipAuditJson -Text $script:Report
        @($read.Failures).Count | Should -Be 0
        $f = @($read.Findings)
        $f.Count | Should -Be 1
        '{0} {1} {2} [{3}] [{4}]' -f $f[0].Package, $f[0].Version, $f[0].Id, ($f[0].Aliases -join ','), ($f[0].FixVersions -join ',') |
            Should -BeExactly 'pillow 13.0.0 PYSEC-2026-1 [CVE-2026-137940,GHSA-abcd-efgh-ijkl] []'
    }

    It 'a top-level array of dependencies is read the same way' {
        $array = '[{"name": "pillow", "version": "13.0.0", "vulns": [{"id": "PYSEC-2026-1", "fix_versions": ["13.0.1"], "aliases": []}]}]'
        $f = @((ConvertFrom-PipAuditJson -Text $array).Findings)
        $f.Count | Should -Be 1
        "$($f[0].Package) $($f[0].Id) $($f[0].FixVersions -join ',')" | Should -BeExactly 'pillow PYSEC-2026-1 13.0.1'
    }

    It 'a report with no advisory gives no finding and no failure' {
        $read = ConvertFrom-PipAuditJson -Text '{"dependencies": [{"name": "certifi", "version": "1", "vulns": []}, {"name": "x", "skip_reason": "y"}], "fixes": []}'
        @($read.Findings).Count | Should -Be 0
        @($read.Failures).Count | Should -Be 0
    }

    It '<Case> is a failure, never an empty pass' -ForEach @(
        @{ Case = 'empty text'; Text = '' }
        @{ Case = 'text that is not JSON'; Text = 'Found 1 known vulnerability in 1 package' }
        @{ Case = 'JSON without a dependencies list'; Text = '{"fixes": []}' }
    ) {
        $read = ConvertFrom-PipAuditJson -Text $Text
        @($read.Findings).Count | Should -Be 0
        @($read.Failures).Count | Should -Be 1
        $read.Failures[0] | Should -BeLike 'the pip-audit report cannot be read*'
    }
}

Describe 'Decision: the audit' {
    It '<Case>' -ForEach @(
        @{ Case = 'no entries and no findings passes'; Lines = @(); Report = 'clean'; Expect = '' }
        @{ Case = 'no entries and the pillow finding fails, naming package, version and ID'; Lines = @(); Report = 'open'
           Expect = 'pillow 13.0.0: PYSEC-2026-1 (CVE-2026-137940, GHSA-abcd-efgh-ijkl), no fixed release; not in .github/audit-accepted.txt' }
        @{ Case = 'an entry for an alias on the package spelled another way, with a future date, passes'
           Lines = @('CVE-2026-137940 Pillow 2027-01-31 no fix released'); Report = 'open'; Expect = '' }
        @{ Case = 'an entry whose review-by date is today passes'
           Lines = @('PYSEC-2026-1 pillow 2026-12-22 no fix released'); Report = 'open'; Expect = '' }
        @{ Case = 'an entry past its review-by date fails, naming the entry'
           Lines = @('CVE-2026-137940 pillow 2026-12-21 no fix released'); Report = 'open'
           Expect = 'accepted advisory CVE-2026-137940 (pillow, line 1) is past its review-by date 2026-12-21: review it, then renew or remove the entry' }
        @{ Case = 'an expired entry fails even when no finding matches it'
           Lines = @('CVE-1 requests 2026-01-01 old'); Report = 'clean'
           Expect = 'accepted advisory CVE-1 (requests, line 1) is past its review-by date 2026-01-01: review it, then renew or remove the entry' }
        @{ Case = 'an accepted finding that now has a fix fails, naming the entry and the version'
           Lines = @('CVE-2026-137940 pillow 2027-01-31 no fix released'); Report = 'fixed'
           Expect = 'accepted advisory CVE-2026-137940 (pillow, line 1) now has a fix: pillow 13.0.1 — take it and remove the entry' }
        @{ Case = 'the right ID on another package does not accept the finding'
           Lines = @('CVE-2026-137940 python-pptx 2027-01-31 wrong package'); Report = 'open'
           Expect = 'pillow 13.0.0: PYSEC-2026-1 (CVE-2026-137940, GHSA-abcd-efgh-ijkl), no fixed release; not in .github/audit-accepted.txt' }
        @{ Case = 'with one listed and one unlisted finding, only the unlisted one fails'
           Lines = @('CVE-2026-137940 pillow 2027-01-31 no fix released'); Report = 'two'
           Expect = 'lxml_html 6.0.0: GHSA-zzzz, fixed in 6.0.1; not in .github/audit-accepted.txt' }
    ) {
        $text = switch ($Report) {
            'clean' { '{"dependencies": [{"name": "certifi", "version": "1", "vulns": []}]}' }
            'open'  { $script:Report }
            'fixed' { $script:Fixed }
            'two'   { $script:Report.Replace('], "fixes"', ', {"name": "lxml_html", "version": "6.0.0", "vulns": [{"id": "GHSA-zzzz", "fix_versions": ["6.0.1"], "aliases": []}]}], "fixes"') }
        }
        $failures = @(Get-AuditFailures -Entries @(Get-Entries -Lines ([string[]]$Lines)) -Findings @(Get-Findings -Text $text) -Today $script:Today)
        $failures -join ';' | Should -BeExactly $Expect
    }
}
