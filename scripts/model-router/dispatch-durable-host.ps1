param([Parameter(Mandatory)][string]$OptionsPath)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$code = 1
try {
    . (Join-Path $PSScriptRoot 'dispatch.ps1')
    $options = Import-Clixml -LiteralPath $OptionsPath
    # Consume private transport before running anything that can cancel the
    # pipeline (SIGINT uses Environment.Exit after evidence finalization).
    Remove-Item -LiteralPath $OptionsPath -Force
    [IO.Directory]::Delete((Split-Path -Parent $OptionsPath))
    $env:DT_DISPATCH_DURABLE_CHILD = '1'
    $global:LASTEXITCODE = 0
    & (Join-Path $PSScriptRoot 'dispatch.ps1') @options
    $code = $LASTEXITCODE
} finally {
    # Also cover import/startup failures; never recursively delete unknown files.
    if (Test-Path -LiteralPath $OptionsPath) { Remove-Item -LiteralPath $OptionsPath -Force }
    $root = Split-Path -Parent $OptionsPath
    if ([IO.Directory]::Exists($root)) { [IO.Directory]::Delete($root) }
}
exit $code
