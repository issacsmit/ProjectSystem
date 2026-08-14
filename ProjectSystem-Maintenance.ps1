#Requires -Version 7.0
<#
.SYNOPSIS
  Formal Check/Update contract for ProjectSystem. Check is intended to run in
  an independent pwsh -NoProfile process. Update re-reads the Release before
  downloading, uses a named mutex, and rolls program+local state back as a pair.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Check', 'Update')]
    [string]$Action,
    [string]$ProgramRoot = '',
    [string]$LocalStateRoot = '',
    [string]$SettingsPath = '',
    [string]$FixtureRoot = '',
    [string]$ApiBaseUrl = '',
    [string]$ExpectedReleaseId = '',
    [string]$ExpectedTag = '',
    [string]$ExpectedAssetId = '',
    [string]$ExpectedDigest = '',
    [int]$TimeoutSeconds = 45,
    [int]$WaitForPid = 0,
    [switch]$ConfirmUpdate,
    [switch]$Json,
    [switch]$ShowProgress,
    [switch]$RestartHome,
    [string]$HandshakePath = '',
    [string]$BackupRoot = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot (Join-Path 'src' (Join-Path 'Distribution' 'Loader.ps1')))
$script:MaintainSupportedProtocol = [int](Get-ProjectSystemUpdateProtocolVersion)
$script:MaintainSupportedIdentitySchema = [int](Get-ProjectSystemProjectIdentitySchemaVersion)

$script:MaintainProgressForm = $null
$script:MaintainProgressLabel = $null
$script:MaintainProgressResult = $null

function Initialize-MaintainProgressUi {
    if (-not $ShowProgress) { return }
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'ProjectSystem 更新'
    $form.FormBorderStyle = 'FixedDialog'
    $form.StartPosition = 'CenterScreen'
    $form.ClientSize = New-Object System.Drawing.Size(460, 160)
    $form.MinimizeBox = $false
    $form.MaximizeBox = $false
    $form.ControlBox = $true
    $label = New-Object System.Windows.Forms.Label
    $label.Name = 'lblMaintainProgress'
    $label.SetBounds(16, 16, 428, 80)
    $label.Text = '正在准备更新…'
    $form.Controls.Add($label)
    $result = New-Object System.Windows.Forms.Label
    $result.Name = 'lblMaintainResult'
    $result.SetBounds(16, 104, 428, 40)
    $result.Text = ''
    $form.Controls.Add($result)
    $form.Show()
    $form.Refresh()
    $script:MaintainProgressForm = $form
    $script:MaintainProgressLabel = $label
    $script:MaintainProgressResult = $result
}

function Write-MaintainProgress([string]$Message) {
    Write-Host "[维护] $Message"
    if ($ShowProgress -and $null -ne $script:MaintainProgressLabel) {
        $script:MaintainProgressLabel.Text = $Message
        $script:MaintainProgressForm.Refresh()
        $script:MaintainProgressLabel.Refresh()
        $script:MaintainProgressForm.Update()
    }
}

