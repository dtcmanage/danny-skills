param([string[]]$Jobs, [string[]]$Models, [string]$Category,
    [ValidateSet('new-model','research','drift','manual')][string]$Trigger='manual',
    [string]$StateDir, [switch]$NoAlerts, [switch]$Json,
    [scriptblock]$Limits, [scriptblock]$CliInvoker)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$script:BenchRoot=$PSScriptRoot
. (Join-Path $PSScriptRoot '../vendor-limits.ps1')
. (Join-Path $PSScriptRoot '../../invoke-codex-process.ps1')
. (Join-Path $PSScriptRoot '../../claude-cli-result.ps1')
. (Join-Path $PSScriptRoot '../../wrap-prompt-envelope.ps1')
. (Join-Path $PSScriptRoot '../../security/redact-secrets.ps1')

function Set-BenchProcessEncoding {
    param([Diagnostics.ProcessStartInfo]$ProcessInfo, [switch]$Python)
    . (Join-Path $PSScriptRoot '../../worker-session.ps1')
    Set-WorkerSessionEnvironment -StartInfo $ProcessInfo
    # Windows console/OEM defaults can encode section signs as control bytes.
    # Both ends of the redirected text protocol must agree on UTF-8.
    $utf8=[Text.UTF8Encoding]::new($false)
    $ProcessInfo.StandardInputEncoding=$utf8
    $ProcessInfo.StandardOutputEncoding=$utf8
    $ProcessInfo.StandardErrorEncoding=$utf8
    if($Python){$ProcessInfo.Environment['PYTHONUTF8']='1'}
}

function Set-BenchClaudeNativeEnvironment {
    param([Diagnostics.ProcessStartInfo]$ProcessInfo, [string]$ConfigDirectory)
    # Preserve the exact native Keychain selector, including a defined empty string.
    $secure=if($ProcessInfo.Environment.ContainsKey('CLAUDE_SECURESTORAGE_CONFIG_DIR')){$ProcessInfo.Environment['CLAUDE_SECURESTORAGE_CONFIG_DIR']}
        elseif($ProcessInfo.Environment.ContainsKey('CLAUDE_CONFIG_DIR')){$ProcessInfo.Environment['CLAUDE_CONFIG_DIR']}else{''}
    foreach($key in @($ProcessInfo.Environment.Keys)) {
        if($key -match '^(?i:CLAUDE_|ANTHROPIC_|CODEX_|OPENAI_)' -or $key -eq 'CLAUDECODE'){[void]$ProcessInfo.Environment.Remove($key)}
    }
    $ProcessInfo.Environment['CLAUDE_CONFIG_DIR']=$ConfigDirectory
    $ProcessInfo.Environment['CLAUDE_SECURESTORAGE_CONFIG_DIR']=$secure
}

function Add-BenchSpendDefaults {
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][string]$ShippedPath)
    $shipped = Get-Content -LiteralPath $ShippedPath -Raw | ConvertFrom-Json -AsHashtable
    foreach ($key in @('spend_stop_points','spend_stop_model_calls','spend_reading_stale_hours','spend_baseline_max_age_minutes','max_parallel_calls','spend_check_interval_seconds','call_timeout_ms_by_job','ranked_rounds_per_comparison','ranked_alpha','ranked_harm_alpha')) {
        if (-not $Config.ContainsKey($key) -and $shipped.ContainsKey($key)) { $Config[$key] = $shipped[$key] }
    }
}

function Get-BenchErrorDetail {
    param([string]$Stdout, [string]$Stderr)
    # Select diagnostic fields; never persist the CLI's config/credential objects.
    try {
        $doc=$Stdout | ConvertFrom-Json -AsHashtable
        $selected=@{}
        foreach($key in @('result','message','error','errors','reset_at','resets_at')) {
            if($doc.ContainsKey($key)){$selected[$key]=$doc[$key]}
        }
        $Stdout=$selected | ConvertTo-Json -Depth 10 -Compress
    } catch { }
    $safe=Invoke-SecretRedaction -Text ($Stdout+"`n"+$Stderr)
    $safe=[regex]::Replace($safe, '(?i)(["'']?(?:api[_-]?key|access[_-]?token|refresh[_-]?token|password|secret|authorization)["'']?\s*[:=]\s*)["'']?[^\s,"''}]+', '$1[REDACTED-SECRET]')
    return $safe
}

