function Get-ProjectSystemPreferencesPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SettingsPath
    )

    $fullSettings = [IO.Path]::GetFullPath($SettingsPath)
    $parent = Split-Path -Parent $fullSettings
    if ([string]::IsNullOrWhiteSpace($parent)) {
        throw "Cannot resolve preferences directory from settings path: $SettingsPath"
    }
    return Join-Path $parent 'preferences.json'
}

function Read-ProjectSystemPreferences {
    <#
    .SYNOPSIS
      Read local preferences beside settings.json. Never writes.
      Returns Ok, Projects (hashtable), Warning, RawPath, BlockWrites.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SettingsPath
    )

    $path = Get-ProjectSystemPreferencesPath -SettingsPath $SettingsPath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        return [pscustomobject]@{
            Ok          = $true
            Projects    = @{}
            Warning     = $null
            Path        = $path
            BlockWrites = $false
            Bytes       = $null
        }
    }

    $bytes = $null
    try {
        $bytes = [IO.File]::ReadAllBytes($path)
        $raw = [Text.Encoding]::UTF8.GetString($bytes)
        $obj = $raw | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        return [pscustomobject]@{
            Ok          = $false
            Projects    = @{}
            Warning     = "Local preferences file is damaged or unreadable and will not be overwritten: $($_.Exception.Message)"
            Path        = $path
            BlockWrites = $true
            Bytes       = $bytes
        }
    }

    if ($null -eq $obj -or $obj -is [System.Array]) {
        return [pscustomobject]@{
            Ok          = $false
            Projects    = @{}
            Warning     = 'Local preferences file must be a JSON object and will not be overwritten.'
            Path        = $path
            BlockWrites = $true
            Bytes       = $bytes
        }
    }

    $top = @($obj.PSObject.Properties.Name | Sort-Object)
    if (($top -join '|') -ne 'projects|schemaVersion') {
        return [pscustomobject]@{
            Ok          = $false
            Projects    = @{}
            Warning     = 'Local preferences file has unexpected fields and will not be overwritten.'
            Path        = $path
            BlockWrites = $true
            Bytes       = $bytes
        }
    }

    try {
        $schema = [int]$obj.schemaVersion
    }
    catch {
        return [pscustomobject]@{
            Ok          = $false
            Projects    = @{}
            Warning     = 'Local preferences schemaVersion is invalid and will not be overwritten.'
            Path        = $path
            BlockWrites = $true
            Bytes       = $bytes
        }
    }
    if ($schema -ne 1) {
        return [pscustomobject]@{
            Ok          = $false
            Projects    = @{}
            Warning     = "Local preferences uses unsupported schemaVersion $schema and will not be overwritten."
            Path        = $path
            BlockWrites = $true
            Bytes       = $bytes
        }
    }

    $projectsMap = @{}
    $projectsObj = $obj.projects
    if ($null -eq $projectsObj) {
        return [pscustomobject]@{
            Ok          = $false
            Projects    = @{}
            Warning     = 'Local preferences projects map is missing and will not be overwritten.'
            Path        = $path
            BlockWrites = $true
            Bytes       = $bytes
        }
    }

    foreach ($prop in @($projectsObj.PSObject.Properties)) {
        $key = [string]$prop.Name
        $guid = [guid]::Empty
        if (-not [guid]::TryParse($key, [ref]$guid)) {
            return [pscustomobject]@{
                Ok          = $false
                Projects    = @{}
                Warning     = "Local preferences key is not a GUID and will not be overwritten: $key"
                Path        = $path
                BlockWrites = $true
                Bytes       = $bytes
            }
        }
        $canonical = $guid.ToString('D').ToLowerInvariant()
        if ($key -cne $canonical) {
            return [pscustomobject]@{
                Ok          = $false
                Projects    = @{}
                Warning     = "Local preferences projectId keys must be lowercase canonical GUIDs: $key"
                Path        = $path
                BlockWrites = $true
                Bytes       = $bytes
            }
        }

        $entry = $prop.Value
        $entryFields = @($entry.PSObject.Properties.Name | Sort-Object)
        if (($entryFields -join '|') -ne 'isPinned|lastOpenedAt') {
            return [pscustomobject]@{
                Ok          = $false
                Projects    = @{}
                Warning     = "Local preferences entry for $canonical has unexpected fields and will not be overwritten."
                Path        = $path
                BlockWrites = $true
                Bytes       = $bytes
            }
        }

        # isPinned must be a real JSON boolean; string/number/null damage the whole store.
        $pinProp = $entry.PSObject.Properties['isPinned']
        if ($null -eq $pinProp) {
            return [pscustomobject]@{
                Ok          = $false
                Projects    = @{}
                Warning     = "Local preferences isPinned for $canonical is missing and will not be overwritten."
                Path        = $path
                BlockWrites = $true
                Bytes       = $bytes
            }
        }
        $pinVal = $pinProp.Value
        if ($null -eq $pinVal -or -not (($pinVal -is [bool]) -or ($pinVal -is [System.Boolean]))) {
            return [pscustomobject]@{
                Ok          = $false
                Projects    = @{}
                Warning     = "Local preferences isPinned for $canonical must be a JSON boolean type; string/number/null are rejected and the file will not be overwritten."
                Path        = $path
                BlockWrites = $true
                Bytes       = $bytes
            }
        }
        $isPinned = [bool]$pinVal

        $lastOpened = $null
        if ($null -ne $entry.lastOpenedAt -and "$($entry.lastOpenedAt)" -ne '') {
            try {
                $lastOpened = [datetime]::Parse(
                    [string]$entry.lastOpenedAt,
                    [Globalization.CultureInfo]::InvariantCulture,
                    [Globalization.DateTimeStyles]::RoundtripKind
                ).ToUniversalTime()
            }
            catch {
                return [pscustomobject]@{
                    Ok          = $false
                    Projects    = @{}
                    Warning     = "Local preferences lastOpenedAt for $canonical is invalid and will not be overwritten."
                    Path        = $path
                    BlockWrites = $true
                    Bytes       = $bytes
                }
            }
        }

        $projectsMap[$canonical] = [pscustomobject]@{
            IsPinned     = $isPinned
            LastOpenedAt = $lastOpened
        }
    }

    return [pscustomobject]@{
        Ok          = $true
        Projects    = $projectsMap
        Warning     = $null
        Path        = $path
        BlockWrites = $false
        Bytes       = $bytes
    }
}

