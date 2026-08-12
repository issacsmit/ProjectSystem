function Get-ProjectSystemCatalogSeamEntries {
    <#
    .SYNOPSIS
      Enumerate only documented direct-child seams. Never recurse arbitrary trees.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectRoot
    )

    $root = [IO.Path]::GetFullPath($ProjectRoot)
    $entries = [System.Collections.Generic.List[object]]::new()

    $active = Join-Path $root '10-Active'
    if (Test-Path -LiteralPath $active) {
        foreach ($child in @(Get-ChildItem -LiteralPath $active -Force -ErrorAction Stop)) {
            $isDir = ($child.Attributes -band [IO.FileAttributes]::Directory) -ne 0
            if (-not $isDir) { continue }
            $entries.Add([pscustomobject]@{
                    Path        = $child.FullName
                    Status      = 'Active'
                    ArchiveYear = $null
                    Seam        = 'Active'
                })
        }
    }

    $archive = Join-Path $root '90-Archive'
    if (Test-Path -LiteralPath $archive) {
        foreach ($yearDir in @(Get-ChildItem -LiteralPath $archive -Force -ErrorAction Stop)) {
            $isYearDir = ($yearDir.Attributes -band [IO.FileAttributes]::Directory) -ne 0
            if (-not $isYearDir) { continue }
            if (($yearDir.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            if ($yearDir.Name -notmatch '^\d{4}$') { continue }
            $year = [int]$yearDir.Name

            foreach ($child in @(Get-ChildItem -LiteralPath $yearDir.FullName -Force -ErrorAction Stop)) {
                $isDir = ($child.Attributes -band [IO.FileAttributes]::Directory) -ne 0
                if (-not $isDir) { continue }

                if ($child.Name -match '^桌面归档-\d{4}-\d{2}-\d{2}$') {
                    if (($child.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                    foreach ($nested in @(Get-ChildItem -LiteralPath $child.FullName -Force -ErrorAction SilentlyContinue)) {
                        $nestedIsDir = ($nested.Attributes -band [IO.FileAttributes]::Directory) -ne 0
                        if (-not $nestedIsDir) { continue }
                        $entries.Add([pscustomobject]@{
                                Path        = $nested.FullName
                                Status      = 'Archive'
                                ArchiveYear = $year
                                Seam        = 'DesktopArchiveContainer'
                            })
                    }
                    continue
                }

                $entries.Add([pscustomobject]@{
                        Path        = $child.FullName
                        Status      = 'Archive'
                        ArchiveYear = $year
                        Seam        = 'ArchiveYear'
                    })
            }
        }
    }

    return @($entries.ToArray())
}

function Set-ProjectSystemDuplicateIdMarks {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Collections.Generic.List[object]]$Records
    )

    $idGroups = @($Records | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.ProjectId) } |
            Group-Object -Property ProjectId)
    $dupIds = @($idGroups | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
    if (@($dupIds).Count -eq 0) {
        return
    }

    $dupSet = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($id in $dupIds) { [void]$dupSet.Add([string]$id) }

    for ($i = 0; $i -lt $Records.Count; $i++) {
        $r = $Records[$i]
        if ([string]::IsNullOrWhiteSpace([string]$r.ProjectId)) { continue }
        if (-not $dupSet.Contains([string]$r.ProjectId)) { continue }
        if ($r.IdentityState -eq 'DuplicateId') { continue }

        $warn = @($r.Warnings) + @("Duplicate projectId detected across the catalog: $($r.ProjectId).")
        $Records[$i] = New-ProjectSystemProjectRecord `
            -ProjectId $r.ProjectId `
            -DisplayName $r.DisplayName `
            -PhysicalName $r.PhysicalName `
            -CreatedAt $r.CreatedAt `
            -Status $r.Status `
            -ArchiveYear $r.ArchiveYear `
            -Path $r.Path `
            -IdentityState 'DuplicateId' `
            -IsMutable $false `
            -Warnings $warn `
            -IsPinned $r.IsPinned `
            -LastOpenedAt $r.LastOpenedAt
    }
}

