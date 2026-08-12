function Test-ProjectSystemV1Layout {
    <#
    .SYNOPSIS
      Shared V1 layout validation: 00-Inbox, 10-Active, 90-Archive, _Templates must be
      direct ordinary non-reparse directories under the project root. Missing or unsafe items fail closed.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [AllowEmptyString()]
        [string]$RootPath,

        [switch]$AllowMissing
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    if ([string]::IsNullOrWhiteSpace($RootPath)) {
        return [pscustomobject]@{
            Ok       = $false
            RootPath = $RootPath
            Problems = @('Project root is empty; V1 layout cannot be validated.')
        }
    }

    try {
        $fullRoot = [IO.Path]::GetFullPath($RootPath)
    }
    catch {
        return [pscustomobject]@{
            Ok       = $false
            RootPath = $RootPath
            Problems = @("Project root path cannot be resolved: $($_.Exception.Message)")
        }
    }

    $required = @('00-Inbox', '10-Active', '90-Archive', '_Templates')
    foreach ($name in $required) {
        $path = Join-Path $fullRoot $name
        try {
            $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        }
        catch [System.Management.Automation.ItemNotFoundException] {
            if ($AllowMissing) {
                continue
            }
            $problems.Add("V1 layout directory is missing: $name")
            continue
        }
        catch {
            $problems.Add("V1 layout path cannot be inspected ($name): $($_.Exception.Message)")
            continue
        }

        if ($item -isnot [IO.DirectoryInfo]) {
            $problems.Add("V1 layout path is not a directory: $path")
            continue
        }
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            $problems.Add("V1 layout path is a reparse point (junction/symlink not allowed): $path")
            continue
        }

        # Must be a direct child of the root (no nested escape).
        $parent = [IO.Path]::GetFullPath((Split-Path -Parent $item.FullName)).TrimEnd('\', '/')
        $rootComparable = $fullRoot.TrimEnd('\', '/')
        if (-not $parent.Equals($rootComparable, [StringComparison]::OrdinalIgnoreCase)) {
            $problems.Add("V1 layout path is not a direct child of the project root: $path")
        }
    }

    return [pscustomobject]@{
        Ok       = ($problems.Count -eq 0)
        RootPath = $fullRoot
        Problems = $problems.ToArray()
    }
}

function Get-ProjectSystemState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SettingsPath
    )

    $fullSettingsPath = $SettingsPath
    try {
        $fullSettingsPath = [IO.Path]::GetFullPath($SettingsPath)
        $settingsItem = Get-Item -LiteralPath $fullSettingsPath -Force -ErrorAction Stop
    }
    catch [System.Management.Automation.ItemNotFoundException] {
        $parentPath = Split-Path -Parent $fullSettingsPath
        while (-not [string]::IsNullOrWhiteSpace($parentPath)) {
            try {
                $parentItem = Get-Item -LiteralPath $parentPath -Force -ErrorAction Stop
            }
            catch [System.Management.Automation.ItemNotFoundException] {
                $nextParentPath = Split-Path -Parent $parentPath
                if ($nextParentPath -eq $parentPath) {
                    break
                }
                $parentPath = $nextParentPath
                continue
            }
            catch {
                return New-ProjectSystemState `
                    -Ok $false `
                    -Mode 'Blocked' `
                    -SettingsPath $fullSettingsPath `
                    -ProjectRoot $null `
                    -Problems @("Settings path cannot be accessed: $($_.Exception.Message)") `
                    -UserMessage '设置文件无法访问，未对其作任何修改。' `
                    -NextStep '请检查设置文件路径和访问权限。' `
                    -TechnicalDetail "Unable to inspect settings path: $($_.Exception.Message)"
            }

            if ($parentItem -isnot [IO.DirectoryInfo]) {
                return New-ProjectSystemState `
                    -Ok $false `
                    -Mode 'Blocked' `
                    -SettingsPath $fullSettingsPath `
                    -ProjectRoot $null `
                    -Problems @("Settings path parent is not a directory: $parentPath") `
                    -UserMessage '设置文件路径无效，未对其作任何修改。' `
                    -NextStep '请检查设置文件路径。' `
                    -TechnicalDetail "Settings path parent is not a directory: $parentPath"
            }
            break
        }

        return New-ProjectSystemState `
            -Ok $false `
            -Mode 'FirstRun' `
            -SettingsPath $fullSettingsPath `
            -ProjectRoot $null `
            -Problems @('未找到本地设置文件。') `
            -UserMessage '尚未配置 ProjectSystem。' `
            -NextStep '请先完成初始设置。' `
            -TechnicalDetail "Missing settings file: $fullSettingsPath"
    }
    catch {
        return New-ProjectSystemState `
            -Ok $false `
            -Mode 'Blocked' `
            -SettingsPath $fullSettingsPath `
            -ProjectRoot $null `
            -Problems @("Settings path cannot be accessed: $($_.Exception.Message)") `
            -UserMessage '设置文件无法访问，未对其作任何修改。' `
            -NextStep '请检查设置文件路径和访问权限。' `
            -TechnicalDetail "Unable to inspect settings path: $($_.Exception.Message)"
    }

    if ($settingsItem -isnot [IO.FileInfo]) {
        return New-ProjectSystemState `
            -Ok $false `
            -Mode 'Blocked' `
            -SettingsPath $fullSettingsPath `
            -ProjectRoot $null `
            -Problems @("Settings path must be a file: $fullSettingsPath") `
            -UserMessage '设置文件路径不是普通文件，未对其作任何修改。' `
            -NextStep '请修复设置文件路径。' `
            -TechnicalDetail "Settings path is not a file: $fullSettingsPath"
    }

    try {
        $settings = Read-ProjectSystemSettings -SettingsPath $fullSettingsPath
        $rootCheck = Test-ProjectSystemRoot -RootPath $settings.ProjectRoot
        if (-not $rootCheck.Ok) {
            return New-ProjectSystemState `
                -Ok $false `
                -Mode 'Blocked' `
                -SettingsPath $fullSettingsPath `
                -ProjectRoot $null `
                -Problems @("Configured project root is unsafe: $(@($rootCheck.Problems) -join ' | ')") `
                -UserMessage '已配置的项目根目录不再符合安全要求，未修改设置文件。' `
                -NextStep '请选择一个现有的、本地固定 NTFS 磁盘上的普通文件夹，然后重新完成设置。' `
                -TechnicalDetail "Configured project root validation failed: $(@($rootCheck.Problems) -join ' | ')"
        }

        $layoutCheck = Test-ProjectSystemV1Layout -RootPath $rootCheck.RootPath
        if (-not $layoutCheck.Ok) {
            return New-ProjectSystemState `
                -Ok $false `
                -Mode 'Blocked' `
                -SettingsPath $fullSettingsPath `
                -ProjectRoot $null `
                -Problems @("Configured project layout is unsafe: $(@($layoutCheck.Problems) -join ' | ')") `
                -UserMessage '已配置的项目库布局不再安全（核心目录缺失、被替换为联接/符号链接，或不是普通目录）。未修改设置文件。' `
                -NextStep '请修复 00-Inbox、10-Active、90-Archive、_Templates 为普通目录后重试，或重新完成设置。' `
                -TechnicalDetail "Configured V1 layout validation failed: $(@($layoutCheck.Problems) -join ' | ')"
        }

        return New-ProjectSystemState `
            -Ok $true `
            -Mode 'Ready' `
            -SettingsPath $fullSettingsPath `
            -ProjectRoot $settings.ProjectRoot `
            -Problems @() `
            -UserMessage '' `
            -NextStep '' `
            -TechnicalDetail ''
    }
    catch {
        return New-ProjectSystemState `
            -Ok $false `
            -Mode 'Blocked' `
            -SettingsPath $fullSettingsPath `
            -ProjectRoot $null `
            -Problems @($_.Exception.Message) `
            -UserMessage '设置文件无效，未对其作任何修改。' `
            -NextStep '请修复设置文件，或在确认后重新完成设置。' `
            -TechnicalDetail "Unable to read settings file: $($_.Exception.Message)"
    }
}

