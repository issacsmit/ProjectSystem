function New-ProjectSystemProjectRecord {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$ProjectId = $null,
        [AllowNull()][AllowEmptyString()][string]$DisplayName = '',
        [Parameter(Mandatory)][string]$PhysicalName,
        [AllowNull()][object]$CreatedAt = $null,
        [Parameter(Mandatory)][ValidateSet('Active', 'Archive')][string]$Status,
        [AllowNull()][object]$ArchiveYear = $null,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]
        [ValidateSet('Registered', 'Unregistered', 'Damaged', 'FutureSchema', 'NameMismatch', 'DuplicateId', 'ReparsePoint')]
        [string]$IdentityState,
        [Parameter(Mandatory)][bool]$IsMutable,
        [object[]]$Warnings = @(),
        [bool]$IsPinned = $false,
        [AllowNull()][object]$LastOpenedAt = $null
    )

    return [pscustomobject][ordered]@{
        ProjectId     = $ProjectId
        DisplayName   = $DisplayName
        PhysicalName  = $PhysicalName
        CreatedAt     = $CreatedAt
        Status        = $Status
        ArchiveYear   = $ArchiveYear
        Path          = [IO.Path]::GetFullPath($Path)
        IdentityState = $IdentityState
        IsMutable     = $IsMutable
        Warnings      = @($Warnings | ForEach-Object { [string]$_ })
        IsPinned      = [bool]$IsPinned
        LastOpenedAt  = $LastOpenedAt
    }
}