function Write-ProjectSystemPreferencesAtomic {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SettingsPath,
        [Parameter(Mandatory)][hashtable]$Projects
    )

    $current = Read-ProjectSystemPreferences -SettingsPath $SettingsPath
    if ($current.BlockWrites) {
        throw "Refusing to overwrite damaged local preferences: $($current.Warning)"
    }

    $path = $current.Path
    $parent = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }

    $projectsObj = [ordered]@{}
    foreach ($key in @($Projects.Keys | Sort-Object)) {
        $canonical = ([guid]$key).ToString('D').ToLowerInvariant()
        $entry = $Projects[$key]
        $lastText = $null
        if ($null -ne $entry.LastOpenedAt) {
            $lastUtc = if ($entry.LastOpenedAt -is [datetime]) {
                ([datetime]$entry.LastOpenedAt).ToUniversalTime()
            }
            else {
                [datetime]$entry.LastOpenedAt
            }
            $lastText = $lastUtc.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
        }
        $projectsObj[$canonical] = [ordered]@{
            isPinned     = [bool]$entry.IsPinned
            lastOpenedAt = $lastText
        }
    }

    $payload = [ordered]@{
        schemaVersion = 1
        projects      = $projectsObj
    }
    $json = $payload | ConvertTo-Json -Depth 6
    if (-not $json.EndsWith("`n")) {
        $json = $json + [Environment]::NewLine
    }

    $tempName = '.projectsystem-preferences-' + [guid]::NewGuid().ToString('N') + '.tmp'
    $tempPath = Join-Path $parent $tempName
    $backupName = '.projectsystem-preferences-' + [guid]::NewGuid().ToString('N') + '.backup.tmp'
    $backupPath = Join-Path $parent $backupName
    $utf8 = [Text.UTF8Encoding]::new($false)
    $published = $false
    try {
        [IO.File]::WriteAllText($tempPath, $json, $utf8)
        $fs = [IO.File]::Open($tempPath, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try { $fs.Flush($true) } finally { $fs.Dispose() }

        if (Test-Path -LiteralPath $path -PathType Leaf) {
            [IO.File]::Replace($tempPath, $path, $backupPath, $true)
        }
        else {
            [IO.File]::Move($tempPath, $path)
        }
        $published = $true
    }
    finally {
        if ((-not $published) -and (Test-Path -LiteralPath $tempPath -PathType Leaf)) {
            $item = Get-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
            if ($null -ne $item -and $item.Name -eq $tempName) {
                Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
            }
        }
        if (Test-Path -LiteralPath $backupPath -PathType Leaf) {
            $bak = Get-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
            if ($null -ne $bak -and $bak.Name -eq $backupName) {
                Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
            }
        }
    }
}

