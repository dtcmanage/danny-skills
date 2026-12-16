# Runs in the real-wrapper fixture. Every vendor is a local mock; only recorded PIDs are signalled.
if (-not $IsLinux) { 'intentional stop: skipped (Linux integration)'; return }
$failures = [Collections.Generic.List[string]]::new()
$stopEvidence = if ($env:STOP_EVIDENCE) { $env:STOP_EVIDENCE } else { Join-Path $temp 'stop-evidence' }
[void][IO.Directory]::CreateDirectory($stopEvidence)
function StopCheck([bool]$Ok, [string]$Name) {
    if ($Ok) { "PASS: $Name" } else { $failures.Add($Name); "FAIL: $Name" }
}
$launcher = Join-Path $temp 'stop-launcher.ps1'
@'
param($OptionsPath, $FakeCli, $RepoRoot)
$ErrorActionPreference='Stop'
. (Join-Path $RepoRoot 'scripts/model-router/dispatch.ps1')
function Get-RouterCodexUsage { $null }
function Get-RouterClaudeUsage { $null }
$null=Register-DispatchSignalGuard
$o=Get-Content -Raw $OptionsPath | ConvertFrom-Json -AsHashtable
& (Join-Path $RepoRoot 'scripts/model-router/dispatch.ps1') @o -Live | Out-Null
exit $LASTEXITCODE
'@ | Set-Content $launcher
$originalFake=[IO.File]::ReadAllText($fakeCli)
$prefix=@'
if ($args -notcontains '--version' -and $args -notcontains 'debug') {
    $targets = @(0..2 | ForEach-Object { [IO.File]::ResolveLinkTarget("/proc/$PID/fd/$_", $false).FullName })
    $targets | ConvertTo-Json -Compress | Set-Content ($env:STOP_LAUNCHES + '.fds')
    [IO.File]::AppendAllText($env:STOP_LAUNCHES, "$PID`n")
    if ($env:STOP_MODE -eq 'parent-kill') { Start-Sleep -Seconds 3 }
    if ($env:STOP_MODE -eq 'wait') { [Console]::In.ReadToEnd() | Out-Null; Start-Sleep -Seconds 60; exit 1 }
    if ($env:STOP_MODE -in @('failure','recovery-term')) { [Console]::In.ReadToEnd() | Out-Null; [Console]::Error.WriteLine('ordinary failure'); exit 1 }
}
'@
[IO.File]::WriteAllText($fakeCli,$prefix+"`n"+$originalFake)
foreach($vendor in 'codex','claude') { Copy-Item $fakeCli (Join-Path $fixture.root "$vendor.ps1") -Force }
# pty.fork supplies a real controlling terminal; closing its master produces
# kernel SIGHUP. The harness records every PID and never reads a dead PTY.
$ptyLauncher = Join-Path $temp 'close-pty.py'
@'
import os, pathlib, pty, select, signal, sys, time

pid, master = pty.fork()
if pid == 0:
    os.execvp('pwsh', ['pwsh', '-NoProfile', '-File', *sys.argv[1:]])
pathlib.Path(os.environ['STOP_LAUNCHES'] + '.dispatch').write_text(str(pid))
deadline = time.monotonic() + 60
closed = False
reaped = False
transcript = pathlib.Path(os.environ['STOP_LAUNCHES'] + '.pty-output')
transcript.write_bytes(b'')
try:
    while time.monotonic() < deadline:
        if not closed and select.select([master], [], [], 0)[0]:
            try:
                chunk = os.read(master, 65536)
            except OSError:
                chunk = b''
            with transcript.open('ab') as output:
                output.write(chunk)
        done, status = os.waitpid(pid, os.WNOHANG)
        if done:
            reaped = True
            sys.exit(os.waitstatus_to_exitcode(status) & 255)
        ready = pathlib.Path(os.environ['STOP_LAUNCHES'])
        if not closed and ready.exists() and ready.read_text().strip():
            os.close(master)
            closed = True
        time.sleep(0.02)
    raise TimeoutError('dispatch did not exit after controlling PTY closed')
finally:
    if not closed:
        os.close(master)
    if not reaped:
        try:
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
        except ProcessLookupError:
            pass
