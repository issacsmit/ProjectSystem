function Get-ProjectSystemUndoPath {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$SettingsPath)

    $fullSettings = [IO.Path]::GetFullPath($SettingsPath)
    $parent = Split-Path -Parent $fullSettings
    if ([string]::IsNullOrWhiteSpace($parent)) {
        throw "Cannot resolve undo directory from settings path: $SettingsPath"
    }
    return Join-Path $parent 'undo.json'
}

function Clear-ProjectSystemUndoReceipt {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$SettingsPath)

    $path = Get-ProjectSystemUndoPath -SettingsPath $SettingsPath
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        if ($item -is [IO.FileInfo] -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
            Remove-Item -LiteralPath $path -Force -ErrorAction Stop
        }
    }
}

function Write-ProjectSystemUndoReceipt {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SettingsPath,
        [Parameter(Mandatory)][ValidateSet('Rename', 'Archive', 'Restore')][string]$Kind,
        [Parameter(Mandatory)][guid]$ProjectId,
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$TargetPath,
        [Parameter(Mandatory)][string]$SourceParent,
        [Parameter(Mandatory)][string]$TargetParent,
        [Parameter(Mandatory)][string]$OriginalIdentityHash,
        [Parameter(Mandatory)][string]$CurrentIdentityHash,
        [Parameter(Mandatory)][string]$PreconditionToken,
        [bool]$NeedsIdentity = $false,
        [AllowNull()][string]$OriginalDisplayName = $null,
        [AllowNull()][string]$NewDisplayName = $null
    )

    $path = Get-ProjectSystemUndoPath -SettingsPath $SettingsPath
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    $payload = [ordered]@{
        schemaVersion         = 1
        kind                  = $Kind
        projectId             = $ProjectId.ToString('D').ToLowerInvariant()
        sourcePath            = [IO.Path]::GetFullPath($SourcePath)
        targetPath            = [IO.Path]::GetFullPath($TargetPath)
        sourceParent          = [IO.Path]::GetFullPath($SourceParent)
        targetParent          = [IO.Path]::GetFullPath($TargetParent)
        originalIdentityHash  = $OriginalIdentityHash
        currentIdentityHash   = $CurrentIdentityHash
        preconditionToken     = $PreconditionToken
        needsIdentity         = [bool]$NeedsIdentity
        originalDisplayName   = $OriginalDisplayName
        newDisplayName        = $NewDisplayName
        timestampUtc          = [datetime]::UtcNow.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
    }

    $json = ($payload | ConvertTo-Json -Depth 5 -Compress:$false)
    if (-not $json.EndsWith("`n")) {
        $json = $json + [Environment]::NewLine
    }

    $tmp = "$path.$([guid]::NewGuid().ToString('N')).tmp"
    $backup = "$path.$([guid]::NewGuid().ToString('N')).bak"
    $published = $false
    try {
        [IO.File]::WriteAllText($tmp, $json, [Text.UTF8Encoding]::new($false))
        $fs = [IO.File]::Open($tmp, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try { $fs.Flush($true) } finally { $fs.Dispose() }

        if (Test-Path -LiteralPath $path -PathType Leaf) {
            [IO.File]::Replace($tmp, $path, $backup, $true)
        }
        else {
            [IO.File]::Move($tmp, $path)
        }
        $published = $true
    }
    finally {
        if ((-not $published) -and (Test-Path -LiteralPath $tmp -PathType Leaf)) {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath $backup -PathType Leaf) {
            Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue
        }
    }

    return Get-ProjectSystemUndoStateInternal -SettingsPath $SettingsPath
}

function Read-ProjectSystemUndoReceiptRaw {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$SettingsPath)

    $path = Get-ProjectSystemUndoPath -SettingsPath $SettingsPath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        return [pscustomobject]@{
            Ok      = $false
            Path    = $path
            Receipt = $null
            Message = 'No undo receipt is present.'
        }
    }

    try {
        $raw = [IO.File]::ReadAllText($path, [Text.UTF8Encoding]::new($false, $true))
        $obj = $raw | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        return [pscustomobject]@{
            Ok      = $false
            Path    = $path
            Receipt = $null
            Message = "Undo receipt is damaged: $($_.Exception.Message)"
        }
    }

    if ($null -eq $obj -or $obj -is [System.Array]) {
        return [pscustomobject]@{
            Ok      = $false
            Path    = $path
            Receipt = $null
            Message = 'Undo receipt must be a JSON object.'
        }
    }

    $required = @(
        'schemaVersion', 'kind', 'projectId', 'sourcePath', 'targetPath',
        'sourceParent', 'targetParent', 'originalIdentityHash', 'currentIdentityHash',
        'preconditionToken', 'needsIdentity', 'timestampUtc'
    )
    $props = @($obj.PSObject.Properties.Name)
    foreach ($name in $required) {
        if ($props -notcontains $name) {
            return [pscustomobject]@{
                Ok      = $false
                Path    = $path
                Receipt = $null
                Message = "Undo receipt missing required field: $name"
            }
        }
    }

    try {
        $schema = [int]$obj.schemaVersion
    }
    catch {
        return [pscustomobject]@{
            Ok      = $false
            Path    = $path
            Receipt = $null
            Message = 'Undo receipt schemaVersion is invalid.'
        }
    }
    if ($schema -ne 1) {
        return [pscustomobject]@{
            Ok      = $false
            Path    = $path
            Receipt = $null
            Message = "Unsupported undo receipt schemaVersion: $schema"
        }
    }

    $kind = [string]$obj.kind
    if ($kind -notin @('Rename', 'Archive', 'Restore')) {
        return [pscustomobject]@{
            Ok      = $false
            Path    = $path
            Receipt = $null
            Message = "Unsupported undo kind: $kind"
        }
    }

    $guid = [guid]::Empty
    if (-not [guid]::TryParse([string]$obj.projectId, [ref]$guid)) {
        return [pscustomobject]@{
            Ok      = $false
            Path    = $path
            Receipt = $null
            Message = 'Undo receipt projectId is not a GUID.'
        }
    }

    return [pscustomobject]@{
        Ok      = $true
        Path    = $path
        Receipt = $obj
        Message = ''
        ProjectId = $guid
    }
}

