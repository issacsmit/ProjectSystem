function New-ProjectSystemRootCheck {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][bool]$Ok,
        [AllowNull()][string]$RootPath,
        [string[]]$Problems = @(),
        [AllowEmptyString()][string]$VolumeType = '',
        [AllowEmptyString()][string]$FileSystem = '',
        [Parameter(Mandatory)][bool]$IsWritable
    )

    return [pscustomobject][ordered]@{
        Ok         = $Ok
        RootPath   = $RootPath
        Problems   = @($Problems)
        VolumeType = $VolumeType
        FileSystem = $FileSystem
        IsWritable = $IsWritable
    }
}

function Test-ProjectSystemRootPathComponents {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RootPath
    )

    try {
        $volumeRoot = [IO.Path]::GetPathRoot($RootPath)
        if ([string]::IsNullOrWhiteSpace($volumeRoot)) {
            throw 'The root path does not identify a volume root.'
        }

        $volumeComparable = $volumeRoot.TrimEnd('\', '/')
        $currentPath = $RootPath
        while ($true) {
            $currentItem = Get-Item -LiteralPath $currentPath -Force -ErrorAction Stop
            if ($currentItem -isnot [IO.DirectoryInfo]) {
                return [pscustomobject]@{
                    Ok      = $false
                    Problem = "Project root path component is not a directory: $currentPath"
                }
            }
            if (($currentItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                return [pscustomobject]@{
                    Ok      = $false
                    Problem = "Project root path component is a reparse point: $currentPath"
                }
            }

            $currentComparable = $currentPath.TrimEnd('\', '/')
            if ($currentComparable.Equals($volumeComparable, [StringComparison]::OrdinalIgnoreCase)) {
                break
            }

            $parentPath = Split-Path -Parent $currentPath
            if ([string]::IsNullOrWhiteSpace($parentPath) -or $parentPath.Equals($currentPath, [StringComparison]::OrdinalIgnoreCase)) {
                throw "Unable to continue checking project root ancestors from: $currentPath"
            }
            $currentPath = [IO.Path]::GetFullPath($parentPath)
        }
    }
    catch {
        return [pscustomobject]@{
            Ok      = $false
            Problem = "Project root path safety could not be determined: $($_.Exception.Message)"
        }
    }

    return [pscustomobject]@{
        Ok      = $true
        Problem = ''
    }
}

function Get-ProjectSystemCloudFilesInteropType {
    [CmdletBinding()]
    param()

    $typeName = 'ProjectSystem.Native.CldApiInterop'
    $interopType = $typeName -as [type]
    if ($null -ne $interopType) {
        return $interopType
    }

    $typeDefinition = @'
using System;
using System.Runtime.InteropServices;

namespace ProjectSystem.Native
{
    public static class CldApiInterop
    {
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [DllImport("CldApi.dll", CharSet = CharSet.Unicode, ExactSpelling = true, CallingConvention = CallingConvention.Winapi)]
        public static extern int CfGetSyncRootInfoByPath(
            [MarshalAs(UnmanagedType.LPWStr)] string filePath,
            int infoClass,
            IntPtr infoBuffer,
            uint infoBufferLength,
            out uint returnedLength);
    }
}
'@
    Add-Type -TypeDefinition $typeDefinition -ErrorAction Stop | Out-Null

    $interopType = $typeName -as [type]
    if ($null -eq $interopType) {
        throw 'CldApi interop type could not be loaded.'
    }
    return $interopType
}

function Get-ProjectSystemCloudSyncRootStatus {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RootPath
    )

    $buffer = [IntPtr]::Zero
    try {
        $interopType = Get-ProjectSystemCloudFilesInteropType
        $buffer = [Runtime.InteropServices.Marshal]::AllocHGlobal(8)
        [Runtime.InteropServices.Marshal]::WriteInt64($buffer, [long]0)
        [uint32]$returnedLength = 0
        $hResult = [int]$interopType::CfGetSyncRootInfoByPath(
            $RootPath,
            0,
            $buffer,
            [uint32]8,
            [ref]$returnedLength
        )

        # CfGetSyncRootInfoByPath remarks define S_OK for any path under a registered sync root.
        # ERROR_CLOUD_FILE_NOT_UNDER_SYNC_ROOT (0x80070186) explicitly identifies an outside path.
        # Windows 11 also returns ERROR_INVALID_FUNCTION (0x80070001) on the verified D: fixed-NTFS seam.
        # The documentation does not guarantee the latter compatibility HRESULT, so all other values remain unknown.
        if ($hResult -eq 0) {
            return [pscustomobject]@{
                Known      = $true
                IsSyncRoot = $true
                HResult    = $hResult
                Detail      = 'CfGetSyncRootInfoByPath returned S_OK for a registered Cloud Files sync root.'
            }
        }

        if ($hResult -eq -2147024506) { # 0x80070186 ERROR_CLOUD_FILE_NOT_UNDER_SYNC_ROOT
            return [pscustomobject]@{
                Known      = $true
                IsSyncRoot = $false
                HResult    = $hResult
                Detail      = 'CfGetSyncRootInfoByPath returned ERROR_CLOUD_FILE_NOT_UNDER_SYNC_ROOT (0x80070186).'
            }
        }

        if ($hResult -eq -2147024895) { # 0x80070001 ERROR_INVALID_FUNCTION
            return [pscustomobject]@{
                Known      = $true
                IsSyncRoot = $false
                HResult    = $hResult
                Detail      = 'CfGetSyncRootInfoByPath returned the verified ordinary-directory HRESULT 0x80070001.'
            }
        }

        return [pscustomobject]@{
            Known      = $false
            IsSyncRoot = $false
            HResult    = $hResult
            Detail      = "Cloud Files sync-root status is unknown for HRESULT $hResult."
        }
    }
    catch {
        return [pscustomobject]@{
            Known      = $false
            IsSyncRoot = $false
            HResult    = $null
            Detail      = "Cloud Files sync-root check could not be completed: $($_.Exception.Message)"
        }
    }
    finally {
        if ($buffer -ne [IntPtr]::Zero) {
            [Runtime.InteropServices.Marshal]::FreeHGlobal($buffer)
        }
    }
}

function Test-ProjectSystemRootSafety {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$RootPath
    )

    $rawRootPath = if ($null -eq $RootPath) { '' } else { [string]$RootPath }
    if ([string]::IsNullOrWhiteSpace($rawRootPath)) {
        return New-ProjectSystemRootCheck `
            -Ok $false `
            -RootPath $rawRootPath `
            -Problems @('Project root must be a nonempty path.') `
            -IsWritable $false
    }

    # UNC, extended UNC, and device paths are rejected before any filesystem access.
    if ($rawRootPath -match '^[\\/]{2}') {
        return New-ProjectSystemRootCheck `
            -Ok $false `
            -RootPath $rawRootPath `
            -Problems @('Project root must not be a UNC or network path.') `
            -IsWritable $false
    }

    if (-not [IO.Path]::IsPathRooted($rawRootPath)) {
        return New-ProjectSystemRootCheck `
            -Ok $false `
            -RootPath $rawRootPath `
            -Problems @('Project root must be a rooted path.') `
            -IsWritable $false
    }

    try {
        $fullRootPath = [IO.Path]::GetFullPath($rawRootPath)
    }
    catch {
        return New-ProjectSystemRootCheck `
            -Ok $false `
            -RootPath $rawRootPath `
            -Problems @("Project root could not be normalized: $($_.Exception.Message)") `
            -IsWritable $false
    }

    $pathComponentCheck = Test-ProjectSystemRootPathComponents -RootPath $fullRootPath
    if (-not $pathComponentCheck.Ok) {
        return New-ProjectSystemRootCheck `
            -Ok $false `
            -RootPath $fullRootPath `
            -Problems @($pathComponentCheck.Problem) `
            -IsWritable $false
    }

    $volumeType = 'Unknown'
    $fileSystem = ''
    try {
        $driveRoot = [IO.Path]::GetPathRoot($fullRootPath)
        if ([string]::IsNullOrWhiteSpace($driveRoot)) {
            throw 'The root path does not identify a local logical drive.'
        }
        $deviceId = $driveRoot.TrimEnd('\', '/')
        if ([string]::IsNullOrWhiteSpace($deviceId)) {
            throw 'The root path does not identify a logical drive device ID.'
        }

        $logicalDisks = @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$deviceId'" -ErrorAction Stop | Where-Object { $null -ne $_ })
        if ($logicalDisks.Count -ne 1) {
            throw "Expected exactly one Win32_LogicalDisk result for $deviceId; found $($logicalDisks.Count)."
        }

        $logicalDisk = $logicalDisks[0]
        $driveType = [int]$logicalDisk.DriveType
        $volumeType = switch ($driveType) {
            2 { 'Removable'; break }
            3 { 'Fixed'; break }
            4 { 'Network'; break }
            5 { 'CDRom'; break }
            6 { 'RAMDisk'; break }
            default { 'Unknown'; break }
        }
        $fileSystem = [string]$logicalDisk.FileSystem
    }
    catch {
        return New-ProjectSystemRootCheck `
            -Ok $false `
            -RootPath $fullRootPath `
            -Problems @("Project root volume safety could not be determined: $($_.Exception.Message)") `
            -VolumeType $volumeType `
            -FileSystem $fileSystem `
            -IsWritable $false
    }

    if ($driveType -ne 3) {
        return New-ProjectSystemRootCheck `
            -Ok $false `
            -RootPath $fullRootPath `
            -Problems @("Project root must be on a fixed local volume; detected $volumeType.") `
            -VolumeType $volumeType `
            -FileSystem $fileSystem `
            -IsWritable $false
    }

    if ($fileSystem -cne 'NTFS') {
        return New-ProjectSystemRootCheck `
            -Ok $false `
            -RootPath $fullRootPath `
            -Problems @("Project root must use NTFS; detected '$fileSystem'.") `
            -VolumeType $volumeType `
            -FileSystem $fileSystem `
            -IsWritable $false
    }

    $cloudSyncRootStatus = Get-ProjectSystemCloudSyncRootStatus -RootPath $fullRootPath
    if (-not $cloudSyncRootStatus.Known) {
        return New-ProjectSystemRootCheck `
            -Ok $false `
            -RootPath $fullRootPath `
            -Problems @($cloudSyncRootStatus.Detail) `
            -VolumeType $volumeType `
            -FileSystem $fileSystem `
            -IsWritable $false
    }

    if ($cloudSyncRootStatus.IsSyncRoot) {
        return New-ProjectSystemRootCheck `
            -Ok $false `
            -RootPath $fullRootPath `
            -Problems @('Project root must not be inside a registered Cloud Files sync root.') `
            -VolumeType $volumeType `
            -FileSystem $fileSystem `
            -IsWritable $false
    }

    $probePath = Join-Path $fullRootPath ('.projectsystem-root-probe-' + [guid]::NewGuid().ToString('N') + '.tmp')
    $probeOwned = $false
    $probeError = ''
    try {
        $createHandle = [IO.File]::Open($probePath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $probeOwned = $true
        try {
            $createBytes = [Text.Encoding]::UTF8.GetBytes('ProjectSystem root safety probe' + [Environment]::NewLine)
            $createHandle.Write($createBytes, 0, $createBytes.Length)
            $createHandle.Flush($true)
        }
        finally {
            $createHandle.Dispose()
        }

        $appendHandle = [IO.File]::Open($probePath, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $appendBytes = [Text.Encoding]::UTF8.GetBytes('append' + [Environment]::NewLine)
            $appendHandle.Write($appendBytes, 0, $appendBytes.Length)
            $appendHandle.Flush($true)
        }
        finally {
            $appendHandle.Dispose()
        }

        [IO.File]::Delete($probePath)
        $probeOwned = $false
    }
    catch {
        $probeError = $_.Exception.Message
    }
    finally {
        if ($probeOwned) {
            try {
                if ([IO.File]::Exists($probePath)) {
                    [IO.File]::Delete($probePath)
                }
                $probeOwned = $false
            }
            catch {
                if ([string]::IsNullOrWhiteSpace($probeError)) {
                    $probeError = "Project root write probe cleanup failed: $($_.Exception.Message)"
                }
                else {
                    $probeError = "$probeError; cleanup failed: $($_.Exception.Message)"
                }
            }
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($probeError)) {
        return New-ProjectSystemRootCheck `
            -Ok $false `
            -RootPath $fullRootPath `
            -Problems @("Project root write probe failed: $probeError") `
            -VolumeType $volumeType `
            -FileSystem $fileSystem `
            -IsWritable $false
    }

    return New-ProjectSystemRootCheck `
        -Ok $true `
        -RootPath $fullRootPath `
        -Problems @() `
        -VolumeType $volumeType `
        -FileSystem $fileSystem `
        -IsWritable $true
}