'@ | Set-Content $ptyLauncher
# Healthy status seams guarantee an ordinary error takes exactly the unexplained one-retry path.
@'
$script:RouterDiagnosisDns={ param($ApiHost) $env:STOP_MODE -ne 'recovery-term' }
$script:RouterDiagnosisHttp={ param($Uri)
    [IO.File]::AppendAllText($env:STOP_DIAGNOSES,"$Uri`n")
    if ($Uri -like '*connecttest*') {
        if($env:STOP_MODE -eq 'recovery-term') { throw 'fixture offline' }
        return 'Microsoft Connect Test'
    }
    if ($Uri -like '*unresolved*') { return [pscustomobject]@{incidents=@()} }
    $c=Get-Content -Raw (Join-Path $env:M04_REPO_ROOT 'references/model-router/vendor-status.json') | ConvertFrom-Json
    $lane=if($Uri -eq $c.codex.components_url){$c.codex}else{$c.claude}
    [pscustomobject]@{components=@($lane.components | ForEach-Object { [pscustomobject]@{name=$_;id='fixture';status=$(if($env:STOP_MODE -eq 'fallback-success'){'partial_outage'}else{'operational'})} })}
}
'@ | Set-Content $seam
try {
    # A completed terminated stamp is terminal even when an adapter left a usable backup pick.
    foreach($terminal in 'terminated','stopped') {
        $script:stopInvocations=0
        $o=$base.Clone(); $o.OutputPath=Join-Path $temp "stamped-$terminal.md"
        $r=Invoke-RouterDispatch $o {
            param($Vendor,$Arguments)
            $script:stopInvocations++
            $record=[pscustomobject]@{execution_result=$terminal;termination_signal='SIGTERM';pass=$false;failure_category='stopped';backup_pick=[pscustomobject]@{status='ok';vendor='claude';effort='medium'};actual_model=$null;usage=$null}
            Write-RouterDispatchEvidence -Path ($Arguments.OutputPath+'.provenance.json') -Record $record -Context $Arguments.DispatchContext -ExitCode 143
        }
        StopCheck ($script:stopInvocations -eq 1 -and $r.execution_result -eq $terminal) "$terminal stamp prevents cross-vendor fallback"
    }
    foreach($lane in 'codex','claude') {
        foreach($mode in 'success','fallback-success','parent-kill','worker-term','dispatch-term','dispatch-hup','dispatch-int','pty-close','recovery-term','failure','timeout') {
            $name="$lane-$mode"
            $env:STOP_MODE=if($mode -in @('success','fallback-success','parent-kill','failure','recovery-term')){$mode}else{'wait'}
            $env:M04_FAKE_MODE=if($mode -eq 'fallback-success'){if($lane -eq 'codex'){'incident'}else{'claude-incident'}}else{''}
            $env:STOP_LAUNCHES=Join-Path $temp "$name.pids"
            $env:STOP_DIAGNOSES=Join-Path $temp "$name.diagnoses"
            [IO.File]::WriteAllText($env:STOP_LAUNCHES,'')
            [IO.File]::WriteAllText($env:STOP_DIAGNOSES,'')
            Remove-Item (Join-Path $env:DT_MODEL_ROUTER_STATE 'vendor-status-cache.json') -ErrorAction SilentlyContinue
            Remove-Item (Join-Path $env:DT_MODEL_ROUTER_STATE 'vendor-blocks.json') -ErrorAction SilentlyContinue
            $o=$base.Clone(); $o.Lane=$lane; $o.OutputPath=Join-Path $temp "$name.md"; $o.TimeoutMs=if($mode -eq 'timeout'){1800}else{12000}
            if($mode -in @('success','fallback-success')) {
                # Public parameters become SwitchParameter values before CLIXML.
                $o.ReadExtract=$false; $o.SingleDispatch=$false; $o.ByNameRequest=$false
                if($mode -eq 'fallback-success') {
                    $o.Remove('Lane')
                    $roster.jobs.coder.first_vendor=$lane
                    $roster.jobs.coder.first=if($lane -eq 'codex'){'gpt-6.1-sol'}else{'claude-opus-5-5'}
                    $roster.jobs.coder.backup_vendor=if($lane -eq 'codex'){'claude'}else{'codex'}
                    $roster.jobs.coder.backup=if($lane -eq 'codex'){'claude-opus-5-5'}else{'gpt-6.1-sol'}
                    $roster | ConvertTo-Json -Depth 30 | Set-Content (Join-Path $env:DT_MODEL_ROUTER_STATE 'roster.json')
                }
            }
            $optionPath=Join-Path $temp "$name.json"; $o | ConvertTo-Json | Set-Content $optionPath
            $psi=[Diagnostics.ProcessStartInfo]::new('pwsh')
            $launchArgs = @('-NoProfile','-File',$launcher,$optionPath,$fakeCli,$env:M04_REPO_ROOT)
            if ($mode -eq 'pty-close') {
                $psi.FileName = if ($env:DANNY_SKILLS_TEST_PYTHON) { $env:DANNY_SKILLS_TEST_PYTHON } else { 'python' }
                $launchArgs = @($ptyLauncher,$launcher,$optionPath,$fakeCli,$env:M04_REPO_ROOT)
            }
            foreach($arg in $launchArgs) { [void]$psi.ArgumentList.Add($arg) }
            $psi.UseShellExecute=$false; $psi.RedirectStandardOutput=$true; $psi.RedirectStandardError=$true
            $p=[Diagnostics.Process]::Start($psi)
            $stdout=$p.StandardOutput.ReadToEndAsync(); $stderr=$p.StandardError.ReadToEndAsync()
            $watch=[Diagnostics.Stopwatch]::StartNew()
            try {
                while(-not [IO.File]::ReadAllText($env:STOP_LAUNCHES).Trim() -and -not $p.HasExited -and $watch.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 25 }
                $workerIds=@(Get-Content $env:STOP_LAUNCHES)
                if($workerIds.Count -eq 0) { throw "No mock worker launched: $($stderr.GetAwaiter().GetResult())" }
                $diagnosesAtSignal = 0
                if($mode -eq 'parent-kill') {
                    & /bin/kill -KILL -- $p.Id
                    $null=$p.WaitForExit(5000)
                    $deadline=[datetime]::UtcNow.AddSeconds(30)
                    do {
                        Start-Sleep -Milliseconds 100
                        $r=Read-Evidence $o.OutputPath
                    } while (-not $r.finished_utc -and [datetime]::UtcNow -lt $deadline)
                    StopCheck ($r.execution_result -eq 'success') "$name detached host finalizes worker success after caller death"
                    do {
                        $rows=@(Get-Content (Join-Path $env:DT_MODEL_ROUTER_STATE 'outcomes.jsonl') | ConvertFrom-Json | Where-Object { (Get-DispatchValue $_ 'dispatch_id') -eq $r.dispatch_id -and (Get-DispatchValue $_ 'finished_utc') })
                        if ($rows.Count -eq 0) { Start-Sleep -Milliseconds 100 }
                    } while ($rows.Count -eq 0 -and [datetime]::UtcNow -lt $deadline)
                    StopCheck ($rows.Count -eq 1) "$name terminal outcome indexed exactly once"
                    $errText=$stderr.GetAwaiter().GetResult()
                    $hostRoot=[regex]::Match($errText,'DISPATCH_DURABLE_HOST: (.+) pid=').Groups[1].Value
                    StopCheck ($hostRoot -and -not (Test-Path -LiteralPath $hostRoot)) "$name private transport cleaned after caller death"
                    continue
                }
                if($mode -eq 'worker-term') { & /bin/kill -TERM -- "-$($workerIds[0])" }
                if($mode -eq 'dispatch-term') { & /bin/kill -TERM -- $p.Id }
                if($mode -eq 'dispatch-hup') { & /bin/kill -HUP -- $p.Id }
                if($mode -eq 'dispatch-int') { & /bin/kill -INT -- $p.Id }
                if($mode -eq 'recovery-term') {
                    while((Get-Item $env:STOP_DIAGNOSES).Length -eq 0 -and -not $p.HasExited -and $watch.Elapsed.TotalSeconds -lt 15) { Start-Sleep -Milliseconds 25 }
                    StopCheck ((Get-Item $env:STOP_DIAGNOSES).Length -gt 0) "$name enters recovery before signal"
                    $diagnosesAtSignal = (Get-Item $env:STOP_DIAGNOSES).Length
                    & /bin/kill -TERM -- $p.Id
                }
                $afterSignal=[Diagnostics.Stopwatch]::StartNew()
                $done=$p.WaitForExit(25000)
                StopCheck $done "$name exits promptly"
                if(-not $done) { $p.Kill($true); $p.WaitForExit() }
                $outText=$stdout.GetAwaiter().GetResult(); $errText=$stderr.GetAwaiter().GetResult()
                if($mode -eq 'pty-close') { $errText += [IO.File]::ReadAllText($env:STOP_LAUNCHES+'.pty-output').Replace("`r",'') }
                [IO.File]::WriteAllText((Join-Path $stopEvidence "$name.log"),$outText+"`n"+$errText)
                $r=Read-Evidence $o.OutputPath
                $hostRoot=[regex]::Match($errText,'DISPATCH_DURABLE_HOST: (.+) pid=').Groups[1].Value
                StopCheck ($hostRoot -and -not (Test-Path -LiteralPath $hostRoot)) "$name private transport cleaned"
                $hostFiles=[regex]::Match($errText,'stdout=(.+) stderr=(.+)').Groups
                StopCheck ($hostFiles.Count -eq 3 -and (Test-Path -LiteralPath $hostFiles[1].Value) -and (Test-Path -LiteralPath $hostFiles[2].Value)) "$name host output evidence retained"
                Copy-Item ($o.OutputPath+'.provenance.json') (Join-Path $stopEvidence "$name.provenance.json")
                $launchCount=@(Get-Content $env:STOP_LAUNCHES).Count
                [IO.File]::WriteAllText((Join-Path $stopEvidence "$name.count"),[string]$launchCount)
                Copy-Item $env:STOP_LAUNCHES (Join-Path $stopEvidence "$name.pids")
                $targets = Get-Content -Raw ($env:STOP_LAUNCHES + '.fds') | ConvertFrom-Json
                Copy-Item ($env:STOP_LAUNCHES + '.fds') (Join-Path $stopEvidence "$name.fds.json")
                StopCheck ($targets.Count -eq 3 -and @($targets | Where-Object { $_ -match '/dev/pts/|pipe:|socket:' }).Count -eq 0) "$name all worker descriptors are regular files"
                if($mode -in @('success','fallback-success')) {
                    StopCheck ($p.ExitCode -eq 0 -and $r.execution_result -eq 'success' -and $r.pass) "$name exits zero with successful provenance"
                    StopCheck ($launchCount -eq $(if($mode -eq 'fallback-success'){2}else{1})) "$name launch count $launchCount"
                    if($mode -eq 'fallback-success') { StopCheck ($r.fallback_reason -eq 'environment' -and $r.lane -ne $lane) "$name explicit false switches permit cross-vendor fallback" }
                } else {
                    StopCheck ($p.ExitCode -ne 0) "$name exits nonzero"
                    StopCheck ($launchCount -eq $(if($mode -eq 'failure'){2}else{1})) "$name launch count $launchCount"
                }
                if($mode -in @('worker-term','dispatch-term','dispatch-hup','dispatch-int','pty-close','recovery-term')) {
                    $expectedSignal = switch ($mode) { 'dispatch-hup' {'SIGHUP'} 'pty-close' {'SIGHUP'} 'dispatch-int' {'SIGINT'} default {'SIGTERM'} }
                    StopCheck ($r.execution_result -in @('stopped','terminated') -and (Get-DispatchValue $r 'termination_signal') -eq $expectedSignal) "$name stop provenance"
                    StopCheck (-not (Get-DispatchValue $r 'diagnosis') -and -not (Get-DispatchValue $r 'backup_pick') -and ($mode -eq 'recovery-term' -or (Get-Item $env:STOP_DIAGNOSES).Length -eq 0)) "$name skips further diagnosis and backup"
                    StopCheck ($afterSignal.Elapsed.TotalSeconds -lt 8) "$name finishes within eight seconds of signal"
                    if ($mode -eq 'recovery-term') { StopCheck ((Get-Item $env:STOP_DIAGNOSES).Length -eq $diagnosesAtSignal) "$name performs no diagnosis after signal" }
                }
                if($mode -eq 'timeout') { StopCheck ($r.execution_result -eq 'failure' -and $r.termination_reason -match 'INVOKE_TIMEOUT' -and -not (Get-DispatchValue $r 'termination_signal')) "$name remains timeout" }
                if($mode -eq 'failure') { StopCheck ($r.execution_result -eq 'failure' -and $r.diagnosis -eq 'unexplained') "$name retains ordinary diagnosis" }
            } finally {
                if(-not $p.HasExited) { $p.Kill($true); $p.WaitForExit() }
                # Worker sessions are deliberately separate from the launcher tree.
                foreach($recorded in @(Get-Content $env:STOP_LAUNCHES)) { if(Get-Process -Id ([int]$recorded) -ErrorAction SilentlyContinue) { & /bin/kill -KILL -- "-$recorded" } }
                $p.Dispose()
            }
        }
    }
} finally { [IO.File]::WriteAllText($fakeCli,$originalFake) }
if($failures.Count) { throw "Intentional stop regressions: $($failures -join '; ')" }
'SUMMARY: all twenty-two real-wrapper success/fallback/parent-death/stop/retry/timeout/PTY cases and two terminal fallback cases passed; mock vendors only'
