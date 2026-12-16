# The detached dispatch host owns the wrapper, its receipts and all finalization.
# The caller only waits and relays explicit signals. A killed caller cannot strand
# a vendor worker between completion and wrapper bookkeeping.
function Invoke-DurableDispatch {
    param([hashtable]$Options)
    $root = Join-Path ([IO.Path]::GetTempPath()) ('dispatch-host-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($root, [IO.UnixFileMode]448)
    $optionsPath = Join-Path $root 'options.xml'
    # Deserialized SwitchParameter objects are truthy even when IsPresent=false.
    $transport = @{}
    foreach ($key in $Options.Keys) {
        $value = $Options[$key]
        $transport[$key] = if ($value -is [Management.Automation.SwitchParameter]) { $value.IsPresent } else { $value }
    }
    $hostProcess = $null
    try {
    $transport | Export-Clixml -LiteralPath $optionsPath
    $start = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
    $start.UseShellExecute = $false
    foreach ($arg in @('-NoProfile','-File',(Join-Path $PSScriptRoot 'dispatch-durable-host.ps1'),$optionsPath)) {
        [void]$start.ArgumentList.Add($arg)
    }
    . (Join-Path $PSScriptRoot '../worker-session.ps1')
    $io = Set-DispatchWorkerFileStdio $start
    Write-DispatchWorkerPrompt $io ''
    $null = Set-WorkerOwnSession $start
    $hostProcess = [Diagnostics.Process]::Start($start)
    [Console]::Error.WriteLine("DISPATCH_DURABLE_HOST: $root pid=$($hostProcess.Id) stdout=$($io.stdout) stderr=$($io.stderr)")
    [DannySkills.DispatchSignalGuard]::ForwardTo($hostProcess.Id)
    try {
        while (-not $hostProcess.WaitForExit(100)) { }
    } finally {
        # SIGINT cancels PowerShell's pipeline; native forwarding and this managed
        # wait still run, so cancellation cannot abandon the terminal write.
        $receipt = Get-DispatchSignalReceipt
        if ($receipt) { [void]$hostProcess.WaitForExit(10000) }
        [DannySkills.DispatchSignalGuard]::ForwardTo(0)
        if ($receipt -and $receipt.signal -eq 'SIGINT') { [Environment]::Exit(130) }
    }
    if ([IO.File]::Exists($io.stderr)) { [Console]::Error.Write([IO.File]::ReadAllText($io.stderr)) }
    if ([IO.File]::Exists($io.stdout)) { [Console]::Out.Write([IO.File]::ReadAllText($io.stdout)) }
    $code = $hostProcess.ExitCode
    $hostProcess.Dispose()
    return $code
    } finally {
        # Before launch the caller owns transport; afterwards only the host does.
        if (-not $hostProcess) {
            if ([IO.File]::Exists($optionsPath)) { [IO.File]::Delete($optionsPath) }
            if ([IO.Directory]::Exists($root)) { [IO.Directory]::Delete($root) }
        }
    }
}