function Read-ProjectSystemIdentity {
    <#
    .SYNOPSIS
      Read and classify ProjectSystem.json under a project directory. Never writes.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectPath
    )

    $fullPath = [IO.Path]::GetFullPath($ProjectPath)
    $item = Get-Item -LiteralPath $fullPath -Force -ErrorAction Stop
    if ($item -isnot [IO.DirectoryInfo]) {
        throw "Project path is not a directory: $ProjectPath"
    }

    $physicalName = $item.Name
    $nameInfo = Get-ProjectSystemPhysicalNameInfo -PhysicalName $physicalName

    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        return [pscustomobject]@{
            State      = 'ReparsePoint'
            Identity   = $null
            Warnings   = @('Project directory is a reparse point (junction/symlink not allowed for identity operations).')
            Path       = $fullPath
            PhysicalName = $physicalName
            NameInfo   = $nameInfo
        }
    }

    $identityPath = Join-Path $fullPath 'ProjectSystem.json'
    if (-not (Test-Path -LiteralPath $identityPath -PathType Leaf)) {
        $displayFallback = if ($nameInfo.HasDatePrefix) { [string]$nameInfo.DerivedDisplayName } else { $physicalName }
        return [pscustomobject]@{
            State        = 'Unregistered'
            Identity     = $null
            Warnings     = @('Project identity file ProjectSystem.json is missing; project is unregistered.')
            Path         = $fullPath
            PhysicalName = $physicalName
            NameInfo     = $nameInfo
            DisplayName  = $displayFallback
        }
    }

    try {
        $raw = [IO.File]::ReadAllText($identityPath, [Text.UTF8Encoding]::new($false, $true))
        $obj = $raw | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        return [pscustomobject]@{
            State        = 'Damaged'
            Identity     = $null
            Warnings     = @("Project identity JSON is damaged or unreadable: $($_.Exception.Message)")
            Path         = $fullPath
            PhysicalName = $physicalName
            NameInfo     = $nameInfo
            DisplayName  = if ($nameInfo.HasDatePrefix) { [string]$nameInfo.DerivedDisplayName } else { $physicalName }
        }
    }

    if ($null -eq $obj -or $obj -is [System.Array]) {
        return [pscustomobject]@{
            State        = 'Damaged'
            Identity     = $null
            Warnings     = @('Project identity JSON must be a single object.')
            Path         = $fullPath
            PhysicalName = $physicalName
            NameInfo     = $nameInfo
            DisplayName  = if ($nameInfo.HasDatePrefix) { [string]$nameInfo.DerivedDisplayName } else { $physicalName }
        }
    }

    $props = @($obj.PSObject.Properties.Name)
    $expected = @('schemaVersion', 'projectId', 'displayName', 'createdAt')
    $sortedProps = @($props | Sort-Object)
    $sortedExpected = @($expected | Sort-Object)
    if (($sortedProps -join '|') -ne ($sortedExpected -join '|')) {
        return [pscustomobject]@{
            State        = 'Damaged'
            Identity     = $null
            Warnings     = @('Project identity JSON must contain exactly schemaVersion, projectId, displayName, createdAt.')
            Path         = $fullPath
            PhysicalName = $physicalName
            NameInfo     = $nameInfo
            DisplayName  = if ($nameInfo.HasDatePrefix) { [string]$nameInfo.DerivedDisplayName } else { $physicalName }
        }
    }

    $schemaRaw = $obj.schemaVersion
    $schemaInt = $null
    try {
        $schemaInt = [int]$schemaRaw
    }
    catch {
        return [pscustomobject]@{
            State        = 'Damaged'
            Identity     = $null
            Warnings     = @('Project identity schemaVersion is not an integer.')
            Path         = $fullPath
            PhysicalName = $physicalName
            NameInfo     = $nameInfo
            DisplayName  = if ($nameInfo.HasDatePrefix) { [string]$nameInfo.DerivedDisplayName } else { $physicalName }
        }
    }
    if ($schemaInt -ne 1) {
        if ($schemaInt -gt 1) {
            return [pscustomobject]@{
                State        = 'FutureSchema'
                Identity     = $null
                Warnings     = @("Project identity uses future schemaVersion $schemaInt; V1 only supports schemaVersion 1.")
                Path         = $fullPath
                PhysicalName = $physicalName
                NameInfo     = $nameInfo
                DisplayName  = if ($nameInfo.HasDatePrefix) { [string]$nameInfo.DerivedDisplayName } else { $physicalName }
            }
        }
        return [pscustomobject]@{
            State        = 'Damaged'
            Identity     = $null
            Warnings     = @("Project identity schemaVersion $schemaInt is not supported.")
            Path         = $fullPath
            PhysicalName = $physicalName
            NameInfo     = $nameInfo
            DisplayName  = if ($nameInfo.HasDatePrefix) { [string]$nameInfo.DerivedDisplayName } else { $physicalName }
        }
    }

    $projectIdRaw = [string]$obj.projectId
    $guid = [guid]::Empty
    if (-not [guid]::TryParse($projectIdRaw, [ref]$guid)) {
        return [pscustomobject]@{
            State        = 'Damaged'
            Identity     = $null
            Warnings     = @('Project identity projectId is not a valid GUID.')
            Path         = $fullPath
            PhysicalName = $physicalName
            NameInfo     = $nameInfo
            DisplayName  = if ($nameInfo.HasDatePrefix) { [string]$nameInfo.DerivedDisplayName } else { $physicalName }
        }
    }
    $canonicalId = $guid.ToString('D').ToLowerInvariant()
    if ($projectIdRaw -cne $canonicalId) {
        return [pscustomobject]@{
            State        = 'Damaged'
            Identity     = $null
            Warnings     = @('Project identity projectId must be a lowercase canonical GUID string.')
            Path         = $fullPath
            PhysicalName = $physicalName
            NameInfo     = $nameInfo
            DisplayName  = if ($nameInfo.HasDatePrefix) { [string]$nameInfo.DerivedDisplayName } else { $physicalName }
        }
    }

    $displayCheck = Test-ProjectSystemDisplayName -Name ([string]$obj.displayName)
    if (-not $displayCheck.Ok) {
        return [pscustomobject]@{
            State        = 'Damaged'
            Identity     = $null
            Warnings     = @("Project identity displayName is invalid: $($displayCheck.Message)")
            Path         = $fullPath
            PhysicalName = $physicalName
            NameInfo     = $nameInfo
            DisplayName  = if ($nameInfo.HasDatePrefix) { [string]$nameInfo.DerivedDisplayName } else { $physicalName }
        }
    }
    $displayName = $displayCheck.Name

    $createdRaw = [string]$obj.createdAt
    $createdAt = $null
    try {
        $createdAt = [datetime]::Parse(
            $createdRaw,
            [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::RoundtripKind
        )
        if ($createdAt.Kind -eq [DateTimeKind]::Unspecified) {
            $createdAt = [datetime]::SpecifyKind($createdAt, [DateTimeKind]::Utc)
        }
        else {
            $createdAt = $createdAt.ToUniversalTime()
        }
    }
    catch {
        return [pscustomobject]@{
            State        = 'Damaged'
            Identity     = $null
            Warnings     = @("Project identity createdAt is not a parseable UTC timestamp: $($_.Exception.Message)")
            Path         = $fullPath
            PhysicalName = $physicalName
            NameInfo     = $nameInfo
            DisplayName  = $displayName
        }
    }

    if ($nameInfo.HasDatePrefix) {
        $derived = [string]$nameInfo.DerivedDisplayName
        if (-not $derived.Equals($displayName, [StringComparison]::Ordinal)) {
            return [pscustomobject]@{
                State        = 'NameMismatch'
                Identity     = [pscustomobject]@{
                    SchemaVersion = 1
                    ProjectId     = $canonicalId
                    DisplayName   = $displayName
                    CreatedAt     = $createdAt
                }
                Warnings     = @("Identity displayName '$displayName' does not match physical name display portion '$derived' (name mismatch).")
                Path         = $fullPath
                PhysicalName = $physicalName
                NameInfo     = $nameInfo
                DisplayName  = $displayName
            }
        }
    }

    return [pscustomobject]@{
        State        = 'Registered'
        Identity     = [pscustomobject]@{
            SchemaVersion = 1
            ProjectId     = $canonicalId
            DisplayName   = $displayName
            CreatedAt     = $createdAt
        }
        Warnings     = @()
        Path         = $fullPath
        PhysicalName = $physicalName
        NameInfo     = $nameInfo
        DisplayName  = $displayName
    }
}

