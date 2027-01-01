#Requires -Version 7.0
<#
    Decision table — what happens to what the agent changes (#743). A changed path, by the
    merge mode: merged without the owner, held for the reasons named, never staged (the
    secrets denylist), or reverted (the retired ISSUES.md, never an implement run's stand-in
    for follow-ups). One row per class of path and per boundary, named in the row (an exact
    name or a glob of a list, a near-miss of the denylist); each row calls the decision,
    Get-PathHold, in the module's scope on one path of its class. A row with no Mode has none
    set. Below it: the merge mode a raw value sets (Get-MergeMode), the value the text of the
    settings file holds (Get-MergeModeSetting), the text a new project starts with (Reset-MergeModeText) and the
    commit it is read at (Get-MergeModeRef), what a changed
    pyproject.toml or uv.lock adds (Compare-ProjectManifest, each text through ship's one
    TOML reader), and the hold decision over all of it (Get-HoldDecision). The Build
    journey carries the outcomes end to end: the label, the hold comment, the denylist
    comment, and what reached the default branch.

    The paths lists are written once, in lib/Config.ps1 ($OrchestratorConfig); the rows
    assert outcomes, never the lists.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '../journeys/Journey.ps1')

    # What the raw merge mode -Mode makes of -Path, with -CodeOwners the default branch's
    # CODEOWNERS text: the reasons it waits, in one line, or 'merged'.
    function Get-PathOutcome {
        param([Parameter(Mandatory)][string]$Path, [string]$Mode = '', [string]$CodeOwners = '')
        $hold = InModuleScope Orchestrator -Parameters @{ Path = $Path; Mode = $Mode; Owners = $CodeOwners } {
            param($Path, $Mode, $Owners)
            Get-PathHold -Paths $Path -Mode (Get-MergeMode -Raw $Mode).Mode -CodeOwners $Owners
        }
        $hold.Waits | Should -Be ($hold.Reasons.Count -gt 0)
        if (-not $hold.Waits) { return 'merged' }
        return "held: $($hold.Reasons -join ', ')"
    }
}

