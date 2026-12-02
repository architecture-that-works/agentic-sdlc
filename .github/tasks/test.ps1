#Requires -Version 7.0
# Forwarder, kept only until the default branch's orchestrator calls the test command at
# its new place: runs .github/orchestrator/test.ps1 with the arguments it was given and
# exits with its exit code. Never travels to a generated project (copier.yml _exclude).
pwsh -NoProfile -File "$PSScriptRoot/../orchestrator/test.ps1" @args
exit $LASTEXITCODE
