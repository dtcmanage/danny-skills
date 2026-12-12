#Requires -Version 7.0
# Detached runner for one dt-job job. dt-job.ps1 launches it hidden; never call it directly.
param(
    [Parameter(Mandatory)]
    [string]$RunFolder,

    [Parameter(Mandatory)]
    [string]$JobId
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
# This is already the detached child (including the Windows registry launch path).
Remove-Item Env:CC_SESSION_ID, Env:CC_SESSION_NAME -ErrorAction SilentlyContinue
$env:CC_WORKER = '1'
. (Join-Path $PSScriptRoot 'toolbox-path.ps1')
Enable-DtBuildToolboxPath

# Pass our own values so the dot-sourced param block does not clear them.
. (Join-Path $PSScriptRoot 'dt-job.ps1') -RunFolder $RunFolder -JobId $JobId

$paths = Get-DtJobPaths -RunFolder $RunFolder
$jobDir = Join-Path $paths.Jobs $JobId
$runnerLog = Join-Path $jobDir 'runner.log'
$process = $null
$script:peakMemoryGB = $null
$script:memorySamplingFailed = $false

function Complete-DtJobRun {
    param([Parameter(Mandatory)][string]$Status, $ExitCode, [string]$Reason)
    Invoke-DtJobLocked -RunFolder $RunFolder -Action {
        $record = Get-DtJobRecord -RunFolder $RunFolder -JobId $JobId
        # A terminal result (cancel, reconcile) is never overwritten by this later write.
        if ($null -eq $record -or $record.status -ne 'running') { return }
        $record.exit_code = $ExitCode
        $record | Add-Member -NotePropertyName peak_memory_gb -NotePropertyValue $(if ($script:memorySamplingFailed) { $null } else { $script:peakMemoryGB }) -Force
        $record.last_progress = [DateTime]::UtcNow.ToString('o')
        Remove-DtJobKeyLocks -RunFolder $RunFolder -Record $record
        $record.status = $Status
        $record.status_reason = if ($Reason) { $Reason } else { $null }
        $record.ended = [DateTime]::UtcNow.ToString('o')
        Write-DtJobAtomic -Path ([string]$record.summary_path) -Content ((New-DtJobEnvelope -RunFolder $RunFolder -Record $record) | ConvertTo-Json -Depth 8)
        Set-DtJobState -RunFolder $RunFolder -Record $record -Status $Status -EventType 'completed' -Reason $Reason
        Invoke-DtJobSchedule -RunFolder $RunFolder
    }
}

function Get-DtJobCommandScript {
    param([Parameter(Mandatory)][string]$Command)
    # HEAD behavior except exact exit/one-statement exit guards (31/1,009 recorded commands).
    # Other readers retain HEAD: echoes/assignments see 0, $? readers, if/else tolerance,
    # multi-statement guards and every condition outside one pure LASTEXITCODE comparison
    # (variable on the left, numeric constant on the right, eq/ne/gt/ge/lt/le only).
    # Parentheses, compound/unary conditions and indirect readers retain HEAD's bytes.
    # Unescaped nested -Command expands outside.
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Command, [ref]$tokens, [ref]$errors)
    $body = "`$global:LASTEXITCODE = 0`n$Command"
    if (@($errors).Count -eq 0 -and $null -ne $ast.EndBlock -and @($ast.EndBlock.Statements).Count -gt 0) {
        $last = @($ast.EndBlock.Statements)[-1]
        $offset = $last.Extent.StartOffset
        if ($last -is [System.Management.Automation.Language.ExitStatementAst] -and $null -ne $last.Pipeline) {
            $expression = $last.Pipeline.GetPureExpression()
            if ($expression -is [System.Management.Automation.Language.VariableExpressionAst] -and
                $expression.VariablePath.UserPath -match '(?i)^((global|script|local|private):)?LASTEXITCODE\z') {
                return "$Command`n"
            }
        }
        $condition = if ($last -is [System.Management.Automation.Language.IfStatementAst] -and $last.Clauses.Count -eq 1) { $last.Clauses[0].Item1 } else { $null }
        $comparison = if ($condition -is [System.Management.Automation.Language.PipelineAst] -and $condition.PipelineElements.Count -eq 1) { $condition.GetPureExpression() } else { $null }
        if ($last -is [System.Management.Automation.Language.IfStatementAst] -and
            $last.Clauses.Count -eq 1 -and $null -eq $last.ElseClause -and
            $comparison -is [System.Management.Automation.Language.BinaryExpressionAst] -and
            $comparison.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
            $comparison.Left.VariablePath.UserPath -match '(?i)^((global|script|local|private):)?LASTEXITCODE\z' -and
            $comparison.Right -is [System.Management.Automation.Language.ConstantExpressionAst] -and
            $comparison.Right.StaticType -in @([sbyte], [byte], [int16], [uint16], [int32], [uint32], [int64], [uint64], [single], [double], [decimal], [bigint]) -and
            $comparison.Operator.ToString() -in @('Ieq', 'Ine', 'Igt', 'Ige', 'Ilt', 'Ile', 'Ceq', 'Cne', 'Cgt', 'Cge', 'Clt', 'Cle') -and
            @($last.Clauses[0].Item2.Statements).Count -eq 1 -and
            @($last.Clauses[0].Item2.Statements)[0] -is [System.Management.Automation.Language.ExitStatementAst]) {
            $guard = 'if ($null -eq (Microsoft.PowerShell.Utility\Get-Variable LASTEXITCODE -Scope Global -ValueOnly -ErrorAction Ignore)) { $global:LASTEXITCODE = 0 }; '
            $body = $Command.Substring(0, $offset) + $guard + $Command.Substring($offset)
            return "$body`n`$dtJobOk = `$?`nif (-not `$dtJobOk) { exit 1 }`nexit 0`n"
        }
        $body = $Command.Substring(0, $offset) + "`$global:LASTEXITCODE = 0; " + $Command.Substring($offset)
    }
    return "$body`n`$dtJobOk = `$?`nif (`$global:LASTEXITCODE -ne 0) { exit `$global:LASTEXITCODE }`nif (-not `$dtJobOk) { exit 1 }`nexit 0`n"
}