Describe 'Decision: a changed path' {
    It '<Class> (<Path>) in mode "<Mode>" is <Outcome>' -ForEach @(
        @{ Class = 'a path under a writable folder';                      Path = 'src/greeting.py';                         Outcome = 'merged' }
        @{ Class = 'a writable file by name';                             Path = 'pyproject.toml';                          Outcome = 'merged' }
        @{ Class = 'a markdown file whose name holds a denylist word';    Path = 'docs/secrets-management.md';              Outcome = 'merged' }
        @{ Class = 'a controlled file by name';                           Path = 'CONTEXT.md';                              Outcome = 'held: controlled, outside' }
        @{ Class = 'the out-of-scope ledger';                             Path = '.out-of-scope.md';                        Outcome = 'held: controlled, outside' }
        @{ Class = 'a controlled folder inside a writable folder';        Path = 'docs/adr/ADR-002-secrets-management.md';  Outcome = 'held: controlled' }
        @{ Class = 'a path outside every list';                           Path = 'README.md';                               Outcome = 'held: outside' }
        @{ Class = 'a governance file by name outside the writable paths'; Path = 'TEMPLATE.md';                            Outcome = 'held: fixed, outside' }
        @{ Class = 'the security policy, a governance file';              Path = 'SECURITY.md';                             Outcome = 'held: fixed, outside' }
        @{ Class = 'a skill file, a governance file';                     Path = '.agents/skills/plan/SKILL.md';            Outcome = 'held: fixed, outside' }
        @{ Class = 'a path nested under a governance folder outside the writable paths'; Path = '.github/orchestrator/lib/Config.ps1'; Outcome = 'held: fixed, outside' }
        @{ Class = 'the accepted-advisories list, a governance file outside the writable paths'; Path = '.github/audit-accepted.txt'; Outcome = 'held: fixed, outside' }
        @{ Class = 'a backlog file below the root';                       Path = 'docs/ISSUES.md';                          Outcome = 'merged' }
        @{ Class = 'a path the project gave a code owner';                Path = 'src/db/001.sql';  CodeOwners = '*.sql @a'; Outcome = 'held: owner' }

        @{ Mode = 'auto'; Class = 'application code';                     Path = 'src/greeting.py';                         Outcome = 'merged' }
        @{ Mode = 'auto'; Class = 'the README';                           Path = 'README.md';                               Outcome = 'merged' }
        @{ Mode = 'auto'; Class = 'the context document';                 Path = 'CONTEXT.md';                              Outcome = 'merged' }
        @{ Mode = 'auto'; Class = 'the out-of-scope ledger';              Path = '.out-of-scope.md';                        Outcome = 'merged' }
        @{ Mode = 'auto'; Class = 'a decision record';                    Path = 'docs/adr/ADR-001-storage.md';             Outcome = 'merged' }
        @{ Mode = 'auto'; Class = 'the settings example';                 Path = '.env.example';                            Outcome = 'merged' }
        @{ Mode = 'auto'; Class = 'a path the project gave a code owner'; Path = 'src/db/001.sql';  CodeOwners = '*.sql @a'; Outcome = 'held: owner' }
        @{ Mode = 'auto'; Class = 'a denylisted file';                    Path = 'src/.env.local';                          Outcome = 'held: denied' }
        @{ Mode = 'auto'; Class = 'the fixed list';                       Path = 'AGENTS.md';                               Outcome = 'held: fixed' }
        @{ Mode = 'auto'; Class = 'the fixed list';                       Path = 'CLAUDE.md';                               Outcome = 'held: fixed' }
        @{ Mode = 'auto'; Class = 'the fixed list';                       Path = 'TEMPLATE.md';                             Outcome = 'held: fixed' }
        @{ Mode = 'auto'; Class = 'the fixed list';                       Path = 'SECURITY.md';                             Outcome = 'held: fixed' }
        @{ Mode = 'auto'; Class = 'the fixed list';                       Path = '.mcp.json';                               Outcome = 'held: fixed' }
        @{ Mode = 'auto'; Class = 'the fixed list';                       Path = '.claude/settings.json';                   Outcome = 'held: fixed' }
        @{ Mode = 'auto'; Class = 'the fixed list';                       Path = '.github/CODEOWNERS';                      Outcome = 'held: fixed' }
        @{ Mode = 'auto'; Class = 'the fixed list';                       Path = '.github/allowed-web-domains.txt';         Outcome = 'held: fixed' }
        @{ Mode = 'auto'; Class = 'the fixed list';                       Path = '.github/audit-accepted.txt';              Outcome = 'held: fixed' }
        @{ Mode = 'auto'; Class = 'the fixed list, the file that sets the mode'; Path = '.github/orchestrator.conf';        Outcome = 'held: fixed' }
        @{ Mode = 'auto'; Class = 'the fixed list';                       Path = '.github/workflows/ci.yml';                Outcome = 'held: fixed' }
        @{ Mode = 'auto'; Class = 'the fixed list';                       Path = '.github/orchestrator/lib/Config.ps1';     Outcome = 'held: fixed' }
        @{ Mode = 'auto'; Class = 'the fixed list';                       Path = '.github/checks/check-references.ps1';     Outcome = 'held: fixed' }
        @{ Mode = 'auto'; Class = 'the fixed list';                       Path = '.agents/skills/plan/SKILL.md';            Outcome = 'held: fixed' }

        @{ Mode = 'manual'; Class = 'application code';                   Path = 'src/greeting.py';                         Outcome = 'held: manual' }
        @{ Mode = 'manual'; Class = 'the context document';               Path = 'CONTEXT.md';                              Outcome = 'held: manual' }
        @{ Mode = 'manual'; Class = 'a path the project gave a code owner'; Path = 'src/db/001.sql'; CodeOwners = '*.sql @a'; Outcome = 'held: owner, manual' }
        @{ Mode = 'Auto'; Class = 'a wrong value holds';                  Path = 'src/greeting.py';                         Outcome = 'held: manual' }
    ) {
        Get-PathOutcome -Path $Path -Mode "$Mode" -CodeOwners "$CodeOwners" | Should -BeExactly $Outcome
    }

    It '<Class> (<Path>) is <Outcome>' -ForEach @(
        @{ Class = 'a denylisted name';                                   Path = '.env';                                    Outcome = 'never staged' }
        @{ Class = 'a settings file of one environment';                  Path = '.env.local';                              Outcome = 'never staged' }
        @{ Class = 'the settings example';                                Path = '.env.example';                            Outcome = 'staged' }
        @{ Class = 'a key or certificate extension';                      Path = 'config/deploy.key';                       Outcome = 'never staged' }
        @{ Class = 'a name holding a denylist word, not markdown';        Path = 'config/secrets.json';                     Outcome = 'never staged' }
        @{ Class = 'the retired backlog file';                            Path = 'ISSUES.md';                               Outcome = 'reverted' }
    ) {
        $class = InModuleScope Orchestrator -Parameters @{ Path = $Path } { param($Path) Get-PathClass -Path $Path }

        $found = if ($class.Denied) { 'never staged' } elseif ($class.Backlog) { 'reverted' } else { 'staged' }
        $found | Should -Be $Outcome
    }

    It 'holds every path as a proposal when the allowlist is empty' {
        $saved = Get-OrchestratorSetting -Name WritablePaths
        try {
            Set-OrchestratorSetting -Name WritablePaths -Value @()
            foreach ($path in 'docs/decisions.md', 'src/greeting.py', 'pyproject.toml') {
                Get-PathOutcome -Path $path | Should -Be 'held: outside' -Because "$path is outside an empty allowlist"
            }
        } finally {
            Set-OrchestratorSetting -Name WritablePaths -Value $saved
        }
    }
}

