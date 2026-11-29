# SIGTERM receipt shared by dispatch and its wrappers. A receipt cancels the
# active worker and is terminal before diagnosis, retry or vendor fallback.
if (-not ('DannySkills.DispatchSignalGuard' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace DannySkills {
    public static class DispatchSignalGuard {
        static PosixSignalRegistration registration;
        public static volatile string Signal;
        public static volatile string ReceivedUtc;
        public static void Register() {
            if (registration != null) return;
            registration = PosixSignalRegistration.Create(PosixSignal.SIGTERM, ctx => {
                ctx.Cancel = true;
                if (Signal == null) { ReceivedUtc = DateTimeOffset.UtcNow.ToString("o"); Signal = "SIGTERM"; }
            });
        }
    }
}
'@
}

function Register-DispatchSignalGuard {
    if ($IsWindows -or $env:DT_DISPATCH_NO_SIGNAL_GUARD) { return $false }
    [DannySkills.DispatchSignalGuard]::Register()
    return $true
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
