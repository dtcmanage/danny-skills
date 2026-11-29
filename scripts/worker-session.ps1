# Child-only isolation: never mutate the launching session's process environment.
function Set-WorkerSessionEnvironment {
    param([Parameter(Mandatory)][Diagnostics.ProcessStartInfo]$StartInfo)
    foreach ($name in @('CC_SESSION_ID', 'CC_SESSION_NAME')) {
        $null = $StartInfo.Environment.Remove($name)
    }
    $StartInfo.Environment['CC_WORKER'] = '1'
}

function Get-WorkerSessionRule {
    return 'You are a worker: report result only. NEVER run dt-session-audit, cc-report --needs-danny, ccv2-close-self, or any session-closing/reporting commands. Do not modify Command Center.'
}
