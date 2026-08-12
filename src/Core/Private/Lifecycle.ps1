# Optional verifier hooks. Production leaves these $null.
if (-not (Get-Variable -Name ProjectSystemLifecyclePostMoveHook -Scope Script -ErrorAction SilentlyContinue)) {
    $script:ProjectSystemLifecyclePostMoveHook = $null
}
if (-not (Get-Variable -Name ProjectSystemIdentityReplaceWriterOverride -Scope Script -ErrorAction SilentlyContinue)) {
    $script:ProjectSystemIdentityReplaceWriterOverride = $null
}

function Write-ProjectSystemIdentityReplaceAtomic {
    <#
    .SYNOPSIS
      Atomically replace an existing ProjectSystem.json (rename / repair only).
      Cleans only owned temp files; never deletes the live identity as cleanup.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectPath,
        [Parameter(Mandatory)][guid]$ProjectId,
        [Parameter(Mandatory)][string]$DisplayName,
        [Parameter(Mandatory)][datetime]$CreatedAt
    )

    if ($null -ne $script:ProjectSystemIdentityReplaceWriterOverride) {
        & $script:ProjectSystemIdentityReplaceWriterOverride $ProjectPath $ProjectId $DisplayName $CreatedAt
        return
    }

    $nameCheck = Test-ProjectSystemDisplayName -Name $DisplayName
    if (-not $nameCheck.Ok) {
        throw "Cannot replace identity: $($nameCheck.Message)"
    }

    $fullPath = [IO.Path]::GetFullPath($ProjectPath)
    $item = Get-Item -LiteralPath $fullPath -Force -ErrorAction Stop
    if ($item -isnot [IO.DirectoryInfo]) {
        throw "Project path is not a directory: $ProjectPath"
    }
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Cannot replace identity in a reparse-point project directory: $fullPath"
    }

    $canonicalId = $ProjectId.ToString('D').ToLowerInvariant()
    $createdUtc = if ($CreatedAt.Kind -eq [DateTimeKind]::Unspecified) {
        [datetime]::SpecifyKind($CreatedAt, [DateTimeKind]::Utc)
    }
    else {
        $CreatedAt.ToUniversalTime()
    }
    $createdText = $createdUtc.ToString('o', [Globalization.CultureInfo]::InvariantCulture)

    $payload = [ordered]@{
        schemaVersion = 1
        projectId     = $canonicalId
        displayName   = $nameCheck.Name
        createdAt     = $createdText
    }
    $json = ($payload | ConvertTo-Json -Depth 3 -Compress:$false)
    if (-not $json.EndsWith("`n")) {
        $json = $json + [Environment]::NewLine
    }

    $target = Join-Path $fullPath 'ProjectSystem.json'
    if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
        throw "Cannot replace missing identity: $target"
    }

    $tempName = '.projectsystem-identity-replace-' + [guid]::NewGuid().ToString('N') + '.tmp'
    $tempPath = Join-Path $fullPath $tempName
    $backupName = '.projectsystem-identity-replace-' + [guid]::NewGuid().ToString('N') + '.bak'
    $backupPath = Join-Path $fullPath $backupName
    $utf8 = [Text.UTF8Encoding]::new($false)
    $published = $false

    try {
        [IO.File]::WriteAllText($tempPath, $json, $utf8)
        $fs = [IO.File]::Open($tempPath, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try { $fs.Flush($true) } finally { $fs.Dispose() }

        [IO.File]::Replace($tempPath, $target, $backupPath, $true)
        $published = $true
    }
    finally {
        if ((-not $published) -and (Test-Path -LiteralPath $tempPath -PathType Leaf)) {
            $tempItem = Get-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
            if ($null -ne $tempItem -and $tempItem.Name -eq $tempName -and $tempItem.DirectoryName -eq $fullPath) {
                Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
            }
        }
        if (Test-Path -LiteralPath $backupPath -PathType Leaf) {
            $bakItem = Get-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
            if ($null -ne $bakItem -and $bakItem.Name -eq $backupName -and $bakItem.DirectoryName -eq $fullPath) {
                Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
            }
        }
    }

    $read = Read-ProjectSystemIdentity -ProjectPath $fullPath
    if ($read.State -ne 'Registered') {
        throw "Identity replace verification failed: state=$($read.State)"
    }
    if ([string]$read.Identity.ProjectId -ne $canonicalId) {
        throw 'Identity replace verification failed: projectId mismatch.'
    }
    if ([string]$read.Identity.DisplayName -ne $nameCheck.Name) {
        throw 'Identity replace verification failed: displayName mismatch.'
    }
    return $read
}

