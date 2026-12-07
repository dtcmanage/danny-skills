param([string]$ScratchRoot)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$gitExe = (Get-Command git -CommandType Application | Select-Object -First 1).Source
$script = Join-Path (Split-Path -Parent $PSScriptRoot) 'start-work.ps1'
if (-not $ScratchRoot) {
    $ScratchRoot = Join-Path ([Environment]::GetFolderPath('UserProfile')) ('.cache/start-work-tests/' + [guid]::NewGuid().ToString('N'))
}
New-Item -ItemType Directory -Path $ScratchRoot -ErrorAction Stop | Out-Null
$source = Get-Content -LiteralPath $script -Raw
$helperLiteral = '/home/danny/command-center-v2/current/tools/ccv2-worktree-ledger.py'
$missingHelper = Join-Path $ScratchRoot 'missing helper.py'
$script = Join-Path $ScratchRoot 'start-work-missing.ps1'
Set-Content -LiteralPath $script -Value ($source.Replace($helperLiteral, $missingHelper))
$script:LastStderr = ''

function Git([string]$Repo, [string[]]$Arguments) {
    $out = & $gitExe -C $Repo @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git $Arguments failed: $out" }
    return ($out -join "`n")
}
function Assert($Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}
function Commit([string]$Repo, [string]$Text) {
    Set-Content (Join-Path $Repo 'tracked.txt') $Text
    Git $Repo @('add', '.') | Out-Null
    Git $Repo @('commit', '-m', $Text) | Out-Null
}
function Fixture([string]$Name, [switch]$Remote) {
    $dir = Join-Path $ScratchRoot $Name
    New-Item -ItemType Directory -Path $dir | Out-Null
    Git $dir @('init', '-b', 'main') | Out-Null
    Git $dir @('config', 'user.email', 'fixture@example.invalid') | Out-Null
    Git $dir @('config', 'user.name', 'Start Work Test') | Out-Null
    Commit $dir 'base'
    if ($Remote) {
        $bare = Join-Path $ScratchRoot "$Name-origin.git"
        Git $ScratchRoot @('init', '--bare', $bare) | Out-Null
        Git $dir @('remote', 'add', 'origin', $bare) | Out-Null
        Git $dir @('push', '-u', 'origin', 'main') | Out-Null
        Commit $dir 'remote advance'
        Git $dir @('push', 'origin', 'main') | Out-Null
        # Leave local main behind origin/main to prove the starting ref matters.
        Git $dir @('checkout', '-b', 'release-train') | Out-Null
        Git $dir @('branch', '-f', 'main', 'HEAD~1') | Out-Null
        Git $dir @('update-ref', 'refs/remotes/origin/main', 'main') | Out-Null
    }
    else { Git $dir @('checkout', '-b', 'release-train') | Out-Null }
    Commit $dir 'primary-only commit'
    return $dir
}
function Dirty([string]$Repo) {
    Set-Content (Join-Path $Repo 'tracked.txt') 'staged edit'
    Git $Repo @('add', 'tracked.txt') | Out-Null
    Add-Content (Join-Path $Repo 'tracked.txt') 'unstaged edit'
    Set-Content (Join-Path $Repo 'untracked.txt') 'untracked edit'
}
function Snapshot([string]$Repo) {
    $statusPath = Join-Path $ScratchRoot 'status.bin'
    & $gitExe --no-optional-locks -C $Repo status --porcelain=v1 -z > $statusPath
    Assert ($LASTEXITCODE -eq 0) 'status failed'
    $files = @(Get-ChildItem $Repo -File -Recurse -Force | Where-Object {
        $_.FullName -notlike (Join-Path $Repo '.git/*')
    } | Sort-Object FullName | ForEach-Object {
        $_.FullName + ':' + (Get-FileHash -LiteralPath $_.FullName).Hash
    })
    return (@(
        (Git $Repo @('rev-parse', 'HEAD')),
        (Git $Repo @('symbolic-ref', 'HEAD')),
        [Convert]::ToBase64String([IO.File]::ReadAllBytes($statusPath)),
        [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $Repo '.git/HEAD'))),
        [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $Repo '.git/index')))
    ) + $files) -join "`n"
}
function Run([string]$Repo, [string]$Tier, [string]$Name, [switch]$SkipPull, [switch]$ExpectFailure) {
    $argv = @('-NoProfile', '-File', $script, '-RepoRoot', $Repo, '-Tier', $Tier, '-Json')
    if ($Name) { $argv += @('-Name', $Name) }
    if ($SkipPull) { $argv += '-SkipPull' }
    $stderrPath = Join-Path $ScratchRoot 'stderr.txt'
    $raw = & pwsh @argv 2> $stderrPath
    $code = $LASTEXITCODE
    $script:LastStderr = Get-Content -LiteralPath $stderrPath -Raw
    $result = ($raw -join "`n") | ConvertFrom-Json
    Assert (($code -eq 0) -ne [bool]$ExpectFailure) "Unexpected exit $code : $raw"
    return $result
}