function Get-ProjectSystemUndoStateInternal {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$SettingsPath)

    $state = Get-ProjectSystemState -SettingsPath $SettingsPath
    $blocking = [System.Collections.Generic.List[string]]::new()
    if (-not $state.Ok -or $state.Mode -ne 'Ready') {
        $blocking.Add("ProjectSystem is not Ready: $($state.UserMessage)")
        return [pscustomobject][ordered]@{
            CanProceed      = $false
            Kind            = $null
            ProjectId       = $null
            SourcePath      = $null
            TargetPath      = $null
            BlockingReasons = @($blocking.ToArray())
            ReceiptPath     = (Get-ProjectSystemUndoPath -SettingsPath $SettingsPath)
            UserMessage     = 'Undo is unavailable.'
        }
    }

    $raw = Read-ProjectSystemUndoReceiptRaw -SettingsPath $SettingsPath
    if (-not $raw.Ok) {
        $blocking.Add($raw.Message)
        return [pscustomobject][ordered]@{
            CanProceed      = $false
            Kind            = $null
            ProjectId       = $null
            SourcePath      = $null
            TargetPath      = $null
            BlockingReasons = @($blocking.ToArray())
            ReceiptPath     = $raw.Path
            UserMessage     = $raw.Message
        }
    }

    $r = $raw.Receipt
    $projectId = $raw.ProjectId
    $currentPath = [IO.Path]::GetFullPath([string]$r.targetPath)
    $originalPath = [IO.Path]::GetFullPath([string]$r.sourcePath)
    $samePath = $currentPath.Equals($originalPath, [StringComparison]::OrdinalIgnoreCase)

    # Live project must still sit at the post-operation path with matching identity hash.
    if (-not (Test-Path -LiteralPath $currentPath -PathType Container)) {
        $blocking.Add("Current project path from undo receipt is missing: $currentPath")
    }
    # Identity-only rename keeps sourcePath==targetPath; that is not a collision.
    # Collision only when undo would need to reoccupy a different original path that already exists.
    if (-not $samePath -and (Test-Path -LiteralPath $originalPath)) {
        $blocking.Add("Original path already exists; undo would collide: $originalPath")
    }

    if ($blocking.Count -eq 0) {
        try {
            $liveHash = (Get-ProjectSystemIdentityBytesAndHash -ProjectPath $currentPath).Hash
            if ($liveHash -ne [string]$r.currentIdentityHash) {
                $blocking.Add('Current identity hash does not match the undo receipt (external edit or later change).')
            }
        }
        catch {
            $blocking.Add("Cannot read current identity for undo validation: $($_.Exception.Message)")
        }

        $resolved = Resolve-ProjectSystemCatalogRecordById -SettingsPath $SettingsPath -ProjectId $projectId
        if (-not $resolved.Ok) {
            $blocking.Add($resolved.Message)
        }
        elseif (-not [bool]$resolved.Record.IsMutable) {
            $blocking.Add("Project is not mutable; undo is blocked (IdentityState=$($resolved.Record.IdentityState)).")
        }
        else {
            $recPath = [IO.Path]::GetFullPath($resolved.Record.Path).TrimEnd('\', '/')
            $curNorm = $currentPath.TrimEnd('\', '/')
            if (-not $recPath.Equals($curNorm, [StringComparison]::OrdinalIgnoreCase)) {
                $blocking.Add("Catalog path does not match undo receipt target. catalog=$recPath receipt=$curNorm")
            }
        }
    }

    return [pscustomobject][ordered]@{
        CanProceed      = ($blocking.Count -eq 0)
        Kind            = [string]$r.kind
        ProjectId       = $projectId.ToString('D').ToLowerInvariant()
        SourcePath      = $originalPath
        TargetPath      = $currentPath
        BlockingReasons = @($blocking.ToArray())
        ReceiptPath     = $raw.Path
        Receipt         = $r
        UserMessage     = if ($blocking.Count -eq 0) { "Latest $($r.kind) can be undone." } else { 'Undo is blocked.' }
    }
}

function Invoke-ProjectSystemUndoInternal {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SettingsPath,
        [switch]$Confirmed
    )

    if (-not $Confirmed) {
        throw 'Undo requires -Confirmed. No files were changed.'
    }

    $undo = Get-ProjectSystemUndoStateInternal -SettingsPath $SettingsPath
    if (-not $undo.CanProceed) {
        throw "Undo cannot proceed: $(@($undo.BlockingReasons) -join ' | ')"
    }

    $r = $undo.Receipt
    $kind = [string]$r.kind
    $projectId = [guid]$undo.ProjectId
    $currentPath = [IO.Path]::GetFullPath([string]$r.targetPath)
    $originalPath = [IO.Path]::GetFullPath([string]$r.sourcePath)
    $currentParent = [IO.Path]::GetFullPath([string]$r.targetParent)
    $originalParent = [IO.Path]::GetFullPath([string]$r.sourceParent)

    # Capture current identity before reverse.
    $currentIdentity = Get-ProjectSystemIdentityBytesAndHash -ProjectPath $currentPath

    $moved = $false
    try {
        $needsMove = -not $currentPath.Equals($originalPath, [StringComparison]::OrdinalIgnoreCase)
        if ($needsMove) {
            if (-not (Test-Path -LiteralPath $originalParent -PathType Container)) {
                # Only recreate year dir under archive when it is a 4-digit year child of 90-Archive.
                $parentName = Split-Path -Leaf $originalParent
                $grand = Split-Path -Parent $originalParent
                if ($parentName -match '^\d{4}$' -and (Split-Path -Leaf $grand) -eq '90-Archive') {
                    New-Item -ItemType Directory -Path $originalParent -Force | Out-Null
                }
                else {
                    throw "Undo original parent is missing: $originalParent"
                }
            }
            $null = Invoke-ProjectSystemSafeMoveAdapter `
                -SourcePath $currentPath `
                -DestPath $originalPath `
                -SourceParent $currentParent `
                -DestParent $originalParent
            $moved = $true
        }

        if ([bool]$r.needsIdentity) {
            $read = Read-ProjectSystemIdentity -ProjectPath $originalPath
            if ($null -eq $read.Identity) {
                throw "Undo cannot restore identity: state=$($read.State)"
            }
            $restoreName = if (-not [string]::IsNullOrWhiteSpace([string]$r.originalDisplayName)) {
                [string]$r.originalDisplayName
            }
            else {
                [string]$read.Identity.DisplayName
            }
            $null = Write-ProjectSystemIdentityReplaceAtomic `
                -ProjectPath $originalPath `
                -ProjectId ([guid]$read.Identity.ProjectId) `
                -DisplayName $restoreName `
                -CreatedAt ([datetime]$read.Identity.CreatedAt)

            $restoredHash = (Get-ProjectSystemIdentityBytesAndHash -ProjectPath $originalPath).Hash
            if ($restoredHash -ne [string]$r.originalIdentityHash) {
                # Soft check: display-name restore may re-serialize JSON whitespace differently.
                # Require Registered + original display name rather than exact bytes.
                $verify = Read-ProjectSystemIdentity -ProjectPath $originalPath
                if ($verify.State -ne 'Registered' -or [string]$verify.Identity.DisplayName -ne $restoreName) {
                    throw 'Undo identity restore verification failed.'
                }
            }
        }
        else {
            $afterHash = (Get-ProjectSystemIdentityBytesAndHash -ProjectPath $(if ($moved) { $originalPath } else { $currentPath })).Hash
            if ($afterHash -ne [string]$currentIdentity.Hash) {
                throw 'Undo changed identity unexpectedly for a non-rename operation.'
            }
        }

        # Clear receipt only after proved inverse.
        Clear-ProjectSystemUndoReceipt -SettingsPath $SettingsPath

        $records = @(Get-ProjectSystemProjects -SettingsPath $SettingsPath -View All)
        $match = @($records | Where-Object {
                -not [string]::IsNullOrWhiteSpace([string]$_.ProjectId) -and
                ([string]$_.ProjectId).Equals($projectId.ToString('D'), [StringComparison]::OrdinalIgnoreCase)
            })
        if ($match.Count -ne 1) {
            throw "Undo result could not be re-read uniquely (count=$($match.Count))."
        }

        return [pscustomobject][ordered]@{
            Ok              = $true
            Kind            = $kind
            Project         = $match[0]
            SourcePath      = $currentPath
            TargetPath      = $originalPath
            UserMessage     = "Undo of $kind completed."
            NextStep        = 'Refresh the project list.'
            TechnicalDetail = "moved=$moved"
        }
    }
    catch {
        $err = $_
        # Do not clear a blocked/failed receipt.
        throw "Undo failed; receipt left unchanged. $($err.Exception.Message)"
    }
}
