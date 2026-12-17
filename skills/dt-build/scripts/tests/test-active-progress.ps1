# Real runner, fake routed wrappers: no model CLI, external transport or existing jobs.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../../../../scripts/lib/runtime-test-admission.ps1')
Enter-RuntimeTestSuite
$scripts = Split-Path -Parent $PSScriptRoot
. (Join-Path $scripts 'dt-job.ps1')
$root = Join-Path ([IO.Path]::GetTempPath()) ('active-progress-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($root)
$env:DT_BUILD_STATE_DIR = "$root/registry"
$env:DT_BUILD_HEADLESS = '1'
$env:DT_JOB_HEARTBEAT_SEC = '1'
$env:DT_JOB_STALL_SEC = '8'
$children = [Collections.Generic.List[object]]::new()
$failed=0; $passed=0
function Check($Ok, $Message) {
    if ($Ok) { $script:passed++ } else { $script:failed++; "ASSERT_FAIL: $Message" }
}
function Read-RunningActivity($Runs) {
    $running=0
    foreach ($run in $Runs) {
        if ($run.process.HasExited) { continue }
        $running++
        $beatPath = "$($run.dir)/heartbeat.json"
        if (-not (Test-Path $beatPath)) { continue }
        $beat = Read-DtJobText $beatPath | ConvertFrom-Json
        if (([DateTime]::Parse($beat.sampled_utc)-[DateTime]::Parse((Get-DtJobRecord $run.rf 'j-0001').started)).TotalSeconds -ge 11) {
            $run.activity = Get-DtJobActivity $run.rf (Get-DtJobRecord $run.rf 'j-0001')
        }
    }
    return $running
}
try {
    # Bound fixture concurrency too, on isolated run/tree roots. Only two cases
    # burn CPU; setsid changes the session without losing parentage.
    $caseBudget = Get-TestWorkerBudget -Limit 2
    $cases = if ($IsLinux) { @('new-cpu','legacy-cpu','new-output','new-files','legacy-idle','static-dirty','new-routed-output','legacy-routed-output','routed-chatter') } else { @('new-output','new-files','legacy-idle','static-dirty') }
    $runs = @()
    foreach ($case in $cases) {
        while ((Read-RunningActivity $runs) -ge $caseBudget) { Start-Sleep -Milliseconds 150 }
        $rf = "$root/$case/run"; $tree = "$root/$case/tree"
        $dir = "$rf/jobs/j-0001"
        [void][IO.Directory]::CreateDirectory($dir); [void][IO.Directory]::CreateDirectory($tree)
        [IO.File]::WriteAllText("$tree/dirty.txt", 'unchanged pre-existing dirt')
        $wrapper = "$root/$case/wrapper.ps1"
        $body = switch -Wildcard ($case) {
            '*-cpu' { "& /usr/bin/setsid python3 -c 'import time`nend=time.monotonic()+16`nwhile time.monotonic()<end: pass'" }
            '*-output' { '1..16 | ForEach-Object { "case_$_ passed"; Start-Sleep -Milliseconds 1000 }' }
            '*-files' { '1..16 | ForEach-Object { [IO.File]::AppendAllText(' + "'" + "$tree/dirty.txt".Replace("'","''") + "', 'changed'); Start-Sleep -Milliseconds 1000 }" }
            default { 'Start-Sleep 16' }
        }
        # An extra ScriptPath wrapper mirrors dt-job -> launcher -> dispatch -> CLI.
        [IO.File]::WriteAllText($wrapper, $body)
        if ($case -like '*routed*') {
            # Use the actual router's file-stdio and session-detachment helpers;
            # substitute only the CLI workload. No model selection or call.
            $seam = (Join-Path $scripts '../../../scripts/model-router/dispatch-signal-guard.ps1').Replace("'","''")
            $session = (Join-Path $scripts '../../../scripts/worker-session.ps1').Replace("'","''")
            $payload = if ($case -eq 'routed-chatter') { '1..16 | ForEach-Object { "still waiting retry $_"; Start-Sleep 1 }' }
                else { '1..16 | ForEach-Object { "routed_case_$_ passed"; Start-Sleep 1 }' }
            $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($payload))
            $routed = @'
. '__SEAM__'
. '__SESSION__'
$psi = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh'))
$psi.UseShellExecute=$false
foreach ($arg in @('-NoProfile','-EncodedCommand','__ENCODED__')) { $psi.ArgumentList.Add($arg) }
$io = Set-DispatchWorkerFileStdio $psi
Write-DispatchWorkerPrompt $io 'fake CLI'
$null = Set-WorkerOwnSession $psi
$p = [Diagnostics.Process]::Start($psi)
try { $p.WaitForExit(); exit $p.ExitCode }
finally { if (-not $p.HasExited) { $p.Kill($true); $p.WaitForExit() }; $p.Dispose(); Remove-Item -LiteralPath $io.folder -Recurse -Force }
'@
            [IO.File]::WriteAllText($wrapper, $routed.Replace('__SEAM__',$seam).Replace('__SESSION__',$session).Replace('__ENCODED__',$encoded))
        }
        $launcher = "$root/$case/launch.ps1"
        [IO.File]::WriteAllText($launcher, "& '" + $wrapper.Replace("'","''") + "'`nexit `$LASTEXITCODE")
        $jobRecord = [pscustomobject]@{
            job_id='j-0001'; kind='command'; status='running'; status_reason=$null
            exit_code=$null; started=[DateTime]::UtcNow.ToString('o'); ended=$null
            last_progress=$null; pid=$null; process_start_utc=$null; runner_pid=$null; runner_start_utc=$null
            depends_on=@(); mutates=@(); working_directory=$tree
            output_path="$dir/stdout.log"; stderr_path="$dir/stderr.log"; summary_path="$dir/summary.json"
        }
        $spec = @{ command=$null; script_path=$launcher; argument_list=@(); timeout_sec=0 }
        if (-not $case.StartsWith('legacy-')) {
            $jobRecord | Add-Member working_tree $tree
            $jobRecord | Add-Member writes ($case -eq 'new-files' -or $case -eq 'static-dirty')
            $spec.environment = @{ DT_JOB_HEARTBEAT_SEC='1'; DT_JOB_STALL_SEC='8' }
        }
        Save-DtJobRecord $rf $jobRecord
        Write-DtJobAtomic "$dir/spec.json" ($spec | ConvertTo-Json -Depth 5)
        $psi = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh'))
        foreach ($arg in @('-NoProfile','-File',"$scripts/dt-job-runner.ps1",'-RunFolder',$rf,'-JobId','j-0001')) { $psi.ArgumentList.Add($arg) }
        $psi.WorkingDirectory=$tree
        $p = [Diagnostics.Process]::Start($psi); $children.Add($p)
        $runs += @{ process=$p; rf=$rf; dir=$dir; case=$case; activity=$null }
    }
    # Read-only observations never call status/wait, write a heartbeat or provide
    # activity. Check every case while running, then require its real exit result.
    do {
        $running=Read-RunningActivity $runs
        if ($running) { Start-Sleep -Milliseconds 150 }
    } while ($running)
    foreach ($run in $runs) {
        $run.process.WaitForExit()
        $r = Get-DtJobRecord $run.rf 'j-0001'
        Check ($run.process.ExitCode -eq 0 -and $r.status -eq 'succeeded') "$($run.case) real runner preserves exit outcome"
        $expected = $run.case -notin @('legacy-idle','static-dirty','routed-chatter')
        Check ($null -ne $run.activity -and $run.activity.stalled -eq (-not $expected)) "$($run.case) running activity matches observations: $($run.activity | ConvertTo-Json -Compress)"
    }

    if ($IsLinux) {
        $ast = [Management.Automation.Language.Parser]::ParseFile("$scripts/dt-job-runner.ps1", [ref]$null, [ref]$null)
        $fn = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-DtJobTreeCpuSeconds'}, $true)
        . ([scriptblock]::Create($fn.Extent.Text))
        # Hold an intermediate parent until discovery, then let it exit. The
        # busy grandchild is reparented; track its kernel creation tick thereafter.
        $python = (Get-Command python3 -CommandType Application | Select-Object -First 1).Source
        $fixture = "$root/reparent.py"
        [IO.File]::WriteAllText($fixture, @'
import os, pathlib, resource, sys, time
root = pathlib.Path(sys.argv[1])
if os.fork() == 0:
    end = time.process_time() + .2
    while time.process_time() < end:
        pass
    os._exit(0)
os.wait()
usage = resource.getrusage(resource.RUSAGE_CHILDREN)
(root / 'waited.cpu').write_text(str(usage.ru_utime + usage.ru_stime))
if os.fork() == 0:
    if os.fork() == 0:
        os.setsid()
        (root / 'busy.pid.tmp').write_text(str(os.getpid()))
        os.replace(root / 'busy.pid.tmp', root / 'busy.pid')
        while not (root / 'stop').exists():
            pass
        os._exit(0)
    while not (root / 'detach').exists():
        time.sleep(.02)
    os._exit(0)
while not (root / 'stop').exists():
    time.sleep(.02)
'@)
        $psi = [Diagnostics.ProcessStartInfo]::new($python)
        $psi.ArgumentList.Add($fixture); $psi.ArgumentList.Add($root)
        $p = [Diagnostics.Process]::Start($psi); $children.Add($p)
        $deadline = [DateTime]::UtcNow.AddSeconds(30)
        $busy = $null
        while ([DateTime]::UtcNow -lt $deadline) {
            if ($p.HasExited) { throw 'Reparent fixture exited before publishing its worker PID' }
            $busyId = 0
            if ([IO.File]::Exists("$root/busy.pid") -and
                [int]::TryParse([IO.File]::ReadAllText("$root/busy.pid"), [ref]$busyId) -and $busyId -gt 1) {
                $candidate = Get-Process -Id $busyId -ErrorAction SilentlyContinue
                if ($candidate -and $candidate.Parent -and $candidate.Parent.Parent -and
                    $candidate.Parent.Parent.Id -eq $p.Id) {
                    $busy = $candidate
                    break
                }
                if ($candidate) { $candidate.Dispose() }
            }
            Start-Sleep -Milliseconds 20
        }
        if (-not $busy) { throw 'Timed out waiting for a valid worker PID owned by the reparent fixture' }
        $children.Add($busy)
        $tracking=@{}
        $before = Get-DtJobTreeCpuSeconds $p.Id -Tracking $tracking
        $waitedCpu = [double]::Parse([IO.File]::ReadAllText("$root/waited.cpu"), [Globalization.CultureInfo]::InvariantCulture)
        Check ($before -ge $waitedCpu-.02) 'CPU of short waited-for children is preserved between samples'
        Check ($tracking.members.ContainsKey($busyId)) 'sampler discovers only descendants of the owned root'
        [IO.File]::WriteAllText("$root/detach", '')
        Start-Sleep -Seconds 2
        $after = Get-DtJobTreeCpuSeconds $p.Id -Tracking $tracking
        Check ($after-$before -gt 0.2) 'identity-tracked detached worker continues contributing actual CPU'
        # Inject a mismatched creation tick for an otherwise live owned PID.
        # A reused PID must not be counted or traversed.
        $tracking.members[$busyId].start='impossible-old-start'
        $before=$tracking.total
        $after=Get-DtJobTreeCpuSeconds $p.Id -Tracking $tracking
        Check (-not $tracking.members.ContainsKey($busyId) -and $after-$before -lt 0.2) 'PID reuse rejects CPU and children, despite a live PID'
        [IO.File]::WriteAllText("$root/stop", '')
        $p.WaitForExit()
    }
} finally {
    if ($IsLinux) { [IO.File]::WriteAllText("$root/stop", '') }
    foreach ($p in $children) {
        if (-not $p.HasExited) {
            # A malformed/stale PID must never target this test or its ancestors.
            $ancestor = Get-Process -Id $PID
            $safe = $true
            $seen = @{}
            while ($ancestor) {
                if ($ancestor.Id -eq $p.Id -or $seen.ContainsKey($ancestor.Id)) { $safe = $false; break }
                $seen[$ancestor.Id] = $true
                $ancestor = $ancestor.Parent
            }
            if ($p.Id -le 1 -or -not $safe) { throw "Refusing to kill unsafe process tree $($p.Id)" }
            $p.Kill($true); $p.WaitForExit()
        }
        $p.Dispose()
    }
    Remove-Item -LiteralPath $root -Recurse -Force
}
"SUMMARY: $passed passed, $failed failed"
if ($failed) { exit 1 }
