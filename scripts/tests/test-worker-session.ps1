Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
. (Join-Path $repo 'scripts/invoke-codex-process.ps1')
$temp = Join-Path $HOME ('.cache/worker-session-tests-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($temp)
$saved = @{}
foreach ($name in @('CC_SESSION_ID','CC_SESSION_NAME','CC_WORKER','DT_BUILD_HEADLESS','DT_BUILD_STATE_DIR','PATH','CODEX_HOME')) { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
function Check([bool]$Condition, [string]$Name) { if (-not $Condition) { throw "FAIL: $Name" }; "PASS: $Name" }
function Check-Parent {
    Check ($env:CC_SESSION_ID -ceq 'parent-id' -and $env:CC_SESSION_NAME -ceq 'parent-name' -and $env:CC_WORKER -ceq 'parent-value') 'parent environment unchanged'
}
try {
    $env:CC_SESSION_ID='parent-id'; $env:CC_SESSION_NAME='parent-name'; $env:CC_WORKER='parent-value'
    $env:DT_BUILD_HEADLESS='1'
    $env:DT_BUILD_STATE_DIR=Join-Path $temp 'state'
    $fake = Join-Path $temp 'fake-model.ps1'
    @'
$promptText = [Console]::In.ReadToEnd()
if ([Environment]::GetEnvironmentVariables().Contains('CC_SESSION_ID') -or [Environment]::GetEnvironmentVariables().Contains('CC_SESSION_NAME') -or $env:CC_WORKER -cne '1') { throw 'child identity leak' }
foreach ($text in @('report result only','NEVER run dt-session-audit','cc-report --needs-danny','ccv2-close-self','Never send Ctrl-C, kill, or any other signal to a gate','write_stdin with empty chars and yield_time_ms of 300000 or more','report that with the tail of its log instead of interrupting it','never from your own reading of partial output')) { if (-not $promptText.Contains($text)) { throw "missing rule: $text" } }
'isolated'
'@ | Set-Content -LiteralPath $fake
    . (Join-Path $repo 'scripts/worker-session.ps1')
    # AI-179: the gate rule is part of every worker's session rule, and the coordinator launcher carries the same text.
    $gateRule = Get-WorkerGateRule
    Check ((Get-WorkerSessionRule).EndsWith($gateRule) -and $gateRule.StartsWith('Never send Ctrl-C, kill, or any other signal')) 'worker session rule carries the gate rule'
    Check ((Get-Content -Raw -LiteralPath (Join-Path $repo 'skills/dt-build/scripts/launch-managed-coordinator.ps1')).Contains($gateRule)) 'managed coordinator prompt carries the gate rule'
    Check ((Get-Content -Raw -LiteralPath (Join-Path $repo 'skills/dt-image-gen/scripts/gen-image.sh')).Contains($gateRule)) 'image worker prompt carries the gate rule'
    $result = Invoke-CodexProcess -CodexPath $fake -Arguments @('exec') -Prompt (Get-WorkerSessionRule) -WorkingDirectory $temp -TimeoutMs 10000
    Check ($result.exit_code -eq 0 -and $result.stdout.Trim() -eq 'isolated') 'direct Codex helper child isolated with report-only prompt'
    Check-Parent

    # Extract the real helper without running the review entrypoint or any model discovery.
    $review = Join-Path $repo 'skills/dt-review/scripts/invoke-claude-round.ps1'
    $tokens=$null; $errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseFile($review,[ref]$tokens,[ref]$errors)
    $function=$ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-ClaudeProcess'},$true)
    $helper=Join-Path $temp 'claude-helper.ps1'
    [IO.File]::WriteAllText($helper,$function.Extent.Text)
    . $helper
    function Set-ClaudeHeadlessAuth { param($StartInfo) }
    $result = Invoke-ClaudeProcess -CliPath $fake -Arguments @('-p') -Prompt (Get-WorkerSessionRule) -WorkingDirectory $temp -TimeoutMs 10000
    Check ($result.exit_code -eq 0 -and $result.stdout.Trim() -eq 'isolated') 'direct Claude helper child isolated with report-only prompt'
    Check-Parent

    $job = Join-Path $repo 'skills/dt-build/scripts/dt-job.ps1'
    $probe = Join-Path $temp 'job-probe.ps1'
    @'
if ([Environment]::GetEnvironmentVariables().Contains('CC_SESSION_ID') -or [Environment]::GetEnvironmentVariables().Contains('CC_SESSION_NAME') -or $env:CC_WORKER -cne '1') { throw 'dt-job child identity leak' }
'isolated job'
'@ | Set-Content -LiteralPath $probe
    $jobModes=@('script','command')
    if (-not $IsWindows) { $jobModes += 'installed' }
    foreach ($mode in $jobModes) {
        $run=Join-Path $temp $mode; [void][IO.Directory]::CreateDirectory($run)
        $options=@{RunFolder=$run; AllowTempRunFolder=$true; Json=$true; PassEnv=@('CC_SESSION_ID','CC_SESSION_NAME','CC_WORKER')}
        $entry=$job
        if ($mode -in @('script','installed')) { $options.ScriptPath=$probe } else { $options.Command="& '" + $probe.Replace("'","''") + "'" }
        if ($mode -eq 'installed') {
            $link=Join-Path $temp 'installed/dt-build'
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $link))
            New-Item -ItemType SymbolicLink -Path $link -Target (Join-Path $repo 'skills/dt-build') | Out-Null
            $entry=Join-Path $link 'scripts/dt-job.ps1'
        }
        $raw = & $entry start @options
        $started=($raw -join "`n") | ConvertFrom-Json
        $deadline=[DateTime]::UtcNow.AddSeconds(30)
        do {
            Start-Sleep -Milliseconds 100
            $record=Get-Content -LiteralPath (Join-Path $run "jobs/$($started.job_id).json") -Raw | ConvertFrom-Json
        } while ($record.status -in @('queued','running') -and [DateTime]::UtcNow -lt $deadline)
        Check ($record.status -eq 'succeeded' -and $record.exit_code -eq 0) "dt-job $mode child isolated despite explicit PassEnv ($($record.status))"
        Check-Parent
    }
    if ($IsLinux) {
        $bin=Join-Path $temp 'bin'; [void][IO.Directory]::CreateDirectory($bin)
        $imageCli=Join-Path $bin 'codex'
        @'
#!/bin/bash
set -eu
[[ ! -v CC_SESSION_ID && ! -v CC_SESSION_NAME && "$CC_WORKER" == 1 ]]
prompt=$(cat)
[[ "$prompt" == *'report result only'* && "$prompt" == *'NEVER run dt-session-audit'* && "$prompt" == *'cc-report --needs-danny'* && "$prompt" == *'ccv2-close-self'* ]]
[[ "$prompt" == *'Never send Ctrl-C, kill, or any other signal to a gate'* && "$prompt" == *'yield_time_ms of 300000 or more'* && "$prompt" == *'never from your own reading of partial output'* ]]
image_dir=$(mktemp -d "$CODEX_HOME/generated_images/fixture-XXXXXX")
printf 'fixture' > "$image_dir/image.png"
printf DONE
'@ | Set-Content -LiteralPath $imageCli
        $advisory=Join-Path $bin 'pwsh'; [IO.File]::WriteAllText($advisory,"#!/bin/sh`nexit 0`n")
        & chmod +x $imageCli $advisory
        $env:PATH=$bin + [IO.Path]::PathSeparator + $env:PATH
        $env:CODEX_HOME=Join-Path $temp 'image-home'
        $image=Join-Path $repo 'skills/dt-image-gen/scripts/gen-image.sh'
        foreach ($references in @($false,$true)) {
            $imageArgs=@('--prompt','fixture','--dest',(Join-Path $temp 'images'))
            if ($references) { $imageArgs += @('--ref',$probe) }
            & bash $image @imageArgs | Out-Null
            Check ($LASTEXITCODE -eq 0) "direct image worker isolated (references=$references)"
            Check-Parent
        }
    }
    'SUMMARY: direct Codex, direct Claude, dt-job script/command and image worker isolation passed; fake models only'
} finally {
    foreach($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name,$saved[$name],'Process') }
    # Unlink only the owned installed fixture before recursive cleanup can reach real skills/dt-build.
    $installedSkillLink = Get-Item -LiteralPath (Join-Path $temp 'installed/dt-build') -Force -ErrorAction SilentlyContinue
    if ($null -ne $installedSkillLink -and $installedSkillLink.LinkType -eq 'SymbolicLink') {
        $installedSkillLink.Delete()
    }
    Remove-Item -LiteralPath $temp -Recurse -Force
}