function Test-ProjectSystemRoot {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$RootPath
    )

    return Test-ProjectSystemRootSafety -RootPath $RootPath
}

function Initialize-ProjectSystemSettings {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [AllowEmptyString()]
        [string]$ProjectRoot,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$SettingsPath
    )

    $rootCheck = Test-ProjectSystemRoot -RootPath $ProjectRoot
    if (-not $rootCheck.Ok) {
        return New-ProjectSystemState `
            -Ok $false `
            -Mode 'Blocked' `
            -SettingsPath $SettingsPath `
            -ProjectRoot $null `
            -Problems @($rootCheck.Problems) `
            -UserMessage '项目根目录不符合安全要求，未创建任何项目目录或设置文件。' `
            -NextStep '请选择一个现有的、本地固定 NTFS 磁盘上的普通文件夹。' `
            -TechnicalDetail "Project root validation failed: $(@($rootCheck.Problems) -join ' | ')"
    }

    $rootPath = $rootCheck.RootPath
    try {
        # Reject unsafe existing layout items before any settings write or folder creation.
        $preLayout = Test-ProjectSystemV1Layout -RootPath $rootPath -AllowMissing
        if (-not $preLayout.Ok) {
            return New-ProjectSystemState `
                -Ok $false `
                -Mode 'Blocked' `
                -SettingsPath $SettingsPath `
                -ProjectRoot $null `
                -Problems @($preLayout.Problems) `
                -UserMessage '项目库布局中存在不安全的核心目录（例如联接或符号链接），未创建任何设置文件，也未修改该不安全项。' `
                -NextStep '请将 00-Inbox、10-Active、90-Archive、_Templates 修复为普通目录后再初始化。' `
                -TechnicalDetail "Pre-init V1 layout validation failed: $(@($preLayout.Problems) -join ' | ')"
        }

        # Only explicit, already-safe setup may create the settings directory.
        # Get-ProjectSystemState deliberately does not take this path.
        $fullSettingsPath = [IO.Path]::GetFullPath($SettingsPath)
        $settingsParent = Split-Path -Parent $fullSettingsPath
        if ([string]::IsNullOrWhiteSpace($settingsParent)) {
            throw "Settings path has no parent directory: $fullSettingsPath"
        }

        if (Test-Path -LiteralPath $settingsParent) {
            $settingsParentItem = Get-Item -LiteralPath $settingsParent -Force -ErrorAction Stop
            if ($settingsParentItem -isnot [IO.DirectoryInfo]) {
                throw "Settings path parent is not a directory: $settingsParent"
            }
        }
        else {
            New-Item -ItemType Directory -Path $settingsParent -Force -ErrorAction Stop | Out-Null
        }

        $settingsParentItem = Get-Item -LiteralPath $settingsParent -Force -ErrorAction Stop
        if ($settingsParentItem -isnot [IO.DirectoryInfo]) {
            throw "Settings path parent is not a directory: $settingsParent"
        }
        if (Test-Path -LiteralPath $fullSettingsPath) {
            $settingsItem = Get-Item -LiteralPath $fullSettingsPath -Force -ErrorAction Stop
            if ($settingsItem -isnot [IO.FileInfo]) {
                throw "Settings path must be a file: $fullSettingsPath"
            }
        }

        foreach ($folderName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            $folderPath = Join-Path $rootPath $folderName
            if (-not (Test-Path -LiteralPath $folderPath)) {
                New-Item -ItemType Directory -Path $folderPath -Force -ErrorAction Stop | Out-Null
            }

            $folderItem = Get-Item -LiteralPath $folderPath -Force -ErrorAction Stop
            if ($folderItem -isnot [IO.DirectoryInfo]) {
                throw "V1 layout path is not a directory: $folderPath"
            }
            if (($folderItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "V1 layout path is a reparse point (junction/symlink not allowed): $folderPath"
            }
        }

        $postLayout = Test-ProjectSystemV1Layout -RootPath $rootPath
        if (-not $postLayout.Ok) {
            throw "V1 layout is unsafe after folder ensure: $(@($postLayout.Problems) -join ' | ')"
        }

        Write-ProjectSystemSettingsAtomic -SettingsPath $fullSettingsPath -ProjectRoot $rootPath
        $state = Get-ProjectSystemState -SettingsPath $fullSettingsPath
        if ($state.Mode -ne 'Ready') {
            return New-ProjectSystemState `
                -Ok $false `
                -Mode 'Blocked' `
                -SettingsPath $SettingsPath `
                -ProjectRoot $null `
                -Problems @("Initialization did not produce a Ready state (mode: $($state.Mode)).") + @($state.Problems) `
                -UserMessage '设置写入后无法进入就绪状态，未继续执行其他操作。' `
                -NextStep '请检查设置文件后重试。' `
                -TechnicalDetail "Initialization state was $($state.Mode): $($state.TechnicalDetail)"
        }

        return $state
    }
    catch {
        return New-ProjectSystemState `
            -Ok $false `
            -Mode 'Blocked' `
            -SettingsPath $SettingsPath `
            -ProjectRoot $null `
            -Problems @($_.Exception.Message) `
            -UserMessage '无法完成项目根目录初始化，未在所选目录之外创建项目路径。' `
            -NextStep '请检查所选目录和设置文件路径的访问权限后重试。' `
            -TechnicalDetail "Project root initialization failed: $($_.Exception.Message)"
    }
}