function Complete-MaintainProgressUi {
    param([bool]$Ok, [string]$Message)
    if (-not $ShowProgress) { return }
    if ($null -eq $script:MaintainProgressForm) {
        Initialize-MaintainProgressUi
    }
    $final = if ($Ok) { "更新成功。$Message" } else { "更新失败。$Message" }
    if ($null -ne $script:MaintainProgressResult) {
        $script:MaintainProgressResult.Text = $final
    }
    if ($null -ne $script:MaintainProgressLabel) {
        $script:MaintainProgressLabel.Text = $final
    }
    if ($null -ne $script:MaintainProgressForm) {
        $script:MaintainProgressForm.Refresh()
        $script:MaintainProgressForm.Update()
        if ($Ok) {
            $delay = if ($Json) { 400 } else { 1600 }
            $sw = [Diagnostics.Stopwatch]::StartNew()
            while ($sw.ElapsedMilliseconds -lt $delay -and -not $script:MaintainProgressForm.IsDisposed) {
                $script:MaintainProgressForm.Update()
                Start-Sleep -Milliseconds 50
            }
        }
        else {
            $autoClose = ($env:PROJECTSYSTEM_PROGRESS_AUTO_CLOSE -eq '1') -or -not [Environment]::UserInteractive
            if ($autoClose) {
                $sw = [Diagnostics.Stopwatch]::StartNew()
                while ($sw.ElapsedMilliseconds -lt 2000 -and -not $script:MaintainProgressForm.IsDisposed) {
                    $script:MaintainProgressForm.Update()
                    Start-Sleep -Milliseconds 50
                }
            }
            else {
                $okBtn = New-Object System.Windows.Forms.Button
                $okBtn.Name = 'btnMaintainProgressClose'
                $okBtn.Text = '关闭'
                $okBtn.DialogResult = [System.Windows.Forms.DialogResult]::OK
                $okBtn.SetBounds(360, 118, 80, 28)
                $script:MaintainProgressForm.Controls.Add($okBtn)
                $script:MaintainProgressForm.AcceptButton = $okBtn
                $script:MaintainProgressForm.Update()
                [void]$script:MaintainProgressForm.ShowDialog()
            }
        }
        $script:MaintainProgressForm.Close()
        $script:MaintainProgressForm.Dispose()
        $script:MaintainProgressForm = $null
    }
}

function Write-MaintainResult($Result) {
    Complete-MaintainProgressUi -Ok ([bool]$Result.ok) -Message ([string]$Result.userMessage)
    if ($Json) {
        Write-Output (ConvertTo-ProjectSystemMaintenanceJson -Result $Result)
    }
    else {
        Write-Output $Result
    }
}

function Get-MaintainProgramRoot {
    if ([string]::IsNullOrWhiteSpace($ProgramRoot)) {
        return Get-ProjectSystemDefaultProgramRoot
    }
    return Get-ProjectSystemDistributionNormalizedPath -Path $ProgramRoot
}

function Get-MaintainVerifiedProjectsRoot {
    param(
        [Parameter(Mandatory)][string]$VerifiedProgramRoot,
        [Parameter(Mandatory)][string]$SettingsFile
    )
    $modulePath = Join-Path $VerifiedProgramRoot 'ProjectSystem.psm1'
    if (-not (Test-Path -LiteralPath $modulePath -PathType Leaf)) {
        throw 'Verified ProgramRoot is missing ProjectSystem.psm1; cannot resolve ProjectsRoot.'
    }
    Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
    Import-Module $modulePath -Force
    $state = Get-ProjectSystemState -SettingsPath $SettingsFile
    if ($null -eq $state -or [string]$state.Mode -ne 'Ready' -or [string]::IsNullOrWhiteSpace([string]$state.ProjectRoot)) {
        $mode = if ($null -eq $state) { 'null' } else { [string]$state.Mode }
        throw "Current install is not Ready; cannot resolve ProjectsRoot for backup isolation (mode=$mode)."
    }
    return (Get-ProjectSystemDistributionNormalizedPath -Path ([string]$state.ProjectRoot))
}