# Optional module-scoped TOCTOU hook for verifier only. Production leaves this $null.
if (-not (Get-Variable -Name ProjectSystemIdentityPrePublishHook -Scope Script -ErrorAction SilentlyContinue)) {
    $script:ProjectSystemIdentityPrePublishHook = $null
}

function Write-ProjectSystemIdentityAtomic {
    <#
    .SYNOPSIS
      Atomically write ProjectSystem.json with exact four fields. Fail closed; clean only owned temp.
      Never replaces an existing ProjectSystem.json (no File.Replace).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectPath,
        [Parameter(Mandatory)][guid]$ProjectId,
        [Parameter(Mandatory)][string]$DisplayName,
        [Parameter(Mandatory)][datetime]$CreatedAt
    )

    $nameCheck = Test-ProjectSystemDisplayName -Name $DisplayName
    if (-not $nameCheck.Ok) {
        throw "Cannot write identity: $($nameCheck.Message)"
    }

    $fullPath = [IO.Path]::GetFullPath($ProjectPath)
    $item = Get-Item -LiteralPath $fullPath -Force -ErrorAction Stop
    if ($item -isnot [IO.DirectoryInfo]) {
        throw "Project path is not a directory: $ProjectPath"
    }
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Cannot write identity into a reparse-point project directory: $fullPath"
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
    # Ensure trailing newline consistency
    if (-not $json.EndsWith("`n")) {
        $json = $json + [Environment]::NewLine
    }

    $target = Join-Path $fullPath 'ProjectSystem.json'
    # Fail closed: never overwrite an existing identity (registration race / second write).
    if (Test-Path -LiteralPath $target -PathType Leaf) {
        throw "ProjectSystem.json already exists and will not be overwritten: $target"
    }

    $tempName = ".projectsystem-identity-" + [guid]::NewGuid().ToString('N') + ".tmp"
    $tempPath = Join-Path $fullPath $tempName
    $utf8 = [Text.UTF8Encoding]::new($false)
    $published = $false

    try {
        [IO.File]::WriteAllText($tempPath, $json, $utf8)
        $fs = [IO.File]::Open($tempPath, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try {
            $fs.Flush($true)
        }
        finally {
            $fs.Dispose()
        }

        # Optional verifier TOCTOU seam: plant a foreign identity between temp write and publish.
        # Production leaves this $null. Must not be used to skip the no-replace gate.
        if ($null -ne $script:ProjectSystemIdentityPrePublishHook) {
            & $script:ProjectSystemIdentityPrePublishHook $target
        }

        # Re-check immediately before no-replace publish (TOCTOU).
        if (Test-Path -LiteralPath $target -PathType Leaf) {
            throw "ProjectSystem.json appeared before publish and will not be overwritten: $target"
        }

        # File.Move fails if destination already exists — never File.Replace.
        [IO.File]::Move($tempPath, $target)
        $published = $true
    }
    finally {
        if ((-not $published) -and (Test-Path -LiteralPath $tempPath -PathType Leaf)) {
            $tempItem = Get-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
            if ($null -ne $tempItem -and $tempItem.Name -eq $tempName -and $tempItem.DirectoryName -eq $fullPath) {
                Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
            }
        }
    }

    # Re-read to prove write
    $read = Read-ProjectSystemIdentity -ProjectPath $fullPath
    if ($read.State -ne 'Registered') {
        throw "Identity write verification failed: state=$($read.State) warnings=$(@($read.Warnings) -join ' | ')"
    }
    return $read
}

