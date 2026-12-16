Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../build-roster.ps1')
function Assert($Value, $Name) { if (-not $Value) { throw "FAIL: $Name" }; Write-Output "PASS: $Name" }
function Get-RouterVendorBlocked { param($Vendor) return $Vendor -eq $script:blocked }
function Test-RouterCodexSelectable { param($ParsedCatalog,$Model) return $true }
function Get-RouterCodexUsage { return [pscustomobject]@{used_percent=100;resets_at_utc=$null} }
function Assert-RouterOwner { param($Action) }
function Send-RouterAlerts { param($Alerts) }
function Sync-RouterProposalItems { param($StateDir) }
$prior=$env:DT_MODEL_ROUTER_STATE
$temp=Join-Path $HOME ('.cache/bench-lb-20261216/M08-fix2/category-defaults-' + [guid]::NewGuid().ToString('N'))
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
    & git -C (Join-Path $PSScriptRoot '../../..') archive --output (Join-Path $temp 'base.tar') ebfbf46
    if ($LASTEXITCODE -ne 0) { throw 'baseline archive failed' }
    & tar -xf (Join-Path $temp 'base.tar') -C $base
    if ($LASTEXITCODE -ne 0) { throw 'baseline extraction failed' }
    . (Join-Path $base 'scripts/model-router/resolve-model.ps1')
    function Get-RouterVendorBlocked { param($Vendor) return $false }
    function Test-RouterCodexSelectable { param($ParsedCatalog,$Model) return $true }
    $baseline=Resolve-RouterRosterPick -Read $read -Category routine-coding -Catalog $catalog -SkipClaudeShippedCheck $true
    Assert (($baseline | ConvertTo-Json -Depth 40) -ceq ($before | ConvertTo-Json -Depth 40)) 'unmodified ebfbf46 resolver byte-identical output'
    . (Join-Path $PSScriptRoot '../resolve-model.ps1')
    function Get-RouterVendorBlocked { param($Vendor) return $Vendor -eq $script:blocked }
    function Test-RouterCodexSelectable { param($ParsedCatalog,$Model) return $true }
    function Get-RouterCodexUsage { return [pscustomobject]@{used_percent=100;resets_at_utc=$null} }
    function Send-RouterAlerts { param($Alerts) }
    function Sync-RouterProposalItems { param($StateDir) }
    function Probe($Category, $Slots, $Options=@{}) {
        $copy=$roster | ConvertTo-Json -Depth 40 | ConvertFrom-Json -Depth 40
        $copy | Add-Member categories ([pscustomobject]@{})
        $copy.categories | Add-Member $Category ([pscustomobject]$Slots)
        $r=[pscustomobject]@{roster=$copy;validation_error=$null;alerts=@();source='fixture'}
        Resolve-RouterRosterPick -Read $r -Category $Category -Catalog $catalog -SkipClaudeShippedCheck $true @Options
    }
    foreach ($options in @(@{IsProtected=$true},@{Lane='claude'},@{Difficulty='hard'},@{})) {
        foreach ($block in @('','codex','claude')) {
            $script:blocked=$block
            . (Join-Path $base 'scripts/model-router/resolve-model.ps1')
            function Get-RouterVendorBlocked { param($Vendor) return $Vendor -eq $script:blocked }
            function Test-RouterCodexSelectable { param($ParsedCatalog,$Model) return $true }
            function Get-RouterCachedWeeklyUsage { param($Vendor) return $null }
            function Get-RouterCodexUsage { return [pscustomobject]@{used_percent=100;resets_at_utc=$null} }
            $a=Resolve-RouterRosterPick -Read $read -Category routine-coding -Catalog $catalog -SkipClaudeShippedCheck $true @options
            . (Join-Path $PSScriptRoot '../resolve-model.ps1')
            function Get-RouterVendorBlocked { param($Vendor) return $Vendor -eq $script:blocked }
            function Test-RouterCodexSelectable { param($ParsedCatalog,$Model) return $true }
            function Get-RouterCachedWeeklyUsage { param($Vendor) return $null }
            function Get-RouterCodexUsage { return [pscustomobject]@{used_percent=100;resets_at_utc=$null} }
            $b=Resolve-RouterRosterPick -Read $read -Category routine-coding -Catalog $catalog -SkipClaudeShippedCheck $true @options
            Assert (($a | ConvertTo-Json -Depth 40) -ceq ($b | ConvertTo-Json -Depth 40)) 'baseline option matrix'
        }
    }
    function Send-RouterAlerts { param($Alerts) }
    function Sync-RouterProposalItems { param($StateDir) }
    function Assert-RouterOwner { param($Action) }
    $script:blocked=''
    $copy=$roster | ConvertTo-Json -Depth 40 | ConvertFrom-Json -Depth 40
    $copy | Add-Member categories ([pscustomobject]@{'not-a-dispatch'=@{first='gpt-6.2-astra';first_effort='high'}})
    $r=[pscustomobject]@{roster=$copy;validation_error=$null;alerts=@();source='fixture'}
    $p=Resolve-RouterRosterPick -Read $r -Category routine-coding -Catalog $catalog -SkipClaudeShippedCheck $true
    Assert ($p.model -eq $before.model -and ($p.alerts | ConvertTo-Json) -ceq ($before.alerts | ConvertTo-Json)) 'non-dispatch roster key ignored'
    $valid=@{first='gpt-6-luna';first_effort='low';backup='claude-opus-5-5';backup_effort='low'}
    foreach ($model in @('gpt-6.2-astra','gpt-6.3-astra', @('gpt-6-luna'))) {
        $p=Probe routine-coding @{first=$model;first_effort='high'}
        Assert ($p.model -eq $before.model -and $p.alerts.Count -gt 0) 'frontier or array model refused'
    }
    $p=Probe routine-coding @{first='gpt-6-luna';first_effort=@('low')}
    Assert ($p.model -eq $before.model -and $p.alerts.Count -gt 0) 'array effort refused'
    $roster.jobs.coder | Add-Member tie_evidence ([pscustomobject]@{approved_at='fixture'})
    function Get-RouterTieEvidenceError { param($Entry,$Evidence) return 'fixture-invalid' }
    $p=Probe routine-coding @{}
    Assert ($p.alerts -contains 'roster-tie-invalid:coder') 'empty category retains job tie evidence'
    $p=Probe routine-coding $valid
    Assert ($p.alerts -notcontains 'roster-tie-invalid:coder') 'category replacement skips job tie evidence'
    $roster.jobs.coder.PSObject.Properties.Remove('tie_evidence')
    $p=Probe mechanical $valid @{IsProtected=$true}
    Assert ($p.model -eq $roster.jobs.coder.first) 'protected remap ignores category'
    $p=Probe routine-coding $valid @{Difficulty='hard'}
    Assert ($p.effort -eq (Get-RouterTierEffort $roster.jobs.coder first hard)) 'hard tier retained'
    $p=Probe routine-coding $valid @{Lane='claude'}
    Assert ($p.model -eq $valid.backup -and $p.effort -eq 'low') 'lane chooses category backup'
    foreach ($bad in @(
        @{first='gpt-6-astra';first_effort='high';backup='claude-opus-5-5';backup_effort='low'},
        @{first='gemini-4-neon-xhigh';first_effort='high';backup='claude-opus-5-5';backup_effort='low'},
        @{first='claude-opus-5-5';first_effort='medium';backup='gpt-6-luna';backup_effort='low'},
        @{first='gpt-6-luna';first_effort='bogus';backup='claude-opus-5-5';backup_effort='low'},
        @{first='claude-opus-5-5';first_effort='medium';backup='claude-haiku-5-5';backup_effort='low'}
    )) {
        $p=Probe routine-coding $bad @{Lane='codex'}
        Assert ($p.model -eq $before.model -and $p.alerts.Count -gt 0) ('invalid category refused: ' + $bad.first + '/' + $bad.first_effort)
    }
    $p=Probe image-generation $valid
    Assert ($p.model -eq $roster.jobs.illustrator.first) 'image category ignored'
    $p=Probe routine-coding @{first='gpt-6-luna';backup='claude-opus-5-5';backup_effort='low'}
    Assert ($p.model -eq $before.model -and $p.effort -eq $before.effort) 'missing effort falls back with model'
    $unknownRefused=$false
    try { Probe not-a-category $valid | Out-Null } catch { $unknownRefused=$_.Exception.Message -like 'CATEGORY:*' }
    Assert $unknownRefused 'unknown dispatch key refused'
    function Get-RouterResumeAfter { param($Vendors) return [pscustomobject]@{resume_after_utc='2026-12-17T00:00:00Z';resume_after_source='fixture';resume_after_et='fixture'} }
    $script:blocked='both'
    function Get-RouterVendorBlocked { param($Vendor) return $script:blocked -eq 'both' -or $Vendor -eq $script:blocked }
    $p=Probe routine-coding $valid
    Assert ($p.status -eq 'wait' -and $null -eq $p.model) 'both vendors blocked wait'
    $script:blocked=''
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
    Assert ($pick.model -eq $before.model -and $pick.effort -eq $before.effort) 'missing slot falls back'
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
    $board=[pscustomobject]@{second_below_top_quality_rank=$true;category='routine-coding';first=[pscustomobject]@{model=$roster.jobs.coder.first;effort='high'};second=[pscustomobject]@{model=$roster.jobs.coder.backup;effort='low'}}
    $result=Build-RouterCategoryProposal -Ranking @($board)
    Assert ($result.changed -and (Test-Path $result.proposal)) 'board change creates proposal'
    $proposal=Get-Content $result.proposal -Raw | ConvertFrom-Json -Depth 40
    $metadata=Read-RouterJsonObject (Join-Path $temp 'roster-proposals/latest.json')
    Assert ($metadata.status -eq 'pending' -and $metadata.approver_role -eq 'router-master' -and -not $proposal.approved -and $proposal.categories.'routine-coding'.first_effort -eq 'high' -and $proposal.categories.'routine-coding'.backup_effort -eq 'low') 'pending proposal preserves category efforts'
    Assert ([IO.File]::ReadAllText($path) -ceq $bytes) 'live fixture untouched'
    Assert ($metadata.changes.Count -eq 2 -and $metadata.second_below_top_quality_rank -contains 'routine-coding') 'changed slots and below rank flag retained'
    $pendingRefused=$false
    try { Build-RouterCategoryProposal -Ranking @($board) | Out-Null } catch { $pendingRefused=$_.Exception.Message -like 'PROPOSAL_PENDING:*' }
    Assert $pendingRefused 'pending proposal cannot be overwritten'
    # j-0085: lists of plain values compare by content and order, not count.
    $l1=ConvertTo-RouterCanonicalContent ('{"x":["aa","bb"],"n":[1,2]}'|ConvertFrom-Json)
    Assert ($l1 -ceq '{"n":[1,2],"x":["aa","bb"]}') 'canonical content keeps plain list values'
    Assert ($l1 -cne (ConvertTo-RouterCanonicalContent ('{"x":["cc","dd"],"n":[1,2]}'|ConvertFrom-Json))) 'same-count string lists differ'
    Assert ($l1 -cne (ConvertTo-RouterCanonicalContent ('{"x":["aa","bb"],"n":[2,1]}'|ConvertFrom-Json))) 'list order matters'
    Assert ($l1 -ceq (ConvertTo-RouterCanonicalContent ('{"n":[1,2],"x":["aa","bb"]}'|ConvertFrom-Json))) 'key order does not matter'
    Assert (-not $proposal.PSObject.Properties['changes'] -and -not $proposal.PSObject.Properties['status'] -and -not $proposal.PSObject.Properties['approver_role']) 'proposal roster excludes envelope metadata'
    $proposal.approved=$true; $proposal.approved_at='2026-12-16T00:00:00Z'
    Write-RouterJsonAtomic $path $proposal
    $board.first.effort='low'
    Assert (Build-RouterCategoryProposal -Ranking @($board)).changed 'second proposal after approval succeeds'
    # C3: approve-tie followed by tier revoke/approve leaves tier keys after the tie.
    $deep=$roster.jobs.'deep-thinker'
    $fe=$deep.first_efforts; $be=$deep.backup_efforts
    $deep.PSObject.Properties.Remove('first_efforts'); $deep.PSObject.Properties.Remove('backup_efforts')
    $deep | Add-Member tie_evidence ([pscustomobject]@{tier='standard';run_id='fixture';bank_hash='fixture';approved_at='2026-12-01T00:00:00Z';configurations=[pscustomobject]@{candidate=[pscustomobject]@{model=$deep.first;effort='medium'};incumbent=[pscustomobject]@{model=$deep.backup;effort='low'}}})
    $deep | Add-Member first_efforts $fe; $deep | Add-Member backup_efforts $be
    Write-RouterJsonAtomic $path $roster
    Remove-Item (Join-Path $temp 'roster-proposals/latest.json')
    $board.first.effort='high'
    $c3=Build-RouterCategoryProposal -Ranking @($board)
    $approved=Read-RouterJsonObject $c3.proposal
    # approve-roster removes and re-adds unchanged tie evidence, moving its key.
    $tie=$approved.jobs.'deep-thinker'.tie_evidence
    $approved.jobs.'deep-thinker'.PSObject.Properties.Remove('tie_evidence')
    $approved.jobs.'deep-thinker' | Add-Member tie_evidence $tie
    $approved.approved=$true; $approved.approved_at='2026-12-16T00:00:00Z'
    Write-RouterJsonAtomic $path $approved
    $board.first.effort='low'
    Assert (Build-RouterCategoryProposal -Ranking @($board)).changed 'C3 reordered approved tie permits next proposal'
    $roster.jobs.'deep-thinker'.PSObject.Properties.Remove('tie_evidence')
    Write-RouterJsonAtomic $path $roster
    Remove-Item (Join-Path $temp 'roster-proposals/latest.json') -ErrorAction SilentlyContinue
    $board.first.effort='high'
    $cliRoot=Join-Path $temp 'cli'
    Copy-Item -LiteralPath $base -Destination $cliRoot -Recurse
    Copy-Item (Join-Path $PSScriptRoot '../resolve-model.ps1') (Join-Path $cliRoot 'scripts/model-router/resolve-model.ps1') -Force
    $cliSource=Get-Content (Join-Path $PSScriptRoot '../build-roster.ps1') -Raw
    $stub="`nfunction Assert-RouterOwner { param(`$Action) }`nfunction Send-RouterAlerts { param(`$Alerts) }`nfunction Sync-RouterProposalItems { param(`$StateDir) }`n"
    $cliSource=$cliSource.Replace("function Build-RouterCategoryProposal {", $stub + "function Build-RouterCategoryProposal {")
    Set-Content (Join-Path $cliRoot 'scripts/model-router/build-roster.ps1') $cliSource
    $cliState=Join-Path $temp 'cli-state'
    [IO.Directory]::CreateDirectory($cliState) | Out-Null
    Write-RouterJsonAtomic (Join-Path $cliState 'roster.json') $roster
    $shared=Join-Path $cliState 'shared/roster.json'
    Write-RouterJsonAtomic $shared $roster
    $sharedBytes=[IO.File]::ReadAllText($shared)
    $rankingPath=Join-Path $temp 'ranking.json'
    Write-RouterJsonAtomic $rankingPath @($board)
    $env:DT_MODEL_ROUTER_STATE=$cliState
    try {
        $cliOutput=& pwsh -NoProfile -File (Join-Path $cliRoot 'scripts/model-router/build-roster.ps1') -RankingPath $rankingPath -Json
        Assert ($LASTEXITCODE -eq 0 -and ($cliOutput | ConvertFrom-Json).changed) 'RankingPath CLI creates proposal'
        Assert ([IO.File]::ReadAllText($shared) -ceq $sharedBytes) 'CLI shared fixture untouched'
    } finally { $env:DT_MODEL_ROUTER_STATE=$temp }
    $board.first.effort=Get-RouterTierEffort $roster.jobs.coder first
    $board.second.effort=Get-RouterTierEffort $roster.jobs.coder backup
    Assert (-not (Build-RouterCategoryProposal -Ranking @($board)).changed) 'unchanged board has no proposal'
    Remove-Item (Join-Path $temp 'roster-proposals/latest.json') -ErrorAction SilentlyContinue
    foreach ($invalid in @('gpt-6.2-astra','gpt-6.3-astra','gpt-6-astra','gemini-4-neon-xhigh','claude-opus-5-5')) {
        $board.first.model=$invalid
        $refused=$false
        try { Build-RouterCategoryProposal -Ranking @($board) | Out-Null } catch { $refused=$_.Exception.Message -like 'PROPOSAL_INVALID:*' }
        Assert $refused ("invalid proposal rejected: $invalid")
    }
    $board.first.model=$roster.jobs.coder.first
    $board.first.effort='bogus'
    $refused=$false
    try { Build-RouterCategoryProposal -Ranking @($board) | Out-Null } catch { $refused=$_.Exception.Message -like 'PROPOSAL_INVALID:*' }
    Assert $refused 'invalid proposal effort rejected'
    $board.first.effort='high'
    $single=Build-RouterCategoryProposal -Ranking @($board)
    $singleMeta=Read-RouterJsonObject (Join-Path $temp 'roster-proposals/latest.json')
    Assert ($singleMeta.changes.Count -eq 1) 'only changed slot has change row'
} finally {
    $env:DT_MODEL_ROUTER_STATE=$prior
    Remove-Item -LiteralPath $temp -Recurse -Force
}
