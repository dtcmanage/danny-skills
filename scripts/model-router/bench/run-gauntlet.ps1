[CmdletBinding()]
param([string]$StateDir, [string]$Plan, [switch]$Dispatch)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($Dispatch) {
    . (Join-Path $PSScriptRoot 'run-bench.ps1')
    $request = [Console]::In.ReadToEnd() | ConvertFrom-Json -AsHashtable
    $response = Invoke-BenchDispatchCall -Request $request -CliInvoker { param($r) Invoke-BenchCli -Request $r }
    $lockPath = Join-Path $request.completion_lock_dir 'completion.lock'
    $deadline = [DateTime]::UtcNow.AddSeconds(60)
    $completionLock = $null
    while ($null -eq $completionLock) {
        try {
            $completionLock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        } catch [IO.IOException] {
            if ([DateTime]::UtcNow -ge $deadline) { throw }
            Start-Sleep -Milliseconds 50
        }
    }
    try {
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
    } finally { $completionLock.Dispose() }
    exit 0
}
if (-not $StateDir) { throw 'Explicit StateDir is required.' }
$arguments = @((Join-Path $PSScriptRoot 'gauntlet.py'), '--state', $StateDir)
if ($Plan) { $arguments += @('--plan', $Plan) }
& python3 @arguments
exit $LASTEXITCODE