function Get-MaintainBackupRoot {
    param(
        [Parameter(Mandatory)][string]$Program,
        [Parameter(Mandatory)][string]$Local,
        [Parameter(Mandatory)][string]$Project
    )
    $root = if (-not [string]::IsNullOrWhiteSpace($BackupRoot)) {
        Get-ProjectSystemDistributionNormalizedPath -Path $BackupRoot
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:PROJECTSYSTEM_UPDATE_BACKUP_ROOT)) {
        Get-ProjectSystemDistributionNormalizedPath -Path $env:PROJECTSYSTEM_UPDATE_BACKUP_ROOT
    }
    else {
        Get-ProjectSystemDefaultUpdateBackupRoot
    }
    $labels = [System.Collections.Generic.List[string]]::new()
    $paths = [System.Collections.Generic.List[string]]::new()
    $paths.Add($Program); $labels.Add('ProgramRoot')
    $paths.Add($Local); $labels.Add('LocalStateRoot')
    $paths.Add($Project); $labels.Add('ProjectsRoot')
    $paths.Add($root); $labels.Add('BackupRoot')
    for ($i = 0; $i -lt $paths.Count; $i++) {
        Assert-ProjectSystemDistributionPathComponentsNoReparse -Path $paths[$i] -Label $labels[$i]
        for ($j = $i + 1; $j -lt $paths.Count; $j++) {
            $rel = Get-ProjectSystemDistributionPathRelation -PathA $paths[$i] -PathB $paths[$j]
            if ($rel -ne 'Unrelated') {
                throw "BackupRoot must be disjoint from $($labels[$i]) and $($labels[$j]) (relation=$rel). No writes performed."
            }
        }
    }
    return $root
}

function Get-MaintainLocalStateRoot {
    if (-not [string]::IsNullOrWhiteSpace($LocalStateRoot)) {
        return Get-ProjectSystemDistributionNormalizedPath -Path $LocalStateRoot
    }
    if (-not [string]::IsNullOrWhiteSpace($SettingsPath)) {
        return (Split-Path -Parent (Get-ProjectSystemDistributionNormalizedPath -Path $SettingsPath))
    }
    return Get-ProjectSystemDefaultLocalStateRoot
}

function Assert-MaintainTimeoutStart {
    param([datetime]$StartedUtc, [int]$Seconds)
    if ($Seconds -le 0) { return }
    $elapsed = ([datetime]::UtcNow - $StartedUtc).TotalSeconds
    if ($elapsed -gt $Seconds) {
        throw "Maintenance $Action timed out after $Seconds seconds."
    }
}

function Wait-MaintainLauncherPid {
    param([Parameter(Mandatory)][int]$ProcessId, [int]$TimeoutSeconds = 60)
    $proc = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if ($null -eq $proc) {
        return
    }
    $commandLine = $null
    try {
        $commandLine = [string](Get-CimInstance -ClassName Win32_Process -Filter "ProcessId=$ProcessId" -ErrorAction Stop).CommandLine
    }
    catch {
        $commandLine = ''
    }
    if ([string]::IsNullOrWhiteSpace($commandLine) -or ($commandLine -notmatch 'ProjectLauncher\.ps1')) {
        throw "WaitForPid $ProcessId is not a ProjectSystem launcher process."
    }
    $ok = $proc.WaitForExit([Math]::Max(1000, $TimeoutSeconds * 1000))
    if (-not $ok) {
        throw "Launcher PID $ProcessId did not exit before update timeout."
    }
}

function Invoke-MaintainSelfTest {
    param(
        [Parameter(Mandatory)][string]$PublishedProgramRoot,
        [Parameter(Mandatory)][string]$PublishedSettingsPath
    )
    $launcher = Join-Path $PublishedProgramRoot 'ProjectLauncher.ps1'
    if (-not (Test-Path -LiteralPath $launcher -PathType Leaf)) {
        throw 'Published tree is missing ProjectLauncher.ps1'
    }
    $out = & pwsh -NoProfile -File $launcher -SelfTest -ProgramRoot $PublishedProgramRoot -SettingsPath $PublishedSettingsPath 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0 -or $out -notmatch 'GUI_LOAD_OK=1') {
        throw "New version SelfTest failed: $out"
    }
}

$startedUtc = [datetime]::UtcNow
$resolvedProgram = Get-MaintainProgramRoot
$resolvedLocal = Get-MaintainLocalStateRoot
$resolvedSettings = if (-not [string]::IsNullOrWhiteSpace($SettingsPath)) {
    Get-ProjectSystemDistributionNormalizedPath -Path $SettingsPath
}
else {
    Join-Path $resolvedLocal 'settings.json'
}

