function Get-ProjectSystemProjects {
    <#
    .SYNOPSIS
      Return classified ProjectRecord objects from the bounded V1 catalog, with local preferences projected.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SettingsPath,

        [ValidateSet('Active', 'Archive', 'All')]
        [string]$View = 'Active',

        [AllowNull()]
        [Nullable[int]]$ArchiveYear = $null,

        [AllowEmptyString()]
        [string]$Query = ''
    )

    $all = @(Get-ProjectSystemCatalogRecords -SettingsPath $SettingsPath)
    $prefs = Read-ProjectSystemPreferences -SettingsPath $SettingsPath
    $merged = @(Merge-ProjectSystemPreferencesIntoRecords -Records $all -Preferences $prefs)
    return @(Select-ProjectSystemCatalogRecords -Records $merged -View $View -ArchiveYear $ArchiveYear -Query $Query)
}

function New-ProjectSystemProject {
    <#
    .SYNOPSIS
      Create a minimal Registered project under 10-Active with atomic same-level staging.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SettingsPath,
        [Parameter(Mandatory)][string]$DisplayName,
        [datetime]$CreatedAt = [datetime]::UtcNow
    )

    return New-ProjectSystemProjectInternal -SettingsPath $SettingsPath -DisplayName $DisplayName -CreatedAt $CreatedAt
}

function Get-ProjectSystemRegistrationPreview {
    <#
    .SYNOPSIS
      Preview registration of an ordinary unregistered project folder. Zero writes.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SettingsPath,
        [datetime]$CreatedAt = [datetime]::UtcNow,
        [Parameter()][guid]$ProjectId
    )

    $idArg = $null
    if ($PSBoundParameters.ContainsKey('ProjectId')) {
        $idArg = $ProjectId
    }
    return Get-ProjectSystemRegistrationPreviewInternal `
        -Path $Path `
        -SettingsPath $SettingsPath `
        -CreatedAt $CreatedAt `
        -ProjectId $idArg
}

function Invoke-ProjectSystemRegistration {
    <#
    .SYNOPSIS
      Confirm registration: write ProjectSystem.json atomically using preview values.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SettingsPath,
        [Parameter(Mandatory)][guid]$ProjectId,
        [Parameter(Mandatory)][datetime]$CreatedAt,
        [switch]$Confirmed
    )

    return Invoke-ProjectSystemRegistrationInternal `
        -Path $Path `
        -SettingsPath $SettingsPath `
        -ProjectId $ProjectId `
        -CreatedAt $CreatedAt `
        -Confirmed:$Confirmed
}

function Set-ProjectSystemProjectPreference {
    <#
    .SYNOPSIS
      Set local-only preference fields (pin) for a unique Registered ProjectId.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][guid]$ProjectId,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SettingsPath,
        [Parameter()][bool]$IsPinned
    )

    $params = @{
        ProjectId    = $ProjectId
        SettingsPath = $SettingsPath
    }
    if ($PSBoundParameters.ContainsKey('IsPinned')) {
        $params['IsPinned'] = $IsPinned
    }
    return Set-ProjectSystemProjectPreferenceInternal @params
}

function Open-ProjectSystemProject {
    <#
    .SYNOPSIS
      Open a project by re-resolving the current catalog (ById or ByPath).
      ById updates lastOpenedAt for unique Registered projects. ByPath never writes preferences.
    #>
    [CmdletBinding(DefaultParameterSetName = 'ById')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'ById')]
        [guid]$ProjectId,

        [Parameter(Mandatory, ParameterSetName = 'ByPath')]
        [string]$Path,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$SettingsPath,

        [switch]$NoLaunch
    )

    $records = @(Get-ProjectSystemProjects -SettingsPath $SettingsPath -View All)
    $matches = @()
    if ($PSCmdlet.ParameterSetName -eq 'ById') {
        $canonical = $ProjectId.ToString('D').ToLowerInvariant()
        $matches = @($records | Where-Object {
                -not [string]::IsNullOrWhiteSpace([string]$_.ProjectId) -and
                ([string]$_.ProjectId).Equals($canonical, [StringComparison]::Ordinal)
            })
    }
    else {
        $fullPath = [IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
        $matches = @($records | Where-Object {
                ([string]$_.Path).TrimEnd('\', '/').Equals($fullPath, [StringComparison]::OrdinalIgnoreCase)
            })
    }

    if ($matches.Count -ne 1) {
        throw 'Project cannot be resolved uniquely from the current catalog.'
    }

    $target = $matches[0]
    $prefWarnings = [System.Collections.Generic.List[string]]::new()

    if ($PSCmdlet.ParameterSetName -eq 'ById') {
        # Only unique Registered mutable projects attempt lastOpenedAt update.
        # Preference read/write failures must not block open/resolve.
        if ($target.IdentityState -eq 'Registered' -and $target.IsMutable -and -not [string]::IsNullOrWhiteSpace([string]$target.ProjectId)) {
            try {
                Set-ProjectSystemLastOpened -SettingsPath $SettingsPath -ProjectId ([guid]$target.ProjectId) -OpenedAt ([datetime]::UtcNow)
                $records = @(Get-ProjectSystemProjects -SettingsPath $SettingsPath -View All)
                $matches = @($records | Where-Object {
                        ([string]$_.ProjectId).Equals([string]$target.ProjectId, [StringComparison]::Ordinal)
                    })
                if ($matches.Count -eq 1) {
                    $target = $matches[0]
                }
            }
            catch {
                $prefWarnings.Add("Local preference update failed and was skipped; project is still openable: $($_.Exception.Message)")
            }
        }
    }

    if (@($prefWarnings).Count -gt 0) {
        $mergedWarn = @($target.Warnings) + @($prefWarnings)
        $target = New-ProjectSystemProjectRecord `
            -ProjectId $target.ProjectId `
            -DisplayName $target.DisplayName `
            -PhysicalName $target.PhysicalName `
            -CreatedAt $target.CreatedAt `
            -Status $target.Status `
            -ArchiveYear $target.ArchiveYear `
            -Path $target.Path `
            -IdentityState $target.IdentityState `
            -IsMutable $target.IsMutable `
            -Warnings $mergedWarn `
            -IsPinned $target.IsPinned `
            -LastOpenedAt $target.LastOpenedAt
    }

    if (-not $NoLaunch) {
        if (-not (Test-Path -LiteralPath $target.Path)) {
            throw "Project folder does not exist and cannot be opened: $($target.Path)"
        }
        Start-Process -FilePath 'explorer.exe' -ArgumentList @("`"$($target.Path)`"") | Out-Null
    }

    return $target
}
