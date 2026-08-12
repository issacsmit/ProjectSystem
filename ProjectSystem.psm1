#Requires -Version 7.0
<#
.SYNOPSIS
  ProjectSystem core module: create and archive projects under an injectable root.
.NOTES
  All public mutating functions accept -RootPath so tests never touch the real library.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:ModuleDir = $PSScriptRoot
$script:DefaultConfigPath = Join-Path $script:ModuleDir 'config.json'

function Get-ProjectSystemConfig {
    <#
    .SYNOPSIS
      Load config.json (from program dir or explicit path).
    #>
    [CmdletBinding()]
    param(
        [string]$ConfigPath = $script:DefaultConfigPath
    )
    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        throw "找不到配置文件：$ConfigPath。请先运行 Install-ProjectSystem.ps1。"
    }
    $raw = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8
    $cfg = $raw | ConvertFrom-Json
    return $cfg
}

function Get-ProjectTypeFolders {
    <#
    .SYNOPSIS
      Return the exact subfolder list for a project type.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('代码', '写作', '设计', '研究', '学习', '混合')]
        [string]$Type
    )
    switch ($Type) {
        '代码' { @('docs', 'src', 'tests', 'assets', 'data', 'output') }
        '写作' { @('01-资料', '02-提纲', '03-草稿', '04-配图', '05-成稿') }
        '设计' { @('01-需求', '02-参考', '03-素材', '04-源文件', '05-预览', '06-最终交付') }
        '研究' { @('01-问题与范围', '02-资料', '03-笔记', '04-数据', '05-分析', '06-报告') }
        '学习' { @('01-目标与计划', '02-学习资料', '03-学习笔记', '04-练习与作业', '05-复习与问题', '06-成果') }
        '混合' { @('01-需求与资料', '02-研究', '03-文字', '04-设计', '05-代码', '06-数据', '07-最终交付') }
    }
}

function Test-IsWindowsReservedName {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name)
    $upper = $Name.ToUpperInvariant()
    $reserved = @(
        'CON', 'PRN', 'AUX', 'NUL',
        'COM1', 'COM2', 'COM3', 'COM4', 'COM5', 'COM6', 'COM7', 'COM8', 'COM9',
        'LPT1', 'LPT2', 'LPT3', 'LPT4', 'LPT5', 'LPT6', 'LPT7', 'LPT8', 'LPT9'
    )
    return $reserved -contains $upper
}

function Test-ProjectName {
    <#
    .SYNOPSIS
      Validate a project display name. Returns @{ Ok = $true/$false; Message = '...' ; Name = trimmed }
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Name,

        [int]$MaxLength = 60
    )

    if ($null -eq $Name) {
        return @{ Ok = $false; Message = '项目名称不能为空。请输入一个简短的中文或英文名称。'; Name = '' }
    }

    $trimmed = $Name.Trim()
    if ([string]::IsNullOrWhiteSpace($trimmed)) {
        return @{ Ok = $false; Message = '项目名称不能为空（去掉首尾空格后为空）。请重新输入。'; Name = '' }
    }

    if ($trimmed.Length -gt $MaxLength) {
        return @{ Ok = $false; Message = "项目名称最长 $MaxLength 个字符，当前为 $($trimmed.Length) 个。请缩短名称。"; Name = $trimmed }
    }

    if ($trimmed -eq '.' -or $trimmed -eq '..') {
        return @{ Ok = $false; Message = '项目名称不能是 「.」 或 「..」（会破坏路径安全）。请换一个名称。'; Name = $trimmed }
    }

    if ($trimmed.EndsWith('.') -or $trimmed.EndsWith(' ')) {
        return @{ Ok = $false; Message = '项目名称不能以点或空格结尾（Windows 不允许）。请去掉末尾的点/空格。'; Name = $trimmed }
    }

    # Illegal Windows filename chars + path separators
    $illegal = [regex]::Escape('<>:"/\|?*')
    if ($trimmed -match "[$illegal]") {
        return @{ Ok = $false; Message = '项目名称含有非法字符（不能使用 < > : " / \ | ? *）。请改用普通文字或空格、中划线。'; Name = $trimmed }
    }

    # Control characters
    foreach ($ch in $trimmed.ToCharArray()) {
        if ([int][char]$ch -lt 32) {
            return @{ Ok = $false; Message = '项目名称含有不可见控制字符。请重新输入普通文字。'; Name = $trimmed }
        }
    }

    # Path traversal / separators already partly covered; also reject embedded ".."
    if ($trimmed -match '\.\.' -or $trimmed.Contains([IO.Path]::DirectorySeparatorChar) -or $trimmed.Contains([IO.Path]::AltDirectorySeparatorChar)) {
        return @{ Ok = $false; Message = '项目名称不能包含路径穿越（..）或路径分隔符。文件保持安全，未做任何改动。'; Name = $trimmed }
    }

    if (Test-IsWindowsReservedName -Name $trimmed) {
        return @{ Ok = $false; Message = "「$trimmed」 是 Windows 保留设备名（如 CON/PRN/AUX/NUL/COM1/LPT1），不能用作文件夹名。请换一个名称。"; Name = $trimmed }
    }

    # Also reject reserved name with extension form like CON.txt (Windows still blocks)
    $basePart = ($trimmed -split '\.')[0]
    if ($basePart -and (Test-IsWindowsReservedName -Name $basePart) -and $trimmed -match '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)') {
        return @{ Ok = $false; Message = "「$trimmed」 基于 Windows 保留名，不能使用。请换一个名称。"; Name = $trimmed }
    }

    return @{ Ok = $true; Message = 'OK'; Name = $trimmed }
}

function Get-ProjectFolderName {
    <#
    .SYNOPSIS
      Build yyyy-MM-<name> folder name from a validated display name.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [datetime]$Date = (Get-Date)
    )
    $prefix = $Date.ToString('yyyy-MM')
    return "$prefix-$Name"
}

function Resolve-ProjectRootPaths {
    <#
    .SYNOPSIS
      Resolve canonical paths under RootPath for Inbox/Active/Archive/Templates/Shared.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RootPath
    )
    $root = [System.IO.Path]::GetFullPath($RootPath)
    return [pscustomobject]@{
        Root      = $root
        Inbox     = Join-Path $root '00-Inbox'
        Active    = Join-Path $root '10-Active'
        Archive   = Join-Path $root '90-Archive'
        Templates = Join-Path $root '_Templates'
        Shared    = Join-Path $root '_Shared'
    }
}

function Assert-PathUnderParent {
    <#
    .SYNOPSIS
      Ensure FullPath is strictly under ParentPath (after full resolution).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FullPath,
        [Parameter(Mandatory)][string]$ParentPath,
        [string]$What = '路径'
    )
    $full = [System.IO.Path]::GetFullPath($FullPath).TrimEnd('\', '/')
    $parent = [System.IO.Path]::GetFullPath($ParentPath).TrimEnd('\', '/')
    $prefix = $parent + [IO.Path]::DirectorySeparatorChar
    if (-not ($full.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -or $full.Equals($parent, [StringComparison]::OrdinalIgnoreCase))) {
        throw "$What 必须位于 $parent 之下。当前解析为：$full。操作已取消，未改动任何文件。"
    }
    return $full
}

function Initialize-ProjectSystemRoot {
    <#
    .SYNOPSIS
      Create standard library folders under RootPath (idempotent).
      Legacy API: may create _Shared for compatibility when called explicitly.
      V1 structure operations must NOT call this; they use Assert-ProjectSystemV1StructureReady.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RootPath
    )
    $paths = Resolve-ProjectRootPaths -RootPath $RootPath
    foreach ($p in @($paths.Root, $paths.Inbox, $paths.Active, $paths.Archive, $paths.Templates, $paths.Shared)) {
        if (-not (Test-Path -LiteralPath $p)) {
            New-Item -ItemType Directory -Path $p -Force | Out-Null
        }
    }
    return $paths
}

