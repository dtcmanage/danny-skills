[CmdletBinding()]
param([string]$StateDir, [string]$Tasks)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../router-platform.ps1')
if (-not $StateDir) { $StateDir = Get-RouterStatePath }
if (-not $Tasks) { $Tasks = Join-Path $PSScriptRoot 'tasks' }
# Read-only lookup; never create state. Python also distinguishes a missing marker
# from an unreadable marker or dangling link, which must fail closed.
$benchState = Join-Path $StateDir 'bench'
. (Join-Path $PSScriptRoot '../../lib/resolve-test-python.ps1')
$python = Resolve-TestPython
if (-not $python.Path) { throw 'Test Python unavailable' }
& $python.Path (Join-Path $PSScriptRoot 'review.py') --state $benchState --tasks $Tasks --bank-freeze check
exit $LASTEXITCODE
