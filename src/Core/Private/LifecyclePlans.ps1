function Get-ProjectSystemContentHashBytes {
    [CmdletBinding()]
    param([Parameter(Mandatory)][byte[]]$Bytes)

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant()
    }
    finally {
        $sha.Dispose()
    }
}

function Get-ProjectSystemContentHashText {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
    return Get-ProjectSystemContentHashBytes -Bytes $bytes
}

function Get-ProjectSystemIdentityBytesAndHash {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ProjectPath)

    $identityPath = Join-Path ([IO.Path]::GetFullPath($ProjectPath)) 'ProjectSystem.json'
    if (-not (Test-Path -LiteralPath $identityPath -PathType Leaf)) {
        throw "Project identity file is missing: $identityPath"
    }
    $bytes = [IO.File]::ReadAllBytes($identityPath)
    return [pscustomobject]@{
        Path = $identityPath
        Bytes = $bytes
        Hash  = (Get-ProjectSystemContentHashBytes -Bytes $bytes)
    }
}

function Get-ProjectSystemManifestHash {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ProjectPath)

    $manifest = Get-ProjectFileManifest -ProjectRoot $ProjectPath
    $payload = (@($manifest.Signatures) -join "`n") + "`nFC=$($manifest.FileCount);BC=$($manifest.ByteCount)"
    return Get-ProjectSystemContentHashText -Text $payload
}

function Resolve-ProjectSystemCatalogRecordById {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SettingsPath,
        [Parameter(Mandatory)][guid]$ProjectId
    )

    $canonical = $ProjectId.ToString('D').ToLowerInvariant()
    $all = @(Get-ProjectSystemProjects -SettingsPath $SettingsPath -View All)
    $hits = @($all | Where-Object {
            -not [string]::IsNullOrWhiteSpace([string]$_.ProjectId) -and
            ([string]$_.ProjectId).Equals($canonical, [StringComparison]::OrdinalIgnoreCase)
        })
    if ($hits.Count -eq 0) {
        return [pscustomobject]@{ Ok = $false; Record = $null; Message = "No catalog project found for ProjectId $canonical." }
    }
    if ($hits.Count -gt 1) {
        return [pscustomobject]@{ Ok = $false; Record = $null; Message = "ProjectId $canonical is not unique in the catalog ($($hits.Count) matches)." }
    }
    return [pscustomobject]@{ Ok = $true; Record = $hits[0]; Message = '' }
}

function Get-ProjectSystemRenamePhysicalName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$CurrentPhysicalName,
        [Parameter(Mandatory)][string]$NewDisplayName
    )

    $nameInfo = Get-ProjectSystemPhysicalNameInfo -PhysicalName $CurrentPhysicalName
    if ($nameInfo.HasDatePrefix) {
        return ('{0:D4}-{1:D2}-{2}' -f [int]$nameInfo.Year, [int]$nameInfo.Month, $NewDisplayName)
    }
    # Without a date prefix, keep the physical folder name; only identity displayName changes.
    return $CurrentPhysicalName
}

function Get-ProjectSystemLifecycleDestination {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [Parameter(Mandatory)]$Record,
        [Parameter(Mandatory)][ValidateSet('Rename', 'Archive', 'Restore')][string]$Kind,
        [AllowNull()][AllowEmptyString()][string]$DisplayName = $null,
        [AllowNull()][Nullable[int]]$ArchiveYear = $null
    )

    $root = [IO.Path]::GetFullPath($ProjectRoot)
    $sourcePath = [IO.Path]::GetFullPath($Record.Path)
    $sourceParent = [IO.Path]::GetDirectoryName($sourcePath)
    $physicalName = [string]$Record.PhysicalName

    switch ($Kind) {
        'Rename' {
            $nameCheck = Test-ProjectSystemDisplayName -Name $DisplayName
            if (-not $nameCheck.Ok) {
                throw "Invalid rename display name: $($nameCheck.Message)"
            }
            $newPhysical = Get-ProjectSystemRenamePhysicalName -CurrentPhysicalName $physicalName -NewDisplayName $nameCheck.Name
            $targetPath = Join-Path $sourceParent $newPhysical
            $targetParent = $sourceParent
            return [pscustomobject]@{
                SourcePath     = $sourcePath
                SourceParent   = $sourceParent
                TargetPath     = [IO.Path]::GetFullPath($targetPath)
                TargetParent   = [IO.Path]::GetFullPath($targetParent)
                NewDisplayName = $nameCheck.Name
                NewPhysicalName = $newPhysical
                NeedsMove      = -not $sourcePath.Equals([IO.Path]::GetFullPath($targetPath), [StringComparison]::OrdinalIgnoreCase)
                NeedsIdentity  = $true
            }
        }
        'Archive' {
            if ([string]$Record.Status -ne 'Active') {
                throw 'Only Active projects can be archived.'
            }
            $year = if ($null -ne $ArchiveYear) { [int]$ArchiveYear } else { [datetime]::UtcNow.Year }
            if ($year -lt 1970 -or $year -gt 2100) {
                throw "Archive year out of allowed range: $year"
            }
            $yearDir = Join-Path (Join-Path $root '90-Archive') ('{0:D4}' -f $year)
            $targetPath = Join-Path $yearDir $physicalName
            return [pscustomobject]@{
                SourcePath      = $sourcePath
                SourceParent    = $sourceParent
                TargetPath      = [IO.Path]::GetFullPath($targetPath)
                TargetParent    = [IO.Path]::GetFullPath($yearDir)
                NewDisplayName  = [string]$Record.DisplayName
                NewPhysicalName = $physicalName
                NeedsMove       = $true
                NeedsIdentity   = $false
                ArchiveYear     = $year
            }
        }
        'Restore' {
            if ([string]$Record.Status -ne 'Archive') {
                throw 'Only Archive projects can be restored.'
            }
            $active = Join-Path $root '10-Active'
            $targetPath = Join-Path $active $physicalName
            return [pscustomobject]@{
                SourcePath      = $sourcePath
                SourceParent    = $sourceParent
                TargetPath      = [IO.Path]::GetFullPath($targetPath)
                TargetParent    = [IO.Path]::GetFullPath($active)
                NewDisplayName  = [string]$Record.DisplayName
                NewPhysicalName = $physicalName
                NeedsMove       = $true
                NeedsIdentity   = $false
            }
        }
    }
}