function Get-DtJobTreeCpuSeconds {
    # CPU seconds used so far by the job process and every process under it.
    param([Parameter(Mandatory)][int]$RootPid, [hashtable]$Tracking = @{})
    if ($IsWindows) {
        $all = @(Get-CimInstance -ClassName Win32_Process -Property ProcessId, ParentProcessId, KernelModeTime, UserModeTime -ErrorAction Stop)
        $children = @{}
        foreach ($p in $all) { $key = [int]$p.ParentProcessId; if (-not $children.ContainsKey($key)) { $children[$key] = [System.Collections.Generic.List[object]]::new() }; $children[$key].Add($p) }
        $byId = @{}; foreach ($p in $all) { $byId[[int]$p.ProcessId] = $p }
        $total = [double]0
        $queue = [System.Collections.Generic.Queue[int]]::new(); $queue.Enqueue($RootPid)
        $seen = [System.Collections.Generic.HashSet[int]]::new()
        while ($queue.Count -gt 0) {
            $id = $queue.Dequeue()
            if (-not $seen.Add($id)) { continue }
            if ($byId.ContainsKey($id)) { $total += ([double]$byId[$id].KernelModeTime + [double]$byId[$id].UserModeTime) / 1e7 }
            if ($children.ContainsKey($id)) { foreach ($c in $children[$id]) { $queue.Enqueue([int]$c.ProcessId) } }
        }
        return $total
    }
    if ($IsLinux) {
        if (-not (Get-Variable DtJobClockTicks -Scope Script -ErrorAction Ignore)) {
            $script:DtJobClockTicks = [double](& getconf CLK_TCK)
        }
        $ticks = $script:DtJobClockTicks
        # Walk only this job's children (including children launched by another
        # thread). Keep observed identities across setsid/reparenting; never find
        # ownership by matching command lines or by PID liveness alone.
        if (-not $Tracking.ContainsKey('members')) {
            $Tracking.members = @{}
            $Tracking.members[$RootPid] = @{ start=$null }
        }
        $Tracking.total = 0.0
        $queue = [Collections.Generic.Queue[int]]::new()
        foreach ($id in @($Tracking.members.Keys)) { $queue.Enqueue($id) }
        $parents = @{}
        $seen = [Collections.Generic.HashSet[int]]::new()
        while ($queue.Count) {
            $id = $queue.Dequeue()
            if (-not $seen.Add($id)) { continue }
            try {
                $stat = [IO.File]::ReadAllText("/proc/$id/stat")
                # comm may contain spaces and parentheses; fields follow its LAST closing parenthesis.
                $fields = $stat.Substring($stat.LastIndexOf(')') + 2) -split '\s+'
                if ($Tracking.members.ContainsKey($id)) {
                    $member = $Tracking.members[$id]
                    if ($null -ne $member.start -and $member.start -cne $fields[19]) {
                        $Tracking.members.Remove($id); continue # PID reused; do not walk its children.
                    }
                } else {
                    if (-not $parents.ContainsKey($id) -or [int]$fields[1] -ne $parents[$id]) { continue }
                    $member = @{ start=$null }; $Tracking.members[$id]=$member
                }
                $member.start = $fields[19]
                # Preserve the existing Linux counter: personal CPU plus waited
                # children, including short tasks which finish between samples.
                # Exited identities disappear from this sum before their waited
                # CPU enters a parent's counter, so it is never credited twice.
                $Tracking.total += ([double]$fields[11] + [double]$fields[12] + [double]$fields[13] + [double]$fields[14]) / $ticks
                foreach ($task in [IO.Directory]::EnumerateDirectories("/proc/$id/task")) {
                    # A thread can exit while the process remains alive. Losing
                    # that thread's children file must not drop process ownership.
                    $childIds = try { [IO.File]::ReadAllText("$task/children").Trim() -split '\s+' } catch { @() }
                    foreach ($child in $childIds) {
                        if ($child) { $parents[[int]$child]=$id; $queue.Enqueue([int]$child) }
                    }
                }
            } catch { $Tracking.members.Remove($id) } # Processes can exit during sampling.
        }
        return $Tracking.total
    }
    return (Get-Process -Id $RootPid -ErrorAction Stop).TotalProcessorTime.TotalSeconds
}