$repo = Fixture 'remote-dirty' -Remote
Dirty $repo
$before = Snapshot $repo
$r = Run $repo heavy 'new-feature'
Assert ((Snapshot $repo) -ceq $before) 'Heavy changed primary HEAD, branch, status, index or files'
Assert ((Git $r.worktree_path @('rev-parse', 'HEAD')) -eq (Git $repo @('rev-parse', 'origin/main'))) 'Heavy did not use fetched origin/main'
Assert ((Git $repo @('rev-parse', 'main')) -ne (Git $repo @('rev-parse', 'origin/main'))) 'Fixture failed to leave local main stale'
Assert (-not $r.main_pulled) 'Heavy reported a pull'
Write-Output 'PASS heavy: dirty primary byte-identical; worktree starts at fetched origin/main'

Git $repo @('branch', 'feat/existing-feature', 'main') | Out-Null
$existing = Git $repo @('rev-parse', 'feat/existing-feature')
$before = Snapshot $repo
$r = Run $repo heavy 'existing-feature'
Assert ((Snapshot $repo) -ceq $before) 'Existing-branch heavy changed primary'
Assert ((Git $r.worktree_path @('rev-parse', 'HEAD')) -eq $existing) 'Heavy moved existing branch'
Write-Output 'PASS heavy existing branch: original commit retained; primary byte-identical'

$local = Fixture 'local-dirty'
Dirty $local
$before = Snapshot $local
$r = Run $local heavy 'local-feature'
Assert ((Snapshot $local) -ceq $before) 'No-origin heavy changed primary'
Assert ((Git $r.worktree_path @('rev-parse', 'HEAD')) -eq (Git $local @('rev-parse', 'main'))) 'No-origin heavy did not use local main'
Write-Output 'PASS heavy no origin: local main used; dirty primary byte-identical'

Git $repo @('update-ref', 'refs/remotes/origin/main', 'main') | Out-Null
$r = Run $repo heavy 'cached-feature' -SkipPull
Assert ((Git $r.worktree_path @('rev-parse', 'HEAD')) -eq (Git $repo @('rev-parse', 'main'))) 'SkipPull did not use cached origin/main'
Write-Output 'PASS heavy SkipPull: cached origin/main used'

Git $repo @('remote', 'set-url', 'origin', (Join-Path $ScratchRoot 'missing.git')) | Out-Null
$before = Snapshot $repo
$r = Run $repo heavy 'fetch-failure' -ExpectFailure
Assert ($r.error_message -like '*fetch origin main failed*') 'Fetch error missing'
Assert ((Snapshot $repo) -ceq $before) 'Fetch failure changed primary'
Assert (-not (Test-Path "$repo-fetch-failure")) 'Fetch failure created worktree'
Write-Output 'PASS heavy fetch failure: clear refusal; primary byte-identical'

foreach ($tier in @('light', 'medium')) {
    $clean = Fixture "clean-$tier" -Remote
    $r = Run $clean $tier 'primary-feature'
    $expectedBranch = if ($tier -eq 'light') { 'main' } else { 'feat/primary-feature' }
    Assert ((Git $clean @('branch', '--show-current')) -eq $expectedBranch) "$tier did not checkout expected branch"
    Assert ((Git $clean @('rev-parse', 'HEAD')) -eq (Git $clean @('rev-parse', 'origin/main'))) "$tier did not pull main"
    Assert $r.main_pulled "$tier did not report pull"
    Assert ($null -eq $r.worktree_path) "$tier unexpectedly created worktree"
    Write-Output "PASS ${tier}: checkout and pull behavior unchanged"
}
$before = Snapshot $local
$r = Run $local medium 'refuse-dirty' -ExpectFailure
Assert ($r.error_message -like '*uncommitted changes*') 'Medium no longer refuses dirty tree'
Assert ((Snapshot $local) -ceq $before) 'Medium dirty refusal changed primary'
Write-Output 'PASS medium dirty refusal: primary byte-identical'
Write-Output "All 8 regression cases passed. Fixtures: $ScratchRoot"

function Use-Helper([string]$Helper, [switch]$LaunchFailure) {
    $script:script = Join-Path $ScratchRoot 'start-work-injected.ps1'
    $copy = $source.Replace($helperLiteral, $Helper)
    if ($LaunchFailure) { $copy = $copy.Replace("::new('python3')", "::new('start-work-missing-python-executable')") }
    Set-Content -LiteralPath $script:script -Value $copy
}
function Assert-Shape($Result) {
    Assert (($Result.PSObject.Properties.Name -join ',') -eq 'status,tier,repo_root,main_pulled,branch,worktree_path,copied_env') 'Success JSON shape changed'
    Assert ($Result.status -eq 'success') 'Ledger changed success status'
}