function ConvertFrom-BenchClaudeUsage {
    param($Usage)
    if ($Usage -isnot [System.Collections.IDictionary]) { return $null }
    foreach ($key in @('input_tokens','output_tokens','cache_read_input_tokens','cache_creation_input_tokens')) {
        if (-not $Usage.Contains($key) -or ($Usage[$key] -isnot [long] -and $Usage[$key] -isnot [int]) -or $Usage[$key] -lt 0) { return $null }
    }
    $normalized = @{input=$Usage.input_tokens;output=$Usage.output_tokens;cache_read=$Usage.cache_read_input_tokens}
    if (-not $Usage.Contains('cache_creation')) {
        # Aggregate-only writes have unknown duration, never an assumed 5m rate.
        $normalized.cache_write = $Usage.cache_creation_input_tokens
        return $normalized
    }
    $split = $Usage.cache_creation
    if ($split -isnot [System.Collections.IDictionary]) { return $null }
    foreach ($key in @('ephemeral_5m_input_tokens','ephemeral_1h_input_tokens')) {
        if (-not $split.Contains($key) -or ($split[$key] -isnot [long] -and $split[$key] -isnot [int]) -or $split[$key] -lt 0) { return $null }
    }
    if ([decimal]$split.ephemeral_5m_input_tokens + [decimal]$split.ephemeral_1h_input_tokens -ne [decimal]$Usage.cache_creation_input_tokens) { return $null }
    $normalized.cache_write_5m = $split.ephemeral_5m_input_tokens
    $normalized.cache_write_1h = $split.ephemeral_1h_input_tokens
    return $normalized
}

