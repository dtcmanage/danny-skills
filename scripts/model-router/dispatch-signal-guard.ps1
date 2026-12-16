# Signal receipt shared by dispatch and its wrappers. A receipt cancels the
# active worker and is terminal before diagnosis, retry or vendor fallback.
if (-not ('DannySkills.DispatchSignalGuard' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.IO;
using System.Text.Json.Nodes;
namespace DannySkills {
    public static class DispatchSignalGuard {
        static PosixSignalRegistration[] registrations;
        static readonly object gate = new object();
        static string evidencePath;
        static int forwardPid;
        static bool forwarded;
        [DllImport("libc", EntryPoint="kill", SetLastError=true)]
        static extern int Kill(int pid, int signal);
        static void Forward() {
            if (forwardPid == 0 || Signal == null || forwarded) return;
            int number = Signal == "SIGINT" ? 2 : Signal == "SIGHUP" ? 1 : 15;
            if (Kill(forwardPid, number) == 0) forwarded = true;
        }
        public static void ForwardTo(int pid) {
            lock (gate) { forwardPid = pid; Forward(); }
        }
        public static volatile string Signal;
        public static volatile string ReceivedUtc;
        public static volatile string StampError;
        // Only managed code runs on the signal callback thread: no PowerShell
        // delegates/runspace access, outcome locks, console writes or worker waits.
        static void Stamp() {
            if (Signal == null || evidencePath == null) return;
            for (int attempt = 0; attempt < 3; attempt++) {
                string temporary = evidencePath + ".signal-" + Guid.NewGuid().ToString("N");
                try {
                    var record = JsonNode.Parse(File.ReadAllText(evidencePath)).AsObject();
                    if ((string)record["execution_result"] != "terminated")
                        record["worker_execution_result"] = record["execution_result"]?.DeepClone();
                    record["execution_result"] = "terminated";
                    record["termination_signal"] = Signal;
                    record["termination_received_utc"] = ReceivedUtc;
                    if (record["finished_utc"] == null) record["finished_utc"] = ReceivedUtc;
                    File.WriteAllText(temporary, record.ToJsonString());
                    File.Move(temporary, evidencePath, true);
                    StampError = null;
                    return;
                } catch (Exception ex) { StampError = ex.Message; }
                finally { try { File.Delete(temporary); } catch { } }
                System.Threading.Thread.Sleep(10);
            }
        }
        public static void SetEvidencePath(string path) {
            lock (gate) { evidencePath = path; Stamp(); }
        }
        public static void Register() {
            lock (gate) {
                if (registrations != null) return;
                registrations = new PosixSignalRegistration[3];
                var signals = new[] { PosixSignal.SIGHUP, PosixSignal.SIGINT, PosixSignal.SIGTERM };
                for (int i = 0; i < signals.Length; i++) {
                    var signal = signals[i];
                    registrations[i] = PosixSignalRegistration.Create(signal, ctx => {
                        ctx.Cancel = true;
                        lock (gate) {
                            if (Signal == null) {
                                ReceivedUtc = DateTimeOffset.UtcNow.ToString("o");
                                Signal = signal.ToString();
                            }
                            Stamp();
                            Forward();
                        }
                    });
                }
            }
        }
    }
}
'@
}

function Set-DispatchSignalEvidencePath {
    param([Parameter(Mandatory)][string]$Path)
    if (-not $IsWindows -and -not $env:DT_DISPATCH_NO_SIGNAL_GUARD) {
        [DannySkills.DispatchSignalGuard]::SetEvidencePath([IO.Path]::GetFullPath($Path))
    }
}

function Register-DispatchSignalGuard {
    if ($IsWindows -or $env:DT_DISPATCH_NO_SIGNAL_GUARD) { return $false }
    [DannySkills.DispatchSignalGuard]::Register()
    return $true
}

# Linux file descriptors are installed by a tiny exec-only shell. Arguments are
# positional (never interpolated shell code), including paths with metacharacters.
# The shell starts with /dev/null stdin; the CLI consumes its prompt from a
# private regular file, avoiding argv size limits and every caller-owned pipe.
function Set-DispatchWorkerFileStdio {
    param([Diagnostics.ProcessStartInfo]$StartInfo)
    if (-not $IsLinux) { return $null }
    # Under dt-job keep live streams in its private evidence directory. The
    # runner can observe real output without reading other sessions' temp files
    # or requiring the worker to declare worktree writes.
    $ioRoot = if ($env:DT_JOB_DIR) { Join-Path $env:DT_JOB_DIR 'worker-io' } else { [IO.Path]::GetTempPath() }
    $folder = Join-Path $ioRoot ('dispatch-io-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($folder, [IO.UnixFileMode]448)
    $io = [pscustomobject]@{ folder=$folder; prompt=(Join-Path $folder 'stdin'); stdout=(Join-Path $folder 'stdout'); stderr=(Join-Path $folder 'stderr') }
    $program = $StartInfo.FileName
    $arguments = @($StartInfo.ArgumentList)
    $StartInfo.ArgumentList.Clear()
    $StartInfo.FileName = '/bin/sh'
    foreach ($argument in @('-c', 'exec 0</dev/null; input=$1; output=$2; error=$3; shift 3; exec "$@" <"$input" >"$output" 2>"$error"', 'dispatch-worker', $io.prompt, $io.stdout, $io.stderr, $program) + $arguments) {
        [void]$StartInfo.ArgumentList.Add($argument)
    }
    $StartInfo.RedirectStandardInput = $false
    $StartInfo.RedirectStandardOutput = $false
    $StartInfo.RedirectStandardError = $false
    $StartInfo.StandardInputEncoding = $null
    $StartInfo.StandardOutputEncoding = $null
    $StartInfo.StandardErrorEncoding = $null
    return $io
}

function Write-DispatchWorkerPrompt {
    param($Io, [string]$Prompt)
    [IO.File]::WriteAllText($Io.prompt, $Prompt, [Text.UTF8Encoding]::new($false))
}

function Get-DispatchSignalReceipt {
    if (-not ('DannySkills.DispatchSignalGuard' -as [type])) { return $null }
    $signal = [DannySkills.DispatchSignalGuard]::Signal
    if (-not $signal) { return $null }
    [pscustomobject]@{ signal = $signal; received_utc = [DannySkills.DispatchSignalGuard]::ReceivedUtc }
}

function Get-DispatchWorkerStop {
    param([long]$ExitCode, [bool]$TimedOut = $false)
    $receipt = Get-DispatchSignalReceipt
    if ($receipt) {
        return [pscustomobject]@{ execution_result = 'terminated'; signal = $receipt.signal; received_utc = $receipt.received_utc }
    }
    # Our timeout kills the worker too, but remains a timeout, never an operator stop.
    if ($TimedOut) { return $null }
    $number = 0
    if ($ExitCode -gt 128 -and $ExitCode -le 192) { $number = $ExitCode - 128 }
    elseif (-not $IsWindows -and $ExitCode -lt 0 -and $ExitCode -ge -64) { $number = -$ExitCode }
    # .NET exposes Windows STATUS_CONTROL_C_EXIT as either signed or unsigned.
    elseif ($ExitCode -in @(-1073741510, 3221225786)) { $number = 2 }
    if (-not $number) { return $null }
    $names = @{ 1='SIGHUP'; 2='SIGINT'; 3='SIGQUIT'; 6='SIGABRT'; 9='SIGKILL'; 11='SIGSEGV'; 13='SIGPIPE'; 15='SIGTERM' }
    $signal = if ($names.ContainsKey([int]$number)) { $names[[int]$number] } else { "SIG$number" }
    [pscustomobject]@{ execution_result = 'stopped'; signal = $signal; received_utc = [datetimeoffset]::UtcNow.ToString('o') }
}

function Set-DispatchWorkerStopFields {
    param([object]$Record, [object]$Stop)
    if (-not $Stop) { return }
    $Record | Add-Member -Force -NotePropertyName execution_result -NotePropertyValue $Stop.execution_result
    $Record | Add-Member -Force -NotePropertyName termination_signal -NotePropertyValue $Stop.signal
    $Record | Add-Member -Force -NotePropertyName termination_received_utc -NotePropertyValue $Stop.received_utc
}

function Test-DispatchIntentionalStop {
    param([object]$Record)
    return (Get-DispatchValue $Record 'execution_result') -in @('stopped','terminated')
}

function Set-DispatchTerminatedEvidence {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][object]$Receipt)
    $record = Read-RouterDispatchEvidence -Path $Path
    if (-not $record) { return $null }
    if ((Get-DispatchValue $record 'execution_result') -ne 'terminated') {
        $record | Add-Member -Force -NotePropertyName worker_execution_result -NotePropertyValue (Get-DispatchValue $record 'execution_result')
    }
    $record | Add-Member -Force -NotePropertyName execution_result -NotePropertyValue 'terminated'
    $record | Add-Member -Force -NotePropertyName termination_signal -NotePropertyValue $Receipt.signal
    $record | Add-Member -Force -NotePropertyName termination_received_utc -NotePropertyValue $Receipt.received_utc
    if (-not (Get-DispatchValue $record 'finished_utc')) { $record | Add-Member -Force -NotePropertyName finished_utc -NotePropertyValue ([datetimeoffset]::UtcNow.ToString('o')) }
    Write-RouterEvidenceJson -Path $Path -Record $record
    try { Sync-RouterDispatchOutcome -ProvenancePath $Path } catch { [Console]::Error.WriteLine("ROUTER_OUTCOME_INDEX_FAILED: $($_.Exception.Message)") }
    return $record
}
