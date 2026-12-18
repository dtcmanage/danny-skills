# Post-run scan of a worker's own tool-call log for interrupts it sent (AI-179).
# A worker that sends Ctrl-C or kill to a command it was told to run to completion
# can turn a running gate into a false "exit 0". Never throws: an unreadable or
# missing log returns scanned=false with an empty list.

$script:WorkerKillCommandPattern = '(?:^|[;&|(\n`{]|\$\(|\b(?:then|do|else|sudo|xargs|exec|nohup|command|env|timeout\s+\S+)\s)\s*(?:\S*/)?(?:kill|pkill|killall)(?=\s|$)'

function ConvertFrom-WorkerJsStringLiteral {
    # Decode the body of a JSON or JavaScript string literal (quotes removed).
    param([string]$Text)
    $decoded = [regex]::Replace($Text, '\\(u\{([0-9a-fA-F]{1,6})\}|u([0-9a-fA-F]{4})|x([0-9a-fA-F]{2})|(.))', {
        param($m)
        if ($m.Groups[2].Success) { return [char]::ConvertFromUtf32([Convert]::ToInt32($m.Groups[2].Value, 16)) }
        if ($m.Groups[3].Success) { return [string][char][Convert]::ToInt32($m.Groups[3].Value, 16) }
        if ($m.Groups[4].Success) { return [string][char][Convert]::ToInt32($m.Groups[4].Value, 16) }
        switch -CaseSensitive ($m.Groups[5].Value) { 'n' { "`n" } 'r' { "`r" } 't' { "`t" } '0' { [string][char]0 } default { $m.Groups[5].Value } }
    })
    return $decoded
}

function Get-WorkerStringFields {
    # Every value of a named key in JSON or embedded-JS text: "key":"v", key:"v", key:'v', or key:["a","b"].
    param([string]$Text, [string]$Key)
    $values = [Collections.Generic.List[string]]::new()
    $literal = '"(?:[^"\\]|\\.)*"|''(?:[^''\\]|\\.)*'''
    $pattern = '(?<![\w$])["'']?' + [regex]::Escape($Key) + '["'']?\s*:\s*(' + $literal + '|\[(?:\s*(?:' + $literal + ')\s*,?)*\s*\])'
    foreach ($match in [regex]::Matches($Text, $pattern)) {
        $raw = $match.Groups[1].Value
        if ($raw.StartsWith('[')) {
            $parts = foreach ($item in [regex]::Matches($raw, $literal)) { ConvertFrom-WorkerJsStringLiteral $item.Value.Substring(1, $item.Value.Length - 2) }
            # argv form: each element can itself be a shell script (bash -lc "<script>").
            $values.Add((@($parts) -join ' '))
            foreach ($part in @($parts)) { $values.Add([string]$part) }
        } else { $values.Add((ConvertFrom-WorkerJsStringLiteral $raw.Substring(1, $raw.Length - 2))) }
    }
    return ,$values
}

function Get-WorkerInterruptDetail {
    param([string]$Text)
    $flat = ($Text -replace '[\x00-\x1f]', {
        param($m) '\u{0:x4}' -f [int][char]$m.Value
    })
    if ($flat.Length -gt 200) { $flat = $flat.Substring(0, 197) + '...' }
    return $flat
}

function Test-WorkerKillCommand {
    param([string]$Command)
    if ([string]::IsNullOrEmpty($Command)) { return $false }
    return [regex]::IsMatch($Command, $script:WorkerKillCommandPattern)
}

function Find-CodexWorkerInterrupt {
    param([string]$Path)
    $found = [Collections.Generic.List[object]]::new()
    foreach ($line in [IO.File]::ReadLines($Path)) {
        if ($line -notmatch '"(?:function_call|custom_tool_call)"') { continue }
        try { $event = $line | ConvertFrom-Json -Depth 40 -DateKind String } catch { continue }
        $payload = $event.PSObject.Properties['payload']
        if (-not $payload -or -not $payload.Value) { continue }
        $payload = $payload.Value
        $type = [string]$payload.PSObject.Properties['type']?.Value
        if ($type -notin @('function_call', 'custom_tool_call')) { continue }
        $name = [string]$payload.PSObject.Properties['name']?.Value
        $body = @(foreach ($field in @('arguments', 'input')) {
            $value = $payload.PSObject.Properties[$field]?.Value
            if ($null -eq $value) { continue }
            if ($value -is [string]) { $value } else { $value | ConvertTo-Json -Depth 20 -Compress }
        }) -join "`n"
        $stamp = [string]$event.PSObject.Properties['timestamp']?.Value
        $ctrl = $false
        foreach ($chars in (Get-WorkerStringFields -Text $body -Key 'chars')) {
            if ($chars.Contains([char]3) -or $chars.Contains([char]0x1c)) { $ctrl = $true }
        }
        if ($ctrl) {
            $found.Add([pscustomobject]@{timestamp=$stamp; kind='ctrl-c'; detail=(Get-WorkerInterruptDetail "$name $body".Trim())})
            continue
        }
        $commands = [Collections.Generic.List[string]]::new()
        foreach ($key in @('cmd', 'command')) { foreach ($value in (Get-WorkerStringFields -Text $body -Key $key)) { $commands.Add($value) } }
        if ($name -in @('shell', 'local_shell') -and $commands.Count -eq 0) { $commands.Add($body) }
        foreach ($command in $commands) {
            if (Test-WorkerKillCommand $command) {
                $found.Add([pscustomobject]@{timestamp=$stamp; kind='kill'; detail=(Get-WorkerInterruptDetail $command)})
                break
            }
        }
    }
    return ,$found
}