function Merge-ProjectSystemPreferencesIntoRecords {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Records,
        [Parameter(Mandatory)]$Preferences
    )

    $warning = $Preferences.Warning
    $map = $Preferences.Projects
    $result = [System.Collections.Generic.List[object]]::new()
    foreach ($r in @($Records)) {
        $isPinned = $false
        $lastOpened = $null
        $warns = @($r.Warnings)
        if ($null -ne $warning) {
            $warns += [string]$warning
        }
        if ($null -ne $r.ProjectId -and $map.ContainsKey([string]$r.ProjectId)) {
            $pref = $map[[string]$r.ProjectId]
            $isPinned = [bool]$pref.IsPinned
            $lastOpened = $pref.LastOpenedAt
        }
        $result.Add((New-ProjectSystemProjectRecord `
                -ProjectId $r.ProjectId `
                -DisplayName $r.DisplayName `
                -PhysicalName $r.PhysicalName `
                -CreatedAt $r.CreatedAt `
                -Status $r.Status `
                -ArchiveYear $r.ArchiveYear `
                -Path $r.Path `
                -IdentityState $r.IdentityState `
                -IsMutable $r.IsMutable `
                -Warnings $warns `
                -IsPinned $isPinned `
                -LastOpenedAt $lastOpened))
    }
    return @($result.ToArray())
}

function Set-ProjectSystemProjectPreferenceInternal {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][guid]$ProjectId,
        [Parameter(Mandatory)][string]$SettingsPath,
        [Parameter()][bool]$IsPinned
    )

    $canonical = $ProjectId.ToString('D').ToLowerInvariant()
    $records = @(Get-ProjectSystemCatalogRecords -SettingsPath $SettingsPath)
    $match = @($records | Where-Object {
            -not [string]::IsNullOrWhiteSpace([string]$_.ProjectId) -and
            ([string]$_.ProjectId).Equals($canonical, [StringComparison]::Ordinal) -and
            $_.IdentityState -eq 'Registered' -and
            $_.IsMutable
        })
    if ($match.Count -ne 1) {
        throw "Cannot set preference: ProjectId $canonical is not a unique mutable Registered project in the current catalog."
    }

    $prefs = Read-ProjectSystemPreferences -SettingsPath $SettingsPath
    if ($prefs.BlockWrites) {
        throw "Refusing to overwrite damaged local preferences: $($prefs.Warning)"
    }

    $map = @{}
    foreach ($k in @($prefs.Projects.Keys)) {
        $map[$k] = $prefs.Projects[$k]
    }

    $existing = if ($map.ContainsKey($canonical)) { $map[$canonical] } else {
        [pscustomobject]@{ IsPinned = $false; LastOpenedAt = $null }
    }

    $newPinned = if ($PSBoundParameters.ContainsKey('IsPinned')) { $IsPinned } else { [bool]$existing.IsPinned }
    $map[$canonical] = [pscustomobject]@{
        IsPinned     = $newPinned
        LastOpenedAt = $existing.LastOpenedAt
    }

    Write-ProjectSystemPreferencesAtomic -SettingsPath $SettingsPath -Projects $map
    return (Get-ProjectSystemProjects -SettingsPath $SettingsPath -View All | Where-Object {
            ([string]$_.ProjectId).Equals($canonical, [StringComparison]::Ordinal)
        } | Select-Object -First 1)
}

function Set-ProjectSystemLastOpened {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SettingsPath,
        [Parameter(Mandatory)][guid]$ProjectId,
        [Parameter(Mandatory)][datetime]$OpenedAt
    )

    $canonical = $ProjectId.ToString('D').ToLowerInvariant()
    $prefs = Read-ProjectSystemPreferences -SettingsPath $SettingsPath
    if ($prefs.BlockWrites) {
        throw "Refusing to overwrite damaged local preferences: $($prefs.Warning)"
    }

    $map = @{}
    foreach ($k in @($prefs.Projects.Keys)) {
        $map[$k] = $prefs.Projects[$k]
    }
    $existing = if ($map.ContainsKey($canonical)) { $map[$canonical] } else {
        [pscustomobject]@{ IsPinned = $false; LastOpenedAt = $null }
    }
    $map[$canonical] = [pscustomobject]@{
        IsPinned     = [bool]$existing.IsPinned
        LastOpenedAt = $OpenedAt.ToUniversalTime()
    }
    Write-ProjectSystemPreferencesAtomic -SettingsPath $SettingsPath -Projects $map
}
