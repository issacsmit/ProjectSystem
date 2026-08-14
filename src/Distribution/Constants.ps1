#Requires -Version 7.0
Set-StrictMode -Version Latest

function Get-ProjectSystemProductId {
    return 'issacsmit.ProjectSystem'
}

function Get-ProjectSystemManifestFileName {
    return 'ProjectSystem.release.json'
}

function Get-ProjectSystemManifestSchemaVersion {
    return 1
}

function Get-ProjectSystemUpdateProtocolVersion {
    return 1
}

function Get-ProjectSystemMinimumDirectUpgradeVersion {
    return '1.0.0'
}

function Get-ProjectSystemLocalStateSchemaVersion {
    return 1
}

function Get-ProjectSystemProjectIdentitySchemaVersion {
    return 1
}

function Get-ProjectSystemReleaseChannel {
    return 'stable'
}

function Get-ProjectSystemGitHubOwner {
    return 'issacsmit'
}

function Get-ProjectSystemGitHubRepo {
    return 'ProjectSystem'
}

function Get-ProjectSystemUpdateMutexName {
    return 'Local\ProjectSystem-Maintenance-Update'
}

function Get-ProjectSystemDefaultProgramRoot {
    $localApplicationData = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    if ([string]::IsNullOrWhiteSpace($localApplicationData)) {
        throw '无法确定本地应用程序数据目录。'
    }
    return [IO.Path]::GetFullPath((Join-Path (Join-Path $localApplicationData 'Programs') 'ProjectSystem'))
}

function Get-ProjectSystemDefaultUpdateBackupRoot {
    $localApplicationData = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    if ([string]::IsNullOrWhiteSpace($localApplicationData)) {
        throw '无法确定本地应用程序数据目录。'
    }
    return [IO.Path]::GetFullPath((Join-Path $localApplicationData 'ProjectSystem-UpdateBackups'))
}

function Get-ProjectSystemDefaultLocalStateRoot {
    $localApplicationData = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    if ([string]::IsNullOrWhiteSpace($localApplicationData)) {
        throw '无法确定本地应用程序数据目录。'
    }
    return [IO.Path]::GetFullPath((Join-Path $localApplicationData 'ProjectSystem'))
}

function Get-ProjectSystemReleasePayloadRootNames {
    return @(
        'ProjectSystem.psm1'
        'ProjectLauncher.ps1'
        'Install-ProjectSystem.ps1'
        'Update-ProjectSystem.ps1'
        'Uninstall-ProjectSystem.ps1'
        'Bootstrap-ProjectSystem.ps1'
        'ProjectSystem-Maintenance.ps1'
        'Setup.cmd'
        'LICENSE'
    )
}

function Get-ProjectSystemReleasePayloadSourceDirectories {
    return @(
        (Join-Path 'src' 'Core')
        (Join-Path 'src' 'Distribution')
    )
}
