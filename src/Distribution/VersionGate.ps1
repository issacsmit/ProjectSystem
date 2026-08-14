#Requires -Version 7.0
Set-StrictMode -Version Latest

function Test-ProjectSystemLocalStateMigrationAvailable {
    param(
        [Parameter(Mandatory)][int]$FromSchema,
        [Parameter(Mandatory)][int]$ToSchema,
        [string]$PayloadRoot = ''
    )
    if ($FromSchema -lt 1 -or $ToSchema -lt 1) {
        return $false
    }
    if ($ToSchema -lt $FromSchema) {
        return $false
    }
    if ($FromSchema -eq $ToSchema) {
        return $true
    }
    $targetText = $null
    if (-not [string]::IsNullOrWhiteSpace($PayloadRoot)) {
        $migPath = Join-Path $PayloadRoot (Join-Path 'src' (Join-Path 'Distribution' 'Migrations.ps1'))
        if (-not (Test-Path -LiteralPath $migPath -PathType Leaf)) {
            return $false
        }
        $targetText = Get-Content -LiteralPath $migPath -Raw -Encoding UTF8
    }
    for ($step = $FromSchema; $step -lt $ToSchema; $step++) {
        $fnName = 'Invoke-ProjectSystemLocalStateMigrate_{0}_{1}' -f $step, ($step + 1)
        if ($null -ne $targetText) {
            if ($targetText -notmatch ('function\s+' + [regex]::Escape($fnName) + '\b')) {
                return $false
            }
        }
        else {
            $fn = Get-Command -Name $fnName -ErrorAction SilentlyContinue
            if ($null -eq $fn) {
                return $false
            }
        }
    }
    return $true
}

function Copy-ProjectSystemDirectoryTreeExact {
    param(
        [Parameter(Mandatory)][string]$SourceRoot,
        [Parameter(Mandatory)][string]$DestinationRoot
    )
    $source = Get-ProjectSystemDistributionNormalizedPath -Path $SourceRoot
    $dest = Get-ProjectSystemDistributionNormalizedPath -Path $DestinationRoot
    if (-not (Test-Path -LiteralPath $dest -PathType Container)) {
        New-Item -ItemType Directory -Path $dest -Force | Out-Null
    }
    if (-not (Test-Path -LiteralPath $source -PathType Container)) {
        return
    }
    $stack = [System.Collections.Generic.Stack[string]]::new()
    $stack.Push($source)
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        foreach ($entry in @([IO.Directory]::EnumerateFileSystemEntries($dir))) {
            $attr = [IO.File]::GetAttributes($entry)
            if (($attr -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Refuse to copy reparse point: $entry"
            }
            $rel = Get-ProjectSystemRelativePayloadPath -Root $source -FullPath $entry
            $target = Join-Path $dest $rel
            if (($attr -band [IO.FileAttributes]::Directory) -ne 0) {
                if (-not (Test-Path -LiteralPath $target)) {
                    New-Item -ItemType Directory -Path $target -Force | Out-Null
                }
                $stack.Push($entry)
            }
            else {
                $parent = Split-Path -Parent $target
                if (-not (Test-Path -LiteralPath $parent)) {
                    New-Item -ItemType Directory -Path $parent -Force | Out-Null
                }
                Copy-Item -LiteralPath $entry -Destination $target -Force
            }
        }
    }
}

function Invoke-ProjectSystemLocalStateMigration {
    param(
        [Parameter(Mandatory)][string]$SourceRoot,
        [Parameter(Mandatory)][string]$DestinationRoot,
        [Parameter(Mandatory)][int]$FromSchema,
        [Parameter(Mandatory)][int]$ToSchema,
        [string]$PayloadRoot = ''
    )
    if (-not (Test-ProjectSystemLocalStateMigrationAvailable -FromSchema $FromSchema -ToSchema $ToSchema -PayloadRoot $PayloadRoot)) {
        throw "Missing continuous local-state migration from $FromSchema to $ToSchema."
    }
    Copy-ProjectSystemDirectoryTreeExact -SourceRoot $SourceRoot -DestinationRoot $DestinationRoot
    if ($FromSchema -eq $ToSchema) {
        return
    }
    for ($step = $FromSchema; $step -lt $ToSchema; $step++) {
        $name = 'Invoke-ProjectSystemLocalStateMigrate_{0}_{1}' -f $step, ($step + 1)
        & $name -SourceRoot $SourceRoot -DestinationRoot $DestinationRoot
    }
}