function Get-ProjectSystemCatalogRecords {
    <#
    .SYNOPSIS
      Build all ProjectRecords from bounded seams, then mark global duplicate IDs.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SettingsPath
    )

    $state = Get-ProjectSystemState -SettingsPath $SettingsPath
    if (-not $state.Ok -or $state.Mode -ne 'Ready') {
        throw "ProjectSystem is not Ready: $($state.UserMessage)"
    }
    $layout = Test-ProjectSystemV1Layout -RootPath $state.ProjectRoot
    if (-not $layout.Ok) {
        throw "V1 layout is unsafe: $(@($layout.Problems) -join ' | ')"
    }

    $records = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in @(Get-ProjectSystemCatalogSeamEntries -ProjectRoot $state.ProjectRoot)) {
        $read = Read-ProjectSystemIdentity -ProjectPath $entry.Path
        $rec = ConvertTo-ProjectSystemProjectRecordFromIdentity `
            -ReadResult $read `
            -Status $entry.Status `
            -ArchiveYear $entry.ArchiveYear
        $records.Add($rec)
    }

    Set-ProjectSystemDuplicateIdMarks -Records $records
    return @($records.ToArray())
}

function Select-ProjectSystemCatalogRecords {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Records,
        [ValidateSet('Active', 'Archive', 'All')][string]$View = 'All',
        [AllowNull()][Nullable[int]]$ArchiveYear = $null,
        [AllowEmptyString()][string]$Query = ''
    )

    $filtered = @($Records)
    if ($View -eq 'Active') {
        $filtered = @($filtered | Where-Object { $_.Status -eq 'Active' })
    }
    elseif ($View -eq 'Archive') {
        $filtered = @($filtered | Where-Object { $_.Status -eq 'Archive' })
    }

    if ($null -ne $ArchiveYear) {
        $filtered = @($filtered | Where-Object {
                $_.Status -eq 'Archive' -and $null -ne $_.ArchiveYear -and [int]$_.ArchiveYear -eq [int]$ArchiveYear
            })
    }

    $q = if ($null -eq $Query) { '' } else { $Query.Trim() }
    $ordinalIgnore = [StringComparer]::OrdinalIgnoreCase
    $ordinal = [StringComparer]::Ordinal
    $hasQuery = -not [string]::IsNullOrWhiteSpace($q)

    if ($hasQuery) {
        # Match contract: culture-invariant ignore-case (Unicode NFC/NFD, not ordinal code units).
        $cmp = [StringComparison]::InvariantCultureIgnoreCase
        $filtered = @($filtered | Where-Object {
                $dn = [string]$_.DisplayName
                $pn = [string]$_.PhysicalName
                ($dn.IndexOf($q, $cmp) -ge 0) -or ($pn.IndexOf($q, $cmp) -ge 0)
            })
    }

    # Deterministic total order after search rank: Active before Archive; within
    # Active, pinned before unpinned; then ordinal-ignore-case names and ordinal path.
    # Archived records intentionally ignore a retained pin preference so archive
    # browsing remains a stable name-sorted view. Restoring the record makes the
    # preference effective again because its Status becomes Active.
    $arr = [object[]]@($filtered)
    if ($arr.Length -gt 1) {
        $comparison = [Comparison[object]] {
            param($a, $b)
            if ($hasQuery) {
                $rank = {
                    param($rec)
                    $dn = [string]$rec.DisplayName
                    if ($dn.Equals($q, [StringComparison]::InvariantCultureIgnoreCase)) { return 0 }
                    if ($dn.StartsWith($q, [StringComparison]::InvariantCultureIgnoreCase)) { return 1 }
                    return 2
                }
                $ra = & $rank $a
                $rb = & $rank $b
                if ($ra -lt $rb) { return -1 }
                if ($ra -gt $rb) { return 1 }
            }
            $sa = if ($a.Status -eq 'Active') { 0 } else { 1 }
            $sb = if ($b.Status -eq 'Active') { 0 } else { 1 }
            if ($sa -lt $sb) { return -1 }
            if ($sa -gt $sb) { return 1 }
            if ($sa -eq 0) {
                $pa = if ([bool]$a.IsPinned) { 0 } else { 1 }
                $pb = if ([bool]$b.IsPinned) { 0 } else { 1 }
                if ($pa -lt $pb) { return -1 }
                if ($pa -gt $pb) { return 1 }
            }
            $c = $ordinalIgnore.Compare([string]$a.DisplayName, [string]$b.DisplayName)
            if ($c -ne 0) { return $c }
            $c = $ordinalIgnore.Compare([string]$a.PhysicalName, [string]$b.PhysicalName)
            if ($c -ne 0) { return $c }
            return $ordinal.Compare([string]$a.Path, [string]$b.Path)
        }
        [Array]::Sort($arr, $comparison)
    }

    return @($arr)
}

function Test-ProjectSystemCatalogSeamPath {
    <#
    .SYNOPSIS
      Resolve whether a path is a direct ordinary project folder on a documented seam.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [Parameter(Mandatory)][string]$Path
    )

    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    $entries = @(Get-ProjectSystemCatalogSeamEntries -ProjectRoot $ProjectRoot)
    $hit = @($entries | Where-Object {
            $_.Path.TrimEnd('\', '/').Equals($full, [StringComparison]::OrdinalIgnoreCase)
        })
    if ($hit.Count -ne 1) {
        return [pscustomobject]@{
            Ok      = $false
            Entry   = $null
            Message = 'Path is not a unique documented catalog seam project folder.'
        }
    }
    return [pscustomobject]@{
        Ok      = $true
        Entry   = $hit[0]
        Message = ''
    }
}

function Get-ProjectSystemRegistrationPreviewInternal {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$SettingsPath,
        [datetime]$CreatedAt = [datetime]::UtcNow,
        [AllowNull()][object]$ProjectId = $null
    )

    $state = Get-ProjectSystemState -SettingsPath $SettingsPath
    if (-not $state.Ok -or $state.Mode -ne 'Ready') {
        return [pscustomobject][ordered]@{
            Ok                 = $false
            Path               = $Path
            DisplayName        = ''
            ProposedCreatedAt  = $null
            ProposedProjectId  = $null
            FilesToCreate      = @()
            Blockers           = @("ProjectSystem is not Ready: $($state.UserMessage)")
        }
    }

    $fullPath = $null
    try {
        $fullPath = [IO.Path]::GetFullPath($Path)
        $item = Get-Item -LiteralPath $fullPath -Force -ErrorAction Stop
    }
    catch {
        return [pscustomobject][ordered]@{
            Ok                 = $false
            Path               = $Path
            DisplayName        = ''
            ProposedCreatedAt  = $null
            ProposedProjectId  = $null
            FilesToCreate      = @()
            Blockers           = @("Path cannot be inspected: $($_.Exception.Message)")
        }
    }

    $blockers = [System.Collections.Generic.List[string]]::new()
    if ($item -isnot [IO.DirectoryInfo] -and (($item.Attributes -band [IO.FileAttributes]::Directory) -eq 0)) {
        $blockers.Add('Path is not a directory.')
    }
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        $blockers.Add('Reparse-point project folders cannot be registered in V1.')
    }

    $seam = Test-ProjectSystemCatalogSeamPath -ProjectRoot $state.ProjectRoot -Path $fullPath
    if (-not $seam.Ok) {
        $blockers.Add($seam.Message)
    }

    $identityFile = Join-Path $fullPath 'ProjectSystem.json'
    if (Test-Path -LiteralPath $identityFile -PathType Leaf) {
        $blockers.Add('ProjectSystem.json already exists; registration refuses overwrite.')
    }

    $nameInfo = Get-ProjectSystemPhysicalNameInfo -PhysicalName $item.Name
    $displayName = if ($nameInfo.HasDatePrefix) {
        [string]$nameInfo.DerivedDisplayName
    }
    else {
        [string]$item.Name
    }
    $nameCheck = Test-ProjectSystemDisplayName -Name $displayName
    if (-not $nameCheck.Ok) {
        $blockers.Add("Derived display name is invalid: $($nameCheck.Message)")
    }
    else {
        $displayName = $nameCheck.Name
    }

    # Name collision: another registered record with same display under same status/year?
    # Plan: name collision rejects — interpret as another folder already uses same physical name (impossible if path unique)
    # or same displayName already Registered in catalog.
    if ($blockers.Count -eq 0) {
        $existing = @(Get-ProjectSystemCatalogRecords -SettingsPath $SettingsPath)
        $sameDisplay = @($existing | Where-Object {
                $_.IdentityState -eq 'Registered' -and
                ([string]$_.DisplayName).Equals($displayName, [StringComparison]::OrdinalIgnoreCase) -and
                -not ([string]$_.Path).TrimEnd('\', '/').Equals($fullPath.TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)
            })
        if (@($sameDisplay).Count -gt 0) {
            $blockers.Add("A registered project already uses display name '$displayName'.")
        }
    }

    $createdUtc = if ($CreatedAt.Kind -eq [DateTimeKind]::Unspecified) {
        [datetime]::SpecifyKind($CreatedAt, [DateTimeKind]::Utc)
    }
    else {
        $CreatedAt.ToUniversalTime()
    }

    $proposedId = [guid]::NewGuid()
    if ($null -ne $ProjectId -and "$ProjectId" -ne '') {
        try {
            $proposedId = [guid]$ProjectId
        }
        catch {
            $blockers.Add("Proposed ProjectId is not a valid GUID: $ProjectId")
        }
    }

    $canonicalProposed = $proposedId.ToString('D').ToLowerInvariant()
    # Reject any proposed ID already present anywhere in the current catalog (any IdentityState).
    if ($blockers.Count -eq 0) {
        $existingForId = @(Get-ProjectSystemCatalogRecords -SettingsPath $SettingsPath)
        $idHits = @($existingForId | Where-Object {
                -not [string]::IsNullOrWhiteSpace([string]$_.ProjectId) -and
                ([string]$_.ProjectId).Equals($canonicalProposed, [StringComparison]::Ordinal) -and
                -not ([string]$_.Path).TrimEnd('\', '/').Equals($fullPath.TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)
            })
        if (@($idHits).Count -gt 0) {
            $blockers.Add("Proposed ProjectId is already present in the catalog (duplicate ProjectId refused): $canonicalProposed")
        }
    }

    if ($blockers.Count -gt 0) {
        return [pscustomobject][ordered]@{
            Ok                 = $false
            Path               = $fullPath
            DisplayName        = $displayName
            ProposedCreatedAt  = $createdUtc
            ProposedProjectId  = $canonicalProposed
            FilesToCreate      = @()
            Blockers           = $blockers.ToArray()
        }
    }

    return [pscustomobject][ordered]@{
        Ok                 = $true
        Path               = $fullPath
        DisplayName        = $displayName
        ProposedCreatedAt  = $createdUtc
        ProposedProjectId  = $canonicalProposed
        FilesToCreate      = @((Join-Path $fullPath 'ProjectSystem.json'))
        Blockers           = @()
    }
}

function Get-ProjectSystemRegistrationMutexName {
    param([Parameter(Mandatory)][string]$ProjectRoot)

    $full = [IO.Path]::GetFullPath($ProjectRoot).TrimEnd('\', '/').ToLowerInvariant()
    $sha = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($full))
    $hex = [BitConverter]::ToString($sha).Replace('-', '').Substring(0, 32)
    return "Local\ProjectSystem.V1.Register.$hex"
}

function Invoke-ProjectSystemRegistrationInternal {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$SettingsPath,
        [Parameter(Mandatory)][guid]$ProjectId,
        [Parameter(Mandatory)][datetime]$CreatedAt,
        [switch]$Confirmed
    )

    if (-not $Confirmed) {
        throw 'Invoke-ProjectSystemRegistration requires -Confirmed; preview first with Get-ProjectSystemRegistrationPreview.'
    }

    $canonicalId = $ProjectId.ToString('D').ToLowerInvariant()
    $createdUtc = if ($CreatedAt.Kind -eq [DateTimeKind]::Unspecified) {
        [datetime]::SpecifyKind($CreatedAt, [DateTimeKind]::Utc)
    }
    else {
        $CreatedAt.ToUniversalTime()
    }

    $state = Get-ProjectSystemState -SettingsPath $SettingsPath
    if (-not $state.Ok -or $state.Mode -ne 'Ready') {
        throw "ProjectSystem is not Ready: $($state.UserMessage)"
    }

    $mutexName = Get-ProjectSystemRegistrationMutexName -ProjectRoot $state.ProjectRoot
    $mutex = $null
    $createdNew = $false
    $acquired = $false
    try {
        $mutex = [System.Threading.Mutex]::new($false, $mutexName, [ref]$createdNew)
        try {
            $acquired = $mutex.WaitOne(15000)
        }
        catch [System.Threading.AbandonedMutexException] {
            # Abandoned mutex counts as acquired for the new owner.
            $acquired = $true
        }
        if (-not $acquired) {
            throw 'Registration timed out waiting for the project-root registration lock; no identity was written.'
        }

        # Final gate under lock: re-preview (includes duplicate ProjectId check) then publish.
        $preview = Get-ProjectSystemRegistrationPreviewInternal `
            -Path $Path `
            -SettingsPath $SettingsPath `
            -CreatedAt $createdUtc `
            -ProjectId $ProjectId

        if (-not $preview.Ok) {
            throw "Registration blocked: $(@($preview.Blockers) -join ' | ')"
        }

        $previewId = [string]$preview.ProposedProjectId
        if (-not $previewId.Equals($canonicalId, [StringComparison]::Ordinal)) {
            throw "Registration refused: ProposedProjectId changed between preview and confirm ($previewId vs $canonicalId)."
        }

        $previewCreated = [datetime]$preview.ProposedCreatedAt
        if ($previewCreated.ToUniversalTime().Ticks -ne $createdUtc.ToUniversalTime().Ticks) {
            throw 'Registration refused: ProposedCreatedAt changed between preview and confirm.'
        }

        # Explicit pre-write duplicate recheck (shared condition with preview).
        $existing = @(Get-ProjectSystemCatalogRecords -SettingsPath $SettingsPath)
        $idHits = @($existing | Where-Object {
                -not [string]::IsNullOrWhiteSpace([string]$_.ProjectId) -and
                ([string]$_.ProjectId).Equals($canonicalId, [StringComparison]::Ordinal) -and
                -not ([string]$_.Path).TrimEnd('\', '/').Equals([IO.Path]::GetFullPath($preview.Path).TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)
            })
        if (@($idHits).Count -gt 0) {
            throw "Registration refused: ProjectId already present in catalog (duplicate ProjectId, zero write): $canonicalId"
        }

        $null = Write-ProjectSystemIdentityAtomic `
            -ProjectPath $preview.Path `
            -ProjectId ([guid]$canonicalId) `
            -DisplayName $preview.DisplayName `
            -CreatedAt $createdUtc

        $records = @(Get-ProjectSystemCatalogRecords -SettingsPath $SettingsPath)
        $match = @($records | Where-Object {
                $_.Path.TrimEnd('\', '/').Equals([IO.Path]::GetFullPath($preview.Path).TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)
            })
        if ($match.Count -ne 1) {
            throw 'Registration write succeeded but catalog re-read could not resolve the project uniquely.'
        }
        if ($match[0].IdentityState -ne 'Registered' -or -not $match[0].IsMutable) {
            throw "Registration did not produce a mutable Registered record: $($match[0].IdentityState)"
        }
        return $match[0]
    }
    finally {
        if ($acquired -and $null -ne $mutex) {
            try { $mutex.ReleaseMutex() } catch { }
        }
        if ($null -ne $mutex) {
            $mutex.Dispose()
        }
    }
}