function Invoke-BenchCli {
    param($Request, [int]$TimeoutMs=120000,
        [scriptblock]$ClaudeResolver, [scriptblock]$CodexCommandResolver)
    $work=Join-Path ([IO.Path]::GetTempPath()) ('router-bench-call-'+[guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($work)
    try {
        [IO.File]::WriteAllText((Join-Path $work 'prompt.txt'), [string]$Request.prompt)
        if ($Request.vendor -eq 'codex') {
            if($CodexCommandResolver){$command=@(& $CodexCommandResolver)}
            else {
                # Follow the active PATH CLI; npm's entrypoint owns platform selection.
                # Stale package siblings must never participate in discovery.
                $cli=Get-Command codex -CommandType Application,ExternalScript -ErrorAction Stop | Select-Object -First 1
                $spec=Get-CodexProcessSpec -CodexPath $cli.Source
                $command=@($spec.file)+@($spec.prefix_args)
            }
            $psi=[Diagnostics.ProcessStartInfo]::new()
            $psi.FileName=(Get-Command python -ErrorAction Stop).Source
            $psi.UseShellExecute=$false;$psi.CreateNoWindow=$true
            $psi.RedirectStandardInput=$true;$psi.RedirectStandardOutput=$true;$psi.RedirectStandardError=$true
            Set-BenchProcessEncoding -ProcessInfo $psi -Python
            [void]$psi.ArgumentList.Add((Join-Path $script:BenchRoot 'codex_appserver.py'))
            $process=[Diagnostics.Process]::Start($psi)
            try {
                $output=$process.StandardOutput.ReadToEndAsync();$errors=$process.StandardError.ReadToEndAsync()
                $payload=@{command=$command;request=$Request;cwd=$work;timeout_ms=$TimeoutMs}|ConvertTo-Json -Depth 12 -Compress
                if([Text.Encoding]::UTF8.GetByteCount($payload) -gt 1048576){throw 'Codex stdin message limit'}
                $write=$process.StandardInput.WriteLineAsync($payload)
                if(-not $write.Wait([Math]::Min(5000,$TimeoutMs))){throw 'Codex stdin timeout'}
                $process.StandardInput.Close()
                if(-not $process.WaitForExit($TimeoutMs+12000)){throw 'Codex transport timeout'}
                if(-not $output.Wait(1000) -or $process.ExitCode -ne 0){throw 'Codex transport failed'}
                return ($output.GetAwaiter().GetResult()|ConvertFrom-Json -AsHashtable)
            } finally {if(-not $process.HasExited){$process.Kill($true)};$process.Dispose()}
        }

        if($ClaudeResolver){$cli=& $ClaudeResolver}
        else{$cli=(Get-Command claude.exe,claude.ps1,claude.cmd,claude -ErrorAction SilentlyContinue | Select-Object -First 1).Source}
        if(-not $cli){throw 'Claude CLI missing'}
        $role=[IO.File]::ReadAllText((Join-Path $script:BenchRoot 'direct-answer-system-prompt.txt')).Trim()
        $hasImages=$Request.ContainsKey('images') -and @($Request.images).Count
        $outputFormat=if($hasImages){'stream-json'}else{'json'}
        $args=@('-p','--model',$Request.model,'--effort',$Request.effort,'--output-format',$outputFormat,'--no-session-persistence','--safe-mode','--system-prompt',$role,'--strict-mcp-config','--tools','')
        $inputText=[string]$Request.prompt
        if ($hasImages) {
            $args+=@('--input-format','stream-json','--verbose')
            $content=@(foreach($png in $Request.images) {
                @{type='image';source=@{type='base64';media_type='image/png';data=[Convert]::ToBase64String([IO.File]::ReadAllBytes($png))}}
            })
            $content+=@{type='text';text=[string]$Request.prompt}
            $inputText=(@{type='user';message=@{role='user';content=$content}} | ConvertTo-Json -Depth 10 -Compress)+"`n"
        }
        $psi=[Diagnostics.ProcessStartInfo]::new()
        if([IO.Path]::GetExtension($cli) -eq '.ps1'){$psi.FileName=(Get-Command pwsh).Source;$args=@(Get-Utf8PowerShellArguments -ScriptPath $cli)+$args}
        elseif([IO.Path]::GetExtension($cli) -eq '.cmd') {throw 'Claude native executable required for bounded dispatch; cmd shim unsupported'}
        else{$psi.FileName=$cli}
        $psi.WorkingDirectory=$work;$psi.UseShellExecute=$false;$psi.CreateNoWindow=$true
        $psi.RedirectStandardInput=$true;$psi.RedirectStandardOutput=$true;$psi.RedirectStandardError=$true
        Set-BenchProcessEncoding -ProcessInfo $psi
        $nativeHome=Join-Path $work 'native-config'
        [void][IO.Directory]::CreateDirectory($nativeHome)
        Set-BenchClaudeNativeEnvironment -ProcessInfo $psi -ConfigDirectory $nativeHome
        foreach($arg in $args){[void]$psi.ArgumentList.Add([string]$arg)}
        $process=[Diagnostics.Process]::Start($psi)
        try {
            $stdout=$process.StandardOutput.ReadToEndAsync();$stderr=$process.StandardError.ReadToEndAsync()
            $write=$process.StandardInput.WriteAsync($inputText)
            try { if(-not $write.Wait(5000)){throw 'Claude stdin timeout'} }
            catch {
                # The CLI closed stdin before reading the prompt; keep what it said on the way out.
                $null=$process.WaitForExit(10000)
                $said=if($stdout.Wait(1000) -and $stderr.Wait(1000)){Get-BenchErrorDetail -Stdout $stdout.Result -Stderr $stderr.Result}else{''}
                throw ("Claude stdin closed (exit $(if($process.HasExited){$process.ExitCode}else{'running'})). "+$said)
            }
            $process.StandardInput.Close()
            if(-not $process.WaitForExit($TimeoutMs)){throw 'Claude timeout'}
            if(-not $stdout.Wait(1000) -or -not $stderr.Wait(1000)){throw 'Claude output timeout'}
            $raw=$stdout.GetAwaiter().GetResult()
            $errorText=$stderr.GetAwaiter().GetResult()
            $detail=if($hasImages){''}else{Get-BenchErrorDetail -Stdout $raw -Stderr $errorText}
            $doc=$null
            if($hasImages) {
                $reader=[IO.StringReader]::new($raw)
                try {
                    while($null -ne ($line=$reader.ReadLine())) {
                        try {
                            $streamEvent=$line | ConvertFrom-Json -AsHashtable
                            if($streamEvent -is [System.Collections.IDictionary] -and $streamEvent['type'] -ceq 'result'){$doc=$streamEvent}
                        } catch { }
                    }
                } finally {$reader.Dispose()}
                # Detail comes from the result line only; the stream's init event lists local tools and paths.
                $detail=Get-BenchErrorDetail -Stdout $(if($doc){$doc | ConvertTo-Json -Depth 20 -Compress}else{''}) -Stderr $errorText
                if(-not $doc){$detail='Claude stream contained no result line. '+$detail}
            } else {
                try {$doc=$raw | ConvertFrom-Json -AsHashtable} catch { }
            }
            $usage=$null
            if($doc -and $doc.ContainsKey('usage')){$usage=ConvertFrom-BenchClaudeUsage $doc.usage}
            $models=@(if($doc -and $doc.ContainsKey('modelUsage') -and $doc.modelUsage -is [System.Collections.IDictionary]){$doc.modelUsage.Keys})
            $verifiedIdentity=$models.Count -eq 1 -and $models[0] -ceq $Request.model
            $identity=if($models.Count -and -not $verifiedIdentity){'Claude model changed during comparison. '}elseif(-not $models.Count){'Claude model identity unavailable. '}else{''}
            if($process.ExitCode -ne 0 -or ($doc -and $doc.ContainsKey('is_error') -and $doc.is_error) -or -not $verifiedIdentity) {
                # Same safe usage/cost source fields on success and failure. No CLI config/auth objects.
                $source=@{}
                foreach($key in @('usage','modelUsage','total_cost_usd','is_error','subtype','duration_ms','num_turns')) {
                    if($doc -and $doc.ContainsKey($key)){$source[$key]=$doc[$key]}
                }
                $failure=[InvalidOperationException]::new($identity+$detail)
                # Quota, login and transport failures carry no model usage; only an observed different model is an identity failure.
                $category=Get-BenchFailureCategory $detail
                if($models.Count -and -not $verifiedIdentity){$category='identity'}
                elseif($category -eq 'unclassified' -and $identity){$category='identity'}
                $failure.Data['bench_response']=@{status='unknown';failure_category=$category;root_cause='unverified';detail=($identity+$detail);usage=$usage;usage_partial=$true;resolved_model=$(if($verifiedIdentity){$Request.model}else{$null});identity=@{comparison_valid=$verifiedIdentity};raw=$source;cli=$cli;arguments=$args;tools='disabled'}
                throw $failure
            }
            $resultJson=if($hasImages){$doc | ConvertTo-Json -Depth 20 -Compress}else{$raw}
            $parsed=ConvertFrom-ClaudeCliResult -Stdout $resultJson -RequestedModel $Request.model
            if($parsed.resolved_model -cne $Request.model){throw 'Claude model changed during comparison'}
            $doc=$resultJson | ConvertFrom-Json -AsHashtable
            return @{status='ok';answer=$parsed.result;resolved_model=$parsed.resolved_model;usage=$usage;cli=$cli;arguments=$args;tools='disabled';raw=$doc}
        } finally {if(-not $process.HasExited){$process.Kill($true)};$process.Dispose()}
    } finally {
        # A released answer must survive a delayed SQLite handle in the native home.
        for($cleanupAttempt=0;$cleanupAttempt -lt 6;$cleanupAttempt++) {
            try {
                Remove-CodexTempDirectory -Path $work -ExpectedLeafPrefix 'router-bench-call-'
                break
            } catch {
                if($cleanupAttempt -eq 5) {
                    Write-Warning "Bench temp cleanup deferred; retained directory: $work" -WarningAction Continue
                } else { Start-Sleep -Milliseconds 200 }
            }
        }
    }
}

function Get-BenchFailureCategory {
    param([string]$Detail, [string]$Vendor='claude')
    if($Vendor -eq 'codex') {
        # Delegate to the same total rule used by the transport and engine;
        # the historical regex classifier below belongs only to Claude.
        $payload=@{status='unknown';detail=$Detail}|ConvertTo-Json -Compress
        $classified=$payload | & python (Join-Path $PSScriptRoot 'codex_appserver.py') --classify-failure
        if($LASTEXITCODE -ne 0){throw 'Codex failure classifier unavailable'}
        return ($classified|ConvertFrom-Json -AsHashtable).failure_category
    }
    # Observed failure type is distinct from its unproven cause.
    if($Detail -match '(?i)tool call.*(?:parse|parsed)|tool or unsupported item|server request forbidden'){return 'protocol'}
    if($Detail -match '(?i)timeout|timed out|transport fail(?:ed|ure)'){return 'transport'}
    if($Detail -match '(?i)model changed|model mismatch|model rerouted|model identity unavailable'){return 'identity'}
    if($Detail -match '(?i)usage limit|quota|rate limit'){return 'quota'}
    return 'unclassified'
}

function Invoke-BenchDispatchCall {
    param($Request, [Parameter(Mandatory)][scriptblock]$CliInvoker)
    # The model call only. Safe on any runspace: it writes no shared router state.
    try { $response=& $CliInvoker $Request; if($null -eq $response){throw 'Empty dispatch response'} }
    catch {
        if($_.Exception.Data.Contains('bench_response')){$response=$_.Exception.Data['bench_response']}
        else{$response=@{status='unknown';failure_category=(Get-BenchFailureCategory $_.Exception.Message -Vendor $Request.vendor);root_cause='unverified';detail=$_.Exception.Message;usage=$null;usage_partial=$true}}
    }
    return $response
}

function Complete-BenchDispatch {
    param($Request, $Response, [scriptblock]$Limits, [scriptblock]$Diagnosis)
    # Refusal blocks, diagnosis and quota readings write shared state; the host runs these one at a time.
    $response=$Response | ConvertTo-Json -Depth 30 -Compress | ConvertFrom-Json -AsHashtable
    if($response.status -ne 'ok'){
        $response.detail=Get-BenchErrorDetail -Stdout ([string]$response.detail) -Stderr ''
        $refusal=Test-RouterLimitRefusal -Vendor $Request.vendor -Text $response.detail
        if($refusal.refused){
            $blockArgs=@{Vendor=$Request.vendor;Reason='quota_refusal'}
            if($refusal.reset_at_utc){$blockArgs.ResetAtUtc=[datetimeoffset]$refusal.reset_at_utc}
            $null=Add-RouterVendorBlock @blockArgs
        }
        $response.diagnosis=& $Diagnosis $Request.vendor ([string]$response.detail)
    }
    if($Request.vendor -eq 'codex' -and $response.ContainsKey('rate_limits_weekly') -and $response.rate_limits_weekly -is [hashtable]){
        try { $null = Save-RouterCodexAppServerReading -Reading $response.rate_limits_weekly } catch { Write-Warning "Codex app-server reading not saved: $($_.Exception.Message)" }
    }
    try {$response.quota_after=& $Limits $Request.vendor} catch {$response.quota_after=@{measurement='unavailable';detail=$_.Exception.Message}}
    return $response
}

# One model call on a pooled runspace: load this script's functions, call, return JSON.
$script:BenchParallelCall = {
    param([string]$BenchScript, [string]$RequestJson, [int]$TimeoutMs)
    . $BenchScript
    $request = $RequestJson | ConvertFrom-Json -AsHashtable
    $invoker = { param($r) Invoke-BenchCli -Request $r -TimeoutMs $TimeoutMs }.GetNewClosure()
    Invoke-BenchDispatchCall -Request $request -CliInvoker $invoker | ConvertTo-Json -Depth 30 -Compress
}

function Invoke-RouterBench {
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateSet('fast','coder','deep-thinker','writer','illustrator')][string]$Job,
        [Parameter(Mandatory)][string]$Candidate,[Parameter(Mandatory)][string]$Incumbent,
        [ValidateSet('new-model','research','drift','manual')][string]$Trigger='manual',
        [string]$StateDir=(Get-RouterStateDir),[string]$Tasks=(Join-Path $script:BenchRoot 'tasks'),
        [string]$ConfigPath=(Join-Path $script:BenchRoot 'bench-config.json'),
        [ValidateSet('low','medium','high')][string]$EffortOverride,
        [scriptblock]$CliInvoker,[scriptblock]$Limits,[scriptblock]$Diagnosis,
        [scriptblock]$Envelope,[scriptblock]$Outcome,[switch]$NoAlerts,
        [int]$TimeoutMs=120000,[double]$GraderTimeout=30,[int]$LockTimeoutMs=14400000)
    # Bind all shared state readers/diagnosis to the explicit router root.
    Assert-RouterOwner -Action 'Benchmark execution'
    & python (Join-Path $script:BenchRoot 'review.py') --state (Join-Path $StateDir 'bench') --tasks $Tasks --bank-freeze check
    if ($LASTEXITCODE -ne 0) { throw 'Bank freeze refused benchmark execution; see changed paths above.' }
    # Load proposal dependencies before binding explicit state readers locally.
    if ($Trigger -eq 'manual') { . (Join-Path $script:BenchRoot '../build-roster.ps1') }
    $benchStateRoot=[IO.Path]::GetFullPath($StateDir)
    function Get-RouterStateDir { return $benchStateRoot }
    function Get-RouterStatePath { param([string]$Platform) return $benchStateRoot }
    [void][IO.Directory]::CreateDirectory($benchStateRoot)
    $frontier=Get-Content (Join-Path $script:BenchRoot '../../../references/model-router/frontier-models.json') -Raw | ConvertFrom-Json
    foreach($model in @($Candidate,$Incumbent)) {
        if($Trigger -ne 'manual' -and (Test-RouterFrontierModel -Model $model -Frontier $frontier)){throw 'Frontier candidates require manual named invocation'}
    }
    $read=Read-RouterRoster
    $effort=if($Job -eq 'illustrator'){$null}elseif($EffortOverride){$EffortOverride}else{(Get-RouterTierEffort $read.roster.jobs.$Job first standard)}
    if (-not $PSBoundParameters.ContainsKey('ConfigPath')) {
        $catalogConfig = Join-Path $benchStateRoot 'bench/judge-config.json'
        if (Test-Path -LiteralPath $catalogConfig) { $ConfigPath = $catalogConfig }
    }
    $config = Get-Content $ConfigPath -Raw | ConvertFrom-Json -AsHashtable
    # Legacy persisted catalogs predate fixed judge effort. Fill only the missing
    # field from the shipped default; explicit config inputs still validate strictly.
    if (-not $PSBoundParameters.ContainsKey('ConfigPath') -and -not $config.ContainsKey('judge_effort')) {
        $config.judge_effort = (Get-Content (Join-Path $script:BenchRoot 'bench-config.json') -Raw | ConvertFrom-Json).judge_effort
    }
    # A persisted judge catalog usually has no spend thresholds; missing ones come from the shipped config.
    if (-not $PSBoundParameters.ContainsKey('ConfigPath')) {
        Add-BenchSpendDefaults -Config $config -ShippedPath (Join-Path $script:BenchRoot 'bench-config.json')
    }
    # Parallel model calls need the real CLI path; an injected invoker (tests) stays serial.
    $maxParallel=if($CliInvoker -or -not $config.ContainsKey('max_parallel_calls')){1}else{[Math]::Max(1,[int]$config.max_parallel_calls)}
    $config.max_parallel_calls=$maxParallel
    # Some jobs think longer by design (deep-thinker); an explicit -TimeoutMs still wins.
    if(-not $PSBoundParameters.ContainsKey('TimeoutMs') -and $config.ContainsKey('call_timeout_ms_by_job') -and $config.call_timeout_ms_by_job -and $config.call_timeout_ms_by_job.ContainsKey($Job)) {
        $TimeoutMs=[int]$config.call_timeout_ms_by_job[$Job]
    }
    $schemaCommand=$null
    if(-not $CliInvoker){
        $schemaCli=Get-Command codex -CommandType Application,ExternalScript -ErrorAction Stop | Select-Object -First 1
        $schemaSpec=Get-CodexProcessSpec -CodexPath $schemaCli.Source
        $schemaCommand=@($schemaSpec.file)+@($schemaSpec.prefix_args)
    }
    if(-not $CliInvoker){$CliInvoker={param($r) Invoke-BenchCli -Request $r -TimeoutMs $TimeoutMs}}
    if(-not $Limits){$Limits={
        param($v)
        $u=if($v -eq 'claude'){Get-RouterClaudeUsage}else{Get-RouterCodexUsage -Weekly}
        $blocked=Get-RouterVendorBlocked -Vendor $v
        $reading=@{blocked=$blocked;usage=$u}
        if($blocked){
            $resume=Get-RouterResumeAfter -Vendors @($v)
            $reading.resume_after_utc=$resume.resume_after_utc
            $reading.resume_after_source=$resume.resume_after_source
        }
        $reading
    }}
    if(-not $Diagnosis){$Diagnosis={param($v,$e) Resolve-RouterDispatchFailure -Vendor $v -ErrorText $e}}
    if(-not $Envelope){$Envelope={param($a) New-PromptEnvelope -Label 'BENCH ANSWER EVIDENCE' -Content $a}}
    if(-not $Outcome){$Outcome={param($r) Add-RouterOutcome -Row $r -StateDir $benchStateRoot}}
    $arguments=@{job=$Job;candidate=$Candidate;incumbent=$Incumbent;trigger=$Trigger;effort=$effort;
        schema_command=$schemaCommand;state_dir=$benchStateRoot;tasks=[IO.Path]::GetFullPath($Tasks);grader_timeout=$GraderTimeout;
        config=$config;roster_entry=$read.roster.jobs.$Job;effort_override=[bool]$EffortOverride;
        prices=(Get-Content (Join-Path $script:BenchRoot '../../../references/model-router/api-prices.json') -Raw | ConvertFrom-Json -AsHashtable)}
    # One comparison per state root at a time; manual and cadence runs otherwise overlap and time each other out.
    $benchLock=Enter-RouterBenchLock -StateDir $benchStateRoot -Owner @{job=$Job;candidate=$Candidate;incumbent=$Incumbent;trigger=$Trigger} -TimeoutMs $LockTimeoutMs
    try {
    $psi=[Diagnostics.ProcessStartInfo]::new()
    $psi.FileName=(Get-Command python -ErrorAction Stop).Source
    $psi.WorkingDirectory=$benchStateRoot;$psi.UseShellExecute=$false;$psi.CreateNoWindow=$true
    $psi.RedirectStandardInput=$true;$psi.RedirectStandardOutput=$true;$psi.RedirectStandardError=$true
    Set-BenchProcessEncoding -ProcessInfo $psi -Python
    $psi.Environment['PYTHONDONTWRITEBYTECODE']='1'
    [void]$psi.ArgumentList.Add((Join-Path $script:BenchRoot 'bench_engine.py'))
    $process=[Diagnostics.Process]::Start($psi)
    $errors=$process.StandardError.ReadToEndAsync()
    $pool=$null
    $inflight=[Collections.Generic.List[object]]::new()
    if($maxParallel -gt 1){
        # Each call parks thread-pool threads on its stdout/stderr reads for its whole life. Without
        # headroom the pool grows slowly and a queued prompt write misses the Claude CLI's 3s stdin wait.
        $workers=0;$io=0;[Threading.ThreadPool]::GetMinThreads([ref]$workers,[ref]$io)
        $need=$maxParallel*4+16
        if($workers -lt $need){[void][Threading.ThreadPool]::SetMinThreads($need,[Math]::Max($io,$need))}
        $pool=[runspacefactory]::CreateRunspacePool(1,$maxParallel);$pool.Open()
    }
    $benchScript=Join-Path $script:BenchRoot 'run-bench.ps1'
    $idleLimit=[Math]::Max(60000,$TimeoutMs+10000)
    $idle=[Diagnostics.Stopwatch]::StartNew()
    $pending=$null
    try {
        $process.StandardInput.WriteLine(($arguments | ConvertTo-Json -Depth 30 -Compress));$process.StandardInput.Flush()
        while($true){
            # Answer finished parallel calls first; the engine matches replies to requests by id.
            for($i=$inflight.Count-1;$i -ge 0;$i--){
                $call=$inflight[$i]
                if(-not $call.handle.IsCompleted){continue}
                $inflight.RemoveAt($i)
                try {
                    $json=[string](@($call.ps.EndInvoke($call.handle)) | Select-Object -Last 1)
                    if(-not $json){throw ('Parallel call returned nothing. '+(@($call.ps.Streams.Error) -join ' '))}
                    $response=$json | ConvertFrom-Json -AsHashtable
                } catch {
                    $response=@{status='unknown';failure_category=(Get-BenchFailureCategory $_.Exception.Message -Vendor $call.request.vendor);root_cause='unverified';detail=$_.Exception.Message;usage=$null;usage_partial=$true}
                } finally {$call.ps.Dispose()}
                try {$reply=@{id=$call.id;value=(Complete-BenchDispatch -Request $call.request -Response $response -Limits $Limits -Diagnosis $Diagnosis)}}
                catch {$reply=@{id=$call.id;error=$_.Exception.Message}}
                $process.StandardInput.WriteLine(($reply | ConvertTo-Json -Depth 40 -Compress));$process.StandardInput.Flush()
                $idle.Restart()
            }
            if(-not $pending){$pending=$process.StandardOutput.ReadLineAsync()}
            if(-not $pending.Wait($(if($inflight.Count){200}else{1000}))){
                if($inflight.Count -eq 0 -and $idle.ElapsedMilliseconds -gt $idleLimit){throw 'Bench IPC timeout'}
                continue
            }
            $line=$pending.GetAwaiter().GetResult();$pending=$null;$idle.Restart()
            if($null -eq $line){throw "Bench engine ended: $($errors.GetAwaiter().GetResult())"}
            $message=$line | ConvertFrom-Json -AsHashtable
            if($message.operation -eq 'result'){
                $result = [pscustomobject]$message.payload
                if ($Trigger -eq 'manual' -and -not ($message.payload.ContainsKey('halted') -and $message.payload.halted)) {
                    $request = [pscustomobject]@{job=$Job;candidate=$Candidate;incumbent=$Incumbent;effort=$effort}
                    Use-RouterOutcomeMutex -StateDir $benchStateRoot -Action { Save-RouterEffortProposal $request $result } | Out-Null
                    if (-not $NoAlerts) { Send-RouterEffortAlerts }
                }
                return $result
            }
            if($message.operation -eq 'dispatch' -and $pool){
                $ps=[PowerShell]::Create();$ps.RunspacePool=$pool
                [void]$ps.AddScript($script:BenchParallelCall.ToString()).AddArgument($benchScript).AddArgument(($message.payload | ConvertTo-Json -Depth 30 -Compress)).AddArgument($TimeoutMs)
                $inflight.Add(@{id=$message.id;request=$message.payload;ps=$ps;handle=$ps.BeginInvoke()})
                continue
            }
            try {
                $value=switch($message.operation){
                    'structural_alert' {
                        if(-not $NoAlerts){
                            $action=if(([string]$message.payload).StartsWith('auth:')){'re-authenticate Codex before rerunning.'}else{'repair the transport before rerunning.'}
                            $null=Send-RouterAlert -Key ('bench-structural:'+[string]$message.payload) -Message ('Benchmark halted after structural failures ('+[string]$message.payload+'). Quality is unknown; '+$action) -ChatToStderr
                        }
                        $null
                    }
                    'spend' {
                        $figures=@{}
                        foreach($spendVendor in @('claude','codex')) {
                            try {$figures[$spendVendor]=& $Limits $spendVendor}
                            catch {$figures[$spendVendor]=@{measurement='unavailable';detail=$_.Exception.Message}}
                        }
                        $figures
                    }
                    'limits' {
                        $reading=& $Limits $message.payload
                        if(Get-RouterVendorBlocked -Vendor $message.payload){$reading.blocked=$true}
                        $reading
                    }
                    'envelope' { & $Envelope $message.payload }
                    'outcome' { $null=& $Outcome $message.payload; $null }
                    'dispatch' {
                        $r=$message.payload
                        $response=Invoke-BenchDispatchCall -Request $r -CliInvoker $CliInvoker
                        Complete-BenchDispatch -Request $r -Response $response -Limits $Limits -Diagnosis $Diagnosis
                    }
                    default {throw 'Unknown IPC operation'}
                }
                $reply=@{id=$message.id;value=$value}
            } catch {$reply=@{id=$message.id;error=$_.Exception.Message}}
            $process.StandardInput.WriteLine(($reply | ConvertTo-Json -Depth 40 -Compress));$process.StandardInput.Flush()
            $idle.Restart()
        }
    } finally {
        if(-not $process.HasExited){$process.Kill($true)};$process.Dispose()
        foreach($call in $inflight){try{$call.ps.Stop()}catch{};$call.ps.Dispose()}
        if($pool){$pool.Close();$pool.Dispose()}
    }
    } finally {
        Exit-RouterBenchLock $benchLock
        Sync-RouterProposalItems -StateDir $StateDir
    }
}