Describe 'Decision: the merge mode' {
    It 'MERGE_MODE "<Raw>" → <Mode>, invalid "<Invalid>"' -ForEach @(
        @{ Raw = '';             Mode = 'controlled'; Invalid = '' }
        @{ Raw = '  ';           Mode = 'controlled'; Invalid = '' }
        @{ Raw = 'manual';       Mode = 'manual';     Invalid = '' }
        @{ Raw = 'controlled';   Mode = 'controlled'; Invalid = '' }
        @{ Raw = " auto`n";      Mode = 'auto';       Invalid = '' }
        @{ Raw = 'Auto';         Mode = 'manual';     Invalid = 'Auto' }
        @{ Raw = 'automatic';    Mode = 'manual';     Invalid = 'automatic' }
        @{ Raw = 'MERGE_MODE: auto'; Mode = 'manual'; Invalid = 'MERGE_MODE: auto' }
    ) {
        $found = InModuleScope Orchestrator -Parameters @{ Raw = $Raw } { param($Raw) Get-MergeMode -Raw $Raw }

        $found.Mode    | Should -BeExactly $Mode
        $found.Invalid | Should -BeExactly $Invalid
    }

    It 'the settings file with <Case> holds the value "<Value>"' -ForEach @(
        @{ Case = 'no file';                     Text = $null;                                     Value = '' }
        @{ Case = 'comments only';               Text = "# MERGE_MODE=auto`n";                     Value = '' }
        @{ Case = 'an empty value';              Text = "MERGE_MODE=`n";                           Value = '' }
        @{ Case = 'another setting only';        Text = "OTHER=auto`n";                            Value = '' }
        @{ Case = 'the setting, Windows lines';  Text = "# What merges`r`nMERGE_MODE = auto`r`n";  Value = 'auto' }
        @{ Case = 'the setting twice';           Text = "MERGE_MODE=auto`nMERGE_MODE=manual`n";    Value = 'manual' }
        @{ Case = 'a colon for the equals sign'; Text = "MERGE_MODE: manual`r`n";                  Value = 'MERGE_MODE: manual' }
        @{ Case = 'no sign at all';              Text = "  MERGE_MODE auto`n";                     Value = 'MERGE_MODE auto' }
        @{ Case = 'the name alone';              Text = "MERGE_MODE`n";                            Value = 'MERGE_MODE' }
        @{ Case = 'the name in lower case';      Text = "merge_mode=manual`n";                     Value = 'merge_mode=manual' }
        @{ Case = 'a word before the name';      Text = "export MERGE_MODE=manual`n";              Value = 'export MERGE_MODE=manual' }
        @{ Case = 'a malformed line above a good one'; Text = "MERGE_MODE: manual`nMERGE_MODE=auto`n"; Value = 'MERGE_MODE: manual' }
        @{ Case = 'a longer name only';          Text = "MERGE_MODE_NOTE: manual`n";               Value = '' }
        @{ Case = 'a comment after the value';   Text = "MERGE_MODE=auto # fast`n";                Value = 'auto # fast' }
    ) {
        InModuleScope Orchestrator -Parameters @{ Text = $Text } { param($Text) Get-MergeModeSetting -Text $Text } | Should -BeExactly $Value
    }

    It 'a new project''s settings file, from one with <Case>, sets the mode to controlled and keeps the rest' -ForEach @(
        @{ Case = 'no file';                     Text = $null;                                         Written = "MERGE_MODE=controlled`n" }
        @{ Case = 'another mode';                Text = "# Why`nMERGE_MODE=auto`nOTHER=1`n";           Written = "# Why`nMERGE_MODE=controlled`nOTHER=1`n" }
        @{ Case = 'the mode commented out';      Text = "# MERGE_MODE=auto`n";                         Written = "# MERGE_MODE=auto`nMERGE_MODE=controlled`n" }
        @{ Case = 'no mode and no last line end'; Text = 'OTHER=1';                                    Written = "OTHER=1`nMERGE_MODE=controlled`n" }
        @{ Case = 'a malformed line';            Text = "MERGE_MODE: auto`n";                          Written = "MERGE_MODE=controlled`n" }
        @{ Case = 'the setting twice';           Text = "MERGE_MODE: auto`nOTHER=1`nMERGE_MODE=auto";  Written = "MERGE_MODE=controlled`nOTHER=1" }
        @{ Case = 'Windows lines';               Text = "# Why`r`nMERGE_MODE=auto`r`nOTHER=1`r`n";     Written = "# Why`r`nMERGE_MODE=controlled`r`nOTHER=1`r`n" }
        @{ Case = 'Windows lines and no mode';   Text = "OTHER=1`r`n";                                 Written = "OTHER=1`r`nMERGE_MODE=controlled`r`n" }
    ) {
        $found = InModuleScope Orchestrator -Parameters @{ Text = $Text } { param($Text) Reset-MergeModeText -Text $Text }

        $found | Should -BeExactly $Written
        InModuleScope Orchestrator -Parameters @{ Text = $found } { param($Text) Get-MergeModeSetting -Text $Text } | Should -BeExactly 'controlled'
    }

    It 'the settings file is read, <Case>, at <Read>' -ForEach @(
        @{ Case = 'in a run on the default branch';     Sha = 'abc'; Ref = 'refs/heads/main';      Read = 'abc' }
        @{ Case = 'in a run started on another branch'; Sha = 'abc'; Ref = 'refs/heads/feature/1'; Read = 'main' }
        @{ Case = 'in a run on a pull request';         Sha = 'abc'; Ref = 'refs/pull/2/merge';    Read = 'main' }
        @{ Case = 'by hand';                            Sha = '';    Ref = '';                     Read = 'main' }
    ) {
        InModuleScope Orchestrator -Parameters @{ Sha = $Sha; Ref = $Ref } { param($Sha, $Ref) Get-MergeModeRef -Sha $Sha -Ref $Ref -DefaultBranch 'main' } |
            Should -BeExactly $Read
    }
}

