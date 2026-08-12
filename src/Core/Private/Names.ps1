function Test-ProjectSystemDisplayName {
    <#
    .SYNOPSIS
      Validate a V1 project display name. Returns Ok, Name (trimmed), Message.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Name,

        [int]$MaxLength = 80
    )

    if ($null -eq $Name) {
        return [pscustomobject]@{ Ok = $false; Name = ''; Message = 'Display name cannot be empty.' }
    }

    $trimmed = $Name.Trim()
    if ([string]::IsNullOrWhiteSpace($trimmed)) {
        return [pscustomobject]@{ Ok = $false; Name = ''; Message = 'Display name cannot be empty.' }
    }
    if ($trimmed.Length -lt 1 -or $trimmed.Length -gt $MaxLength) {
        return [pscustomobject]@{
            Ok      = $false
            Name    = $trimmed
            Message = "Display name must be 1-$MaxLength characters after trimming."
        }
    }
    if ($trimmed -eq '.' -or $trimmed -eq '..') {
        return [pscustomobject]@{ Ok = $false; Name = $trimmed; Message = 'Display name cannot be . or ..' }
    }
    if ($trimmed.EndsWith('.') -or $trimmed.EndsWith(' ')) {
        return [pscustomobject]@{
            Ok      = $false
            Name    = $trimmed
            Message = 'Display name cannot end with a dot or space.'
        }
    }

    $invalid = [IO.Path]::GetInvalidFileNameChars()
    foreach ($ch in $trimmed.ToCharArray()) {
        if ($invalid -contains $ch) {
            return [pscustomobject]@{
                Ok      = $false
                Name    = $trimmed
                Message = "Display name contains an invalid filename character: '$ch'."
            }
        }
    }

    # Reserved Windows basenames (ignore extension-like suffix for display names without dots-as-ext).
    $base = $trimmed
    $dot = $base.IndexOf('.')
    if ($dot -gt 0) {
        $base = $base.Substring(0, $dot)
    }
    $reserved = @(
        'CON', 'PRN', 'AUX', 'NUL',
        'COM1', 'COM2', 'COM3', 'COM4', 'COM5', 'COM6', 'COM7', 'COM8', 'COM9',
        'LPT1', 'LPT2', 'LPT3', 'LPT4', 'LPT5', 'LPT6', 'LPT7', 'LPT8', 'LPT9'
    )
    if ($reserved -contains $base.ToUpperInvariant()) {
        return [pscustomobject]@{
            Ok      = $false
            Name    = $trimmed
            Message = "Display name uses a Windows reserved device name: $base."
        }
    }

    return [pscustomobject]@{ Ok = $true; Name = $trimmed; Message = '' }
}

function Get-ProjectSystemPhysicalNameInfo {
    <#
    .SYNOPSIS
      Parse a physical folder name. Recognizes yyyy-MM-<display> without renaming.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$PhysicalName
    )

    $name = [string]$PhysicalName
    if ($name -match '^(?<y>\d{4})-(?<m>\d{2})-(?<display>.+)$') {
        $year = [int]$Matches['y']
        $month = [int]$Matches['m']
        $display = [string]$Matches['display']
        if ($month -ge 1 -and $month -le 12 -and -not [string]::IsNullOrWhiteSpace($display)) {
            return [pscustomobject]@{
                PhysicalName      = $name
                HasDatePrefix     = $true
                Year              = $year
                Month             = $month
                DerivedDisplayName = $display
            }
        }
    }

    return [pscustomobject]@{
        PhysicalName       = $name
        HasDatePrefix      = $false
        Year               = $null
        Month              = $null
        DerivedDisplayName = $name
    }
}
