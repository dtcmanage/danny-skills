Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../resolve-model.ps1')
$priorState = $env:DT_MODEL_ROUTER_STATE
$priorOverride = $env:DT_ROUTER_CLAUDE_SHIPPED_MODELS
$temp = Join-Path ([IO.Path]::GetTempPath()) ('claude-scan-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $temp
$env:DT_MODEL_ROUTER_STATE = $temp
Remove-Item Env:DT_ROUTER_CLAUDE_SHIPPED_MODELS -ErrorAction SilentlyContinue
$script:passed = 0
$script:scanCalls = 0
$script:denyScan = $false
$script:binary = Join-Path $temp 'claude'
function Assert-True([bool]$Condition, [string]$Name) {
    if (-not $Condition) { throw "FAIL: $Name" }
    $script:passed++
    "PASS: $Name"
}
function Get-Command {
    param($Name, $CommandType, $ErrorAction)
    if ($Name -eq 'claude') { return [pscustomobject]@{ CommandType='Application'; Source=$script:binary } }
    if ($Name -eq 'grep') {
        $script:scanCalls++
        if ($script:denyScan) { throw 'Unexpected scan on cache hit' }
    }
    Microsoft.PowerShell.Core\Get-Command @PSBoundParameters
}
try {
    $valid = @('claude-haiku-5-5','claude-sonnet-5','claude-opus-123-10','claude-fable-5-0',
        'claude-haiku-4-5-20251001','claude-sonnet-5-20240229','claude-opus-5-5-20000229')
    $invalid = @('claude-haiku-0','claude-haiku-05-5','claude-haiku-5-05','claude-haiku--1',
        'claude-haiku-5-100','claude-haiku-5.5','claude-haiku-5-5-1','claude-haiku-5-5-202510011',
        'claude-haiku-5-20230229','claude-haiku-5-5-19000229','claude-haiku-5-5-20261301',
        'claude-haiku-5-5-20260431','claude-haiku-5-5-00000101','claude-haiku-5-5-20260001',
        'claude-haiku-5-5-20260100','claude-haiku-5-5-20251001-1','claude-haiku-4-5-20251001-v1')
    foreach ($id in $valid) { Assert-True ((@(ConvertFrom-RouterClaudeModelScan @($id)) -join ',') -ceq $id) "valid version/date: $id" }
    foreach ($id in $invalid) { Assert-True (@(ConvertFrom-RouterClaudeModelScan @($id)).Count -eq 0) "reject invalid version/date: $id" }
    # Actual 2.1.346 layout: ids abut one another and uppercase environment symbols.
    $payload = "GIT_SHALLOW_FILEclaude-haiku-5-5claude-sonnet-5-5AZURE_POD_IDENTITY_AUTHORITY_HOST" +
        "`0" + ($valid -join "`0") + "`0" + ($invalid -join "`0") + "`0claude-haiku-5-5"
    [IO.File]::WriteAllText($script:binary, $payload)
    $expected = @($valid + 'claude-sonnet-5-5' | Sort-Object -Unique)
    $ids = @(Get-RouterClaudeShippedModels)
    Assert-True (($ids -join ',') -ceq ($expected -join ',')) 'binary scan preserves adjacent ids, rejects invalid runs and deduplicates'
    $cachePath = Join-Path $temp 'claude-cli-models.json'
    $cache = Get-Content -Raw -LiteralPath $cachePath | ConvertFrom-Json
    Assert-True ($cache.schema_version -eq 2 -and $cache.key -and ($cache.models -join ',') -ceq ($expected -join ',')) 'cache stores parser schema and binary identity'
    $originalCache = [IO.File]::ReadAllText($cachePath)
    $script:denyScan = $true
    $before = $script:scanCalls
    Assert-True ((@(Get-RouterClaudeShippedModels) -join ',') -ceq ($expected -join ',')) 'current cache reused even when scanner unavailable'
    Assert-True ($script:scanCalls -eq $before -and [IO.File]::ReadAllText($cachePath) -ceq $originalCache) 'cache hit neither scans nor rewrites'
    $script:denyScan = $false
    foreach ($schema in @($null,1,999)) {
        $legacy = [ordered]@{ key=$cache.key; models=@('claude-haiku-4-5-20251001') }
        if ($null -ne $schema) { $legacy.schema_version = $schema }
        [IO.File]::WriteAllText($cachePath, ($legacy | ConvertTo-Json))
        $before = $script:scanCalls
        Assert-True ((@(Get-RouterClaudeShippedModels) -join ',') -ceq ($expected -join ',') -and $script:scanCalls -eq $before + 1) "reject cache schema '$schema' with unchanged binary"
    }
    [IO.File]::WriteAllText($cachePath, '{broken')
    Assert-True ((@(Get-RouterClaudeShippedModels) -join ',') -ceq ($expected -join ',')) 'corrupt cache rescans'
    [IO.File]::AppendAllText($script:binary, "`0claude-fable-6-1")
    Assert-True (@(Get-RouterClaudeShippedModels) -contains 'claude-fable-6-1') 'binary identity change invalidates current cache'
    # A provider-only dated id must not resurrect the retired fast backup.
    [IO.File]::WriteAllText($script:binary, 'claude-haiku-5-5claude-sonnet-5-5AZURE' + "`0claude-haiku-4-5-20251001-v1")
    $ids = @(Get-RouterClaudeShippedModels)
    Assert-True ($ids -contains 'claude-haiku-5-5' -and $ids -notcontains 'claude-haiku-4-5-20251001') 'provider-only dated id is not a shipped native model'
    function Get-RouterVendorBlocked { param($Vendor) return $false }
    $roster = Get-Content -Raw (Join-Path $PSScriptRoot '../../../references/model-router/default-roster.json') | ConvertFrom-Json
    $roster.approved = $true
    $roster.approved_at = [datetimeoffset]::UtcNow.ToString('o')
    $roster.jobs.fast.backup = 'claude-haiku-5-5'
    Write-RouterJsonAtomic -Path (Join-Path $temp 'roster.json') -Value $roster
    $catalog = [pscustomobject]@{ models=@([pscustomobject]@{ slug='gpt-6-luna'; visibility='list'; priority=1 }) }
    $pick = Resolve-RouterModel -Category mechanical -Lane claude -Catalog $catalog
    Assert-True ($pick.model -ceq 'claude-haiku-5-5' -and $pick.status -eq 'ok' -and $pick.effort -eq 'low') 'fast Claude backup selects discovered Haiku 5.5 without shipped-model override'
    $env:DT_ROUTER_CLAUDE_SHIPPED_MODELS = 'claude-haiku-5-5, claude-opus-5-5'
    $script:denyScan = $true
    Assert-True ((@(Get-RouterClaudeShippedModels) -join ',') -ceq 'claude-haiku-5-5,claude-opus-5-5') 'explicit override bypasses scanner and cache'
    Remove-Item Env:DT_ROUTER_CLAUDE_SHIPPED_MODELS
    Remove-Item -LiteralPath $cachePath
    [IO.File]::WriteAllText($script:binary, 'fake CLI with no model ids')
    $script:denyScan = $false
    Assert-True ($null -eq (Get-RouterClaudeShippedModels) -and -not (Test-Path $cachePath)) 'unknown binary fails open without persisting empty cache'
    "SUMMARY: $script:passed passed"
} finally {
    $env:DT_MODEL_ROUTER_STATE = $priorState
    $env:DT_ROUTER_CLAUDE_SHIPPED_MODELS = $priorOverride
    Remove-Item -LiteralPath $temp -Recurse -Force
}