function Test-ProjectSystemOperationPreconditionLive {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SettingsPath,
        [Parameter(Mandatory)]$Preview
    )

    if ($null -eq $Preview -or $null -eq $Preview.Precondition) {
        throw 'Lifecycle preview is missing a precondition token.'
    }
    if (-not [bool]$Preview.CanProceed) {
        throw "Lifecycle preview cannot proceed: $(@($Preview.BlockingReasons) -join ' | ')"
    }

    $kind = [string]$Preview.Kind
    $projectId = [guid]$Preview.Precondition.ProjectId
    $displayName = $null
    $archiveYear = $null
    if ($kind -eq 'Rename') {
        $displayName = [string]$Preview.Precondition.DisplayName
    }
    elseif ($kind -eq 'Archive' -and $null -ne $Preview.Precondition.ArchiveYear) {
        $archiveYear = [int]$Preview.Precondition.ArchiveYear
    }

    $fresh = Get-ProjectSystemOperationPreviewInternal `
        -SettingsPath $SettingsPath `
        -ProjectId $projectId `
        -Kind $kind `
        -DisplayName $displayName `
        -ArchiveYear $archiveYear

    if (-not $fresh.CanProceed -or $null -eq $fresh.Precondition) {
        throw "Lifecycle revalidation failed: $(@($fresh.BlockingReasons) -join ' | ')"
    }

    $p = $Preview.Precondition
    $f = $fresh.Precondition
    if ([string]$p.ProjectId -ne [string]$f.ProjectId) {
        throw 'Lifecycle preview is stale: ProjectId changed.'
    }
    if (-not [string]$p.SourcePath.Equals([string]$f.SourcePath, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Lifecycle preview is stale: source path changed.'
    }
    if (-not [string]$p.TargetPath.Equals([string]$f.TargetPath, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Lifecycle preview is stale: target path changed.'
    }
    if ([string]$p.IdentityHash -ne [string]$f.IdentityHash) {
        throw 'Lifecycle preview is stale: identity content changed.'
    }
    if ([string]$p.ManifestHash -ne [string]$f.ManifestHash) {
        throw 'Lifecycle preview is stale: project content manifest changed.'
    }
    if ([string]$p.IdentityState -ne [string]$f.IdentityState) {
        throw 'Lifecycle preview is stale: identity state changed.'
    }
    if ([string]$p.Kind -ne [string]$f.Kind) {
        throw 'Lifecycle preview is stale: operation kind mismatch.'
    }

    return $fresh
}

function Invoke-ProjectSystemSafeMoveAdapter {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$DestPath,
        [Parameter(Mandatory)][string]$SourceParent,
        [Parameter(Mandatory)][string]$DestParent
    )

    # Sole physical move entry: never call Move-Item directly from lifecycle.
    return Invoke-SafeProjectMove `
        -SourcePath $SourcePath `
        -DestPath $DestPath `
        -SourceParent $SourceParent `
        -DestParent $DestParent
}

function Invoke-ProjectSystemOperationCore {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SettingsPath,
        [Parameter(Mandatory)]$Preview,
        [switch]$Confirmed,
        [switch]$SkipUndoReceipt
    )

    if (-not $Confirmed) {
        throw 'Lifecycle operation requires -Confirmed. No files were changed.'
    }

    $fresh = Test-ProjectSystemOperationPreconditionLive -SettingsPath $SettingsPath -Preview $Preview
    $dest = $fresh.Destination
    if ($null -eq $dest) {
        throw 'Lifecycle revalidation produced no destination plan.'
    }

    $kind = [string]$fresh.Kind
    $sourcePath = [IO.Path]::GetFullPath($dest.SourcePath)
    $targetPath = [IO.Path]::GetFullPath($dest.TargetPath)
    $sourceParent = [IO.Path]::GetFullPath($dest.SourceParent)
    $targetParent = [IO.Path]::GetFullPath($dest.TargetParent)

    # Capture exact identity bytes before any mutation.
    $identityInfo = Get-ProjectSystemIdentityBytesAndHash -ProjectPath $sourcePath
    $originalIdentityBytes = [byte[]]$identityInfo.Bytes
    $identityPathAtSource = [string]$identityInfo.Path

    # Ensure archive year parent exists when needed (ordinary directory only).
    if ($kind -eq 'Archive' -and -not (Test-Path -LiteralPath $targetParent -PathType Container)) {
        $archiveRoot = [IO.Path]::GetDirectoryName($targetParent)
        if (-not (Test-Path -LiteralPath $archiveRoot -PathType Container)) {
            throw "Archive root missing; refusing to create outside V1 layout: $archiveRoot"
        }
        New-Item -ItemType Directory -Path $targetParent -Force | Out-Null
    }

    $moved = $false
    $identityReplaced = $false
    $currentProjectPath = $sourcePath

    try {
        if ($dest.NeedsMove) {
            $null = Invoke-ProjectSystemSafeMoveAdapter `
                -SourcePath $sourcePath `
                -DestPath $targetPath `
                -SourceParent $sourceParent `
                -DestParent $targetParent
            $moved = $true
            $currentProjectPath = $targetPath
        }

        if ($null -ne $script:ProjectSystemLifecyclePostMoveHook) {
            & $script:ProjectSystemLifecyclePostMoveHook $currentProjectPath $kind
        }

        if ($dest.NeedsIdentity) {
            $read = Read-ProjectSystemIdentity -ProjectPath $currentProjectPath
            if ($null -eq $read.Identity) {
                throw "Cannot update identity after lifecycle move: state=$($read.State)"
            }
            $null = Write-ProjectSystemIdentityReplaceAtomic `
                -ProjectPath $currentProjectPath `
                -ProjectId ([guid]$read.Identity.ProjectId) `
                -DisplayName ([string]$dest.NewDisplayName) `
                -CreatedAt ([datetime]$read.Identity.CreatedAt)
            $identityReplaced = $true
        }

        $records = @(Get-ProjectSystemProjects -SettingsPath $SettingsPath -View All)
        $match = @($records | Where-Object {
                -not [string]::IsNullOrWhiteSpace([string]$_.ProjectId) -and
                ([string]$_.ProjectId).Equals([string]$fresh.Precondition.ProjectId, [StringComparison]::OrdinalIgnoreCase)
            })
        if ($match.Count -ne 1) {
            throw "Lifecycle result could not be re-read uniquely from catalog (count=$($match.Count))."
        }
        $projectAfter = $match[0]
        if ($projectAfter.IdentityState -ne 'Registered' -or -not $projectAfter.IsMutable) {
            throw "Lifecycle result is not a mutable Registered record: $($projectAfter.IdentityState)"
        }
        $expectedPath = [IO.Path]::GetFullPath($targetPath).TrimEnd('\', '/')
        $actualPath = [IO.Path]::GetFullPath($projectAfter.Path).TrimEnd('\', '/')
        if (-not $actualPath.Equals($expectedPath, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Lifecycle result path mismatch. expected=$expectedPath actual=$actualPath"
        }

        $undoState = $null
        if (-not $SkipUndoReceipt) {
            $undoState = Write-ProjectSystemUndoReceipt `
                -SettingsPath $SettingsPath `
                -Kind $kind `
                -ProjectId ([guid]$fresh.Precondition.ProjectId) `
                -SourcePath $sourcePath `
                -TargetPath $targetPath `
                -SourceParent $sourceParent `
                -TargetParent $targetParent `
                -OriginalIdentityHash (Get-ProjectSystemContentHashBytes -Bytes $originalIdentityBytes) `
                -CurrentIdentityHash ((Get-ProjectSystemIdentityBytesAndHash -ProjectPath $currentProjectPath).Hash) `
                -PreconditionToken ([string]$fresh.Precondition.PreviewToken) `
                -NeedsIdentity $dest.NeedsIdentity `
                -OriginalDisplayName ([string]$fresh.Project.DisplayName) `
                -NewDisplayName ([string]$dest.NewDisplayName)
        }

        $stateAfter = Get-ProjectSystemState -SettingsPath $SettingsPath
        return [pscustomobject][ordered]@{
            Ok              = $true
            Kind            = $kind
            Project         = $projectAfter
            SourcePath      = $sourcePath
            TargetPath      = $targetPath
            StateAfter      = $stateAfter
            UndoState       = $undoState
            UserMessage     = "Lifecycle $kind completed successfully."
            NextStep        = 'Refresh the project list to see the new location.'
            TechnicalDetail = "moved=$moved identityReplaced=$identityReplaced"
        }
    }
    catch {
        $err = $_
        # Best-effort rollback: reverse physical move, then restore exact original identity bytes.
        try {
            if ($moved) {
                if ($identityReplaced -and (Test-Path -LiteralPath (Join-Path $currentProjectPath 'ProjectSystem.json'))) {
                    # Restore original identity at current location before reverse move when possible.
                    $curIdentity = Join-Path $currentProjectPath 'ProjectSystem.json'
                    [IO.File]::WriteAllBytes($curIdentity, $originalIdentityBytes)
                }
                if ((Test-Path -LiteralPath $targetPath -PathType Container) -and -not (Test-Path -LiteralPath $sourcePath)) {
                    $null = Invoke-ProjectSystemSafeMoveAdapter `
                        -SourcePath $targetPath `
                        -DestPath $sourcePath `
                        -SourceParent $targetParent `
                        -DestParent $sourceParent
                }
            }

            if (Test-Path -LiteralPath $identityPathAtSource -PathType Leaf) {
                $now = [IO.File]::ReadAllBytes($identityPathAtSource)
                $same = ($now.Length -eq $originalIdentityBytes.Length)
                if ($same) {
                    for ($i = 0; $i -lt $now.Length; $i++) {
                        if ($now[$i] -ne $originalIdentityBytes[$i]) { $same = $false; break }
                    }
                }
                if (-not $same) {
                    [IO.File]::WriteAllBytes($identityPathAtSource, $originalIdentityBytes)
                }
            }
            elseif (Test-Path -LiteralPath $sourcePath -PathType Container) {
                [IO.File]::WriteAllBytes($identityPathAtSource, $originalIdentityBytes)
            }
        }
        catch {
            throw "ROLLBACK-FAILED: lifecycle metadata/move recovery could not be proved. original=$($err.Exception.Message); rollback=$($_.Exception.Message)"
        }

        throw "Lifecycle operation failed; project restored to the pre-operation location when possible. $($err.Exception.Message)"
    }
}