try {
    if ($Action -eq 'Check') {
        $identity = Get-ProjectSystemInstallIdentity -ProgramRoot $resolvedProgram
        $installedVersion = if ($null -ne $identity.Version) { [string]$identity.Version } else { '' }
        if ($identity.Kind -eq 'Absent' -or $identity.Kind -eq 'Unprovable') {
            $result = New-ProjectSystemMaintenanceResult -Ok $false -Status 'InstallUnverifiable' -InstalledVersion $installedVersion -UserMessage '当前安装无法验证，不能作为正式更新的起点。' -TechnicalDetail (($identity.Problems -join ' | '))
            Write-MaintainResult $result
            exit 0
        }
        Assert-MaintainTimeoutStart -StartedUtc $startedUtc -Seconds $TimeoutSeconds
        $latest = Get-ProjectSystemLatestStableReleaseIdentity -FixtureRoot $FixtureRoot -ApiBaseUrl $ApiBaseUrl
        if (-not $latest.Ok) {
            $result = New-ProjectSystemMaintenanceResult -Ok $false -Status $latest.Status -InstalledVersion $installedVersion -UserMessage (Get-ProjectSystemCheckStatusText -Status $latest.Status) -TechnicalDetail $latest.Detail
            Write-MaintainResult $result
            exit 0
        }
        Assert-MaintainTimeoutStart -StartedUtc $startedUtc -Seconds $TimeoutSeconds
        $remote = $latest.Identity
        $gate = Get-ProjectSystemUpgradeDecision -InstallIdentity $identity -RemoteIdentity $remote
        $status = $gate.Status
        $ok = ($status -eq 'UpToDate' -or $status -eq 'UpdateAvailable')
        $result = New-ProjectSystemMaintenanceResult `
            -Ok $ok `
            -Status $status `
            -InstalledVersion $installedVersion `
            -LatestVersion $remote.Version `
            -ReleaseId $remote.ReleaseId `
            -Tag $remote.Tag `
            -AssetId $remote.AssetId `
            -Digest $remote.Digest `
            -HtmlUrl $remote.HtmlUrl `
            -UserMessage $gate.Detail `
            -TechnicalDetail $gate.Detail
        Write-MaintainResult $result
        exit 0
    }

    if (-not $ConfirmUpdate) {
        throw '更新需要明确确认；未下载、未修改程序或本机状态。'
    }

    Initialize-MaintainProgressUi
    $mutex = $null
    $ownsMutex = $false
    $backup = $null
    $ownedTemp = $null
    try {
        $mutex = [System.Threading.Mutex]::new($false, (Get-ProjectSystemUpdateMutexName))
        if (-not $mutex.WaitOne(0)) {
            $result = New-ProjectSystemMaintenanceResult -Ok $false -Status 'Incompatible' -UserMessage '已有更新正在进行。' -TechnicalDetail 'named mutex busy'
            Write-MaintainResult $result
            exit 2
        }
        $ownsMutex = $true
        Write-MaintainProgress '已获得更新互斥。'

        $install = Get-ProjectSystemInstallIdentity -ProgramRoot $resolvedProgram
        if ($install.Kind -eq 'Absent' -or $install.Kind -eq 'Unprovable') {
            $result = New-ProjectSystemMaintenanceResult -Ok $false -Status 'InstallUnverifiable' -UserMessage '当前安装无法验证，已拒绝更新。' -TechnicalDetail (($install.Problems -join ' | '))
            Write-MaintainResult $result
            exit 1
        }

        $resolvedProjects = Get-MaintainVerifiedProjectsRoot -VerifiedProgramRoot $resolvedProgram -SettingsFile $resolvedSettings
        $resolvedBackup = Get-MaintainBackupRoot -Program $resolvedProgram -Local $resolvedLocal -Project $resolvedProjects

        $latest = Get-ProjectSystemLatestStableReleaseIdentity -FixtureRoot $FixtureRoot -ApiBaseUrl $ApiBaseUrl
        if (-not $latest.Ok) {
            $result = New-ProjectSystemMaintenanceResult -Ok $false -Status $latest.Status -InstalledVersion $install.Version -UserMessage '无法读取最新正式发布。' -TechnicalDetail $latest.Detail
            Write-MaintainResult $result
            exit 1
        }
        $target = $latest.Identity
        if (-not [string]::IsNullOrWhiteSpace($ExpectedReleaseId) -or -not [string]::IsNullOrWhiteSpace($ExpectedTag) -or -not [string]::IsNullOrWhiteSpace($ExpectedAssetId) -or -not [string]::IsNullOrWhiteSpace($ExpectedDigest)) {
            $expected = [pscustomobject]@{
                ReleaseId = $ExpectedReleaseId
                Tag       = $ExpectedTag
                AssetId   = $ExpectedAssetId
                Digest    = $ExpectedDigest
            }
            if (-not (Test-ProjectSystemReleaseIdentityMatch -Expected $expected -Actual $target)) {
                throw 'Pre-download latest identity does not match the expected Check snapshot.'
            }
        }

        Write-MaintainProgress '重新读取目标 Release…'
        $reread = Get-ProjectSystemReleaseIdentityById -ReleaseId $target.ReleaseId -FixtureRoot $FixtureRoot -ApiBaseUrl $ApiBaseUrl
        if (-not $reread.Ok) {
            $result = New-ProjectSystemMaintenanceResult -Ok $false -Status $reread.Status -InstalledVersion $install.Version -UserMessage '重新读取 Release 失败，未下载。' -TechnicalDetail $reread.Detail
            Write-MaintainResult $result
            exit 1
        }
        if (-not (Test-ProjectSystemReleaseIdentityMatch -Expected $target -Actual $reread.Identity)) {
            $result = New-ProjectSystemMaintenanceResult -Ok $false -Status 'Incompatible' -InstalledVersion $install.Version -LatestVersion $target.Version -UserMessage '目标 Release 在下载前已变化，已拒绝。' -TechnicalDetail 'releaseId/tag/assetId/digest mismatch on re-read'
            Write-MaintainResult $result
            exit 1
        }
        $target = $reread.Identity

        $gate = Get-ProjectSystemUpgradeDecision -InstallIdentity $install -RemoteIdentity $target
        if (-not $gate.Allowed) {
            $result = New-ProjectSystemMaintenanceResult -Ok $false -Status $gate.Status -InstalledVersion $install.Version -LatestVersion $target.Version -UserMessage $gate.Detail -TechnicalDetail $gate.Detail
            Write-MaintainResult $result
            exit 1
        }

        $ownedTemp = New-ProjectSystemOwnedTempDirectory -Prefix 'ProjectSystem-update'
        $zipPath = Join-Path $ownedTemp $target.AssetName
        Write-MaintainProgress '下载并校验发布包…'
        $null = Save-ProjectSystemGitHubAsset -AssetIdentity $target -DestinationPath $zipPath -FixtureRoot $FixtureRoot -ApiBaseUrl $ApiBaseUrl
        $payloadDir = Join-Path $ownedTemp 'payload'
        New-Item -ItemType Directory -Path $payloadDir -Force | Out-Null
        $payloadVerification = Expand-ProjectSystemReleasePackage -ZipPath $zipPath -DestinationRoot $payloadDir -ExpectedSha256 $target.Digest -ExpectedVersion $target.Version -ExpectedTag $target.Tag
        $targetGate = Get-ProjectSystemUpgradeDecision `
            -InstallIdentity $install `
            -RemoteIdentity $target `
            -TargetManifest $payloadVerification.Manifest `
            -TargetPayloadRoot $payloadDir `
            -CurrentSupportedProtocol $script:MaintainSupportedProtocol `
            -CurrentSupportedIdentitySchema $script:MaintainSupportedIdentitySchema
        if (-not $targetGate.Allowed) {
            if (-not [string]::IsNullOrWhiteSpace($HandshakePath)) {
                Write-ProjectSystemUpdateHandshake -Path $HandshakePath -Ok $false -Phase 'ineligible' -Detail $targetGate.Detail
            }
            $result = New-ProjectSystemMaintenanceResult -Ok $false -Status $targetGate.Status -InstalledVersion $install.Version -LatestVersion $target.Version -UserMessage $targetGate.Detail -TechnicalDetail $targetGate.Detail
            Write-MaintainResult $result
            exit 1
        }

        if (-not [string]::IsNullOrWhiteSpace($HandshakePath)) {
            Write-ProjectSystemUpdateHandshake -Path $HandshakePath -Ok $true -Phase 'eligible' -Detail $targetGate.Detail
        }

        if ($WaitForPid -gt 0) {
            Write-MaintainProgress "等待启动器进程 $WaitForPid 退出…"
            Wait-MaintainLauncherPid -ProcessId $WaitForPid -TimeoutSeconds $TimeoutSeconds
        }

        Write-MaintainProgress '备份程序与本机状态…'
        $backup = New-ProjectSystemPairedBackup -ProgramRoot $resolvedProgram -LocalStateRoot $resolvedLocal -BackupRoot $resolvedBackup
        foreach ($cmd in @(Get-Command -CommandType Function -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'Invoke-ProjectSystemLocalStateMigrate_*' })) {
            Remove-Item -LiteralPath ('function:' + $cmd.Name) -Force -ErrorAction SilentlyContinue
        }
        $targetMigrations = Join-Path $payloadDir (Join-Path 'src' (Join-Path 'Distribution' 'Migrations.ps1'))
        if (Test-Path -LiteralPath $targetMigrations -PathType Leaf) {
            . $targetMigrations
        }

        $stateStage = Join-Path $ownedTemp 'state-migrated'
        New-Item -ItemType Directory -Path $stateStage -Force | Out-Null
        $fromSchema = 1
        if ($null -ne $install.Manifest -and $null -ne $install.Manifest.localStateSchemaVersion) {
            $fromSchema = [int]$install.Manifest.localStateSchemaVersion
        }
        $toSchema = 1
        if ($null -ne $payloadVerification.Manifest.localStateSchemaVersion) {
            $toSchema = [int]$payloadVerification.Manifest.localStateSchemaVersion
        }
        if ($env:PROJECTSYSTEM_TEST_FAIL_PHASE -eq 'migrate') {
            throw 'Injected migration failure.'
        }
        Invoke-ProjectSystemLocalStateMigration -SourceRoot $resolvedLocal -DestinationRoot $stateStage -FromSchema $fromSchema -ToSchema $toSchema -PayloadRoot $payloadDir

        Write-MaintainProgress '发布新版本程序文件…'
        if ($env:PROJECTSYSTEM_TEST_FAIL_PHASE -eq 'publish') {
            throw 'Injected publish failure.'
        }
        # Replace ProgramRoot contents with verified payload (same-volume stage).
        $publishStage = New-ProjectSystemSameVolumeStagingDirectory -TargetPath $resolvedProgram
        try {
            Copy-ProjectSystemManifestFiles -SourceRoot $payloadDir -DestinationRoot $publishStage -Manifest $payloadVerification.Manifest
            $null = Assert-ProjectSystemReleaseTree -Root $publishStage -ExpectedVersion $target.Version
            Clear-ProjectSystemDirectoryContents -Root $resolvedProgram
            Copy-ProjectSystemManifestFiles -SourceRoot $publishStage -DestinationRoot $resolvedProgram -Manifest $payloadVerification.Manifest
            $null = Assert-ProjectSystemReleaseTree -Root $resolvedProgram -ExpectedVersion $target.Version
        }
        finally {
            if (Test-Path -LiteralPath $publishStage) {
                Remove-Item -LiteralPath $publishStage -Recurse -Force -ErrorAction SilentlyContinue
            }
        }

        Write-MaintainProgress '切换本机状态…'
        Clear-ProjectSystemDirectoryContents -Root $resolvedLocal
        Copy-ProjectSystemDirectoryTreeExact -SourceRoot $stateStage -DestinationRoot $resolvedLocal

        if ($env:PROJECTSYSTEM_TEST_FAIL_PHASE -eq 'selftest') {
            throw 'Injected SelfTest failure.'
        }
        Write-MaintainProgress '运行新版本 SelfTest…'
        Invoke-MaintainSelfTest -PublishedProgramRoot $resolvedProgram -PublishedSettingsPath $resolvedSettings

        if ($RestartHome) {
            $launcher = Join-Path $resolvedProgram 'ProjectLauncher.ps1'
            $null = Start-ProjectSystemPwshProcess -ArgumentList @(
                '-NoProfile', '-WindowStyle', 'Hidden', '-File', $launcher,
                '-ProgramRoot', $resolvedProgram,
                '-SettingsPath', $resolvedSettings
            ) -NoNewWindow
        }

        $result = New-ProjectSystemMaintenanceResult `
            -Ok $true `
            -Status 'UpdateAvailable' `
            -InstalledVersion $target.Version `
            -LatestVersion $target.Version `
            -ReleaseId $target.ReleaseId `
            -Tag $target.Tag `
            -AssetId $target.AssetId `
            -Digest $target.Digest `
            -HtmlUrl $target.HtmlUrl `
            -UserMessage '更新完成。' `
            -TechnicalDetail 'published+selftest' `
            -RolledBack $false `
            -BackupPath $(if ($null -ne $backup) { [string]$backup.BackupRoot } else { '' })
        Write-MaintainProgress '更新成功。'
        Write-MaintainResult $result
        exit 0
    }
    catch {
        $err = $_.Exception.Message
        $rolled = $false
        $status = 'Incompatible'
        $backupPath = if ($null -ne $backup) { [string]$backup.BackupRoot } else { '' }
        if ($null -ne $backup -and [bool]$backup.Complete) {
            try {
                Restore-ProjectSystemPairedBackup -Backup $backup -ProgramRoot $resolvedProgram -LocalStateRoot $resolvedLocal
                $rolled = $true
            }
            catch {
                $status = 'RollbackFailed'
                $result = New-ProjectSystemMaintenanceResult -Ok $false -Status 'RollbackFailed' -UserMessage "更新失败，且自动回滚失败。备份仍保留，请人工从备份恢复：program=$($backup.ProgramBackup)；local-state=$($backup.LocalStateBackup)。original=$err；rollback=$($_.Exception.Message)" -TechnicalDetail "ROLLBACK-FAILED original=$err; rollback=$($_.Exception.Message)" -RolledBack $false -BackupPath $backupPath
                Write-MaintainResult $result
                exit 1
            }
        }
        if ($err -match '无法验证|Unprovable|InstallUnverifiable') { $status = 'InstallUnverifiable' }
        $result = New-ProjectSystemMaintenanceResult -Ok $false -Status $status -UserMessage $(if ($rolled) { "更新失败，已成对回滚程序与本机状态。$err" } else { "更新失败，未完成发布。$err" }) -TechnicalDetail $err -RolledBack $rolled -BackupPath $backupPath
        Write-MaintainResult $result
        exit 1
    }
    finally {
        if ($ownsMutex -and $null -ne $mutex) {
            $mutex.ReleaseMutex()
        }
        if ($null -ne $mutex) {
            $mutex.Dispose()
        }
        if (-not [string]::IsNullOrWhiteSpace($ownedTemp)) {
            try {
                Remove-ProjectSystemOwnedDirectory -Path $ownedTemp -OwnerPrefix 'ProjectSystem-update'
            }
            catch {
                Write-Host "更新临时目录未能清理：$($_.Exception.Message)" -ForegroundColor Yellow
            }
        }
    }
}
catch {
    $result = New-ProjectSystemMaintenanceResult -Ok $false -Status 'Incompatible' -UserMessage $_.Exception.Message -TechnicalDetail $_.Exception.Message
    Write-MaintainResult $result
    exit 1
}