function Assert-ProjectSystemV1StructureReady {
    <#
    .SYNOPSIS
      Fail closed if the V1 core layout is missing or unsafe. Does not create folders or _Shared.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RootPath
    )
    $rootCheck = Test-ProjectSystemRoot -RootPath $RootPath
    if (-not $rootCheck.Ok) {
        throw "项目根目录不符合安全要求：$(@($rootCheck.Problems) -join ' | ')。操作已取消，未改动任何文件。"
    }
    $layout = Test-ProjectSystemV1Layout -RootPath $rootCheck.RootPath
    if (-not $layout.Ok) {
        throw "项目库布局不安全或已损坏：$(@($layout.Problems) -join ' | ')。操作已取消，未改动任何文件。请先修复 00-Inbox、10-Active、90-Archive、_Templates。"
    }
    return Resolve-ProjectRootPaths -RootPath $rootCheck.RootPath
}

function Install-ProjectTemplates {
    <#
    .SYNOPSIS
      Ensure type templates exist under RootPath\_Templates (incremental create-if-missing). Never overwrite existing files.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RootPath
    )
    # Do not call Initialize-ProjectSystemRoot here: that legacy path creates _Shared.
    $paths = Assert-ProjectSystemV1StructureReady -RootPath $RootPath
    $types = @('代码', '写作', '设计', '研究', '学习', '混合')
    $created = @()
    $skipped = @()

    foreach ($type in $types) {
        $tplDir = Join-Path $paths.Templates $type
        if (-not (Test-Path -LiteralPath $tplDir)) {
            New-Item -ItemType Directory -Path $tplDir -Force | Out-Null
        }
        $folders = Get-ProjectTypeFolders -Type $type
        foreach ($f in $folders) {
            $sub = Join-Path $tplDir $f
            if (-not (Test-Path -LiteralPath $sub)) {
                New-Item -ItemType Directory -Path $sub -Force | Out-Null
                $created += $sub
            }
            else {
                $skipped += $sub
            }
        }
        # Marker readme in template (only if missing)
        $marker = Join-Path $tplDir '模板说明.md'
        if (-not (Test-Path -LiteralPath $marker)) {
            $body = @"
# 模板：$type

此目录是「$type」类项目的模板。新建项目时会按此结构复制文件夹。

你可以自由增删子文件夹或添加默认文件；**再次运行安装程序不会覆盖你改过的内容**。
"@
            Set-Content -LiteralPath $marker -Value $body -Encoding UTF8
            $created += $marker
        }
        else {
            $skipped += $marker
        }
    }
    return [pscustomobject]@{ Created = $created; Skipped = $skipped; TemplatesRoot = $paths.Templates }
}

function New-Project {
    <#
    .SYNOPSIS
      Create a new project under RootPath\10-Active using atomic temp-then-rename.
    .OUTPUTS
      PSCustomObject with Path, FolderName, Type, Name on success; throws on failure.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RootPath,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)]
        [ValidateSet('代码', '写作', '设计', '研究', '学习', '混合')]
        [string]$Type,
        [datetime]$Date = (Get-Date)
    )

    $nameCheck = Test-ProjectName -Name $Name
    if (-not $nameCheck.Ok) {
        throw $nameCheck.Message
    }
    $cleanName = $nameCheck.Name
    $folderName = Get-ProjectFolderName -Name $cleanName -Date $Date

    $paths = Assert-ProjectSystemV1StructureReady -RootPath $RootPath
    $active = $paths.Active
    $finalPath = Join-Path $active $folderName
    $finalPath = Assert-PathUnderParent -FullPath $finalPath -ParentPath $active -What '项目最终路径'

    if (Test-Path -LiteralPath $finalPath) {
        throw "项目已存在，拒绝覆盖：`n$finalPath`n`n原目录保持不变。若要新建，请换一个名称，或先归档旧项目。"
    }

    # Unique temp dir under Active parent
    $tempName = ".ps-create-$([guid]::NewGuid().ToString('N'))"
    $tempPath = Join-Path $active $tempName
    $tempPath = Assert-PathUnderParent -FullPath $tempPath -ParentPath $active -What '临时创建目录'

    try {
        New-Item -ItemType Directory -Path $tempPath -Force | Out-Null

        # Ensure default template skeleton exists (never overwrites user template edits)
        Install-ProjectTemplates -RootPath $RootPath | Out-Null

        $tplRoot = $paths.Templates
        $tplDir = Join-Path $tplRoot $Type
        $tplDir = Assert-PathUnderParent -FullPath $tplDir -ParentPath $tplRoot -What '项目模板目录'
        if (-not (Test-Path -LiteralPath $tplDir -PathType Container)) {
            throw "找不到类型「$Type」的模板目录：`n$tplDir`n`n请运行 Install-ProjectSystem.ps1 或检查 _Templates。文件未改动。"
        }

        # Copy template tree into temp project (user extras/default files included)
        Get-ChildItem -LiteralPath $tplDir -Force | ForEach-Object {
            $srcItem = $_.FullName
            $srcItem = Assert-PathUnderParent -FullPath $srcItem -ParentPath $tplDir -What '模板子项'
            # Skip template meta readme — not part of a real project
            if ($_.Name -eq '模板说明.md') { return }
            $destItem = Join-Path $tempPath $_.Name
            $destItem = Assert-PathUnderParent -FullPath $destItem -ParentPath $tempPath -What '项目模板拷贝目标'
            Copy-Item -LiteralPath $srcItem -Destination $destItem -Recurse -Force
        }

        # Guarantee built-in type folders even if user deleted them from template
        foreach ($f in (Get-ProjectTypeFolders -Type $Type)) {
            $sub = Join-Path $tempPath $f
            $sub = Assert-PathUnderParent -FullPath $sub -ParentPath $tempPath -What '类型子目录'
            if (-not (Test-Path -LiteralPath $sub)) {
                New-Item -ItemType Directory -Path $sub -Force | Out-Null
            }
        }

        # Always present
        $tmpDir = Join-Path $tempPath '99-临时文件'
        if (-not (Test-Path -LiteralPath $tmpDir)) {
            New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
        }

        # Always generate per-project 项目说明.md (personalized; not left as template meta)
        $readme = Join-Path $tempPath '项目说明.md'
        $dateStr = $Date.ToString('yyyy-MM-dd')
        $content = @"
# $cleanName

- **类型**：$Type
- **创建日期**：$dateStr
- **文件夹**：$folderName

## 说明

在此记录项目目标、进度和备注。

## 目录约定

- ``99-临时文件``：可随时清理的临时内容
- 其他子目录与默认文件从「$Type」模板复制；可在 _Templates 中修改模板
"@
        Set-Content -LiteralPath $readme -Value $content -Encoding UTF8

        # Re-check destination before rename (race safety)
        if (Test-Path -LiteralPath $finalPath) {
            throw "项目已存在，拒绝覆盖：`n$finalPath`n`n原目录保持不变。"
        }

        # Atomic-ish: rename temp to final name
        Rename-Item -LiteralPath $tempPath -NewName $folderName
        $tempPath = $null  # mark cleaned via rename

        $resolved = Assert-PathUnderParent -FullPath $finalPath -ParentPath $active -What '新建项目'
        return [pscustomobject]@{
            Ok         = $true
            Path       = $resolved
            FolderName = $folderName
            Name       = $cleanName
            Type       = $Type
            Message    = "项目已创建：`n$resolved"
        }
    }
    catch {
        # Only clean the temp dir we created this round
        if ($tempPath -and (Test-Path -LiteralPath $tempPath)) {
            $safeTemp = Assert-PathUnderParent -FullPath $tempPath -ParentPath $active -What '待清理临时目录'
            # Only remove if still named as our temp pattern
            $leaf = Split-Path -Leaf $safeTemp
            if ($leaf -like '.ps-create-*') {
                Remove-Item -LiteralPath $safeTemp -Recurse -Force -ErrorAction Stop
            }
        }
        throw
    }
}

