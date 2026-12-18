#Requires -Version 7.0
# Once-per-session rulebook loads (dot-sourced by read-coordinator-rulebook.ps1).
# A section prints in full the first time a session loads it. A repeat load of the same text in
# the same session prints a one-line notice ONLY when the session transcript proves the model
# still holds the complete earlier output: the earlier tool result (after the cached load point)
# carries the section's end marker plus evenly spaced probe lines from its body, and no context
# compaction is recorded after that point. Anything else (no session id, transcript not found by
# session id, transcript shrunk, compaction, truncated or missing tool output, changed text,
# unreadable cache) prints the full section again. The cache stores hashes and offsets only,
# never policy text.
Set-StrictMode -Version Latest

function Get-RulebookSessionId {
    param([Parameter(Mandatory)][string]$CoordinatorHost)
    # Each host's own id first; then the other host's, for a section loaded under a different -CoordinatorHost.
    $order = if ($CoordinatorHost -eq 'codex') { @('codex', 'claude') } else { @('claude', 'codex') }
    foreach ($kind in $order) {
        $value = if ($kind -eq 'claude') { $env:CLAUDE_CODE_SESSION_ID } else { $env:CODEX_THREAD_ID }
        if ($value -and $value -match '^[A-Za-z0-9._-]{1,128}$' -and $value -notin @('.', '..')) {
            return [pscustomobject]@{ host = $kind; id = $value }
        }
    }
    return $null
}

function Get-RulebookTextHash([string]$Text) {
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Text))).ToLowerInvariant()
}

function Get-RulebookEndMarker {
    param([string]$CoordinatorHost, [string]$Section, [string]$Sha)
    return "[dt-build rulebook $CoordinatorHost/$Section sha $($Sha.Substring(0, 12)) complete]"
}

function Get-RulebookCachePath {
    param([Parameter(Mandatory)]$Session, [Parameter(Mandatory)][string]$CoordinatorHost, [Parameter(Mandatory)][string]$Section)
    $root = if ($env:DT_BUILD_RULEBOOK_CACHE_DIR) { $env:DT_BUILD_RULEBOOK_CACHE_DIR }
        elseif ($IsWindows) { Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'dt-build/rulebook-loads' }
        elseif ($env:XDG_CACHE_HOME) { Join-Path $env:XDG_CACHE_HOME 'dt-build/rulebook-loads' }
        else { Join-Path $HOME '.cache/dt-build/rulebook-loads' }
    $key = (Get-RulebookTextHash "$($Session.host)`n$($Session.id)").Substring(0, 32)
    return Join-Path (Join-Path $root $key) "$CoordinatorHost-$Section.json"
}

function Get-RulebookTranscript {
    param([Parameter(Mandatory)]$Session)
    # Session-id discovery only: a cwd guess could prove another session's context.
    . (Join-Path $PSScriptRoot 'context-guard.ps1')
    $saved = @{ claude = $env:CLAUDE_CODE_SESSION_ID; codex = $env:CODEX_THREAD_ID }
    try {
        if ($Session.host -eq 'claude') { $env:CLAUDE_CODE_SESSION_ID = $Session.id } else { $env:CODEX_THREAD_ID = $Session.id }
        $method = $null
        $path = Find-DtCtxTranscript -TranscriptHost $Session.host -DiscoveryMethod ([ref]$method)
        if ($method -ne 'session-id' -or -not $path -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
        return [IO.Path]::GetFullPath($path)
    } catch { return $null }
    finally { $env:CLAUDE_CODE_SESSION_ID = $saved.claude; $env:CODEX_THREAD_ID = $saved.codex }
}

function Get-RulebookProbeLines {
    param([Parameter(Mandatory)][string]$Text)
    # Lines that survive JSON encoding unchanged, so a raw-text probe proves a verbatim copy.
    $eligible = @($Text -split "`n" | Where-Object { $_.Length -ge 40 -and $_ -cmatch '^[\x20-\x7E]+$' -and $_ -notmatch '["\\<>&]' })
    if ($eligible.Count -le 16) { return $eligible }
    $picked = [Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt 16; $i++) { $picked.Add($eligible[[int][Math]::Floor($i * ($eligible.Count - 1) / 15)]) }
    return @($picked)
}

function Get-RulebookTranscriptTail {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][long]$Offset)
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
    try {
        if ($stream.Length -lt $Offset) { return $null }
        $null = $stream.Seek($Offset, [IO.SeekOrigin]::Begin)
        $reader = [IO.StreamReader]::new($stream, [Text.UTF8Encoding]::new($false))
        return $reader.ReadToEnd()
    } finally { $stream.Dispose() }
}

