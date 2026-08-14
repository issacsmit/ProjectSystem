#Requires -Version 7.0
<#
.SYNOPSIS
  Explicit V1 installer for ProjectSystem.
.DESCRIPTION
  Validates a user-confirmed, existing project root and persists V1 local
  settings. It never selects D:\Projects or migrates legacy config.json.
#>
[CmdletBinding()]
param(
    [string]$ProjectsRoot = '',
    [string]$ProgramRoot = '',
    [string]$PayloadRoot = '',
    [string]$DesktopPath = '',
    [string]$SettingsPath = '',
    [string]$LocalStateRoot = '',
    [switch]$ImportLegacyConfig,
    [switch]$Interactive,
    [switch]$Confirmed
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-Step([string]$Message) {
    Write-Host "[安装] $Message"
}

function Get-DefaultProjectSystemSettingsPath {
    $localApplicationData = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    if ([string]::IsNullOrWhiteSpace($localApplicationData)) {
        throw '无法确定本地应用程序数据目录。'
    }
    return (Join-Path (Join-Path $localApplicationData 'ProjectSystem') 'settings.json')
}

function Test-ProjectSystemShortcutPathEqual {
    param(
        [AllowNull()][string]$Actual,
        [AllowNull()][string]$Expected
    )

    if ([string]::IsNullOrWhiteSpace($Actual) -or [string]::IsNullOrWhiteSpace($Expected)) {
        return $false
    }
    try {
        $actualPath = [IO.Path]::GetFullPath($Actual).TrimEnd([char[]]@('\', '/'))
        $expectedPath = [IO.Path]::GetFullPath($Expected).TrimEnd([char[]]@('\', '/'))
        return $actualPath.Equals($expectedPath, [StringComparison]::OrdinalIgnoreCase)
    }
    catch {
        return $false
    }
}

function Get-ProjectSystemShortcutPlan {
    param(
        [Parameter(Mandatory)]$Shell,
        [Parameter(Mandatory)][object[]]$Specs
    )

    $plan = [System.Collections.Generic.List[object]]::new()
    foreach ($spec in $Specs) {
        $existingItem = $null
        try {
            $existingItem = Get-Item -LiteralPath $spec.Path -Force -ErrorAction Stop
        }
        catch [System.Management.Automation.ItemNotFoundException] {
            $plan.Add([pscustomobject]@{ Spec = $spec; Action = 'Create' })
            continue
        }

        if ($existingItem -isnot [IO.FileInfo]) {
            throw "快捷方式目标不是普通文件，拒绝覆盖：$($spec.Path)"
        }
        if (($existingItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "快捷方式目标是重解析点，拒绝覆盖：$($spec.Path)"
        }

        try {
            $existingShortcut = $Shell.CreateShortcut($spec.Path)
        }
        catch {
            throw "无法安全检查已有快捷方式，拒绝覆盖：$($spec.Path) — $($_.Exception.Message)"
        }

        $actualArguments = if ($null -eq $existingShortcut.Arguments) { '' } else { [string]$existingShortcut.Arguments }
        $actualDescription = if ($null -eq $existingShortcut.Description) { '' } else { [string]$existingShortcut.Description }
        $managed = (Test-ProjectSystemShortcutPathEqual -Actual ([string]$existingShortcut.TargetPath) -Expected ([string]$spec.TargetPath)) -and
            ($actualArguments -ceq [string]$spec.Arguments) -and
            (Test-ProjectSystemShortcutPathEqual -Actual ([string]$existingShortcut.WorkingDirectory) -Expected ([string]$spec.WorkingDirectory)) -and
            ($actualDescription -ceq [string]$spec.Description)
        if (-not $managed) {
            throw "已有同名快捷方式不属于 ProjectSystem，拒绝覆盖：$($spec.Path)"
        }

        # Re-run policy: an exact ProjectSystem-owned shortcut is left intact.
        $plan.Add([pscustomobject]@{ Spec = $spec; Action = 'Keep' })
    }
    return $plan.ToArray()
}

if (-not ("ProjectSystemFileIdentityNative" -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

public static class ProjectSystemFileIdentityNative {
    public const uint GENERIC_READ = 0x80000000;
    public const uint GENERIC_WRITE = 0x40000000;
    public const uint DELETE = 0x00010000;
    public const uint FILE_SHARE_NONE = 0;
    public const uint OPEN_EXISTING = 3;
    public const uint FILE_ATTRIBUTE_NORMAL = 0x80;
    public const int FileRenameInfo = 3;
    public const int FileDispositionInfo = 4;

    [StructLayout(LayoutKind.Sequential)]
    public struct FILETIME {
        public uint dwLowDateTime;
        public uint dwHighDateTime;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct BY_HANDLE_FILE_INFORMATION {
        public uint dwFileAttributes;
        public FILETIME ftCreationTime;
        public FILETIME ftLastAccessTime;
        public FILETIME ftLastWriteTime;
        public uint dwVolumeSerialNumber;
        public uint nFileSizeHigh;
        public uint nFileSizeLow;
        public uint nNumberOfLinks;
        public uint nFileIndexHigh;
        public uint nFileIndexLow;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct FILE_DISPOSITION_INFO {
        [MarshalAs(UnmanagedType.U1)]
        public bool DeleteFile;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern SafeFileHandle CreateFile(
        string lpFileName,
        uint dwDesiredAccess,
        uint dwShareMode,
        IntPtr lpSecurityAttributes,
        uint dwCreationDisposition,
        uint dwFlagsAndAttributes,
        IntPtr hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool GetFileInformationByHandle(
        SafeFileHandle hFile,
        out BY_HANDLE_FILE_INFORMATION lpFileInformation);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool SetFileInformationByHandle(
        SafeFileHandle hFile,
        int FileInformationClass,
        IntPtr lpFileInformation,
        uint dwBufferSize);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool SetFileInformationByHandle(
        SafeFileHandle hFile,
        int FileInformationClass,
        ref FILE_DISPOSITION_INFO lpFileInformation,
        uint dwBufferSize);

    public static FileStream OpenExclusive(string path, bool forDelete) {
        uint access = GENERIC_READ | GENERIC_WRITE;
        if (forDelete) {
            access |= DELETE;
        }
        SafeFileHandle handle = CreateFile(
            path,
            access,
            FILE_SHARE_NONE,
            IntPtr.Zero,
            OPEN_EXISTING,
            FILE_ATTRIBUTE_NORMAL,
            IntPtr.Zero);
        if (handle.IsInvalid) {
            int err = Marshal.GetLastWin32Error();
            throw new IOException("CreateFile failed for exclusive open (Win32=" + err + "): " + path);
        }
        return new FileStream(handle, FileAccess.ReadWrite, 4096, false);
    }

    public static string GetIdentity(SafeFileHandle handle) {
        BY_HANDLE_FILE_INFORMATION info;
        if (!GetFileInformationByHandle(handle, out info)) {
            int err = Marshal.GetLastWin32Error();
            throw new IOException("GetFileInformationByHandle failed (Win32=" + err + ")");
        }
        return string.Format("{0:X8}-{1:X8}{2:X8}", info.dwVolumeSerialNumber, info.nFileIndexHigh, info.nFileIndexLow);
    }

    /// <summary>
    /// FILE_RENAME_INFO field offsets for the given pointer size.
    /// pointerSize=4 → RootDirectory=4, FileNameLength=8, FileName=12
    /// pointerSize=8 → RootDirectory=8, FileNameLength=16, FileName=20
    /// </summary>
    public static FileRenameInfoLayout GetFileRenameInfoLayout(int pointerSize) {
        if (pointerSize != 4 && pointerSize != 8) {
            throw new ArgumentOutOfRangeException("pointerSize", pointerSize, "FILE_RENAME_INFO layout only supports pointerSize 4 or 8");
        }
        int rootOffset = pointerSize; // BOOLEAN ReplaceIfExists + pad to pointer alignment
        int lengthOffset = rootOffset + pointerSize;
        int nameOffset = lengthOffset + 4;
        return new FileRenameInfoLayout(rootOffset, lengthOffset, nameOffset);
    }

    public struct FileRenameInfoLayout {
        public readonly int RootDirectoryOffset;
        public readonly int FileNameLengthOffset;
        public readonly int FileNameOffset;
        public FileRenameInfoLayout(int rootDirectoryOffset, int fileNameLengthOffset, int fileNameOffset) {
            RootDirectoryOffset = rootDirectoryOffset;
            FileNameLengthOffset = fileNameLengthOffset;
            FileNameOffset = fileNameOffset;
        }
    }

    public static void RenameNoReplace(SafeFileHandle handle, string absoluteNewPath) {
        if (string.IsNullOrWhiteSpace(absoluteNewPath) || !Path.IsPathRooted(absoluteNewPath)) {
            throw new ArgumentException("rename target must be an absolute path");
        }
        // Layout from pointer size so x86 (4/8/12) and x64 (8/16/20) both work.
        FileRenameInfoLayout layout = GetFileRenameInfoLayout(IntPtr.Size);
        byte[] nameBytes = Encoding.Unicode.GetBytes(absoluteNewPath + "\0");
        int nameLenNoNull = Encoding.Unicode.GetByteCount(absoluteNewPath);
        int header = layout.FileNameOffset;
        int total = header + nameBytes.Length;
        IntPtr buffer = Marshal.AllocHGlobal(total);
        try {
            for (int i = 0; i < total; i++) {
                Marshal.WriteByte(buffer, i, 0);
            }
            // ReplaceIfExists = false at offset 0; RootDirectory = NULL at rootOffset
            Marshal.WriteInt32(buffer, layout.FileNameLengthOffset, nameLenNoNull);
            Marshal.Copy(nameBytes, 0, IntPtr.Add(buffer, layout.FileNameOffset), nameBytes.Length);
            if (!SetFileInformationByHandle(handle, FileRenameInfo, buffer, (uint)total)) {
                int err = Marshal.GetLastWin32Error();
                throw new IOException("SetFileInformationByHandle(FileRenameInfo) failed (Win32=" + err + "): " + absoluteNewPath);
            }
        }
        finally {
            Marshal.FreeHGlobal(buffer);
        }
    }

    public static void DispositionDelete(SafeFileHandle handle) {
        FILE_DISPOSITION_INFO info = new FILE_DISPOSITION_INFO();
        info.DeleteFile = true;
        uint size = (uint)Marshal.SizeOf(typeof(FILE_DISPOSITION_INFO));
        if (!SetFileInformationByHandle(handle, FileDispositionInfo, ref info, size)) {
            int err = Marshal.GetLastWin32Error();
            throw new IOException("SetFileInformationByHandle(FileDispositionInfo) failed (Win32=" + err + ")");
        }
    }
}
"@
}

function Get-ProjectSystemContentSha256 {
    param([Parameter(Mandatory)][byte[]]$Bytes)
    return [BitConverter]::ToString([Security.Cryptography.SHA256]::HashData($Bytes)).Replace("-", "")
}

function Read-ProjectSystemStreamBytes {
    param([Parameter(Mandatory)][IO.FileStream]$Stream)
    $Stream.Position = 0
    $buffer = [byte[]]::new([Math]::Max([int64]0, $Stream.Length))
    if ($buffer.Length -eq 0) {
        return $buffer
    }
    $offset = 0
    while ($offset -lt $buffer.Length) {
        $read = $Stream.Read($buffer, $offset, $buffer.Length - $offset)
        if ($read -le 0) { break }
        $offset += $read
    }
    if ($offset -lt $buffer.Length) {
        $trim = [byte[]]::new($offset)
        [Array]::Copy($buffer, $trim, $offset)
        return $trim
    }
    return $buffer
}

function Get-ProjectSystemDurableStagingDirectory {
    param([Parameter(Mandatory)][string]$DesktopPath)

    $stagingDir = Join-Path $DesktopPath ".ProjectSystem-staging"
    if (Test-Path -LiteralPath $stagingDir) {
        $item = Get-Item -LiteralPath $stagingDir -Force -ErrorAction Stop
        if ($item -isnot [IO.DirectoryInfo]) {
            throw "ProjectSystem staging path exists and is not a directory: $stagingDir"
        }
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "ProjectSystem staging path is a reparse point; refusing to use: $stagingDir"
        }
    }
    else {
        New-Item -ItemType Directory -Path $stagingDir -Force | Out-Null
        $item = Get-Item -LiteralPath $stagingDir -Force -ErrorAction Stop
        if ($item -isnot [IO.DirectoryInfo] -or (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
            throw "Failed to create a safe ProjectSystem staging directory: $stagingDir"
        }
    }
    return [IO.Path]::GetFullPath($stagingDir)
}

function New-ProjectSystemStagedShortcut {
    param(
        [Parameter(Mandatory)]$Shell,
        [Parameter(Mandatory)]$Spec,
        [Parameter(Mandatory)][string]$StagingDirectory,
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]]$StagingRecords
    )

    $safeName = [IO.Path]::GetFileName([string]$Spec.Path)
    $stagePath = Join-Path $StagingDirectory ("{0}-{1}" -f ([guid]::NewGuid().ToString("N")), $safeName)
    $shortcut = $Shell.CreateShortcut($stagePath)
    $shortcut.TargetPath = [string]$Spec.TargetPath
    $shortcut.Arguments = [string]$Spec.Arguments
    $shortcut.WorkingDirectory = [string]$Spec.WorkingDirectory
    $shortcut.Description = [string]$Spec.Description
    $shortcut.Save()
    $shortcut = $null
    [System.GC]::Collect()
    [System.GC]::WaitForPendingFinalizers()

    # Capture identity + content while exclusive (no DELETE yet).
    $stream = [ProjectSystemFileIdentityNative]::OpenExclusive($stagePath, $false)
    try {
        $identity = [ProjectSystemFileIdentityNative]::GetIdentity($stream.SafeFileHandle)
        $bytes = Read-ProjectSystemStreamBytes -Stream $stream
        $sha = Get-ProjectSystemContentSha256 -Bytes $bytes
    }
    finally {
        $stream.Dispose()
    }

    $verify = $Shell.CreateShortcut($stagePath)
    $actualArguments = if ($null -eq $verify.Arguments) { "" } else { [string]$verify.Arguments }
    $actualDescription = if ($null -eq $verify.Description) { "" } else { [string]$verify.Description }
    $ok = (Test-ProjectSystemShortcutPathEqual -Actual ([string]$verify.TargetPath) -Expected ([string]$Spec.TargetPath)) -and
        ($actualArguments -ceq [string]$Spec.Arguments) -and
        (Test-ProjectSystemShortcutPathEqual -Actual ([string]$verify.WorkingDirectory) -Expected ([string]$Spec.WorkingDirectory)) -and
        ($actualDescription -ceq [string]$Spec.Description)
    if (-not $ok) {
        throw "Staging shortcut fields do not match plan: $stagePath"
    }

    $record = [pscustomobject]@{
        StagingPath = $stagePath
        FinalPath = [IO.Path]::GetFullPath([string]$Spec.Path)
        Spec = $Spec
        Identity = $identity
        ContentSha256 = $sha
        Published = $false
    }
    [void]$StagingRecords.Add($record)
    return $record
}

function Publish-ProjectSystemStagedShortcutByHandle {
    param([Parameter(Mandatory)]$Record)

    $finalPath = [IO.Path]::GetFullPath([string]$Record.FinalPath)
    $stream = $null
    try {
        # Re-open with DELETE for same-handle rename; re-prove identity+SHA first.
        $stream = [ProjectSystemFileIdentityNative]::OpenExclusive([string]$Record.StagingPath, $true)
        $identity = [ProjectSystemFileIdentityNative]::GetIdentity($stream.SafeFileHandle)
        if ($identity -cne [string]$Record.Identity) {
            throw "Staging object identity changed before publish; refusing: $([string]$Record.StagingPath)"
        }
        $bytes = Read-ProjectSystemStreamBytes -Stream $stream
        $sha = Get-ProjectSystemContentSha256 -Bytes $bytes
        if ($sha -cne [string]$Record.ContentSha256) {
            throw "Staging object content changed before publish; refusing: $([string]$Record.StagingPath)"
        }

        [ProjectSystemFileIdentityNative]::RenameNoReplace($stream.SafeFileHandle, $finalPath)
        $Record.Published = $true
        $Record.StagingPath = $finalPath
    }
    finally {
        if ($null -ne $stream) {
            $stream.Dispose()
        }
    }
}

function Remove-ProjectSystemStagingResidualsByHandle {
    param(
        [AllowEmptyCollection()][AllowNull()][object[]]$StagingRecords
    )

    $failures = [System.Collections.Generic.List[string]]::new()
    foreach ($record in @($StagingRecords)) {
        if ($null -eq $record) { continue }
        if ($record.Published) { continue }
        $path = [string]$record.StagingPath
        if ([string]::IsNullOrWhiteSpace($path)) { continue }
        if (-not (Test-Path -LiteralPath $path)) { continue }

        $stream = $null
        try {
            $stream = [ProjectSystemFileIdentityNative]::OpenExclusive($path, $true)
            $identity = [ProjectSystemFileIdentityNative]::GetIdentity($stream.SafeFileHandle)
            if ($identity -cne [string]$record.Identity) {
                $failures.Add("无法证明 staging 归属，未清理：$path")
                continue
            }
            $bytes = Read-ProjectSystemStreamBytes -Stream $stream
            $sha = Get-ProjectSystemContentSha256 -Bytes $bytes
            if ($sha -cne [string]$record.ContentSha256) {
                $failures.Add("无法证明 staging 归属，未清理：$path")
                continue
            }
            [ProjectSystemFileIdentityNative]::DispositionDelete($stream.SafeFileHandle)
        }
        catch {
            $failures.Add("无法清理 staging：$path — $($_.Exception.Message)")
        }
        finally {
            if ($null -ne $stream) {
                $stream.Dispose()
            }
        }
    }
    return $failures.ToArray()
}

$initializationAttempted = $false
$setupCommitted = $false
$createdProgramRootThisSession = $false
$pendingFirstPublish = $false
$stagingRecords = [System.Collections.Generic.List[object]]::new()
$publishedFinalPaths = [System.Collections.Generic.List[string]]::new()
$shortcutStagingDirectory = $null
$wsh = $null

try {
    if ($PSVersionTable.PSVersion.Major -lt 7) {
        throw "需要 PowerShell 7 或更高版本；当前版本为 $($PSVersionTable.PSVersion)。未创建任何设置、项目目录或快捷方式。"
    }

    if ([string]::IsNullOrWhiteSpace($PayloadRoot)) {
        $PayloadRoot = $PSScriptRoot
    }
    $PayloadRoot = [IO.Path]::GetFullPath($PayloadRoot)
    $distributionLoader = Join-Path $PayloadRoot (Join-Path 'src' (Join-Path 'Distribution' 'Loader.ps1'))
    if (Test-Path -LiteralPath $distributionLoader -PathType Leaf) {
        . $distributionLoader
        if ([string]::IsNullOrWhiteSpace($ProgramRoot)) {
            $ProgramRoot = Get-ProjectSystemDefaultProgramRoot
        }
        $ProgramRoot = [IO.Path]::GetFullPath($ProgramRoot)
        $publishDecision = Resolve-ProjectSystemInstallerPublishDecision -PayloadRoot $PayloadRoot -ProgramRoot $ProgramRoot
        switch ([string]$publishDecision.Action) {
            'FirstPublish' {
                $pendingFirstPublish = $true
            }
            'RepairSettings' {
                Write-Step "已验证同版本安装，仅补齐设置与快捷方式。"
            }
            'ConfigureOnly' {
                # In-place / injected source tree. Keep historical configure-only behavior.
            }
            'PromptUpdate' {
                throw "目标目录已是已验证的不同版本（$($publishDecision.Identity.Version)）。请使用检查更新或更新流程，安装器不会覆盖程序文件。"
            }
            default {
                throw "目标目录已存在且无法证明属于 ProjectSystem，拒绝覆盖：$ProgramRoot"
            }
        }
    }
    else {
        if ([string]::IsNullOrWhiteSpace($ProgramRoot)) {
            $ProgramRoot = $PSScriptRoot
        }
        $ProgramRoot = [IO.Path]::GetFullPath($ProgramRoot)
    }
    $payloadModule = Join-Path $PayloadRoot "ProjectSystem.psm1"
    $programModule = Join-Path $ProgramRoot "ProjectSystem.psm1"
    $modulePath = if (Test-Path -LiteralPath $payloadModule -PathType Leaf) { $payloadModule } else { $programModule }
    if (-not (Test-Path -LiteralPath $modulePath -PathType Leaf)) {
        throw "找不到模块：$modulePath。请确认程序文件已放在 $ProgramRoot。"
    }

    Import-Module $modulePath -Force

    if (-not $SettingsPath) {
        if (-not [string]::IsNullOrWhiteSpace($LocalStateRoot)) {
            $SettingsPath = Join-Path ([IO.Path]::GetFullPath($LocalStateRoot)) 'settings.json'
        }
        else {
            $SettingsPath = Get-DefaultProjectSystemSettingsPath
        }
    }
    $SettingsPath = [IO.Path]::GetFullPath($SettingsPath)
    if ($Interactive -and -not $Confirmed) {
        # Interactive mode implies an explicit user-driven install session.
        $Confirmed = $true
    }

    if ([string]::IsNullOrWhiteSpace($ProjectsRoot)) {
        Write-Host "请选择一个已经存在的、本地固定 NTFS 磁盘上的普通文件夹作为项目根目录。"
        $ProjectsRoot = Read-Host "项目根目录"
    }
    if ([string]::IsNullOrWhiteSpace($ProjectsRoot)) {
        throw "未提供项目根目录；未创建任何设置、项目目录或快捷方式。"
    }

    if (-not $Confirmed) {
        $confirmation = Read-Host "确认使用现有目录作为项目根目录？`n$ProjectsRoot`n输入 Y 继续"
        if ($confirmation -notin @("Y", "y", "Yes", "yes", "确认", "是")) {
            throw "未获得明确确认；未创建任何设置、项目目录或快捷方式。"
        }
    }

    if (-not $DesktopPath) {
        $DesktopPath = [Environment]::GetFolderPath("Desktop")
    }
    if (-not (Test-Path -LiteralPath $DesktopPath -PathType Container)) {
        throw "桌面快捷方式目录不存在：$DesktopPath"
    }

    $payloadLauncher = Join-Path $PayloadRoot "ProjectLauncher.ps1"
    $launcher = Join-Path $ProgramRoot "ProjectLauncher.ps1"
    if (-not (Test-Path -LiteralPath $payloadLauncher -PathType Leaf) -and -not (Test-Path -LiteralPath $launcher -PathType Leaf)) {
        throw "找不到启动器：$launcher"
    }
    $pwshPath = (Get-Command pwsh.exe -ErrorAction Stop).Source
    $wsh = New-Object -ComObject WScript.Shell

    $rootCheck = Test-ProjectSystemRoot -RootPath $ProjectsRoot
    if (-not $rootCheck.Ok) {
        throw "项目根目录不符合安全要求：$(@($rootCheck.Problems) -join " | ")。未创建任何设置、项目目录或快捷方式。"
    }

    $activePath = Join-Path $rootCheck.RootPath "10-Active"
    $inboxPath = Join-Path $rootCheck.RootPath "00-Inbox"
    $shortcutSpecs = @(
        [pscustomobject]@{
            Path = Join-Path $DesktopPath "ProjectSystem.lnk"
            TargetPath = $pwshPath
            Arguments = "-NoProfile -WindowStyle Hidden -File `"$launcher`" -SettingsPath `"$SettingsPath`""
            WorkingDirectory = $ProgramRoot
            Description = "打开 ProjectSystem 项目系统"
        },
        [pscustomobject]@{
            Path = Join-Path $DesktopPath "正在进行的项目.lnk"
            TargetPath = $activePath
            Arguments = ""
            WorkingDirectory = $activePath
            Description = "打开正在进行的项目文件夹"
        },
        [pscustomobject]@{
            Path = Join-Path $DesktopPath "项目收件箱.lnk"
            TargetPath = $inboxPath
            Arguments = ""
            WorkingDirectory = $inboxPath
            Description = "打开项目收件箱"
        }
    )

    try {
        $shortcutPlan = Get-ProjectSystemShortcutPlan -Shell $wsh -Specs $shortcutSpecs
    }
    catch {
        throw "快捷方式预检失败；设置和布局未提交。$($_.Exception.Message)"
    }

    Write-Step "已确认项目根目录：$($rootCheck.RootPath)"
    if ($pendingFirstPublish) {
        Write-Step "首次发布程序文件到 $ProgramRoot"
        Publish-ProjectSystemPayloadToProgramRoot -PayloadRoot $PayloadRoot -ProgramRoot $ProgramRoot
        $createdProgramRootThisSession = $true
        # === PROJECTSYSTEM_AFTER_PROGRAM_PUBLISH ===
        Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
        Import-Module (Join-Path $ProgramRoot 'ProjectSystem.psm1') -Force
    }
    $initializationAttempted = $true
    $state = Initialize-ProjectSystemSettings -ProjectRoot $rootCheck.RootPath -SettingsPath $SettingsPath
    if ($state.Mode -ne "Ready") {
        throw "无法完成 V1 设置：$(@($state.Problems) -join " | ")"
    }
    $setupCommitted = $true

    $shortcutStagingDirectory = Get-ProjectSystemDurableStagingDirectory -DesktopPath $DesktopPath
    # === PROJECTSYSTEM_STAGING_DIR_READY ===

    foreach ($entry in $shortcutPlan) {
        if ($entry.Action -eq "Keep") {
            Write-Step "保留已拥有的快捷方式：$($entry.Spec.Path)"
            continue
        }

        $staged = New-ProjectSystemStagedShortcut -Shell $wsh -Spec $entry.Spec -StagingDirectory $shortcutStagingDirectory -StagingRecords $stagingRecords
        # === PROJECTSYSTEM_BEFORE_NOREPLACE_PUBLISH ===
        Publish-ProjectSystemStagedShortcutByHandle -Record $staged
        [void]$publishedFinalPaths.Add([string]$staged.FinalPath)
        # === PROJECTSYSTEM_AFTER_NOREPLACE_PUBLISH ===
    }

    Write-Step "V1 设置文件：$SettingsPath"
    Write-Step "快捷方式：$(Join-Path $DesktopPath "ProjectSystem.lnk")"
    Write-Step "快捷方式：$(Join-Path $DesktopPath "正在进行的项目.lnk")"
    Write-Step "快捷方式：$(Join-Path $DesktopPath "项目收件箱.lnk")"
    Write-Host ""
    Write-Host "安装完成。" -ForegroundColor Green
    Write-Host "项目库：$($state.ProjectRoot)"
    Write-Host "程序目录：$ProgramRoot"
    exit 0
}
catch {
    Write-Host ""
    Write-Host "安装失败：$($_.Exception.Message)" -ForegroundColor Red
    if ($createdProgramRootThisSession) {
        Write-Host "程序目录已按本次发布落盘；后续步骤失败，不会删除无法证明仍属于本次发布的 ProgramRoot。请检查 $ProgramRoot 后重试安装以补齐设置或快捷方式。" -ForegroundColor Yellow
    }
    if ($setupCommitted) {
        $cleanupFailures = @(Remove-ProjectSystemStagingResidualsByHandle -StagingRecords $stagingRecords.ToArray())
        if ($publishedFinalPaths.Count -gt 0) {
            Write-Host "V1 设置和项目目录布局已提交；快捷方式未完成。已发布到桌面的快捷方式已保留（未自动删除），请人工检查：" -ForegroundColor Yellow
            $publishedFinalPaths | ForEach-Object { Write-Host "- $_" -ForegroundColor Yellow }
        }
        else {
            Write-Host "V1 设置和项目目录布局已提交；快捷方式未完成。尚未发布新的桌面快捷方式。"
        }
        if ($cleanupFailures.Count -gt 0) {
            Write-Host "部分 staging 残余无法安全清理（已保留）：" -ForegroundColor Yellow
            $cleanupFailures | ForEach-Object { Write-Host "- $_" -ForegroundColor Yellow }
        }
    }
    elseif ($initializationAttempted) {
        Write-Host "V1 设置初始化未完成；项目目录布局或设置可能已发生变化，快捷方式未完成。"
        [void](Remove-ProjectSystemStagingResidualsByHandle -StagingRecords $stagingRecords.ToArray())
    }
    else {
        Write-Host "设置和布局均未提交，快捷方式未完成。请查看错误信息后重试。"
        [void](Remove-ProjectSystemStagingResidualsByHandle -StagingRecords $stagingRecords.ToArray())
    }
    exit 1
}
