$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$scratch = Join-Path $HOME ('.cache/bench-auto-plan/pwsh-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $scratch -Force | Out-Null
# Keep the real generator, intercept the runner to avoid vendor calls.
$global:BenchAutoPlanPython = (Get-Command python3).Source
function python3 {
    if ([string]$args[0] -like '*gauntlet.py') { $global:LASTEXITCODE = 0; return }
    & $global:BenchAutoPlanPython @args
}
& (Join-Path $root 'bench/run-gauntlet.ps1') -StateDir $scratch
if (-not (Test-Path (Join-Path $scratch 'plan.json'))) { throw 'No automatic plan created' }
Write-Output 'PASS: missing plan created without dispatch'