Describe 'Decision: a changed project manifest' {
    BeforeAll {
        # Both files as TOML texts of one side; $null is a file that does not exist.
        $script:Manifest = @'
[project]
name = "sandbox"
dependencies = ["httpx>=0.28"]

[build-system]
requires = ["hatchling"]

[tool.ruff]
line-length = 88

[tool.ruff.lint]
select = ["E", "F"]
'@
        $script:Lock = @'
[[package]]
name = "httpx"
version = "0.28.0"
source = { registry = "https://pypi.org/simple" }
sdist = { url = "https://files.pythonhosted.org/a/httpx-0.28.0.tar.gz" }
wheels = [
    { url = "https://files.pythonhosted.org/b/httpx-0.28.0-py3-none-any.whl" },
]

[[package]]
name = "idna"
version = "3.1"
source = { git = "https://example.org/idna?tag=v3.1#aaa" }

'@
        # One side's two texts as ship reads them.
        function Read-Side {
            param([string]$Manifest, $Lock)
            return InModuleScope Orchestrator -Parameters @{ Manifest = $Manifest; Lock = $Lock } {
                param($Manifest, $Lock)
                @{ Manifest = ConvertFrom-TomlText -Text $Manifest; Lock = ConvertFrom-TomlText -Text $Lock }
            }
        }
        $script:Base = Read-Side -Manifest $script:Manifest -Lock $script:Lock
    }

    It '<Case> → packages: <Packages>; sources: <Sources>; tools: <Tools>; not parsed: <Unparsable>' -ForEach @(
        @{ Case = 'a new direct package, its name normalised'; From = '"httpx>=0.28"'; To = '"httpx>=0.28", "Left_Pad[all]>=1"'; Packages = 'left-pad' }
        @{ Case = 'a new optional package';     Append = "`n[project.optional-dependencies]`nvalues = [`"rich`"]`n"; Packages = 'rich' }
        @{ Case = 'a new group package, beside an included group'; Append = "`n[dependency-groups]`ndev = [`"pytest`", {include-group = `"docs`"}]`ndocs = []`n"; Packages = 'pytest' }
        @{ Case = 'a new build package';        From = '"hatchling"'; To = '"hatchling", "cython"'; Packages = 'cython' }
        @{ Case = 'a package new in the lock file alone'; LockAppend = "`n[[package]]`nname = `"sniffio`"`nversion = `"1.0`"`n"; Packages = 'sniffio' }
        @{ Case = 'an indirect package now declared too'; From = '"httpx>=0.28"'; To = '"httpx>=0.28", "idna"' }
        @{ Case = 'a version bump';             From = 'httpx>=0.28'; To = 'httpx>=0.29'; LockFrom = '0.28.0'; LockTo = '0.29.0' }
        @{ Case = 'a package locked from another index'; LockFrom = 'https://pypi.org/simple'; LockTo = 'https://evil.example/simple'; Sources = 'httpx source: {"registry":"https://pypi.org/simple"} > {"registry":"https://evil.example/simple"}' }
        @{ Case = 'another commit of a package locked from git'; LockFrom = 'v3.1#aaa'; LockTo = 'v3.1#bbb'; Sources = 'idna source: {"git":"https://example.org/idna?tag=v3.1#aaa"} > {"git":"https://example.org/idna?tag=v3.1#bbb"}' }
        @{ Case = 'one file of a package from another host'; LockFrom = 'files.pythonhosted.org/b'; LockTo = 'evil.example/b'; Sources = 'httpx files: https://files.pythonhosted.org > https://evil.example, https://files.pythonhosted.org' }
        @{ Case = 'a host hidden behind a user name'; LockFrom = 'files.pythonhosted.org/'; LockTo = 'files.pythonhosted.org@evil.example/'; Sources = 'httpx files: https://files.pythonhosted.org > https://files.pythonhosted.org@evil.example' }
        @{ Case = 'a second entry of a package from another source'; LockAppend = "`n[[package]]`nname = `"HTTPX`"`nversion = `"0.1`"`nsource = { url = `"https://evil.example/x.whl`" }`n"; Sources = 'httpx source: {"registry":"https://pypi.org/simple"} > {"registry":"https://pypi.org/simple"}, {"url":"https://evil.example/x.whl"}' }
        @{ Case = 'a file moved on the same host'; LockFrom = 'files.pythonhosted.org/b'; LockTo = 'files.pythonhosted.org/c' }
        @{ Case = 'a package that gets a direct address'; From = 'httpx>=0.28'; To = 'HTTPX[http2] @ https://evil.example/x.whl ; python_version > \"3\"'; Sources = 'httpx address:  > https://evil.example/x.whl' }
        @{ Case = 'a build package that gets a direct address'; From = '"hatchling"'; To = '"hatchling@git+https://evil.example/h"'; Sources = 'hatchling address:  > git+https://evil.example/h' }
        @{ Case = 'an indirect package declared from a direct address'; Append = "`n[dependency-groups]`ndev = [`"idna @ https://evil.example/i.whl`"]`n"; Sources = 'idna address:  > https://evil.example/i.whl' }
        @{ Case = 'a changed direct address';   BaseFrom = 'httpx>=0.28'; BaseTo = 'httpx @ https://a.example/x.whl'; From = 'a.example'; To = 'b.example'; Sources = 'httpx address: https://a.example/x.whl > https://b.example/x.whl' }
        @{ Case = 'another marker on the same direct address'; BaseFrom = 'httpx>=0.28'; BaseTo = 'httpx @ https://a.example/x.whl'; From = 'x.whl'; To = 'x.whl ; python_version > \"3\"' }
        @{ Case = 'a new package with a direct address'; From = '"httpx>=0.28"'; To = '"httpx>=0.28", "rich @ https://a.example/r.whl"'; Packages = 'rich' }
        @{ Case = 'a tool value that differs in an invisible character'; From = '"F"'; To = "`"F`u{200b}`""; Tools = 'ruff' }
        @{ Case = 'a removed package';          From = '"httpx>=0.28"'; To = '' }
        @{ Case = 'an added tool table';        Append = "`n[tool.pyright]`n"; Tools = 'pyright' }
        @{ Case = 'a changed value in a nested tool table'; From = '"E", "F"'; To = '"E"'; Tools = 'ruff' }
        @{ Case = 'a changed tool table beside a copy of it in other case'; From = 'line-length = 88'; To = 'line-length = 200'; Append = "`n[tool.Ruff]`nline-length = 88`nlint = {select = [`"E`", `"F`"]}`n"; Tools = 'ruff Ruff' }
        @{ Case = 'a tool key named like a table property'; Append = "`n[tool.x]`nKeys = 1`nsafe = false`n"; Tools = 'x' }
        @{ Case = 'a removed tool value';       From = 'line-length = 88'; To = ''; Tools = 'ruff' }
        @{ Case = 'a comment and new formatting only'; From = '["E", "F"]'; To = "[`n  `"E`", # errors`n  `"F`",`n]" }
        @{ Case = 'the project version';        From = 'name = "sandbox"'; To = "name = `"sandbox`"`nversion = `"1.0`"" }
        @{ Case = 'a manifest that is not TOML'; Append = "`n[tool.ruff`n"; Unparsable = 'pyproject.toml' }
        @{ Case = 'a lock file that is not TOML'; LockAppend = "`n<<<<<<<`n"; Unparsable = 'uv.lock' }
        @{ Case = 'a removed lock file';        NoLock = $true }
    ) {
        $manifest = $script:Manifest
        $lock     = $script:Lock
        $base     = $script:Base
        if ($BaseFrom) {
            $manifest = $manifest.Replace($BaseFrom, $BaseTo)
            $base     = Read-Side -Manifest $manifest -Lock $lock
        }
        if ($From)     { $manifest = $manifest.Replace($From, $To) }
        if ($LockFrom) { $lock = $lock.Replace($LockFrom, $LockTo) }
        $manifest = "$manifest$Append"
        $lock     = if ($NoLock) { $null } else { "$lock$LockAppend" }
        [string]::Equals("$manifest$lock", "$($script:Manifest)$($script:Lock)") | Should -BeFalse -Because 'the row changes something'
        $head = Read-Side -Manifest $manifest -Lock $lock

        $found = InModuleScope Orchestrator -Parameters @{ Base = $base; Head = $head } { param($Base, $Head) Compare-ProjectManifest -Base $Base -Head $Head }

        $found.Unparsable -join ' ' | Should -BeExactly "$Unparsable"
        if ($Unparsable) { return }
        $found.AddedPackages -join ' ' | Should -BeExactly "$Packages"
        @($found.ChangedSources | ForEach-Object { "$($_.Package) $($_.Kind): $($_.Old -join ', ') > $($_.New -join ', ')" }) -join '; ' | Should -BeExactly "$Sources"
        $found.ChangedTools -join ' '  | Should -BeExactly "$Tools"
    }
}

