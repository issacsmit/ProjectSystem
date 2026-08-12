# Optional verifier hook for injected new-identity-write failure.
if (-not (Get-Variable -Name ProjectSystemIdentityRepairWriteOverride -Scope Script -ErrorAction SilentlyContinue)) {
    $script:ProjectSystemIdentityRepairWriteOverride = $null
}

function Get-ProjectSystemIdentityRepairPreviewInternal {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SettingsPath,
        [Parameter(Mandatory)][guid]$ProjectId,
        [Parameter()]
        [ValidateSet('RecreateIdentity', 'SelectDuplicateOriginal', 'RepairMetadataFromPhysicalName', 'RenamePhysicalFolder')]
        [string]$RepairKind = 'RecreateIdentity'
    )

    $state = Get-ProjectSystemState -SettingsPath $SettingsPath
    $blocking = [System.Collections.Generic.List[string]]::new()
    if (-not $state.Ok -or $state.Mode -ne 'Ready') {
        $blocking.Add("ProjectSystem is not Ready: $($state.UserMessage)")
        return [pscustomobject][ordered]@{
            RepairKind      = $RepairKind
            Project         = $null
            CanProceed      = $false
            BlockingReasons = @($blocking.ToArray())
            Changes         = @()
            Precondition    = $null
            UserMessage     = 'Identity repair is unavailable.'
        }
    }

    $canonical = $ProjectId.ToString('D').ToLowerInvariant()
    $all = @(Get-ProjectSystemProjects -SettingsPath $SettingsPath -View All)
    $hits = @($all | Where-Object {
            -not [string]::IsNullOrWhiteSpace([string]$_.ProjectId) -and
            ([string]$_.ProjectId).Equals($canonical, [StringComparison]::OrdinalIgnoreCase)
        })

    # FutureSchema (and some edge states) drop ProjectId from catalog records; recover via raw JSON projectId.
    if ($hits.Count -eq 0) {
        $rawHits = [System.Collections.Generic.List[object]]::new()
        foreach ($rec in $all) {
            $idFile = Join-Path ([IO.Path]::GetFullPath($rec.Path)) 'ProjectSystem.json'
            if (-not (Test-Path -LiteralPath $idFile -PathType Leaf)) { continue }
            try {
                $rawObj = (Get-Content -LiteralPath $idFile -Raw -Encoding utf8) | ConvertFrom-Json -ErrorAction Stop
                $rawId = [string]$rawObj.projectId
                if (-not [string]::IsNullOrWhiteSpace($rawId) -and $rawId.Equals($canonical, [StringComparison]::OrdinalIgnoreCase)) {
                    $rawHits.Add($rec)
                }
            }
            catch {
                # Damaged JSON cannot contribute a raw id match.
            }
        }
        $hits = @($rawHits.ToArray())
    }

    $record = $null
    if ($hits.Count -eq 1) {
        $record = $hits[0]
    }
    elseif ($hits.Count -gt 1) {
        if ($RepairKind -eq 'SelectDuplicateOriginal') {
            $sorted = @($hits | Sort-Object { [string]$_.Path })
            $record = $sorted[0]
        }
        else {
            $blocking.Add("ProjectId $canonical matches $($hits.Count) catalog records; use SelectDuplicateOriginal or repair a unique path.")
        }
    }
    else {
        # Not found by id — for RecreateIdentity, allow unique Damaged/Unregistered candidate.
        if ($RepairKind -eq 'RecreateIdentity') {
            $candidates = @($all | Where-Object {
                    $_.IdentityState -in @('Damaged', 'Unregistered') -and
                    (Test-Path -LiteralPath $_.Path -PathType Container)
                })
            if ($candidates.Count -eq 1) {
                $record = $candidates[0]
            }
            elseif ($candidates.Count -eq 0) {
                $blocking.Add("No catalog project found for ProjectId $canonical and no unique damaged/unregistered candidate.")
            }
            else {
                $blocking.Add("ProjectId $canonical not found; multiple damaged/unregistered candidates prevent safe RecreateIdentity.")
            }
        }
        else {
            $blocking.Add("No catalog project found for ProjectId $canonical.")
        }
    }

    if ($null -eq $record) {
        return [pscustomobject][ordered]@{
            RepairKind      = $RepairKind
            Project         = $null
            CanProceed      = $false
            BlockingReasons = @($blocking.ToArray())
            Changes         = @()
            Precondition    = $null
            UserMessage     = 'Identity repair target not found.'
        }
    }

    $path = [IO.Path]::GetFullPath($record.Path)
    $identityPath = Join-Path $path 'ProjectSystem.json'
    $brokenPath = Join-Path $path 'ProjectSystem.broken.json'

    switch ($RepairKind) {
        'RecreateIdentity' {
            if ($record.IdentityState -eq 'FutureSchema') {
                $blocking.Add('Future schema identity is open-only; structural repair is blocked. Open the folder and upgrade with a newer ProjectSystem.')
            }
            elseif ($record.IdentityState -eq 'ReparsePoint') {
                $blocking.Add('Reparse-point projects cannot receive identity repair.')
            }
            elseif ($record.IdentityState -eq 'Registered' -and [bool]$record.IsMutable) {
                $blocking.Add('Registered mutable projects do not need RecreateIdentity.')
            }
            else {
                # Allowed for Damaged, Unregistered, NameMismatch, DuplicateId (selected).
            }
        }
        'SelectDuplicateOriginal' {
            if ($record.IdentityState -ne 'DuplicateId' -and $hits.Count -le 1) {
                $blocking.Add('SelectDuplicateOriginal requires a duplicate ProjectId situation.')
            }
        }
        'RepairMetadataFromPhysicalName' {
            if ($record.IdentityState -ne 'NameMismatch') {
                $blocking.Add('RepairMetadataFromPhysicalName requires NameMismatch state.')
            }
            else {
                $nameInfo = Get-ProjectSystemPhysicalNameInfo -PhysicalName $record.PhysicalName
                if (-not $nameInfo.HasDatePrefix) {
                    $blocking.Add('Physical name has no date prefix; cannot derive displayName.')
                }
            }
        }
        'RenamePhysicalFolder' {
            if ($record.IdentityState -ne 'NameMismatch') {
                $blocking.Add('RenamePhysicalFolder requires NameMismatch state; use normal Rename lifecycle for Registered projects.')
            }
        }
    }

    # Capture current identity bytes hash when file exists (may be damaged).
    $currentHash = $null
    $currentBytes = $null
    if (Test-Path -LiteralPath $identityPath -PathType Leaf) {
        $currentBytes = [IO.File]::ReadAllBytes($identityPath)
        $currentHash = Get-ProjectSystemContentHashBytes -Bytes $currentBytes
    }

    $canProceed = ($blocking.Count -eq 0)
    $changes = @()
    if ($canProceed) {
        switch ($RepairKind) {
            'RecreateIdentity' {
                $changes = @(
                    "Backup current ProjectSystem.json to ProjectSystem.broken.json (at most one)"
                    "Write new V1 identity with projectId=$canonical"
                )
            }
            'SelectDuplicateOriginal' {
                $changes = @(
                    "Treat path as original for projectId=${canonical} path=$path"
                    'No automatic deletion of other duplicates'
                )
            }
            'RepairMetadataFromPhysicalName' {
                $nameInfo = Get-ProjectSystemPhysicalNameInfo -PhysicalName $record.PhysicalName
                $changes = @(
                    "Set displayName from physical name: $($nameInfo.DerivedDisplayName)"
                )
            }
            'RenamePhysicalFolder' {
                $changes = @(
                    'Delegate to normal Rename lifecycle to match identity displayName'
                )
            }
        }
    }

    $precondition = $null
    if ($canProceed) {
        $token = Get-ProjectSystemContentHashText -Text (
            @(
                $canonical
                $RepairKind
                $path
                [string]$currentHash
                [string]$record.IdentityState
                [guid]::NewGuid().ToString('N')
            ) -join '|'
        )
        $precondition = [pscustomobject][ordered]@{
            ProjectId     = $canonical
            RepairKind    = $RepairKind
            Path          = $path
            IdentityState = [string]$record.IdentityState
            IdentityHash  = $currentHash
            PreviewToken  = $token
        }
    }

    return [pscustomobject][ordered]@{
        RepairKind      = $RepairKind
        Project         = $record
        CanProceed      = $canProceed
        BlockingReasons = @($blocking.ToArray())
        Changes         = @($changes)
        Precondition    = $precondition
        UserMessage     = if ($canProceed) { "Repair preview ready: $RepairKind" } else { 'Repair is blocked.' }
    }
}