function Get-ActiveProjects {
    <#
    .SYNOPSIS
      List direct child directories of RootPath\10-Active.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RootPath
    )
    $paths = Resolve-ProjectRootPaths -RootPath $RootPath
    if (-not (Test-Path -LiteralPath $paths.Active)) {
        return @()
    }
    Get-ChildItem -LiteralPath $paths.Active -Directory -ErrorAction Stop |
        Where-Object { $_.Name -notlike '.ps-create-*' } |
        Sort-Object Name |
        ForEach-Object {
            [pscustomobject]@{
                Name = $_.Name
                Path = $_.FullName
            }
        }
}

function Test-IsBatchArchiveContainerName {
    <#
    .SYNOPSIS
      True for legacy bulk-archive containers such as 桌面归档-2026-08-08.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name)
    return $Name -match '^桌面归档-\d{4}-\d{2}-\d{2}$'
}

function Get-RelativePathUnderRoot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FullPath,
        [Parameter(Mandatory)][string]$RootPath
    )
    $full = [System.IO.Path]::GetFullPath($FullPath).TrimEnd('\', '/')
    $root = [System.IO.Path]::GetFullPath($RootPath).TrimEnd('\', '/')
    $prefix = $root + [IO.Path]::DirectorySeparatorChar
    if ($full.Equals($root, [StringComparison]::OrdinalIgnoreCase)) {
        return ''
    }
    if (-not $full.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "路径不在根之下：full=$full root=$root"
    }
    return $full.Substring($prefix.Length)
}

function Resolve-ProjectReparseTarget {
    <#
    .SYNOPSIS
      Resolve a reparse Target into its semantic absolute destination.
      Relative Targets are relative to the reparse point's parent, never process CWD.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$LinkPath,
        [Parameter(Mandatory)][string]$RawTarget
    )

    if ([string]::IsNullOrWhiteSpace($RawTarget)) {
        throw "联接缺少 RawTarget：$LinkPath"
    }

    try {
        $linkFull = [System.IO.Path]::GetFullPath($LinkPath)
        if ([System.IO.Path]::IsPathRooted($RawTarget)) {
            $resolved = [System.IO.Path]::GetFullPath($RawTarget)
        }
        else {
            $linkParent = Split-Path -Parent $linkFull
            $resolved = [System.IO.Path]::GetFullPath((Join-Path $linkParent $RawTarget))
        }
        return $resolved.TrimEnd('\', '/')
    }
    catch {
        throw "联接 Target 无法解析：Link=$LinkPath RawTarget=$RawTarget — $($_.Exception.Message)"
    }
}

function Assert-SupportedProjectReparseLinkType {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$LinkType,
        [Parameter(Mandatory)][string]$LinkPath
    )

    if ($LinkType -notin @('Junction', 'SymbolicLink')) {
        throw "不支持的目录联接类型，操作取消：$LinkPath（LinkType=$LinkType）"
    }
}