if($MyInvocation.InvocationName -ne '.') {
    # Final stdout must use UTF-8; dot-sourcing must preserve the caller's console.
    [Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
    $OutputEncoding=[Text.UTF8Encoding]::new($false)
    Assert-RouterOwner -Action 'Benchmark execution'
    if(-not $StateDir){$StateDir=Get-RouterStateDir}
    $script:cliBenchStateRoot=[IO.Path]::GetFullPath($StateDir)
    function Get-RouterStateDir {return $script:cliBenchStateRoot}
    function Get-RouterStatePath {param([string]$Platform) return $script:cliBenchStateRoot}
    $read=Read-RouterRoster
    if($Category){
        if($Category -cnotin @(Get-RouterDispatchCategories)){throw "Unknown bench category: $Category"}
        $categoryJob=Get-RouterCategoryJob $Category
        if($Jobs -and @($Jobs | Where-Object {$_ -cne $categoryJob}).Count){throw 'Bench category must belong to the selected job.'}
        $Jobs=@($categoryJob)
    }
    if(-not $Jobs){$Jobs=Get-RouterJobs}
    $results=foreach($job in $Jobs){
        $entry=$read.roster.jobs.$job
        $incumbent=if($Category){(Get-RouterEffectiveSlots $entry $Category).first}else{$entry.first}
        $candidates=if($Models){$Models}else{@($incumbent)}
        foreach($model in $candidates){Invoke-RouterBench -Job $job -Candidate $model -Incumbent $incumbent -Trigger $Trigger -StateDir $StateDir -Limits $Limits -CliInvoker $CliInvoker -NoAlerts:$NoAlerts}
    }
    if($Json){$results | ConvertTo-Json -Depth 40}else{$results}
}
