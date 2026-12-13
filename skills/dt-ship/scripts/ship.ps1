# dt-ship driver: gate -> merge -> purge -> push -> deploy -> prove live.
#
# 1. Resolve the primary tree and the feature branch in play (auto-detect when
#    -Branch is omitted).
# 2. Load .ship.json from the branch being shipped (or -ConfigPath). No
#    config means merge + purge + push only: status 'merged_only', deploy and
#    verification recorded as skipped.
# 3. Run the config's optional gateCommand (build/tests) inside the feature
#    worktree. A failing gate stops everything before the merge.
# 4. Merge via skills/git-merge-feature/scripts/merge-feature.ps1 -PurgeWorktree
#    (rebase, ff-only merge, delete branch, remove worktree). The merge
#    machinery is reused, never reimplemented here.
# 5. Purge sweep: confirm no worktree or branch for the merged feature remains;
#    remove leftovers only when fully merged and clean.
# 6. Push main to origin (pushing main IS the ship).
# 7. Deploy: run deployCommand (after {HOST} substitution via
#    hostResolveCommand) in deployCwd.
# 8. Verify live: prodCommitProbe (url or command) must return a commit hash
#    that matches the local main HEAD, and the browser-smoke harness
#    (00_Resources\tools\browser-smoke\smoke.mjs) must pass on every
#    smokeRoutes URL. Hash mismatch or smoke failure = status 'not_shipped'.
#
# Fail closed: the first failing step stops the chain; the JSON reports
# failed_step. JSON summary: status (shipped | merged_only | not_shipped |
# failed), failed_step, branch, resolved_branch, merged, pushed, deployed,
# config_source, hash_match, gated_head (pre-deploy), local_head (post-deploy),
# gated_head_is_ancestor, ancestry_exit_code, prod_commit, probe_attempts, probe_log, smoke [{route, pass}],
# purged [], skipped [], rerere_enabled, timings {step: seconds}, step_logs, error_message,
# known_issues [] (from -KnownIssuesPath: non-critical findings shipped as known
# issues under the release-time triage rule; informational, never a blocker).
#
# Gate and deploy run with output on files and an optional per-step hard limit
# (config stepTimeouts); see references/ship-config.md "Step output and timings".