function Get-ProjectSystemUpgradeDecision {
    param(
        [Parameter(Mandatory)]$InstallIdentity,
        [Parameter(Mandatory)]$RemoteIdentity,
        $TargetManifest = $null,
        [string]$TargetPayloadRoot = '',
        [int]$CurrentSupportedProtocol = 0,
        [int]$CurrentSupportedIdentitySchema = 0,
        [int]$InstalledProtocol = 1,
        [int]$InstalledLocalStateSchema = 1
    )
    if ($CurrentSupportedProtocol -le 0) {
        $CurrentSupportedProtocol = [int](Get-ProjectSystemUpdateProtocolVersion)
    }
    if ($CurrentSupportedIdentitySchema -le 0) {
        $CurrentSupportedIdentitySchema = [int](Get-ProjectSystemProjectIdentitySchemaVersion)
    }
    if ($InstallIdentity.Kind -eq 'Unprovable' -or $InstallIdentity.Kind -eq 'Absent') {
        return [pscustomobject]@{
            Allowed = $false
            Status  = 'InstallUnverifiable'
            Detail  = 'Installed program cannot be verified from its release manifest.'
        }
    }
    $installedVersion = [string]$InstallIdentity.Version
    if (-not (Test-ProjectSystemStrictStableSemVer -Version $installedVersion)) {
        return [pscustomobject]@{
            Allowed = $false
            Status  = 'Incompatible'
            Detail  = "Installed version is not strict stable SemVer: $installedVersion"
        }
    }
    $remoteVersion = [string]$RemoteIdentity.Version
    if (-not (Test-ProjectSystemStrictStableSemVer -Version $remoteVersion)) {
        return [pscustomobject]@{
            Allowed = $false
            Status  = 'Incompatible'
            Detail  = "Remote version is not strict stable SemVer: $remoteVersion"
        }
    }
    $cmp = Compare-ProjectSystemSemVer -Left $installedVersion -Right $remoteVersion
    if ($cmp -eq 0) {
        return [pscustomobject]@{
            Allowed = $false
            Status  = 'UpToDate'
            Detail  = 'Installed version matches the latest formal release.'
        }
    }
    if ($cmp -gt 0) {
        return [pscustomobject]@{
            Allowed = $false
            Status  = 'Incompatible'
            Detail  = "Downgrade refused ($installedVersion → $remoteVersion)."
        }
    }

    $installedMajor = (ConvertFrom-ProjectSystemStrictStableSemVer -Version $installedVersion).Major
    $remoteMajor = (ConvertFrom-ProjectSystemStrictStableSemVer -Version $remoteVersion).Major
    if ($installedMajor -ne 1 -or $remoteMajor -ne 1) {
        return [pscustomobject]@{
            Allowed = $false
            Status  = 'Incompatible'
            Detail  = "Formal update only supports verified 1.x → latest 1.x (installed=$installedVersion remote=$remoteVersion)."
        }
    }

    if ($null -ne $TargetManifest) {
        $targetProtocol = [int]$TargetManifest.updateProtocolVersion
        if ($targetProtocol -gt $CurrentSupportedProtocol) {
            return [pscustomobject]@{
                Allowed = $false
                Status  = 'Incompatible'
                Detail  = "Target update protocol $targetProtocol is newer than this bootstrap/maintenance ($CurrentSupportedProtocol). Use a newer Bootstrap-ProjectSystem.ps1."
            }
        }

        $minDirect = [string]$TargetManifest.minimumDirectUpgradeVersion
        if (-not [string]::IsNullOrWhiteSpace($minDirect) -and (Test-ProjectSystemStrictStableSemVer -Version $minDirect)) {
            if ((Compare-ProjectSystemSemVer -Left $installedVersion -Right $minDirect) -lt 0) {
                return [pscustomobject]@{
                    Allowed = $false
                    Status  = 'Incompatible'
                    Detail  = "Installed $installedVersion is below target minimumDirectUpgradeVersion $minDirect."
                }
            }
        }

        $targetIdentitySchema = [int]$TargetManifest.projectIdentitySchemaVersion
        $supportedIdentity = $CurrentSupportedIdentitySchema
        if ($targetIdentitySchema -gt $supportedIdentity) {
            return [pscustomobject]@{
                Allowed = $false
                Status  = 'Incompatible'
                Detail  = "Target project identity schema $targetIdentitySchema is newer than supported $supportedIdentity; program update will not silently migrate project identity files."
            }
        }

        $fromSchema = $InstalledLocalStateSchema
        if ($null -ne $InstallIdentity.Manifest -and $null -ne $InstallIdentity.Manifest.localStateSchemaVersion) {
            $fromSchema = [int]$InstallIdentity.Manifest.localStateSchemaVersion
        }
        $toSchema = [int]$TargetManifest.localStateSchemaVersion
        if (-not (Test-ProjectSystemLocalStateMigrationAvailable -FromSchema $fromSchema -ToSchema $toSchema -PayloadRoot $TargetPayloadRoot)) {
            return [pscustomobject]@{
                Allowed = $false
                Status  = 'Incompatible'
                Detail  = "Missing continuous local-state migration $fromSchema → $toSchema from the target payload."
            }
        }
    }

    return [pscustomobject]@{
        Allowed = $true
        Status  = 'UpdateAvailable'
        Detail  = "Update available: $installedVersion → $remoteVersion"
        RemoteManifest = $TargetManifest
    }
}
