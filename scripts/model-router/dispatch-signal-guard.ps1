# SIGTERM trap for dispatch.ps1. When the launcher's process group is signalled, the
# dispatch keeps running so it can still collect the worker's report, then stamps
# provenance execution_result=terminated with the signal and time.
if (-not ('DannySkills.DispatchSignalGuard' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace DannySkills {
    public static class DispatchSignalGuard {
        static PosixSignalRegistration registration;
        public static string Signal;
        public static string ReceivedUtc;
        public static void Register() {
            if (registration != null) return;
            registration = PosixSignalRegistration.Create(PosixSignal.SIGTERM, ctx => {
                ctx.Cancel = true;
                if (Signal == null) { Signal = "SIGTERM"; ReceivedUtc = DateTimeOffset.UtcNow.ToString("o"); }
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

function Set-DispatchTerminatedEvidence {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][object]$Receipt)
    $record = Read-RouterDispatchEvidence -Path $Path
    if (-not $record) { return $null }
    $record | Add-Member -Force -NotePropertyName worker_execution_result -NotePropertyValue (Get-DispatchValue $record 'execution_result')
    $record | Add-Member -Force -NotePropertyName execution_result -NotePropertyValue 'terminated'
    $record | Add-Member -Force -NotePropertyName termination_signal -NotePropertyValue $Receipt.signal
    $record | Add-Member -Force -NotePropertyName termination_received_utc -NotePropertyValue $Receipt.received_utc
    if (-not (Get-DispatchValue $record 'finished_utc')) { $record | Add-Member -Force -NotePropertyName finished_utc -NotePropertyValue ([datetimeoffset]::UtcNow.ToString('o')) }
    Write-RouterEvidenceJson -Path $Path -Record $record
    try { Sync-RouterDispatchOutcome -ProvenancePath $Path } catch { [Console]::Error.WriteLine("ROUTER_OUTCOME_INDEX_FAILED: $($_.Exception.Message)") }
    return $record
}