param(
    [Parameter(Mandatory)]
    [string]$RepoRoot,

    [string]$Branch,
    [string]$ConfigPath,
    [switch]$SkipDeploy,
    [switch]$SkipGate,
    [switch]$SkipPush,
    [switch]$SkipPull,
    [switch]$AllowLiveJobs,
    [string]$KnownIssuesPath,
    [switch]$Json
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Resolve-DefaultSmokeHarness {
    # The workspace root differs per host: /home/danny/Claude on the Linux session host,
    # ~/Claude on the Mac, D:\Claude on Windows. Take the first that holds the harness.
    $rel = '_Claude-Workspace/00_Resources/tools/browser-smoke/smoke.mjs'
    $roots = @()
    if ($env:DT_WORKSPACE_ROOT) { $roots += $env:DT_WORKSPACE_ROOT }
    if ($HOME) { $roots += (Join-Path $HOME 'Claude') }
    $roots += 'D:\Claude'
    foreach ($root in $roots) {
        $candidate = Join-Path $root $rel
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    return (Join-Path $roots[0] $rel)
}

$DefaultSmokeHarness = Resolve-DefaultSmokeHarness

$state = [ordered]@{
    status = 'failed'
    failed_step = $null
    branch = $Branch
    resolved_branch = $null
    on_main = $false
    config_source = $null
    merged = $false
    pushed = $false
    deployed = $false
    hash_match = $null
    local_head = $null
    gated_head = $null
    gated_head_is_ancestor = $null
    ancestry_exit_code = $null
    prod_commit = $null
    probe_attempts = $null
    probe_log = @()
    smoke = @()
    purged = @()
    skipped = @()
    rerere_enabled = $null
    timings = [ordered]@{}
    step_logs = $null
    error_message = $null
    known_issues = @()
}

function Invoke-Git {
    param([string[]]$GitArgs)
    $output = & git @GitArgs 2>&1
    return [pscustomobject]@{
        ExitCode = $LASTEXITCODE
        Output = ($output -join "`n")
    }
}

function Emit-Result {
    param([int]$ExitCode)
    $result = [pscustomobject]$state
    if ($Json) {
        $result | ConvertTo-Json -Depth 6
    } else {
        foreach ($key in $state.Keys) {
            $value = $state[$key]
            if ($null -ne $value -and $value -isnot [string] -and $value -isnot [bool] -and $value -isnot [int]) {
                $value = ($value | ConvertTo-Json -Compress -Depth 6)
            }
            Write-Output ("{0}: {1}" -f $key, $value)
        }
    }
    exit $ExitCode
}

function Fail-Step {
    param(
        [string]$Step,
        [string]$Message,
        [string]$Status = 'failed'
    )
    $state.status = $Status
    $state.failed_step = $Step
    $state.error_message = $Message
    Emit-Result -ExitCode 1
}

function Get-Prop {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    $prop = $Object.PSObject.Properties[$Name]
    if ($prop -and $null -ne $prop.Value) { return $prop.Value }
    return $Default
}

function Expand-HostToken {
    param([string]$Text, [string]$HostValue)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    if ($Text -like '*{HOST}*') {
        if ([string]::IsNullOrEmpty($HostValue)) {
            Fail-Step 'config' "A configured value uses {HOST} but hostResolveCommand is missing or returned nothing: $Text"
        }
        return $Text.Replace('{HOST}', $HostValue)
    }
    return $Text
}

function Get-TailText {
    param([string]$Text, [int]$Lines = 20)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $split = $Text -split "`r?`n"
    if ($split.Count -le $Lines) { return $Text }
    return (($split | Select-Object -Last $Lines) -join "`n")
}

# Gate and deploy output goes to files, never a pipe: a long-lived child (a test
# database server, an ssh control master) inherits pipe handles and keeps a
# piped capture open after the step itself has exited. That hung a 30-second
# gate for 30 minutes on 2026-10-10. We wait on the launched process only.
$StepLogDir = Join-Path ([System.IO.Path]::GetTempPath()) ("dt-ship-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + "-$PID")
$StepTimeouts = $null
$TimeoutAlertCommand = $null

# Windows children inherit every inheritable handle, including this script's own
# stdout. A step's leftover background process would then hold the caller's
# capture of ship.ps1 open. Clear the inherit flag on our std handles first.
if ($IsWindows -or $env:OS -eq 'Windows_NT') {
    if (-not ('DtShip.StdHandles' -as [type])) {
        Add-Type -Namespace DtShip -Name StdHandles -MemberDefinition @'
[DllImport("kernel32.dll", SetLastError = true)] public static extern System.IntPtr GetStdHandle(int nStdHandle);
[DllImport("kernel32.dll", SetLastError = true)] public static extern bool SetHandleInformation(System.IntPtr hObject, int dwMask, int dwFlags);
'@
    }
    foreach ($std in @(-10, -11, -12)) {
        $h = [DtShip.StdHandles]::GetStdHandle($std)
        if ($h -ne [IntPtr]::Zero -and $h -ne [IntPtr]::new(-1)) {
            [void][DtShip.StdHandles]::SetHandleInformation($h, 1, 0)
        }
    }
}

function Invoke-ShipStep {
    param(
        [string]$Step,
        [string]$Command,
        [string]$WorkingDirectory,
        $Scratch = $null
    )
    New-Item -ItemType Directory -Force -Path $StepLogDir | Out-Null
    $outLog = Join-Path $StepLogDir "$Step.out.log"
    $errLog = Join-Path $StepLogDir "$Step.err.log"
    $inFile = Join-Path $StepLogDir 'empty.stdin'
    if (-not (Test-Path -LiteralPath $inFile)) { New-Item -ItemType File -Path $inFile | Out-Null }
    $timeoutSec = Get-Prop $StepTimeouts $Step
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($Command))
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $file = 'pwsh'
    $argv = @('-NoProfile', '-NonInteractive', '-EncodedCommand', $encoded)
    if ($Scratch) {
        # RAM scratch (ops-conventions "RAM scratch (CT202)"): the shared helper owns TMPDIR, budget,
        # headroom, cap and cleanup; it falls back to disk by itself.
        $file = $Scratch.Tool
        $argv = @('exec', '--owner', $Scratch.Owner, '--cap-gb', [string]$Scratch.CapGb, '--mode', $Scratch.Mode, '--', 'pwsh') + $argv
        $state.scratch = [ordered]@{ mode = $Scratch.Mode; cap_gb = $Scratch.CapGb }
    }
    $proc = Start-Process -FilePath $file -ArgumentList $argv `
        -WorkingDirectory $WorkingDirectory -RedirectStandardInput $inFile -RedirectStandardOutput $outLog -RedirectStandardError $errLog `
        -NoNewWindow -PassThru
    $null = $proc.Handle  # cache the handle so ExitCode is readable after exit
    $timedOut = $false
    if ($timeoutSec) {
        if (-not $proc.WaitForExit([int]$timeoutSec * 1000)) {
            $timedOut = $true
            if ($IsWindows) { & taskkill.exe /PID $proc.Id /T /F *> $null }
            else { try { $proc.Kill($true) } catch { } }
            $null = $proc.WaitForExit(10000)
        }
    } else {
        $proc.WaitForExit()
    }
    $watch.Stop()
    $seconds = [math]::Round($watch.Elapsed.TotalSeconds, 1)
    $state.timings[$Step] = $seconds
    $output = ((Get-Content -Raw -LiteralPath $outLog -ErrorAction SilentlyContinue) + "`n" +
        (Get-Content -Raw -LiteralPath $errLog -ErrorAction SilentlyContinue))
    if ($timedOut) {
        if ($TimeoutAlertCommand) {
            $alert = $TimeoutAlertCommand.Replace('{STEP}', $Step).Replace('{SECONDS}', [string]$timeoutSec).Replace('{LOG}', $outLog)
            Push-Location $primary
            try { & pwsh -NoProfile -NonInteractive -Command $alert *> $null } catch { } finally { Pop-Location }
        }
        Fail-Step $Step "Step '$Step' exceeded its ${timeoutSec}s limit and was stopped (process tree killed). Log: $outLog. Output tail: $(Get-TailText $output)"
    }
    return [pscustomobject]@{ ExitCode = $proc.ExitCode; Output = $output; Seconds = $seconds; Log = $outLog }
}

# --- Step: resolve-repo ------------------------------------------------------

if (-not (Test-Path -LiteralPath $RepoRoot)) {
    Fail-Step 'resolve-repo' "RepoRoot '$RepoRoot' does not exist."
}
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path

$insideRepo = Invoke-Git -GitArgs @('-C', $RepoRoot, 'rev-parse', '--is-inside-work-tree')
if ($insideRepo.ExitCode -ne 0 -or $insideRepo.Output.Trim() -ne 'true') {
    Fail-Step 'resolve-repo' "'$RepoRoot' is not inside a git working tree."
}

# The first entry in 'git worktree list --porcelain' is the primary tree.
function Get-WorktreeMap {
    param([string]$AnyTree)
    $list = Invoke-Git -GitArgs @('-C', $AnyTree, 'worktree', 'list', '--porcelain')
    $map = @{ primary = $null; byBranch = @{} }
    $curPath = $null
    foreach ($line in ($list.Output -split "`r?`n")) {
        if ($line -like 'worktree *') {
            $curPath = ($line -split '\s+', 2)[1].Trim()
            if (-not $map.primary) { $map.primary = $curPath }
        }
        elseif ($line -like 'branch *') {
            $ref = ($line -split '\s+', 2)[1].Trim()
            $map.byBranch[$ref] = $curPath
        }
    }
    return $map
}

$wtMap = Get-WorktreeMap -AnyTree $RepoRoot
$primary = $wtMap.primary
if (-not $primary) {
    Fail-Step 'resolve-repo' "Could not determine the primary worktree for '$RepoRoot'."
}

# --- Step: resolve-branch ----------------------------------------------------

$onMain = $false
if (-not $Branch) {
    $head = (Invoke-Git -GitArgs @('-C', $RepoRoot, 'rev-parse', '--abbrev-ref', 'HEAD')).Output.Trim()
    if ($head -and $head -ne 'main' -and $head -ne 'HEAD') {
        $Branch = $head
    } else {
        $refs = Invoke-Git -GitArgs @('-C', $primary, 'for-each-ref', 'refs/heads', '--format=%(refname:short)')
        $candidates = @($refs.Output -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -ne 'main' })
        if ($candidates.Count -eq 1) {
            $Branch = $candidates[0]
        } elseif ($candidates.Count -eq 0) {
            $Branch = 'main'
        } else {
            Fail-Step 'resolve-branch' "Ambiguous: multiple feature branches exist and -Branch was not given. Candidates: $($candidates -join ', ')"
        }
    }
    $state.branch = $Branch
}

# On-main mode (auto-detected above, or an explicit -Branch main): the finished
# work is already committed on main (a Light-tier change, or a feature merged
# earlier). There is nothing to merge or purge; gate in the primary tree, then
# push, deploy, and prove live as usual.
if ($Branch -eq 'main') {
    $primaryHead = (Invoke-Git -GitArgs @('-C', $primary, 'rev-parse', '--abbrev-ref', 'HEAD')).Output.Trim()
    if ($primaryHead -ne 'main') {
        Fail-Step 'resolve-branch' "Shipping from main, but the primary tree is on '$primaryHead'. Nothing to ship."
    }
    # Skill friction logs are written during sessions and are version-exempt; an
    # uncommitted one must not block a ship.
    $primaryDirty = @((Invoke-Git -GitArgs @('-C', $primary, 'status', '--porcelain')).Output -split "`r?`n" |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and
            $_.Substring([Math]::Min(3, $_.Length)).Trim('"').Replace('\', '/') -notmatch '^skills/[^/]+/_log(-archive)?\.md$' }) -join "`n"
    if (-not [string]::IsNullOrWhiteSpace($primaryDirty)) {
        Fail-Step 'resolve-branch' "Shipping from main, but main has uncommitted changes. Commit them (or move them to a feature branch) first."
    }
    $onMain = $true
    $state.on_main = $true
}

# Resolve the branch name the same way merge-feature.ps1 does (bare, then
# feat/, then feature/) so the gate and the purge sweep name the real branch.
$resolvedBranch = $null
foreach ($candidate in $(if ($onMain) { @() } else { @($Branch, "feat/$Branch", "feature/$Branch") })) {
    $exists = Invoke-Git -GitArgs @('-C', $primary, 'rev-parse', '--verify', "refs/heads/$candidate")
    if ($exists.ExitCode -eq 0) { $resolvedBranch = $candidate; break }
}
if (-not $onMain -and -not $resolvedBranch) {
    Fail-Step 'resolve-branch' "No local branch named '$Branch', 'feat/$Branch', or 'feature/$Branch'."
}
$state.resolved_branch = $resolvedBranch

# --- Step: preflight-known-issues ----------------------------------------------

# Release summary carries the run's known issues (scripts/release-triage.ps1).
# A named file that is missing fails closed before any mutation: a silent empty
# list would hide shipped known issues from the release summary.
if ($KnownIssuesPath) {
    if (-not (Test-Path -LiteralPath $KnownIssuesPath -PathType Leaf)) {
        Fail-Step 'preflight-known-issues' "-KnownIssuesPath '$KnownIssuesPath' does not exist."
    }
    $triageSkillRoot = Split-Path -Parent $PSScriptRoot
    $triageLink = (Get-Item -LiteralPath $triageSkillRoot).ResolveLinkTarget($true)
    if ($triageLink) { $triageSkillRoot = $triageLink.FullName }
    . (Join-Path (Split-Path -Parent (Split-Path -Parent $triageSkillRoot)) 'scripts/release-triage-lib.ps1')
    $state.known_issues = @(Get-KnownIssues -Path $KnownIssuesPath | ForEach-Object { $_.line })
}

# --- Step: preflight-cwd -------------------------------------------------------

# The merge step purges the feature worktree. On Windows that delete fails when
# the invoking shell's cwd sits inside the worktree -- and by then the merge has
# already landed, stranding the chain mid-state. Refuse before any mutation.
$featureTree = if ($onMain) { $null } else { $wtMap.byBranch["refs/heads/$resolvedBranch"] }
if ($featureTree) {
    $featureTreeFull = [System.IO.Path]::GetFullPath($featureTree).TrimEnd('\') + '\'
    foreach ($cwdCandidate in @((Get-Location).Path, [System.IO.Directory]::GetCurrentDirectory())) {
        $cwdFull = [System.IO.Path]::GetFullPath($cwdCandidate).TrimEnd('\') + '\'
        if ($cwdFull.StartsWith($featureTreeFull, [System.StringComparison]::OrdinalIgnoreCase)) {
            Fail-Step 'preflight-cwd' "You are invoking dt-ship from inside the worktree that will be purged ('$featureTree'). Re-run from the primary tree: Set-Location '$primary'"
        }
    }
}

# --- Step: preflight-live-jobs ------------------------------------------------

# The purge deletes the feature worktree. A queued or running dt-job (in any
# registered run) or any live process that names that worktree would lose its
# working folder mid-run (File Sorter VM run 7, 2026-10-20). Refuse before any
# mutation unless -AllowLiveJobs says the job no longer needs the tree.
if ($featureTree -and -not $AllowLiveJobs) {
    $users = @()
    # git prints forward slashes; job records and command lines usually carry backslashes.
    $treeKey = ([System.IO.Path]::GetFullPath($featureTree) -replace '/', '\').TrimEnd('\')
    $mentionsTree = { param([string]$Text) ($Text -replace '/', '\').IndexOf($treeKey, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 }
    $registryDir = if ($env:DT_BUILD_STATE_DIR) { $env:DT_BUILD_STATE_DIR } else { Join-Path $(if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } elseif ($env:XDG_STATE_HOME) { $env:XDG_STATE_HOME } else { Join-Path $HOME '.local/state' }) 'dt-build' }
    $registry = Join-Path $registryDir 'active-runs.json'
    $runs = @()
    try { if (Test-Path -LiteralPath $registry) { $runs = @((Get-Content -LiteralPath $registry -Raw | ConvertFrom-Json).runs) } } catch { $runs = @() }
    foreach ($run in $runs) {
        if (-not $run -or -not $run.run_folder) { continue }
        $jobsDir = Join-Path ([string]$run.run_folder) 'jobs'
        if (-not (Test-Path -LiteralPath $jobsDir)) { continue }
        foreach ($jobFile in Get-ChildItem -LiteralPath $jobsDir -Filter 'j-*.json' -File -ErrorAction SilentlyContinue) {
            try { $job = Get-Content -LiteralPath $jobFile.FullName -Raw | ConvertFrom-Json } catch { continue }
            # Job records vary by job kind; a missing field must not crash the
            # ship under StrictMode (a running job without `command` did, 2026-10-20).
            if ([string](Get-Prop $job 'status' '') -notin @('queued', 'running')) { continue }
            if (& $mentionsTree "$(Get-Prop $job 'working_directory' '') $(Get-Prop $job 'command' '')") {
                $users += "dt-job $($job.job_id) ($($job.status)) in $($run.run_id)"
            }
        }
    }
    try {
        if ($IsWindows) {
            foreach ($proc in Get-CimInstance Win32_Process -ErrorAction Stop) {
                if ($proc.ProcessId -eq $PID -or -not $proc.CommandLine) { continue }
                if (& $mentionsTree $proc.CommandLine) {
                    $users += "process $($proc.ProcessId) ($($proc.Name))"
                }
            }
        } else {
            # Linux/Mac: Get-Process exposes CommandLine (read from /proc or ps), matching
            # the Windows command-line scan above.
            foreach ($proc in Get-Process -ErrorAction Stop) {
                if ($proc.Id -eq $PID) { continue }
                $line = $null
                try { $line = $proc.CommandLine } catch { }
                if ($line -and (& $mentionsTree $line)) {
                    $users += "process $($proc.Id) ($($proc.ProcessName))"
                }
            }
        }
    } catch { }
    if ($users.Count -gt 0) {
        Fail-Step 'preflight-live-jobs' "Worktree '$featureTree' is still used by: $(($users | Select-Object -Unique) -join '; '). Nothing was merged. Wait for them to finish, or re-run with -AllowLiveJobs if they no longer need the tree."
    }
}

# --- Step: config ------------------------------------------------------------

$configFile = if ($ConfigPath) { $ConfigPath } else { Join-Path $primary '.ship.json' }
if (-not $ConfigPath -and -not $onMain) {
    if ($featureTree) {
        $branchConfigFile = Join-Path $featureTree '.ship.json'
        if (Test-Path -LiteralPath $branchConfigFile) { $configFile = $branchConfigFile }
    } else {
        $branchConfigEntry = Invoke-Git -GitArgs @('-C', $primary, 'ls-tree', $resolvedBranch, '--', '.ship.json')
        if ($branchConfigEntry.ExitCode -ne 0) {
            Fail-Step 'config' "Could not locate ship config on branch '$resolvedBranch': $($branchConfigEntry.Output)"
        }
        if (-not [string]::IsNullOrWhiteSpace($branchConfigEntry.Output)) {
            $branchConfig = Invoke-Git -GitArgs @('-C', $primary, 'show', "${resolvedBranch}:.ship.json")
            if ($branchConfig.ExitCode -ne 0) {
                Fail-Step 'config' "Could not read ship config on branch '$resolvedBranch': $($branchConfig.Output)"
            }
            New-Item -ItemType Directory -Force -Path $StepLogDir | Out-Null
            $configFile = Join-Path $StepLogDir 'branch.ship.json'
            Set-Content -LiteralPath $configFile -Value $branchConfig.Output -Encoding utf8
        }
    }
}
$config = $null
if (Test-Path -LiteralPath $configFile) {
    $state.config_source = $configFile
    try {
        $config = Get-Content -LiteralPath $configFile -Raw | ConvertFrom-Json -ErrorAction Stop
    } catch {
        Fail-Step 'config' "Could not parse ship config '$configFile': $($_.Exception.Message)"
    }
    if (-not (Get-Prop $config 'deployCommand')) {
        Fail-Step 'config' "Ship config '$configFile' is missing required key 'deployCommand'."
    }
    $probeCheck = Get-Prop $config 'prodCommitProbe'
    if (-not $probeCheck -or (-not (Get-Prop $probeCheck 'url') -and -not (Get-Prop $probeCheck 'command'))) {
        Fail-Step 'config' "Ship config '$configFile' needs prodCommitProbe with either 'url' or 'command'."
    }
    # Limits are opt-in per step and belong only on steps with a measured, steady runtime.
    $StepTimeouts = Get-Prop $config 'stepTimeouts'
    if ($StepTimeouts) {
        foreach ($p in $StepTimeouts.PSObject.Properties) {
            if ($p.Name -notin @('gate', 'deploy')) {
                Fail-Step 'config' "stepTimeouts supports only 'gate' and 'deploy'; got '$($p.Name)'."
            }
            if (-not ($p.Value -is [int] -or $p.Value -is [long]) -or [int]$p.Value -le 0) {
                Fail-Step 'config' "stepTimeouts.$($p.Name) must be a positive whole number of seconds; got '$($p.Value)'."
            }
        }
    }
    $TimeoutAlertCommand = Get-Prop $config 'timeoutAlertCommand'
    # RAM scratch for the gate is opt-in per repo; an absent key means disk (no wrapper).
    $ScratchConfig = Get-Prop $config 'scratch'
    if ($ScratchConfig) {
        $sMode = [string](Get-Prop $ScratchConfig 'mode')
        if ($sMode -notin @('auto', 'ram', 'disk')) {
            Fail-Step 'config' "scratch.mode must be 'auto', 'ram' or 'disk'; got '$sMode'."
        }
        $sCap = Get-Prop $ScratchConfig 'capGb'
        if (-not ($sCap -is [int] -or $sCap -is [long] -or $sCap -is [double] -or $sCap -is [decimal]) -or [double]$sCap -le 0) {
            Fail-Step 'config' "scratch.capGb must be a positive number of GiB; got '$sCap'."
        }
    }
}
$state.step_logs = $StepLogDir

# Optional, exact-URL route policy. Validate the complete mapping before gate or
# merge. The stock browser harness remains the policy implementation authority.
$smokeRoutePolicies = @()
if ($config -and $config.PSObject.Properties['smokeRoutePolicies']) {
    if ($config.smokeRoutePolicies -isnot [array] -or (Get-Prop $config 'smokeRoutes') -isnot [array] -or
        @($config.smokeRoutes | Where-Object { $_ -isnot [string] }).Count) {
        Fail-Step 'config' 'smokeRoutePolicies and smokeRoutes must be arrays; smokeRoutes entries remain strings.'
    }
    $smokeRoutePolicies = $config.smokeRoutePolicies
}
$policyTargets = @()
foreach ($policy in $smokeRoutePolicies) {
    if ($null -eq $policy -or $policy -isnot [pscustomobject]) {
        Fail-Step 'config' 'Route policy entries must be objects.'
    }
    $keys = @($policy.PSObject.Properties.Name | Sort-Object)
    if (($keys -join ',') -cne 'kind,targetUrl' -or (Get-Prop $policy 'kind') -cne 'anonymous-locked-cc-v1') {
        Fail-Step 'config' 'smokeRoutePolicies entries require exactly kind=anonymous-locked-cc-v1 and targetUrl.'
    }
    $target = Get-Prop $policy 'targetUrl'
    $uri = $null
    if ($target -isnot [string] -or -not [Uri]::TryCreate($target, [UriKind]::Absolute, [ref]$uri) -or
        $uri.AbsoluteUri -cne $target -or $uri.UserInfo -or $uri.Query -or $uri.Fragment -or $uri.AbsolutePath -cnotin @('/', '/d/', '/p/') -or
        -not ($uri.Scheme -ceq 'https' -or ($uri.Scheme -ceq 'http' -and $uri.Host -ceq '127.0.0.1')) -or
        $target.Contains('{') -or $uri.Host -cnotmatch '^[a-z0-9.-]+$') {
        Fail-Step 'config' 'A route policy target must be an exact canonical HTTPS URL with path /, /d/, or /p/ (synthetic 127.0.0.1 HTTP allowed).'
    }
    if ($policyTargets -ccontains $target -or @(Get-Prop $config 'smokeRoutes' @()) -cnotcontains $target) {
        Fail-Step 'config' 'Route policy targets must be unique and present verbatim in smokeRoutes.'
    }
    $policyTargets += $target
}

# --- Step: gate --------------------------------------------------------------

$gateCommand = Get-Prop $config 'gateCommand'
if ($gateCommand -and -not $SkipGate) {
    $branchTree = if ($onMain) { $primary } else { $wtMap.byBranch["refs/heads/$resolvedBranch"] }
    if (-not $branchTree) {
        Fail-Step 'gate' "gateCommand is configured but branch '$resolvedBranch' is not checked out in any worktree, so there is no tree to run the gate in. Run the gate by hand in the right tree, then re-run with -SkipGate."
    }
    $gateScratch = $null
    if ($ScratchConfig -and [string](Get-Prop $ScratchConfig 'mode') -ne 'disk') {
        $tool = if ($env:RAM_SCRATCH_TOOL) { $env:RAM_SCRATCH_TOOL } else { '/home/danny/Claude/_system-tools/ram-scratch/ram-scratch' }
        if (-not $IsWindows -and (Test-Path -LiteralPath $tool)) {
            $gateScratch = [pscustomobject]@{ Tool = $tool; Owner = "$(Split-Path -Leaf $primary)-gate"
                Mode = [string](Get-Prop $ScratchConfig 'mode'); CapGb = [double](Get-Prop $ScratchConfig 'capGb') }
        } else {
            $state.scratch = [ordered]@{ mode = 'disk'; reason = "ram-scratch helper not available at '$tool'" }
        }
    }
    $gateRun = Invoke-ShipStep -Step 'gate' -Command $gateCommand -WorkingDirectory $branchTree -Scratch $gateScratch
    if ($gateRun.ExitCode -ne 0) {
        Fail-Step 'gate' "Gate command failed (exit $($gateRun.ExitCode)) in '$branchTree'. NOT merged, NOT shipped. Log: $($gateRun.Log). Output tail: $(Get-TailText $gateRun.Output)"
    }
} elseif ($gateCommand -and $SkipGate) {
    $state.skipped += 'gate'
} else {
    $state.skipped += 'gate'
}

# --- Step: merge (reuse merge-feature.ps1; never reimplement) -----------------

if ($onMain) {
    $state.skipped += @('merge', 'purge')
} else {
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$skillRoot = Split-Path -Parent $scriptDir
$resolvedLink = (Get-Item -LiteralPath $skillRoot).ResolveLinkTarget($true)
if ($resolvedLink) { $skillRoot = $resolvedLink.FullName }
$skillsRoot = Split-Path -Parent $skillRoot
$mergeScript = Join-Path $skillsRoot 'git-merge-feature\scripts\merge-feature.ps1'
if (-not (Test-Path -LiteralPath $mergeScript)) {
    Fail-Step 'merge' "Missing shared merge machinery: $mergeScript"
}

$mergeArgs = @('-NoProfile', '-File', $mergeScript, '-Branch', $resolvedBranch, '-Json', '-PurgeWorktree')
if ($SkipPull) { $mergeArgs += '-SkipPull' }

Push-Location $primary
try {
    $mergeOut = & pwsh @mergeArgs
    $mergeExit = $LASTEXITCODE
} finally {
    Pop-Location
}

$mergeText = ($mergeOut -join "`n")
$mergeParsed = $null
$braceStart = $mergeText.IndexOf('{')
$braceEnd = $mergeText.LastIndexOf('}')
if ($braceStart -ge 0 -and $braceEnd -gt $braceStart) {
    try {
        $mergeParsed = $mergeText.Substring($braceStart, $braceEnd - $braceStart + 1) | ConvertFrom-Json -ErrorAction Stop
    } catch {
        $mergeParsed = $null
    }
}

if ($mergeExit -ne 0 -or -not $mergeParsed -or (Get-Prop $mergeParsed 'status') -ne 'success') {
    $mergeError = if ($mergeParsed) { Get-Prop $mergeParsed 'error_message' 'unknown merge failure' } else { Get-TailText $mergeText }
    Fail-Step 'merge' "merge-feature.ps1 failed: $mergeError"
}

$state.merged = $true
$state.rerere_enabled = Get-Prop $mergeParsed 'rerere_enabled'
if (Get-Prop $mergeParsed 'worktree_removed' $false) {
    $state.purged += "worktree: $(Get-Prop $mergeParsed 'worktree_path')"
}
$wtDirLeftover = Get-Prop $mergeParsed 'worktree_dir_leftover' $null
if ($wtDirLeftover) {
    $state.purged += "worktree-dir-leftover: $wtDirLeftover (git-deregistered; delete the folder at leisure)"
}
if (Get-Prop $mergeParsed 'branch_deleted' $false) {
    $state.purged += "branch: $resolvedBranch"
}
}

$gatedHead = Invoke-Git -GitArgs @('-C', $primary, 'rev-parse', '--verify', 'refs/heads/main^{commit}')
if ($gatedHead.ExitCode -ne 0) {
    Fail-Step 'resolve-main' "Could not resolve pre-deploy main commit: $($gatedHead.Output)"
}
$state.gated_head = $gatedHead.Output.Trim()
$state.local_head = $state.gated_head

# --- Step: purge (sweep: nothing of the merged feature may remain) -----------

$branchLeft = (-not $onMain) -and (Invoke-Git -GitArgs @('-C', $primary, 'rev-parse', '--verify', "refs/heads/$resolvedBranch")).ExitCode -eq 0
if ($branchLeft) {
    $fullyMerged = (Invoke-Git -GitArgs @('-C', $primary, 'merge-base', '--is-ancestor', $resolvedBranch, 'main')).ExitCode -eq 0
    if (-not $fullyMerged) {
        Fail-Step 'purge' "Branch '$resolvedBranch' still exists and has commits not on main. Refusing to delete."
    }
    $sweepMap = Get-WorktreeMap -AnyTree $primary
    $leftoverTree = $sweepMap.byBranch["refs/heads/$resolvedBranch"]
    if ($leftoverTree) {
        $treeStatus = Invoke-Git -GitArgs @('-C', $leftoverTree, 'status', '--porcelain')
        if (-not [string]::IsNullOrWhiteSpace($treeStatus.Output)) {
            Fail-Step 'purge' "Worktree '$leftoverTree' for merged branch '$resolvedBranch' has uncommitted changes. Not removing it."
        }
        $removeTree = Invoke-Git -GitArgs @('-C', $primary, 'worktree', 'remove', $leftoverTree)
        if ($removeTree.ExitCode -ne 0) {
            Fail-Step 'purge' "Could not remove leftover worktree '$leftoverTree': $($removeTree.Output)"
        }
        $state.purged += "worktree: $leftoverTree"
    }
    $deleteBranch = Invoke-Git -GitArgs @('-C', $primary, 'branch', '-d', $resolvedBranch)
    if ($deleteBranch.ExitCode -ne 0) {
        Fail-Step 'purge' "Could not delete merged branch '$resolvedBranch': $($deleteBranch.Output)"
    }
    $state.purged += "branch: $resolvedBranch"
}

# --- Step: push (pushing main IS the ship) ------------------------------------

if ($SkipPush) {
    $state.skipped += 'push'
} else {
    $originCheck = Invoke-Git -GitArgs @('-C', $primary, 'remote', 'get-url', 'origin')
    if ($originCheck.ExitCode -ne 0) {
        Fail-Step 'push' "No 'origin' remote configured; cannot push main. Use -SkipPush only if the repo is deliberately local-only."
    }
    $push = Invoke-Git -GitArgs @('-C', $primary, 'push', 'origin', 'main')
    if ($push.ExitCode -ne 0) {
        Fail-Step 'push' "git push origin main failed: $($push.Output)"
    }
    $state.pushed = $true
}

# --- Step: deploy + verify (requires ship config) ------------------------------

if (-not $config) {
    $state.skipped += @('deploy', 'verify-hash', 'smoke')
    $state.status = if ($onMain) { 'pushed_only' } else { 'merged_only' }
    Emit-Result -ExitCode 0
}

# Resolve {HOST} once, up front, if any configured value needs it.
$hostValue = $null
$hostResolveCommand = Get-Prop $config 'hostResolveCommand'
if ($hostResolveCommand) {
    $hostOut = & pwsh -NoProfile -Command $hostResolveCommand 2>&1
    if ($LASTEXITCODE -ne 0) {
        Fail-Step 'resolve-host' "hostResolveCommand failed: $(Get-TailText (($hostOut | Out-String)))"
    }
    $hostValue = @((($hostOut | Out-String) -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -Last 1)[0].Trim()
    if (-not $hostValue) {
        Fail-Step 'resolve-host' "hostResolveCommand produced no output; cannot substitute {HOST}."
    }
}

if ($SkipDeploy) {
    $state.skipped += 'deploy'
} else {
    $deployCommand = Expand-HostToken (Get-Prop $config 'deployCommand') $hostValue
    $deployCwdRaw = Get-Prop $config 'deployCwd'
    $deployCwd = if (-not $deployCwdRaw) { $primary }
        elseif ([System.IO.Path]::IsPathRooted($deployCwdRaw)) { $deployCwdRaw }
        else { Join-Path $primary $deployCwdRaw }
    if (-not (Test-Path -LiteralPath $deployCwd)) {
        Fail-Step 'deploy' "deployCwd '$deployCwd' does not exist."
    }
    $deployRun = Invoke-ShipStep -Step 'deploy' -Command $deployCommand -WorkingDirectory $deployCwd
    if ($deployRun.ExitCode -ne 0) {
        Fail-Step 'deploy' "Deploy command failed (exit $($deployRun.ExitCode)). Log: $($deployRun.Log). Output tail: $(Get-TailText $deployRun.Output)"
    }
    $state.deployed = $true
}

# --- Step: verify-hash ---------------------------------------------------------

# Deploy commands may append release preparation commits (for example a native
# version bump). Apply the same ancestry rule to every deploy, including proof-only
# recovery: command names are not a reliable indication of whether main can advance.
# Keep the pre-deploy commit immutable and compare production to this fresh snapshot.
$postDeployHead = Invoke-Git -GitArgs @('-C', $primary, 'rev-parse', '--verify', 'refs/heads/main^{commit}')
if ($postDeployHead.ExitCode -ne 0) {
    Fail-Step 'verify-ancestry' "NOT SHIPPED: could not resolve post-deploy main; gated commit '$($state.gated_head)'. Git: $($postDeployHead.Output)" 'not_shipped'
}
$state.local_head = $postDeployHead.Output.Trim()
$ancestry = Invoke-Git -GitArgs @('-C', $primary, 'merge-base', '--is-ancestor', $state.gated_head, $state.local_head)
$state.ancestry_exit_code = $ancestry.ExitCode
$state.gated_head_is_ancestor = $ancestry.ExitCode -eq 0
if (-not $state.gated_head_is_ancestor) {
    Fail-Step 'verify-ancestry' "NOT SHIPPED: gated commit '$($state.gated_head)' is not a proven ancestor of post-deploy main '$($state.local_head)' (git exit $($ancestry.ExitCode)). Git: $($ancestry.Output)" 'not_shipped'
}

$probe = Get-Prop $config 'prodCommitProbe'
$probeUrl = Expand-HostToken (Get-Prop $probe 'url') $hostValue
$probeCommand = Expand-HostToken (Get-Prop $probe 'command') $hostValue

# Root cause of every false NOT SHIPPED on a URL probe since 0.1.1 (found
# 2026-09-03): the cache-buster separator was chosen with `-like '*?*'`, and
# in a -like pattern '?' is a wildcard, so the test was true for every URL and
# the probe requested `/version.json&cb=<guid>`. That path is not an asset, so
# a single-page-application deploy answered with index.html (200), and the
# first 40-hex run in that shell - the Cloudflare Web Analytics beacon token -
# was reported as the deployed commit. Two guards now stand in front of that
# class of failure:
#   1. A URL probe is only a hash source when the body is JSON with a `commit`
#      field. HTML or any other body is "not propagated yet" and is retried,
#      never regex-mined for a hash, and the per-attempt outcome lands in
#      probe_log so the next false negative names itself.
#   2. URL probes retry with a fresh cache-buster for ~3 minutes to absorb real
#      CDN edge lag. Only a stable JSON mismatch across the full window is a
#      real NOT SHIPPED. Command probes stay single-shot (no cache in the path)
#      and keep the loose 40-hex / 7-40-hex match on their output.
$maxProbeAttempts = if ($probeUrl) { 12 } else { 1 }
$probeRetryDelaySec = 15
$prodCommit = $null
$probeAttempt = 0
$lastProbeNote = ''
while ($probeAttempt -lt $maxProbeAttempts) {
    $probeAttempt++
    $probeBody = $null
    $probeContentType = $null
    $probeStatus = $null
    $candidate = $null
    $outcome = $null
    if ($probeUrl) {
        # String.Contains, never -like: in a -like pattern '?' is a one-character
        # wildcard, so '*?*' matched every URL and the separator was always '&'.
        $sep = if ($probeUrl.Contains('?')) { '&' } else { '?' }
        $bustedUrl = "$probeUrl$sep" + "cb=$([guid]::NewGuid().ToString('N'))"
        try {
            $response = Invoke-WebRequest -Uri $bustedUrl -TimeoutSec 30 -Headers @{ 'Cache-Control' = 'no-cache' }
            $probeBody = [string]$response.Content
            $probeStatus = [int]$response.StatusCode
            $probeContentType = [string]$response.Headers['Content-Type']
        } catch {
            Fail-Step 'verify-hash' "NOT SHIPPED: commit probe URL '$bustedUrl' failed: $($_.Exception.Message)" 'not_shipped'
        }
        $parsed = $null
        try { $parsed = $probeBody | ConvertFrom-Json -ErrorAction Stop } catch { $parsed = $null }
        $commitField = if ($null -ne $parsed) { [string](Get-Prop $parsed 'commit') } else { $null }
        if ($commitField -and $commitField -match '^[0-9a-fA-F]{7,40}$') {
            $candidate = $commitField.ToLowerInvariant()
            $outcome = 'json'
        } elseif ($null -ne $parsed) {
            $outcome = 'json_without_commit'
        } elseif ($probeContentType -like '*html*' -or $probeBody -match '(?i)<!doctype html|<html') {
            $outcome = 'html_body'
        } else {
            $outcome = 'non_json_body'
        }
    } elseif ($probeCommand) {
        # Run through Invoke-ShipStep like deploy: file-backed std handles. A direct child inherited
        # the host's console-less handles and ssh failed with "DuplicatedHandle" when ship.ps1 ran
        # from the PowerShell tool (tcm-database, 2026-10-22).
        $probeRun = Invoke-ShipStep -Step 'probe' -Command $probeCommand -WorkingDirectory $primary
        if ($probeRun.ExitCode -ne 0) {
            Fail-Step 'verify-hash' "NOT SHIPPED: commit probe command failed: $(Get-TailText $probeRun.Output)" 'not_shipped'
        }
        $probeBody = $probeRun.Output
        $hashMatch = [regex]::Match($probeBody, '[0-9a-fA-F]{40}')
        if (-not $hashMatch.Success) {
            $hashMatch = [regex]::Match($probeBody, '\b[0-9a-fA-F]{7,40}\b')
        }
        if (-not $hashMatch.Success) {
            Fail-Step 'verify-hash' "NOT SHIPPED: commit probe returned no commit hash. Probe output tail: $(Get-TailText $probeBody)" 'not_shipped'
        }
        $candidate = $hashMatch.Value.ToLowerInvariant()
        $outcome = 'command'
    }

    $matched = $false
    if ($candidate) {
        $prodCommit = $candidate
        $matched = $state.local_head.ToLowerInvariant().StartsWith($candidate)
    }
    $state.probe_log += [pscustomobject]@{
        attempt = $probeAttempt
        status = $probeStatus
        content_type = $probeContentType
        outcome = $outcome
        commit = $candidate
        match = $matched
    }
    $lastProbeNote = "attempt ${probeAttempt}: outcome=$outcome status=$probeStatus content_type=$probeContentType"
    if ($matched) { break }
    if ($probeAttempt -lt $maxProbeAttempts) { Start-Sleep -Seconds $probeRetryDelaySec }
}

$state.prod_commit = $prodCommit
$state.probe_attempts = $probeAttempt
$state.hash_match = if ($prodCommit) { $state.local_head.ToLowerInvariant().StartsWith($prodCommit) } else { $false }
if (-not $state.hash_match) {
    if ($prodCommit) {
        Fail-Step 'verify-hash' "NOT SHIPPED: deployed commit '$prodCommit' does not match local main HEAD '$($state.local_head)' after $probeAttempt probe attempts ($lastProbeNote). The deploy did not take." 'not_shipped'
    } else {
        Fail-Step 'verify-hash' "NOT SHIPPED: commit probe never returned JSON with a commit field in $probeAttempt attempts ($lastProbeNote). The live endpoint is still serving something other than version.json; the deploy has not propagated or the probe URL is wrong." 'not_shipped'
    }
}

# --- Step: smoke ---------------------------------------------------------------

$smokeRoutes = @(Get-Prop $config 'smokeRoutes' @())
if ($smokeRoutes.Count -eq 0) {
    $state.skipped += 'smoke'
} else {
    $smokeHarness = Get-Prop $config 'smokeHarnessPath' $DefaultSmokeHarness
    if (-not (Test-Path -LiteralPath $smokeHarness)) {
        Fail-Step 'smoke' "Browser-smoke harness not found at '$smokeHarness'."
    }
    $anySmokeFail = $false
    foreach ($route in $smokeRoutes) {
        $routeUrl = Expand-HostToken ([string]$route) $hostValue
        $smokeArgs = @($smokeHarness, '--url', $routeUrl, '--out-dir', (Join-Path $StepLogDir 'smoke'))
        $routePolicy = @($smokeRoutePolicies | Where-Object { $_.targetUrl -ceq $routeUrl })
        if ($routePolicy.Count -eq 1) {
            $smokeArgs += @('--route-policy-json', ($routePolicy[0] | ConvertTo-Json -Compress))
        }
        $null = & node @smokeArgs 2>&1
        $pass = ($LASTEXITCODE -eq 0)
        $state.smoke += [pscustomobject]@{ route = $routeUrl; pass = $pass }
        if (-not $pass) { $anySmokeFail = $true }
    }
    if ($anySmokeFail) {
        $failedRoutes = @($state.smoke | Where-Object { -not $_.pass } | ForEach-Object { $_.route })
        Fail-Step 'smoke' "NOT SHIPPED: browser smoke failed on: $($failedRoutes -join ', '). The site is not provably live." 'not_shipped'
    }
}

# --- Done ----------------------------------------------------------------------

$state.status = 'shipped'
Emit-Result -ExitCode 0