function Get-DtJobTreeMemoryGB {
    param([Parameter(Mandatory)][int]$RootPid)
    if ($IsWindows) {
        $all = @(Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, WorkingSetSize -ErrorAction Stop |
            ForEach-Object { [pscustomobject]@{ id = [int]$_.ProcessId; parent = [int]$_.ParentProcessId; bytes = [double]$_.WorkingSetSize } })
    }
    else {
        $rows = @(& (Get-Command ps -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source -axo 'pid=,ppid=,rss=')
        if ($LASTEXITCODE -ne 0) { throw 'Memory process snapshot failed' }
        $all = @(foreach ($row in $rows) {
            if ($row -match '^\s*(\d+)\s+(\d+)\s+(\d+)\s*$') {
                [pscustomobject]@{ id = [int]$Matches[1]; parent = [int]$Matches[2]; bytes = [double]$Matches[3] * 1KB }
            }
        })
    }
    $byId = @{}; $children = @{}
    foreach ($p in $all) {
        $byId[$p.id] = $p
        if (-not $children.ContainsKey($p.parent)) { $children[$p.parent] = [System.Collections.Generic.List[int]]::new() }
        $children[$p.parent].Add($p.id)
    }
    if (-not $byId.ContainsKey($RootPid)) { return $null } # Child exited during the snapshot.
    $queue = [System.Collections.Generic.Queue[int]]::new(); $queue.Enqueue($RootPid)
    $seen = [System.Collections.Generic.HashSet[int]]::new(); $total = 0.0
    while ($queue.Count -gt 0) {
        $id = $queue.Dequeue()
        if (-not $seen.Add($id)) { continue }
        if ($byId.ContainsKey($id)) { $total += $byId[$id].bytes }
        if ($children.ContainsKey($id)) { foreach ($child in $children[$id]) { $queue.Enqueue($child) } }
    }
    return $total / 1GB
}

function Wait-DtJobProcess {
    # Waits for the job without a time limit unless the job has one, and every heartbeat records whether
    # it made sustained progress: CPU in its process tree, novel output, or file changes in its working
    # directory outside the run folder. Returns $false only when a job time limit ran out.
    param([Parameter(Mandatory)]$Process, [int]$TimeoutSec, [Parameter(Mandatory)][string]$WorkDir, [Parameter(Mandatory)][System.IO.Stream[]]$Outputs, [string]$AdmissionReady, [bool]$Writes = $false)
    $heartbeatSec = Get-DtJobSettingSec -Name 'DT_JOB_HEARTBEAT_SEC' -Default $script:DtJobHeartbeatSec
    $beatPath = Join-Path $jobDir 'heartbeat.json'
    $runRoot = [System.IO.Path]::GetFullPath($paths.Root).TrimEnd('\', '/')
    $sourceId = "dtjob-fs-$JobId"
    $fsWatcher = $null
    try {
        if (-not $Writes) { throw 'Worktree activity is only attributed to declared writers.' }
        $fsWatcher = [System.IO.FileSystemWatcher]::new($WorkDir)
        $fsWatcher.IncludeSubdirectories = $true
        $fsWatcher.InternalBufferSize = 65536
        foreach ($name in 'Changed', 'Created', 'Deleted', 'Renamed') { Register-ObjectEvent -InputObject $fsWatcher -EventName $name -SourceIdentifier "$sourceId-$name" | Out-Null }
        $fsWatcher.EnableRaisingEvents = $true
    }
    catch { $fsWatcher = $null }
    $started = [DateTime]::UtcNow
    $executionStarted = if ($AdmissionReady) { $null } else { $started }
    $lastActivity = $started
    # Scale with a deliberately shortened stall period (including fast fixtures),
    # keeping recovery shorter than detection; production defaults to five minutes.
    $windowSec = [Math]::Min(300, [Math]::Max(1, (Get-DtJobSettingSec -Name 'DT_JOB_STALL_SEC' -Default $script:DtJobStallSec) / 4))
    $progress = New-DtJobProgress -Now $started -WindowSec $windowSec
    $lastCpu = $null; $fileChanges = 0; $newFiles = 0
    $cpuTracking = @{}
    $logStamp = ''
    $lastSample = $started
    $nextBeat = $started
    $nextMemorySample = $started
    try {
        while (-not $Process.HasExited) {
            if ([DateTime]::UtcNow -ge $nextMemorySample) {
                try {
                    $memory = Get-DtJobTreeMemoryGB -RootPid $Process.Id
                    if ($null -ne $memory) { $script:peakMemoryGB = [math]::Round([math]::Max([double]$script:peakMemoryGB, $memory), 2) }
                }
                catch { $script:memorySamplingFailed = $true }
                $nextMemorySample = [DateTime]::UtcNow.AddSeconds(3)
            }
            if ($Process.WaitForExit(1000)) { break }
            if ($null -ne $fsWatcher) {
                foreach ($evt in @(Get-Event -ErrorAction SilentlyContinue | Where-Object { $_.SourceIdentifier -like "$sourceId-*" })) {
                    $full = [string]$evt.SourceEventArgs.FullPath
                    # Attribute worktree events only to declared writers. Job-owned
                    # log changes count for readers too; never count heartbeat/state writes.
                    if ($Writes -and $full -ne $runRoot -and -not $full.StartsWith($runRoot + [IO.Path]::DirectorySeparatorChar, [System.StringComparison]::Ordinal)) { $newFiles++ }
                    Remove-Event -EventIdentifier $evt.EventIdentifier -ErrorAction SilentlyContinue
                }
            }
            $now = [DateTime]::UtcNow
            if ($null -eq $executionStarted -and (Test-Path -LiteralPath $AdmissionReady)) { $executionStarted = $now }
            if ($now -ge $nextBeat) {
                $newLogStamp = (@(Get-ChildItem -LiteralPath (Join-Path $jobDir 'logs') -File -Recurse -ErrorAction SilentlyContinue | Sort-Object FullName | ForEach-Object { "$($_.FullName)|$($_.Length)|$($_.LastWriteTimeUtc.Ticks)" }) -join "`n")
                if ($newLogStamp -cne $logStamp) { $newFiles++; $logStamp = $newLogStamp }
                $cpu = try { Get-DtJobTreeCpuSeconds -RootPid $Process.Id -Tracking $cpuTracking } catch { $null }
                $bytes = [long]0; foreach ($s in $Outputs) { try { $bytes += $s.Position } catch { } }
                $cpuActive = Test-DtJobCpuActivity -Cpu $cpu -LastCpu $lastCpu -ElapsedSec ($now - $lastSample).TotalSeconds
                # Linux router wrappers buffer their pipes in private regular
                # files. Only enumerate this job's explicit worker-io contract,
                # never global temp/session folders or arbitrary output paths.
                $streamPaths = @($Outputs | ForEach-Object { $_.Name })
                foreach ($io in @(Get-ChildItem -LiteralPath (Join-Path $jobDir 'worker-io') -Directory -Filter 'dispatch-io-*' -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -cmatch '^dispatch-io-[0-9a-f]{32}$' -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) })) {
                    $streamPaths += @((Join-Path $io.FullName 'stdout'), (Join-Path $io.FullName 'stderr'))
                }
                $lines = @(Read-DtJobProgressOutput -Progress $progress -Paths $streamPaths)
                $lastActivity = Update-DtJobProgress -Progress $progress -Now $now -CpuActive $cpuActive -FileActive ($newFiles -gt 0) -Lines $lines
                $fileChanges += $newFiles; $newFiles = 0
                if ($null -ne $cpu) { $lastCpu = $cpu }
                $lastSample = $now
                $beat = [ordered]@{ sampled_utc = $now.ToString('o'); last_activity_utc = $lastActivity.ToString('o'); progress_policy = 'sustained'; cpu_seconds = $(if ($null -ne $cpu) { [int]$cpu } else { $null }); output_bytes = $bytes; file_changes = $fileChanges }
                try { Write-DtJobAtomic -Path $beatPath -Content ($beat | ConvertTo-Json -Compress) } catch { }
                $nextBeat = $now.AddSeconds($heartbeatSec)
            }
            if ($TimeoutSec -gt 0 -and $null -ne $executionStarted -and ($now - $executionStarted).TotalSeconds -ge $TimeoutSec) { return $false }
        }
        return $true
    }
    finally {
        if ($null -ne $fsWatcher) {
            $fsWatcher.EnableRaisingEvents = $false
            foreach ($name in 'Changed', 'Created', 'Deleted', 'Renamed') { Unregister-Event -SourceIdentifier "$sourceId-$name" -ErrorAction SilentlyContinue }
            Get-Event -ErrorAction SilentlyContinue | Where-Object { $_.SourceIdentifier -like "$sourceId-*" } | Remove-Event -ErrorAction SilentlyContinue
            $fsWatcher.Dispose()
        }
    }
}

