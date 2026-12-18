# Lift the model router's weekly-usage guard (95%, Codex 98/99% for cheap categories) to 100% for
# named vendors, host-wide, until the grant expires. Run ONLY on Danny's explicit approval in chat.
# Every session on this host (directors, coordinators, builders, dt-job workers) honors it on its
# next routing call; no env var or restart is needed. Recorded limit refusals still block.
#   Grant:  pwsh -NoProfile -File guard-override.ps1 -Vendor codex,claude -Reason "Danny approved in chat 7:55 AM ET"
#   Show:   pwsh -NoProfile -File guard-override.ps1 -Show
#   Clear:  pwsh -NoProfile -File guard-override.ps1 -Clear [-Vendor codex]
# Default expiry is the vendor's next weekly reset (fallback 24 h); -Hours sets it explicitly.
param(
    [string[]]$Vendor,
    [string]$Reason,
    [double]$Hours,
    [switch]$Clear,
    [switch]$Show,
    [switch]$Json
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'vendor-limits.ps1')
$Vendor = @($Vendor | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ } | Select-Object -Unique)
foreach ($v in $Vendor) { if ($v -notin 'codex','claude') { throw "VENDOR_INVALID: $v (use codex, claude)" } }
$path = Join-Path (Get-RouterStateDir) 'guard-override.json'
$now = [datetimeoffset]::UtcNow
$grants = @()
if (Test-Path -LiteralPath $path) {
    try { $grants = @((Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).grants | Where-Object { $_ -and [datetimeoffset]$_.expires_at_utc -gt $now }) } catch { $grants = @() }
}
if ($Clear) {
    $grants = @(if ($Vendor) { $grants | Where-Object { $Vendor -notcontains $_.vendor } })
} elseif (-not $Show) {
    if (-not $Vendor) { throw 'VENDOR_REQUIRED: -Vendor codex, claude, or both' }
    if (-not $Reason) { throw 'REASON_REQUIRED: -Reason must quote Danny''s approval' }
    foreach ($v in $Vendor) {
        $expires = if ($Hours -gt 0) { $now.AddHours($Hours) } else {
            $usage = try { Get-RouterCachedWeeklyUsage -Vendor $v } catch { $null }
            if ($null -ne $usage -and $usage.resets_at_utc -and [datetimeoffset]$usage.resets_at_utc -gt $now) { [datetimeoffset]$usage.resets_at_utc } else { $now.AddHours(24) }
        }
        $grants = @($grants | Where-Object { $_.vendor -ne $v }) + [pscustomobject]@{ vendor=$v; granted_at_utc=$now.ToString('o'); expires_at_utc=$expires.ToUniversalTime().ToString('o'); reason=$Reason }
    }
}
if (-not $Show) { Write-RouterJsonAtomic -Path $path -Value ([pscustomobject]@{ grants=@($grants) }) }
$et = [TimeZoneInfo]::FindSystemTimeZoneById('Eastern Standard Time')
if ($Json) { [pscustomobject]@{ grants=@($grants) } | ConvertTo-Json -Depth 4 -Compress }
elseif (-not $grants.Count) { 'No guard override active: router blocks at the normal caps.' }
else { foreach ($g in $grants) { '{0}: guard lifted to 100% until {1} ET ({2})' -f $g.vendor, [TimeZoneInfo]::ConvertTime([datetimeoffset]$g.expires_at_utc, $et).ToString('MMM d h:mm tt'), $g.reason } }
