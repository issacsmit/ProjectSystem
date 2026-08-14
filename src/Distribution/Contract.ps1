#Requires -Version 7.0
Set-StrictMode -Version Latest

function Get-ProjectSystemCheckStatusText {
    param([Parameter(Mandatory)][string]$Status)
    switch ($Status) {
        'UpToDate' { return '最新版' }
        'UpdateAvailable' { return '可更新' }
        'NetworkFailure' { return '网络失败' }
        'RateLimited' { return '限流' }
        'InstallUnverifiable' { return '安装不可验证' }
        'Incompatible' { return '不兼容' }
        'RollbackFailed' { return '回滚失败' }
        default { return $Status }
    }
}

function New-ProjectSystemMaintenanceResult {
    param(
        [Parameter(Mandatory)][bool]$Ok,
        [Parameter(Mandatory)][string]$Status,
        [string]$InstalledVersion = '',
        [string]$LatestVersion = '',
        [string]$ReleaseId = '',
        [string]$Tag = '',
        [string]$AssetId = '',
        [string]$Digest = '',
        [string]$HtmlUrl = '',
        [string]$UserMessage = '',
        [string]$TechnicalDetail = '',
        [bool]$RolledBack = $false,
        [string]$BackupPath = ''
    )
    return [pscustomobject][ordered]@{
        ok                = $Ok
        status            = $Status
        statusText        = Get-ProjectSystemCheckStatusText -Status $Status
        installedVersion  = $InstalledVersion
        latestVersion     = $LatestVersion
        releaseId         = $ReleaseId
        tag               = $Tag
        assetId           = $AssetId
        digest            = $Digest
        htmlUrl           = $HtmlUrl
        userMessage       = $UserMessage
        technicalDetail   = $TechnicalDetail
        rolledBack        = $RolledBack
        backupPath        = $BackupPath
    }
}

function ConvertTo-ProjectSystemMaintenanceJson {
    param([Parameter(Mandatory)]$Result)
    return ($Result | ConvertTo-Json -Depth 6 -Compress)
}

function Get-LauncherUpdateAvailableChoices {
    return @('稍后', '查看发布说明', '下载并更新')
}

function Convert-LauncherUpdateCheckStatusToUi {
    param([Parameter(Mandatory)][string]$Status)
    switch ($Status) {
        'UpToDate' { return [pscustomobject]@{ Kind = 'Info'; Text = '已是最新版本。'; ShowChoices = $false } }
        'UpdateAvailable' { return [pscustomobject]@{ Kind = 'Choice'; Text = '发现新版本。'; ShowChoices = $true; Choices = @(Get-LauncherUpdateAvailableChoices) } }
        'NetworkFailure' { return [pscustomobject]@{ Kind = 'Error'; Text = '检查更新失败：网络不可用。'; ShowChoices = $false } }
        'RateLimited' { return [pscustomobject]@{ Kind = 'Error'; Text = '检查更新失败：GitHub 接口限流。'; ShowChoices = $false } }
        'InstallUnverifiable' { return [pscustomobject]@{ Kind = 'Error'; Text = '当前安装无法验证，已拒绝在线更新。'; ShowChoices = $false } }
        'Incompatible' { return [pscustomobject]@{ Kind = 'Error'; Text = '发现的版本与当前安装不兼容。'; ShowChoices = $false } }
        default { return [pscustomobject]@{ Kind = 'Error'; Text = "检查更新失败：$Status"; ShowChoices = $false } }
    }
}

function Import-ProjectSystemDistribution {
    param([string]$Root = $PSScriptRoot)
    $dir = Join-Path $Root (Join-Path 'src' 'Distribution')
    $files = @(
        'Constants.ps1'
        'SemVer.ps1'
        'Paths.ps1'
        'Manifest.ps1'
        'Payload.ps1'
        'GitHub.ps1'
        'Ownership.ps1'
        'VersionGate.ps1'
        'BackupRestore.ps1'
        'Contract.ps1'
    )
    foreach ($name in $files) {
        $path = Join-Path $dir $name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Distribution unit missing: $path"
        }
        . $path
    }
}
