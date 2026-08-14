# ProjectSystem

一个面向 Windows 的本地优先、文件系统原生项目整理器，用来创建、查找、打开和安全整理散落在电脑里的项目。

无需数据库、账号、云服务或常驻后台进程。ProjectSystem 提供统一的项目主页和一组保守的整理操作，同时让你的目录结构保持透明、可读、可迁移。

ProjectSystem 不接管你的文件：每个项目始终是普通文件夹，项目内容始终是普通文件。即使程序无法启动，你仍然可以在资源管理器中直接访问、备份和整理它们。

![ProjectSystem 项目主页（脱敏示例数据）](docs/assets/project-home-anonymized.png)

*项目主页示例。项目名称与路径均为虚构的脱敏数据。*

> **归档不是备份。** 归档只会改变项目的存放位置和状态，不会生成副本或上传到云端。请使用你信任的备份工具保护整个项目根目录。

## 目录

- [它能做什么](#它能做什么)
- [系统要求](#系统要求)
- [快速开始](#快速开始)
- [日常使用](#日常使用)
- [模板](#模板)
- [文件夹与本机数据](#文件夹与本机数据)
- [安全原则与当前限制](#安全原则与当前限制)
- [更新](#更新)
- [卸载](#卸载)
- [脱敏诊断](#脱敏诊断)
- [开发与验证](#开发与验证)
- [许可证](#许可证)

## 它能做什么

- 在一个主页中浏览、搜索和打开正在进行或已经归档的项目
- 创建带稳定身份的新项目，同时保留人类可读的普通目录结构
- 置顶常用项目；偏好只保存在本机，不写入项目内容
- 在预览和确认后安全改名、归档或恢复项目
- 撤销最近一次成功的改名、归档或恢复
- 发现手动放入项目库的普通文件夹，并在确认后为其登记身份
- 使用六个内置模板，也可以直接在模板目录中添加自己的模板
- 识别缺失、损坏、重复或版本不兼容的项目身份，并限制危险操作

它不提供项目删除、云同步、备份、全文搜索、AI 集成、常驻后台服务、后台静默更新或遥测。

## 系统要求

| 项目 | 要求 |
|---|---|
| 操作系统 | Windows 11 |
| PowerShell | PowerShell 7 或更高版本，命令名为 `pwsh` |
| 项目根目录 | 本机固定 NTFS 磁盘上的普通文件夹 |
| 权限 | 日常使用不需要管理员权限 |

网络路径、可移动磁盘、云同步根目录以及非 NTFS 文件系统不在当前支持范围内。

先确认 PowerShell 版本：

```powershell
pwsh -NoProfile -Command '$PSVersionTable.PSVersion'
```

如果系统找不到 `pwsh`，请先按照 [Microsoft 官方说明](https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-windows)安装 PowerShell 7。Windows 自带的 Windows PowerShell 5.1 不能替代它。

## 快速开始

### 1. 首次安装（推荐）

正式版本固定安装到 `%LOCALAPPDATA%\Programs\ProjectSystem`。先把安装脚本下载到 TEMP，再执行：

```powershell
$p=Join-Path $env:TEMP 'ProjectSystem-Install.ps1'; Invoke-WebRequest 'https://github.com/issacsmit/ProjectSystem/releases/latest/download/Bootstrap-ProjectSystem.ps1' -OutFile $p; pwsh -NoProfile -File $p -Mode Install
```

先落盘再运行，是为了让你能查看脚本内容。这是可观察边界，不是代码签名保证。

脚本会向你确认一个已经存在的、本机固定 NTFS 磁盘上的普通文件夹作为项目根目录。安装器不会自行选择 `D:\Projects`，也不会扫描磁盘猜测你的项目位置。

### 2. 离线 Release ZIP

也可以下载 GitHub Release 中的 `ProjectSystem-vX.Y.Z.zip` 与 `.sha256`，解压后双击 `Setup.cmd`，或：

```powershell
pwsh -NoProfile -File .\Install-ProjectSystem.ps1 `
  -ProjectsRoot "D:\MyProjects" `
  -Confirmed
```

路径 `D:\MyProjects` 只是示例。

安装完成后，桌面会出现三个入口：

- **ProjectSystem**：打开项目主页
- **正在进行的项目**：直接打开 `10-Active`
- **项目收件箱**：直接打开 `00-Inbox`

重复运行安装器不会覆盖你已经修改过的模板文件。若桌面存在不属于 ProjectSystem 的同名快捷方式，安装器会拒绝覆盖。

## 日常使用

### 创建项目

在主页底部输入名称，按 Enter 或点击“创建并打开”即可创建项目。ProjectSystem 会：

1. 在 `10-Active` 中创建 `yyyy-MM-项目名` 格式的真实文件夹；
2. 写入最小身份文件 `ProjectSystem.json`；
3. 创建一份简洁的 `About This Project.md`；
4. 在资源管理器中打开项目文件夹。

界面显示的是简洁项目名，磁盘上的文件夹名可能带有创建年月。你可以随时在详情区查看真实路径；这种差异不是文件丢失或显示错误。

模板默认选择 **“不使用模板”**。选择具体模板时，系统会先创建基础项目，再以“只增不改”的方式补充模板内容。

### 搜索和打开

- 单击项目：查看状态、身份和真实路径
- 双击或按 Enter：在资源管理器中打开项目
- 搜索：匹配当前显示名称和真实文件夹名称
- 归档视图：可以按归档年份筛选

`00-Inbox` 是临时投放散落资料的收件箱，不属于项目列表，也不会进入项目搜索。

### 手动放入已有文件夹

你可以把不含重解析点的普通文件夹放进 `10-Active`。ProjectSystem 会将它显示为“尚未登记”，但不会静默写入内容。

点击“确认登记”后，程序会先展示真实路径、名称、拟采用的创建时间和身份信息；只有确认后才写入 `ProjectSystem.json`。含 Junction、SymbolicLink 或其他重解析点的未登记项目，当前版本会出于安全原因拒绝登记。

### 改名、归档和恢复

这些操作都会先生成预览并请求确认，实际执行前还会重新检查项目身份、目录结构、目标冲突和预览是否仍然有效。

- **改名**：同步更新显示名称、身份文件和真实文件夹名称
- **归档**：移动到 `90-Archive\归档年份`
- **恢复**：移回 `10-Active`
- **撤销上次**：仅撤销最近一次成功的改名、归档或恢复

ProjectSystem 不会自动添加 `(2)`、合并目录或覆盖同名目标。创建项目和应用模板不在撤销范围内。

## 模板
模板保存在 `<项目根>\_Templates`，是可以直接查看和编辑的普通文件夹。初始提供六个模板：

- 代码
- 写作
- 设计
- 研究
- 学习
- 混合

你可以修改这些模板的内容，也可以在 `_Templates` 下新建一个普通子目录作为自定义模板。重新打开主页或点击“刷新”后，自定义模板就会出现在“新建项目”的模板下拉框中；重命名或删除模板目录后同样通过“刷新”同步界面。`不使用模板` 是界面的保留选项，不要将自定义模板命名为这个名称。

模板应用遵循“只增不改”：只创建项目中缺少的目录和文件；遇到同名内容会保留现状并跳过，不覆盖、不替换、不删除。模板也可以增量应用到已有项目；对已归档项目应用模板不会改变其归档状态。作为模板的顶层目录不能是 Junction 或 SymbolicLink。

## 文件夹与本机数据

项目根目录的基本结构如下：

```text
<项目根>/
  00-Inbox/          # 临时收件箱，不进入项目搜索
  10-Active/         # 正在进行的项目
  90-Archive/yyyy/   # 已归档项目，按执行归档时的年份存放
  _Templates/        # 用户可编辑的模板
```

每个由程序创建的项目都包含：

- `ProjectSystem.json`：最小身份信息，包括稳定 ID、显示名称和创建时间
- `About This Project.md`：可自由编辑或删除的项目说明

手动放入后再登记的已有项目不一定包含 `About This Project.md`。项目状态和真实位置不写进身份文件，而是由项目当前所在的目录推导。

本机设置默认保存在：

```text
%LOCALAPPDATA%\ProjectSystem\settings.json
```

同一目录还可能包含：

- `preferences.json`：置顶等本机偏好
- `undo.json`：最近一次可撤销结构操作的回执

仓库根目录的 `config.json` 只用于旧版兼容，不是 V1 新用户应编辑的主要设置文件。修改它不会搬迁现有项目。

## 安全原则与当前限制

- **没有项目删除按钮。** 如需删除，请在资源管理器中确认真实位置后使用 Windows 回收站。
- **当前不支持项目根迁移或更换项目根目录。** 不要手动移动整个根目录，也不要通过修改配置尝试搬迁。
- **项目根目录消失或结构异常时会停止操作。** 程序不会静默创建一个同名空目录。
- **身份异常时仍可打开普通文件。** 但改名、归档和恢复等结构操作会受限，直到完成明确的身份修复。
- **损坏身份不会被静默覆盖。** 确认修复后，原文件最多保留一份 `ProjectSystem.broken.json`。
- **不自动初始化 Git。** 是否使用 Git 由每个项目自行决定。
- **不自动导入或迁移外部项目。** 当前只支持用户自己放入 `10-Active` 后确认登记。
- **不修改项目权限为只读。** 已归档项目仍然是普通文件夹。

### Junction 与目录 SymbolicLink

对于已经登记且含 Junction 或目录 SymbolicLink 的项目，请只使用 ProjectSystem 执行改名、归档和恢复，不要在资源管理器中手动拖动。程序会在移动前检查是否能安全保留链接语义；无法证明安全时会停止操作，并尽量保持源项目原位。

## 更新

ProjectSystem 不会后台自动更新。主页标题区的“检查更新”会在独立的 `pwsh -NoProfile` 进程中查询 GitHub 最新正式 Release；发现新版本后可以选择稍后、查看发布说明或下载并更新。

正式在线更新只接受 `immutable=true`、非 draft/prerelease、并带 sha256 asset digest 的 Release。已验证的 1.x 可以直升最新 1.x。没有发布清单的源码目录不支持一键正式更新。

更新只处理程序目录与本机状态，永不写入项目库、模板或项目内 `ProjectSystem.json`。失败时程序目录和本机状态会成对精确回滚。

在线更新的成对备份默认写在与程序目录、本机状态和项目库分离的固定位置：

```text
%LOCALAPPDATA%\ProjectSystem-UpdateBackups
```

下载和解压使用独立的 TEMP 目录；备份不会随 TEMP 一起删除。可用 `-BackupRoot` 改到其他分离目录。

离线更新仍可使用已解压的程序目录：

```powershell
pwsh -NoProfile -File .\Update-ProjectSystem.ps1 `
  -ProgramRoot "$env:LOCALAPPDATA\Programs\ProjectSystem" `
  -LocalStateRoot "$env:LOCALAPPDATA\ProjectSystem" `
  -BackupRoot "$env:LOCALAPPDATA\ProjectSystem-UpdateBackups" `
  -SourceProgramRoot "D:\Downloads\ProjectSystem-New" `
  -Confirm
```

路径仅为示例。更新会先重新读取目标 Release（在线路径）、暂存、备份和验证；发布或自检失败时会尝试把程序与本机状态成对恢复到更新前。若自动回滚失败，结果状态为 `RollbackFailed`，备份目录会保留。可把其中的 `program-*` 与 `local-state-*` 拷回对应位置；项目库无需改动。

## 卸载

卸载脚本默认只删除经过核验、确实属于 ProjectSystem 的桌面快捷方式，保留程序目录、本机状态和整个项目库：

```powershell
pwsh -NoProfile -File .\Uninstall-ProjectSystem.ps1 `
  -ProgramRoot "$env:LOCALAPPDATA\Programs\ProjectSystem" `
  -DesktopPath ([Environment]::GetFolderPath('Desktop')) `
  -LocalStateRoot "$env:LOCALAPPDATA\ProjectSystem"
```

如需同时删除本机设置、偏好和撤销回执，可明确添加 `-DeleteLocalState`。无论是否添加该参数，卸载脚本都不会删除项目根目录。

## 脱敏诊断

可以生成只读的诊断预览，并隐藏项目名称：

```powershell
Import-Module .\ProjectSystem.psm1 -Force
$preview = Get-ProjectSystemDiagnosticPreview `
  -LocalStateRoot "$env:LOCALAPPDATA\ProjectSystem" `
  -HideProjectNames
$preview.Text
```

诊断预览会将用户主目录等路径片段替换为占位符。分享前仍建议人工检查内容。

## 开发与验证

运行完整验收：

```powershell
pwsh -NoProfile -File .\Verify-ProjectSystem.ps1
```

当前版本已通过全部 131 项自动验收：

```text
TOTAL=131
PASSED=131
FAILED=0
```

验收使用临时项目根目录，不会读取或修改用户真实项目库。部分目录 SymbolicLink 实机测试可能因当前 Windows 权限不可用而显示为跳过，相应的能力预检和失败保护仍会执行。

## 许可证

ProjectSystem 使用 [MIT License](LICENSE)。