$ledgerRepo = Fixture 'ledger repo'
$r = Run $ledgerRepo heavy 'missing-helper'
Assert-Shape $r
Assert ([string]::IsNullOrWhiteSpace($script:LastStderr)) 'Missing helper must silently skip'
Write-Output 'PASS ledger absent: silent success with unchanged JSON'

$helper = Join-Path $ScratchRoot 'record helper.py'
$argvFile = Join-Path $ScratchRoot 'helper-argv.json'
$savedArgv = $env:START_WORK_TEST_ARGV
$savedSession = $env:CC_SESSION_ID
$savedWorker = $env:CC_WORKER
try {
    $env:START_WORK_TEST_ARGV = $argvFile
    $env:CC_SESSION_ID = ''
    $env:CC_WORKER = '1'
    Set-Content -LiteralPath $helper -Value @'
import json, os, pathlib, sys
pathlib.Path(os.environ['START_WORK_TEST_ARGV']).write_text(json.dumps(sys.argv[1:]))
print('helper stdout must not appear in JSON')
'@
    Use-Helper $helper
    $r = Run $ledgerRepo heavy 'record-new'
    Assert-Shape $r
    $argsSeen = @(Get-Content $argvFile -Raw | ConvertFrom-Json)
    Assert (($argsSeen -join '|') -ceq "record|$($r.worktree_path)|--new-branch|--base|main") 'Wrong local new-branch argv'
    Assert ([IO.Path]::IsPathFullyQualified($argsSeen[1])) 'Ledger path is not absolute'
    Assert ([string]::IsNullOrWhiteSpace($script:LastStderr)) 'Successful helper warned'
    Write-Output 'PASS ledger new branch: exact argv; helper called without session and with worker flag; stdout suppressed'

    Git $ledgerRepo @('branch', 'feat/record-existing', 'main') | Out-Null
    $r = Run $ledgerRepo heavy 'record-existing'
    Assert-Shape $r
    $argsSeen = @(Get-Content $argvFile -Raw | ConvertFrom-Json)
    Assert (($argsSeen -join '|') -ceq "record|$($r.worktree_path)|--existing-branch") 'Existing branch must not pass base'
    Write-Output 'PASS ledger existing branch: exact argv without base'

    $remoteLedger = Fixture 'ledger-remote' -Remote
    $r = Run $remoteLedger heavy 'record-remote'
    $argsSeen = @(Get-Content $argvFile -Raw | ConvertFrom-Json)
    Assert (($argsSeen -join '|') -ceq "record|$($r.worktree_path)|--new-branch|--base|origin/main") 'Wrong remote new-branch base'
    Write-Output 'PASS ledger remote branch: origin/main base'

    Remove-Item -LiteralPath $argvFile
    # The branch exists but is checked out in the primary, so git worktree add fails.
    Git $ledgerRepo @('checkout', '-b', 'feat/git-refusal') | Out-Null
    $r = Run $ledgerRepo heavy 'git-refusal' -ExpectFailure
    Assert ($r.error_message -like '*Could not create worktree*') 'Expected git worktree add failure'
    Assert (-not (Test-Path -LiteralPath $argvFile)) 'Helper called after failed git'
    Assert ([string]::IsNullOrWhiteSpace($script:LastStderr)) 'Failed git emitted ledger warning'
    Write-Output 'PASS ledger failed git: helper not called'

    Add-Content -LiteralPath $helper -Value "sys.stderr.write('first line\nsecond   line\n'); sys.exit(7)"
    foreach ($name in @('failing-new', 'failing-existing')) {
        if ($name -eq 'failing-existing') { Git $ledgerRepo @('branch', "feat/$name", 'main') | Out-Null }
        $r = Run $ledgerRepo heavy $name
        Assert-Shape $r
        Assert ($script:LastStderr.TrimEnd() -ceq 'worktree ledger receipt not written: first line second line') 'Failure must produce exactly one collapsed warning line'
        Assert ((Git $r.worktree_path @('branch', '--show-current')) -eq "feat/$name") 'Helper failure lost worktree'
    }
    Write-Output 'PASS ledger nonzero: both branch paths retain success, valid JSON and one stderr warning'

    Use-Helper $helper -LaunchFailure
    $r = Run $ledgerRepo heavy 'launch-failure'
    Assert-Shape $r
    Assert ($script:LastStderr.TrimEnd() -match '^worktree ledger receipt not written: [^\r\n]+$') 'Launch error must produce one warning line'
    Write-Output 'PASS ledger launch error: success, unchanged JSON and one stderr warning'
}
finally {
    $env:START_WORK_TEST_ARGV = $savedArgv
    $env:CC_SESSION_ID = $savedSession
    $env:CC_WORKER = $savedWorker
}
Write-Output 'All ledger integration cases passed.'
