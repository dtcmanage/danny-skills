# Gate-run acceptance (AI-179): a gate dispatch passes only on the runner's exit
# marker and the gate's own GREEN/summary lines, never on the worker's words.
# Every failed rule adds one plain reason; anything missing means FAILED.

function Get-GateRunCommandPattern { '(?m)pwsh\b[^\n]*release-gate\.ps1' }

function Test-GatePromptInvocation {
    # A prompt that tells the worker to run a gate, not one that only names the path
    # ("do NOT run deploy/release-gate.ps1" has no pwsh invocation).
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $false }
    return [regex]::IsMatch($Text, (Get-GateRunCommandPattern))
}

function Get-GatePromptCommand {
    # The gate command as the prompt wrote it: pwsh ... release-gate.ps1 plus its -Flag
    # arguments, without redirections or surrounding prose. $null when absent.
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $null }
    $match = [regex]::Match($Text, '(?m)pwsh\b[^\n`>|;&]*?release-gate\.ps1((?:[ \t]+-[A-Za-z][\w-]*(?:[ \t]+(?:\d+|[^\s`''"><|;&-]*/[^\s`''"><|;&]*))?)*)')
    if (-not $match.Success) { return $null }
    return $match.Value.Trim()
}

function Get-GatePromptKind {
    param([string]$Text)
    if ([regex]::IsMatch([string]$Text, '(?m)release-gate\.ps1[^\n]*\s-Quick\b')) { return 'quick' }
    return 'full'
}

function Get-GateWorkerInstruction {
    param([Parameter(Mandatory)][string]$GateLog, [Parameter(Mandatory)][string]$RunnerPath, [string]$GateCommand)
    $command = if ($GateCommand) { $GateCommand } else { '<the gate command your brief names>' }
    $runner = 'bash "' + $RunnerPath + '" "' + $GateLog + '" -- ' + $command
    return @"

## Gate run (router-enforced; overrides any other redirection in this brief)
Run the gate exactly once, in the foreground, from the directory your brief names, as:
$runner
The runner writes the gate's full output to $GateLog and, when the gate exits, writes $GateLog.exit.json. Never write, edit, move or delete that log or that exit file yourself, and never redirect the gate's output anywhere else.
Wait for the runner to exit on its own. Never send Ctrl-C, kill, or any other signal to it or to the gate. On Codex exec sessions keep polling with write_stdin using empty chars and yield_time_ms of 300000 or more until the session reports the exit. If it looks stuck, report that with the tail of the log instead of interrupting it.
The router decides pass or fail from the exit file and the gate's own GREEN and summary lines, not from your report. In your report quote the runner's exit code and the gate's final lines verbatim.
"@
}

