# Child-only isolation: never mutate the launching session's process environment.
function Set-WorkerSessionEnvironment {
    param([Parameter(Mandatory)][Diagnostics.ProcessStartInfo]$StartInfo)
    foreach ($name in @('CC_SESSION_ID', 'CC_SESSION_NAME')) {
        $null = $StartInfo.Environment.Remove($name)
    }
    $StartInfo.Environment['CC_WORKER'] = '1'
}

# AI-179: a worker that interrupted a running gate reported PASS from partial output.
function Get-WorkerGateRule {
    return 'Never send Ctrl-C, kill, or any other signal to a gate, test suite, build or other command you were told to run to completion. Wait for it to exit on its own, using long waits (on Codex exec sessions, write_stdin with empty chars and yield_time_ms of 300000 or more). If it looks stuck, report that with the tail of its log instead of interrupting it. Report a gate or test result only from its own output (its exit code and its success line), never from your own reading of partial output.'
}

function Get-WorkerSessionRule {
    return 'You are a worker: report result only. NEVER run dt-session-audit, cc-report --needs-danny, ccv2-close-self, or any session-closing/reporting commands. Do not modify Command Center. ' + (Get-WorkerGateRule)
}

# Put the worker in its own process session (Linux). A signal aimed at the launcher's
# process group (for example a parent Codex ending its exec session) then cannot reach
# the worker, and the launcher's own SIGTERM trap decides what happens. setsid execs in
# place when the child is not a group leader, so the worker keeps the launched PID and
# timeout tree-kills still find it. Call after FileName and ArgumentList are final.
function Set-WorkerOwnSession {
    param([Parameter(Mandatory)][Diagnostics.ProcessStartInfo]$StartInfo)
    if (-not $IsLinux -or $env:DT_WORKER_NO_SETSID) { return $false }
    $setsid = '/usr/bin/setsid'
    if (-not [IO.File]::Exists($setsid)) {
        $found = Get-Command setsid -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $found) { return $false }
        $setsid = $found.Source
    }
    if ($StartInfo.FileName -eq $setsid) { return $true }
    $StartInfo.ArgumentList.Insert(0, $StartInfo.FileName)
    $StartInfo.FileName = $setsid
    return $true
}
