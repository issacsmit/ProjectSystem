function Read-ProjectSystemSettings {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SettingsPath
    )

    $fullSettingsPath = [IO.Path]::GetFullPath($SettingsPath)
    $raw = Get-Content -LiteralPath $fullSettingsPath -Raw -ErrorAction Stop
    try {
        $settings = $raw | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "Invalid settings JSON: $($_.Exception.Message)"
    }

    if ($null -eq $settings) {
        throw 'Settings JSON must contain an object.'
    }

    $expectedPropertyNames = @('schemaVersion', 'projectRoot', 'configuredAt')
    $actualPropertyNames = @($settings.PSObject.Properties.Name)
    if ($actualPropertyNames.Count -ne $expectedPropertyNames.Count) {
        throw 'Settings JSON must contain exactly the V1 fields: schemaVersion, projectRoot, configuredAt.'
    }
    foreach ($expectedPropertyName in $expectedPropertyNames) {
        if (-not ($actualPropertyNames -ccontains $expectedPropertyName)) {
            throw 'Settings JSON must contain exactly the V1 fields: schemaVersion, projectRoot, configuredAt.'
        }
    }

    $schemaVersionProperty = $settings.PSObject.Properties['schemaVersion']
    if ($null -eq $schemaVersionProperty) {
        throw 'Settings JSON must contain a schemaVersion property.'
    }
    $schemaVersion = $schemaVersionProperty.Value
    if (($schemaVersion -isnot [int]) -and ($schemaVersion -isnot [long])) {
        throw 'Settings JSON schemaVersion must be the numeric value 1.'
    }
    if ($schemaVersion -ne 1) {
        throw "Unsupported schemaVersion '$schemaVersion'. This version supports schemaVersion 1 only."
    }

    $projectRootProperty = $settings.PSObject.Properties['projectRoot']
    if ($null -eq $projectRootProperty -or $projectRootProperty.Value -isnot [string]) {
        throw 'Settings JSON must contain a projectRoot string.'
    }
    $projectRoot = [string]$projectRootProperty.Value
    if ([string]::IsNullOrWhiteSpace($projectRoot)) {
        throw 'Settings JSON projectRoot must be nonempty.'
    }
    if (-not [IO.Path]::IsPathRooted($projectRoot)) {
        throw 'Settings JSON projectRoot must be a rooted path.'
    }
    try {
        $fullProjectRoot = [IO.Path]::GetFullPath($projectRoot)
    }
    catch {
        throw "Settings JSON projectRoot could not be normalized: $($_.Exception.Message)"
    }

    $configuredAtProperty = $settings.PSObject.Properties['configuredAt']
    if ($null -eq $configuredAtProperty) {
        throw 'Settings JSON must contain a configuredAt value.'
    }
    $configuredAt = $configuredAtProperty.Value
    if (($configuredAt -is [string] -and [string]::IsNullOrWhiteSpace($configuredAt)) -or (($configuredAt -isnot [string]) -and ($configuredAt -isnot [datetime]))) {
        throw 'Settings JSON configuredAt must be a nonempty timestamp string.'
    }

    return [pscustomobject][ordered]@{
        SchemaVersion = $schemaVersion
        ProjectRoot   = $fullProjectRoot
        ConfiguredAt  = $configuredAt
    }
}

function Write-ProjectSystemSettingsAtomic {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SettingsPath,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ProjectRoot
    )

    $fullSettingsPath = [IO.Path]::GetFullPath($SettingsPath)
    $payload = [ordered]@{
        schemaVersion = 1
        projectRoot   = [IO.Path]::GetFullPath($ProjectRoot)
        configuredAt  = [DateTime]::UtcNow.ToString('o')
    }
    $tmp = "$fullSettingsPath.$([guid]::NewGuid().ToString('N')).tmp"
    $replacementBackup = "$fullSettingsPath.$([guid]::NewGuid().ToString('N')).backup.tmp"
    $published = $false

    try {
        $json = $payload | ConvertTo-Json -Depth 4 -ErrorAction Stop
        [IO.File]::WriteAllText($tmp, $json, [Text.UTF8Encoding]::new($false))

        $flushHandle = [IO.File]::Open($tmp, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try {
            $flushHandle.Flush($true)
        }
        finally {
            $flushHandle.Dispose()
        }

        if (Test-Path -LiteralPath $fullSettingsPath -ErrorAction Stop) {
            [IO.File]::Replace($tmp, $fullSettingsPath, $replacementBackup, $true)
        }
        else {
            [IO.File]::Move($tmp, $fullSettingsPath)
        }
        $published = $true
    }
    finally {
        if ((-not $published) -and (Test-Path -LiteralPath $tmp -PathType Leaf)) {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath $replacementBackup -PathType Leaf) {
            Remove-Item -LiteralPath $replacementBackup -Force -ErrorAction SilentlyContinue
        }
    }
}