function Get-ProjectReparseMoveSpec {
    <#
    .SYNOPSIS
      Produce the raw Target to create at destination and its expected semantic destination.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Inventory,
        [Parameter(Mandatory)][string]$DestRoot
    )

    $dest = [System.IO.Path]::GetFullPath($DestRoot).TrimEnd('\', '/')
    $rawTarget = [string]$Inventory.RawTarget
    if ([string]::IsNullOrWhiteSpace($rawTarget)) {
        throw "联接清单缺少 RawTarget：$($Inventory.RelativePath)"
    }

    if ($Inventory.IsInternal) {
        $expectedTarget = if ([string]::IsNullOrEmpty([string]$Inventory.InternalTargetRelative)) {
            $dest
        }
        else {
            [System.IO.Path]::GetFullPath((Join-Path $dest $Inventory.InternalTargetRelative)).TrimEnd('\', '/')
        }
        # A relative internal target remains relative to its moved link parent.
        $newRawTarget = if ([System.IO.Path]::IsPathRooted($rawTarget)) { $expectedTarget } else { $rawTarget }
    }
    else {
        $expectedTarget = [System.IO.Path]::GetFullPath([string]$Inventory.Target).TrimEnd('\', '/')
        # A relative external target would resolve differently after a parent move, so pin it.
        $newRawTarget = if ([System.IO.Path]::IsPathRooted($rawTarget)) { $rawTarget } else { $expectedTarget }
    }

    return [pscustomobject]@{
        RawTarget      = $newRawTarget
        ExpectedTarget = $expectedTarget
    }
}

function Get-ProjectFileManifest {
    <#
    .SYNOPSIS
      Ordinary-file inventory under project root (does not follow reparse points).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ProjectRoot)

    $root = [System.IO.Path]::GetFullPath($ProjectRoot).TrimEnd('\', '/')
    $fileCount = 0
    $byteCount = [int64]0
    $sigs = [System.Collections.Generic.List[string]]::new()
    $stack = [System.Collections.Generic.Stack[string]]::new()
    $stack.Push($root)

    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        try {
            $entries = [System.IO.Directory]::EnumerateFileSystemEntries($dir)
        }
        catch {
            throw "无法枚举项目目录：$dir — $($_.Exception.Message)"
        }
        foreach ($p in $entries) {
            try {
                $attr = [System.IO.File]::GetAttributes($p)
            }
            catch {
                throw "无法读取项目路径属性：$p — $($_.Exception.Message)"
            }
            $isReparse = ($attr -band [System.IO.FileAttributes]::ReparsePoint) -ne 0
            $isDir = ($attr -band [System.IO.FileAttributes]::Directory) -ne 0
            if ($isDir) {
                if (-not $isReparse) {
                    $stack.Push($p)
                }
            }
            elseif (-not $isReparse) {
                $fileCount++
                $len = [int64]0
                try { $len = ([System.IO.FileInfo]$p).Length }
                catch { throw "无法读取文件长度：$p — $($_.Exception.Message)" }
                $byteCount += [Math]::Max([int64]0, $len)
                $rel = Get-RelativePathUnderRoot -FullPath $p -RootPath $root
                $sigs.Add(('{0}|{1}' -f $rel.Replace('/', '\'), $len))
            }
        }
    }

    $sorted = @($sigs | Sort-Object)
    return [pscustomobject]@{
        FileCount  = $fileCount
        ByteCount  = $byteCount
        Signatures = $sorted
    }
}

function Get-ProjectReparseInventory {
    <#
    .SYNOPSIS
      List all directory reparse points under project root (no follow).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ProjectRoot)

    $root = [System.IO.Path]::GetFullPath($ProjectRoot).TrimEnd('\', '/')
    $rootPrefix = $root + [IO.Path]::DirectorySeparatorChar
    $list = [System.Collections.Generic.List[object]]::new()
    $stack = [System.Collections.Generic.Stack[string]]::new()
    $stack.Push($root)

    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        try {
            $entries = [System.IO.Directory]::EnumerateFileSystemEntries($dir)
        }
        catch {
            throw "无法枚举项目目录：$dir — $($_.Exception.Message)"
        }
        foreach ($p in $entries) {
            try {
                $attr = [System.IO.File]::GetAttributes($p)
            }
            catch {
                throw "无法读取项目路径属性：$p — $($_.Exception.Message)"
            }
            $isReparse = ($attr -band [System.IO.FileAttributes]::ReparsePoint) -ne 0
            $isDir = ($attr -band [System.IO.FileAttributes]::Directory) -ne 0
            if (-not $isDir) { continue }

            if ($isReparse) {
                $rawTarget = $null
                $linkType = $null
                try {
                    $item = Get-Item -LiteralPath $p -Force
                    $linkType = [string]$item.LinkType
                    if ($item.Target) {
                        $rawTarget = if ($item.Target -is [array]) { [string]$item.Target[0] } else { [string]$item.Target }
                    }
                }
                catch {
                    throw "无法读取联接：$p — $($_.Exception.Message)"
                }
                Assert-SupportedProjectReparseLinkType -LinkType $linkType -LinkPath $p
                if ([string]::IsNullOrWhiteSpace($rawTarget)) {
                    throw "联接缺少 Target：$p（LinkType=$linkType）。操作取消，文件未动。"
                }
                $targetFull = Resolve-ProjectReparseTarget -LinkPath $p -RawTarget $rawTarget

                $isInternal = $targetFull.Equals($root, [StringComparison]::OrdinalIgnoreCase) -or
                    $targetFull.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)
                $internalRel = $null
                if ($isInternal) {
                    if ($targetFull.Equals($root, [StringComparison]::OrdinalIgnoreCase)) {
                        $internalRel = ''
                    }
                    else {
                        $internalRel = $targetFull.Substring($rootPrefix.Length)
                    }
                }
                else {
                    if (-not (Test-Path -LiteralPath $targetFull)) {
                        throw "项目内联接指向外部路径，但目标不存在：`n联接：$p`nTarget：$targetFull`n`n操作取消，文件未动。"
                    }
                }

                $rel = Get-RelativePathUnderRoot -FullPath $p -RootPath $root
                $list.Add([pscustomobject]@{
                        RelativePath           = $rel
                        RawTarget              = $rawTarget
                        Target                 = $targetFull
                        LinkType               = $linkType
                        IsInternal             = $isInternal
                        InternalTargetRelative = $internalRel
                    })
            }
            else {
                $stack.Push($p)
            }
        }
    }

    return @($list)
}

function Set-ProjectJunctionTarget {
    <#
    .SYNOPSIS
      Replace or recreate a supported directory reparse point (link only).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$JunctionPath,
        [Parameter(Mandatory)][string]$NewTarget,
        [string]$LinkType = '',
        [string]$ExpectedTarget = ''
    )

    $jp = [System.IO.Path]::GetFullPath($JunctionPath)
    if (-not [string]::IsNullOrWhiteSpace($LinkType)) {
        Assert-SupportedProjectReparseLinkType -LinkType $LinkType -LinkPath $jp
    }
    $newTargetFull = Resolve-ProjectReparseTarget -LinkPath $jp -RawTarget $NewTarget
    if (-not [string]::IsNullOrWhiteSpace($ExpectedTarget)) {
        $expectedTargetFull = [System.IO.Path]::GetFullPath($ExpectedTarget).TrimEnd('\', '/')
        if (-not $newTargetFull.Equals($expectedTargetFull, [StringComparison]::OrdinalIgnoreCase)) {
            throw "联接 Target 语义不一致，拒绝替换：$jp（RawTarget=$NewTarget，期望=$expectedTargetFull，实际=$newTargetFull）"
        }
    }
    if (-not (Test-Path -LiteralPath $newTargetFull)) {
        throw "无法创建联接：目标不存在：$newTargetFull"
    }

    $linkExists = $false
    $attr = $null
    try {
        $attr = [System.IO.File]::GetAttributes($jp)
        $linkExists = $true
    }
    catch [System.IO.FileNotFoundException] { }
    catch [System.IO.DirectoryNotFoundException] { }
    catch {
        throw "无法读取联接属性：$jp — $($_.Exception.Message)"
    }

    $existingLinkType = ''
    if ($linkExists) {
        if (($attr -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
            throw "路径不是联接，拒绝删除：$jp"
        }
        try {
            $existingLinkType = [string](Get-Item -LiteralPath $jp -Force -ErrorAction Stop).LinkType
        }
        catch {
            throw "无法读取联接类型：$jp — $($_.Exception.Message)"
        }
        if ([string]::IsNullOrWhiteSpace($existingLinkType)) {
            throw "联接缺少 LinkType，拒绝替换：$jp"
        }
        Assert-SupportedProjectReparseLinkType -LinkType $existingLinkType -LinkPath $jp
        if (-not [string]::IsNullOrWhiteSpace($LinkType) -and -not $existingLinkType.Equals($LinkType, [StringComparison]::OrdinalIgnoreCase)) {
            throw "联接类型不一致，拒绝替换：$jp（当前=$existingLinkType，期望=$LinkType）"
        }
    }

    $typeToCreate = if ([string]::IsNullOrWhiteSpace($LinkType)) { $existingLinkType } else { $LinkType }
    Assert-SupportedProjectReparseLinkType -LinkType $typeToCreate -LinkPath $jp
    if ($linkExists) {
        [System.IO.Directory]::Delete($jp)
    }
    switch ($typeToCreate) {
        'Junction' {
            New-Item -ItemType Junction -Path $jp -Target $NewTarget -ErrorAction Stop | Out-Null
            break
        }
        'SymbolicLink' {
            New-Item -ItemType SymbolicLink -Path $jp -Target $NewTarget -ErrorAction Stop | Out-Null
            break
        }
    }
}

function Assert-ProjectDirectorySymbolicLinkCapability {
    <#
    .SYNOPSIS
      Prove that this process can create a directory SymbolicLink without touching project data.
    #>
    [CmdletBinding()]
    param()

    $tempRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath()).TrimEnd('\', '/')
    $fixtureRoot = [System.IO.Path]::GetFullPath((Join-Path $tempRoot ('ProjectSystem-SymbolicLinkPreflight-' + [guid]::NewGuid().ToString('N'))))
    $tempPrefix = $tempRoot + [System.IO.Path]::DirectorySeparatorChar
    if (-not $fixtureRoot.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "目录 SymbolicLink 创建预检失败：临时验证路径越界：$fixtureRoot"
    }

    $targetPath = Join-Path $fixtureRoot 'target'
    $linkPath = Join-Path $fixtureRoot 'link'
    $probeError = $null
    $cleanupError = $null
    try {
        New-Item -ItemType Directory -Path $fixtureRoot, $targetPath -Force -ErrorAction Stop | Out-Null
        New-Item -ItemType SymbolicLink -Path $linkPath -Target $targetPath -ErrorAction Stop | Out-Null
        $attr = [System.IO.File]::GetAttributes($linkPath)
        if (($attr -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
            throw "预检创建的路径不是重解析点：$linkPath"
        }
        $linkType = [string](Get-Item -LiteralPath $linkPath -Force -ErrorAction Stop).LinkType
        if (-not $linkType.Equals('SymbolicLink', [StringComparison]::OrdinalIgnoreCase)) {
            throw "预检创建的路径类型不是 SymbolicLink：$linkPath（LinkType=$linkType）"
        }
    }
    catch {
        $probeError = $_
    }
    finally {
        try {
            $linkExists = $false
            try {
                $linkAttr = [System.IO.File]::GetAttributes($linkPath)
                $linkExists = $true
            }
            catch [System.IO.FileNotFoundException] { }
            catch [System.IO.DirectoryNotFoundException] { }
            if ($linkExists) {
                if (($linkAttr -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
                    throw "预检清理拒绝删除非联接路径：$linkPath"
                }
                [System.IO.Directory]::Delete($linkPath)
            }
            if ([System.IO.Directory]::Exists($targetPath)) {
                [System.IO.Directory]::Delete($targetPath)
            }
            if ([System.IO.Directory]::Exists($fixtureRoot)) {
                [System.IO.Directory]::Delete($fixtureRoot)
            }
        }
        catch {
            $cleanupError = $_
        }
    }

    if ($cleanupError) {
        throw "目录 SymbolicLink 创建预检失败：临时验证清理失败：$($cleanupError.Exception.Message)"
    }
    if ($probeError) {
        throw "目录 SymbolicLink 创建预检失败：$($probeError.Exception.Message)"
    }
}

function Get-ProjectReparseState {
    <#
    .SYNOPSIS
      Inspect a reparse point without changing it and compare it with inventory state.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$LinkPath,
        [Parameter(Mandatory)]$Expected
    )

    $state = [ordered]@{
        Exists                 = $false
        IsReparse              = $false
        LinkType               = ''
        RawTarget              = ''
        Target                 = ''
        TargetExists           = $false
        TargetResolutionError  = ''
        MatchesExpected        = $false
    }
    try {
        $attr = [System.IO.File]::GetAttributes($LinkPath)
        $state.Exists = $true
    }
    catch [System.IO.FileNotFoundException] {
        return [pscustomobject]$state
    }
    catch [System.IO.DirectoryNotFoundException] {
        return [pscustomobject]$state
    }
    catch {
        throw "无法读取回滚联接属性：$LinkPath — $($_.Exception.Message)"
    }

    if (($attr -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
        return [pscustomobject]$state
    }
    $state.IsReparse = $true
    try {
        $item = Get-Item -LiteralPath $LinkPath -Force -ErrorAction Stop
        $state.LinkType = [string]$item.LinkType
        if ($item.Target -is [array]) {
            $state.RawTarget = [string]$item.Target[0]
        }
        else {
            $state.RawTarget = [string]$item.Target
        }
    }
    catch {
        throw "无法读取回滚联接：$LinkPath — $($_.Exception.Message)"
    }

    if (-not [string]::IsNullOrWhiteSpace($state.RawTarget)) {
        try {
            $state.Target = Resolve-ProjectReparseTarget -LinkPath $LinkPath -RawTarget $state.RawTarget
            $state.TargetExists = Test-Path -LiteralPath $state.Target
        }
        catch {
            $state.TargetResolutionError = $_.Exception.Message
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($state.LinkType) -and
        -not [string]::IsNullOrWhiteSpace($state.RawTarget) -and
        -not [string]::IsNullOrWhiteSpace($state.Target) -and
        ([string]$state.LinkType).Equals([string]$Expected.LinkType, [StringComparison]::OrdinalIgnoreCase) -and
        ([string]$state.RawTarget -ceq [string]$Expected.RawTarget) -and
        ([string]$state.Target).Equals([string]$Expected.Target, [StringComparison]::OrdinalIgnoreCase) -and
        $state.TargetExists) {
        $state.MatchesExpected = $true
    }
    return [pscustomobject]$state
}

function Invoke-SafeProjectMove {
    <#
    .SYNOPSIS
      Move a project directory with junction retargeting and full rollback on failure.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$DestPath,
        [Parameter(Mandatory)][string]$SourceParent,
        [Parameter(Mandatory)][string]$DestParent
    )

    $source = Assert-PathUnderParent -FullPath $SourcePath -ParentPath $SourceParent -What '移动源'
    $dest = [System.IO.Path]::GetFullPath($DestPath)
    $dest = Assert-PathUnderParent -FullPath $dest -ParentPath $DestParent -What '移动目标'

    if (-not (Test-Path -LiteralPath $source -PathType Container)) {
        throw "源项目不存在：`n$source`n`n文件未动。"
    }
    $srcAttr = [System.IO.File]::GetAttributes($source)
    if (($srcAttr -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "源路径本身是联接/重解析点，拒绝移动：`n$source`n`n文件未动。"
    }
    if (Test-Path -LiteralPath $dest) {
        throw "目标已存在，拒绝覆盖：`n$dest`n`n源项目保持原位，未做任何移动：`n$source"
    }

    $sourceParentResolved = [System.IO.Path]::GetFullPath((Split-Path -Parent $source)).TrimEnd('\', '/')
    $sourceParentFull = [System.IO.Path]::GetFullPath($SourceParent).TrimEnd('\', '/')
    if (-not $sourceParentResolved.Equals($sourceParentFull, [StringComparison]::OrdinalIgnoreCase)) {
        throw "源不是允许父目录的直接子项。操作取消，文件未动。`n源：$source`n父：$sourceParentFull"
    }

    $beforeManifest = Get-ProjectFileManifest -ProjectRoot $source
    $beforeReparse = @(Get-ProjectReparseInventory -ProjectRoot $source)
    $beforeJunctionCount = $beforeReparse.Count

    $destRoot = [System.IO.Path]::GetFullPath($dest).TrimEnd('\', '/')
    $forwardReparsePlan = [System.Collections.Generic.List[object]]::new()
    $forwardMutationAttempts = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $moved = $false
    try {
        foreach ($j in $beforeReparse) {
            $moveSpec = Get-ProjectReparseMoveSpec -Inventory $j -DestRoot $destRoot
            $forwardReparsePlan.Add([pscustomobject]@{
                    Inventory          = $j
                    MoveSpec           = $moveSpec
                    RequiresRecreation = -not ([string]$moveSpec.RawTarget -ceq [string]$j.RawTarget)
                })
        }
        $requiresSymbolicLinkRecreation = @($forwardReparsePlan | Where-Object {
                $_.RequiresRecreation -and ([string]$_.Inventory.LinkType).Equals('SymbolicLink', [StringComparison]::OrdinalIgnoreCase)
            }).Count -gt 0
        if ($requiresSymbolicLinkRecreation) {
            Assert-ProjectDirectorySymbolicLinkCapability
        }

        Move-Item -LiteralPath $source -Destination $dest -ErrorAction Stop
        $moved = $true

        if (-not (Test-Path -LiteralPath $dest -PathType Container)) {
            throw "移动后目标不存在：$dest"
        }
        if (Test-Path -LiteralPath $source) {
            throw "移动后源仍存在，可能未完全移动。源：$source 目标：$dest"
        }

        foreach ($planEntry in $forwardReparsePlan) {
            $j = $planEntry.Inventory
            $moveSpec = $planEntry.MoveSpec
            $jPath = Join-Path $destRoot $j.RelativePath
            $jPath = Assert-PathUnderParent -FullPath $jPath -ParentPath $destRoot -What '联接路径'
            try {
                $jAttr = [System.IO.File]::GetAttributes($jPath)
            }
            catch {
                throw "移动后找不到联接：$jPath（原相对路径 $($j.RelativePath)）— $($_.Exception.Message)"
            }
            if (($jAttr -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
                throw "移动后路径不再是联接：$jPath（原相对路径 $($j.RelativePath)）"
            }

            if ($j.IsInternal) {
                Assert-PathUnderParent -FullPath $moveSpec.ExpectedTarget -ParentPath $destRoot -What '内部联接新目标' | Out-Null
            }
            if (-not (Test-Path -LiteralPath $moveSpec.ExpectedTarget)) {
                throw "联接移动后语义 Target 不存在：联接=$jPath Target=$($moveSpec.ExpectedTarget)"
            }
            if (-not $planEntry.RequiresRecreation) {
                # Relative internal and absolute external targets remain semantically stable without recreation.
                continue
            }
            $forwardMutationAttempts.Add([string]$j.RelativePath) | Out-Null
            Set-ProjectJunctionTarget -JunctionPath $jPath -NewTarget $moveSpec.RawTarget -ExpectedTarget $moveSpec.ExpectedTarget -LinkType $j.LinkType
        }

        $afterManifest = Get-ProjectFileManifest -ProjectRoot $dest
        if ($afterManifest.FileCount -ne $beforeManifest.FileCount -or $afterManifest.ByteCount -ne $beforeManifest.ByteCount) {
            throw "移动后普通文件数量/字节不一致：前 files=$($beforeManifest.FileCount) bytes=$($beforeManifest.ByteCount)；后 files=$($afterManifest.FileCount) bytes=$($afterManifest.ByteCount)"
        }
        if ($afterManifest.Signatures.Count -ne $beforeManifest.Signatures.Count) {
            throw '移动后相对路径清单长度不一致。'
        }
        for ($i = 0; $i -lt $beforeManifest.Signatures.Count; $i++) {
            if ($beforeManifest.Signatures[$i] -ne $afterManifest.Signatures[$i]) {
                throw "移动后相对路径/大小不一致：期望 $($beforeManifest.Signatures[$i]) 实际 $($afterManifest.Signatures[$i])"
            }
        }

        $afterReparse = @(Get-ProjectReparseInventory -ProjectRoot $dest)
        if ($afterReparse.Count -ne $beforeJunctionCount) {
            throw "移动后联接数量变化：前 $beforeJunctionCount 后 $($afterReparse.Count)"
        }
        foreach ($expected in $beforeReparse) {
            $matches = @($afterReparse | Where-Object { $_.RelativePath -ieq $expected.RelativePath })
            if ($matches.Count -ne 1) {
                throw "移动后联接路径不匹配：$($expected.RelativePath) matches=$($matches.Count)"
            }
            $actual = $matches[0]
            $moveSpec = Get-ProjectReparseMoveSpec -Inventory $expected -DestRoot $destRoot
            if (-not ([string]$actual.LinkType).Equals([string]$expected.LinkType, [StringComparison]::OrdinalIgnoreCase)) {
                throw "移动后联接类型不匹配：$($expected.RelativePath) 期望=$($expected.LinkType) 实际=$($actual.LinkType)"
            }
            if (-not ([string]$actual.RawTarget -ceq [string]$moveSpec.RawTarget)) {
                throw "移动后联接 RawTarget 不匹配：$($expected.RelativePath) 期望=$($moveSpec.RawTarget) 实际=$($actual.RawTarget)"
            }
            if (-not ([string]$actual.Target).Equals([string]$moveSpec.ExpectedTarget, [StringComparison]::OrdinalIgnoreCase)) {
                throw "移动后联接 Target 不匹配：$($expected.RelativePath) 期望=$($moveSpec.ExpectedTarget) 实际=$($actual.Target)"
            }
            if (-not (Test-Path -LiteralPath $actual.Target)) {
                throw "移动后联接 Target 不存在：联接=$($actual.RelativePath) Target=$($actual.Target)"
            }
        }

        return [pscustomobject]@{
            Ok            = $true
            Source        = $source
            Path          = $dest
            FileCount     = $afterManifest.FileCount
            ByteCount     = $afterManifest.ByteCount
            JunctionCount = $afterReparse.Count
        }
    }
    catch {
        $err = $_
        if (-not $moved) {
            $sourceStillExists = Test-Path -LiteralPath $source -PathType Container
            $destStillAbsent = -not (Test-Path -LiteralPath $dest)
            if ($sourceStillExists -and $destStillAbsent) {
                throw "安全移动失败，移动未完成，源项目仍在原位。`n$($err.Exception.Message)`n源：$source`n目标：$dest"
            }
            throw "ROLLBACK-FAILED: 移动操作报错后无法证明文件状态。请立即人工检查。`n原始错误：$($err.Exception.Message)`n源：$source`n目标：$dest"
        }

        try {
            if (-not (Test-Path -LiteralPath $dest -PathType Container)) {
                throw "回滚前目标项目不存在：$dest"
            }
            if (Test-Path -LiteralPath $source) {
                throw "回滚前源项目已存在，无法证明移动状态：$source"
            }

            $sourceParentDir = Split-Path -Parent $source
            if (-not (Test-Path -LiteralPath $sourceParentDir)) {
                New-Item -ItemType Directory -Path $sourceParentDir -Force | Out-Null
            }

            # Move the project home before restoring its original internal targets.
            Move-Item -LiteralPath $dest -Destination $source -ErrorAction Stop
            if (-not (Test-Path -LiteralPath $source -PathType Container)) {
                throw "回滚后源项目不存在：$source"
            }
            if (Test-Path -LiteralPath $dest) {
                throw "回滚后目标项目仍存在：$dest"
            }

            $sourceRootRb = [System.IO.Path]::GetFullPath($source).TrimEnd('\', '/')
            foreach ($j in $beforeReparse) {
                $jPath = Join-Path $sourceRootRb $j.RelativePath
                $jPath = Assert-PathUnderParent -FullPath $jPath -ParentPath $sourceRootRb -What '回滚联接路径'
                if (-not (Test-Path -LiteralPath $j.Target)) {
                    throw "回滚后联接原 Target 不存在：联接=$jPath Target=$($j.Target)"
                }
                $state = Get-ProjectReparseState -LinkPath $jPath -Expected $j
                if ($state.MatchesExpected) {
                    # An untouched external-absolute or internal-relative link is already safe.
                    continue
                }
                $wasForwardMutationAttempted = $forwardMutationAttempts.Contains([string]$j.RelativePath)
                $needsRepair = $wasForwardMutationAttempted -or -not $state.Exists -or -not $state.MatchesExpected
                if (-not $needsRepair) {
                    continue
                }
                Set-ProjectJunctionTarget -JunctionPath $jPath -NewTarget $j.RawTarget -ExpectedTarget $j.Target -LinkType $j.LinkType
            }

            $rollbackManifest = Get-ProjectFileManifest -ProjectRoot $source
            if ($rollbackManifest.FileCount -ne $beforeManifest.FileCount -or $rollbackManifest.ByteCount -ne $beforeManifest.ByteCount) {
                throw "回滚后普通文件数量/字节不一致：前 files=$($beforeManifest.FileCount) bytes=$($beforeManifest.ByteCount)；后 files=$($rollbackManifest.FileCount) bytes=$($rollbackManifest.ByteCount)"
            }
            if ($rollbackManifest.Signatures.Count -ne $beforeManifest.Signatures.Count) {
                throw '回滚后普通文件相对路径清单长度不一致。'
            }
            for ($i = 0; $i -lt $beforeManifest.Signatures.Count; $i++) {
                if ($beforeManifest.Signatures[$i] -ne $rollbackManifest.Signatures[$i]) {
                    throw "回滚后相对路径/大小不一致：期望 $($beforeManifest.Signatures[$i]) 实际 $($rollbackManifest.Signatures[$i])"
                }
            }

            $rollbackReparse = @(Get-ProjectReparseInventory -ProjectRoot $source)
            if ($rollbackReparse.Count -ne $beforeJunctionCount) {
                throw "回滚后联接数量变化：前 $beforeJunctionCount 后 $($rollbackReparse.Count)"
            }
            foreach ($expected in $beforeReparse) {
                $matches = @($rollbackReparse | Where-Object { $_.RelativePath -ieq $expected.RelativePath })
                if ($matches.Count -ne 1) {
                    throw "回滚后联接路径不匹配：$($expected.RelativePath) matches=$($matches.Count)"
                }
                $actual = $matches[0]
                if (-not ([string]$actual.LinkType).Equals([string]$expected.LinkType, [StringComparison]::OrdinalIgnoreCase)) {
                    throw "回滚后联接类型不匹配：$($expected.RelativePath) 期望=$($expected.LinkType) 实际=$($actual.LinkType)"
                }
                if (-not ([string]$actual.RawTarget -ceq [string]$expected.RawTarget)) {
                    throw "回滚后联接 RawTarget 不匹配：$($expected.RelativePath) 期望=$($expected.RawTarget) 实际=$($actual.RawTarget)"
                }
                if (-not ([string]$actual.Target).Equals([string]$expected.Target, [StringComparison]::OrdinalIgnoreCase)) {
                    throw "回滚后联接 Target 不匹配：$($expected.RelativePath) 期望=$($expected.Target) 实际=$($actual.Target)"
                }
                if (-not (Test-Path -LiteralPath $actual.Target)) {
                    throw "回滚后联接 Target 不存在：$($expected.RelativePath) Target=$($actual.Target)"
                }
            }
        }
        catch {
            throw "ROLLBACK-FAILED: 移动失败，且无法证明回滚完整。请立即人工检查。`n原始错误：$($err.Exception.Message)`n回滚/验证错误：$($_.Exception.Message)`n原源：$source`n目标：$dest"
        }

        throw "安全移动失败；回滚验证完成，项目已恢复到原位。`n$($err.Exception.Message)`n源：$source`n目标：$dest"
    }
}

function Get-ArchivedProjects {
    <#
    .SYNOPSIS
      List ordinary archived projects under 90-Archive\<year>\.
      Expands legacy batch containers (桌面归档-yyyy-MM-dd) into direct child projects.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RootPath
    )
    $paths = Resolve-ProjectRootPaths -RootPath $RootPath
    $archive = $paths.Archive
    if (-not (Test-Path -LiteralPath $archive)) {
        return @()
    }

    $results = [System.Collections.Generic.List[object]]::new()
    $yearDirs = Get-ChildItem -LiteralPath $archive -Directory -ErrorAction Stop |
        Where-Object {
            -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
            $_.Name -match '^\d{4}$'
        } |
        Sort-Object Name

    foreach ($yearDir in $yearDirs) {
        $year = $yearDir.Name
        $children = Get-ChildItem -LiteralPath $yearDir.FullName -Directory -ErrorAction Stop |
            Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
            Sort-Object Name

        foreach ($child in $children) {
            if (Test-IsBatchArchiveContainerName -Name $child.Name) {
                $inner = Get-ChildItem -LiteralPath $child.FullName -Directory -ErrorAction Stop |
                    Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
                    Sort-Object Name
                foreach ($proj in $inner) {
                    $full = [System.IO.Path]::GetFullPath($proj.FullName)
                    Assert-PathUnderParent -FullPath $full -ParentPath $archive -What '归档项目' | Out-Null
                    $parentOk = [System.IO.Path]::GetFullPath((Split-Path -Parent $full)).TrimEnd('\', '/')
                    $containerFull = [System.IO.Path]::GetFullPath($child.FullName).TrimEnd('\', '/')
                    if (-not $parentOk.Equals($containerFull, [StringComparison]::OrdinalIgnoreCase)) {
                        continue
                    }
                    $rel = Get-RelativePathUnderRoot -FullPath $full -RootPath $archive
                    if ($rel -match '(^|[\\/])\.\.([\\/]|$)') {
                        throw "归档相对路径含穿越，已中止：$rel"
                    }
                    $results.Add([pscustomobject]@{
                            Name         = $proj.Name
                            DisplayName  = ('{0}  [{1}]' -f $proj.Name, $rel)
                            RelativePath = $rel
                            Path         = $full
                            Year         = $year
                            InContainer  = $true
                            Container    = $child.Name
                        })
                }
            }
            else {
                $full = [System.IO.Path]::GetFullPath($child.FullName)
                Assert-PathUnderParent -FullPath $full -ParentPath $archive -What '归档项目' | Out-Null
                $parentOk = [System.IO.Path]::GetFullPath((Split-Path -Parent $full)).TrimEnd('\', '/')
                $yearFull = [System.IO.Path]::GetFullPath($yearDir.FullName).TrimEnd('\', '/')
                if (-not $parentOk.Equals($yearFull, [StringComparison]::OrdinalIgnoreCase)) {
                    continue
                }
                $rel = Get-RelativePathUnderRoot -FullPath $full -RootPath $archive
                if ($rel -match '(^|[\\/])\.\.([\\/]|$)') {
                    throw "归档相对路径含穿越，已中止：$rel"
                }
                $results.Add([pscustomobject]@{
                        Name         = $child.Name
                        DisplayName  = ('{0}  [{1}]' -f $child.Name, $rel)
                        RelativePath = $rel
                        Path         = $full
                        Year         = $year
                        InContainer  = $false
                        Container    = $null
                    })
            }
        }
    }

    return @($results | Sort-Object RelativePath)
}

function Resolve-ArchivedProjectPath {
    <#
    .SYNOPSIS
      Validate RelativePath against Get-ArchivedProjects allow-list and resolve full path.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RootPath,
        [Parameter(Mandatory)][string]$RelativePath
    )
    if ([string]::IsNullOrWhiteSpace($RelativePath)) {
        throw '未指定归档项目相对路径。操作取消，文件未动。'
    }
    $rel = $RelativePath.Trim().TrimStart('\', '/')
    if ($rel -match '(^|[\\/])\.\.([\\/]|$)' -or $rel -eq '.' -or $rel -eq '..') {
        throw "非法相对路径（路径穿越）：$RelativePath。操作取消，文件未动。"
    }
    if ($rel -match '^[\\/]' -or $rel -match '^[A-Za-z]:') {
        throw "非法相对路径（绝对路径）：$RelativePath。操作取消，文件未动。"
    }

    $paths = Resolve-ProjectRootPaths -RootPath $RootPath
    $archive = $paths.Archive
    $full = [System.IO.Path]::GetFullPath((Join-Path $archive $rel))
    $full = Assert-PathUnderParent -FullPath $full -ParentPath $archive -What '归档项目路径'

    $allowed = @(Get-ArchivedProjects -RootPath $RootPath)
    $match = $allowed | Where-Object {
        $_.RelativePath.Equals($rel, [StringComparison]::OrdinalIgnoreCase) -or
        [System.IO.Path]::GetFullPath($_.Path).Equals($full, [StringComparison]::OrdinalIgnoreCase)
    } | Select-Object -First 1

    if (-not $match) {
        throw "路径不是合法的已归档项目（拒绝年份目录、容器本身、根目录及项目内部子目录）：`n$rel`n`n操作取消，文件未动。"
    }

    if (-not (Test-Path -LiteralPath $full -PathType Container)) {
        throw "归档项目文件夹不存在：`n$full`n`n文件未动。"
    }
    $attr = [System.IO.File]::GetAttributes($full)
    if (($attr -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "归档路径是联接，拒绝作为项目移动：`n$full"
    }

    return [pscustomobject]@{
        Name         = $match.Name
        RelativePath = $match.RelativePath
        Path         = $full
        Year         = $match.Year
        ArchiveRoot  = $archive
        ParentPath   = [System.IO.Path]::GetFullPath((Split-Path -Parent $full))
    }
}

function Move-ProjectToArchive {
    <#
    .SYNOPSIS
      Move a direct child of 10-Active into 90-Archive\<year>. Never overwrite.
      Junction-safe with rollback.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RootPath,
        [Parameter(Mandatory)][string]$ProjectFolderName,
        [datetime]$Date = (Get-Date)
    )

    if ([string]::IsNullOrWhiteSpace($ProjectFolderName)) {
        throw '未指定要归档的项目。请先选择一个正在进行的项目。'
    }

    $leaf = $ProjectFolderName.Trim()
    if ($leaf -match '[\\/]' -or $leaf -eq '.' -or $leaf -eq '..' -or $leaf -match '\.\.') {
        throw "非法的项目文件夹名：「$leaf」。只能归档 10-Active 下的直接子文件夹。操作已取消，文件未动。"
    }

    $paths = Assert-ProjectSystemV1StructureReady -RootPath $RootPath
    $active = $paths.Active
    $source = Join-Path $active $leaf
    $source = Assert-PathUnderParent -FullPath $source -ParentPath $active -What '归档源路径'

    if (-not (Test-Path -LiteralPath $source -PathType Container)) {
        throw "找不到要归档的项目文件夹：`n$source`n`n请确认项目仍在「正在进行的项目」中。文件未动。"
    }

    $sourceParent = [System.IO.Path]::GetFullPath((Split-Path -Parent $source)).TrimEnd('\', '/')
    $activeFull = [System.IO.Path]::GetFullPath($active).TrimEnd('\', '/')
    if (-not $sourceParent.Equals($activeFull, [StringComparison]::OrdinalIgnoreCase)) {
        throw '只能归档 10-Active 的直接子目录。源不在允许范围，操作已取消，文件未动。'
    }

    $year = $Date.ToString('yyyy')
    $yearDir = Join-Path $paths.Archive $year
    if (-not (Test-Path -LiteralPath $yearDir)) {
        New-Item -ItemType Directory -Path $yearDir -Force | Out-Null
    }
    $yearDir = Assert-PathUnderParent -FullPath $yearDir -ParentPath $paths.Archive -What '归档年份目录'

    $dest = Join-Path $yearDir $leaf
    $dest = Assert-PathUnderParent -FullPath $dest -ParentPath $yearDir -What '归档目标路径'

    if (Test-Path -LiteralPath $dest) {
        throw "归档目标已存在，拒绝覆盖：`n$dest`n`n源项目保持原位，未做任何移动：`n$source`n`n若需归档，请先手动处理目标目录中的同名文件夹。"
    }

    $move = Invoke-SafeProjectMove -SourcePath $source -DestPath $dest -SourceParent $active -DestParent $yearDir

    return [pscustomobject]@{
        Ok            = $true
        Source        = $move.Source
        Path          = $move.Path
        FileCount     = $move.FileCount
        ByteCount     = $move.ByteCount
        JunctionCount = $move.JunctionCount
        Message       = "项目已归档：`n$($move.Path)`n`n源位置已清空，内容完整迁移（普通文件 $($move.FileCount) 个，联接 $($move.JunctionCount) 个）。"
    }
}

function Move-ProjectToActive {
    <#
    .SYNOPSIS
      Restore an archived project into 10-Active\<Name>. Allow-list only; never overwrite.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RootPath,
        [Parameter(Mandatory)][string]$RelativePath
    )

    $paths = Assert-ProjectSystemV1StructureReady -RootPath $RootPath
    $resolved = Resolve-ArchivedProjectPath -RootPath $RootPath -RelativePath $RelativePath
    $leaf = $resolved.Name

    $archiveFull = [System.IO.Path]::GetFullPath($paths.Archive).TrimEnd('\', '/')
    $srcFull = [System.IO.Path]::GetFullPath($resolved.Path).TrimEnd('\', '/')
    if ($srcFull.Equals($archiveFull, [StringComparison]::OrdinalIgnoreCase)) {
        throw '拒绝移动归档根目录。操作取消，文件未动。'
    }
    $relNorm = $resolved.RelativePath.Replace('/', '\')
    if ($relNorm -match '^\d{4}$') {
        throw "拒绝移动年份目录：$($resolved.RelativePath)。操作取消，文件未动。"
    }
    $leafOfRel = Split-Path -Leaf $relNorm
    if (Test-IsBatchArchiveContainerName -Name $leafOfRel) {
        throw "拒绝移动批量归档容器本身：$($resolved.RelativePath)。请选择容器内的具体项目。操作取消，文件未动。"
    }

    $active = $paths.Active
    $dest = Join-Path $active $leaf
    $dest = Assert-PathUnderParent -FullPath $dest -ParentPath $active -What '恢复目标路径'

    if (Test-Path -LiteralPath $dest) {
        throw "恢复目标已存在同名项目，拒绝覆盖：`n$dest`n`n源归档项目保持原位，未做任何移动：`n$($resolved.Path)`n`n请先重命名或归档 Active 中的同名文件夹后再恢复。"
    }

    $sourceParent = $resolved.ParentPath
    Assert-PathUnderParent -FullPath $sourceParent -ParentPath $paths.Archive -What '归档项目父目录' | Out-Null

    $move = Invoke-SafeProjectMove -SourcePath $resolved.Path -DestPath $dest -SourceParent $sourceParent -DestParent $active

    return [pscustomobject]@{
        Ok            = $true
        Source        = $move.Source
        Path          = $move.Path
        RelativePath  = $resolved.RelativePath
        Name          = $leaf
        FileCount     = $move.FileCount
        ByteCount     = $move.ByteCount
        JunctionCount = $move.JunctionCount
        Message       = "项目已恢复到「正在进行」：`n$($move.Path)`n`n原归档位置已清空，内容完整迁移（普通文件 $($move.FileCount) 个，联接 $($move.JunctionCount) 个）。"
    }
}

function Open-ProjectFolder {
    <#
    .SYNOPSIS
      Open a folder in Explorer (safe, only if path exists).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "文件夹不存在，无法打开：`n$Path"
    }
    Start-Process -FilePath 'explorer.exe' -ArgumentList @("`"$Path`"") | Out-Null
}

$v1Core = Join-Path $PSScriptRoot 'src\Core'
foreach ($relative in @(
        'Private\Contracts.ps1',
        'Private\Settings.ps1',
        'Private\Root.ps1',
        'Public\Settings.ps1',
        'Private\Names.ps1',
        'Private\Identity.ps1',
        'Private\Create.ps1',
        'Private\Catalog.ps1',
        'Private\Preferences.ps1',
        'Public\Projects.ps1',
        'Private\LifecyclePlans.ps1',
        'Private\Lifecycle.ps1',
        'Private\Undo.ps1',
        'Private\IdentityRepair.ps1',
        'Public\Lifecycle.ps1',
        'Private\Templates.ps1',
        'Public\Templates.ps1',
        'Public\Diagnostics.ps1'
    )) {
    . (Join-Path $v1Core $relative)
}

Export-ModuleMember -Function @(
    'Get-ProjectSystemConfig',
    'Get-ProjectTypeFolders',
    'Test-ProjectName',
    'Get-ProjectFolderName',
    'Resolve-ProjectRootPaths',
    'Initialize-ProjectSystemRoot',
    'Install-ProjectTemplates',
    'New-Project',
    'Get-ActiveProjects',
    'Get-ArchivedProjects',
    'Move-ProjectToArchive',
    'Move-ProjectToActive',
    'Open-ProjectFolder',
    'Get-ProjectSystemState',
    'Test-ProjectSystemRoot',
    'Test-ProjectSystemV1Layout',
    'Assert-ProjectSystemV1StructureReady',
    'Initialize-ProjectSystemSettings',
    'Import-ProjectSystemLegacyRoot',
    'Get-ProjectSystemProjects',
    'New-ProjectSystemProject',
    'Get-ProjectSystemRegistrationPreview',
    'Invoke-ProjectSystemRegistration',
    'Set-ProjectSystemProjectPreference',
    'Open-ProjectSystemProject',
    'Get-ProjectSystemOperationPreview',
    'Invoke-ProjectSystemOperation',
    'Get-ProjectSystemUndoState',
    'Invoke-ProjectSystemUndo',
    'Get-ProjectSystemIdentityRepairPreview',
    'Invoke-ProjectSystemIdentityRepair',
    'Get-ProjectSystemTemplateCatalog',
    'Get-ProjectSystemTemplatePreview',
    'Invoke-ProjectSystemTemplate',
    'Get-ProjectSystemDiagnosticPreview'
)