function Find-ClaudeWorkerInterrupt {
    # Claude transcripts and stream-json logs share the assistant message shape.
    param([string]$Path, [ref]$SawEvents)
    $found = [Collections.Generic.List[object]]::new()
    $events = 0
    foreach ($line in [IO.File]::ReadLines($Path)) {
        $trimmed = $line.Trim()
        if (-not $trimmed.StartsWith('{')) { continue }
        try { $event = $trimmed | ConvertFrom-Json -Depth 60 -DateKind String } catch { continue }
        $events++
        if (-not $trimmed.Contains('tool_use')) { continue }
        $message = $event.PSObject.Properties['message']?.Value
        if ($message -isnot [psobject]) { continue }
        $content = @($message.PSObject.Properties['content']?.Value | Where-Object { $null -ne $_ })
        $stamp = [string]$event.PSObject.Properties['timestamp']?.Value
        foreach ($block in $content) {
            if ($block -isnot [psobject] -or [string]$block.PSObject.Properties['type']?.Value -ne 'tool_use') { continue }
            $name = [string]$block.PSObject.Properties['name']?.Value
            $toolInput = $block.PSObject.Properties['input']?.Value
            if ($name -in @('KillShell', 'KillBash', 'TaskStop')) {
                $detail = $name + ' ' + $(if ($toolInput) { $toolInput | ConvertTo-Json -Depth 10 -Compress } else { '' })
                $found.Add([pscustomobject]@{timestamp=$stamp; kind='kill'; detail=(Get-WorkerInterruptDetail $detail.Trim())})
                continue
            }
            if ($name -eq 'Bash' -and $toolInput) {
                $command = [string]$toolInput.PSObject.Properties['command']?.Value
                if (Test-WorkerKillCommand $command) {
                    $found.Add([pscustomobject]@{timestamp=$stamp; kind='kill'; detail=(Get-WorkerInterruptDetail $command)})
                }
            }
        }
    }
    if ($SawEvents) { $SawEvents.Value = $events -gt 0 }
    return ,$found
}

function Find-WorkerInterrupt {
    <#
    Returns {scanned, lane, path, interrupts[]}; each interrupt is {timestamp, kind ('ctrl-c'|'kill'), detail}.
    Codex: the rollout jsonl. Claude: a transcript or stream-json log; a file with no JSON
    events (for example a plain stderr stream) counts as not scanned.
    #>
    param([ValidateSet('codex', 'claude')][string]$Lane, [string]$Path)
    $result = [pscustomobject]@{scanned=$false; lane=$Lane; path=$(if ($Path) { $Path } else { $null }); interrupts=@()}
    try {
        if ([string]::IsNullOrWhiteSpace($Path) -or -not [IO.File]::Exists($Path)) { return $result }
        if ($Lane -eq 'codex') {
            $list = Find-CodexWorkerInterrupt -Path $Path
            $result.scanned = $true
        } else {
            $saw = $false
            $list = Find-ClaudeWorkerInterrupt -Path $Path -SawEvents ([ref]$saw)
            $result.scanned = $saw
        }
        $result.interrupts = @($list)
    } catch {
        $result.scanned = $false
        $result.interrupts = @()
    }
    return $result
}

function Find-ClaudeWorkerTranscript {
    # Headless claude -p persists its session as <projects>/<cwd-slug>/<session_id>.jsonl.
    param([string]$SessionId)
    if ($SessionId -notmatch '^[0-9a-fA-F-]{8,64}$') { return $null }
    $roots = @()
    if ($env:DT_MODEL_ROUTER_CLAUDE_PROJECTS) { $roots += $env:DT_MODEL_ROUTER_CLAUDE_PROJECTS }
    elseif ($env:CLAUDE_CONFIG_DIR) { $roots += (Join-Path $env:CLAUDE_CONFIG_DIR 'projects') }
    else { $roots += (Join-Path $HOME '.claude/projects') }
    foreach ($root in $roots) {
        try {
            if (-not [IO.Directory]::Exists($root)) { continue }
            foreach ($folder in [IO.Directory]::EnumerateDirectories($root)) {
                $candidate = Join-Path $folder "$SessionId.jsonl"
                if ([IO.File]::Exists($candidate)) { return $candidate }
            }
        } catch { }
    }
    return $null
}