function Test-GateAcceptance {
    param(
        [Parameter(Mandatory)][string]$LogPath,
        [ValidateSet('quick', 'full')][string]$Kind = 'full',
        [string]$Sha,
        [Nullable[datetime]]$NotBeforeUtc,
        [object[]]$Interrupts = @()
    )
    $reasons = [Collections.Generic.List[string]]::new()
    $result = [ordered]@{pass=$false; reasons=@(); kind=$Kind; sha=$null; exit_code=$null; log_path=$LogPath; exit_path=($LogPath + '.exit.json'); summary_path=$null; summary_checked=$false; checked_utc=[datetimeoffset]::UtcNow.ToString('o')}
    $notBefore = if ($null -ne $NotBeforeUtc) { ([datetime]$NotBeforeUtc).ToUniversalTime() } else { $null }
    if ($Sha -and $Sha -notmatch '^[0-9a-f]{40}$') { $reasons.Add("expected sha '$Sha' is not a 40-hex commit") }

    # 1. Runner exit marker.
    $exitPath = $result.exit_path
    if (-not [IO.File]::Exists($exitPath)) {
        $reasons.Add('runner exit file missing (the gate did not exit normally under run-gate.sh, or was interrupted)')
    } else {
        $marker = $null
        try { $marker = [IO.File]::ReadAllText($exitPath) | ConvertFrom-Json -Depth 10 -DateKind String } catch { $reasons.Add('runner exit file is not valid JSON') }
        if ($marker) {
            $codeProperty = $marker.PSObject.Properties['exit_code']
            $code = $null
            if ($codeProperty -and $codeProperty.Value -is [ValueType] -and "$($codeProperty.Value)" -match '^-?\d+$') { $code = [int]$codeProperty.Value }
            if ($null -eq $code) { $reasons.Add('runner exit file has no integer exit_code') }
            else {
                $result.exit_code = $code
                if ($code -ne 0) { $reasons.Add("gate exited $code") }
            }
            $finished = [datetimeoffset]::MinValue
            if (-not [datetimeoffset]::TryParse([string]$marker.PSObject.Properties['finished_utc']?.Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$finished)) {
                $reasons.Add('runner exit file has no finished_utc')
            } elseif ($notBefore -and $finished.UtcDateTime -lt $notBefore) {
                $reasons.Add("runner exit file is stale (finished $($finished.UtcDateTime.ToString('o')) before this dispatch started $($notBefore.ToString('o')))")
            }
            if ([string]$marker.PSObject.Properties['runner']?.Value -notlike 'run-gate.sh/*') { $reasons.Add('runner exit file was not written by run-gate.sh') }
        }
    }

    # 2. The gate's own log lines.
    $text = $null
    if (-not [IO.File]::Exists($LogPath)) { $reasons.Add('gate log missing') }
    else {
        try {
            if ($notBefore -and [IO.File]::GetLastWriteTimeUtc($LogPath) -lt $notBefore) { $reasons.Add('gate log is stale (last written before this dispatch started)') }
            $text = [IO.File]::ReadAllText($LogPath)
        } catch { $reasons.Add('gate log unreadable') }
    }
    if ($null -ne $text) {
        $green = [regex]::Matches($text, '(?m)^release gate GREEN at ([0-9a-f]{40})\b')
        if ($green.Count -eq 0) { $reasons.Add("no 'release gate GREEN at <sha>' line") }
        else {
            $logSha = $green[$green.Count - 1].Groups[1].Value
            $result.sha = $logSha
            if (@($green | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique).Count -gt 1) { $reasons.Add('gate log has GREEN lines for more than one sha') }
            if ($Sha -and $logSha -cne $Sha) { $reasons.Add("gate GREEN sha $logSha does not match expected $Sha") }
        }
        if ($Kind -eq 'quick' -and -not [regex]::IsMatch($text, '(?m)^quick gate GREEN')) { $reasons.Add("no 'quick gate GREEN' line") }
        if ([regex]::IsMatch($text, '(?m)^release gate RED')) { $reasons.Add("gate log has a 'release gate RED' line") }
        if ($text.Contains('gate: interrupted by signal')) { $reasons.Add('gate log records an interrupt (gate: interrupted by signal)') }
        $summary = [regex]::Matches($text, '(?m)^summary: (\S+gate-summary\.json)')
        if ($summary.Count -eq 0) { $reasons.Add("no 'summary: <path>/gate-summary.json' line") }
        else {
            $summaryPath = $summary[$summary.Count - 1].Groups[1].Value
            $result.summary_path = $summaryPath
            if ([IO.File]::Exists($summaryPath)) {
                $result.summary_checked = $true
                $doc = $null
                try { $doc = [IO.File]::ReadAllText($summaryPath) | ConvertFrom-Json -Depth 20 -DateKind String } catch { $reasons.Add('gate summary file is not valid JSON') }
                if ($doc) {
                    $summaryGreen = $doc.PSObject.Properties['green']?.Value
                    if ($summaryGreen -isnot [bool] -or -not $summaryGreen) { $reasons.Add('gate summary file does not record green=true') }
                    $summarySha = [string]$doc.PSObject.Properties['sha']?.Value
                    if ($result.sha -and $summarySha -cne $result.sha) { $reasons.Add("gate summary sha '$summarySha' does not match the GREEN line sha $($result.sha)") }
                }
            }
        }
    }

    # 3. The worker never interrupted anything.
    $sent = @($Interrupts | Where-Object { $null -ne $_ })
    if ($sent.Count -gt 0) {
        $first = $sent[0]
        $reasons.Add("worker sent $($sent.Count) interrupt(s); first $($first.kind) at $($first.timestamp)")
    }

    $result.reasons = @($reasons)
    $result.pass = $reasons.Count -eq 0
    return [pscustomobject]$result
}

function Format-GateAcceptanceLine {
    param([Parameter(Mandatory)][object]$Verdict)
    if ($Verdict.pass) { return "GATE_ACCEPTANCE: PASSED $($Verdict.sha)" }
    return 'GATE_ACCEPTANCE: FAILED: ' + (@($Verdict.reasons) -join '; ')
}