function Get-RulebookVisibleToolText {
    param([Parameter(Mandatory)]$Row, [Parameter(Mandatory)][string]$TranscriptHost)
    # Model-visible tool output only; never toolUseResult.stdout (a persisted preview hides the rest).
    $texts = [Collections.Generic.List[string]]::new()
    if ($TranscriptHost -eq 'claude') {
        if ($Row.PSObject.Properties['type'] -and $Row.type -eq 'user' -and $Row.PSObject.Properties['message'] -and $null -ne $Row.message -and $Row.message.PSObject.Properties['content'] -and $Row.message.content -isnot [string]) {
            foreach ($item in @($Row.message.content)) {
                if ($null -eq $item -or -not $item.PSObject.Properties['type'] -or $item.type -ne 'tool_result' -or -not $item.PSObject.Properties['content']) { continue }
                if ($item.content -is [string]) { $texts.Add($item.content); continue }
                foreach ($part in @($item.content)) { if ($null -ne $part -and $part.PSObject.Properties['text']) { $texts.Add([string]$part.text) } }
            }
        }
    } elseif ($Row.PSObject.Properties['type'] -and $Row.type -eq 'response_item' -and $Row.PSObject.Properties['payload'] -and $null -ne $Row.payload -and
        $Row.payload.PSObject.Properties['type'] -and $Row.payload.type -in @('function_call_output', 'custom_tool_call_output') -and $Row.payload.PSObject.Properties['output']) {
        $output = $Row.payload.output
        if ($output -is [string]) { $texts.Add($output) }
        else { foreach ($part in @($output)) { if ($null -ne $part -and $part.PSObject.Properties['text']) { $texts.Add([string]$part.text) } } }
    }
    return @($texts)
}

function Test-RulebookCompactionRow {
    param([Parameter(Mandatory)]$Row, [Parameter(Mandatory)][string]$TranscriptHost)
    if (-not $Row.PSObject.Properties['type']) { return $false }
    if ($TranscriptHost -eq 'claude') { return $Row.type -eq 'system' -and $Row.PSObject.Properties['subtype'] -and $Row.subtype -eq 'compact_boundary' }
    if ($Row.type -eq 'compacted') { return $true }
    return $Row.type -eq 'event_msg' -and $Row.PSObject.Properties['payload'] -and $null -ne $Row.payload -and $Row.payload.PSObject.Properties['type'] -and $Row.payload.type -eq 'context_compacted'
}