function New-ProjectSystemOperationPrecondition {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][guid]$ProjectId,
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$TargetPath,
        [Parameter(Mandatory)][string]$IdentityHash,
        [Parameter(Mandatory)][string]$ManifestHash,
        [Parameter(Mandatory)][string]$IdentityState,
        [Parameter(Mandatory)][string]$Kind,
        [AllowNull()][object]$DisplayName = $null,
        [AllowNull()][object]$ArchiveYear = $null
    )

    $tokenSeed = @(
        $ProjectId.ToString('D').ToLowerInvariant()
        $Kind
        [IO.Path]::GetFullPath($SourcePath)
        [IO.Path]::GetFullPath($TargetPath)
        $IdentityHash
        $ManifestHash
        $IdentityState
        [string]$DisplayName
        [string]$ArchiveYear
        [guid]::NewGuid().ToString('N')
    ) -join '|'
    $token = Get-ProjectSystemContentHashText -Text $tokenSeed

    return [pscustomobject][ordered]@{
        ProjectId      = $ProjectId.ToString('D').ToLowerInvariant()
        Kind           = $Kind
        SourcePath     = [IO.Path]::GetFullPath($SourcePath)
        TargetPath     = [IO.Path]::GetFullPath($TargetPath)
        IdentityHash   = $IdentityHash
        ManifestHash   = $ManifestHash
        IdentityState  = $IdentityState
        DisplayName    = $DisplayName
        ArchiveYear    = $ArchiveYear
        PreviewToken   = $token
    }
}