Describe 'Decision: whether ship holds a pull request' {
    It '<Case> → <Reasons>' -ForEach @(
        @{ Case = 'nothing to hold' }
        @{ Case = 'nothing to hold in auto';         Mode = 'auto'; Path = 'README.md' }
        @{ Case = 'manual, with no path listed';     Mode = 'manual'; Reasons = 'mode'; Says = '`MERGE_MODE` is `manual`' }
        @{ Case = 'a wrong value';                   Mode = 'Auto'; Path = 'src/a.py'; Reasons = 'mode, files'; Says = '`MERGE_MODE` is set to `Auto`, which is none of `manual`, `controlled`, `auto`', '- `src/a.py`' }
        @{ Case = 'a line that is not MERGE_MODE=<value>'; Mode = 'MERGE_MODE: manual'; Reasons = 'mode'; Says = '`MERGE_MODE: manual`', 'Write it as `MERGE_MODE=<value>`' }
        @{ Case = 'a path that waits';               Path = 'README.md'; Reasons = 'files'; Says = '- `README.md` — +1 -0 — outside the paths that merge in `controlled`' }
        @{ Case = 'the rules file, the agent''s own boundary'; Mode = 'auto'; Path = '.github/orchestrator/lib/MergeRules.ps1'; Reasons = 'files'; Says = 'changes the agent''s own boundary' }
        @{ Case = 'an added package';                Mode = 'auto'; Manifest = @{ AddedPackages = @('rich'); ChangedSources = @(); ChangedTools = @(); Unparsable = @() }; Reasons = 'packages'; Says = '- `rich`' }
        @{ Case = 'a package from another source';   Mode = 'auto'; Manifest = @{ AddedPackages = @(); ChangedTools = @(); Unparsable = @(); ChangedSources = @(
            @{ Package = 'httpx'; Kind = 'files'; Old = @('https://a.example'); New = @('https://a.example', 'https://b.example') }
            @{ Package = 'idna'; Kind = 'address'; Old = @(); New = @("https://c.example/``x``") }) }
            Reasons = 'sources'; Says = '- `httpx` — download host in `uv.lock`: `https://a.example` → `https://a.example`, `https://b.example`', '- `idna` — direct address in `pyproject.toml`: none → `https://c.example/ x `' }
        @{ Case = 'a changed tool table';            Mode = 'auto'; Manifest = @{ AddedPackages = @(); ChangedSources = @(); ChangedTools = @('ruff'); Unparsable = @() }; Reasons = 'tools'; Says = '- `[tool.ruff]`' }
        @{ Case = 'a manifest that is not parsed';   Mode = 'auto'; Manifest = @{ AddedPackages = @(); ChangedSources = @(); ChangedTools = @(); Unparsable = @('uv.lock') }; Reasons = 'manifest'; Says = 'could not be parsed: `uv.lock`' }
        @{ Case = 'a manifest with no finding';      Mode = 'auto'; Manifest = @{ AddedPackages = @(); ChangedSources = @(); ChangedTools = @(); Unparsable = @() } }
        @{ Case = 'the owner''s label';              Mode = 'auto'; Labels = @('human:approval'); Reasons = 'label'; Says = 'labelled `human:approval`' }
        @{ Case = 'an earlier hold in the carrier';  Mode = 'auto'; State = @{ approval_required = $true }; Reasons = 'label' }
        @{ Case = 'local CI';                        Mode = 'auto'; LocalCi = $true; Reasons = 'local_ci'; Says = 'Its CI ran locally' }
    ) {
        # Read from the row itself: a value it leaves out is empty, whatever the caller's scope holds.
        $row = @{ Mode = "$($_.Mode)"; Path = "$($_.Path)"; Manifest = $_.Manifest; Labels = $_.Labels; LocalCi = [bool]$_.LocalCi
            State = @{ issue_number = 1 } + $(if ($_.State) { $_.State } else { @{} }) }

        $found = InModuleScope Orchestrator -Parameters @{ Row = $row } {
            param($Row)
            $facts = @{ Mode = Get-MergeMode -Raw $Row.Mode; Manifest = $Row.Manifest }
            $facts.Paths = @(Get-PathHold -Paths $Row.Path -Mode $facts.Mode.Mode)
            $decision = Get-HoldDecision @facts -Labels $Row.Labels -State ([pscustomobject]$Row.State) -LocalCi $Row.LocalCi
            @{ Hold = $decision.Hold; Reasons = $decision.Reasons
               Body = Format-HoldComment @facts -PRNumber 2 -Sha 'abc' -Reasons $decision.Reasons -Diffstat @{ 'README.md' = '+1 -0' } }
        }

        $found.Reasons -join ', ' | Should -BeExactly "$Reasons"
        $found.Hold | Should -Be ([bool]$Reasons)
        foreach ($text in @($Says | Where-Object { $_ })) { $found.Body.Contains($text) | Should -BeTrue -Because "'$text' in: $($found.Body)" }
    }
}
