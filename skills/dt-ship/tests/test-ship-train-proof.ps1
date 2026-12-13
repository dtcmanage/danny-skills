# Real git integration fixtures: fake deploy/probe commands, no production services.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ship = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/ship.ps1'
$failures = 0
$checks = 0
function Assert([bool]$Condition, [string]$Name) {
    $script:checks++
    if ($Condition) { Write-Output "PASS: $Name" }
    else { Write-Output "FAIL: $Name"; $script:failures++ }
}
function Invoke-FixtureGit([string[]]$GitArgs) {
    $out = & git @GitArgs 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git $GitArgs failed: $out" }
    return ($out -join "`n").Trim()
}
# Keep disposable repositories, step logs and probe files outside synced folders.
$root = Join-Path $HOME ('.cache/ship-train-proof-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root | Out-Null
try {
    foreach ($case in @('descendant', 'unrelated', 'stale', 'ordinary', 'short-hash', 'missing-main', 'skip-deploy', 'deploy-failed')) {
        try {
            $repo = Join-Path $root $case
            New-Item -ItemType Directory -Path $repo | Out-Null
            $null = Invoke-FixtureGit @('-C', $repo, 'init', '-q', '-b', 'main')
            $null = Invoke-FixtureGit @('-C', $repo, 'config', 'user.email', 'fixture@example.test')
            $null = Invoke-FixtureGit @('-C', $repo, 'config', 'user.name', 'Fixture')
            $null = Invoke-FixtureGit @('-C', $repo, 'config', 'commit.gpgsign', 'false')
            $deploy = switch ($case) {
                { $_ -in 'descendant', 'stale' } { 'git commit -q --allow-empty -m native-version-preparation; exit $LASTEXITCODE' }
                'unrelated' { 'git checkout -q --orphan replacement; git commit -q --allow-empty -m unrelated; git branch -f main HEAD; exit $LASTEXITCODE' }
                'missing-main' { 'git checkout -q --detach; git branch -D main; exit $LASTEXITCODE' }
                'deploy-failed' { 'exit 9' }
                default { 'exit 0' }
            }
            $probe = switch ($case) {
                'stale' { 'git rev-parse HEAD^' }
                'short-hash' { 'git rev-parse --short=12 HEAD' }
                default { 'git rev-parse HEAD' }
            }
            $marker = Join-Path $root "$case-probed"
            $config = @{
                gateCommand = 'exit 0'
                deployCommand = $deploy
                prodCommitProbe = @{ command = "Set-Content -LiteralPath '$marker' -Value probed; $probe" }
                smokeRoutes = @()
            }
            $config | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $repo '.ship.json')
            $null = Invoke-FixtureGit @('-C', $repo, 'add', '.ship.json')
            $null = Invoke-FixtureGit @('-C', $repo, 'commit', '-q', '-m', 'gated-candidate')
            $before = Invoke-FixtureGit @('-C', $repo, 'rev-parse', 'HEAD')
            $argv = @('-NoProfile', '-File', $ship, '-RepoRoot', $repo, '-Branch', 'main', '-SkipPush', '-SkipPull', '-Json')
            if ($case -eq 'skip-deploy') { $argv += '-SkipDeploy' }
            $raw = & pwsh @argv
            $code = $LASTEXITCODE
            $r = ($raw -join "`n") | ConvertFrom-Json
            Assert ($r.gated_head -eq $before) "$case preserves pre-deploy gated commit"
            if ($case -eq 'deploy-failed') {
                Assert ($code -eq 1 -and $r.failed_step -eq 'deploy' -and -not $r.deployed) "$case stops on deploy failure"
                Assert ($null -eq $r.gated_head_is_ancestor -and -not (Test-Path $marker)) "$case does not refresh or probe"
                continue
            }
            Assert ($r.deployed -eq ($case -ne 'skip-deploy')) "$case records deploy status"
            if ($case -eq 'missing-main') {
                Assert ($code -eq 1 -and $r.status -eq 'not_shipped' -and $r.failed_step -eq 'verify-ancestry') "$case fails closed resolving main"
                Assert ($null -eq $r.gated_head_is_ancestor -and -not (Test-Path $marker)) "$case never probes production"
                continue
            }
            $after = Invoke-FixtureGit @('-C', $repo, 'rev-parse', 'main')
            Assert ($r.local_head -eq $after) "$case resolves post-deploy main"
            if ($case -eq 'unrelated') {
                Assert ($code -eq 1 -and $r.status -eq 'not_shipped' -and $r.failed_step -eq 'verify-ancestry') "$case rejects rewritten history"
                Assert ($r.gated_head_is_ancestor -eq $false -and $r.ancestry_exit_code -eq 1) "$case exposes failed ancestry evidence"
                Assert (-not (Test-Path $marker)) "$case rejects before production probe"
                continue
            }
            Assert ($r.gated_head_is_ancestor -eq $true -and $r.ancestry_exit_code -eq 0) "$case proves gated ancestry"
            if ($case -eq 'stale') {
                Assert ($code -eq 1 -and $r.status -eq 'not_shipped' -and $r.failed_step -eq 'verify-hash') "$case rejects live pre-train SHA"
                Assert ($r.prod_commit -eq $before -and $r.hash_match -eq $false) "$case retains mismatching live evidence"
            } else {
                Assert ($code -eq 0 -and $r.status -eq 'shipped' -and $r.hash_match -eq $true) "$case accepts matching live SHA"
                Assert ($r.probe_attempts -eq 1 -and $r.probe_log[0].match) "$case preserves single-shot command proof"
                Assert ($r.local_head.StartsWith($r.prod_commit)) "$case production matches post-deploy main"
            }
            if ($case -in 'descendant', 'stale') {
                Assert ($after -ne $before) "$case actually appends native preparation commit"
            } else {
                Assert ($after -eq $before) "$case main stays unchanged"
            }
        } catch {
            Write-Output "FAIL: $case fixture: $_"
            $failures++
        }
    }
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force
}
Write-Output "dt-ship train proof: $checks assertions, $failures failure(s), 8 scenarios."
if ($failures) { exit 1 }
