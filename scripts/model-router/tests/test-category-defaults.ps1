Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../build-roster.ps1')
function Assert($Value, $Name) { if (-not $Value) { throw "FAIL: $Name" }; Write-Output "PASS: $Name" }
function Get-RouterVendorBlocked { param($Vendor) return $Vendor -eq $script:blocked }
function Test-RouterCodexSelectable { param($ParsedCatalog,$Model) return $true }
function Get-RouterCodexUsage { return [pscustomobject]@{used_percent=100;resets_at_utc=$null} }
function Assert-RouterOwner { param($Action) }
$prior=$env:DT_MODEL_ROUTER_STATE
$temp=Join-Path $HOME ('.cache/bench-lb-20261216/M08/category-defaults-' + [guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($temp) | Out-Null
$env:DT_MODEL_ROUTER_STATE=$temp
$script:blocked=''
try {
    $roster=Get-Content (Join-Path $PSScriptRoot '../../../references/model-router/default-roster.json') -Raw | ConvertFrom-Json -Depth 40
    $read=[pscustomobject]@{roster=$roster;validation_error=$null;alerts=@();source='fixture'}
    $catalog=[pscustomobject]@{models=@()}
    $before=Resolve-RouterRosterPick -Read $read -Category routine-coding -Catalog $catalog -SkipClaudeShippedCheck $true
    $base=Join-Path $temp 'base'
    [IO.Directory]::CreateDirectory($base) | Out-Null
    & git -C (Join-Path $PSScriptRoot '../../..') archive --output (Join-Path $temp 'base.tar') HEAD
    if ($LASTEXITCODE -ne 0) { throw 'baseline archive failed' }
    & tar -xf (Join-Path $temp 'base.tar') -C $base
    if ($LASTEXITCODE -ne 0) { throw 'baseline extraction failed' }
    . (Join-Path $base 'scripts/model-router/resolve-model.ps1')
    function Get-RouterVendorBlocked { param($Vendor) return $false }
    function Test-RouterCodexSelectable { param($ParsedCatalog,$Model) return $true }
    $baseline=Resolve-RouterRosterPick -Read $read -Category routine-coding -Catalog $catalog -SkipClaudeShippedCheck $true
    Assert (($baseline | ConvertTo-Json -Depth 40) -ceq ($before | ConvertTo-Json -Depth 40)) 'unmodified HEAD resolver byte-identical output'
    . (Join-Path $PSScriptRoot '../resolve-model.ps1')
    function Get-RouterVendorBlocked { param($Vendor) return $Vendor -eq $script:blocked }
    function Test-RouterCodexSelectable { param($ParsedCatalog,$Model) return $true }
    function Get-RouterCodexUsage { return [pscustomobject]@{used_percent=100;resets_at_utc=$null} }
    $roster | Add-Member categories ([pscustomobject]@{'routine-coding'=[pscustomobject]@{first='gpt-6-luna';first_effort='high';backup='claude-opus-5-5';backup_effort='low'}})
    $pick=Resolve-RouterRosterPick -Read $read -Category routine-coding -Catalog $catalog -SkipClaudeShippedCheck $true
    Assert ($pick.model -eq 'gpt-6-luna' -and $pick.effort -eq 'high') 'category first own effort'
    $script:blocked='codex'
    $pick=Resolve-RouterRosterPick -Read $read -Category routine-coding -Catalog $catalog -SkipClaudeShippedCheck $true
    Assert ($pick.model -eq 'claude-opus-5-5' -and $pick.effort -eq 'low') 'unavailable first uses backup own effort'
    $roster.categories.'routine-coding'.PSObject.Properties.Remove('backup')
    $pick=Resolve-RouterRosterPick -Read $read -Category routine-coding -Catalog $catalog -SkipClaudeShippedCheck $true
    Assert ($pick.model -eq $roster.jobs.coder.backup -and $pick.effort -eq (Get-RouterTierEffort $roster.jobs.coder backup)) 'missing backup slot falls back to job effort'
    $script:blocked=''
    $roster.categories.'routine-coding'.PSObject.Properties.Remove('first')
    $pick=Resolve-RouterRosterPick -Read $read -Category routine-coding -Catalog $catalog -SkipClaudeShippedCheck $true
    Assert ($pick.effort -eq $before.effort) 'missing slot falls back'
    $roster.categories.PSObject.Properties.Remove('routine-coding')
    $pick=Resolve-RouterRosterPick -Read $read -Category routine-coding -Catalog $catalog -SkipClaudeShippedCheck $true
    Assert (($pick | ConvertTo-Json -Depth 40) -ceq ($before | ConvertTo-Json -Depth 40)) 'unknown category entry falls back'
    $roster.PSObject.Properties.Remove('categories')
    $pick=Resolve-RouterRosterPick -Read $read -Category routine-coding -Catalog $catalog -SkipClaudeShippedCheck $true
    Assert (($pick | ConvertTo-Json -Depth 40) -ceq ($before | ConvertTo-Json -Depth 40)) 'no categories preserves output'
    $roster.approved=$true; $roster.approved_at='2026-12-01T00:00:00Z'
    $path=Join-Path $temp 'roster.json'
    Write-RouterJsonAtomic $path $roster
    $bytes=[IO.File]::ReadAllText($path)
    $board=[pscustomobject]@{category='routine-coding';first=[pscustomobject]@{model=$roster.jobs.coder.first;effort='high'};second=[pscustomobject]@{model=$roster.jobs.coder.backup;effort='low'}}
    $result=Build-RouterCategoryProposal -Ranking @($board)
    Assert ($result.changed -and (Test-Path $result.proposal)) 'board change creates proposal'
    $proposal=Get-Content $result.proposal -Raw | ConvertFrom-Json -Depth 40
    Assert ($proposal.status -eq 'pending' -and $proposal.approver_role -eq 'router-master' -and -not $proposal.approved -and $proposal.categories.'routine-coding'.first_effort -eq 'high' -and $proposal.categories.'routine-coding'.backup_effort -eq 'low') 'pending proposal preserves category efforts'
    Assert ([IO.File]::ReadAllText($path) -ceq $bytes) 'live fixture untouched'
    $board.first.effort=Get-RouterTierEffort $roster.jobs.coder first
    $board.second.effort=Get-RouterTierEffort $roster.jobs.coder backup
    Assert (-not (Build-RouterCategoryProposal -Ranking @($board)).changed) 'unchanged board has no proposal'
} finally {
    $env:DT_MODEL_ROUTER_STATE=$prior
    Remove-Item -LiteralPath $temp -Recurse -Force
}
