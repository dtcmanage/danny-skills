# Shared by roll-authority-forward, digest discovery and dt-job. Physical receipts may be
# immutable archive references; every dt-job reader still receives the original receipt.
function ConvertFrom-DtApprovalJson {
    param([string]$Text)
    # Lifecycle timestamp strings are data. Normalizing a fractional second would
    # change the awaited approval and break immutable-receipt comparisons.
    if (-not (Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { throw 'APPROVAL_ARCHIVE_RUNTIME: closed approval archival requires PowerShell 7.5+ for lossless timestamp strings' }
    return ($Text | ConvertFrom-Json -DateKind String -Depth 64)
}

function Expand-DtApprovalReceipt {
    param($Receipt, [string]$RunFolder)
    if (-not $Receipt.PSObject.Properties['archived_receipt']) { return $Receipt }
    $ref = $Receipt.archived_receipt
    $path = [IO.Path]::GetFullPath((Join-Path $RunFolder ([string]$ref.path)))
    $relative = [IO.Path]::GetRelativePath([IO.Path]::GetFullPath($RunFolder), $path)
    if ($relative.StartsWith('..') -or [IO.Path]::IsPathRooted($relative) -or (Split-Path -Leaf $path) -ne 'approvals-original.json') { throw 'APPROVAL_ARCHIVE_PATH: archive must be inside the run' }
    if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() -cne $ref.sha256) { throw "APPROVAL_ARCHIVE_HASH: $path" }
    $snapshot = ConvertFrom-DtApprovalJson ([IO.File]::ReadAllText($path))
    $index = [int]$ref.index
    if ($index -lt 0 -or $index -ge @($snapshot.approvals).Count) { throw 'APPROVAL_ARCHIVE_INDEX' }
    $original = $snapshot.approvals[$index]
    if ($original.PSObject.Properties['archived_receipt'] -or $original.operation -cne $Receipt.operation -or $original.await_seq -ne $Receipt.await_seq) { throw 'APPROVAL_ARCHIVE_IDENTITY' }
    return $original
}

function Compress-DtApprovalReceipts {
    param([object[]]$Receipts, $Physical, [string]$RunFolder)
    $archived = @{}
    foreach ($row in @($Physical.approvals)) {
        if ($row.PSObject.Properties['archived_receipt']) { $archived[[string]$row.await_seq] = $row }
    }
    foreach ($row in $Receipts) {
        $key = if ($row.PSObject.Properties['await_seq']) { [string]$row.await_seq } else { '' }
        if ($archived.ContainsKey($key)) {
            $stub = $archived[$key]
            $original = Expand-DtApprovalReceipt $stub $RunFolder
            if ((ConvertTo-Json -InputObject $original -Depth 64 -Compress) -cne (ConvertTo-Json -InputObject $row -Depth 64 -Compress)) { throw 'APPROVAL_ARCHIVE_IMMUTABLE: a closed receipt was edited' }
            $stub
        } else { $row }
    }
}
