[CmdletBinding()]
param([string]$StateDir, [string]$Plan, [switch]$Dispatch)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($Dispatch) {
    . (Join-Path $PSScriptRoot 'run-bench.ps1')
    $request = [Console]::In.ReadToEnd() | ConvertFrom-Json -AsHashtable
    $response = Invoke-BenchDispatchCall -Request $request -CliInvoker { param($r) Invoke-BenchCli -Request $r }
    Complete-BenchDispatch -Request $request -Response $response -Limits {
        param($v)
        $u = if ($v -eq 'claude') { Get-RouterClaudeUsage } else { Get-RouterCodexUsage -Weekly }
        $blocked = Get-RouterVendorBlocked -Vendor $v
        $reading = @{ blocked = $blocked; usage = $u }
        if ($blocked) {
            $resume = Get-RouterResumeAfter -Vendors @($v)
            $reading.resume_after_utc = $resume.resume_after_utc
            $reading.resume_after_source = $resume.resume_after_source
        }
        $reading
    } -Diagnosis { param($v,$e) Resolve-RouterDispatchFailure -Vendor $v -ErrorText $e } | ConvertTo-Json -Depth 30 -Compress
    exit 0
}
if (-not $StateDir) { throw 'Explicit StateDir is required.' }
$arguments = @((Join-Path $PSScriptRoot 'gauntlet.py'), '--state', $StateDir)
if ($Plan) { $arguments += @('--plan', $Plan) }
& python3 @arguments
exit $LASTEXITCODE