# Set once the child's result is known, so a failed ledger save cannot turn it into a runner error.
$outcome = $null

try {
    $spec = Read-DtJobText -Path (Join-Path $jobDir 'spec.json') | ConvertFrom-Json
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.WorkingDirectory = (Get-Location).ProviderPath
    # This runner was started from the registry profile; restore the caller's allow-listed environment.
    if ($spec.PSObject.Properties['environment'] -and $null -ne $spec.environment) {
        foreach ($property in $spec.environment.PSObject.Properties) { $psi.Environment[$property.Name] = [string]$property.Value }
        # The runner's own heartbeat settings come from the caller too.
        foreach ($property in @($spec.environment.PSObject.Properties | Where-Object { $_.Name -like 'DT_JOB_*' })) { [System.Environment]::SetEnvironmentVariable($property.Name, [string]$property.Value) }
    }
    # Scrub after spec restoration: even legacy or explicit -PassEnv cannot restore session identity.
    . (Join-Path $DtJobRepoRoot 'scripts/worker-session.ps1')
    Set-WorkerSessionEnvironment -StartInfo $psi
    # Legacy specs can restore the headless caller's system-only PATH. Repair
    # the child environment after restoration as well as this runner's PATH.
    $psi.Environment['PATH'] = Get-DtBuildToolboxPath -Path $psi.Environment['PATH']
    # Defense against an inherited watcher environment or legacy job spec.
    $psi.Environment.Remove('DT_BUILD_LEAN_BOOTSTRAP') | Out-Null
    # A job never carries its coordinator's identity tag, so a rotation kill never reaches it.
    $psi.Environment.Remove('DT_BUILD_COORDINATOR_ID') | Out-Null
    $psi.Environment.Remove('DT_BUILD_COORDINATOR_LOCK_HELD') | Out-Null
    $psi.Environment['DT_JOB_ID'] = $JobId
    $psi.Environment['DT_JOB_DIR'] = $jobDir
    # Commands and scripts need the same log contract as model wrappers. Ignore inherited stale paths.
    $logDirectory = Join-Path $jobDir 'logs'
    [IO.Directory]::CreateDirectory($logDirectory) | Out-Null
    $psi.Environment['DT_BUILD_LOG_DIR'] = $logDirectory
    if ($spec.command) {
        $script = Get-DtJobCommandScript -Command ([string]$spec.command)
        $psi.FileName = [System.Environment]::ProcessPath
        foreach ($a in @('-NoProfile', '-NonInteractive', '-EncodedCommand', [System.Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($script)))) { $psi.ArgumentList.Add($a) }
    }
    elseif ([System.IO.Path]::GetExtension([string]$spec.script_path) -eq '.ps1') {
        $psi.FileName = [System.Environment]::ProcessPath
        foreach ($a in @('-NoProfile', '-NonInteractive', '-File', [string]$spec.script_path) + @($spec.argument_list)) { $psi.ArgumentList.Add([string]$a) }
    }
    else {
        $psi.FileName = [string]$spec.script_path
        foreach ($a in @($spec.argument_list)) { $psi.ArgumentList.Add([string]$a) }
    }

    # Only a caller-documented suite opts into serialization.
    $pytestReadyFile = $null
    $exclusiveReason = if ($spec.PSObject.Properties['exclusive_reason'] -and $spec.exclusive_reason -is [string]) { $spec.exclusive_reason } else { $null }
    if (-not [string]::IsNullOrWhiteSpace($exclusiveReason)) {
        $testExe = $psi.FileName
        $testArgs = @($psi.ArgumentList)
        $psi.ArgumentList.Clear()
        $psi.FileName = (Get-Command python, python3 -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
        $psi.ArgumentList.Add((Join-Path $DtJobRepoRoot 'scripts/pytest-lock.py'))
        $psi.ArgumentList.Add('--reason')
        $psi.ArgumentList.Add($exclusiveReason)
        $pytestReadyFile = Join-Path $jobDir ('pytest-ready-' + [guid]::NewGuid().ToString('N'))
        $psi.ArgumentList.Add('--ready-file')
        $psi.ArgumentList.Add($pytestReadyFile)
        $psi.ArgumentList.Add('--')
        $psi.ArgumentList.Add($testExe)
        foreach ($arg in $testArgs) { $psi.ArgumentList.Add($arg) }
    }

    # Recheck under the lock before starting: a job cancelled after launch never runs.
    $proceed = Invoke-DtJobLocked -RunFolder $RunFolder -Action {
        $record = Get-DtJobRecord -RunFolder $RunFolder -JobId $JobId
        if ($null -eq $record -or $record.status -ne 'running') { return $false }
        $record.runner_pid = $PID
        $record.runner_start_utc = Get-DtJobProcessStartUtc -ProcessId $PID
        Save-DtJobRecord -RunFolder $RunFolder -Record $record
        return $true
    }
    if (-not $proceed) { exit 0 }

    # Flush each received chunk on its copying task, never concurrently with a
    # write. Small live lines remain visible; noisy output uses 64 KiB chunks.
    if (-not ('DtJobOutputCopy' -as [type])) {
        Add-Type -TypeDefinition @'
using System.IO;
using System.Threading.Tasks;
public static class DtJobOutputCopy {
    public static async Task CopyAsync(Stream source, Stream destination) {
        var buffer = new byte[65536];
        int count;
        while ((count = await source.ReadAsync(buffer, 0, buffer.Length).ConfigureAwait(false)) != 0) {
            await destination.WriteAsync(buffer, 0, count).ConfigureAwait(false);
            await destination.FlushAsync().ConfigureAwait(false);
        }
    }
}
'@
    }
    $stdoutFile = [System.IO.FileStream]::new((Join-Path $jobDir 'stdout.log'), [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite, 4096, [System.IO.FileOptions]::Asynchronous)
    $stderrFile = [System.IO.FileStream]::new((Join-Path $jobDir 'stderr.log'), [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite, 4096, [System.IO.FileOptions]::Asynchronous)
    try {
        $process = [System.Diagnostics.Process]::Start($psi)
        # Linux may lose StartTime as soon as the child exits. Capture before any ledger wait;
        # null means unavailable, never a reason to replace the child's real exit result.
        $processStartUtc = Get-DtJobProcessStartUtc -Process $process
        $process.StandardInput.Close()
        $copyOut = [DtJobOutputCopy]::CopyAsync($process.StandardOutput.BaseStream, $stdoutFile)
        $copyErr = [DtJobOutputCopy]::CopyAsync($process.StandardError.BaseStream, $stderrFile)

        $stillOurs = Invoke-DtJobLocked -RunFolder $RunFolder -Action {
            $record = Get-DtJobRecord -RunFolder $RunFolder -JobId $JobId
            if ($null -eq $record -or $record.status -ne 'running') { return $false }
            $record.pid = $process.Id
            $record.process_start_utc = $processStartUtc
            $record.last_progress = [DateTime]::UtcNow.ToString('o')
            Save-DtJobRecord -RunFolder $RunFolder -Record $record
            Add-DtJobEvent -RunFolder $RunFolder -JobId $JobId -Type 'process_started' -Status 'running'
            return $true
        }
        if (-not $stillOurs) {
            $process.Kill($true)
            exit 0
        }

        $timeoutSec = [int]$spec.timeout_sec
        # Record is a typed string parameter inherited from dt-job; use a distinct variable here.
        $activityRecord = Get-DtJobRecord -RunFolder $RunFolder -JobId $JobId
        $activityTree = if ($activityRecord.PSObject.Properties['working_tree'] -and -not [string]::IsNullOrWhiteSpace($activityRecord.working_tree)) { $activityRecord.working_tree } else { $psi.WorkingDirectory }
        $isWriter = $activityRecord.PSObject.Properties['writes'] -and [bool]$activityRecord.writes
        $finished = Wait-DtJobProcess -Process $process -TimeoutSec $timeoutSec -WorkDir $activityTree -Outputs @($stdoutFile, $stderrFile) -AdmissionReady $pytestReadyFile -Writes $isWriter
        if (-not $finished) {
            $process.Kill($true)
            $process.WaitForExit()
            [void]$copyOut.Wait(5000); [void]$copyErr.Wait(5000)
            $stdoutFile.Flush(); $stderrFile.Flush()
            $outcome = @{ Status = 'timeout'; ExitCode = $null; Reason = "timed out after $timeoutSec s" }
        }
        else {
            $process.WaitForExit()
            [void]$copyOut.Wait(5000); [void]$copyErr.Wait(5000)
            $stdoutFile.Flush(); $stderrFile.Flush()
            $exitCode = $process.ExitCode
            if ($exitCode -eq 0) { $outcome = @{ Status = 'succeeded'; ExitCode = 0; Reason = $null } }
            else {
                $outcome = @{ Status = 'failed'; ExitCode = $exitCode; Reason = "exit code $exitCode" }
                # Diagnostics must never replace the actual child outcome.
                try {
                    $invocation = if ($spec.PSObject.Properties['command'] -and $spec.command) { [string]$spec.command }
                    elseif ($spec.PSObject.Properties['script_path']) {
                        [string]$spec.script_path + $(if ($spec.PSObject.Properties['argument_list']) { ' ' + ($spec.argument_list -join ' ') })
                    } else { '(invocation unavailable)' }
                    $diagnostic = [Text.Encoding]::UTF8.GetBytes("`nFAILED COMMAND (exit=$exitCode): $invocation`n")
                    $stderrFile.Write($diagnostic, 0, $diagnostic.Length)
                    $stderrFile.Flush()
                } catch { }
            }
        }
        Complete-DtJobRun @outcome
    }
    finally {
        $stdoutFile.Dispose()
        $stderrFile.Dispose()
    }
}
catch {
    $message = [string]$_.Exception.Message
    try { [System.IO.File]::AppendAllText($runnerLog, "$([DateTime]::UtcNow.ToString('o')) $message`n") } catch { }
    if ($null -ne $outcome) {
        # The child finished; only recording it failed. Record the real result, not a runner error.
        Start-Sleep -Milliseconds 200
        Complete-DtJobRun @outcome
        exit 0
    }
    if ($null -ne $process -and -not $process.HasExited) { try { $process.Kill($true) } catch { } }
    Complete-DtJobRun -Status 'failed' -ExitCode $null -Reason "runner error: $message"
    exit 1
}
exit 0
