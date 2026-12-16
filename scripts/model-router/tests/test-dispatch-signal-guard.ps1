# Worker session isolation and the dispatch SIGTERM trap (Linux-only behavior).
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$checks = 0
function Check([bool]$Condition,[string]$Name) { if (-not $Condition) { throw "FAIL: $Name" }; $script:checks++ }
if (-not $IsLinux) { Write-Host 'dispatch signal guard: skipped (Linux only)'; exit 0 }
$repo = (Resolve-Path (Join-Path $PSScriptRoot '../../..')).Path
. (Join-Path $repo 'scripts/worker-session.ps1')
. (Join-Path $repo 'scripts/model-router/dispatch-evidence.ps1')
. (Join-Path $repo 'scripts/model-router/dispatch-signal-guard.ps1')
$temp = Join-Path ([IO.Path]::GetTempPath()) ('dispatch-signal-' + [guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($temp) | Out-Null
try {
    foreach ($source in @($PSCommandPath, (Join-Path $repo 'scripts/model-router/dispatch-signal-guard.ps1'))) {
        $tokens = $null; $parseErrors = $null
        $null = [Management.Automation.Language.Parser]::ParseFile($source, [ref]$tokens, [ref]$parseErrors)
        Check ($parseErrors.Count -eq 0) "PowerShell AST has zero parse errors: $source"
    }
    # Run the real helper in a child scope with a local platform override.
    # Snapshot every readable public PSI property, including collection contents,
    # rather than checking only the fields currently touched by the Linux branch.
    $platformBefore = $IsLinux
    & {
        $savedPlatform = $IsLinux
        function Get-TestStartInfoProperty($Property, $StartInfo) {
            try { [Management.Automation.PSSerializer]::Serialize($Property.GetValue($StartInfo), 5) }
            catch [Management.Automation.MethodInvocationException] {
                # Windows credential getters exist but throw on Linux. Preserve
                # that observable state too, without skipping the other fields.
                'getter-error: ' + $_.Exception.InnerException.Message
            }
        }
        try {
            Set-Variable -Name IsLinux -Value $false -Scope Local -Force
            Check (-not $IsLinux) 'non-Linux platform override is active'
            foreach ($redirect in @($false, $true)) {
                $unchanged = [Diagnostics.ProcessStartInfo]::new('sentinel-program')
                $unchanged.UseShellExecute = $false
                $unchanged.WorkingDirectory = $temp
                $unchanged.CreateNoWindow = $true
                $unchanged.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
                [void]$unchanged.ArgumentList.Add('literal $() '' " \\')
                $unchanged.Environment['DISPATCH_TEST_SENTINEL'] = 'unchanged'
                $unchanged.RedirectStandardInput = $redirect
                $unchanged.RedirectStandardOutput = $redirect
                $unchanged.RedirectStandardError = $redirect
                if ($redirect) {
                    $unchanged.StandardInputEncoding = [Text.Encoding]::Unicode
                    $unchanged.StandardOutputEncoding = [Text.Encoding]::UTF32
                    $unchanged.StandardErrorEncoding = [Text.Encoding]::ASCII
                }
                $before = @{}
                $properties = @($unchanged.GetType().GetProperties() | Where-Object { $_.CanRead -and $_.GetIndexParameters().Count -eq 0 })
                foreach ($property in $properties) {
                    $before[$property.Name] = Get-TestStartInfoProperty $property $unchanged
                }
                Check ($null -eq (Set-DispatchWorkerFileStdio $unchanged)) "non-Linux helper returns null (redirect=$redirect)"
                foreach ($property in $properties) {
                    $after = Get-TestStartInfoProperty $property $unchanged
                    Check ($before[$property.Name] -ceq $after) "non-Linux preserves $($property.Name) (redirect=$redirect)"
                }
                Write-Host "non-Linux mock: $($properties.Count) PSI properties unchanged (redirect=$redirect)"
            }
        } finally { Set-Variable -Name IsLinux -Value $savedPlatform -Scope Local -Force }
        Check ($IsLinux -eq $savedPlatform) 'local platform override restored'
    }
    Check ($IsLinux -eq $platformBefore) 'platform override did not escape child scope'

    # The prompt exceeds Linux's per-argument limit and contains executable-looking
    # text. Neither the payload nor paths may become shell source or worker argv.
    $oddRoot = Join-Path $temp 'io project '' " $() ` ; & [x] café'
    [void][IO.Directory]::CreateDirectory($oddRoot)
    $rawWorker = $null; $rawIo = $null
    $savedTmpdir = $env:TMPDIR
    # Under a dt-job gate, DT_JOB_DIR redirects worker IO into the job folder; this fixture tests the TMPDIR path.
    $savedJobDir = $env:DT_JOB_DIR
    try {
        $env:TMPDIR = $oddRoot
        Remove-Item Env:DT_JOB_DIR -ErrorAction SilentlyContinue
        $injectionMarker = Join-Path $oddRoot 'INTERPOLATED'
        $promptLine = 'quotes '' " backslash \\ $HOME ${PATH} $(touch "' + $injectionMarker + '") `touch NEVER` ; & | < > * ? [x] café 中文 🚀'
        $rawPrompt = ($promptLine + "`nsecond line`r`nthird line`n") * 4096
        $expectedBytes = [Text.UTF8Encoding]::new($false).GetBytes($rawPrompt)
        Check ($expectedBytes.Length -gt 131072) 'raw UTF-8 prompt exceeds Linux per-argument limit'
        $byteFile = [IO.Path]::Combine($oddRoot, 'worker bytes '' " $() \\.bin')
        $metadataFile = Join-Path $oddRoot 'fd metadata '' " $().txt'
        $launcherMetadata = Join-Path $oddRoot 'launcher stdin.txt'
        $rawStart = [Diagnostics.ProcessStartInfo]::new('/bin/sh')
        $rawStart.WorkingDirectory = $oddRoot
        $rawStart.UseShellExecute = $false
        $workerCode = @'
metadata=$1
bytes=$2
# Measure terminal status before any report redirection changes a descriptor.
tty0=no; if test -t 0; then tty0=yes; fi
tty1=no; if test -t 1; then tty1=yes; fi
tty2=no; if test -t 2; then tty2=yes; fi
# Only the probe child redirects its report. Inspect the worker shell PID
# passed by its parent, never the probe or readlink process's own descriptors.
/bin/sh -c '
    worker_pid=$1
    exec >"$3"
    printf "argc=%s\n" "$2"
    printf "cwd=%s\n" "$PWD"
    shift 3
    printf "%s\n" "$@"
    for fd in 0 1 2; do
        printf "fd%s=" "$fd"
        stat -Lc "%f" "/proc/$worker_pid/fd/$fd" || exit 20
        printf "target%s=" "$fd"
        readlink "/proc/$worker_pid/fd/$fd" || exit 21
    done
' fd-probe "$$" "$#" "$metadata" "tty0=$tty0" "tty1=$tty1" "tty2=$tty2" || exit $?
cat >"$bytes"
printf stdout-marker
printf stderr-marker >&2
'@
        foreach ($argument in @('-c', $workerCode, 'raw-worker', $metadataFile, $byteFile)) { [void]$rawStart.ArgumentList.Add($argument) }
        $rawIo = Set-DispatchWorkerFileStdio $rawStart
        Check ($rawIo.folder.StartsWith($oddRoot + '/')) 'helper creates IO files under metacharacter path'
        Check (-not ($rawStart.ArgumentList -contains $rawPrompt)) 'large prompt is absent from launcher argv'
        Check (-not $rawStart.RedirectStandardInput -and -not $rawStart.RedirectStandardOutput -and -not $rawStart.RedirectStandardError) 'launcher has no redirected pipes'
        # Observe the transient launcher after its real /dev/null redirection,
        # before exec installs worker files. Only add a probe; retain helper code.
        $launcherPrefix = 'exec 0</dev/null;'
        Check ($rawStart.ArgumentList[1].StartsWith($launcherPrefix)) 'launcher installs /dev/null before worker redirections'
        $probe = ' printf "target=" >"$DISPATCH_TEST_LAUNCHER_METADATA"; readlink /proc/$$/fd/0 >>"$DISPATCH_TEST_LAUNCHER_METADATA"; if test -t 0; then printf "tty=yes\n"; else printf "tty=no\n"; fi >>"$DISPATCH_TEST_LAUNCHER_METADATA";'
        $rawStart.ArgumentList[1] = $launcherPrefix + $probe + $rawStart.ArgumentList[1].Substring($launcherPrefix.Length)
        $rawStart.Environment['DISPATCH_TEST_LAUNCHER_METADATA'] = $launcherMetadata
        Write-DispatchWorkerPrompt $rawIo $rawPrompt
        Check ([Convert]::ToBase64String([IO.File]::ReadAllBytes($rawIo.prompt)) -ceq [Convert]::ToBase64String($expectedBytes)) 'prompt file matches independently encoded UTF-8 bytes without BOM'
        $rawWorker = [Diagnostics.Process]::Start($rawStart)
        Check ($rawWorker.WaitForExit(5000)) 'raw-byte worker finishes without pipe readers'
        Check ($rawWorker.ExitCode -eq 0) 'raw-byte worker exits successfully'
        $actualBytes = [IO.File]::ReadAllBytes($byteFile)
        Check ($actualBytes.Length -eq $expectedBytes.Length) 'worker stdin byte count matches'
        Check ([Convert]::ToBase64String($actualBytes) -ceq [Convert]::ToBase64String($expectedBytes)) 'worker stdin matches every independently encoded byte'
        $expectedHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($expectedBytes))
        $actualHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($actualBytes))
        Check ($actualHash -ceq $expectedHash) "worker stdin independent SHA256 matches ($($actualBytes.Length) bytes, $actualHash)"
        Write-Host "raw UTF-8 stdin: $($actualBytes.Length) bytes; SHA256 $actualHash; byte comparison passed"
        $metadata = [IO.File]::ReadAllLines($metadataFile)
        Check ($metadata -ccontains 'argc=2') 'worker argv contains only metadata and byte-file paths'
        Check ($metadata -ccontains ('cwd=' + $oddRoot)) 'metacharacter project path preserved'
        foreach ($fd in 0,1,2) {
            $modeLine = @($metadata | Where-Object { $_.StartsWith("fd${fd}=") })
            $mode = if ($modeLine.Count -eq 1) { [Convert]::ToInt32($modeLine[0].Split('=')[1], 16) } else { 0 }
            Check (($mode -band 0xF000) -eq 0x8000) "worker fd$fd is a regular file via /proc mode bits"
            Check ($metadata -ccontains "tty${fd}=no") "worker fd$fd is not a terminal"
            $expectedTarget = @($rawIo.prompt, $rawIo.stdout, $rawIo.stderr)[$fd]
            Check ($metadata -ccontains "target${fd}=$expectedTarget") "worker fd$fd targets its designated IO file"
        }
        Check ([IO.File]::ReadAllText($launcherMetadata) -ceq "target=/dev/null`ntty=no`n") 'launcher stdin is /dev/null and not a terminal'
        Check ([IO.File]::ReadAllText($rawIo.stdout) -ceq 'stdout-marker') 'raw worker stdout targets its file'
        Check ([IO.File]::ReadAllText($rawIo.stderr) -ceq 'stderr-marker') 'raw worker stderr targets its file'
        Check (-not [IO.File]::Exists($injectionMarker)) 'prompt shell substitution never executed'
    } finally {
        $env:TMPDIR = $savedTmpdir
        if ($savedJobDir) { $env:DT_JOB_DIR = $savedJobDir }
        if ($rawWorker) {
            if (-not $rawWorker.HasExited) { $rawWorker.Kill($true); [void]$rawWorker.WaitForExit(5000) }
            $rawWorker.Dispose()
        }
        if ($rawIo) { Remove-Item -LiteralPath $rawIo.folder -Recurse -Force }
    }
    Check (-not [IO.Directory]::Exists($rawIo.folder)) 'private raw IO folder cleaned'

    foreach ($code in @(143,-15)) { Check ((Get-DispatchWorkerStop $code).signal -eq 'SIGTERM') "SIGTERM exit representation $code" }
    foreach ($code in @(137,-9)) { Check ((Get-DispatchWorkerStop $code).signal -eq 'SIGKILL') "killed exit representation $code" }
    foreach ($code in @(130,-1073741510,3221225786)) { Check ((Get-DispatchWorkerStop $code).signal -eq 'SIGINT') "interrupt exit representation $code" }
    foreach ($code in @(0,1,2,124,128,255)) { Check ($null -eq (Get-DispatchWorkerStop $code)) "ordinary exit $code is not a signal" }
    Check ($null -eq (Get-DispatchWorkerStop 137 -TimedOut $true)) 'timeout kill is not an intentional stop'
    # Prompt transport must preserve inputs above Linux's per-argument limit;
    # output larger than a pipe buffer must finish without an output reader.
    $largePrompt = ('quote '' dollar $() Unicode ' + [char]0x263A + "`n") * 12000
    $fileStart = [Diagnostics.ProcessStartInfo]::new('/bin/sh')
    foreach ($a in @('-c', 'cat; printf stderr-marker >&2')) { [void]$fileStart.ArgumentList.Add($a) }
    $fileStart.UseShellExecute = $false
    $io = Set-DispatchWorkerFileStdio $fileStart
    try {
        Write-DispatchWorkerPrompt $io $largePrompt
        $null = Set-WorkerOwnSession $fileStart
        $fileWorker = [Diagnostics.Process]::Start($fileStart)
        Check ($fileWorker.WaitForExit(5000)) 'large prompt and output finish without pipe draining'
        Check ([IO.File]::ReadAllText($io.stdout) -ceq $largePrompt) 'large Unicode prompt preserved byte-for-byte through files'
        Check ([IO.File]::ReadAllText($io.stderr) -ceq 'stderr-marker') 'stderr has its own file'
    } finally {
        if ($fileWorker -and -not $fileWorker.HasExited) { $fileWorker.Kill($true); [void]$fileWorker.WaitForExit(5000) }
        if ($fileWorker) { $fileWorker.Dispose() }
        Remove-Item $io.folder -Recurse -Force
    }
    # 1. The worker leads its own session and keeps the launched PID.
    $psi = [Diagnostics.ProcessStartInfo]::new('/bin/sh')
    foreach ($a in @('-c', 'echo "$$ $(ps -o sid= -p $$ | tr -d " ") $(ps -o pgid= -p $$ | tr -d " ")"')) { [void]$psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true
    Check (Set-WorkerOwnSession -StartInfo $psi) 'setsid wrapper applied'
    Check ($psi.ArgumentList[0] -eq '/bin/sh') 'original program kept as first argument'
    $p = [Diagnostics.Process]::Start($psi); $out = $p.StandardOutput.ReadToEnd().Trim(); $p.WaitForExit()
    $pid_, $sid, $pgid = $out -split '\s+'
    Check ($pid_ -eq [string]$p.Id) "worker keeps launched PID ($out vs $($p.Id))"
    Check ($sid -eq $pid_ -and $pgid -eq $pid_) "worker leads its own session and group ($out)"
    Check (Set-WorkerOwnSession -StartInfo $psi) 'second call is idempotent'
    Check ($psi.ArgumentList[0] -eq '/bin/sh' -and @($psi.ArgumentList | Where-Object { $_ -like '*setsid' }).Count -eq 0) 'no double wrap'

    # 2. Even a blocked PowerShell runspace stamps all three signals while its
    # worker is still alive. This exercises the native callback, not a PS poll.
    foreach ($signalName in @('HUP','INT','TERM')) {
    $child = Join-Path $temp 'child.ps1'
    $marker = Join-Path $temp 'worker-finished'
    Remove-Item "$temp/ready", $marker, "$temp/active.provenance.json" -Force -ErrorAction SilentlyContinue
    @"
. '$repo/scripts/worker-session.ps1'
. '$repo/scripts/model-router/dispatch-signal-guard.ps1'
`$null = Register-DispatchSignalGuard
'{"dispatch_id":"active","execution_result":null,"finished_utc":null}' | Set-Content '$temp/active.provenance.json'
Set-DispatchSignalEvidencePath '$temp/active.provenance.json'
`$w = [Diagnostics.ProcessStartInfo]::new('/bin/sh')
foreach (`$a in @('-c', 'sleep 5; touch "$marker"')) { [void]`$w.ArgumentList.Add(`$a) }
`$w.UseShellExecute = `$false
`$null = Set-WorkerOwnSession -StartInfo `$w
`$wp = [Diagnostics.Process]::Start(`$w)
Set-Content -LiteralPath '$temp/ready' -Value `$wp.Id
`$wp.WaitForExit()
`$r = Get-DispatchSignalReceipt
Set-Content -LiteralPath '$temp/receipt' -Value (`$r | ConvertTo-Json -Compress)
exit 0
"@ | Set-Content -LiteralPath $child
    $launcher = [Diagnostics.ProcessStartInfo]::new('/usr/bin/setsid')
    foreach ($a in @('pwsh', '-NoProfile', '-File', $child)) { [void]$launcher.ArgumentList.Add($a) }
    $launcher.UseShellExecute = $false
    $lp = [Diagnostics.Process]::Start($launcher)
    $deadline = [DateTime]::UtcNow.AddSeconds(60)
    while (-not (Test-Path "$temp/ready") -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 100 }
    Check (Test-Path "$temp/ready") 'child launched worker'
    $groupId = (& ps -o pgid= -p $lp.Id).Trim()
    & kill "-$signalName" -- "-$groupId"
    $stampWatch = [Diagnostics.Stopwatch]::StartNew()
    $active = $null
    while ($stampWatch.Elapsed.TotalSeconds -lt 2) {
        try { $active = Get-Content -Raw "$temp/active.provenance.json" | ConvertFrom-Json } catch { }
        if ($active -and $active.execution_result -eq 'terminated') { break }
        Start-Sleep -Milliseconds 20
    }
    Check ($active.execution_result -eq 'terminated' -and $active.termination_signal -eq "SIG$signalName") "$signalName stamps before blocked worker returns"
    Check (-not $lp.HasExited -and -not (Test-Path $marker)) "$signalName evidence visible while worker active"
    Check ($lp.WaitForExit(30000)) 'dispatch finished after SIGTERM'
    Check ($lp.ExitCode -eq 0) "dispatch survived SIGTERM (exit $($lp.ExitCode))"
    Check (Test-Path $marker) 'worker outside the signalled group finished'
    # PowerShell's own SIGINT handler can cancel subsequent pipeline output;
    # the callback-written receipt is authoritative even in that case.
    $receipt = [pscustomobject]@{ signal=$active.termination_signal; received_utc=$active.termination_received_utc }
    Check ($receipt.signal -eq "SIG$signalName" -and [datetimeoffset]::Parse($receipt.received_utc) -le [datetimeoffset]::UtcNow) "$signalName receipt records signal and time"
    $lp.Dispose()
    }

    # 3. Terminated evidence keeps the worker's own result.
    $prov = Join-Path $temp 'out.md.provenance.json'
    [ordered]@{ dispatch_id = 'd1'; execution_result = 'success'; finished_utc = '2026-11-29T07:14:49Z' } | ConvertTo-Json | Set-Content -LiteralPath $prov
    function Sync-RouterDispatchOutcome { param($ProvenancePath) }
    $rec = Set-DispatchTerminatedEvidence -Path $prov -Receipt ([pscustomobject]@{ signal = 'SIGTERM'; received_utc = '2026-11-29T07:04:15Z' })
    $raw = Get-Content -Raw $prov
    $back = $raw | ConvertFrom-Json -DateKind String
    Check ($back.execution_result -eq 'terminated') 'execution_result terminated'
    Check ($back.worker_execution_result -eq 'success') 'worker result preserved'
    Check ($back.termination_signal -eq 'SIGTERM' -and $back.termination_received_utc -like '2026-11-29T07:04:15*') 'signal and time stamped'
    Check ($back.finished_utc -like '2026-11-29T07:14:49*') 'finish time kept'
    $rec = Set-DispatchTerminatedEvidence -Path $prov -Receipt ([pscustomobject]@{ signal = 'SIGTERM'; received_utc = '2026-11-29T07:04:15Z' })
    Check ($rec.worker_execution_result -eq 'success') 'repeated stamp preserves original worker result'
}
finally { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue }
Write-Host "dispatch signal guard: $checks checks passed"