function Get-ProjectSystemOperationPreviewInternal {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SettingsPath,
        [Parameter(Mandatory)][guid]$ProjectId,
        [Parameter(Mandatory)][ValidateSet('Rename', 'Archive', 'Restore')][string]$Kind,
        [AllowNull()][AllowEmptyString()][string]$DisplayName = $null,
        [AllowNull()][Nullable[int]]$ArchiveYear = $null
    )

    $state = Get-ProjectSystemState -SettingsPath $SettingsPath
    $blocking = [System.Collections.Generic.List[string]]::new()
    if (-not $state.Ok -or $state.Mode -ne 'Ready') {
        $blocking.Add("ProjectSystem is not Ready: $($state.UserMessage)")
        return [pscustomobject][ordered]@{
            Kind             = $Kind
            Project          = $null
            SourcePath       = $null
            TargetPath       = $null
            Changes          = @()
            ReparseSummary   = $null
            CanProceed       = $false
            BlockingReasons  = @($blocking.ToArray())
            Precondition     = $null
        }
    }

    $resolved = Resolve-ProjectSystemCatalogRecordById -SettingsPath $SettingsPath -ProjectId $ProjectId
    if (-not $resolved.Ok) {
        $blocking.Add($resolved.Message)
        return [pscustomobject][ordered]@{
            Kind             = $Kind
            Project          = $null
            SourcePath       = $null
            TargetPath       = $null
            Changes          = @()
            ReparseSummary   = $null
            CanProceed       = $false
            BlockingReasons  = @($blocking.ToArray())
            Precondition     = $null
        }
    }

    $record = $resolved.Record
    if (-not [bool]$record.IsMutable -or [string]$record.IdentityState -ne 'Registered') {
        $blocking.Add("Project is not mutable Registered (IdentityState=$($record.IdentityState), IsMutable=$($record.IsMutable)).")
    }
    if (@($record.Warnings).Count -gt 0) {
        foreach ($w in @($record.Warnings)) {
            $blocking.Add("Catalog warning blocks lifecycle: $w")
        }
    }

    $dest = $null
    try {
        $dest = Get-ProjectSystemLifecycleDestination `
            -ProjectRoot $state.ProjectRoot `
            -Record $record `
            -Kind $Kind `
            -DisplayName $DisplayName `
            -ArchiveYear $ArchiveYear
    }
    catch {
        $blocking.Add($_.Exception.Message)
    }

    $reparseSummary = $null
    $identityHash = $null
    $manifestHash = $null
    if ($null -ne $dest) {
        try {
            $identityInfo = Get-ProjectSystemIdentityBytesAndHash -ProjectPath $dest.SourcePath
            $identityHash = $identityInfo.Hash
            $manifestHash = Get-ProjectSystemManifestHash -ProjectPath $dest.SourcePath
            $inventory = @(Get-ProjectReparseInventory -ProjectRoot $dest.SourcePath)
            $reparseSummary = [pscustomobject]@{
                Count = $inventory.Count
                Types = @($inventory | ForEach-Object { [string]$_.LinkType } | Sort-Object -Unique)
            }
        }
        catch {
            $blocking.Add("Failed to inventory project for lifecycle preview: $($_.Exception.Message)")
        }

        $sourceFull = [IO.Path]::GetFullPath($dest.SourcePath)
        $targetFull = [IO.Path]::GetFullPath($dest.TargetPath)
        if ($dest.NeedsMove) {
            if (Test-Path -LiteralPath $targetFull) {
                $blocking.Add("Target already exists and will not be overwritten: $targetFull")
            }
            $targetParent = [IO.Path]::GetFullPath($dest.TargetParent)
            if (-not (Test-Path -LiteralPath $targetParent -PathType Container)) {
                if ($Kind -eq 'Archive') {
                    # Year directory may be created at invoke time; still reject if parent archive root missing.
                    $archiveRoot = Join-Path ([IO.Path]::GetFullPath($state.ProjectRoot)) '90-Archive'
                    if (-not (Test-Path -LiteralPath $archiveRoot -PathType Container)) {
                        $blocking.Add("Archive root is missing: $archiveRoot")
                    }
                }
                else {
                    $blocking.Add("Target parent directory is missing: $targetParent")
                }
            }
            if ($sourceFull.Equals($targetFull, [StringComparison]::OrdinalIgnoreCase)) {
                $blocking.Add('Source and target paths are identical; nothing to move.')
            }
        }
        elseif ($Kind -eq 'Rename') {
            # Identity-only rename still requires a real display name change.
            if ([string]$record.DisplayName -eq [string]$dest.NewDisplayName) {
                $blocking.Add('Rename display name is unchanged.')
            }
        }
    }

    $canProceed = ($blocking.Count -eq 0 -and $null -ne $dest -and $null -ne $identityHash -and $null -ne $manifestHash)
    $changes = @()
    if ($null -ne $dest) {
        switch ($Kind) {
            'Rename' {
                $changes = @(
                    "DisplayName: $($record.DisplayName) -> $($dest.NewDisplayName)"
                    "PhysicalName: $($record.PhysicalName) -> $($dest.NewPhysicalName)"
                    "Path: $($dest.SourcePath) -> $($dest.TargetPath)"
                )
            }
            'Archive' {
                $changes = @(
                    "Status: Active -> Archive"
                    "Path: $($dest.SourcePath) -> $($dest.TargetPath)"
                    "ArchiveYear: $($dest.ArchiveYear)"
                )
            }
            'Restore' {
                $changes = @(
                    "Status: Archive -> Active"
                    "Path: $($dest.SourcePath) -> $($dest.TargetPath)"
                )
            }
        }
    }

    $precondition = $null
    if ($canProceed) {
        $precondition = New-ProjectSystemOperationPrecondition `
            -ProjectId ([guid]$record.ProjectId) `
            -SourcePath $dest.SourcePath `
            -TargetPath $dest.TargetPath `
            -IdentityHash $identityHash `
            -ManifestHash $manifestHash `
            -IdentityState ([string]$record.IdentityState) `
            -Kind $Kind `
            -DisplayName $(if ($Kind -eq 'Rename') { $dest.NewDisplayName } else { $null }) `
            -ArchiveYear $(if ($Kind -eq 'Archive') { $dest.ArchiveYear } else { $null })
    }

    return [pscustomobject][ordered]@{
        Kind            = $Kind
        Project         = $record
        SourcePath      = if ($null -ne $dest) { $dest.SourcePath } else { [string]$record.Path }
        TargetPath      = if ($null -ne $dest) { $dest.TargetPath } else { $null }
        Changes         = @($changes)
        ReparseSummary  = $reparseSummary
        CanProceed      = $canProceed
        BlockingReasons = @($blocking.ToArray())
        Precondition    = $precondition
        Destination     = $dest
    }
}
