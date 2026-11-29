# Worker session isolation and the dispatch SIGTERM trap (Linux-only behavior).
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$checks = 0
function Check([bool]$Condition,[string]$Name) { if (-not $Condition) { throw "FAIL: $Name" }; $script:checks++ }
if (-not $IsLinux) { Write-Host 'dispatch signal guard: skipped (Linux only)'; exit 0 }
$repo = (Resolve-Path (Join-Path $PSScriptRoot '../../..')).Path
. (Join-Path $repo 'scripts/worker-session.ps1')
. (Join-Path $repo 'scripts/model-router/dispatch-evidence.ps1')
. (Join-Path $repo 'scripts/model-router/dispatch-signal-guard.ps1')
$temp = Join-Path ([IO.Path]::GetTempPath()) ('dispatch-signal-' + [guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($temp) | Out-Null
try {
    foreach ($code in @(143,-15)) { Check ((Get-DispatchWorkerStop $code).signal -eq 'SIGTERM') "SIGTERM exit representation $code" }
    foreach ($code in @(137,-9)) { Check ((Get-DispatchWorkerStop $code).signal -eq 'SIGKILL') "killed exit representation $code" }
    foreach ($code in @(130,-1073741510,3221225786)) { Check ((Get-DispatchWorkerStop $code).signal -eq 'SIGINT') "interrupt exit representation $code" }
    foreach ($code in @(0,1,2,124,128,255)) { Check ($null -eq (Get-DispatchWorkerStop $code)) "ordinary exit $code is not a signal" }
    Check ($null -eq (Get-DispatchWorkerStop 137 -TimedOut $true)) 'timeout kill is not an intentional stop'
    # 1. The worker leads its own session and keeps the launched PID.
    $psi = [Diagnostics.ProcessStartInfo]::new('/bin/sh')
    foreach ($a in @('-c', 'echo "$$ $(ps -o sid= -p $$ | tr -d " ") $(ps -o pgid= -p $$ | tr -d " ")"')) { [void]$psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true
    Check (Set-WorkerOwnSession -StartInfo $psi) 'setsid wrapper applied'
    Check ($psi.ArgumentList[0] -eq '/bin/sh') 'original program kept as first argument'
    $p = [Diagnostics.Process]::Start($psi); $out = $p.StandardOutput.ReadToEnd().Trim(); $p.WaitForExit()
    $pid_, $sid, $pgid = $out -split '\s+'
    Check ($pid_ -eq [string]$p.Id) "worker keeps launched PID ($out vs $($p.Id))"
    Check ($sid -eq $pid_ -and $pgid -eq $pid_) "worker leads its own session and group ($out)"
    Check (Set-WorkerOwnSession -StartInfo $psi) 'second call is idempotent'
    Check ($psi.ArgumentList[0] -eq '/bin/sh' -and @($psi.ArgumentList | Where-Object { $_ -like '*setsid' }).Count -eq 0) 'no double wrap'

    # 2. A group SIGTERM reaches the dispatch, not the worker; the dispatch survives and records it.
    $child = Join-Path $temp 'child.ps1'
    $marker = Join-Path $temp 'worker-finished'
    @"
. '$repo/scripts/worker-session.ps1'
. '$repo/scripts/model-router/dispatch-signal-guard.ps1'
`$null = Register-DispatchSignalGuard
`$w = [Diagnostics.ProcessStartInfo]::new('/bin/sh')
foreach (`$a in @('-c', 'sleep 3; touch "$marker"')) { [void]`$w.ArgumentList.Add(`$a) }
`$w.UseShellExecute = `$false
`$null = Set-WorkerOwnSession -StartInfo `$w
`$wp = [Diagnostics.Process]::Start(`$w)
Set-Content -LiteralPath '$temp/ready' -Value `$wp.Id
`$wp.WaitForExit()
`$r = Get-DispatchSignalReceipt
Set-Content -LiteralPath '$temp/receipt' -Value (`$r | ConvertTo-Json -Compress)
exit 0
"@ | Set-Content -LiteralPath $child
    $launcher = [Diagnostics.ProcessStartInfo]::new('/usr/bin/setsid')
    foreach ($a in @('pwsh', '-NoProfile', '-File', $child)) { [void]$launcher.ArgumentList.Add($a) }
    $launcher.UseShellExecute = $false
    $lp = [Diagnostics.Process]::Start($launcher)
    $deadline = [DateTime]::UtcNow.AddSeconds(60)
    while (-not (Test-Path "$temp/ready") -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 100 }
    Check (Test-Path "$temp/ready") 'child launched worker'
    $groupId = (& ps -o pgid= -p $lp.Id).Trim()
    & kill -TERM -- "-$groupId"
    Check ($lp.WaitForExit(30000)) 'dispatch finished after SIGTERM'
    Check ($lp.ExitCode -eq 0) "dispatch survived SIGTERM (exit $($lp.ExitCode))"
    Check (Test-Path $marker) 'worker outside the signalled group finished'
    $receipt = Get-Content -Raw "$temp/receipt" | ConvertFrom-Json
    Check ($receipt.signal -eq 'SIGTERM' -and [datetimeoffset]::Parse($receipt.received_utc) -le [datetimeoffset]::UtcNow) 'receipt records signal and time'

    # 3. Terminated evidence keeps the worker's own result.
    $prov = Join-Path $temp 'out.md.provenance.json'
    [ordered]@{ dispatch_id = 'd1'; execution_result = 'success'; finished_utc = '2026-11-29T07:14:49Z' } | ConvertTo-Json | Set-Content -LiteralPath $prov
    function Sync-RouterDispatchOutcome { param($ProvenancePath) }
    $rec = Set-DispatchTerminatedEvidence -Path $prov -Receipt ([pscustomobject]@{ signal = 'SIGTERM'; received_utc = '2026-11-29T07:04:15Z' })
    $raw = Get-Content -Raw $prov
    $back = $raw | ConvertFrom-Json -DateKind String
    Check ($back.execution_result -eq 'terminated') 'execution_result terminated'
    Check ($back.worker_execution_result -eq 'success') 'worker result preserved'
    Check ($back.termination_signal -eq 'SIGTERM' -and $back.termination_received_utc -like '2026-11-29T07:04:15*') 'signal and time stamped'
    Check ($back.finished_utc -like '2026-11-29T07:14:49*') 'finish time kept'
    $rec = Set-DispatchTerminatedEvidence -Path $prov -Receipt ([pscustomobject]@{ signal = 'SIGTERM'; received_utc = '2026-11-29T07:04:15Z' })
    Check ($rec.worker_execution_result -eq 'success') 'repeated stamp preserves original worker result'
}
finally { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue }
Write-Host "dispatch signal guard: $checks checks passed"