function ConvertTo-ProjectSystemProjectRecordFromIdentity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$ReadResult,
        [Parameter(Mandatory)][ValidateSet('Active', 'Archive')][string]$Status,
        [AllowNull()][object]$ArchiveYear = $null
    )

    $state = [string]$ReadResult.State
    $isMutable = ($state -eq 'Registered')
    $projectId = $null
    $createdAt = $null
    $displayName = if ($ReadResult.PSObject.Properties['DisplayName']) {
        [string]$ReadResult.DisplayName
    }
    elseif ($ReadResult.NameInfo.HasDatePrefix) {
        [string]$ReadResult.NameInfo.DerivedDisplayName
    }
    else {
        [string]$ReadResult.PhysicalName
    }

    if ($null -ne $ReadResult.Identity) {
        $projectId = [string]$ReadResult.Identity.ProjectId
        $createdAt = $ReadResult.Identity.CreatedAt
        $displayName = [string]$ReadResult.Identity.DisplayName
    }

    return New-ProjectSystemProjectRecord `
        -ProjectId $projectId `
        -DisplayName $displayName `
        -PhysicalName $ReadResult.PhysicalName `
        -CreatedAt $createdAt `
        -Status $Status `
        -ArchiveYear $ArchiveYear `
        -Path $ReadResult.Path `
        -IdentityState $state `
        -IsMutable $isMutable `
        -Warnings @($ReadResult.Warnings) `
        -IsPinned $false `
        -LastOpenedAt $null
}

function Get-ProjectSystemActiveProjectRecords {
    <#
    .SYNOPSIS
      Task 1 enumerator: classify direct ordinary children of 10-Active.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SettingsPath
    )

    $state = Get-ProjectSystemState -SettingsPath $SettingsPath
    if (-not $state.Ok -or $state.Mode -ne 'Ready') {
        throw "ProjectSystem is not Ready: $($state.UserMessage)"
    }

    $active = Join-Path $state.ProjectRoot '10-Active'
    $layout = Test-ProjectSystemV1Layout -RootPath $state.ProjectRoot
    if (-not $layout.Ok) {
        throw "V1 layout is unsafe: $(@($layout.Problems) -join ' | ')"
    }

    $records = [System.Collections.Generic.List[object]]::new()
    $children = @(Get-ChildItem -LiteralPath $active -Force -ErrorAction Stop)
    foreach ($child in $children) {
        if ($child -isnot [IO.DirectoryInfo] -and -not ($child.Attributes -band [IO.FileAttributes]::Directory)) {
            continue
        }
        # Include reparse directories (DirectoryAttribute + ReparsePoint) for classification.
        $isDir = ($child.Attributes -band [IO.FileAttributes]::Directory) -ne 0
        if (-not $isDir) {
            continue
        }

        $read = Read-ProjectSystemIdentity -ProjectPath $child.FullName
        $rec = ConvertTo-ProjectSystemProjectRecordFromIdentity -ReadResult $read -Status 'Active' -ArchiveYear $null
        $records.Add($rec)
    }

    # Global duplicate-ID marking among non-null ProjectIds.
    $idGroups = $records | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.ProjectId) } |
        Group-Object -Property ProjectId
    $dupIds = @($idGroups | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
    if ($dupIds.Count -gt 0) {
        $dupSet = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($id in $dupIds) { [void]$dupSet.Add($id) }

        for ($i = 0; $i -lt $records.Count; $i++) {
            $r = $records[$i]
            if (-not [string]::IsNullOrWhiteSpace([string]$r.ProjectId) -and $dupSet.Contains([string]$r.ProjectId)) {
                $warn = @($r.Warnings) + @("Duplicate projectId detected across the catalog: $($r.ProjectId).")
                $records[$i] = New-ProjectSystemProjectRecord `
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
    }

    return @($records.ToArray())
}