function Invoke-ProjectSystemIdentityRepairInternal {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SettingsPath,
        [Parameter(Mandatory)]$Preview,
        [switch]$Confirmed
    )

    if (-not $Confirmed) {
        throw 'Identity repair requires -Confirmed. No files were changed.'
    }
    if ($null -eq $Preview -or $null -eq $Preview.Precondition) {
        throw 'Identity repair preview is missing a precondition.'
    }
    if (-not [bool]$Preview.CanProceed) {
        throw "Identity repair cannot proceed: $(@($Preview.BlockingReasons) -join ' | ')"
    }

    $kind = [string]$Preview.Precondition.RepairKind
    $projectId = [guid]$Preview.Precondition.ProjectId
    $path = [IO.Path]::GetFullPath([string]$Preview.Precondition.Path)

    # Revalidate with a fresh preview.
    $fresh = Get-ProjectSystemIdentityRepairPreviewInternal `
        -SettingsPath $SettingsPath `
        -ProjectId $projectId `
        -RepairKind $kind
    if (-not $fresh.CanProceed) {
        throw "Identity repair revalidation failed: $(@($fresh.BlockingReasons) -join ' | ')"
    }
    if (-not [string]$fresh.Precondition.Path.Equals($path, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Identity repair preview is stale: path changed.'
    }
    if ([string]$fresh.Precondition.IdentityHash -ne [string]$Preview.Precondition.IdentityHash) {
        throw 'Identity repair preview is stale: identity bytes changed.'
    }

    $identityPath = Join-Path $path 'ProjectSystem.json'
    $brokenPath = Join-Path $path 'ProjectSystem.broken.json'

    switch ($kind) {
        'RenamePhysicalFolder' {
            # Delegate to normal rename lifecycle using identity displayName.
            $read = Read-ProjectSystemIdentity -ProjectPath $path
            if ($null -eq $read.Identity) {
                throw 'RenamePhysicalFolder requires parseable identity with displayName.'
            }
            $renamePreview = Get-ProjectSystemOperationPreviewInternal `
                -SettingsPath $SettingsPath `
                -ProjectId $projectId `
                -Kind Rename `
                -DisplayName ([string]$read.Identity.DisplayName)
            # NameMismatch is not mutable — rename preview will block. For NameMismatch, compute move manually:
            # Physical folder should become yyyy-MM-{displayName} from identity.
            $nameInfo = Get-ProjectSystemPhysicalNameInfo -PhysicalName (Split-Path -Leaf $path)
            $display = [string]$read.Identity.DisplayName
            $newPhysical = if ($nameInfo.HasDatePrefix) {
                '{0:D4}-{1:D2}-{2}' -f [int]$nameInfo.Year, [int]$nameInfo.Month, $display
            }
            else {
                $display
            }
            $parent = Split-Path -Parent $path
            $target = Join-Path $parent $newPhysical
            if (Test-Path -LiteralPath $target) {
                throw "RenamePhysicalFolder target exists: $target"
            }
            $null = Invoke-ProjectSystemSafeMoveAdapter `
                -SourcePath $path `
                -DestPath $target `
                -SourceParent $parent `
                -DestParent $parent
            $path = $target
        }
        'RepairMetadataFromPhysicalName' {
            $nameInfo = Get-ProjectSystemPhysicalNameInfo -PhysicalName (Split-Path -Leaf $path)
            if (-not $nameInfo.HasDatePrefix) {
                throw 'Cannot repair metadata without date-prefixed physical name.'
            }
            $read = Read-ProjectSystemIdentity -ProjectPath $path
            if ($null -eq $read.Identity) {
                throw 'RepairMetadataFromPhysicalName requires parseable identity.'
            }
            $null = Write-ProjectSystemIdentityReplaceAtomic `
                -ProjectPath $path `
                -ProjectId ([guid]$read.Identity.ProjectId) `
                -DisplayName ([string]$nameInfo.DerivedDisplayName) `
                -CreatedAt ([datetime]$read.Identity.CreatedAt)
        }
        'SelectDuplicateOriginal' {
            # No disk mutation for V1: selection is recorded only as a successful re-read of the chosen path.
            # Other duplicates remain visible as DuplicateId until user repairs them individually.
        }
        'RecreateIdentity' {
            # 1) Capture current damaged/missing identity bytes to a unique temp backup in the same directory.
            # 2) Atomically replace the sole ProjectSystem.broken.json with that backup when current exists.
            # 3) Write new identity. On any failure, retain current ProjectSystem.json.

            $createdUtc = [datetime]::UtcNow
            $displayFallback = {
                $leaf = Split-Path -Leaf $path
                $ni = Get-ProjectSystemPhysicalNameInfo -PhysicalName $leaf
                if ($ni.HasDatePrefix) { return [string]$ni.DerivedDisplayName }
                return $leaf
            }
            $displayName = & $displayFallback
            $nameCheck = Test-ProjectSystemDisplayName -Name $displayName
            if (-not $nameCheck.Ok) {
                $displayName = 'Recovered Project'
            }
            else {
                $displayName = $nameCheck.Name
            }

            $currentExists = Test-Path -LiteralPath $identityPath -PathType Leaf
            $tempBackupName = '.projectsystem-broken-' + [guid]::NewGuid().ToString('N') + '.tmp'
            $tempBackupPath = Join-Path $path $tempBackupName
            $ownedTemp = $false

            try {
                if ($currentExists) {
                    [IO.File]::Copy($identityPath, $tempBackupPath, $true)
                    $ownedTemp = $true
                    # Atomically replace sole broken backup with the temp file content via Replace/Move.
                    if (Test-Path -LiteralPath $brokenPath -PathType Leaf) {
                        $brokenBak = Join-Path $path ('.projectsystem-broken-swap-' + [guid]::NewGuid().ToString('N') + '.bak')
                        try {
                            [IO.File]::Replace($tempBackupPath, $brokenPath, $brokenBak, $true)
                            $ownedTemp = $false
                        }
                        finally {
                            if (Test-Path -LiteralPath $brokenBak -PathType Leaf) {
                                Remove-Item -LiteralPath $brokenBak -Force -ErrorAction SilentlyContinue
                            }
                        }
                    }
                    else {
                        [IO.File]::Move($tempBackupPath, $brokenPath)
                        $ownedTemp = $false
                    }
                }

                if ($null -ne $script:ProjectSystemIdentityRepairWriteOverride) {
                    & $script:ProjectSystemIdentityRepairWriteOverride $path $projectId $displayName $createdUtc
                }
                else {
                    # Remove damaged identity only AFTER broken backup is in place (or there was no current file).
                    # Use replace path: write new identity to temp then replace/move onto ProjectSystem.json.
                    if ($currentExists) {
                        # Replace in place via Write-ProjectSystemIdentityReplaceAtomic needs valid Registered intermediate — damaged may not parse.
                        # Manual atomic replace of arbitrary bytes:
                        $payload = [ordered]@{
                            schemaVersion = 1
                            projectId     = $projectId.ToString('D').ToLowerInvariant()
                            displayName   = $displayName
                            createdAt     = $createdUtc.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
                        }
                        $json = ($payload | ConvertTo-Json -Depth 3 -Compress:$false)
                        if (-not $json.EndsWith("`n")) { $json = $json + [Environment]::NewLine }
                        $tmpName = '.projectsystem-identity-recreate-' + [guid]::NewGuid().ToString('N') + '.tmp'
                        $tmpPath = Join-Path $path $tmpName
                        $bakName = '.projectsystem-identity-recreate-' + [guid]::NewGuid().ToString('N') + '.bak'
                        $bakPath = Join-Path $path $bakName
                        $published = $false
                        try {
                            [IO.File]::WriteAllText($tmpPath, $json, [Text.UTF8Encoding]::new($false))
                            $fs = [IO.File]::Open($tmpPath, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
                            try { $fs.Flush($true) } finally { $fs.Dispose() }
                            [IO.File]::Replace($tmpPath, $identityPath, $bakPath, $true)
                            $published = $true
                        }
                        finally {
                            if ((-not $published) -and (Test-Path -LiteralPath $tmpPath -PathType Leaf)) {
                                Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
                            }
                            if (Test-Path -LiteralPath $bakPath -PathType Leaf) {
                                Remove-Item -LiteralPath $bakPath -Force -ErrorAction SilentlyContinue
                            }
                        }
                    }
                    else {
                        $null = Write-ProjectSystemIdentityAtomic `
                            -ProjectPath $path `
                            -ProjectId $projectId `
                            -DisplayName $displayName `
                            -CreatedAt $createdUtc
                    }
                }

                # Prove at most one broken backup and valid identity.
                $brokenCount = @(Get-ChildItem -LiteralPath $path -Filter 'ProjectSystem.broken.json' -Force -ErrorAction SilentlyContinue).Count
                if ($brokenCount -gt 1) {
                    throw 'More than one ProjectSystem.broken.json is present after repair.'
                }
                $read = Read-ProjectSystemIdentity -ProjectPath $path
                if ($read.State -ne 'Registered') {
                    throw "RecreateIdentity verification failed: state=$($read.State)"
                }
            }
            catch {
                # Retain current damaged ProjectSystem.json (Replace failure should leave original).
                # Clean only owned temp backup if still present.
                if ($ownedTemp -and (Test-Path -LiteralPath $tempBackupPath -PathType Leaf)) {
                    Remove-Item -LiteralPath $tempBackupPath -Force -ErrorAction SilentlyContinue
                }
                throw
            }
            finally {
                if ($ownedTemp -and (Test-Path -LiteralPath $tempBackupPath -PathType Leaf)) {
                    Remove-Item -LiteralPath $tempBackupPath -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    $records = @(Get-ProjectSystemProjects -SettingsPath $SettingsPath -View All)
    $match = @($records | Where-Object {
            [IO.Path]::GetFullPath($_.Path).TrimEnd('\', '/').Equals($path.TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)
        })
    if ($match.Count -ne 1) {
        # Fall back to ProjectId
        $match = @($records | Where-Object {
                -not [string]::IsNullOrWhiteSpace([string]$_.ProjectId) -and
                ([string]$_.ProjectId).Equals($projectId.ToString('D'), [StringComparison]::OrdinalIgnoreCase)
            })
    }
    if ($match.Count -lt 1) {
        throw 'Identity repair completed but project could not be re-read from catalog.'
    }

    return [pscustomobject][ordered]@{
        Ok              = $true
        RepairKind      = $kind
        Project         = $match[0]
        UserMessage     = "Identity repair $kind completed."
        NextStep        = 'Refresh the project list.'
        TechnicalDetail = "path=$path"
    }
}