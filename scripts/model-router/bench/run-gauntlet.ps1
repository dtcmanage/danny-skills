[CmdletBinding()]
param([string]$StateDir, [string]$Plan, [switch]$Dispatch)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($Dispatch) {
    . (Join-Path $PSScriptRoot 'run-bench.ps1')
    $request = [Console]::In.ReadToEnd() | ConvertFrom-Json -AsHashtable
    Invoke-BenchDispatchCall -Request $request -CliInvoker { param($r) Invoke-BenchCli -Request $r } | ConvertTo-Json -Depth 30 -Compress
    exit 0
}
if (-not $StateDir) { throw 'Explicit StateDir is required.' }
$arguments = @((Join-Path $PSScriptRoot 'gauntlet.py'), '--state', $StateDir)
if ($Plan) { $arguments += @('--plan', $Plan) }
& python3 @arguments
exit $LASTEXITCODE
