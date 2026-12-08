# Proves resolve-model passes the job category to the vendor guard (2026-12-08 per-category Codex guard).
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..' 'resolve-model.ps1')
$script:seen = [Collections.Generic.List[string]]::new()
function Get-RouterVendorBlocked { param($Vendor, $UsageReadings, $Category) $script:seen.Add("$Vendor|$Category"); return $false }
$fail = 0
foreach ($cat in 'mechanical','code-review','routine-coding') {
    $script:seen.Clear()
    try { $null = Resolve-RouterModel -Category $cat -SkipModelCheck } catch { Write-Host "resolve $cat threw: $_" }
    if ($script:seen.Count -eq 0 -or @($script:seen | Where-Object { $_ -notlike "*|$cat" }).Count) { Write-Host "FAIL: $cat guard calls = $($script:seen -join ',')"; $fail++ }
    else { Write-Host "PASS: $cat reaches the guard ($($script:seen -join ','))" }
}
if ($fail) { exit 1 }