function Import-ProjectSystemLegacyRoot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$LegacyConfigPath,

        [Parameter(Mandatory)]
        [AllowNull()]
        [AllowEmptyString()]
        [string]$ProjectRoot,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$SettingsPath,

        [switch]$Confirmed
    )

    if (-not $Confirmed) {
        throw '导入旧配置需要明确传入 -Confirmed；未读取或修改旧配置，也未创建项目目录。'
    }

    $legacyItem = Get-Item -LiteralPath $LegacyConfigPath -Force -ErrorAction Stop
    if ($legacyItem -isnot [IO.FileInfo]) {
        throw "旧配置路径必须是普通文件：$LegacyConfigPath"
    }

    try {
        $legacyConfig = Get-Content -LiteralPath $legacyItem.FullName -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "无法读取旧配置以显示其候选项目根目录：$($_.Exception.Message)"
    }

    $legacyCandidate = $null
    $candidateProperty = $legacyConfig.PSObject.Properties['ProjectsRoot']
    if ($null -ne $candidateProperty -and -not [string]::IsNullOrWhiteSpace([string]$candidateProperty.Value)) {
        $candidateValue = [string]$candidateProperty.Value
        try {
            $legacyCandidate = [IO.Path]::GetFullPath($candidateValue)
        }
        catch {
            # The candidate is presentation-only; an invalid legacy value must
            # never affect validation of the explicitly selected new root.
            $legacyCandidate = $candidateValue
        }
    }

    $state = Initialize-ProjectSystemSettings -ProjectRoot $ProjectRoot -SettingsPath $SettingsPath
    return [pscustomobject]@{
        LegacyCandidate = $legacyCandidate
        State           = $state
    }
}
