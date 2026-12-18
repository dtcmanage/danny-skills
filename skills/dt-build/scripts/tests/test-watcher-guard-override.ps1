Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '../../../..')).Path
. (Join-Path $repo 'scripts/model-router/vendor-limits.ps1')
# Extract only the production decision function; never execute the live watcher tick.
$tokens = $null; $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../dt-build-watcher.ps1'), [ref]$tokens, [ref]$errors)
$node = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-WatcherVendorState' }, $true)
. ([scriptblock]::Create($node.Extent.Text))
$prior = @{}
foreach ($name in 'DT_MODEL_ROUTER_STATE','DT_ROUTER_GUARD_OVERRIDE','DT_BUILD_VENDOR_LIMITS_SCRIPT') {
    $prior[$name] = [Environment]::GetEnvironmentVariable($name)
    [Environment]::SetEnvironmentVariable($name, $null)
}
$scratch = Join-Path $HOME ('.cache/watcher-guard-' + [guid]::NewGuid().ToString('N'))
$env:DT_MODEL_ROUTER_STATE = $scratch
$script:percent = 99
function Get-RouterCodexUsage { [pscustomobject]@{ used_percent=$script:percent; resets_at_utc=[datetimeoffset]::UtcNow.AddHours(1).ToString('o') } }
function Get-RouterClaudeUsage { Get-RouterCodexUsage }
$passed = 0; $failed = 0
try {
    foreach ($vendor in 'codex','claude') {
        foreach ($case in 'none','active','expired','refusal','ceiling') {
            $script:percent = if ($case -eq 'ceiling') { 100 } else { 99 }
            $grants = if ($case -eq 'none') { @() } else { @([pscustomobject]@{ vendor=$vendor; expires_at_utc=[datetimeoffset]::UtcNow.AddHours($(if ($case -eq 'expired') { -1 } else { 1 })).ToString('o') }) }
            Write-RouterJsonAtomic -Path (Join-Path (Get-RouterStateDir) 'guard-override.json') -Value ([pscustomobject]@{grants=$grants})
            if ($case -eq 'none') { Remove-Item -LiteralPath (Join-Path $scratch 'guard-override.json') }
            $blocks = if ($case -eq 'refusal') { @([pscustomobject]@{vendor=$vendor; reason='actual vendor limit refusal'; reset_at_utc=[datetimeoffset]::UtcNow.AddHours(1).ToString('o')}) } else { @() }
            Write-RouterJsonAtomic -Path (Join-Path $scratch 'vendor-blocks.json') -Value @($blocks | Where-Object { $null -ne $_ })
            $actual = Get-WatcherVendorState -Vendor $vendor
            $expected = $case -ne 'active'
            if ($actual.blocked -eq $expected) { $passed++; "PASS: $vendor $case" }
            else { $failed++; "FAIL: $vendor $case expected blocked=$expected; got $($actual.blocked)" }
        }
    }
} finally {
    foreach ($name in $prior.Keys) { [Environment]::SetEnvironmentVariable($name, $prior[$name]) }
    Remove-Item -LiteralPath $scratch -Recurse -Force
}
"SUMMARY: $passed passed, $failed failed"
if ($failed) { exit 1 }