function Test-RulebookStillLoaded {
    # True only when the transcript after the cached load point shows the complete earlier
    # output and no compaction. Any doubt returns false.
    param([Parameter(Mandatory)]$Cache, [Parameter(Mandatory)][string]$TranscriptPath, [Parameter(Mandatory)][string]$TranscriptHost, [Parameter(Mandatory)][string]$Marker, [string[]]$Probes = @())
    if ($Cache.transcript_path -cne $TranscriptPath) { return $false }
    $tail = Get-RulebookTranscriptTail -Path $TranscriptPath -Offset ([long]$Cache.offset)
    if ($null -eq $tail) { return $false }
    $seen = $false
    $markerKey = $Marker.Substring($Marker.IndexOf(' sha ', [StringComparison]::Ordinal))
    foreach ($line in ($tail -split "`n")) {
        if (-not $line) { continue }
        $compactHint = $line.Contains('compact')
        $markerHint = $line.Contains($markerKey)
        if (-not $compactHint -and -not $markerHint) { continue }
        try { $row = $line | ConvertFrom-Json -Depth 64 -ErrorAction Stop } catch { if ($compactHint) { return $false } else { continue } }
        if ($null -eq $row) { continue }
        if ($compactHint -and (Test-RulebookCompactionRow -Row $row -TranscriptHost $TranscriptHost)) { return $false }
        if ($seen -or -not $markerHint) { continue }
        foreach ($text in (Get-RulebookVisibleToolText -Row $row -TranscriptHost $TranscriptHost)) {
            if (-not $text.Contains($Marker)) { continue }
            $complete = $true
            foreach ($probe in $Probes) { if (-not $text.Contains($probe)) { $complete = $false; break } }
            if ($complete) { $seen = $true; break }
        }
    }
    return $seen
}

function Read-RulebookCache([string]$Path) {
    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
        $cache = [IO.File]::ReadAllText($Path) | ConvertFrom-Json -ErrorAction Stop
        foreach ($field in @('sha256', 'transcript_path', 'offset')) { if (-not $cache.PSObject.Properties[$field]) { return $null } }
        return $cache
    } catch { return $null }
}

function Write-RulebookCache {
    param([string]$Path, [string]$Sha, [string]$Version, [string]$TranscriptPath)
    try {
        $directory = Split-Path -Parent $Path
        if ($IsWindows) { $null = [IO.Directory]::CreateDirectory($directory) }
        else { $null = [IO.Directory]::CreateDirectory($directory, [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute) }
        $offset = (Get-Item -LiteralPath $TranscriptPath).Length
        $record = [ordered]@{ sha256 = $Sha; version = $Version; transcript_path = $TranscriptPath; offset = $offset; recorded_utc = [DateTime]::UtcNow.ToString('o') }
        $temporary = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
        [IO.File]::WriteAllText($temporary, ($record | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
        Move-Item -LiteralPath $temporary -Destination $Path -Force
    } catch {
        # A cache failure only costs a full print next time; never fail the policy read.
        if ($temporary -and (Test-Path -LiteralPath $temporary)) { Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue }
    }
}

function Resolve-RulebookDisplay {
    # Returns the exact text to print: the full section (with end marker) or the one-line notice.
    param([Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][string]$CoordinatorHost, [Parameter(Mandatory)][string]$Section, [Parameter(Mandatory)][string]$Version, [switch]$Full)
    $sha = Get-RulebookTextHash $Text
    $marker = Get-RulebookEndMarker -CoordinatorHost $CoordinatorHost -Section $Section -Sha $sha
    $display = "$Text`n`n$marker"
    $session = Get-RulebookSessionId -CoordinatorHost $CoordinatorHost
    if ($null -eq $session) { return $display }
    $transcript = Get-RulebookTranscript -Session $session
    if (-not $transcript) { return $display }
    $cachePath = Get-RulebookCachePath -Session $session -CoordinatorHost $CoordinatorHost -Section $Section
    if (-not $Full) {
        $cache = Read-RulebookCache $cachePath
        if ($null -ne $cache -and $cache.sha256 -ceq $sha -and
            (Test-RulebookStillLoaded -Cache $cache -TranscriptPath $transcript -TranscriptHost $session.host -Marker $marker -Probes (Get-RulebookProbeLines $Text))) {
            return "dt-build $Version section $Section already loaded this session (sha $($sha.Substring(0, 12))); unchanged. Rerun with -Full to print it again."
        }
    }
    Write-RulebookCache -Path $cachePath -Sha $sha -Version $Version -TranscriptPath $transcript
    return $display
}
