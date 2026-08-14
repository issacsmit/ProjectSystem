#Requires -Version 7.0
<#
.SYNOPSIS
  End-to-end verification of ProjectSystem against a unique temp root.
  Calls real module functions — no hardcoded PASS, no mocked core.
#>
[CmdletBinding()]
param(
    [string]$ProgramRoot = $PSScriptRoot,
    [switch]$SkipShortcutCheck,
    [switch]$SkipSelfTest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:Total = 0
$script:Passed = 0
$script:Failed = 0
$script:Results = [System.Collections.Generic.List[object]]::new()

function Write-Check {
    param(
        [string]$Name,
        [bool]$Ok,
        [string]$Detail = ''
    )
    $script:Total++
    if ($Ok) {
        $script:Passed++
        $status = 'PASS'
        Write-Host "  [PASS] $Name" -ForegroundColor Green
    }
    else {
        $script:Failed++
        $status = 'FAIL'
        Write-Host "  [FAIL] $Name" -ForegroundColor Red
        if ($Detail) { Write-Host "         $Detail" -ForegroundColor Red }
    }
    if ($Detail) {
        Write-Host "         $Detail" -ForegroundColor DarkGray
    }
    $script:Results.Add([pscustomobject]@{ Name = $Name; Status = $status; Detail = $Detail })
}

function Assert-True([bool]$Cond, [string]$Msg) {
    if (-not $Cond) { throw $Msg }
}

function Get-TestLinkRawTarget([string]$LinkPath) {
    $item = Get-Item -LiteralPath $LinkPath -Force -ErrorAction Stop
    if ($item.Target -is [array]) {
        return [string]$item.Target[0]
    }
    return [string]$item.Target
}

function Resolve-TestLinkTarget([string]$LinkPath, [string]$RawTarget) {
    if ([IO.Path]::IsPathRooted($RawTarget)) {
        return [IO.Path]::GetFullPath($RawTarget).TrimEnd('\', '/')
    }
    return [IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $LinkPath) $RawTarget)).TrimEnd('\', '/')
}

$modulePath = Join-Path $ProgramRoot 'ProjectSystem.psm1'
$installerPath = Join-Path $ProgramRoot 'Install-ProjectSystem.ps1'
$launcherPath = Join-Path $ProgramRoot 'ProjectLauncher.ps1'

Write-Host '=== ProjectSystem Verification ===' -ForegroundColor Cyan
Write-Host "ProgramRoot: $ProgramRoot"

if (-not (Test-Path -LiteralPath $modulePath)) {
    Write-Host "FATAL: module missing: $modulePath" -ForegroundColor Red
    Write-Host "TOTAL=0 PASSED=0 FAILED=1"
    exit 1
}

Import-Module $modulePath -Force

# Unique temp root for this run
$tempParent = Join-Path ([System.IO.Path]::GetTempPath()) 'ProjectSystemVerify'
if (-not (Test-Path -LiteralPath $tempParent)) {
    New-Item -ItemType Directory -Path $tempParent -Force | Out-Null
}
$runId = (Get-Date).ToString('yyyyMMddHHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
$testRoot = Join-Path $tempParent $runId
New-Item -ItemType Directory -Path $testRoot -Force | Out-Null
Write-Host "TestRoot: $testRoot"
Write-Host ''

try {
    # ---------- 0. V1 settings facade ----------
    Write-Host '--- 0. V1 settings facade ---'
    try {
        $settings = Join-Path $testRoot 'local-state\settings.json'
        $state = Get-ProjectSystemState -SettingsPath $settings

        $expectedStateFields = @(
            'Ok', 'Mode', 'SettingsPath', 'ProjectRoot',
            'Problems', 'UserMessage', 'NextStep', 'TechnicalDetail'
        ) | Sort-Object
        $actualStateFields = @($state.PSObject.Properties.Name | Sort-Object)

        Assert-True ($state.Mode -eq 'FirstRun') 'missing settings must be FirstRun'
        Assert-True ($state.Ok -eq $false) 'missing settings must not be ready'
        Assert-True ($state.SettingsPath -eq [IO.Path]::GetFullPath($settings)) 'settings path must be normalized'
        Assert-True ($null -eq $state.ProjectRoot) 'missing settings must not infer a project root'
        Assert-True (@($state.Problems).Count -gt 0) 'missing settings must report a configuration problem'
        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$state.UserMessage)) 'first-run state must provide a user message'
        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$state.NextStep)) 'first-run state must provide a next step'
        Assert-True (($actualStateFields -join '|') -eq ($expectedStateFields -join '|')) 'state must expose only the V1 state-contract fields'
        Assert-True (-not (Test-Path -LiteralPath $settings)) 'state read must not create settings'
        Assert-True (-not (Test-Path -LiteralPath (Split-Path -Parent $settings))) 'state read must not create a settings root directory'

        foreach ($commandName in @(
                'Get-ProjectSystemState', 'Test-ProjectSystemRoot',
                'Initialize-ProjectSystemSettings', 'Import-ProjectSystemLegacyRoot'
            )) {
            $command = Get-Command -Name $commandName -Module ProjectSystem -ErrorAction SilentlyContinue
            Assert-True ($null -ne $command) "V1 command must be exported: $commandName"
        }

        Write-Check -Name 'V1 settings state is non-mutating on first run' -Ok $true
    }
    catch {
        Write-Check -Name 'V1 settings state is non-mutating on first run' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 0b. V1 persisted settings ----------
    Write-Host '--- 0b. V1 persisted settings ---'
    $persistedSettingsRoot = Join-Path $testRoot 'persisted-settings'
    $configuredProjectRoot = Join-Path $persistedSettingsRoot 'configured-project-root'
    New-Item -ItemType Directory -Path $configuredProjectRoot -Force | Out-Null
    # Ready requires the four ordinary V1 core directories (layout contract).
    foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
        New-Item -ItemType Directory -Path (Join-Path $configuredProjectRoot $coreName) -Force | Out-Null
    }
    $configuredProjectRootJson = $configuredProjectRoot.Replace('\', '/')

    try {
        $validSettings = Join-Path $persistedSettingsRoot 'valid-settings.json'
        $validJson = '{"schemaVersion":1,"projectRoot":"' + $configuredProjectRootJson + '","configuredAt":"2026-08-09T00:00:00.0000000Z"}'
        [IO.File]::WriteAllText($validSettings, $validJson, [Text.UTF8Encoding]::new($false))
        $validBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($validSettings))

        $validState = Get-ProjectSystemState -SettingsPath $validSettings
        $validAfter = [Convert]::ToBase64String([IO.File]::ReadAllBytes($validSettings))
        Assert-True ($validState.Mode -eq 'Ready') 'valid settings must be ready'
        Assert-True ($validState.Ok -eq $true) 'valid settings must report Ok'
        Assert-True ($validState.ProjectRoot -eq [IO.Path]::GetFullPath($configuredProjectRoot)) 'valid settings must normalize projectRoot'
        Assert-True (@($validState.Problems).Count -eq 0) 'valid settings must not report problems'
        Assert-True ($validAfter -eq $validBefore) 'reader must not rewrite valid settings'
        Write-Check -Name 'valid V1 settings are read without mutation' -Ok $true
    }
    catch {
        Write-Check -Name 'valid V1 settings are read without mutation' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $deletedConfiguredRoot = Join-Path $persistedSettingsRoot 'deleted-configured-root'
        $deletedRootSettings = Join-Path $persistedSettingsRoot 'deleted-root-settings.json'
        New-Item -ItemType Directory -Path $deletedConfiguredRoot -Force | Out-Null
        $deletedConfiguredRootJson = $deletedConfiguredRoot.Replace('\', '/')
        $deletedRootJson = '{"schemaVersion":1,"projectRoot":"' + $deletedConfiguredRootJson + '","configuredAt":"2026-08-09T00:00:00.0000000Z"}'
        [IO.File]::WriteAllText($deletedRootSettings, $deletedRootJson, [Text.UTF8Encoding]::new($false))
        $deletedRootBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($deletedRootSettings))
        Remove-Item -LiteralPath $deletedConfiguredRoot -Recurse -Force -ErrorAction Stop

        $blocked = Get-ProjectSystemState -SettingsPath $deletedRootSettings
        $deletedRootAfter = [Convert]::ToBase64String([IO.File]::ReadAllBytes($deletedRootSettings))
        $blockedFields = @($blocked.PSObject.Properties.Name | Sort-Object)
        $expectedBlockedFields = @(
            'Ok', 'Mode', 'SettingsPath', 'ProjectRoot',
            'Problems', 'UserMessage', 'NextStep', 'TechnicalDetail'
        ) | Sort-Object
        Assert-True ($blocked.Mode -eq 'Blocked') 'settings that point to a deleted project root must block startup'
        Assert-True ($blocked.Ok -eq $false) 'a deleted configured root must not be ready'
        Assert-True ((@($blocked.Problems) -join "`n") -match 'root|Root') 'deleted configured root reason must appear in Problems'
        Assert-True (($blockedFields -join '|') -eq ($expectedBlockedFields -join '|')) 'deleted configured root must return only the V1 state-contract fields'
        Assert-True ($deletedRootAfter -eq $deletedRootBefore) 'root revalidation must not rewrite persisted settings bytes'
        Assert-True (-not (Test-Path -LiteralPath $deletedConfiguredRoot)) 'state read must not recreate a deleted configured root'
        Write-Check -Name 'deleted configured root blocks without rewriting persisted settings' -Ok $true
    }
    catch {
        Write-Check -Name 'deleted configured root blocks without rewriting persisted settings' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $malformedSettings = Join-Path $persistedSettingsRoot 'malformed-settings.json'
        [IO.File]::WriteAllText($malformedSettings, '{not-json', [Text.UTF8Encoding]::new($false))
        $before = [IO.File]::ReadAllBytes($malformedSettings)

        $blocked = Get-ProjectSystemState -SettingsPath $malformedSettings
        $after = [IO.File]::ReadAllBytes($malformedSettings)
        Assert-True ($blocked.Mode -eq 'Blocked') 'malformed settings must block startup'
        Assert-True ((@($blocked.Problems) -join "`n") -match 'JSON') 'malformed settings reason must appear in Problems'
        Assert-True ([Convert]::ToBase64String($after) -eq [Convert]::ToBase64String($before)) 'reader must not rewrite corrupt settings'
        Write-Check -Name 'malformed settings block without rewriting bytes' -Ok $true
    }
    catch {
        Write-Check -Name 'malformed settings block without rewriting bytes' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $missingRootSettings = Join-Path $persistedSettingsRoot 'missing-project-root.json'
        $missingRootJson = '{"schemaVersion":1,"configuredAt":"2026-08-09T00:00:00.0000000Z"}'
        [IO.File]::WriteAllText($missingRootSettings, $missingRootJson, [Text.UTF8Encoding]::new($false))
        $before = [IO.File]::ReadAllBytes($missingRootSettings)

        $blocked = Get-ProjectSystemState -SettingsPath $missingRootSettings
        $after = [IO.File]::ReadAllBytes($missingRootSettings)
        Assert-True ($blocked.Mode -eq 'Blocked') 'settings without projectRoot must block startup'
        Assert-True ((@($blocked.Problems) -join "`n") -match 'projectRoot') 'missing projectRoot reason must appear in Problems'
        Assert-True ([Convert]::ToBase64String($after) -eq [Convert]::ToBase64String($before)) 'reader must not rewrite settings without projectRoot'
        Write-Check -Name 'missing projectRoot blocks without rewriting bytes' -Ok $true
    }
    catch {
        Write-Check -Name 'missing projectRoot blocks without rewriting bytes' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $futureSchemaSettings = Join-Path $persistedSettingsRoot 'future-schema.json'
        $futureSchemaJson = '{"schemaVersion":2,"projectRoot":"' + $configuredProjectRootJson + '","configuredAt":"2026-08-09T00:00:00.0000000Z"}'
        [IO.File]::WriteAllText($futureSchemaSettings, $futureSchemaJson, [Text.UTF8Encoding]::new($false))
        $before = [IO.File]::ReadAllBytes($futureSchemaSettings)

        $blocked = Get-ProjectSystemState -SettingsPath $futureSchemaSettings
        $after = [IO.File]::ReadAllBytes($futureSchemaSettings)
        Assert-True ($blocked.Mode -eq 'Blocked') 'unsupported future schema must block startup'
        Assert-True ((@($blocked.Problems) -join "`n") -match 'schemaVersion') 'future schema reason must appear in Problems'
        Assert-True ([Convert]::ToBase64String($after) -eq [Convert]::ToBase64String($before)) 'reader must not rewrite future schema settings'
        Write-Check -Name 'future schema blocks without rewriting bytes' -Ok $true
    }
    catch {
        Write-Check -Name 'future schema blocks without rewriting bytes' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $unexpectedFieldSettings = Join-Path $persistedSettingsRoot 'unexpected-field.json'
        $unexpectedFieldJson = '{"schemaVersion":1,"projectRoot":"' + $configuredProjectRootJson + '","configuredAt":"2026-08-09T00:00:00.0000000Z","unexpected":true}'
        [IO.File]::WriteAllText($unexpectedFieldSettings, $unexpectedFieldJson, [Text.UTF8Encoding]::new($false))
        $before = [IO.File]::ReadAllBytes($unexpectedFieldSettings)

        $blocked = Get-ProjectSystemState -SettingsPath $unexpectedFieldSettings
        $after = [IO.File]::ReadAllBytes($unexpectedFieldSettings)
        Assert-True ($blocked.Mode -eq 'Blocked') 'settings with an unexpected field must block startup'
        Assert-True ((@($blocked.Problems) -join "`n") -match 'field') 'unexpected field reason must appear in Problems'
        Assert-True ([Convert]::ToBase64String($after) -eq [Convert]::ToBase64String($before)) 'reader must not rewrite settings with an unexpected field'
        Write-Check -Name 'unexpected settings field blocks without rewriting bytes' -Ok $true
    }
    catch {
        Write-Check -Name 'unexpected settings field blocks without rewriting bytes' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $wrongCaseSettings = Join-Path $persistedSettingsRoot 'wrong-case-field.json'
        $wrongCaseJson = '{"SchemaVersion":1,"projectRoot":"' + $configuredProjectRootJson + '","configuredAt":"2026-08-09T00:00:00.0000000Z"}'
        [IO.File]::WriteAllText($wrongCaseSettings, $wrongCaseJson, [Text.UTF8Encoding]::new($false))
        $before = [IO.File]::ReadAllBytes($wrongCaseSettings)

        $blocked = Get-ProjectSystemState -SettingsPath $wrongCaseSettings
        $after = [IO.File]::ReadAllBytes($wrongCaseSettings)
        Assert-True ($blocked.Mode -eq 'Blocked') 'settings with wrong-case schemaVersion must block startup'
        Assert-True ((@($blocked.Problems) -join "`n") -match 'field') 'wrong-case field reason must appear in Problems'
        Assert-True ([Convert]::ToBase64String($after) -eq [Convert]::ToBase64String($before)) 'reader must not rewrite settings with a wrong-case field'
        Write-Check -Name 'wrong-case settings field blocks without rewriting bytes' -Ok $true
    }
    catch {
        Write-Check -Name 'wrong-case settings field blocks without rewriting bytes' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $settingsDirectory = Join-Path $persistedSettingsRoot 'settings-directory'
        New-Item -ItemType Directory -Path $settingsDirectory -Force | Out-Null

        $blocked = Get-ProjectSystemState -SettingsPath $settingsDirectory
        $blockedFields = @($blocked.PSObject.Properties.Name | Sort-Object)
        Assert-True ($blocked.Mode -eq 'Blocked') 'settings path that is a directory must block startup'
        Assert-True ((@($blocked.Problems) -join "`n") -match 'file') 'settings directory reason must appear in Problems'
        Assert-True (($blockedFields -join '|') -eq ($expectedStateFields -join '|')) 'settings directory must return only the V1 state-contract fields'
        Write-Check -Name 'settings directory blocks in the V1 state contract' -Ok $true
    }
    catch {
        Write-Check -Name 'settings directory blocks in the V1 state contract' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $nonDirectoryParent = Join-Path $persistedSettingsRoot 'regular-file-parent'
        [IO.File]::WriteAllText($nonDirectoryParent, 'not-a-directory', [Text.UTF8Encoding]::new($false))
        $unresolvableSettings = Join-Path $nonDirectoryParent 'settings.json'

        $blocked = Get-ProjectSystemState -SettingsPath $unresolvableSettings
        $blockedFields = @($blocked.PSObject.Properties.Name | Sort-Object)
        Assert-True ($blocked.Mode -eq 'Blocked') 'settings path below a regular file must block startup'
        Assert-True ((@($blocked.Problems) -join "`n") -match 'path|parent|file') 'unresolvable settings path reason must appear in Problems'
        Assert-True (($blockedFields -join '|') -eq ($expectedStateFields -join '|')) 'unresolvable settings path must return only the V1 state-contract fields'
        Write-Check -Name 'unresolvable settings path blocks in the V1 state contract' -Ok $true
    }
    catch {
        Write-Check -Name 'unresolvable settings path blocks in the V1 state contract' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $atomicSettings = Join-Path $persistedSettingsRoot 'atomic-settings.json'
        $module = Get-Module -Name ProjectSystem -ErrorAction Stop
        $privateWriter = & $module {
            Get-Command -Name Write-ProjectSystemSettingsAtomic -CommandType Function -ErrorAction SilentlyContinue
        }
        Assert-True ($null -ne $privateWriter) 'atomic settings writer must be available to persist settings'
        & $module {
            param($SettingsPath, $ProjectRoot)
            Write-ProjectSystemSettingsAtomic -SettingsPath $SettingsPath -ProjectRoot $ProjectRoot
        } $atomicSettings $configuredProjectRoot

        $atomicState = Get-ProjectSystemState -SettingsPath $atomicSettings
        $ownTemps = @(Get-ChildItem -LiteralPath $persistedSettingsRoot -Filter 'atomic-settings.json.*.tmp' -Force)
        Assert-True ($atomicState.Mode -eq 'Ready') 'atomic writer must persist readable V1 settings'
        Assert-True ($ownTemps.Count -eq 0) 'successful atomic writer must not leave a temporary file'

        $replaceSettings = Join-Path $persistedSettingsRoot 'replace-settings.json'
        [IO.File]::WriteAllText($replaceSettings, 'old-settings-content', [Text.UTF8Encoding]::new($false))
        $replaceBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($replaceSettings))
        & $module {
            param($SettingsPath, $ProjectRoot)
            Write-ProjectSystemSettingsAtomic -SettingsPath $SettingsPath -ProjectRoot $ProjectRoot
        } $replaceSettings $configuredProjectRoot
        $replaceAfter = [Convert]::ToBase64String([IO.File]::ReadAllBytes($replaceSettings))
        $replaceState = Get-ProjectSystemState -SettingsPath $replaceSettings
        $replaceTemps = @(Get-ChildItem -LiteralPath $persistedSettingsRoot -Filter 'replace-settings.json.*.tmp' -Force)
        Assert-True ($replaceState.Mode -eq 'Ready') 'atomic writer must replace an existing settings file with readable V1 settings'
        Assert-True ($replaceAfter -ne $replaceBefore) 'atomic writer must replace existing settings bytes'
        Assert-True ($replaceTemps.Count -eq 0) 'atomic writer must not leave replacement temporary files'
        Write-Check -Name 'atomic settings writer persists a readable file' -Ok $true
    }
    catch {
        Write-Check -Name 'atomic settings writer persists a readable file' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $writeFailureTarget = Join-Path $persistedSettingsRoot 'write-failure-target'
        $unrelatedTemp = "$writeFailureTarget.unrelated.tmp"
        New-Item -ItemType Directory -Path $writeFailureTarget -Force | Out-Null
        [IO.File]::WriteAllText($unrelatedTemp, 'keep-this-temp', [Text.UTF8Encoding]::new($false))
        $unrelatedTempBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($unrelatedTemp))
        $privateWriter = & $module {
            Get-Command -Name Write-ProjectSystemSettingsAtomic -CommandType Function -ErrorAction SilentlyContinue
        }
        Assert-True ($null -ne $privateWriter) 'atomic settings writer must be available before cleanup is tested'
        $writerThrew = $false
        try {
            & $module {
                param($SettingsPath, $ProjectRoot)
                Write-ProjectSystemSettingsAtomic -SettingsPath $SettingsPath -ProjectRoot $ProjectRoot
            } $writeFailureTarget $configuredProjectRoot
        }
        catch {
            $writerThrew = $true
        }

        $survivingTemps = @(Get-ChildItem -LiteralPath $persistedSettingsRoot -Filter 'write-failure-target.*.tmp' -Force)
        $unrelatedTempAfter = [Convert]::ToBase64String([IO.File]::ReadAllBytes($unrelatedTemp))
        Assert-True $writerThrew 'atomic writer must surface a replacement failure'
        Assert-True (Test-Path -LiteralPath $unrelatedTemp -PathType Leaf) 'failed atomic write must retain an unrelated temporary file'
        Assert-True ($survivingTemps.Count -eq 1) 'failed atomic write must clean only its own temporary file'
        Assert-True ($survivingTemps[0].FullName -eq [IO.Path]::GetFullPath($unrelatedTemp)) 'failed atomic write must retain the unrelated temporary file unchanged'
        Assert-True ($unrelatedTempAfter -eq $unrelatedTempBefore) 'failed atomic write must retain unrelated temporary bytes unchanged'
        Write-Check -Name 'failed atomic write cleans only its own temporary file' -Ok $true
    }
    catch {
        Write-Check -Name 'failed atomic write cleans only its own temporary file' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 0c. V1 root safety and explicit initialization ----------
    Write-Host '--- 0c. V1 root safety and explicit initialization ---'
    try {
        $rootSafetyArea = Join-Path $testRoot 'v1-root-safety'
        $validRoot = Join-Path $rootSafetyArea 'valid-root'
        $settingsParent = Join-Path $rootSafetyArea 'settings'
        $settings = Join-Path $settingsParent 'settings.json'
        $missingRoot = Join-Path $rootSafetyArea 'missing-root'
        $missingSettings = Join-Path $settingsParent 'missing-root-settings.json'
        $uncSettings = Join-Path $settingsParent 'unc-root-settings.json'
        $nonCloudRoot = Join-Path $rootSafetyArea 'non-cloud-root'
        $ancestorTarget = Join-Path $rootSafetyArea 'ancestor-target'
        $ancestorJunction = Join-Path $rootSafetyArea 'ancestor-junction'
        $ancestorSelectedRoot = Join-Path $ancestorJunction 'selected-root'
        New-Item -ItemType Directory -Path $validRoot, $nonCloudRoot, (Join-Path $ancestorTarget 'selected-root') -Force | Out-Null
        New-Item -ItemType Junction -Path $ancestorJunction -Target $ancestorTarget -ErrorAction Stop | Out-Null

        $validCheck = Test-ProjectSystemRoot -RootPath $validRoot
        $expectedRootCheckFields = @('Ok', 'RootPath', 'Problems', 'VolumeType', 'FileSystem', 'IsWritable') | Sort-Object
        $actualRootCheckFields = @($validCheck.PSObject.Properties.Name | Sort-Object)
        Assert-True $validCheck.Ok 'an existing unique temp directory must pass root validation'
        Assert-True ($validCheck.RootPath -eq [IO.Path]::GetFullPath($validRoot)) 'root validation must normalize the existing directory path'
        Assert-True ($validCheck.VolumeType -eq 'Fixed') 'the verification temp directory must be on a fixed volume'
        Assert-True ($validCheck.FileSystem -eq 'NTFS') 'the verification temp directory must be on NTFS'
        Assert-True $validCheck.IsWritable 'the verification temp directory must pass the write probe'
        Assert-True (($actualRootCheckFields -join '|') -eq ($expectedRootCheckFields -join '|')) 'root validation must return only its diagnostic contract fields'
        Assert-True (@(Get-ChildItem -LiteralPath $validRoot -Force).Count -eq 0) 'root validation must clean its unique write probe'
        Assert-True (-not (Test-Path -LiteralPath $settingsParent)) 'settings parent must not exist before explicit setup'

        $nonCloudCheck = Test-ProjectSystemRoot -RootPath $nonCloudRoot
        Assert-True $nonCloudCheck.Ok 'a normal verification temp directory must not be rejected as a Cloud Files sync root'

        $module = Get-Module -Name ProjectSystem -ErrorAction Stop
        $cloudInteropType = & $module { Get-ProjectSystemCloudFilesInteropType }
        $cloudInteropMethod = $cloudInteropType.GetMethod('CfGetSyncRootInfoByPath')
        $searchPathAttributes = @($cloudInteropMethod.GetCustomAttributes([Runtime.InteropServices.DefaultDllImportSearchPathsAttribute], $false))
        Assert-True ($searchPathAttributes.Count -eq 1) 'Cloud Files interop must declare a DLL search-path restriction'
        Assert-True ($searchPathAttributes[0].Paths -eq [Runtime.InteropServices.DllImportSearchPath]::System32) 'Cloud Files interop must resolve CldApi.dll from System32 only'

        $ancestorCheck = Test-ProjectSystemRoot -RootPath $ancestorSelectedRoot
        Assert-True (-not $ancestorCheck.Ok) 'a root beneath an ancestor junction must be rejected'
        Assert-True ((@($ancestorCheck.Problems) -join "`n") -match 'reparse') 'ancestor junction rejection must report the reparse-point reason'

        $missingCheck = Test-ProjectSystemRoot -RootPath $missingRoot
        Assert-True (-not $missingCheck.Ok) 'a missing configured root must block validation'
        Assert-True (-not (Test-Path -LiteralPath $missingRoot)) 'root validation must not create a missing configured root'
        $missingState = Initialize-ProjectSystemSettings -ProjectRoot $missingRoot -SettingsPath $missingSettings
        Assert-True ($missingState.Mode -eq 'Blocked') 'initialization must block a missing configured root'
        Assert-True (-not (Test-Path -LiteralPath $missingRoot)) 'blocked initialization must not create a missing configured root'
        Assert-True (-not (Test-Path -LiteralPath $missingSettings)) 'blocked initialization must not write settings for a missing root'
        Assert-True (-not (Test-Path -LiteralPath $settingsParent)) 'blocked initialization must not create the settings parent'

        $uncRoot = "\\ProjectSystemRootSafety-$([guid]::NewGuid().ToString('N'))\share\root"
        $uncCheck = Test-ProjectSystemRoot -RootPath $uncRoot
        Assert-True (-not $uncCheck.Ok) 'a UNC-shaped root must be rejected'
        Assert-True ((@($uncCheck.Problems) -join "`n") -match 'UNC|network') 'UNC rejection must explain that a network root is unsafe'
        $uncState = Initialize-ProjectSystemSettings -ProjectRoot $uncRoot -SettingsPath $uncSettings
        Assert-True ($uncState.Mode -eq 'Blocked') 'initialization must block a UNC-shaped root'
        Assert-True (-not (Test-Path -LiteralPath $uncSettings)) 'blocked UNC initialization must not write settings'
        Assert-True (-not (Test-Path -LiteralPath $settingsParent)) 'blocked UNC initialization must not create the settings parent'

        $ready = Initialize-ProjectSystemSettings -ProjectRoot $validRoot -SettingsPath $settings
        $expectedLayout = @('00-Inbox', '10-Active', '90-Archive', '_Templates')
        $actualLayout = @(Get-ChildItem -LiteralPath $validRoot -Directory -Force | Select-Object -ExpandProperty Name | Sort-Object)
        $expectedLayoutSorted = @($expectedLayout | Sort-Object)
        $missingLayout = @($expectedLayout | Where-Object { -not (Test-Path -LiteralPath (Join-Path $validRoot $_)) })
        Assert-True ($ready.Mode -eq 'Ready') 'explicit setup must return a Ready state'
        Assert-True ($ready.ProjectRoot -eq [IO.Path]::GetFullPath($validRoot)) 'explicit setup must return the configured root'
        Assert-True ($missingLayout.Count -eq 0) 'explicit setup must create the V1 layout'
        Assert-True (($actualLayout -join '|') -eq ($expectedLayoutSorted -join '|')) 'explicit setup must create exactly the four V1 layout folders'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $validRoot '_Shared'))) '_Shared must not be created by V1'
        Assert-True (Test-Path -LiteralPath $settingsParent -PathType Container) 'explicit setup must create the settings parent only after root validation'
        Assert-True (Test-Path -LiteralPath $settings -PathType Leaf) 'explicit setup must persist settings only after validation'
        Write-Check -Name 'root safety blocks unsafe roots and explicit setup creates only the V1 layout' -Ok $true
    }
    catch {
        Write-Check -Name 'root safety blocks unsafe roots and explicit setup creates only the V1 layout' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 0d. V1 state-gated launcher, explicit import, and installer ----------
    Write-Host '--- 0d. V1 launcher and installer state gate ---'
    try {
        $launcherStateArea = Join-Path $testRoot 'v1-launcher-state'
        $firstRunSettings = Join-Path $launcherStateArea 'first-run\settings.json'
        $firstRunRoot = Join-Path $launcherStateArea 'first-run-root'
        $firstRunOut = & pwsh -NoProfile -File $launcherPath -SelfTest -ProgramRoot $ProgramRoot -SettingsPath $firstRunSettings -ProjectsRoot $firstRunRoot 2>&1 | Out-String
        $firstRunCode = $LASTEXITCODE

        Assert-True ($firstRunCode -eq 0) "first-run launcher self-test must succeed: $($firstRunOut.Trim())"
        Assert-True ($firstRunOut -match 'STATE_MODE=FirstRun') 'missing settings must reach the FirstRun state gate'
        Assert-True ($firstRunOut -match 'FIRST_RUN_SETUP_ROUTE_OK=1') 'missing settings must present only the setup route'
        Assert-True (-not (Test-Path -LiteralPath $firstRunRoot)) 'first-run launcher must not create an injected project root'
        Assert-True (-not (Test-Path -LiteralPath $firstRunSettings)) 'first-run launcher must not create settings'
        Assert-True (-not (Test-Path -LiteralPath (Split-Path -Parent $firstRunSettings))) 'first-run launcher must not create the settings directory'

        $blockedSettingsParent = Join-Path $launcherStateArea 'blocked'
        $blockedSettings = Join-Path $blockedSettingsParent 'settings.json'
        $blockedRoot = Join-Path $launcherStateArea 'blocked-root'
        New-Item -ItemType Directory -Path $blockedSettingsParent -Force | Out-Null
        $blockedJson = '{"schemaVersion":1,"projectRoot":"' + $blockedRoot.Replace('\', '/') + '","configuredAt":"2026-08-09T00:00:00.0000000Z"}'
        [IO.File]::WriteAllText($blockedSettings, $blockedJson, [Text.UTF8Encoding]::new($false))
        $blockedBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($blockedSettings))
        $blockedOut = & pwsh -NoProfile -File $launcherPath -SelfTest -ProgramRoot $ProgramRoot -SettingsPath $blockedSettings -ProjectsRoot $blockedRoot 2>&1 | Out-String
        $blockedCode = $LASTEXITCODE
        $blockedAfter = [Convert]::ToBase64String([IO.File]::ReadAllBytes($blockedSettings))

        Assert-True ($blockedCode -eq 0) "blocked launcher self-test must succeed: $($blockedOut.Trim())"
        Assert-True ($blockedOut -match 'STATE_MODE=Blocked') 'invalid configured root must reach the Blocked state gate'
        Assert-True ($blockedOut -match 'BLOCKED_DIAGNOSTIC_ROUTE_OK=1') 'blocked launcher must present only the diagnostic/repair route'
        Assert-True ($blockedOut -match ('BLOCKED_SETTINGS_PATH=' + [regex]::Escape([IO.Path]::GetFullPath($blockedSettings)))) 'blocked launcher must present the exact settings path'
        Assert-True ($blockedOut -match ('BLOCKED_PROBLEMS=.*' + [regex]::Escape([IO.Path]::GetFullPath($blockedRoot)))) 'blocked launcher must present the configured missing root in its diagnostic problems'
        Assert-True ($blockedOut -match 'BLOCKED_PROBLEMS=.*(does not exist|missing|unsafe|不存在|不安全)') 'blocked launcher must present an understandable missing or unsafe root reason'
        Assert-True (-not (Test-Path -LiteralPath $blockedRoot)) 'blocked launcher must not create the invalid configured root'
        Assert-True ($blockedAfter -eq $blockedBefore) 'blocked launcher must not rewrite settings bytes'
        Write-Check -Name 'launcher gates FirstRun and Blocked states without creating roots' -Ok $true
    }
    catch {
        Write-Check -Name 'launcher gates FirstRun and Blocked states without creating roots' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $legacyArea = Join-Path $testRoot 'v1-legacy-import'
        $legacyConfig = Join-Path $legacyArea 'legacy-config.json'
        $legacyRoot = Join-Path $legacyArea 'legacy-root'
        $importSettings = Join-Path $legacyArea 'new-state\settings.json'
        New-Item -ItemType Directory -Path $legacyRoot -Force | Out-Null
        foreach ($folderName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $legacyRoot $folderName) -Force | Out-Null
        }
        $legacySentinel = Join-Path $legacyRoot 'legacy-sentinel.txt'
        Set-Content -LiteralPath $legacySentinel -Value 'LEGACY-ROOT-UNTOUCHED' -Encoding utf8NoBOM
        $legacyProjectFile = Join-Path $legacyRoot '10-Active\existing-project\legacy-work.txt'
        New-Item -ItemType Directory -Path (Split-Path -Parent $legacyProjectFile) -Force | Out-Null
        [IO.File]::WriteAllText($legacyProjectFile, 'LEGACY-PROJECT-CONTENT', [Text.UTF8Encoding]::new($false))
        $legacySentinelBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($legacySentinel))
        $legacyFilesBefore = @(Get-ChildItem -LiteralPath $legacyRoot -File -Recurse -Force | Sort-Object FullName | ForEach-Object {
                $hash = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
                '{0}|{1}' -f $_.FullName, $hash
            })
        $legacyJson = '{"ProjectsRoot":"' + $legacyRoot.Replace('\', '/') + '"}'
        [IO.File]::WriteAllText($legacyConfig, $legacyJson, [Text.UTF8Encoding]::new($false))
        $legacyBytesBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($legacyConfig))

        $unconfirmedRejected = $false
        try {
            Import-ProjectSystemLegacyRoot -LegacyConfigPath $legacyConfig -ProjectRoot $legacyRoot -SettingsPath $importSettings | Out-Null
        }
        catch {
            $unconfirmedRejected = $true
        }
        Assert-True $unconfirmedRejected 'legacy import must require an explicit -Confirmed switch'
        Assert-True (-not (Test-Path -LiteralPath $importSettings)) 'unconfirmed legacy import must not write settings'

        $importResult = Import-ProjectSystemLegacyRoot -LegacyConfigPath $legacyConfig -ProjectRoot $legacyRoot -SettingsPath $importSettings -Confirmed
        $importState = $importResult.State
        $legacyBytesAfter = [Convert]::ToBase64String([IO.File]::ReadAllBytes($legacyConfig))
        $legacySentinelAfter = [Convert]::ToBase64String([IO.File]::ReadAllBytes($legacySentinel))
        $legacyFilesAfter = @(Get-ChildItem -LiteralPath $legacyRoot -File -Recurse -Force | Sort-Object FullName | ForEach-Object {
                $hash = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
                '{0}|{1}' -f $_.FullName, $hash
            })
        Assert-True ($importState.Mode -eq 'Ready') 'confirmed legacy import must validate the selected legacy root and write only new settings'
        Assert-True ($importState.ProjectRoot -eq [IO.Path]::GetFullPath($legacyRoot)) 'legacy import must retain the explicitly confirmed legacy root'
        Assert-True ($importResult.LegacyCandidate -eq [IO.Path]::GetFullPath($legacyRoot)) 'legacy import must surface its read-only legacy root candidate'
        $importStateFields = @($importState.PSObject.Properties.Name | Sort-Object)
        Assert-True (($importStateFields -join '|') -eq ($expectedStateFields -join '|')) 'legacy import must preserve the canonical eight-field state contract'
        Assert-True ($legacyBytesAfter -eq $legacyBytesBefore) 'legacy config bytes must remain unchanged'
        Assert-True ($legacySentinelAfter -eq $legacySentinelBefore) 'legacy root contents must remain unchanged'
        Assert-True (($legacyFilesAfter -join "`n") -eq ($legacyFilesBefore -join "`n")) 'legacy root ordinary-file manifest and hashes must remain unchanged'
        Write-Check -Name 'legacy import requires confirmation and preserves legacy source data' -Ok $true
    }
    catch {
        Write-Check -Name 'legacy import requires confirmation and preserves legacy source data' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        Assert-True (Test-Path -LiteralPath $windowsPowerShell) 'Windows PowerShell 5 host must be available to verify the version gate'
        $versionGateArea = Join-Path $testRoot 'v1-installer-version-gate'
        $versionGateRoot = Join-Path $versionGateArea 'must-not-create-root'
        $versionGateSettings = Join-Path $versionGateArea 'must-not-create-settings\settings.json'
        $versionGateDesktop = Join-Path $versionGateArea 'must-not-create-desktop'
        $versionGateOut = & $windowsPowerShell -NoProfile -File $installerPath -ProjectsRoot $versionGateRoot -ProgramRoot $ProgramRoot -SettingsPath $versionGateSettings -DesktopPath $versionGateDesktop -Confirmed 2>&1 | Out-String
        $versionGateCode = $LASTEXITCODE
        Assert-True ($versionGateCode -ne 0) 'PowerShell below 7 must reject the installer'
        Assert-True (-not (Test-Path -LiteralPath $versionGateRoot)) 'PowerShell below 7 must reject before creating a root'
        Assert-True (-not (Test-Path -LiteralPath $versionGateSettings)) 'PowerShell below 7 must reject before writing settings'
        Assert-True (-not (Test-Path -LiteralPath $versionGateDesktop)) 'PowerShell below 7 must reject before creating shortcuts'
        Write-Check -Name 'installer rejects PowerShell below 7 before setup writes' -Ok $true -Detail "exit=$versionGateCode"
    }
    catch {
        Write-Check -Name 'installer rejects PowerShell below 7 before setup writes' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $preflightArea = Join-Path $testRoot 'v1-installer-preflight'
        $preflightProgram = Join-Path $preflightArea 'program-without-launcher'
        $preflightRoot = Join-Path $preflightArea 'existing-project-root'
        $preflightSettings = Join-Path $preflightArea 'local-state\settings.json'
        $preflightDesktop = Join-Path $preflightArea 'desktop'
        New-Item -ItemType Directory -Path $preflightProgram, $preflightRoot, $preflightDesktop -Force | Out-Null
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $preflightProgram 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $ProgramRoot 'src') -Destination (Join-Path $preflightProgram 'src') -Recurse -Force
        Copy-Item -LiteralPath $installerPath -Destination (Join-Path $preflightProgram 'Install-ProjectSystem.ps1') -Force
        $preflightOut = & pwsh -NoProfile -File (Join-Path $preflightProgram 'Install-ProjectSystem.ps1') -ProjectsRoot $preflightRoot -ProgramRoot $preflightProgram -SettingsPath $preflightSettings -DesktopPath $preflightDesktop -Confirmed 2>&1 | Out-String
        $preflightCode = $LASTEXITCODE
        $preflightRootItems = @(Get-ChildItem -LiteralPath $preflightRoot -Force)
        Assert-True ($preflightCode -ne 0) 'installer must reject a missing launcher prerequisite'
        Assert-True (-not (Test-Path -LiteralPath $preflightSettings)) 'missing launcher must fail before settings are written'
        Assert-True ($preflightRootItems.Count -eq 0) 'missing launcher must fail before V1 layout is created'
        Write-Check -Name 'installer validates launcher preflight before persistent setup' -Ok $true -Detail "exit=$preflightCode"
    }
    catch {
        Write-Check -Name 'installer validates launcher preflight before persistent setup' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $shortcutPreflightArea = Join-Path $testRoot 'v1-installer-shortcut-preflight'
        $shortcutPreflightProgram = Join-Path $shortcutPreflightArea 'program'
        $shortcutPreflightRoot = Join-Path $shortcutPreflightArea 'existing-project-root'
        $shortcutPreflightSettings = Join-Path $shortcutPreflightArea 'existing-state\settings.json'
        $shortcutPreflightDesktop = Join-Path $shortcutPreflightArea 'desktop'
        New-Item -ItemType Directory -Path $shortcutPreflightProgram, $shortcutPreflightRoot, $shortcutPreflightDesktop -Force | Out-Null
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $shortcutPreflightProgram 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $ProgramRoot 'src') -Destination (Join-Path $shortcutPreflightProgram 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $shortcutPreflightProgram 'ProjectLauncher.ps1') -Force
        Copy-Item -LiteralPath $installerPath -Destination (Join-Path $shortcutPreflightProgram 'Install-ProjectSystem.ps1') -Force

        $existingState = Initialize-ProjectSystemSettings -ProjectRoot $shortcutPreflightRoot -SettingsPath $shortcutPreflightSettings
        Assert-True ($existingState.Mode -eq 'Ready') 'shortcut preflight requires an existing valid V1 settings file'
        $settingsBytesBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($shortcutPreflightSettings))
        $rootSentinel = Join-Path $shortcutPreflightRoot 'root-sentinel.txt'
        [IO.File]::WriteAllText($rootSentinel, 'ROOT-MANIFEST-UNCHANGED', [Text.UTF8Encoding]::new($false))
        $rootManifestBefore = @(Get-ChildItem -LiteralPath $shortcutPreflightRoot -File -Recurse -Force | Sort-Object FullName | ForEach-Object {
                $hash = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
                '{0}|{1}' -f $_.FullName, $hash
            })
        $activeShortcutConflict = Join-Path $shortcutPreflightDesktop '正在进行的项目.lnk'
        New-Item -ItemType Directory -Path $activeShortcutConflict -Force | Out-Null
        $conflictSentinel = Join-Path $activeShortcutConflict 'conflict-sentinel.txt'
        [IO.File]::WriteAllText($conflictSentinel, 'CONFLICT-DIRECTORY-UNCHANGED', [Text.UTF8Encoding]::new($false))
        $conflictBytesBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($conflictSentinel))

        $shortcutPreflightOut = & pwsh -NoProfile -File (Join-Path $shortcutPreflightProgram 'Install-ProjectSystem.ps1') -ProjectsRoot $shortcutPreflightRoot -ProgramRoot $shortcutPreflightProgram -SettingsPath $shortcutPreflightSettings -DesktopPath $shortcutPreflightDesktop -Confirmed 2>&1 | Out-String
        $shortcutPreflightCode = $LASTEXITCODE
        $settingsBytesAfter = [Convert]::ToBase64String([IO.File]::ReadAllBytes($shortcutPreflightSettings))
        $rootManifestAfter = @(Get-ChildItem -LiteralPath $shortcutPreflightRoot -File -Recurse -Force | Sort-Object FullName | ForEach-Object {
                $hash = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
                '{0}|{1}' -f $_.FullName, $hash
            })
        $conflictBytesAfter = [Convert]::ToBase64String([IO.File]::ReadAllBytes($conflictSentinel))

        Assert-True ($shortcutPreflightCode -ne 0) 'installer must reject a shortcut target that is a directory'
        Assert-True ($shortcutPreflightOut -match '快捷方式预检失败.*未提交') 'shortcut preflight failure must explicitly state that setup was not committed'
        Assert-True ($settingsBytesAfter -eq $settingsBytesBefore) 'shortcut preflight failure must not rewrite existing settings bytes'
        Assert-True (($rootManifestAfter -join "`n") -eq ($rootManifestBefore -join "`n")) 'shortcut preflight failure must not change the root ordinary-file manifest'
        Assert-True (Test-Path -LiteralPath $activeShortcutConflict -PathType Container) 'shortcut conflict directory must remain a directory'
        Assert-True ($conflictBytesAfter -eq $conflictBytesBefore) 'shortcut conflict directory contents must remain unchanged'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $shortcutPreflightDesktop 'ProjectSystem.lnk'))) 'shortcut preflight failure must not create ProjectSystem.lnk'
        Write-Check -Name 'installer shortcut preflight rejects a directory without committing setup' -Ok $true -Detail "exit=$shortcutPreflightCode"
    }
    catch {
        Write-Check -Name 'installer shortcut preflight rejects a directory without committing setup' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $foreignShortcutArea = Join-Path $testRoot 'v1-installer-foreign-shortcut'
        $foreignShortcutProgram = Join-Path $foreignShortcutArea 'program'
        $foreignShortcutRoot = Join-Path $foreignShortcutArea 'existing-project-root'
        $foreignShortcutSettings = Join-Path $foreignShortcutArea 'existing-state\settings.json'
        $foreignShortcutDesktop = Join-Path $foreignShortcutArea 'desktop'
        New-Item -ItemType Directory -Path $foreignShortcutProgram, $foreignShortcutRoot, $foreignShortcutDesktop -Force | Out-Null
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $foreignShortcutProgram 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $ProgramRoot 'src') -Destination (Join-Path $foreignShortcutProgram 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $foreignShortcutProgram 'ProjectLauncher.ps1') -Force
        Copy-Item -LiteralPath $installerPath -Destination (Join-Path $foreignShortcutProgram 'Install-ProjectSystem.ps1') -Force

        $foreignExistingState = Initialize-ProjectSystemSettings -ProjectRoot $foreignShortcutRoot -SettingsPath $foreignShortcutSettings
        Assert-True ($foreignExistingState.Mode -eq 'Ready') 'foreign shortcut preflight requires an existing valid V1 settings file'
        $foreignSettingsBytesBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($foreignShortcutSettings))
        $foreignRootSentinel = Join-Path $foreignShortcutRoot 'root-sentinel.txt'
        [IO.File]::WriteAllText($foreignRootSentinel, 'FOREIGN-SHORTCUT-ROOT-UNCHANGED', [Text.UTF8Encoding]::new($false))
        $foreignRootManifestBefore = @(Get-ChildItem -LiteralPath $foreignShortcutRoot -File -Recurse -Force | Sort-Object FullName | ForEach-Object {
                $hash = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
                '{0}|{1}' -f $_.FullName, $hash
            })
        $foreignShortcutPath = Join-Path $foreignShortcutDesktop 'ProjectSystem.lnk'
        $foreignWsh = New-Object -ComObject WScript.Shell
        $foreignShortcut = $foreignWsh.CreateShortcut($foreignShortcutPath)
        $foreignShortcut.TargetPath = (Join-Path $env:SystemRoot 'System32\notepad.exe')
        $foreignShortcut.Arguments = 'foreign-document.txt'
        $foreignShortcut.WorkingDirectory = $foreignShortcutDesktop
        $foreignShortcut.Description = 'EXTERNAL-NOT-PROJECTSYSTEM'
        $foreignShortcut.Save()
        $foreignBefore = $foreignWsh.CreateShortcut($foreignShortcutPath)
        $foreignBeforeSignature = '{0}|{1}|{2}|{3}|{4}' -f $foreignBefore.TargetPath, $foreignBefore.Arguments, $foreignBefore.WorkingDirectory, $foreignBefore.Description, $foreignBefore.IconLocation

        $foreignShortcutOut = & pwsh -NoProfile -File (Join-Path $foreignShortcutProgram 'Install-ProjectSystem.ps1') -ProjectsRoot $foreignShortcutRoot -ProgramRoot $foreignShortcutProgram -SettingsPath $foreignShortcutSettings -DesktopPath $foreignShortcutDesktop -Confirmed 2>&1 | Out-String
        $foreignShortcutCode = $LASTEXITCODE
        $foreignSettingsBytesAfter = [Convert]::ToBase64String([IO.File]::ReadAllBytes($foreignShortcutSettings))
        $foreignRootManifestAfter = @(Get-ChildItem -LiteralPath $foreignShortcutRoot -File -Recurse -Force | Sort-Object FullName | ForEach-Object {
                $hash = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
                '{0}|{1}' -f $_.FullName, $hash
            })
        $foreignAfter = $foreignWsh.CreateShortcut($foreignShortcutPath)
        $foreignAfterSignature = '{0}|{1}|{2}|{3}|{4}' -f $foreignAfter.TargetPath, $foreignAfter.Arguments, $foreignAfter.WorkingDirectory, $foreignAfter.Description, $foreignAfter.IconLocation

        Assert-True ($foreignShortcutCode -ne 0) 'installer must reject a same-name shortcut it does not own'
        Assert-True ($foreignShortcutOut -match '快捷方式预检失败.*未提交') 'foreign shortcut rejection must explicitly state that setup was not committed'
        Assert-True ($foreignSettingsBytesAfter -eq $foreignSettingsBytesBefore) 'foreign shortcut rejection must not rewrite existing settings bytes'
        Assert-True (($foreignRootManifestAfter -join "`n") -eq ($foreignRootManifestBefore -join "`n")) 'foreign shortcut rejection must not change the root ordinary-file manifest'
        Assert-True ($foreignAfterSignature -eq $foreignBeforeSignature) 'installer must not overwrite a same-name shortcut it does not own'
        Write-Check -Name 'installer shortcut preflight preserves a foreign same-name shortcut' -Ok $true -Detail "exit=$foreignShortcutCode"
    }
    catch {
        Write-Check -Name 'installer shortcut preflight preserves a foreign same-name shortcut' -Ok $false -Detail $_.Exception.Message
    }

    try {
        # Deterministic replace-after-create (pre-cleanup): temp installer copy waits
        # on a gate AFTER the first successful WSH Save, then throws so shipped cleanup
        # runs. It does NOT fail by blocking the next CreateNew; the throw after first
        # Save is the failure trigger. Parent replaces the path with a foreign ordinary
        # file before releasing the gate. Stages are observable FS facts + gate file.
        $cleanupIdentityArea = Join-Path $testRoot 'v1-installer-cleanup-identity'
        $cleanupIdentityProgram = Join-Path $cleanupIdentityArea 'program'
        $cleanupIdentityRoot = Join-Path $cleanupIdentityArea 'existing-project-root'
        $cleanupIdentitySettings = Join-Path $cleanupIdentityArea 'existing-state\settings.json'
        $cleanupIdentityDesktop = Join-Path $cleanupIdentityArea 'desktop'
        $cleanupIdentitySync = Join-Path $cleanupIdentityArea 'sync'
        New-Item -ItemType Directory -Path $cleanupIdentityProgram, $cleanupIdentityRoot, $cleanupIdentityDesktop, $cleanupIdentitySync -Force | Out-Null
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $cleanupIdentityProgram 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $ProgramRoot 'src') -Destination (Join-Path $cleanupIdentityProgram 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $cleanupIdentityProgram 'ProjectLauncher.ps1') -Force
        Copy-Item -LiteralPath $installerPath -Destination (Join-Path $cleanupIdentityProgram 'Install-ProjectSystem.ps1') -Force

        $cleanupIdentityState = Initialize-ProjectSystemSettings -ProjectRoot $cleanupIdentityRoot -SettingsPath $cleanupIdentitySettings
        Assert-True ($cleanupIdentityState.Mode -eq 'Ready') 'cleanup identity regression requires an existing valid V1 settings file'

        $firstShortcutPath = Join-Path $cleanupIdentityDesktop 'ProjectSystem.lnk'
        $secondShortcutPath = Join-Path $cleanupIdentityDesktop '正在进行的项目.lnk'
        $foreignPayload = "FOREIGN-ORDINARY-REPLACEMENT-$([guid]::NewGuid().ToString('N'))"
        $foreignUtf8 = [Text.UTF8Encoding]::new($false)
        $foreignBytes = $foreignUtf8.GetBytes($foreignPayload)
        $foreignShaExpected = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($foreignBytes)).Replace('-', '')
        $stageFirstReady = Join-Path $cleanupIdentitySync 'first-ready.txt'
        $stageReplaced = Join-Path $cleanupIdentitySync 'first-replaced.txt'
        $stageBlocked = Join-Path $cleanupIdentitySync 'second-blocked.txt'

        $installerScript = Join-Path $cleanupIdentityProgram 'Install-ProjectSystem.ps1'
        # After first no-replace publish, gate then throw so cleanup runs; parent swaps
        # final path for a foreign ordinary file. Published finals are never auto-deleted.
        $installerSourceText = [IO.File]::ReadAllText($installerScript)
        $gateNeedle = '# === PROJECTSYSTEM_AFTER_NOREPLACE_PUBLISH ==='
        Assert-True ($installerSourceText.Contains($gateNeedle)) 'installer source must contain AFTER_NOREPLACE_PUBLISH marker'
        $gateInjection = @'
# === PROJECTSYSTEM_AFTER_NOREPLACE_PUBLISH ===
        if ($env:PROJECTSYSTEM_TEST_CLEANUP_IDENTITY -eq '1') {
            $firstName = [IO.Path]::GetFileName($entry.Spec.Path)
            if ($firstName -eq 'ProjectSystem.lnk') {
                $gatePath = $env:PROJECTSYSTEM_TEST_CLEANUP_IDENTITY_GATE
                if ([string]::IsNullOrWhiteSpace($gatePath)) {
                    throw 'PROJECTSYSTEM_TEST_CLEANUP_IDENTITY_GATE is required for cleanup-identity regression'
                }
                $gateDeadline = [DateTime]::UtcNow.AddSeconds(30)
                while (-not (Test-Path -LiteralPath $gatePath) -and [DateTime]::UtcNow -lt $gateDeadline) {
                    Start-Sleep -Milliseconds 20
                }
                if (-not (Test-Path -LiteralPath $gatePath)) {
                    throw "cleanup-identity gate was not signaled: $gatePath"
                }
                throw "TEST_CLEANUP_IDENTITY_FAIL_AFTER_FIRST:$($entry.Spec.Path)"
            }
        }
'@
        $installerGatedText = $installerSourceText.Replace($gateNeedle, $gateInjection)
        Assert-True ($installerGatedText -ne $installerSourceText) 'cleanup-identity gate must be injected into the temp installer copy'
        [IO.File]::WriteAllText($installerScript, $installerGatedText, [Text.UTF8Encoding]::new($false))

        $gatePath = Join-Path $cleanupIdentitySync 'continue-cleanup.gate'
        $installerLogPath = Join-Path $cleanupIdentitySync 'installer-all-streams.log'
        $runnerScript = Join-Path $cleanupIdentitySync 'run-installer.ps1'
        # Capture Write-Host / information streams: Start-Process stdout redirect alone
        # misses them. A small runner merges all streams into a log the parent reads.
        $runnerLines = @(
            'Set-StrictMode -Version Latest'
            "`$ErrorActionPreference = 'Continue'"
            "`$env:PROJECTSYSTEM_TEST_CLEANUP_IDENTITY = '1'"
            "`$env:PROJECTSYSTEM_TEST_CLEANUP_IDENTITY_GATE = '$($gatePath.Replace("'", "''"))'"
            "`$logPath = '$($installerLogPath.Replace("'", "''"))'"
            "`$installer = '$($installerScript.Replace("'", "''"))'"
            "`$projectsRoot = '$($cleanupIdentityRoot.Replace("'", "''"))'"
            "`$programRoot = '$($cleanupIdentityProgram.Replace("'", "''"))'"
            "`$settingsPath = '$($cleanupIdentitySettings.Replace("'", "''"))'"
            "`$desktopPath = '$($cleanupIdentityDesktop.Replace("'", "''"))'"
            '$_out = & pwsh -NoProfile -File $installer -ProjectsRoot $projectsRoot -ProgramRoot $programRoot -SettingsPath $settingsPath -DesktopPath $desktopPath -Confirmed *>&1 | Out-String'
            '$code = $LASTEXITCODE'
            '[IO.File]::WriteAllText($logPath, $_out, [Text.UTF8Encoding]::new($false))'
            'exit $code'
        )
        [IO.File]::WriteAllText($runnerScript, ($runnerLines -join [Environment]::NewLine), [Text.UTF8Encoding]::new($false))

        $installerProc = Start-Process -FilePath 'pwsh' -ArgumentList @(
            '-NoProfile'
            '-File'
            $runnerScript
        ) -PassThru -WindowStyle Hidden

        $interfered = $false
        $deadline = [DateTime]::UtcNow.AddSeconds(45)
        try {
            # Wait until the first shortcut exists with content (post-Save, pre-gate).
            while (-not $installerProc.HasExited -and [DateTime]::UtcNow -lt $deadline) {
                if ((Test-Path -LiteralPath $firstShortcutPath -PathType Leaf) -and ((Get-Item -LiteralPath $firstShortcutPath -Force).Length -gt 0)) {
                    [IO.File]::WriteAllText($stageFirstReady, 'ready', $foreignUtf8)
                    # Installer is blocked on the gate. WSH may briefly keep a handle after
                    # Save; retry replace until the foreign ordinary file is in place.
                    $replacedOk = $false
                    $replaceDeadline = [DateTime]::UtcNow.AddSeconds(10)
                    $lastReplaceError = ''
                    while ([DateTime]::UtcNow -lt $replaceDeadline) {
                        try {
                            if (Test-Path -LiteralPath $firstShortcutPath) {
                                Remove-Item -LiteralPath $firstShortcutPath -Force -ErrorAction Stop
                            }
                            [IO.File]::WriteAllBytes($firstShortcutPath, $foreignBytes)
                            $afterReplaceItem = Get-Item -LiteralPath $firstShortcutPath -Force -ErrorAction Stop
                            if ($afterReplaceItem -isnot [IO.FileInfo]) {
                                throw 'foreign replacement is not an ordinary file'
                            }
                            if (($afterReplaceItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                                throw 'foreign replacement is a reparse point'
                            }
                            $hashNow = (Get-FileHash -LiteralPath $firstShortcutPath -Algorithm SHA256).Hash
                            if ($hashNow -ne $foreignShaExpected) {
                                throw "foreign hash mismatch after write: $hashNow"
                            }
                            $replacedOk = $true
                            break
                        }
                        catch {
                            $lastReplaceError = $_.Exception.Message
                            Start-Sleep -Milliseconds 50
                        }
                    }
                    Assert-True $replacedOk "must replace first shortcut with foreign ordinary file while gated: $lastReplaceError"
                    [IO.File]::WriteAllText($stageReplaced, 'replaced', $foreignUtf8)

                    foreach ($laterName in @('正在进行的项目.lnk', '项目收件箱.lnk')) {
                        $laterPath = Join-Path $cleanupIdentityDesktop $laterName
                        if (-not (Test-Path -LiteralPath $laterPath)) {
                            New-Item -ItemType Directory -Path $laterPath -Force | Out-Null
                        }
                    }
                    Assert-True (Test-Path -LiteralPath $secondShortcutPath -PathType Container) 'second shortcut path must be blocked as a directory'
                    [IO.File]::WriteAllText($stageBlocked, 'blocked', $foreignUtf8)

                    # Release the installer: it throws after first shortcut and enters cleanup.
                    [IO.File]::WriteAllText($gatePath, 'go', $foreignUtf8)
                    $interfered = $true
                    break
                }
                Start-Sleep -Milliseconds 20
            }
        }
        finally {
            if (-not (Test-Path -LiteralPath $gatePath)) {
                # Unstick a hung installer if interference failed.
                [IO.File]::WriteAllText($gatePath, 'abort', $foreignUtf8)
            }
            if (-not $installerProc.HasExited) {
                $null = $installerProc.WaitForExit(60000)
            }
            if (-not $installerProc.HasExited) {
                Stop-Process -Id $installerProc.Id -Force -ErrorAction SilentlyContinue
            }
        }

        Assert-True $interfered 'cleanup identity regression must replace the first created shortcut while installer is gated'
        Assert-True (Test-Path -LiteralPath $stageReplaced) 'foreign replacement stage marker must exist'
        Assert-True (Test-Path -LiteralPath $stageBlocked) 'second-path block stage marker must exist'

        $cleanupIdentityCode = $installerProc.ExitCode
        $cleanupIdentityOut = if (Test-Path -LiteralPath $installerLogPath) {
            [IO.File]::ReadAllText($installerLogPath)
        } else { '' }

        Assert-True ($cleanupIdentityCode -ne 0) 'installer must fail after post-publish interference'
        Assert-True (Test-Path -LiteralPath $firstShortcutPath -PathType Leaf) 'cleanup must not delete a path replaced by a foreign ordinary file'
        $foreignBytesAfter = [IO.File]::ReadAllBytes($firstShortcutPath)
        $foreignShaAfter = (Get-FileHash -LiteralPath $firstShortcutPath -Algorithm SHA256).Hash
        Assert-True ($foreignShaAfter -eq $foreignShaExpected) 'foreign replacement SHA256 must remain unchanged through cleanup'
        Assert-True ([Convert]::ToBase64String($foreignBytesAfter) -eq [Convert]::ToBase64String($foreignBytes)) 'foreign replacement content must remain unchanged through cleanup'
        Assert-True (
            ($cleanupIdentityOut -match '已保留') -or
            ($cleanupIdentityOut -match '未自动删除') -or
            ($cleanupIdentityOut -match '无法证明') -or
            ($cleanupIdentityOut -match '未清理')
        ) 'cleanup must report retained published shortcuts or unproven cleanup — never silent delete'
        Write-Check -Name 'installer cleanup preserves foreign ordinary file replacing a created shortcut' -Ok $true -Detail "exit=$cleanupIdentityCode"
    }
    catch {
        Write-Check -Name 'installer cleanup preserves foreign ordinary file replacing a created shortcut' -Ok $false -Detail $_.Exception.Message
    }

    try {
        # Important A: CreateNew→token / token→Save window — foreign ordinary file must not
        # be overwritten by path-based token write or WSH Save after the reservation stream
        # is closed. Gate aligns with that window (not after Save).
        $tokenWindowArea = Join-Path $testRoot 'v1-installer-token-window'
        $tokenWindowProgram = Join-Path $tokenWindowArea 'program'
        $tokenWindowRoot = Join-Path $tokenWindowArea 'existing-project-root'
        $tokenWindowSettings = Join-Path $tokenWindowArea 'existing-state\settings.json'
        $tokenWindowDesktop = Join-Path $tokenWindowArea 'desktop'
        $tokenWindowSync = Join-Path $tokenWindowArea 'sync'
        New-Item -ItemType Directory -Path $tokenWindowProgram, $tokenWindowRoot, $tokenWindowDesktop, $tokenWindowSync -Force | Out-Null
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $tokenWindowProgram 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $ProgramRoot 'src') -Destination (Join-Path $tokenWindowProgram 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $tokenWindowProgram 'ProjectLauncher.ps1') -Force
        Copy-Item -LiteralPath $installerPath -Destination (Join-Path $tokenWindowProgram 'Install-ProjectSystem.ps1') -Force

        $tokenWindowState = Initialize-ProjectSystemSettings -ProjectRoot $tokenWindowRoot -SettingsPath $tokenWindowSettings
        Assert-True ($tokenWindowState.Mode -eq 'Ready') 'token-window regression requires an existing valid V1 settings file'

        $tokenWindowFirst = Join-Path $tokenWindowDesktop 'ProjectSystem.lnk'
        $tokenForeignPayload = "FOREIGN-TOKEN-WINDOW-$([guid]::NewGuid().ToString('N'))"
        $tokenForeignUtf8 = [Text.UTF8Encoding]::new($false)
        $tokenForeignBytes = $tokenForeignUtf8.GetBytes($tokenForeignPayload)
        $tokenForeignSha = [BitConverter]::ToString([Security.Cryptography.SHA256]::HashData($tokenForeignBytes)).Replace('-', '')
        $tokenGatePath = Join-Path $tokenWindowSync 'token-window.gate'
        $tokenStageReplaced = Join-Path $tokenWindowSync 'token-replaced.txt'
        $tokenInstallerScript = Join-Path $tokenWindowProgram 'Install-ProjectSystem.ps1'
        $tokenInstallerSource = [IO.File]::ReadAllText($tokenInstallerScript)

        $tokenAtGate = Join-Path $tokenWindowSync 'token-at-gate.txt'
        $tokenGateWait = @'
        if ($env:PROJECTSYSTEM_TEST_TOKEN_WINDOW -eq '1') {
            $__gate = $env:PROJECTSYSTEM_TEST_TOKEN_WINDOW_GATE
            $__stage = $env:PROJECTSYSTEM_TEST_TOKEN_WINDOW_STAGE
            if ([string]::IsNullOrWhiteSpace($__gate)) { throw 'PROJECTSYSTEM_TEST_TOKEN_WINDOW_GATE is required' }
            if (-not [string]::IsNullOrWhiteSpace($__stage)) { [IO.File]::WriteAllText($__stage, 'at-gate') }
            $__deadline = [DateTime]::UtcNow.AddSeconds(30)
            while (-not (Test-Path -LiteralPath $__gate) -and [DateTime]::UtcNow -lt $__deadline) {
                Start-Sleep -Milliseconds 20
            }
            if (-not (Test-Path -LiteralPath $__gate)) { throw "token-window gate was not signaled: $__gate" }
        }
'@

        # Gate before no-replace publish (or legacy Confirm/Save) so a foreign file can
        # occupy the final path without being overwritten.
        $tokenWindowMode = 'before-noreplace-publish'
        $tokenNeedle = '# === PROJECTSYSTEM_BEFORE_NOREPLACE_PUBLISH ==='
        if (-not $tokenInstallerSource.Contains($tokenNeedle)) {
            $tokenNeedle = 'Confirm-ProjectSystemReservationIdentityBeforeSave -Record $reservationRecord'
            $tokenWindowMode = 'after-confirm-legacy'
        }
        Assert-True ($tokenInstallerSource.Contains($tokenNeedle)) 'token-window test requires BEFORE_NOREPLACE_PUBLISH or Confirm call site'
        $tokenInstallerSource = $tokenInstallerSource.Replace($tokenNeedle, ($tokenNeedle + "`r`n        if ([IO.Path]::GetFileName(`$entry.Spec.Path) -eq 'ProjectSystem.lnk') {`r`n" + $tokenGateWait + "`r`n        }"))
        [IO.File]::WriteAllText($tokenInstallerScript, $tokenInstallerSource, [Text.UTF8Encoding]::new($false))

        $tokenLogPath = Join-Path $tokenWindowSync 'installer-all-streams.log'
        $tokenRunner = Join-Path $tokenWindowSync 'run-installer.ps1'
        $tokenRunnerLines = @(
            'Set-StrictMode -Version Latest'
            "`$ErrorActionPreference = 'Continue'"
            "`$env:PROJECTSYSTEM_TEST_TOKEN_WINDOW = '1'"
            "`$env:PROJECTSYSTEM_TEST_TOKEN_WINDOW_GATE = '$($tokenGatePath.Replace("'", "''"))'"
            "`$env:PROJECTSYSTEM_TEST_TOKEN_WINDOW_STAGE = '$($tokenAtGate.Replace("'", "''"))'"
            "`$logPath = '$($tokenLogPath.Replace("'", "''"))'"
            "`$installer = '$($tokenInstallerScript.Replace("'", "''"))'"
            "`$projectsRoot = '$($tokenWindowRoot.Replace("'", "''"))'"
            "`$programRoot = '$($tokenWindowProgram.Replace("'", "''"))'"
            "`$settingsPath = '$($tokenWindowSettings.Replace("'", "''"))'"
            "`$desktopPath = '$($tokenWindowDesktop.Replace("'", "''"))'"
            '$_out = & pwsh -NoProfile -File $installer -ProjectsRoot $projectsRoot -ProgramRoot $programRoot -SettingsPath $settingsPath -DesktopPath $desktopPath -Confirmed *>&1 | Out-String'
            '$code = $LASTEXITCODE'
            '[IO.File]::WriteAllText($logPath, $_out, [Text.UTF8Encoding]::new($false))'
            'exit $code'
        )
        [IO.File]::WriteAllText($tokenRunner, ($tokenRunnerLines -join [Environment]::NewLine), [Text.UTF8Encoding]::new($false))

        $tokenProc = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-File', $tokenRunner) -PassThru -WindowStyle Hidden
        $tokenInterfered = $false
        $tokenDeadline = [DateTime]::UtcNow.AddSeconds(45)
        try {
            while (-not $tokenProc.HasExited -and [DateTime]::UtcNow -lt $tokenDeadline) {
                # Gate is before final publish: final path may be empty; place foreign competitor.
                if (Test-Path -LiteralPath $tokenAtGate) {
                    $replacedOk = $false
                    $replaceDeadline = [DateTime]::UtcNow.AddSeconds(10)
                    $lastErr = ''
                    while ([DateTime]::UtcNow -lt $replaceDeadline) {
                        try {
                            if (Test-Path -LiteralPath $tokenWindowFirst) {
                                Remove-Item -LiteralPath $tokenWindowFirst -Force -ErrorAction Stop
                            }
                            [IO.File]::WriteAllBytes($tokenWindowFirst, $tokenForeignBytes)
                            $item = Get-Item -LiteralPath $tokenWindowFirst -Force
                            Assert-True ($item -is [IO.FileInfo]) 'token-window foreign path must be ordinary file'
                            Assert-True ((($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0)) 'token-window foreign must not be reparse'
                            $hashNow = (Get-FileHash -LiteralPath $tokenWindowFirst -Algorithm SHA256).Hash
                            Assert-True ($hashNow -eq $tokenForeignSha) 'token-window foreign SHA must match before release'
                            $replacedOk = $true
                            break
                        }
                        catch {
                            $lastErr = $_.Exception.Message
                            Start-Sleep -Milliseconds 50
                        }
                    }
                    Assert-True $replacedOk "token-window must place foreign ordinary file while gated: $lastErr"
                    [IO.File]::WriteAllText($tokenStageReplaced, 'replaced', $tokenForeignUtf8)
                    [IO.File]::WriteAllText($tokenGatePath, 'go', $tokenForeignUtf8)
                    $tokenInterfered = $true
                    break
                }
                Start-Sleep -Milliseconds 20
            }
        }
        finally {
            if (-not (Test-Path -LiteralPath $tokenGatePath)) {
                [IO.File]::WriteAllText($tokenGatePath, 'abort', $tokenForeignUtf8)
            }
            if (-not $tokenProc.HasExited) { $null = $tokenProc.WaitForExit(60000) }
            if (-not $tokenProc.HasExited) { Stop-Process -Id $tokenProc.Id -Force -ErrorAction SilentlyContinue }
        }

        Assert-True $tokenInterfered "token-window regression must replace path while installer is gated (mode=$tokenWindowMode)"
        $tokenCode = $tokenProc.ExitCode
        $tokenOut = if (Test-Path -LiteralPath $tokenLogPath) { [IO.File]::ReadAllText($tokenLogPath) } else { '' }

        Assert-True ($tokenCode -ne 0) 'token-window interference must fail-close the installer'
        Assert-True (Test-Path -LiteralPath $tokenWindowFirst -PathType Leaf) 'token-window foreign ordinary file must still exist'
        $tokenItemAfter = Get-Item -LiteralPath $tokenWindowFirst -Force
        Assert-True ($tokenItemAfter -is [IO.FileInfo]) 'token-window path must remain an ordinary file'
        Assert-True ((($tokenItemAfter.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0)) 'token-window path must not become a reparse point'
        $tokenShaAfter = (Get-FileHash -LiteralPath $tokenWindowFirst -Algorithm SHA256).Hash
        Assert-True ($tokenShaAfter -eq $tokenForeignSha) 'installer must not overwrite foreign file in CreateNew/token/Save window'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($tokenWindowFirst)) -eq [Convert]::ToBase64String($tokenForeignBytes)) 'token-window foreign content must be unchanged'
        Assert-True (
            ($tokenOut -match '未提交') -or
            ($tokenOut -match '拒绝覆盖') -or
            ($tokenOut -match '已变化') -or
            ($tokenOut -match '无法') -or
            ($tokenOut -match 'fail') -or
            ($tokenOut -match '安装失败')
        ) 'token-window failure must report fail-closed status to the user'
        Write-Check -Name 'installer reservation does not overwrite foreign file in CreateNew-token window' -Ok $true -Detail "exit=$tokenCode mode=$tokenWindowMode"
    }
    catch {
        Write-Check -Name 'installer reservation does not overwrite foreign file in CreateNew-token window' -Ok $false -Detail $_.Exception.Message
    }

    try {
        # Important B: ownership-proof → delete window — after proof would succeed and
        # before path delete, replace with known-SHA foreign ordinary file; must retain.
        $proofDeleteArea = Join-Path $testRoot 'v1-installer-proof-delete-window'
        $proofDeleteProgram = Join-Path $proofDeleteArea 'program'
        $proofDeleteRoot = Join-Path $proofDeleteArea 'existing-project-root'
        $proofDeleteSettings = Join-Path $proofDeleteArea 'existing-state\settings.json'
        $proofDeleteDesktop = Join-Path $proofDeleteArea 'desktop'
        $proofDeleteSync = Join-Path $proofDeleteArea 'sync'
        New-Item -ItemType Directory -Path $proofDeleteProgram, $proofDeleteRoot, $proofDeleteDesktop, $proofDeleteSync -Force | Out-Null
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $proofDeleteProgram 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $ProgramRoot 'src') -Destination (Join-Path $proofDeleteProgram 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $proofDeleteProgram 'ProjectLauncher.ps1') -Force
        Copy-Item -LiteralPath $installerPath -Destination (Join-Path $proofDeleteProgram 'Install-ProjectSystem.ps1') -Force

        $proofDeleteState = Initialize-ProjectSystemSettings -ProjectRoot $proofDeleteRoot -SettingsPath $proofDeleteSettings
        Assert-True ($proofDeleteState.Mode -eq 'Ready') 'proof-delete regression requires an existing valid V1 settings file'

        $proofDeleteFirst = Join-Path $proofDeleteDesktop 'ProjectSystem.lnk'
        $proofForeignPayload = "FOREIGN-PROOF-DELETE-$([guid]::NewGuid().ToString('N'))"
        $proofForeignUtf8 = [Text.UTF8Encoding]::new($false)
        $proofForeignBytes = $proofForeignUtf8.GetBytes($proofForeignPayload)
        $proofForeignSha = [BitConverter]::ToString([Security.Cryptography.SHA256]::HashData($proofForeignBytes)).Replace('-', '')
        $proofGatePath = Join-Path $proofDeleteSync 'proof-delete.gate'
        $proofAtGatePath = Join-Path $proofDeleteSync 'proof-at-gate.txt'
        $proofStageReplaced = Join-Path $proofDeleteSync 'proof-replaced.txt'
        $proofInstallerScript = Join-Path $proofDeleteProgram 'Install-ProjectSystem.ps1'
        $proofInstallerSource = [IO.File]::ReadAllText($proofInstallerScript)

        # After first final publish, signal stage + gate so parent can swap final path for
        # foreign ordinary file; then throw. Published finals must never be auto-deleted.
        $proofPublishNeedle = '# === PROJECTSYSTEM_AFTER_NOREPLACE_PUBLISH ==='
        Assert-True ($proofInstallerSource.Contains($proofPublishNeedle)) 'proof-delete test requires AFTER_NOREPLACE_PUBLISH marker'
        $proofFailInjection = @'
# === PROJECTSYSTEM_AFTER_NOREPLACE_PUBLISH ===
        if ($env:PROJECTSYSTEM_TEST_PROOF_DELETE -eq '1') {
            $firstName = [IO.Path]::GetFileName($entry.Spec.Path)
            if ($firstName -eq 'ProjectSystem.lnk') {
                $__gate = $env:PROJECTSYSTEM_TEST_PROOF_DELETE_GATE
                $__stage = $env:PROJECTSYSTEM_TEST_PROOF_DELETE_STAGE
                if ([string]::IsNullOrWhiteSpace($__gate)) { throw 'PROJECTSYSTEM_TEST_PROOF_DELETE_GATE is required' }
                if (-not [string]::IsNullOrWhiteSpace($__stage)) { [IO.File]::WriteAllText($__stage, 'at-gate') }
                $__deadline = [DateTime]::UtcNow.AddSeconds(30)
                while (-not (Test-Path -LiteralPath $__gate) -and [DateTime]::UtcNow -lt $__deadline) { Start-Sleep -Milliseconds 20 }
                if (-not (Test-Path -LiteralPath $__gate)) { throw "proof-delete gate was not signaled: $__gate" }
                throw "TEST_PROOF_DELETE_FAIL_AFTER_FIRST:$($entry.Spec.Path)"
            }
        }
'@
        $proofInstallerSource = $proofInstallerSource.Replace($proofPublishNeedle, $proofFailInjection)
        [IO.File]::WriteAllText($proofInstallerScript, $proofInstallerSource, [Text.UTF8Encoding]::new($false))

        $proofLogPath = Join-Path $proofDeleteSync 'installer-all-streams.log'
        $proofRunner = Join-Path $proofDeleteSync 'run-installer.ps1'
        $proofRunnerLines = @(
            'Set-StrictMode -Version Latest'
            "`$ErrorActionPreference = 'Continue'"
            "`$env:PROJECTSYSTEM_TEST_PROOF_DELETE = '1'"
            "`$env:PROJECTSYSTEM_TEST_PROOF_DELETE_GATE = '$($proofGatePath.Replace("'", "''"))'"
            "`$env:PROJECTSYSTEM_TEST_PROOF_DELETE_STAGE = '$($proofAtGatePath.Replace("'", "''"))'"
            "`$logPath = '$($proofLogPath.Replace("'", "''"))'"
            "`$installer = '$($proofInstallerScript.Replace("'", "''"))'"
            "`$projectsRoot = '$($proofDeleteRoot.Replace("'", "''"))'"
            "`$programRoot = '$($proofDeleteProgram.Replace("'", "''"))'"
            "`$settingsPath = '$($proofDeleteSettings.Replace("'", "''"))'"
            "`$desktopPath = '$($proofDeleteDesktop.Replace("'", "''"))'"
            '$_out = & pwsh -NoProfile -File $installer -ProjectsRoot $projectsRoot -ProgramRoot $programRoot -SettingsPath $settingsPath -DesktopPath $desktopPath -Confirmed *>&1 | Out-String'
            '$code = $LASTEXITCODE'
            '[IO.File]::WriteAllText($logPath, $_out, [Text.UTF8Encoding]::new($false))'
            'exit $code'
        )
        [IO.File]::WriteAllText($proofRunner, ($proofRunnerLines -join [Environment]::NewLine), [Text.UTF8Encoding]::new($false))

        $proofProc = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-File', $proofRunner) -PassThru -WindowStyle Hidden
        $proofInterfered = $false
        $proofDeadline = [DateTime]::UtcNow.AddSeconds(45)
        try {
            # Wait until cleanup has proven ownership and is blocked on the proof→delete gate
            # (stage file written only after StillOwned succeeds and before Remove-Item).
            while (-not $proofProc.HasExited -and [DateTime]::UtcNow -lt $proofDeadline) {
                if (Test-Path -LiteralPath $proofAtGatePath) {
                    $replacedOk = $false
                    $replaceDeadline = [DateTime]::UtcNow.AddSeconds(10)
                    $lastErr = ''
                    while ([DateTime]::UtcNow -lt $replaceDeadline) {
                        try {
                            Remove-Item -LiteralPath $proofDeleteFirst -Force -ErrorAction Stop
                            [IO.File]::WriteAllBytes($proofDeleteFirst, $proofForeignBytes)
                            $hashNow = (Get-FileHash -LiteralPath $proofDeleteFirst -Algorithm SHA256).Hash
                            if ($hashNow -ne $proofForeignSha) { throw "hash mismatch $hashNow" }
                            $replacedOk = $true
                            break
                        }
                        catch {
                            $lastErr = $_.Exception.Message
                            Start-Sleep -Milliseconds 50
                        }
                    }
                    Assert-True $replacedOk "proof-delete must place foreign ordinary file in proof→delete window: $lastErr"
                    [IO.File]::WriteAllText($proofStageReplaced, 'replaced', $proofForeignUtf8)
                    [IO.File]::WriteAllText($proofGatePath, 'go', $proofForeignUtf8)
                    $proofInterfered = $true
                    break
                }
                Start-Sleep -Milliseconds 20
            }
        }
        finally {
            if (-not (Test-Path -LiteralPath $proofGatePath)) {
                [IO.File]::WriteAllText($proofGatePath, 'abort', $proofForeignUtf8)
            }
            if (-not $proofProc.HasExited) { $null = $proofProc.WaitForExit(60000) }
            if (-not $proofProc.HasExited) { Stop-Process -Id $proofProc.Id -Force -ErrorAction SilentlyContinue }
        }

        Assert-True $proofInterfered 'proof-delete regression must replace path between ownership proof and delete'
        $proofCode = $proofProc.ExitCode
        $proofOut = if (Test-Path -LiteralPath $proofLogPath) { [IO.File]::ReadAllText($proofLogPath) } else { '' }

        Assert-True ($proofCode -ne 0) 'proof-delete interference must leave installer failed'
        Assert-True (Test-Path -LiteralPath $proofDeleteFirst -PathType Leaf) 'cleanup must not delete foreign ordinary file after proof→delete swap'
        $proofItemAfter = Get-Item -LiteralPath $proofDeleteFirst -Force
        Assert-True ($proofItemAfter -is [IO.FileInfo]) 'proof-delete path must remain ordinary file'
        Assert-True ((($proofItemAfter.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0)) 'proof-delete path must not be reparse'
        $proofShaAfter = (Get-FileHash -LiteralPath $proofDeleteFirst -Algorithm SHA256).Hash
        Assert-True ($proofShaAfter -eq $proofForeignSha) 'foreign SHA256 must remain unchanged through proof→delete cleanup'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($proofDeleteFirst)) -eq [Convert]::ToBase64String($proofForeignBytes)) 'foreign content must remain unchanged through proof→delete cleanup'
        Assert-True (
            ($proofOut -match '已保留') -or
            ($proofOut -match '未自动删除') -or
            ($proofOut -match '无法证明') -or
            ($proofOut -match '未清理')
        ) 'cleanup must report retained published shortcuts — never silent delete of foreign path'
        Write-Check -Name 'installer cleanup retains foreign file swapped after ownership proof' -Ok $true -Detail "exit=$proofCode"
    }
    catch {
        Write-Check -Name 'installer cleanup retains foreign file swapped after ownership proof' -Ok $false -Detail $_.Exception.Message
    }

    try {
        # Owned residual/published shortcut must actually be deleted when identity
        # proof holds (disposition requires DELETE on the handle — not ReadWrite alone).
        $ownedCleanupArea = Join-Path $testRoot 'v1-installer-owned-cleanup-deletes'
        $ownedCleanupProgram = Join-Path $ownedCleanupArea 'program'
        $ownedCleanupRoot = Join-Path $ownedCleanupArea 'existing-project-root'
        $ownedCleanupSettings = Join-Path $ownedCleanupArea 'existing-state\settings.json'
        $ownedCleanupDesktop = Join-Path $ownedCleanupArea 'desktop'
        $ownedCleanupSync = Join-Path $ownedCleanupArea 'sync'
        New-Item -ItemType Directory -Path $ownedCleanupProgram, $ownedCleanupRoot, $ownedCleanupDesktop, $ownedCleanupSync -Force | Out-Null
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $ownedCleanupProgram 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $ProgramRoot 'src') -Destination (Join-Path $ownedCleanupProgram 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $ownedCleanupProgram 'ProjectLauncher.ps1') -Force
        Copy-Item -LiteralPath $installerPath -Destination (Join-Path $ownedCleanupProgram 'Install-ProjectSystem.ps1') -Force

        $ownedCleanupState = Initialize-ProjectSystemSettings -ProjectRoot $ownedCleanupRoot -SettingsPath $ownedCleanupSettings
        Assert-True ($ownedCleanupState.Mode -eq 'Ready') 'owned-cleanup regression requires an existing valid V1 settings file'

        $ownedFirst = Join-Path $ownedCleanupDesktop 'ProjectSystem.lnk'
        $ownedInstallerScript = Join-Path $ownedCleanupProgram 'Install-ProjectSystem.ps1'
        $ownedSource = [IO.File]::ReadAllText($ownedInstallerScript)
        # Product policy: published finals are never auto-deleted on later failure.
        # This regression proves the first published ProjectSystem.lnk is retained.
        $ownedPublishNeedle = '# === PROJECTSYSTEM_AFTER_NOREPLACE_PUBLISH ==='
        Assert-True ($ownedSource.Contains($ownedPublishNeedle)) 'owned-cleanup test requires AFTER_NOREPLACE_PUBLISH marker'
        $ownedFailInjection = @'
# === PROJECTSYSTEM_AFTER_NOREPLACE_PUBLISH ===
        if ($env:PROJECTSYSTEM_TEST_OWNED_CLEANUP -eq '1') {
            $firstName = [IO.Path]::GetFileName($entry.Spec.Path)
            if ($firstName -eq 'ProjectSystem.lnk') {
                throw "TEST_OWNED_CLEANUP_FAIL_AFTER_FIRST:$($entry.Spec.Path)"
            }
        }
'@
        $ownedSource = $ownedSource.Replace($ownedPublishNeedle, $ownedFailInjection)
        [IO.File]::WriteAllText($ownedInstallerScript, $ownedSource, [Text.UTF8Encoding]::new($false))

        $ownedLogPath = Join-Path $ownedCleanupSync 'installer-all-streams.log'
        $ownedRunner = Join-Path $ownedCleanupSync 'run-installer.ps1'
        $ownedRunnerLines = @(
            'Set-StrictMode -Version Latest'
            "`$ErrorActionPreference = 'Continue'"
            "`$env:PROJECTSYSTEM_TEST_OWNED_CLEANUP = '1'"
            "`$logPath = '$($ownedLogPath.Replace("'", "''"))'"
            "`$installer = '$($ownedInstallerScript.Replace("'", "''"))'"
            "`$projectsRoot = '$($ownedCleanupRoot.Replace("'", "''"))'"
            "`$programRoot = '$($ownedCleanupProgram.Replace("'", "''"))'"
            "`$settingsPath = '$($ownedCleanupSettings.Replace("'", "''"))'"
            "`$desktopPath = '$($ownedCleanupDesktop.Replace("'", "''"))'"
            '$_out = & pwsh -NoProfile -File $installer -ProjectsRoot $projectsRoot -ProgramRoot $programRoot -SettingsPath $settingsPath -DesktopPath $desktopPath -Confirmed *>&1 | Out-String'
            '$code = $LASTEXITCODE'
            '[IO.File]::WriteAllText($logPath, $_out, [Text.UTF8Encoding]::new($false))'
            'exit $code'
        )
        [IO.File]::WriteAllText($ownedRunner, ($ownedRunnerLines -join [Environment]::NewLine), [Text.UTF8Encoding]::new($false))

        $ownedOut = & pwsh -NoProfile -File $ownedRunner 2>&1 | Out-String
        $ownedCode = $LASTEXITCODE
        if (Test-Path -LiteralPath $ownedLogPath) {
            $ownedOut = [IO.File]::ReadAllText($ownedLogPath)
        }

        Assert-True ($ownedCode -ne 0) 'owned-cleanup installer must fail after first published shortcut'
        Assert-True (Test-Path -LiteralPath $ownedFirst -PathType Leaf) 'published ProjectSystem.lnk must be retained (no auto-delete of finals)'
        Assert-True ($ownedOut -match '已保留|未自动删除') 'failure report must state published shortcuts were retained'
        Assert-True ($ownedOut -notmatch '本次新增快捷方式已清理') 'must not claim published finals were cleaned away'
        Write-Check -Name 'installer retains published shortcut on later failure (no auto-delete)' -Ok $true -Detail "exit=$ownedCode"
    }
    catch {
        Write-Check -Name 'installer retains published shortcut on later failure (no auto-delete)' -Ok $false -Detail $_.Exception.Message
    }

    try {
        # Important A1: Confirm-return → final-path Save (or pre-final-publish) window.
        # Gate after Confirm (or before no-replace publish); foreign ordinary file at final
        # path must not be overwritten/deleted.
        $confirmSaveArea = Join-Path $testRoot 'v1-installer-confirm-save-window'
        $confirmSaveProgram = Join-Path $confirmSaveArea 'program'
        $confirmSaveRoot = Join-Path $confirmSaveArea 'existing-project-root'
        $confirmSaveSettings = Join-Path $confirmSaveArea 'existing-state\settings.json'
        $confirmSaveDesktop = Join-Path $confirmSaveArea 'desktop'
        $confirmSaveSync = Join-Path $confirmSaveArea 'sync'
        New-Item -ItemType Directory -Path $confirmSaveProgram, $confirmSaveRoot, $confirmSaveDesktop, $confirmSaveSync -Force | Out-Null
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $confirmSaveProgram 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $ProgramRoot 'src') -Destination (Join-Path $confirmSaveProgram 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $confirmSaveProgram 'ProjectLauncher.ps1') -Force
        Copy-Item -LiteralPath $installerPath -Destination (Join-Path $confirmSaveProgram 'Install-ProjectSystem.ps1') -Force

        $confirmSaveState = Initialize-ProjectSystemSettings -ProjectRoot $confirmSaveRoot -SettingsPath $confirmSaveSettings
        Assert-True ($confirmSaveState.Mode -eq 'Ready') 'confirm-save window requires valid V1 settings'
        $confirmFinal = Join-Path $confirmSaveDesktop 'ProjectSystem.lnk'
        $confirmForeignPayload = "FOREIGN-CONFIRM-SAVE-$([guid]::NewGuid().ToString('N'))"
        $confirmForeignUtf8 = [Text.UTF8Encoding]::new($false)
        $confirmForeignBytes = $confirmForeignUtf8.GetBytes($confirmForeignPayload)
        $confirmForeignSha = [BitConverter]::ToString([Security.Cryptography.SHA256]::HashData($confirmForeignBytes)).Replace('-', '')
        $confirmGatePath = Join-Path $confirmSaveSync 'confirm-save.gate'
        $confirmAtGate = Join-Path $confirmSaveSync 'confirm-at-gate.txt'
        $confirmInstallerScript = Join-Path $confirmSaveProgram 'Install-ProjectSystem.ps1'
        $confirmSource = [IO.File]::ReadAllText($confirmInstallerScript)

        $confirmGateWait = @'
        if ($env:PROJECTSYSTEM_TEST_CONFIRM_SAVE_WINDOW -eq '1') {
            $__gate = $env:PROJECTSYSTEM_TEST_CONFIRM_SAVE_WINDOW_GATE
            $__stage = $env:PROJECTSYSTEM_TEST_CONFIRM_SAVE_WINDOW_STAGE
            if ([string]::IsNullOrWhiteSpace($__gate)) { throw 'PROJECTSYSTEM_TEST_CONFIRM_SAVE_WINDOW_GATE is required' }
            if (-not [string]::IsNullOrWhiteSpace($__stage)) { [IO.File]::WriteAllText($__stage, 'at-gate') }
            $__deadline = [DateTime]::UtcNow.AddSeconds(30)
            while (-not (Test-Path -LiteralPath $__gate) -and [DateTime]::UtcNow -lt $__deadline) { Start-Sleep -Milliseconds 20 }
            if (-not (Test-Path -LiteralPath $__gate)) { throw "confirm-save gate was not signaled: $__gate" }
        }
'@
        # Prefer gate after Confirm (current vulnerable final-path Save). Else before no-replace publish marker.
        $confirmNeedle = 'Confirm-ProjectSystemReservationIdentityBeforeSave -Record $reservationRecord'
        $confirmMode = 'after-confirm'
        if (-not $confirmSource.Contains($confirmNeedle)) {
            $confirmNeedle = '# === PROJECTSYSTEM_BEFORE_NOREPLACE_PUBLISH ==='
            $confirmMode = 'before-noreplace-publish'
            Assert-True ($confirmSource.Contains($confirmNeedle)) 'confirm-save test needs Confirm call or BEFORE_NOREPLACE_PUBLISH marker'
        }
        $confirmSource = $confirmSource.Replace($confirmNeedle, ($confirmNeedle + "`r`n        if ([IO.Path]::GetFileName(`$entry.Spec.Path) -eq 'ProjectSystem.lnk') {`r`n" + $confirmGateWait + "`r`n        }"))
        [IO.File]::WriteAllText($confirmInstallerScript, $confirmSource, [Text.UTF8Encoding]::new($false))

        $confirmLog = Join-Path $confirmSaveSync 'installer-all-streams.log'
        $confirmRunner = Join-Path $confirmSaveSync 'run-installer.ps1'
        $confirmRunnerLines = @(
            'Set-StrictMode -Version Latest'
            "`$ErrorActionPreference = 'Continue'"
            "`$env:PROJECTSYSTEM_TEST_CONFIRM_SAVE_WINDOW = '1'"
            "`$env:PROJECTSYSTEM_TEST_CONFIRM_SAVE_WINDOW_GATE = '$($confirmGatePath.Replace("'", "''"))'"
            "`$env:PROJECTSYSTEM_TEST_CONFIRM_SAVE_WINDOW_STAGE = '$($confirmAtGate.Replace("'", "''"))'"
            "`$logPath = '$($confirmLog.Replace("'", "''"))'"
            "`$installer = '$($confirmInstallerScript.Replace("'", "''"))'"
            "`$projectsRoot = '$($confirmSaveRoot.Replace("'", "''"))'"
            "`$programRoot = '$($confirmSaveProgram.Replace("'", "''"))'"
            "`$settingsPath = '$($confirmSaveSettings.Replace("'", "''"))'"
            "`$desktopPath = '$($confirmSaveDesktop.Replace("'", "''"))'"
            '$_out = & pwsh -NoProfile -File $installer -ProjectsRoot $projectsRoot -ProgramRoot $programRoot -SettingsPath $settingsPath -DesktopPath $desktopPath -Confirmed *>&1 | Out-String'
            '$code = $LASTEXITCODE'
            '[IO.File]::WriteAllText($logPath, $_out, [Text.UTF8Encoding]::new($false))'
            'exit $code'
        )
        [IO.File]::WriteAllText($confirmRunner, ($confirmRunnerLines -join [Environment]::NewLine), [Text.UTF8Encoding]::new($false))

        $confirmProc = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-File', $confirmRunner) -PassThru -WindowStyle Hidden
        $confirmInterfered = $false
        $confirmDeadline = [DateTime]::UtcNow.AddSeconds(45)
        try {
            while (-not $confirmProc.HasExited -and [DateTime]::UtcNow -lt $confirmDeadline) {
                if (Test-Path -LiteralPath $confirmAtGate) {
                    # Final path may still hold a CreateNew residual; replace with foreign ordinary file.
                    $replacedOk = $false
                    $replaceDeadline = [DateTime]::UtcNow.AddSeconds(10)
                    $lastErr = ''
                    while ([DateTime]::UtcNow -lt $replaceDeadline) {
                        try {
                            if (Test-Path -LiteralPath $confirmFinal) {
                                Remove-Item -LiteralPath $confirmFinal -Force -ErrorAction Stop
                            }
                            [IO.File]::WriteAllBytes($confirmFinal, $confirmForeignBytes)
                            $hashNow = (Get-FileHash -LiteralPath $confirmFinal -Algorithm SHA256).Hash
                            if ($hashNow -ne $confirmForeignSha) { throw "hash $hashNow" }
                            $replacedOk = $true
                            break
                        }
                        catch {
                            $lastErr = $_.Exception.Message
                            Start-Sleep -Milliseconds 50
                        }
                    }
                    Assert-True $replacedOk "confirm-save window must place foreign file while gated: $lastErr"
                    [IO.File]::WriteAllText($confirmGatePath, 'go', $confirmForeignUtf8)
                    $confirmInterfered = $true
                    break
                }
                Start-Sleep -Milliseconds 20
            }
        }
        finally {
            if (-not (Test-Path -LiteralPath $confirmGatePath)) { [IO.File]::WriteAllText($confirmGatePath, 'abort', $confirmForeignUtf8) }
            if (-not $confirmProc.HasExited) { $null = $confirmProc.WaitForExit(60000) }
            if (-not $confirmProc.HasExited) { Stop-Process -Id $confirmProc.Id -Force -ErrorAction SilentlyContinue }
        }

        Assert-True $confirmInterfered "confirm-save regression must reach gate (mode=$confirmMode)"
        $confirmCode = $confirmProc.ExitCode
        $confirmOut = if (Test-Path -LiteralPath $confirmLog) { [IO.File]::ReadAllText($confirmLog) } else { '' }
        Assert-True ($confirmCode -ne 0) 'confirm-save window must fail-close when final path is contested'
        Assert-True (Test-Path -LiteralPath $confirmFinal -PathType Leaf) 'foreign file at final path must remain'
        $confirmItem = Get-Item -LiteralPath $confirmFinal -Force
        Assert-True ($confirmItem -is [IO.FileInfo]) 'final path must remain ordinary file'
        Assert-True ((($confirmItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0)) 'final path must not be reparse'
        $confirmShaAfter = (Get-FileHash -LiteralPath $confirmFinal -Algorithm SHA256).Hash
        Assert-True ($confirmShaAfter -eq $confirmForeignSha) 'installer must not overwrite foreign file in Confirm→publish window'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($confirmFinal)) -eq [Convert]::ToBase64String($confirmForeignBytes)) 'confirm-save foreign content unchanged'
        Assert-True ($confirmOut -match '安装失败|拒绝|已变化|未提交|无法|存在') 'confirm-save failure must report fail-closed status'
        Write-Check -Name 'installer does not overwrite foreign file in Confirm-to-Save window' -Ok $true -Detail "exit=$confirmCode mode=$confirmMode"
    }
    catch {
        Write-Check -Name 'installer does not overwrite foreign file in Confirm-to-Save window' -Ok $false -Detail $_.Exception.Message
    }

    try {
        # Important A2: Save → Update-record poisoning window. After first final Save would
        # succeed, before ownership Update, swap final path for foreign ordinary file and
        # force later failure; foreign must not be deleted as "owned".
        $poisonArea = Join-Path $testRoot 'v1-installer-save-update-poison'
        $poisonProgram = Join-Path $poisonArea 'program'
        $poisonRoot = Join-Path $poisonArea 'existing-project-root'
        $poisonSettings = Join-Path $poisonArea 'existing-state\settings.json'
        $poisonDesktop = Join-Path $poisonArea 'desktop'
        $poisonSync = Join-Path $poisonArea 'sync'
        New-Item -ItemType Directory -Path $poisonProgram, $poisonRoot, $poisonDesktop, $poisonSync -Force | Out-Null
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $poisonProgram 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $ProgramRoot 'src') -Destination (Join-Path $poisonProgram 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $poisonProgram 'ProjectLauncher.ps1') -Force
        Copy-Item -LiteralPath $installerPath -Destination (Join-Path $poisonProgram 'Install-ProjectSystem.ps1') -Force

        $poisonState = Initialize-ProjectSystemSettings -ProjectRoot $poisonRoot -SettingsPath $poisonSettings
        Assert-True ($poisonState.Mode -eq 'Ready') 'save-update poison requires valid V1 settings'
        $poisonFinal = Join-Path $poisonDesktop 'ProjectSystem.lnk'
        $poisonForeignPayload = "FOREIGN-SAVE-UPDATE-POISON-$([guid]::NewGuid().ToString('N'))"
        $poisonForeignUtf8 = [Text.UTF8Encoding]::new($false)
        $poisonForeignBytes = $poisonForeignUtf8.GetBytes($poisonForeignPayload)
        $poisonForeignSha = [BitConverter]::ToString([Security.Cryptography.SHA256]::HashData($poisonForeignBytes)).Replace('-', '')
        $poisonGatePath = Join-Path $poisonSync 'poison.gate'
        $poisonAtGate = Join-Path $poisonSync 'poison-at-gate.txt'
        $poisonInstallerScript = Join-Path $poisonProgram 'Install-ProjectSystem.ps1'
        $poisonSource = [IO.File]::ReadAllText($poisonInstallerScript)

        $poisonGateWait = @'
        if ($env:PROJECTSYSTEM_TEST_SAVE_UPDATE_POISON -eq '1') {
            $__gate = $env:PROJECTSYSTEM_TEST_SAVE_UPDATE_POISON_GATE
            $__stage = $env:PROJECTSYSTEM_TEST_SAVE_UPDATE_POISON_STAGE
            if ([string]::IsNullOrWhiteSpace($__gate)) { throw 'PROJECTSYSTEM_TEST_SAVE_UPDATE_POISON_GATE is required' }
            if (-not [string]::IsNullOrWhiteSpace($__stage)) { [IO.File]::WriteAllText($__stage, 'at-gate') }
            $__deadline = [DateTime]::UtcNow.AddSeconds(30)
            while (-not (Test-Path -LiteralPath $__gate) -and [DateTime]::UtcNow -lt $__deadline) { Start-Sleep -Milliseconds 20 }
            if (-not (Test-Path -LiteralPath $__gate)) { throw "save-update poison gate was not signaled: $__gate" }
        }
'@
        # After Save, before Update (vulnerable). Else after no-replace publish marker for first item.
        $poisonNeedle = '$shortcut.Save()'
        $poisonMode = 'after-save-before-update'
        if ($poisonSource.Contains('Update-ProjectSystemShortcutRecordAfterPublish -Record $reservationRecord')) {
            # Insert gate between Save and Update by expanding Save site for first name only.
            $poisonSaveInjection = @'
$shortcut.Save()
        if ($env:PROJECTSYSTEM_TEST_SAVE_UPDATE_POISON -eq '1' -and [IO.Path]::GetFileName($entry.Spec.Path) -eq 'ProjectSystem.lnk') {
'@ + $poisonGateWait + @'
            $shortcut = $null
            [System.GC]::Collect()
            [System.GC]::WaitForPendingFinalizers()
        }
'@
            Assert-True ($poisonSource.Contains($poisonNeedle)) 'poison test requires shortcut.Save'
            $poisonSource = $poisonSource.Replace($poisonNeedle, $poisonSaveInjection)
            # After Update of first, force failure so cleanup runs with poisoned record if any.
            $poisonUpdateNeedle = 'Update-ProjectSystemShortcutRecordAfterPublish -Record $reservationRecord'
            $poisonFailAfterUpdate = @"
$poisonUpdateNeedle
        if (`$env:PROJECTSYSTEM_TEST_SAVE_UPDATE_POISON -eq '1' -and [IO.Path]::GetFileName(`$entry.Spec.Path) -eq 'ProjectSystem.lnk') {
            throw 'TEST_SAVE_UPDATE_POISON_FAIL_AFTER_FIRST'
        }
"@
            $poisonSource = $poisonSource.Replace($poisonUpdateNeedle, $poisonFailAfterUpdate)
        }
        else {
            $poisonMode = 'after-noreplace-publish'
            $poisonPublishNeedle = '# === PROJECTSYSTEM_AFTER_NOREPLACE_PUBLISH ==='
            Assert-True ($poisonSource.Contains($poisonPublishNeedle)) 'poison test needs Save/Update or AFTER_NOREPLACE_PUBLISH marker'
            $poisonSource = $poisonSource.Replace($poisonPublishNeedle, ($poisonPublishNeedle + "`r`n        if ([IO.Path]::GetFileName(`$entry.Spec.Path) -eq 'ProjectSystem.lnk') {`r`n" + $poisonGateWait + "`r`n            throw 'TEST_SAVE_UPDATE_POISON_FAIL_AFTER_FIRST'`r`n        }"))
        }
        [IO.File]::WriteAllText($poisonInstallerScript, $poisonSource, [Text.UTF8Encoding]::new($false))

        $poisonLog = Join-Path $poisonSync 'installer-all-streams.log'
        $poisonRunner = Join-Path $poisonSync 'run-installer.ps1'
        $poisonRunnerLines = @(
            'Set-StrictMode -Version Latest'
            "`$ErrorActionPreference = 'Continue'"
            "`$env:PROJECTSYSTEM_TEST_SAVE_UPDATE_POISON = '1'"
            "`$env:PROJECTSYSTEM_TEST_SAVE_UPDATE_POISON_GATE = '$($poisonGatePath.Replace("'", "''"))'"
            "`$env:PROJECTSYSTEM_TEST_SAVE_UPDATE_POISON_STAGE = '$($poisonAtGate.Replace("'", "''"))'"
            "`$logPath = '$($poisonLog.Replace("'", "''"))'"
            "`$installer = '$($poisonInstallerScript.Replace("'", "''"))'"
            "`$projectsRoot = '$($poisonRoot.Replace("'", "''"))'"
            "`$programRoot = '$($poisonProgram.Replace("'", "''"))'"
            "`$settingsPath = '$($poisonSettings.Replace("'", "''"))'"
            "`$desktopPath = '$($poisonDesktop.Replace("'", "''"))'"
            '$_out = & pwsh -NoProfile -File $installer -ProjectsRoot $projectsRoot -ProgramRoot $programRoot -SettingsPath $settingsPath -DesktopPath $desktopPath -Confirmed *>&1 | Out-String'
            '$code = $LASTEXITCODE'
            '[IO.File]::WriteAllText($logPath, $_out, [Text.UTF8Encoding]::new($false))'
            'exit $code'
        )
        [IO.File]::WriteAllText($poisonRunner, ($poisonRunnerLines -join [Environment]::NewLine), [Text.UTF8Encoding]::new($false))

        $poisonProc = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-File', $poisonRunner) -PassThru -WindowStyle Hidden
        $poisonInterfered = $false
        $poisonDeadline = [DateTime]::UtcNow.AddSeconds(45)
        try {
            while (-not $poisonProc.HasExited -and [DateTime]::UtcNow -lt $poisonDeadline) {
                if (Test-Path -LiteralPath $poisonAtGate) {
                    $replacedOk = $false
                    $replaceDeadline = [DateTime]::UtcNow.AddSeconds(10)
                    $lastErr = ''
                    while ([DateTime]::UtcNow -lt $replaceDeadline) {
                        try {
                            if (Test-Path -LiteralPath $poisonFinal) {
                                Remove-Item -LiteralPath $poisonFinal -Force -ErrorAction Stop
                            }
                            [IO.File]::WriteAllBytes($poisonFinal, $poisonForeignBytes)
                            $hashNow = (Get-FileHash -LiteralPath $poisonFinal -Algorithm SHA256).Hash
                            if ($hashNow -ne $poisonForeignSha) { throw "hash $hashNow" }
                            $replacedOk = $true
                            break
                        }
                        catch {
                            $lastErr = $_.Exception.Message
                            Start-Sleep -Milliseconds 50
                        }
                    }
                    Assert-True $replacedOk "save-update poison must place foreign file while gated: $lastErr"
                    [IO.File]::WriteAllText($poisonGatePath, 'go', $poisonForeignUtf8)
                    $poisonInterfered = $true
                    break
                }
                Start-Sleep -Milliseconds 20
            }
        }
        finally {
            if (-not (Test-Path -LiteralPath $poisonGatePath)) { [IO.File]::WriteAllText($poisonGatePath, 'abort', $poisonForeignUtf8) }
            if (-not $poisonProc.HasExited) { $null = $poisonProc.WaitForExit(60000) }
            if (-not $poisonProc.HasExited) { Stop-Process -Id $poisonProc.Id -Force -ErrorAction SilentlyContinue }
        }

        Assert-True $poisonInterfered "save-update poison regression must reach gate (mode=$poisonMode)"
        $poisonCode = $poisonProc.ExitCode
        $poisonOut = if (Test-Path -LiteralPath $poisonLog) { [IO.File]::ReadAllText($poisonLog) } else { '' }
        Assert-True ($poisonCode -ne 0) 'poison scenario must fail installer'
        Assert-True (Test-Path -LiteralPath $poisonFinal -PathType Leaf) 'foreign file must not be deleted by poisoned cleanup'
        $poisonItem = Get-Item -LiteralPath $poisonFinal -Force
        Assert-True ($poisonItem -is [IO.FileInfo]) 'poison path must remain ordinary file'
        $poisonShaAfter = (Get-FileHash -LiteralPath $poisonFinal -Algorithm SHA256).Hash
        Assert-True ($poisonShaAfter -eq $poisonForeignSha) 'foreign SHA must remain unchanged through cleanup after Save→Update poison window'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($poisonFinal)) -eq [Convert]::ToBase64String($poisonForeignBytes)) 'foreign content unchanged after poison window'
        Write-Check -Name 'installer cleanup does not delete foreign file after Save-Update poison window' -Ok $true -Detail "exit=$poisonCode mode=$poisonMode"
    }
    catch {
        Write-Check -Name 'installer cleanup does not delete foreign file after Save-Update poison window' -Ok $false -Detail $_.Exception.Message
    }

    try {
        # Important 1: Desktop probe Save→finally path-delete window.
        # Under current code, after probe.Save() a foreign ordinary file at the probe path
        # is deleted by finally Remove-Item. GREEN requires the probe chain to be gone.
        $probeArea = Join-Path $testRoot 'v1-installer-probe-finally'
        $probeProgram = Join-Path $probeArea 'program'
        $probeRoot = Join-Path $probeArea 'existing-project-root'
        $probeSettings = Join-Path $probeArea 'existing-state\settings.json'
        $probeDesktop = Join-Path $probeArea 'desktop'
        $probeSync = Join-Path $probeArea 'sync'
        New-Item -ItemType Directory -Path $probeProgram, $probeRoot, $probeDesktop, $probeSync -Force | Out-Null
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $probeProgram 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $ProgramRoot 'src') -Destination (Join-Path $probeProgram 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $probeProgram 'ProjectLauncher.ps1') -Force
        Copy-Item -LiteralPath $installerPath -Destination (Join-Path $probeProgram 'Install-ProjectSystem.ps1') -Force

        $probeState = Initialize-ProjectSystemSettings -ProjectRoot $probeRoot -SettingsPath $probeSettings
        Assert-True ($probeState.Mode -eq 'Ready') 'probe-finally regression requires valid V1 settings'
        $probeInstallerScript = Join-Path $probeProgram 'Install-ProjectSystem.ps1'
        $probeSource = [IO.File]::ReadAllText($probeInstallerScript)
        $probeForeignPayload = "FOREIGN-PROBE-FINALLY-$([guid]::NewGuid().ToString('N'))"
        $probeForeignUtf8 = [Text.UTF8Encoding]::new($false)
        $probeForeignBytes = $probeForeignUtf8.GetBytes($probeForeignPayload)
        $probeForeignSha = [BitConverter]::ToString([Security.Cryptography.SHA256]::HashData($probeForeignBytes)).Replace('-', '')
        $probeGatePath = Join-Path $probeSync 'probe.gate'
        $probePathFile = Join-Path $probeSync 'probe-path.txt'
        $probeAtGate = Join-Path $probeSync 'probe-at-gate.txt'

        if ($probeSource.Contains('function Test-ProjectSystemShortcutDesktopWrite')) {
            # Inject into live probe: after Save, publish probe path and wait so parent can replace.
            $probeSaveNeedle = '$probe.Save()'
            Assert-True ($probeSource.Contains($probeSaveNeedle)) 'probe test requires probe.Save'
            $probeInjection = @'
$probe.Save()
        if ($env:PROJECTSYSTEM_TEST_PROBE_FINALLY -eq '1') {
            $__pathFile = $env:PROJECTSYSTEM_TEST_PROBE_PATH_FILE
            $__gate = $env:PROJECTSYSTEM_TEST_PROBE_GATE
            $__stage = $env:PROJECTSYSTEM_TEST_PROBE_STAGE
            if (-not [string]::IsNullOrWhiteSpace($__pathFile)) { [IO.File]::WriteAllText($__pathFile, $probePath) }
            if (-not [string]::IsNullOrWhiteSpace($__stage)) { [IO.File]::WriteAllText($__stage, 'at-gate') }
            if ([string]::IsNullOrWhiteSpace($__gate)) { throw 'PROJECTSYSTEM_TEST_PROBE_GATE is required' }
            $__deadline = [DateTime]::UtcNow.AddSeconds(30)
            while (-not (Test-Path -LiteralPath $__gate) -and [DateTime]::UtcNow -lt $__deadline) { Start-Sleep -Milliseconds 20 }
            if (-not (Test-Path -LiteralPath $__gate)) { throw "probe gate was not signaled: $__gate" }
        }
'@
            $probeSource = $probeSource.Replace($probeSaveNeedle, $probeInjection)
            [IO.File]::WriteAllText($probeInstallerScript, $probeSource, [Text.UTF8Encoding]::new($false))

            $probeLog = Join-Path $probeSync 'log.txt'
            $probeRunner = Join-Path $probeSync 'run.ps1'
            $probeRunnerLines = @(
                'Set-StrictMode -Version Latest'
                "`$ErrorActionPreference = 'Continue'"
                "`$env:PROJECTSYSTEM_TEST_PROBE_FINALLY = '1'"
                "`$env:PROJECTSYSTEM_TEST_PROBE_GATE = '$($probeGatePath.Replace("'", "''"))'"
                "`$env:PROJECTSYSTEM_TEST_PROBE_STAGE = '$($probeAtGate.Replace("'", "''"))'"
                "`$env:PROJECTSYSTEM_TEST_PROBE_PATH_FILE = '$($probePathFile.Replace("'", "''"))'"
                "`$logPath = '$($probeLog.Replace("'", "''"))'"
                "`$installer = '$($probeInstallerScript.Replace("'", "''"))'"
                "`$projectsRoot = '$($probeRoot.Replace("'", "''"))'"
                "`$programRoot = '$($probeProgram.Replace("'", "''"))'"
                "`$settingsPath = '$($probeSettings.Replace("'", "''"))'"
                "`$desktopPath = '$($probeDesktop.Replace("'", "''"))'"
                '$_out = & pwsh -NoProfile -File $installer -ProjectsRoot $projectsRoot -ProgramRoot $programRoot -SettingsPath $settingsPath -DesktopPath $desktopPath -Confirmed *>&1 | Out-String'
                '$code = $LASTEXITCODE'
                '[IO.File]::WriteAllText($logPath, $_out, [Text.UTF8Encoding]::new($false))'
                'exit $code'
            )
            [IO.File]::WriteAllText($probeRunner, ($probeRunnerLines -join [Environment]::NewLine), [Text.UTF8Encoding]::new($false))
            $probeProc = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-File', $probeRunner) -PassThru -WindowStyle Hidden
            $probeInterfered = $false
            $probeDeadline = [DateTime]::UtcNow.AddSeconds(45)
            $probeTarget = $null
            try {
                while (-not $probeProc.HasExited -and [DateTime]::UtcNow -lt $probeDeadline) {
                    if ((Test-Path -LiteralPath $probeAtGate) -and (Test-Path -LiteralPath $probePathFile)) {
                        $probeTarget = ([IO.File]::ReadAllText($probePathFile)).Trim()
                        Assert-True (-not [string]::IsNullOrWhiteSpace($probeTarget)) 'probe path file must name the probe'
                        if (Test-Path -LiteralPath $probeTarget) { Remove-Item -LiteralPath $probeTarget -Force -ErrorAction Stop }
                        [IO.File]::WriteAllBytes($probeTarget, $probeForeignBytes)
                        $hashNow = (Get-FileHash -LiteralPath $probeTarget -Algorithm SHA256).Hash
                        Assert-True ($hashNow -eq $probeForeignSha) 'probe foreign SHA must match before release'
                        [IO.File]::WriteAllText($probeGatePath, 'go', $probeForeignUtf8)
                        $probeInterfered = $true
                        break
                    }
                    Start-Sleep -Milliseconds 20
                }
            }
            finally {
                if (-not (Test-Path -LiteralPath $probeGatePath)) { [IO.File]::WriteAllText($probeGatePath, 'abort', $probeForeignUtf8) }
                if (-not $probeProc.HasExited) { $null = $probeProc.WaitForExit(60000) }
                if (-not $probeProc.HasExited) { Stop-Process -Id $probeProc.Id -Force -ErrorAction SilentlyContinue }
            }
            Assert-True $probeInterfered 'probe-finally regression must reach probe Save gate'
            Assert-True (-not [string]::IsNullOrWhiteSpace($probeTarget)) 'probe target path must be known'
            # Vulnerable code deletes foreign in finally → path missing (RED). GREEN: no probe chain, so we never wrote a probe; if gate never fires because probe gone, test must still prove no probe function and foreign safe.
            Assert-True (Test-Path -LiteralPath $probeTarget -PathType Leaf) 'probe finally must not delete a foreign ordinary file that replaced the probe'
            $probeShaAfter = (Get-FileHash -LiteralPath $probeTarget -Algorithm SHA256).Hash
            Assert-True ($probeShaAfter -eq $probeForeignSha) 'probe foreign SHA must remain unchanged'
            Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($probeTarget)) -eq [Convert]::ToBase64String($probeForeignBytes)) 'probe foreign content unchanged'
        }
        else {
            # GREEN shape: probe function removed. Prove structural absence and that no probe-pattern file was written then deleted on desktop.
            Assert-True (-not $probeSource.Contains('Test-ProjectSystemShortcutDesktopWrite')) 'desktop write probe function must be removed'
            Assert-True (-not $probeSource.Contains('ProjectSystem-shortcut-probe-')) 'desktop probe random path pattern must be absent'
            $beforeProbeFiles = @(Get-ChildItem -LiteralPath $probeDesktop -Force -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
            $probeOut = & pwsh -NoProfile -File $probeInstallerScript -ProjectsRoot $probeRoot -ProgramRoot $probeProgram -SettingsPath $probeSettings -DesktopPath $probeDesktop -Confirmed 2>&1 | Out-String
            $probeCode = $LASTEXITCODE
            Assert-True ($probeCode -eq 0) "installer without probe must still succeed explicit setup: $($probeOut.Trim())"
            $afterProbeFiles = @(Get-ChildItem -LiteralPath $probeDesktop -Force -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
            $newProbeLike = @($afterProbeFiles | Where-Object { $_ -like '.ProjectSystem-shortcut-probe-*' })
            Assert-True ($newProbeLike.Count -eq 0) 'installer must not create desktop probe files'
            # Plant a foreign file that would match old probe naming and re-run install (Keep path).
            $fakeProbe = Join-Path $probeDesktop ('.ProjectSystem-shortcut-probe-FAKE.lnk')
            [IO.File]::WriteAllBytes($fakeProbe, $probeForeignBytes)
            $fakeSha = $probeForeignSha
            $probeOut2 = & pwsh -NoProfile -File $probeInstallerScript -ProjectsRoot $probeRoot -ProgramRoot $probeProgram -SettingsPath $probeSettings -DesktopPath $probeDesktop -Confirmed 2>&1 | Out-String
            Assert-True (Test-Path -LiteralPath $fakeProbe -PathType Leaf) 'foreign probe-named file must not be deleted without a probe finally chain'
            Assert-True ((Get-FileHash -LiteralPath $fakeProbe -Algorithm SHA256).Hash -eq $fakeSha) 'foreign probe-named file SHA unchanged'
        }
        Write-Check -Name 'installer desktop write probe does not path-delete foreign replacement' -Ok $true
    }
    catch {
        Write-Check -Name 'installer desktop write probe does not path-delete foreign replacement' -Ok $false -Detail $_.Exception.Message
    }

    try {
        # Important 2: staging directory recursive cleanup replacement.
        # Before cleanup, replace staging container with a normal directory holding a sentinel;
        # external dir+sentinel must survive (no Remove-Item -Recurse of staging).
        $stageDirArea = Join-Path $testRoot 'v1-installer-staging-dir-replace'
        $stageDirProgram = Join-Path $stageDirArea 'program'
        $stageDirRoot = Join-Path $stageDirArea 'existing-project-root'
        $stageDirSettings = Join-Path $stageDirArea 'existing-state\settings.json'
        $stageDirDesktop = Join-Path $stageDirArea 'desktop'
        $stageDirSync = Join-Path $stageDirArea 'sync'
        New-Item -ItemType Directory -Path $stageDirProgram, $stageDirRoot, $stageDirDesktop, $stageDirSync -Force | Out-Null
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $stageDirProgram 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $ProgramRoot 'src') -Destination (Join-Path $stageDirProgram 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $stageDirProgram 'ProjectLauncher.ps1') -Force
        Copy-Item -LiteralPath $installerPath -Destination (Join-Path $stageDirProgram 'Install-ProjectSystem.ps1') -Force

        $stageDirState = Initialize-ProjectSystemSettings -ProjectRoot $stageDirRoot -SettingsPath $stageDirSettings
        Assert-True ($stageDirState.Mode -eq 'Ready') 'staging-dir-replace requires valid V1 settings'
        $stageDirInstaller = Join-Path $stageDirProgram 'Install-ProjectSystem.ps1'
        $stageDirSource = [IO.File]::ReadAllText($stageDirInstaller)
        $stageDirGate = Join-Path $stageDirSync 'stagedir.gate'
        $stageDirAtGate = Join-Path $stageDirSync 'stagedir-at-gate.txt'
        $stageDirPathFile = Join-Path $stageDirSync 'stagedir-path.txt'
        $stageDirSentinelPayload = "FOREIGN-STAGING-DIR-SENTINEL-$([guid]::NewGuid().ToString('N'))"
        $stageDirUtf8 = [Text.UTF8Encoding]::new($false)
        $stageDirSentinelBytes = $stageDirUtf8.GetBytes($stageDirSentinelPayload)
        $stageDirSentinelSha = [BitConverter]::ToString([Security.Cryptography.SHA256]::HashData($stageDirSentinelBytes)).Replace('-', '')

        # After staging directory is created, expose path, wait, then throw before publish.
        $stageDirInjection = @'
# === PROJECTSYSTEM_STAGING_DIR_READY ===
        if ($env:PROJECTSYSTEM_TEST_STAGING_DIR_REPLACE -eq '1') {
            $__pathFile = $env:PROJECTSYSTEM_TEST_STAGING_DIR_PATH_FILE
            $__gate = $env:PROJECTSYSTEM_TEST_STAGING_DIR_GATE
            $__stage = $env:PROJECTSYSTEM_TEST_STAGING_DIR_STAGE
            if (-not [string]::IsNullOrWhiteSpace($__pathFile)) { [IO.File]::WriteAllText($__pathFile, $shortcutStagingDirectory) }
            if (-not [string]::IsNullOrWhiteSpace($__stage)) { [IO.File]::WriteAllText($__stage, 'at-gate') }
            if ([string]::IsNullOrWhiteSpace($__gate)) { throw 'PROJECTSYSTEM_TEST_STAGING_DIR_GATE is required' }
            $__deadline = [DateTime]::UtcNow.AddSeconds(30)
            while (-not (Test-Path -LiteralPath $__gate) -and [DateTime]::UtcNow -lt $__deadline) { Start-Sleep -Milliseconds 20 }
            if (-not (Test-Path -LiteralPath $__gate)) { throw "staging-dir gate was not signaled: $__gate" }
            throw 'TEST_STAGING_DIR_REPLACE_FAIL'
        }
'@
        if ($stageDirSource.Contains('# === PROJECTSYSTEM_STAGING_DIR_READY ===')) {
            $stageDirSource = $stageDirSource.Replace('# === PROJECTSYSTEM_STAGING_DIR_READY ===', $stageDirInjection)
        }
        else {
            $newItemNeedle = 'New-Item -ItemType Directory -Path $shortcutStagingDirectory -Force | Out-Null'
            if ($stageDirSource.Contains($newItemNeedle)) {
                $stageDirSource = $stageDirSource.Replace($newItemNeedle, ($newItemNeedle + "`r`n" + $stageDirInjection))
            }
            else {
                $readyAssign = '$shortcutStagingDirectory = Get-ProjectSystemDurableStagingDirectory -DesktopPath $DesktopPath'
                Assert-True ($stageDirSource.Contains($readyAssign)) 'staging-dir test requires durable staging directory assignment'
                $stageDirSource = $stageDirSource.Replace($readyAssign, ($readyAssign + "`r`n" + $stageDirInjection))
            }
        }
        [IO.File]::WriteAllText($stageDirInstaller, $stageDirSource, [Text.UTF8Encoding]::new($false))

        $stageDirLog = Join-Path $stageDirSync 'log.txt'
        $stageDirRunner = Join-Path $stageDirSync 'run.ps1'
        $stageDirRunnerLines = @(
            'Set-StrictMode -Version Latest'
            "`$ErrorActionPreference = 'Continue'"
            "`$env:PROJECTSYSTEM_TEST_STAGING_DIR_REPLACE = '1'"
            "`$env:PROJECTSYSTEM_TEST_STAGING_DIR_GATE = '$($stageDirGate.Replace("'", "''"))'"
            "`$env:PROJECTSYSTEM_TEST_STAGING_DIR_STAGE = '$($stageDirAtGate.Replace("'", "''"))'"
            "`$env:PROJECTSYSTEM_TEST_STAGING_DIR_PATH_FILE = '$($stageDirPathFile.Replace("'", "''"))'"
            "`$logPath = '$($stageDirLog.Replace("'", "''"))'"
            "`$installer = '$($stageDirInstaller.Replace("'", "''"))'"
            "`$projectsRoot = '$($stageDirRoot.Replace("'", "''"))'"
            "`$programRoot = '$($stageDirProgram.Replace("'", "''"))'"
            "`$settingsPath = '$($stageDirSettings.Replace("'", "''"))'"
            "`$desktopPath = '$($stageDirDesktop.Replace("'", "''"))'"
            '$_out = & pwsh -NoProfile -File $installer -ProjectsRoot $projectsRoot -ProgramRoot $programRoot -SettingsPath $settingsPath -DesktopPath $desktopPath -Confirmed *>&1 | Out-String'
            '$code = $LASTEXITCODE'
            '[IO.File]::WriteAllText($logPath, $_out, [Text.UTF8Encoding]::new($false))'
            'exit $code'
        )
        [IO.File]::WriteAllText($stageDirRunner, ($stageDirRunnerLines -join [Environment]::NewLine), [Text.UTF8Encoding]::new($false))
        $stageDirProc = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-File', $stageDirRunner) -PassThru -WindowStyle Hidden
        $stageDirInterfered = $false
        $stageDirDeadline = [DateTime]::UtcNow.AddSeconds(45)
        $stageDirTarget = $null
        $stageDirSentinel = $null
        try {
            while (-not $stageDirProc.HasExited -and [DateTime]::UtcNow -lt $stageDirDeadline) {
                if ((Test-Path -LiteralPath $stageDirAtGate) -and (Test-Path -LiteralPath $stageDirPathFile)) {
                    $stageDirTarget = ([IO.File]::ReadAllText($stageDirPathFile)).Trim()
                    Assert-True (Test-Path -LiteralPath $stageDirTarget) 'staging directory path must exist at gate'
                    # Replace container with foreign ordinary directory + sentinel.
                    Remove-Item -LiteralPath $stageDirTarget -Recurse -Force -ErrorAction SilentlyContinue
                    New-Item -ItemType Directory -Path $stageDirTarget -Force | Out-Null
                    $stageDirSentinel = Join-Path $stageDirTarget 'foreign-sentinel.txt'
                    [IO.File]::WriteAllBytes($stageDirSentinel, $stageDirSentinelBytes)
                    Assert-True ((Get-FileHash -LiteralPath $stageDirSentinel -Algorithm SHA256).Hash -eq $stageDirSentinelSha) 'sentinel SHA before release'
                    [IO.File]::WriteAllText($stageDirGate, 'go', $stageDirUtf8)
                    $stageDirInterfered = $true
                    break
                }
                Start-Sleep -Milliseconds 20
            }
        }
        finally {
            if (-not (Test-Path -LiteralPath $stageDirGate)) { [IO.File]::WriteAllText($stageDirGate, 'abort', $stageDirUtf8) }
            if (-not $stageDirProc.HasExited) { $null = $stageDirProc.WaitForExit(60000) }
            if (-not $stageDirProc.HasExited) { Stop-Process -Id $stageDirProc.Id -Force -ErrorAction SilentlyContinue }
        }
        Assert-True $stageDirInterfered 'staging-dir-replace must reach staging-ready gate'
        Assert-True (Test-Path -LiteralPath $stageDirTarget -PathType Container) 'foreign staging directory must remain a directory'
        Assert-True (Test-Path -LiteralPath $stageDirSentinel -PathType Leaf) 'foreign sentinel must not be recursively deleted'
        Assert-True ((Get-FileHash -LiteralPath $stageDirSentinel -Algorithm SHA256).Hash -eq $stageDirSentinelSha) 'foreign sentinel SHA must remain unchanged'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($stageDirSentinel)) -eq [Convert]::ToBase64String($stageDirSentinelBytes)) 'foreign sentinel content unchanged'
        $stageDirOut = if (Test-Path -LiteralPath $stageDirLog) { [IO.File]::ReadAllText($stageDirLog) } else { '' }
        Assert-True ($stageDirProc.ExitCode -ne 0) 'staging-dir-replace scenario must fail-close installer'
        Write-Check -Name 'installer staging cleanup does not recurse-delete replaced staging directory' -Ok $true -Detail "exit=$($stageDirProc.ExitCode)"
    }
    catch {
        Write-Check -Name 'installer staging cleanup does not recurse-delete replaced staging directory' -Ok $false -Detail $_.Exception.Message
    }

    try {
        # Important 3: staging verify→publish source swap.
        # After four-field verify, before publish, replace staging source with known foreign
        # bytes; final must not receive the swap (or must not exist as that content).
        $swapArea = Join-Path $testRoot 'v1-installer-staging-source-swap'
        $swapProgram = Join-Path $swapArea 'program'
        $swapRoot = Join-Path $swapArea 'existing-project-root'
        $swapSettings = Join-Path $swapArea 'existing-state\settings.json'
        $swapDesktop = Join-Path $swapArea 'desktop'
        $swapSync = Join-Path $swapArea 'sync'
        New-Item -ItemType Directory -Path $swapProgram, $swapRoot, $swapDesktop, $swapSync -Force | Out-Null
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $swapProgram 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $ProgramRoot 'src') -Destination (Join-Path $swapProgram 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $swapProgram 'ProjectLauncher.ps1') -Force
        Copy-Item -LiteralPath $installerPath -Destination (Join-Path $swapProgram 'Install-ProjectSystem.ps1') -Force

        $swapState = Initialize-ProjectSystemSettings -ProjectRoot $swapRoot -SettingsPath $swapSettings
        Assert-True ($swapState.Mode -eq 'Ready') 'staging-source-swap requires valid V1 settings'
        $swapInstaller = Join-Path $swapProgram 'Install-ProjectSystem.ps1'
        $swapSource = [IO.File]::ReadAllText($swapInstaller)
        $swapGate = Join-Path $swapSync 'swap.gate'
        $swapAtGate = Join-Path $swapSync 'swap-at-gate.txt'
        $swapPathFile = Join-Path $swapSync 'swap-staging-path.txt'
        $swapForeignPayload = "FOREIGN-STAGING-SOURCE-SWAP-$([guid]::NewGuid().ToString('N'))"
        $swapUtf8 = [Text.UTF8Encoding]::new($false)
        $swapForeignBytes = $swapUtf8.GetBytes($swapForeignPayload)
        $swapForeignSha = [BitConverter]::ToString([Security.Cryptography.SHA256]::HashData($swapForeignBytes)).Replace('-', '')
        $swapFinal = Join-Path $swapDesktop 'ProjectSystem.lnk'

        $swapNeedle = '# === PROJECTSYSTEM_BEFORE_NOREPLACE_PUBLISH ==='
        Assert-True ($swapSource.Contains($swapNeedle)) 'source-swap test requires BEFORE_NOREPLACE_PUBLISH marker'
        $swapInjection = @'
# === PROJECTSYSTEM_BEFORE_NOREPLACE_PUBLISH ===
        if ($env:PROJECTSYSTEM_TEST_STAGING_SOURCE_SWAP -eq '1' -and [IO.Path]::GetFileName($entry.Spec.Path) -eq 'ProjectSystem.lnk') {
            $__pathFile = $env:PROJECTSYSTEM_TEST_STAGING_SOURCE_PATH_FILE
            $__gate = $env:PROJECTSYSTEM_TEST_STAGING_SOURCE_GATE
            $__stage = $env:PROJECTSYSTEM_TEST_STAGING_SOURCE_STAGE
            $__stagePath = $null
            if ($null -ne $staged -and $staged.StagingPath) { $__stagePath = [string]$staged.StagingPath }
            elseif ($null -ne $stagingRecord -and $stagingRecord.StagingPath) { $__stagePath = [string]$stagingRecord.StagingPath }
            if (-not [string]::IsNullOrWhiteSpace($__pathFile) -and -not [string]::IsNullOrWhiteSpace($__stagePath)) {
                [IO.File]::WriteAllText($__pathFile, $__stagePath)
            }
            if (-not [string]::IsNullOrWhiteSpace($__stage)) { [IO.File]::WriteAllText($__stage, 'at-gate') }
            if ([string]::IsNullOrWhiteSpace($__gate)) { throw 'PROJECTSYSTEM_TEST_STAGING_SOURCE_GATE is required' }
            $__deadline = [DateTime]::UtcNow.AddSeconds(30)
            while (-not (Test-Path -LiteralPath $__gate) -and [DateTime]::UtcNow -lt $__deadline) { Start-Sleep -Milliseconds 20 }
            if (-not (Test-Path -LiteralPath $__gate)) { throw "staging-source-swap gate was not signaled: $__gate" }
        }
'@
        $swapSource = $swapSource.Replace($swapNeedle, $swapInjection)
        [IO.File]::WriteAllText($swapInstaller, $swapSource, [Text.UTF8Encoding]::new($false))

        $swapLog = Join-Path $swapSync 'log.txt'
        $swapRunner = Join-Path $swapSync 'run.ps1'
        $swapRunnerLines = @(
            'Set-StrictMode -Version Latest'
            "`$ErrorActionPreference = 'Continue'"
            "`$env:PROJECTSYSTEM_TEST_STAGING_SOURCE_SWAP = '1'"
            "`$env:PROJECTSYSTEM_TEST_STAGING_SOURCE_GATE = '$($swapGate.Replace("'", "''"))'"
            "`$env:PROJECTSYSTEM_TEST_STAGING_SOURCE_STAGE = '$($swapAtGate.Replace("'", "''"))'"
            "`$env:PROJECTSYSTEM_TEST_STAGING_SOURCE_PATH_FILE = '$($swapPathFile.Replace("'", "''"))'"
            "`$logPath = '$($swapLog.Replace("'", "''"))'"
            "`$installer = '$($swapInstaller.Replace("'", "''"))'"
            "`$projectsRoot = '$($swapRoot.Replace("'", "''"))'"
            "`$programRoot = '$($swapProgram.Replace("'", "''"))'"
            "`$settingsPath = '$($swapSettings.Replace("'", "''"))'"
            "`$desktopPath = '$($swapDesktop.Replace("'", "''"))'"
            '$_out = & pwsh -NoProfile -File $installer -ProjectsRoot $projectsRoot -ProgramRoot $programRoot -SettingsPath $settingsPath -DesktopPath $desktopPath -Confirmed *>&1 | Out-String'
            '$code = $LASTEXITCODE'
            '[IO.File]::WriteAllText($logPath, $_out, [Text.UTF8Encoding]::new($false))'
            'exit $code'
        )
        [IO.File]::WriteAllText($swapRunner, ($swapRunnerLines -join [Environment]::NewLine), [Text.UTF8Encoding]::new($false))
        $swapProc = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-File', $swapRunner) -PassThru -WindowStyle Hidden
        $swapInterfered = $false
        $swapDeadline = [DateTime]::UtcNow.AddSeconds(45)
        $swapStagingPath = $null
        try {
            while (-not $swapProc.HasExited -and [DateTime]::UtcNow -lt $swapDeadline) {
                if ((Test-Path -LiteralPath $swapAtGate) -and (Test-Path -LiteralPath $swapPathFile)) {
                    $swapStagingPath = ([IO.File]::ReadAllText($swapPathFile)).Trim()
                    Assert-True (Test-Path -LiteralPath $swapStagingPath -PathType Leaf) 'staging source must exist at gate'
                    Remove-Item -LiteralPath $swapStagingPath -Force -ErrorAction Stop
                    [IO.File]::WriteAllBytes($swapStagingPath, $swapForeignBytes)
                    Assert-True ((Get-FileHash -LiteralPath $swapStagingPath -Algorithm SHA256).Hash -eq $swapForeignSha) 'staging foreign SHA before release'
                    [IO.File]::WriteAllText($swapGate, 'go', $swapUtf8)
                    $swapInterfered = $true
                    break
                }
                Start-Sleep -Milliseconds 20
            }
        }
        finally {
            if (-not (Test-Path -LiteralPath $swapGate)) { [IO.File]::WriteAllText($swapGate, 'abort', $swapUtf8) }
            if (-not $swapProc.HasExited) { $null = $swapProc.WaitForExit(60000) }
            if (-not $swapProc.HasExited) { Stop-Process -Id $swapProc.Id -Force -ErrorAction SilentlyContinue }
        }
        Assert-True $swapInterfered 'staging-source-swap must reach pre-publish gate'
        $swapOut = if (Test-Path -LiteralPath $swapLog) { [IO.File]::ReadAllText($swapLog) } else { '' }
        Assert-True ($swapProc.ExitCode -ne 0) 'staging-source-swap must fail-close installer (must not publish swapped content successfully as owned install)'
        # Final must not be the foreign payload (vulnerable MoveFileEx would publish it).
        if (Test-Path -LiteralPath $swapFinal -PathType Leaf) {
            $finalSha = (Get-FileHash -LiteralPath $swapFinal -Algorithm SHA256).Hash
            Assert-True ($finalSha -ne $swapForeignSha) 'final shortcut must not be the swapped foreign staging content'
        }
        # Staging foreign content must not be silently destroyed if still present, or if cleaned only after identity fail it may remain.
        if (Test-Path -LiteralPath $swapStagingPath -PathType Leaf) {
            Assert-True ((Get-FileHash -LiteralPath $swapStagingPath -Algorithm SHA256).Hash -eq $swapForeignSha) 'if staging path remains, foreign content must be unchanged'
        }
        Assert-True ($swapOut -match '安装失败|拒绝|已变化|无法|失败|存在') 'source-swap failure must report fail-closed status'
        Write-Check -Name 'installer does not publish swapped staging source after four-field verify' -Ok $true -Detail "exit=$($swapProc.ExitCode)"
    }
    catch {
        Write-Check -Name 'installer does not publish swapped staging source after four-field verify' -Ok $false -Detail $_.Exception.Message
    }

    try {
        # FILE_RENAME_INFO ABI: production must expose GetFileRenameInfoLayout(pointerSize)
        # used by RenameNoReplace (not a test-local copy of the math). pointerSize=4 → 4/8/12;
        # pointerSize=8 → 8/16/20. Fresh process loads the C# type embedded in the installer.
        $abiArea = Join-Path $testRoot 'v1-file-rename-abi'
        New-Item -ItemType Directory -Path $abiArea -Force | Out-Null
        $abiProbe = Join-Path $abiArea 'probe-abi.ps1'
        $abiInstallerPath = (Resolve-Path -LiteralPath $installerPath).Path
        $abiProbeText = @'
param([Parameter(Mandatory)][string]$InstallerPath)
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$raw = [IO.File]::ReadAllText($InstallerPath)
if ($raw -notmatch "GetFileRenameInfoLayout") {
    throw "MISSING_LAYOUT_HELPER: Install-ProjectSystem.ps1 must expose GetFileRenameInfoLayout"
}
if ($raw -notmatch "GetFileRenameInfoLayout\s*\(\s*IntPtr\.Size\s*\)") {
    throw "RenameNoReplace must call GetFileRenameInfoLayout(IntPtr.Size) — not hard-coded x64 offsets alone"
}
$match = [regex]::Match($raw, "Add-Type -TypeDefinition @`"\r?\n(?<cs>.*?)\r?\n`"@", [Text.RegularExpressions.RegexOptions]::Singleline)
if (-not $match.Success) {
    throw "Unable to extract ProjectSystemFileIdentityNative type definition from installer"
}
Add-Type -TypeDefinition $match.Groups["cs"].Value
$layoutType = [ProjectSystemFileIdentityNative]
$method = $layoutType.GetMethod("GetFileRenameInfoLayout")
if ($null -eq $method) {
    throw "GetFileRenameInfoLayout method missing on ProjectSystemFileIdentityNative"
}
$l4 = [ProjectSystemFileIdentityNative]::GetFileRenameInfoLayout(4)
$l8 = [ProjectSystemFileIdentityNative]::GetFileRenameInfoLayout(8)
function Assert-Layout($layout, $root, $len, $name, $label) {
    if ($null -eq $layout) { throw "layout null for $label" }
    $r = [int]$layout.RootDirectoryOffset
    $n = [int]$layout.FileNameLengthOffset
    $h = [int]$layout.FileNameOffset
    if ($r -ne $root -or $n -ne $len -or $h -ne $name) {
        throw "ABI $label expected root/length/name=$root/$len/$name got $r/$n/$h"
    }
}
Assert-Layout $l4 4 8 12 "pointerSize=4"
Assert-Layout $l8 8 16 20 "pointerSize=8"
try {
    [void][ProjectSystemFileIdentityNative]::GetFileRenameInfoLayout(0)
    throw "pointerSize=0 must fail closed"
}
catch {
    if ($_.Exception.Message -match "ABI pointerSize=0 must fail closed") { throw }
    # expected throw from helper
}
Write-Output "ABI_OK root4=$([int]$l4.RootDirectoryOffset) len4=$([int]$l4.FileNameLengthOffset) name4=$([int]$l4.FileNameOffset) root8=$([int]$l8.RootDirectoryOffset) len8=$([int]$l8.FileNameLengthOffset) name8=$([int]$l8.FileNameOffset)"
'@
        [IO.File]::WriteAllText($abiProbe, $abiProbeText, [Text.UTF8Encoding]::new($false))
        $abiOut = & pwsh -NoProfile -File $abiProbe -InstallerPath $abiInstallerPath 2>&1 | Out-String
        $abiCode = $LASTEXITCODE
        Assert-True ($abiCode -eq 0) "FILE_RENAME_INFO ABI helper regression must succeed: $($abiOut.Trim())"
        Assert-True ($abiOut -match 'ABI_OK') 'ABI probe must emit ABI_OK'
        Assert-True ($abiOut -match 'root4=4') 'pointerSize=4 RootDirectoryOffset must be 4'
        Assert-True ($abiOut -match 'len4=8') 'pointerSize=4 FileNameLengthOffset must be 8'
        Assert-True ($abiOut -match 'name4=12') 'pointerSize=4 FileNameOffset/header must be 12'
        Assert-True ($abiOut -match 'root8=8') 'pointerSize=8 RootDirectoryOffset must be 8'
        Assert-True ($abiOut -match 'len8=16') 'pointerSize=8 FileNameLengthOffset must be 16'
        Assert-True ($abiOut -match 'name8=20') 'pointerSize=8 FileNameOffset/header must be 20'
        Write-Check -Name 'FILE_RENAME_INFO layout helper supports 32-bit and 64-bit ABI' -Ok $true -Detail ($abiOut.Trim())
    }
    catch {
        Write-Check -Name 'FILE_RENAME_INFO layout helper supports 32-bit and 64-bit ABI' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $installerArea = Join-Path $testRoot 'v1-installer-explicit-setup'
        $installerProgram = Join-Path $installerArea 'program'
        $installerRoot = Join-Path $installerArea 'projects'
        $installerSettings = Join-Path $installerArea 'local-state\settings.json'
        $installerDesktop = Join-Path $installerArea 'desktop'
        New-Item -ItemType Directory -Path $installerProgram, $installerRoot, $installerDesktop -Force | Out-Null
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $installerProgram 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $ProgramRoot 'src') -Destination (Join-Path $installerProgram 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $installerProgram 'ProjectLauncher.ps1') -Force
        Copy-Item -LiteralPath $installerPath -Destination (Join-Path $installerProgram 'Install-ProjectSystem.ps1') -Force
        $explicitInstallerPath = Join-Path $installerProgram 'Install-ProjectSystem.ps1'
        $installOut = & pwsh -NoProfile -File $explicitInstallerPath -ProjectsRoot $installerRoot -ProgramRoot $installerProgram -SettingsPath $installerSettings -DesktopPath $installerDesktop -Confirmed 2>&1 | Out-String
        $installCode = $LASTEXITCODE
        $shortcutNames = @(Get-ChildItem -LiteralPath $installerDesktop -File -Force | Select-Object -ExpandProperty Name | Sort-Object)
        $expectedShortcutNames = @('ProjectSystem.lnk', '正在进行的项目.lnk', '项目收件箱.lnk' | Sort-Object)
        $layoutNames = @(Get-ChildItem -LiteralPath $installerRoot -Directory -Force | Select-Object -ExpandProperty Name | Sort-Object)
        $expectedLayoutNames = @('00-Inbox', '10-Active', '90-Archive', '_Templates' | Sort-Object)
        $installedState = Get-ProjectSystemState -SettingsPath $installerSettings

        Assert-True ($installCode -eq 0) "explicit installer setup must succeed: $($installOut.Trim())"
        Assert-True (($shortcutNames -join '|') -eq ($expectedShortcutNames -join '|')) 'explicit setup must emit only the three V1 shortcut names'
        Assert-True (($layoutNames -join '|') -eq ($expectedLayoutNames -join '|')) 'explicit installer setup must create only the V1 layout'
        Assert-True ($installedState.Mode -eq 'Ready') 'explicit installer setup must persist a Ready V1 settings state'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $installerProgram 'config.json'))) 'explicit installer setup must not create a legacy config.json'
        Write-Check -Name 'installer explicit setup creates only V1 settings layout and shortcuts' -Ok $true
    }
    catch {
        Write-Check -Name 'installer explicit setup creates only V1 settings layout and shortcuts' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 0e. V1 layout reparse escape, structure re-gate, legacy FirstRun import ----------
    Write-Host '--- 0e. V1 layout reparse, structure re-gate, legacy FirstRun import ---'
    try {
        # Core layout: real Junction under 10-Active must Block Initialize and GetState without writes.
        $layoutArea = Join-Path $testRoot 'v1-layout-reparse-escape'
        $layoutRoot = Join-Path $layoutArea 'projects'
        $layoutSettings = Join-Path $layoutArea 'state\settings.json'
        $layoutExternal = Join-Path $layoutArea 'external-target'
        New-Item -ItemType Directory -Path $layoutRoot, $layoutExternal, (Split-Path $layoutSettings) -Force | Out-Null
        $externalSentinel = Join-Path $layoutExternal 'sentinel.txt'
        [IO.File]::WriteAllText($externalSentinel, 'LAYOUT-EXTERNAL-SENTINEL', [Text.UTF8Encoding]::new($false))
        $externalShaBefore = (Get-FileHash -LiteralPath $externalSentinel -Algorithm SHA256).Hash
        foreach ($n in @('00-Inbox', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $layoutRoot $n) -Force | Out-Null
        }
        $activePath = Join-Path $layoutRoot '10-Active'
        New-Item -ItemType Junction -Path $activePath -Target $layoutExternal -Force | Out-Null
        $rootManifestBefore = @(Get-ChildItem -LiteralPath $layoutRoot -Force | Sort-Object FullName | ForEach-Object {
                '{0}|{1}|{2}' -f $_.Name, $_.Attributes, $(if ($_.PSIsContainer) { 'D' } else { 'F' })
            })

        $initBlocked = Initialize-ProjectSystemSettings -ProjectRoot $layoutRoot -SettingsPath $layoutSettings
        Assert-True ($initBlocked.Mode -eq 'Blocked') 'Initialize must Block when a core layout item is a reparse point'
        Assert-True (-not (Test-Path -LiteralPath $layoutSettings)) 'blocked layout init must not write settings'
        Assert-True ((Get-FileHash -LiteralPath $externalSentinel -Algorithm SHA256).Hash -eq $externalShaBefore) 'external junction target sentinel must be unchanged by blocked init'
        $rootManifestAfterInit = @(Get-ChildItem -LiteralPath $layoutRoot -Force | Sort-Object FullName | ForEach-Object {
                '{0}|{1}|{2}' -f $_.Name, $_.Attributes, $(if ($_.PSIsContainer) { 'D' } else { 'F' })
            })
        Assert-True (($rootManifestAfterInit -join "`n") -eq ($rootManifestBefore -join "`n")) 'blocked layout init must not alter root ordinary layout items'

        # Valid four ordinary dirs → Ready; then replace Active with junction → GetState Blocked, settings bytes unchanged.
        $okRoot = Join-Path $layoutArea 'safe-projects'
        $okSettings = Join-Path $layoutArea 'safe-state\settings.json'
        New-Item -ItemType Directory -Path $okRoot -Force | Out-Null
        $okReady = Initialize-ProjectSystemSettings -ProjectRoot $okRoot -SettingsPath $okSettings
        Assert-True ($okReady.Mode -eq 'Ready') 'ordinary four-folder layout must initialize Ready'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $okRoot '_Shared'))) 'V1 init must not create _Shared'
        $okBytesBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($okSettings))
        $okActive = Join-Path $okRoot '10-Active'
        Remove-Item -LiteralPath $okActive -Force -Recurse -ErrorAction Stop
        New-Item -ItemType Junction -Path $okActive -Target $layoutExternal -Force | Out-Null
        $okBlocked = Get-ProjectSystemState -SettingsPath $okSettings
        Assert-True ($okBlocked.Mode -eq 'Blocked') 'GetState must Block after a core layout directory becomes a reparse point'
        Assert-True ((@($okBlocked.Problems) -join ' ') -match 'reparse|联接|Junction|布局|layout|Active') 'blocked layout state must mention the unsafe layout/reparse reason'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($okSettings)) -eq $okBytesBefore) 'GetState must not rewrite settings when layout is unsafe'
        Assert-True ((Get-FileHash -LiteralPath $externalSentinel -Algorithm SHA256).Hash -eq $externalShaBefore) 'external sentinel must remain unchanged after GetState block'
        Write-Check -Name 'V1 core layout rejects reparse points on Initialize and GetState without writes' -Ok $true
    }
    catch {
        Write-Check -Name 'V1 core layout rejects reparse points on Initialize and GetState without writes' -Ok $false -Detail $_.Exception.Message
    }

    try {
        # Structure ops: no _Shared after New/Archive/Restore; post-start layout damage blocks writes.
        $structArea = Join-Path $testRoot 'v1-structure-regate'
        $structRoot = Join-Path $structArea 'projects'
        $structSettings = Join-Path $structArea 'state\settings.json'
        $structExternal = Join-Path $structArea 'external-target'
        New-Item -ItemType Directory -Path $structRoot, $structExternal -Force | Out-Null
        $structExtSentinel = Join-Path $structExternal 'struct-sentinel.txt'
        [IO.File]::WriteAllText($structExtSentinel, 'STRUCT-EXTERNAL', [Text.UTF8Encoding]::new($false))
        $structExtSha = (Get-FileHash -LiteralPath $structExtSentinel -Algorithm SHA256).Hash
        $structReady = Initialize-ProjectSystemSettings -ProjectRoot $structRoot -SettingsPath $structSettings
        Assert-True ($structReady.Mode -eq 'Ready') 'structure re-gate requires Ready setup'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $structRoot '_Shared'))) 'setup must not create _Shared'

        $created = New-Project -RootPath $structRoot -Name '结构门新建' -Type '代码' -Date ([datetime]'2026-08-11')
        Assert-True (Test-Path -LiteralPath $created.Path) 'New-Project must create the project folder'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $structRoot '_Shared'))) 'New-Project must not create _Shared'
        $archived = Move-ProjectToArchive -RootPath $structRoot -ProjectFolderName $created.FolderName -Date ([datetime]'2026-08-11')
        Assert-True (Test-Path -LiteralPath $archived.Path) 'archive must succeed on a healthy V1 root'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $structRoot '_Shared'))) 'archive must not create _Shared'
        $rel = $archived.Path.Substring(([IO.Path]::GetFullPath((Join-Path $structRoot '90-Archive'))).Length).TrimStart('\', '/')
        $restored = Move-ProjectToActive -RootPath $structRoot -RelativePath $rel
        Assert-True (Test-Path -LiteralPath $restored.Path) 'restore must succeed on a healthy V1 root'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $structRoot '_Shared'))) 'restore must not create _Shared'

        # Damage Active into a junction after Ready, then structure write must fail without moving targets.
        $activeDir = Join-Path $structRoot '10-Active'
        $projectStill = Get-ChildItem -LiteralPath $activeDir -Directory -Force | Select-Object -First 1
        Assert-True ($null -ne $projectStill) 'restored project should still be under Active before damage'
        $projectPathBefore = $projectStill.FullName
        $projectShaFiles = @(Get-ChildItem -LiteralPath $projectPathBefore -File -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object {
                '{0}|{1}' -f $_.FullName, (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
            })
        # Remove Active content and replace Active with junction (simulates post-start layout escape).
        Get-ChildItem -LiteralPath $activeDir -Force | Remove-Item -Recurse -Force
        Remove-Item -LiteralPath $activeDir -Force
        New-Item -ItemType Junction -Path $activeDir -Target $structExternal -Force | Out-Null

        $createThrew = $false
        try {
            New-Project -RootPath $structRoot -Name '损坏后新建' -Type '写作' -Date ([datetime]'2026-08-11') | Out-Null
        }
        catch {
            $createThrew = $true
        }
        Assert-True $createThrew 'New-Project must fail closed when Active is a reparse point'
        Assert-True ((Get-FileHash -LiteralPath $structExtSentinel -Algorithm SHA256).Hash -eq $structExtSha) 'external sentinel must be unchanged after blocked New-Project'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $structRoot '_Shared'))) 'blocked structure op must not create _Shared'
        $damagedState = Get-ProjectSystemState -SettingsPath $structSettings
        Assert-True ($damagedState.Mode -eq 'Blocked') 'GetState must report Blocked after Active becomes reparse'
        Write-Check -Name 'V1 structure ops avoid _Shared and fail closed on damaged layout' -Ok $true
    }
    catch {
        Write-Check -Name 'V1 structure ops avoid _Shared and fail closed on damaged layout' -Ok $false -Detail $_.Exception.Message
    }

    try {
        # FirstRun legacy config: show candidate without auto-write; confirm import Ready; unconfirmed zero write.
        $legacyArea = Join-Path $testRoot 'v1-firstrun-legacy-ui'
        $legacyProgram = Join-Path $legacyArea 'program'
        $legacyRoot = Join-Path $legacyArea 'legacy-projects'
        $legacySettings = Join-Path $legacyArea 'state\settings.json'
        New-Item -ItemType Directory -Path $legacyProgram, $legacyRoot -Force | Out-Null
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $legacyProgram 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $ProgramRoot 'src') -Destination (Join-Path $legacyProgram 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $legacyProgram 'ProjectLauncher.ps1') -Force
        foreach ($n in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $legacyRoot $n) -Force | Out-Null
        }
        $legacyProjectFile = Join-Path $legacyRoot '10-Active\legacy-work.txt'
        New-Item -ItemType Directory -Path (Split-Path $legacyProjectFile) -Force | Out-Null
        [IO.File]::WriteAllText($legacyProjectFile, 'LEGACY-ROOT-CONTENT', [Text.UTF8Encoding]::new($false))
        $legacyRootManifestBefore = @(Get-ChildItem -LiteralPath $legacyRoot -File -Recurse -Force | Sort-Object FullName | ForEach-Object {
                '{0}|{1}' -f $_.FullName, (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
            })
        $legacyConfig = Join-Path $legacyProgram 'config.json'
        $legacyJson = (@{ ProjectsRoot = $legacyRoot } | ConvertTo-Json -Compress)
        [IO.File]::WriteAllText($legacyConfig, $legacyJson, [Text.UTF8Encoding]::new($false))
        $legacyConfigBytesBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($legacyConfig))

        $firstOut = & pwsh -NoProfile -File (Join-Path $legacyProgram 'ProjectLauncher.ps1') -SelfTest -ProgramRoot $legacyProgram -SettingsPath $legacySettings -ProjectsRoot $legacyRoot 2>&1 | Out-String
        $firstCode = $LASTEXITCODE
        Assert-True ($firstCode -eq 0) "FirstRun legacy SelfTest must succeed: $($firstOut.Trim())"
        Assert-True ($firstOut -match 'STATE_MODE=FirstRun') 'missing settings with legacy config must remain FirstRun until confirmed'
        Assert-True ($firstOut -match 'LEGACY_CANDIDATE_SHOWN=1') 'FirstRun must mark that the legacy candidate was shown'
        Assert-True ($firstOut -match ('LEGACY_CANDIDATE=' + [regex]::Escape([IO.Path]::GetFullPath($legacyRoot)))) 'FirstRun must surface the exact legacy ProjectsRoot candidate'
        Assert-True ($firstOut -match 'LEGACY_UNCONFIRMED_ZERO_WRITE=1') 'FirstRun SelfTest must prove unconfirmed import performs zero writes'
        Assert-True (-not (Test-Path -LiteralPath $legacySettings)) 'unconfirmed FirstRun must not create settings'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($legacyConfig)) -eq $legacyConfigBytesBefore) 'unconfirmed FirstRun must not alter legacy config bytes'
        $legacyRootManifestAfterUi = @(Get-ChildItem -LiteralPath $legacyRoot -File -Recurse -Force | Sort-Object FullName | ForEach-Object {
                '{0}|{1}' -f $_.FullName, (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
            })
        Assert-True (($legacyRootManifestAfterUi -join "`n") -eq ($legacyRootManifestBefore -join "`n")) 'unconfirmed FirstRun must not alter legacy root ordinary files'

        $importResult = Import-ProjectSystemLegacyRoot -LegacyConfigPath $legacyConfig -ProjectRoot $legacyRoot -SettingsPath $legacySettings -Confirmed
        Assert-True ($importResult.State.Mode -eq 'Ready') 'confirmed legacy import must reach Ready'
        Assert-True ($importResult.LegacyCandidate -eq [IO.Path]::GetFullPath($legacyRoot)) 'confirmed import must expose the legacy candidate'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($legacyConfig)) -eq $legacyConfigBytesBefore) 'confirmed import must not alter legacy config bytes'
        $legacyRootManifestAfterImport = @(Get-ChildItem -LiteralPath $legacyRoot -File -Recurse -Force | Sort-Object FullName | ForEach-Object {
                '{0}|{1}' -f $_.FullName, (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
            })
        Assert-True (($legacyRootManifestAfterImport -join "`n") -eq ($legacyRootManifestBefore -join "`n")) 'confirmed import must not alter legacy root ordinary-file SHA256 manifest'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $legacyRoot '_Shared'))) 'confirmed legacy import must not create _Shared'
        Write-Check -Name 'FirstRun shows legacy candidate without auto-import and confirmed import reaches Ready' -Ok $true
    }
    catch {
        Write-Check -Name 'FirstRun shows legacy candidate without auto-import and confirmed import reaches Ready' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 0f. Confirmation boundaries: post-Yes re-gate + Blocked isolates legacy ----------
    Write-Host '--- 0f. Confirmation boundaries (post-Yes re-gate, Blocked no legacy) ---'
    try {
        # Production archive/restore handlers with dialog stub only (real Assert-LauncherStructureReady).
        # On Yes: rewrite settings to Ready root B (and damage A layout via Junction once).
        $confirmArea = Join-Path $testRoot 'v1-confirm-regate'
        $rootA = Join-Path $confirmArea 'root-A'
        $rootB = Join-Path $confirmArea 'root-B'
        $settingsPath = Join-Path $confirmArea 'state\settings.json'
        $external = Join-Path $confirmArea 'external-sentinel-root'
        New-Item -ItemType Directory -Path $rootA, $rootB, $external, (Split-Path $settingsPath) -Force | Out-Null
        $extSentinel = Join-Path $external 'confirm-ext.txt'
        [IO.File]::WriteAllText($extSentinel, 'CONFIRM-EXT-SENTINEL', [Text.UTF8Encoding]::new($false))
        $extSha = (Get-FileHash -LiteralPath $extSentinel -Algorithm SHA256).Hash

        $readyA = Initialize-ProjectSystemSettings -ProjectRoot $rootA -SettingsPath $settingsPath
        Assert-True ($readyA.Mode -eq 'Ready') 'confirm re-gate fixture A must be Ready'
        $settingsB = Join-Path $confirmArea 'state-B\settings.json'
        $readyB = Initialize-ProjectSystemSettings -ProjectRoot $rootB -SettingsPath $settingsB
        Assert-True ($readyB.Mode -eq 'Ready') 'confirm re-gate fixture B must be Ready'
        $settingsBytesB = [IO.File]::ReadAllBytes($settingsB)

        $activeDecoy = New-ProjectSystemProject -SettingsPath $settingsPath -DisplayName 'AAA 归档诱饵' -CreatedAt ([datetime]'2026-08-11T00:00:00Z')
        $createdA = New-ProjectSystemProject -SettingsPath $settingsPath -DisplayName '确认门归档项' -CreatedAt ([datetime]'2026-08-11T00:00:00Z')
        $projectFolder = $createdA.PhysicalName
        $projectActivePath = $createdA.Path
        Assert-True (Test-Path -LiteralPath $projectActivePath) 'archive subject must exist under A Active'
        $projectMarker = Join-Path $projectActivePath 'confirm-marker.txt'
        [IO.File]::WriteAllText($projectMarker, 'CONFIRM-PROJECT-BYTES', [Text.UTF8Encoding]::new($false))
        $projectSha = (Get-FileHash -LiteralPath $projectMarker -Algorithm SHA256).Hash

        $archiveDecoy = New-ProjectSystemProject -SettingsPath $settingsPath -DisplayName 'AAA 恢复诱饵' -CreatedAt ([datetime]'2026-08-11T00:00:00Z')
        $archiveDecoyPlan = Get-ProjectSystemOperationPreview -SettingsPath $settingsPath -ProjectId ([guid]$archiveDecoy.ProjectId) -Kind Archive -ArchiveYear 2026
        $null = Invoke-ProjectSystemOperation -SettingsPath $settingsPath -Preview $archiveDecoyPlan -Confirmed
        $archivedSeed = New-ProjectSystemProject -SettingsPath $settingsPath -DisplayName '确认门恢复项' -CreatedAt ([datetime]'2026-08-11T00:00:00Z')
        $archivedPlan = Get-ProjectSystemOperationPreview -SettingsPath $settingsPath -ProjectId ([guid]$archivedSeed.ProjectId) -Kind Archive -ArchiveYear 2026
        Assert-True $archivedPlan.CanProceed 'confirm restore fixture archive preview must proceed'
        $archivedMove = Invoke-ProjectSystemOperation -SettingsPath $settingsPath -Preview $archivedPlan -Confirmed
        $archivedRel = $archivedMove.TargetPath.Substring(([IO.Path]::GetFullPath((Join-Path $rootA '90-Archive'))).Length).TrimStart('\', '/')
        $archivedPath = $archivedMove.TargetPath
        $archivedMarker = Join-Path $archivedPath 'restore-marker.txt'
        [IO.File]::WriteAllText($archivedMarker, 'CONFIRM-ARCHIVE-BYTES', [Text.UTF8Encoding]::new($false))
        $archivedSha = (Get-FileHash -LiteralPath $archivedMarker -Algorithm SHA256).Hash

        $unregisteredPath = Join-Path (Join-Path $rootA '10-Active') '2026-08-ZZZ 待登记选择项'
        New-Item -ItemType Directory -Path $unregisteredPath -Force | Out-Null
        $codeTemplate = Join-Path (Join-Path $rootA '_Templates') '代码'
        New-Item -ItemType Directory -Path $codeTemplate -Force | Out-Null
        $templateMarkerName = 'ui-template-marker.txt'
        [IO.File]::WriteAllText((Join-Path $codeTemplate $templateMarkerName), 'UI-TEMPLATE-MARKER', [Text.UTF8Encoding]::new($false))
        $customTemplateName = '自定义模板'
        $customTemplate = Join-Path (Join-Path $rootA '_Templates') $customTemplateName
        New-Item -ItemType Directory -Path $customTemplate -Force | Out-Null
        $customTemplateMarkerName = 'custom-template-marker.txt'
        [IO.File]::WriteAllText((Join-Path $customTemplate $customTemplateMarkerName), 'CUSTOM-TEMPLATE-MARKER', [Text.UTF8Encoding]::new($false))

        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing
        $launcherSource = Get-Content -LiteralPath $launcherPath -Raw -Encoding UTF8
        $parseTokens = $null
        $parseErrors = $null
        $launcherAst = [System.Management.Automation.Language.Parser]::ParseInput(
            $launcherSource,
            [ref]$parseTokens,
            [ref]$parseErrors
        )
        if ($parseErrors.Count -gt 0) {
            throw "launcher parse for confirm tests: $($parseErrors[0].Message)"
        }
        # Headless dialog via ScriptBlock.Invoke (method-style multi-arg). Production
        # Assert-LauncherStructureReady stays real — only MessageBox is stubbed for headless Yes.
        $global:I07ConfirmHook = $null
        $global:I07DialogShow = {
            param(
                $Text,
                $Caption = '',
                $Buttons = [System.Windows.Forms.MessageBoxButtons]::OK,
                $Icon = [System.Windows.Forms.MessageBoxIcon]::None
            )
            if ($null -ne $global:I07ConfirmHook) {
                return & $global:I07ConfirmHook $Text $Caption $Buttons $Icon
            }
            if ($Buttons -eq [System.Windows.Forms.MessageBoxButtons]::YesNo) {
                return [System.Windows.Forms.DialogResult]::Yes
            }
            return [System.Windows.Forms.DialogResult]::OK
        }
        foreach ($helperName in @(
                'Assert-LauncherStructureReady',
                'Invoke-LauncherBusyAction',
                'Get-LauncherUpdateAvailableChoices',
                'Convert-LauncherUpdateCheckStatusToUi',
                'New-LauncherUpdateAvailablePrompt',
                'Start-LauncherPwshProcess',
                'New-LauncherUpdateHandshakePath',
                'Start-LauncherFormalUpdateProcess',
                'Read-LauncherUpdateHandshake',
                'Remove-LauncherUpdateHandshake',
                'Convert-LauncherUpdateChoiceResult',
                'Convert-LauncherUpdateCheckJson',
                'New-LauncherForm'
            )) {
            $helperAst = $launcherAst.Find({
                    param($Node)
                    $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                        $Node.Name -eq $helperName
                }, $true)
            Assert-True ($null -ne $helperAst) "launcher must define $helperName"
            $helperText = $helperAst.Extent.Text
            if ($helperName -eq 'New-LauncherForm') {
                $helperText = $helperText.Replace(
                    '[System.Windows.Forms.MessageBox]::Show(',
                    '$global:I07DialogShow.Invoke('
                )
                $helperText = $helperText.Replace(
                    'try { Open-ProjectFolder -Path $created.Path } catch { }',
                    '$null = $created.Path'
                )
            }
            Invoke-Expression $helperText
        }

        $onClick = [System.Windows.Forms.Control].GetMethod(
            'OnClick',
            [System.Reflection.BindingFlags]'Instance,NonPublic'
        )

        # --- Archive: Yes switches settings A→B ---
        $findNamed = {
            param($Root, [string]$Name)
            $stack = [System.Collections.Generic.Stack[object]]::new()
            $stack.Push($Root)
            while ($stack.Count -gt 0) {
                $c = $stack.Pop()
                if ($c -is [System.Windows.Forms.Control]) {
                    if ([string]$c.Name -eq $Name) { return $c }
                    foreach ($child in @($c.Controls)) { $stack.Push($child) }
                }
            }
            return $null
        }
        $selectVisibleProject = {
            param($List, [string]$ProjectId)
            for ($i = 0; $i -lt $List.Items.Count; $i++) {
                if ([string]$List.Items[$i].Record.ProjectId -eq $ProjectId) {
                    $List.SelectedIndex = $i
                    return $true
                }
            }
            return $false
        }
        $selectVisibleProjectByPath = {
            param($List, [string]$Path)
            $full = [IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
            for ($i = 0; $i -lt $List.Items.Count; $i++) {
                if ([string]$List.Items[$i].Record.Path -and [IO.Path]::GetFullPath([string]$List.Items[$i].Record.Path).TrimEnd('\', '/').Equals($full, [StringComparison]::OrdinalIgnoreCase)) {
                    $List.SelectedIndex = $i
                    return $true
                }
            }
            return $false
        }

        # --- Registration: path-key item becomes ID-key item without losing visible selection ---
        $formRegistration = New-LauncherForm -Root $rootA -SettingsPath $settingsPath
        try {
            $lstRegistration = & $findNamed $formRegistration 'lstProjects'
            Assert-True (& $selectVisibleProjectByPath $lstRegistration $unregisteredPath) 'registration subject must be selected by its pre-registration path'
            Assert-True ($lstRegistration.SelectedIndex -gt 0) 'registration regression subject must not be the first visible row'
            Assert-True ([string]$lstRegistration.SelectedItem.Record.IdentityState -eq 'Unregistered') 'registration subject must start Unregistered'
            $btnRegistration = & $findNamed $formRegistration 'btnRepair'
            Assert-True ($btnRegistration.Text -eq '确认登记') 'unregistered row must expose the confirm registration action'
            $null = $onClick.Invoke($btnRegistration, @([System.EventArgs]::Empty))

            $registeredSelection = $lstRegistration.SelectedItem.Record
            $registeredProjectId = [string]$registeredSelection.ProjectId
            Assert-True (-not [string]::IsNullOrWhiteSpace($registeredProjectId)) 'confirmed registration must produce a stable ProjectId'
            Assert-True ([string]$registeredSelection.IdentityState -eq 'Registered') 'confirmed registration must leave the same visible row Registered'
            Assert-True ([IO.Path]::GetFullPath([string]$registeredSelection.Path).Equals([IO.Path]::GetFullPath($unregisteredPath), [StringComparison]::OrdinalIgnoreCase)) 'confirmed registration must preserve the selected project path'
            $registrationDetails = & $findNamed $formRegistration 'lblDetails'
            Assert-True ($registrationDetails.Text -match '身份：已登记') 'details must refresh to Registered after confirmation'
            Assert-True ($btnRegistration.Text -eq '修复身份' -and -not $btnRegistration.Enabled) 'registered row must no longer expose confirmation'

            $btnRefreshRegistration = & $findNamed $formRegistration 'btnRefresh'
            $null = $onClick.Invoke($btnRefreshRegistration, @([System.EventArgs]::Empty))
            Assert-True ([string]$lstRegistration.SelectedItem.Record.ProjectId -eq $registeredProjectId) 'manual refresh after registration must preserve the new stable ProjectId selection'

            $cmbTemplate = & $findNamed $formRegistration 'cmbType'
            $btnApplyTemplate = & $findNamed $formRegistration 'btnTemplate'
            Assert-True ([string]$cmbTemplate.SelectedItem -eq '不使用模板') 'template selector must default to no template'
            Assert-True (@($cmbTemplate.Items | ForEach-Object { [string]$_ }) -contains $customTemplateName) 'template selector must load custom template directories from the core catalog'
            Assert-True (-not $btnApplyTemplate.Enabled) 'apply template must be disabled while no template is selected'
            # Bypass the normal disabled state to exercise the handler's defensive no-template guard.
            $btnApplyTemplate.Enabled = $true
            $null = $onClick.Invoke($btnApplyTemplate, @([System.EventArgs]::Empty))
            $noTemplateStatus = [string](& $findNamed $formRegistration 'lblStatus').Text
            Assert-True ($noTemplateStatus -eq '请先选择一个具体模板。') 'programmatic no-template apply must be rejected with clear guidance'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $unregisteredPath $templateMarkerName))) 'no-template apply must not call the template core'

            $cmbTemplate.SelectedItem = '代码'
            Assert-True $btnApplyTemplate.Enabled 'choosing a concrete template must immediately enable apply for a mutable Registered project'
            $null = $onClick.Invoke($btnApplyTemplate, @([System.EventArgs]::Empty))
            Assert-True (Test-Path -LiteralPath (Join-Path $unregisteredPath $templateMarkerName) -PathType Leaf) 'choosing a concrete template must preserve real template application'

            $cmbTemplate.SelectedItem = '不使用模板'
            $txtCreateName = & $findNamed $formRegistration 'txtName'
            $btnCreateProject = & $findNamed $formRegistration 'btnCreate'
            $txtCreateName.Text = 'UI 默认无模板'
            $null = $onClick.Invoke($btnCreateProject, @([System.EventArgs]::Empty))
            $createdWithoutTemplate = @(Get-ProjectSystemProjects -SettingsPath $settingsPath -View Active | Where-Object DisplayName -eq 'UI 默认无模板')
            Assert-True ($createdWithoutTemplate.Count -eq 1) 'default no-template creation must still create one project'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $createdWithoutTemplate[0].Path $templateMarkerName))) 'default no-template creation must not apply a template'

            $cmbTemplate.SelectedItem = '代码'
            $txtCreateName.Text = 'UI 代码模板'
            $null = $onClick.Invoke($btnCreateProject, @([System.EventArgs]::Empty))
            $createdWithTemplate = @(Get-ProjectSystemProjects -SettingsPath $settingsPath -View Active | Where-Object DisplayName -eq 'UI 代码模板')
            Assert-True ($createdWithTemplate.Count -eq 1 -and (Test-Path -LiteralPath (Join-Path $createdWithTemplate[0].Path $templateMarkerName) -PathType Leaf)) 'concrete-template creation must keep applying the selected template'

            $cmbTemplate.SelectedItem = $customTemplateName
            $txtCreateName.Text = 'UI 自定义模板'
            $null = $onClick.Invoke($btnCreateProject, @([System.EventArgs]::Empty))
            $createdWithCustomTemplate = @(Get-ProjectSystemProjects -SettingsPath $settingsPath -View Active | Where-Object DisplayName -eq 'UI 自定义模板')
            Assert-True ($createdWithCustomTemplate.Count -eq 1 -and (Test-Path -LiteralPath (Join-Path $createdWithCustomTemplate[0].Path $customTemplateMarkerName) -PathType Leaf)) 'custom template selected in the launcher must apply during creation'

            $lateTemplateName = '稍后新增模板'
            $lateTemplate = Join-Path (Join-Path $rootA '_Templates') $lateTemplateName
            New-Item -ItemType Directory -Path $lateTemplate -Force | Out-Null
            $null = $onClick.Invoke($btnRefreshRegistration, @([System.EventArgs]::Empty))
            Assert-True (@($cmbTemplate.Items | ForEach-Object { [string]$_ }) -contains $lateTemplateName) 'refresh must discover a template directory added while the launcher is open'
            Assert-True ([string]$cmbTemplate.SelectedItem -eq $customTemplateName) 'template refresh must preserve an existing selected template'

            $renamedTemplateName = '已重命名模板'
            Rename-Item -LiteralPath $customTemplate -NewName $renamedTemplateName
            $null = $onClick.Invoke($btnRefreshRegistration, @([System.EventArgs]::Empty))
            $templateNamesAfterRename = @($cmbTemplate.Items | ForEach-Object { [string]$_ })
            Assert-True ($templateNamesAfterRename -contains $renamedTemplateName -and $templateNamesAfterRename -notcontains $customTemplateName) 'refresh must replace a renamed template entry'
            Assert-True ([string]$cmbTemplate.SelectedItem -eq '不使用模板') 'refresh must fall back to no template when the selected template no longer exists'

            Remove-Item -LiteralPath (Join-Path (Join-Path $rootA '_Templates') $renamedTemplateName) -Recurse -Force
            $null = $onClick.Invoke($btnRefreshRegistration, @([System.EventArgs]::Empty))
            Assert-True (@($cmbTemplate.Items | ForEach-Object { [string]$_ }) -notcontains $renamedTemplateName) 'refresh must remove a deleted template entry'
        }
        finally {
            $formRegistration.Dispose()
        }

        $formArchive = New-LauncherForm -Root $rootA -SettingsPath $settingsPath
        try {
            $lstArchive = & $findNamed $formArchive 'lstProjects'
            Assert-True ($null -ne $lstArchive) 'archive form must expose visible project list'
            Assert-True (& $selectVisibleProject $lstArchive ([string]$createdA.ProjectId)) 'archive subject must be selected in the visible project list'
            $btnPin = & $findNamed $formArchive 'btnPin'
            Assert-True ($null -ne $btnPin -and $btnPin.Enabled) 'selected Active Registered project must expose pin toggle'
            $null = $onClick.Invoke($btnPin, @([System.EventArgs]::Empty))
            Assert-True ([string]$lstArchive.SelectedItem.Record.ProjectId -eq [string]$createdA.ProjectId) 'pin refresh must preserve visible selected ProjectId'
            Assert-True ([bool]$lstArchive.SelectedItem.Record.IsPinned) 'pin button must set selected project pinned'
            Assert-True ([string]$btnPin.Text -eq '取消置顶') 'pin button label must switch to cancel pin'
            $null = $onClick.Invoke($btnPin, @([System.EventArgs]::Empty))
            Assert-True ([string]$lstArchive.SelectedItem.Record.ProjectId -eq [string]$createdA.ProjectId) 'unpin refresh must preserve visible selected ProjectId'
            Assert-True (-not [bool]$lstArchive.SelectedItem.Record.IsPinned) 'second pin click must unpin selected project'
            Assert-True ([string]$btnPin.Text -eq '置顶') 'unpin must restore pin button label'
            $btnArchive = $formArchive.Controls | Where-Object { $_.Name -eq 'btnArchive' } | Select-Object -First 1
            $global:I07ArchiveStatus = $formArchive.Controls | Where-Object { $_.Name -eq 'lblStatus' } | Select-Object -First 1
            $global:I07ArchiveButton = $btnArchive
            $global:I07ConfirmHook = {
                param($Text, $Caption, $Buttons, $Icon)
                if ($Buttons -eq [System.Windows.Forms.MessageBoxButtons]::YesNo) {
                    $global:I07DialogText = [string]$Text
                    $global:I07BusyStatusAtConfirm = [string]$global:I07ArchiveStatus.Text
                    $global:I07ArchiveEnabledAtConfirm = [bool]$global:I07ArchiveButton.Enabled
                    [IO.File]::WriteAllBytes($settingsPath, $settingsBytesB)
                    return [System.Windows.Forms.DialogResult]::Yes
                }
                return [System.Windows.Forms.DialogResult]::OK
            }
            $null = $onClick.Invoke($btnArchive, @([System.EventArgs]::Empty))
            $statusArchive = [string]($formArchive.Controls | Where-Object { $_.Name -eq 'lblStatus' } | Select-Object -First 1).Text
            Assert-True ($global:I07DialogText -match [regex]::Escape($projectFolder)) 'archive preview must name the visible selected project'
            Assert-True ($global:I07DialogText -notmatch [regex]::Escape([string]$activeDecoy.PhysicalName)) 'archive preview must not use the hidden first Active project'
            Assert-True ($global:I07BusyStatusAtConfirm -eq '正在准备归档预览，请稍候……') 'archive click must publish preview feedback before opening confirmation'
            Assert-True $global:I07ArchiveEnabledAtConfirm 'archive trigger must be restored before the modal confirmation dialog'
            Assert-True (Test-Path -LiteralPath $projectActivePath) 'archive after settings switch must not move A project'
            Assert-True ((Get-FileHash -LiteralPath $projectMarker -Algorithm SHA256).Hash -eq $projectSha) 'A project marker SHA must be unchanged after blocked archive'
            $yearArchiveA = Join-Path (Join-Path $rootA '90-Archive') '2026'
            $movedUnderA = @(Get-ChildItem -LiteralPath $yearArchiveA -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq $projectFolder })
            Assert-True ($movedUnderA.Count -eq 0) 'archive must not place project under A archive after final gate failure'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path (Join-Path $rootB '10-Active') $projectFolder))) 'archive must not create project under B'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path (Join-Path (Join-Path $rootB '90-Archive') '2026') $projectFolder))) 'archive must not place project under B archive'
            Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($settingsPath)) -eq [Convert]::ToBase64String($settingsBytesB)) 'settings must remain the injected B bytes after blocked archive'
            Assert-True ((Get-FileHash -LiteralPath $extSentinel -Algorithm SHA256).Hash -eq $extSha) 'external sentinel unchanged after archive confirm re-gate'
            Assert-True ($statusArchive -match '失败|取消|不可用|变化|Blocked|根') 'user must see stop reason after archive final gate failure'
        }
        finally {
            $formArchive.Dispose()
            $global:I07ConfirmHook = $null
            $global:I07DialogText = $null
            $global:I07ArchiveStatus = $null
            $global:I07ArchiveButton = $null
            $global:I07BusyStatusAtConfirm = $null
            $global:I07ArchiveEnabledAtConfirm = $null
        }

        # --- Restore: Yes switches settings A→B (same race; Move must not run on stale window root) ---
        $module = Get-Module -Name ProjectSystem -ErrorAction Stop
        & $module {
            param($SettingsPath, $ProjectRoot)
            Write-ProjectSystemSettingsAtomic -SettingsPath $SettingsPath -ProjectRoot $ProjectRoot
        } $settingsPath $rootA
        Assert-True ((Get-ProjectSystemState -SettingsPath $settingsPath).Mode -eq 'Ready') 'restore scenario pre-confirm settings must be Ready on A'
        Assert-True (Test-Path -LiteralPath $archivedPath) 'archived subject must still exist under A before restore confirm'

        $formCancelArchive = New-LauncherForm -Root $rootA -SettingsPath $settingsPath
        try {
            $lstCancelArchive = & $findNamed $formCancelArchive 'lstProjects'
            Assert-True (& $selectVisibleProject $lstCancelArchive ([string]$createdA.ProjectId)) 'cancel archive subject must be selected in the visible list'
            $global:I07ConfirmHook = {
                param($Text, $Caption, $Buttons, $Icon)
                if ($Buttons -eq [System.Windows.Forms.MessageBoxButtons]::YesNo) {
                    return [System.Windows.Forms.DialogResult]::No
                }
                return [System.Windows.Forms.DialogResult]::OK
            }
            $btnCancelArchive = $formCancelArchive.Controls | Where-Object { $_.Name -eq 'btnArchive' } | Select-Object -First 1
            $null = $onClick.Invoke($btnCancelArchive, @([System.EventArgs]::Empty))
            $cancelStatus = [string]($formCancelArchive.Controls | Where-Object { $_.Name -eq 'lblStatus' } | Select-Object -First 1).Text
            Assert-True ($cancelStatus -eq '已取消归档。文件未动。') 'cancel result must replace the temporary busy status'
            Assert-True ($btnCancelArchive.Enabled -and (Test-Path -LiteralPath $projectActivePath)) 'cancel must restore the archive button and leave project files untouched'

            $global:I07ConfirmHook = {
                param($Text, $Caption, $Buttons, $Icon)
                if ($Buttons -eq [System.Windows.Forms.MessageBoxButtons]::YesNo) {
                    return [System.Windows.Forms.DialogResult]::Yes
                }
                return [System.Windows.Forms.DialogResult]::OK
            }
            $null = $onClick.Invoke($btnCancelArchive, @([System.EventArgs]::Empty))
            $successStatus = [string]($formCancelArchive.Controls | Where-Object { $_.Name -eq 'lblStatus' } | Select-Object -First 1).Text
            $successfulArchive = @(Get-ProjectSystemProjects -SettingsPath $settingsPath -View Archive -ArchiveYear 2026 | Where-Object ProjectId -eq $createdA.ProjectId)
            Assert-True ($successfulArchive.Count -eq 1 -and -not (Test-Path -LiteralPath $projectActivePath)) 'confirmed archive must still execute through the existing safe lifecycle path'
            Assert-True ($successStatus -eq 'Lifecycle Archive completed successfully.') 'success result must replace the temporary busy status'
            Assert-True (-not $btnCancelArchive.Enabled) 'archive refresh must leave the archive action disabled for the newly archived selection'
        }
        finally {
            $formCancelArchive.Dispose()
            $global:I07ConfirmHook = $null
        }

        $formRestore = New-LauncherForm -Root $rootA -SettingsPath $settingsPath
        try {
            $lstRestore = & $findNamed $formRestore 'lstProjects'
            Assert-True ($null -ne $lstRestore) 'restore form must expose visible project list'
            Assert-True (& $selectVisibleProject $lstRestore ([string]$archivedSeed.ProjectId)) 'restore subject must be selected in the visible project list'
            $global:I07ConfirmHook = {
                param($Text, $Caption, $Buttons, $Icon)
                if ($Buttons -eq [System.Windows.Forms.MessageBoxButtons]::YesNo) {
                    $global:I07DialogText = [string]$Text
                    [IO.File]::WriteAllBytes($settingsPath, $settingsBytesB)
                    return [System.Windows.Forms.DialogResult]::Yes
                }
                return [System.Windows.Forms.DialogResult]::OK
            }
            $btnRestore = $formRestore.Controls | Where-Object { $_.Name -eq 'btnRestore' } | Select-Object -First 1
            $null = $onClick.Invoke($btnRestore, @([System.EventArgs]::Empty))
            $statusRestore = [string]($formRestore.Controls | Where-Object { $_.Name -eq 'lblStatus' } | Select-Object -First 1).Text
            Assert-True ($global:I07DialogText -match [regex]::Escape([string]$archivedSeed.PhysicalName)) 'restore preview must name the visible selected project'
            Assert-True ($global:I07DialogText -notmatch [regex]::Escape([string]$archiveDecoy.PhysicalName)) 'restore preview must not use the hidden first Archive project'
            Assert-True (Test-Path -LiteralPath $archivedPath) 'restore after settings switch must not move archived project'
            Assert-True ((Get-FileHash -LiteralPath $archivedMarker -Algorithm SHA256).Hash -eq $archivedSha) 'archived marker SHA must be unchanged'
            $leafRestored = Split-Path -Leaf ($archivedRel.Replace('/', '\'))
            Assert-True (-not (Test-Path -LiteralPath (Join-Path (Join-Path $rootB '10-Active') $leafRestored))) 'restore must not place project under B Active'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path (Join-Path $rootA '10-Active') $leafRestored))) 'restore must not place project under A Active after final gate failure'
            Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($settingsPath)) -eq [Convert]::ToBase64String($settingsBytesB)) 'settings must remain injected B bytes after blocked restore'
            Assert-True ((Get-FileHash -LiteralPath $extSentinel -Algorithm SHA256).Hash -eq $extSha) 'external sentinel unchanged after restore confirm re-gate'
            Assert-True ($statusRestore -match '失败|取消|不可用|变化|Blocked|根') 'user must see stop reason after restore final gate failure'
        }
        finally {
            $formRestore.Dispose()
            $global:I07ConfirmHook = $null
            $global:I07DialogText = $null
        }

        # --- Representative: confirm Yes replaces A core dir with Junction; final gate must stop before Move ---
        & $module {
            param($SettingsPath, $ProjectRoot)
            Write-ProjectSystemSettingsAtomic -SettingsPath $SettingsPath -ProjectRoot $ProjectRoot
        } $settingsPath $rootA
        # Recreate ordinary Active if prior steps left projects only (A should still have ordinary four dirs).
        foreach ($n in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            $p = Join-Path $rootA $n
            if (-not (Test-Path -LiteralPath $p)) {
                New-Item -ItemType Directory -Path $p -Force | Out-Null
            }
        }
        # Ensure a distinct active project for this junction race.
        $juncProj = New-ProjectSystemProject -SettingsPath $settingsPath -DisplayName '确认门联接项' -CreatedAt ([datetime]'2026-08-11T00:00:00Z')
        $juncFolder = $juncProj.PhysicalName
        $juncPath = $juncProj.Path
        $juncMarker = Join-Path $juncPath 'junc-marker.txt'
        [IO.File]::WriteAllText($juncMarker, 'CONFIRM-JUNC-BYTES', [Text.UTF8Encoding]::new($false))
        $juncSha = (Get-FileHash -LiteralPath $juncMarker -Algorithm SHA256).Hash
        $formJunc = New-LauncherForm -Root $rootA -SettingsPath $settingsPath
        try {
            $lstJunc = & $findNamed $formJunc 'lstProjects'
            Assert-True (& $selectVisibleProject $lstJunc ([string]$juncProj.ProjectId)) 'junction archive subject must be selected in the visible project list'
            $global:I07ConfirmHook = {
                param($Text, $Caption, $Buttons, $Icon)
                if ($Buttons -eq [System.Windows.Forms.MessageBoxButtons]::YesNo) {
                    $activeDir = Join-Path $rootA '10-Active'
                    $preserve = Join-Path $confirmArea 'junc-active-preserve'
                    if (Test-Path -LiteralPath $preserve) { Remove-Item -LiteralPath $preserve -Recurse -Force }
                    if (Test-Path -LiteralPath $activeDir) {
                        # Move ordinary Active aside (with projects) then plant Junction at the core path.
                        $tmpName = 'active-tmp-' + [guid]::NewGuid().ToString('N')
                        Rename-Item -LiteralPath $activeDir -NewName $tmpName -Force
                        $renamed = Join-Path $rootA $tmpName
                        Move-Item -LiteralPath $renamed -Destination $preserve -Force
                    }
                    New-Item -ItemType Junction -Path $activeDir -Target $external -Force | Out-Null
                    return [System.Windows.Forms.DialogResult]::Yes
                }
                return [System.Windows.Forms.DialogResult]::OK
            }
            $btnArchiveJ = $formJunc.Controls | Where-Object { $_.Name -eq 'btnArchive' } | Select-Object -First 1
            $null = $onClick.Invoke($btnArchiveJ, @([System.EventArgs]::Empty))
            $statusJunc = [string]($formJunc.Controls | Where-Object { $_.Name -eq 'lblStatus' } | Select-Object -First 1).Text
            $preserveRoot = Join-Path $confirmArea 'junc-active-preserve'
            $preservedProj = Join-Path $preserveRoot $juncFolder
            Assert-True (Test-Path -LiteralPath $preservedProj) 'junction race must not delete the preserved active project'
            Assert-True ((Get-FileHash -LiteralPath (Join-Path $preservedProj 'junc-marker.txt') -Algorithm SHA256).Hash -eq $juncSha) 'junction race project bytes unchanged'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path (Join-Path (Join-Path $rootA '90-Archive') '2026') $juncFolder))) 'junction race must not archive under A'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path (Join-Path (Join-Path $rootB '90-Archive') '2026') $juncFolder))) 'junction race must not archive under B'
            Assert-True ((Get-FileHash -LiteralPath $extSentinel -Algorithm SHA256).Hash -eq $extSha) 'external sentinel unchanged after junction confirm race'
            Assert-True ($statusJunc -match '失败|不可用|布局|reparse|联接|Blocked|根|变化') 'user must see stop reason after junction final gate failure'
            $activeAfter = Get-Item -LiteralPath (Join-Path $rootA '10-Active') -Force
            Assert-True (($activeAfter.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) 'A Active remains Junction after blocked archive'
        }
        finally {
            $formJunc.Dispose()
            $global:I07ConfirmHook = $null
        }

        Write-Check -Name 'archive and restore re-gate after confirm before Move without relocating projects' -Ok $true
    }
    catch {
        Write-Check -Name 'archive and restore re-gate after confirm before Move without relocating projects' -Ok $false -Detail $_.Exception.Message
    }

    try {
        # Blocked (future schema) + valid ProgramRoot config.json: no legacy import path, zero writes.
        $blockedLegacyArea = Join-Path $testRoot 'v1-blocked-no-legacy'
        $blockedProgram = Join-Path $blockedLegacyArea 'program'
        $blockedCandidateRoot = Join-Path $blockedLegacyArea 'legacy-candidate-root'
        $blockedSettings = Join-Path $blockedLegacyArea 'state\settings.json'
        New-Item -ItemType Directory -Path $blockedProgram, $blockedCandidateRoot, (Split-Path $blockedSettings) -Force | Out-Null
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $blockedProgram 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $ProgramRoot 'src') -Destination (Join-Path $blockedProgram 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $blockedProgram 'ProjectLauncher.ps1') -Force
        foreach ($n in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $blockedCandidateRoot $n) -Force | Out-Null
        }
        $candFile = Join-Path $blockedCandidateRoot '10-Active\cand-work.txt'
        New-Item -ItemType Directory -Path (Split-Path $candFile) -Force | Out-Null
        [IO.File]::WriteAllText($candFile, 'BLOCKED-LEGACY-CANDIDATE', [Text.UTF8Encoding]::new($false))
        $candManifestBefore = @(Get-ChildItem -LiteralPath $blockedCandidateRoot -File -Recurse -Force | Sort-Object FullName | ForEach-Object {
                '{0}|{1}' -f $_.FullName, (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
            })
        $blockedConfig = Join-Path $blockedProgram 'config.json'
        $blockedConfigJson = (@{ ProjectsRoot = $blockedCandidateRoot } | ConvertTo-Json -Compress)
        [IO.File]::WriteAllText($blockedConfig, $blockedConfigJson, [Text.UTF8Encoding]::new($false))
        $blockedConfigBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes($blockedConfig))
        $futureJson = '{"schemaVersion":2,"projectRoot":"' + $blockedCandidateRoot.Replace('\', '/') + '","configuredAt":"2026-08-09T00:00:00.0000000Z"}'
        [IO.File]::WriteAllText($blockedSettings, $futureJson, [Text.UTF8Encoding]::new($false))
        $blockedSettingsBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes($blockedSettings))

        $blockedState = Get-ProjectSystemState -SettingsPath $blockedSettings
        Assert-True ($blockedState.Mode -eq 'Blocked') 'future-schema settings must be Blocked before launcher'

        $blockedOut = & pwsh -NoProfile -File (Join-Path $blockedProgram 'ProjectLauncher.ps1') -SelfTest -ProgramRoot $blockedProgram -SettingsPath $blockedSettings 2>&1 | Out-String
        $blockedCode = $LASTEXITCODE
        Assert-True ($blockedCode -eq 0) "Blocked SelfTest must succeed without import: $($blockedOut.Trim())"
        Assert-True ($blockedOut -match 'STATE_MODE=Blocked') 'SelfTest must remain Blocked with future-schema settings'
        Assert-True ($blockedOut -match 'BLOCKED_DIAGNOSTIC_ROUTE_OK=1') 'Blocked must keep diagnostic route'
        Assert-True ($blockedOut -notmatch 'LEGACY_CANDIDATE_SHOWN=1') 'Blocked SelfTest must not mark legacy candidate shown'
        Assert-True ($blockedOut -notmatch 'LEGACY_CANDIDATE=') 'Blocked SelfTest must not emit legacy candidate path'
        Assert-True ($blockedOut -notmatch 'LEGACY_UNCONFIRMED_ZERO_WRITE=1') 'Blocked must not use FirstRun legacy zero-write marker'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($blockedSettings)) -eq $blockedSettingsBytes) 'Blocked SelfTest must not rewrite settings bytes'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($blockedConfig)) -eq $blockedConfigBytes) 'Blocked SelfTest must not rewrite config.json bytes'
        $candManifestAfterSelf = @(Get-ChildItem -LiteralPath $blockedCandidateRoot -File -Recurse -Force | Sort-Object FullName | ForEach-Object {
                '{0}|{1}' -f $_.FullName, (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
            })
        Assert-True (($candManifestAfterSelf -join "`n") -eq ($candManifestBefore -join "`n")) 'Blocked SelfTest must not alter candidate root ordinary-file SHA256 manifest'

        # Actual gate form from production: even if a legacy candidate object is supplied, Blocked must not import.
        $gateLauncherSource = Get-Content -LiteralPath $launcherPath -Raw -Encoding UTF8
        $gateTokens = $null
        $gateErrors = $null
        $gateAst = [System.Management.Automation.Language.Parser]::ParseInput(
            $gateLauncherSource,
            [ref]$gateTokens,
            [ref]$gateErrors
        )
        if ($gateErrors.Count -gt 0) {
            throw "gate form parse: $($gateErrors[0].Message)"
        }
        foreach ($gateHelper in @('Get-LauncherStateProblemSummary', 'Get-LauncherLegacyConfigCandidate', 'New-LauncherStateGateForm')) {
            $gAst = $gateAst.Find({
                    param($Node)
                    $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                        $Node.Name -eq $gateHelper
                }, $true)
            Assert-True ($null -ne $gAst) "launcher must define $gateHelper"
            Invoke-Expression $gAst.Extent.Text
        }
        $ProgramRoot = $blockedProgram
        $legacyProbe = Get-LauncherLegacyConfigCandidate -ProgramRoot $blockedProgram
        Assert-True ($null -ne $legacyProbe -and -not [string]::IsNullOrWhiteSpace([string]$legacyProbe.Candidate)) 'fixture config.json must yield a legacy candidate when probed directly'

        # Mirror current SelfTest/normal non-Ready path: pass probed candidate into the gate form.
        $formBlocked = New-LauncherStateGateForm -State $blockedState -SettingsPath $blockedSettings -LegacyCandidateInfo $legacyProbe
        try {
            $importBtn = $formBlocked.Controls | Where-Object { $_.Name -eq 'btnImportLegacy' } | Select-Object -First 1
            $routeBtn = $formBlocked.Controls | Where-Object { $_.Name -eq 'btnSetupRoute' } | Select-Object -First 1
            $buttons = @($formBlocked.Controls | Where-Object { $_ -is [System.Windows.Forms.Button] })
            Assert-True ($null -eq $importBtn) 'Blocked gate form must not show legacy import button'
            Assert-True ($buttons.Count -eq 1) 'Blocked gate form must expose only the diagnostic/repair route button'
            Assert-True ($null -ne $routeBtn) 'Blocked gate form must show diagnostic/setup route'
            Assert-True ($routeBtn.Text -match '修复|诊断') 'Blocked route must be diagnostic/repair'
            $diag = $formBlocked.Controls | Where-Object { $_.Name -eq 'lblStateDiagnostic' } | Select-Object -First 1
            Assert-True ($null -ne $diag) 'Blocked form must show diagnostics'
            Assert-True ($diag.Text -notmatch '确认导入|旧版 config|ProjectsRoot 候选|不会自动选用') 'Blocked diagnostic must not present legacy import copy'
            Assert-True ($diag.Text -match '诊断|设置|schema|schemaVersion|版本|无效|修复') 'Blocked diagnostic must keep the existing repair narrative'
        }
        finally {
            $formBlocked.Dispose()
        }

        Assert-True ($blockedOut -match 'GUI_LOAD_OK=1') 'Blocked SelfTest must load gate UI'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($blockedSettings)) -eq $blockedSettingsBytes) 'post-form settings bytes unchanged'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($blockedConfig)) -eq $blockedConfigBytes) 'post-form config bytes unchanged'
        $candManifestFinal = @(Get-ChildItem -LiteralPath $blockedCandidateRoot -File -Recurse -Force | Sort-Object FullName | ForEach-Object {
                '{0}|{1}' -f $_.FullName, (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
            })
        Assert-True (($candManifestFinal -join "`n") -eq ($candManifestBefore -join "`n")) 'candidate root SHA256 manifest must remain unchanged through Blocked isolation'
        Write-Check -Name 'Blocked isolates legacy import and never overwrites settings' -Ok $true
    }
    catch {
        Write-Check -Name 'Blocked isolates legacy import and never overwrites settings' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 0g. V1 identity classification (Active) ----------
    Write-Host '--- 0g. V1 identity classification ---'
    try {
        $identityArea = Join-Path $testRoot 'v1-identity-classify'
        $identityRoot = Join-Path $identityArea 'projects'
        $identitySettings = Join-Path $identityArea 'state\settings.json'
        $identityExternal = Join-Path $identityArea 'external-reparse-target'
        New-Item -ItemType Directory -Path $identityRoot, $identityExternal, (Split-Path $identitySettings) -Force | Out-Null
        $idReady = Initialize-ProjectSystemSettings -ProjectRoot $identityRoot -SettingsPath $identitySettings
        Assert-True ($idReady.Mode -eq 'Ready') 'identity classification requires Ready V1 settings'
        $active = Join-Path $identityRoot '10-Active'
        $utf8 = [Text.UTF8Encoding]::new($false)

        function Write-IdentityFixtureJson {
            param([string]$Dir, [string]$Json)
            New-Item -ItemType Directory -Path $Dir -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $Dir 'ProjectSystem.json'), $Json, $utf8)
        }

        $guidValid = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        $guidDup = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
        $validDir = Join-Path $active '2026-08-Catalog Alpha'
        Write-IdentityFixtureJson -Dir $validDir -Json (@{
                schemaVersion = 1
                projectId     = $guidValid
                displayName   = 'Catalog Alpha'
                createdAt     = '2026-08-11T00:00:00.0000000Z'
            } | ConvertTo-Json -Compress)
        $validBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $validDir 'ProjectSystem.json')))

        $missingDir = Join-Path $active '2026-08-Missing Id'
        New-Item -ItemType Directory -Path $missingDir -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $missingDir 'notes.txt'), 'no-identity', $utf8)

        $malformedDir = Join-Path $active '2026-08-Bad Json'
        Write-IdentityFixtureJson -Dir $malformedDir -Json '{not-json'
        $malformedBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $malformedDir 'ProjectSystem.json')))

        $futureDir = Join-Path $active '2026-08-Future Schema'
        Write-IdentityFixtureJson -Dir $futureDir -Json (@{
                schemaVersion = 2
                projectId     = 'cccccccc-cccc-cccc-cccc-cccccccccccc'
                displayName   = 'Future Schema'
                createdAt     = '2026-08-11T00:00:00.0000000Z'
            } | ConvertTo-Json -Compress)
        $futureBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $futureDir 'ProjectSystem.json')))

        $mismatchDir = Join-Path $active '2026-08-Name Mismatch'
        Write-IdentityFixtureJson -Dir $mismatchDir -Json (@{
                schemaVersion = 1
                projectId     = 'dddddddd-dddd-dddd-dddd-dddddddddddd'
                displayName   = 'Other Name'
                createdAt     = '2026-08-11T00:00:00.0000000Z'
            } | ConvertTo-Json -Compress)
        $mismatchBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $mismatchDir 'ProjectSystem.json')))

        $reparseDir = Join-Path $active '2026-08-Reparse Project'
        New-Item -ItemType Junction -Path $reparseDir -Target $identityExternal -Force | Out-Null

        $dupA = Join-Path $active '2026-08-Dup A'
        $dupB = Join-Path $active '2026-08-Dup B'
        $dupJson = (@{
                schemaVersion = 1
                projectId     = $guidDup
                displayName   = 'Dup A'
                createdAt     = '2026-08-11T00:00:00.0000000Z'
            } | ConvertTo-Json -Compress)
        Write-IdentityFixtureJson -Dir $dupA -Json $dupJson
        Write-IdentityFixtureJson -Dir $dupB -Json ((@{
                    schemaVersion = 1
                    projectId     = $guidDup
                    displayName   = 'Dup B'
                    createdAt     = '2026-08-11T01:00:00.0000000Z'
                } | ConvertTo-Json -Compress))
        $dupABytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $dupA 'ProjectSystem.json')))
        $dupBBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $dupB 'ProjectSystem.json')))

        $export = Get-Command -Name Get-ProjectSystemProjects -Module ProjectSystem -ErrorAction SilentlyContinue
        Assert-True ($null -ne $export) 'Get-ProjectSystemProjects must be exported'

        $records = @(Get-ProjectSystemProjects -SettingsPath $identitySettings -View Active)
        Assert-True ($records.Count -ge 7) 'Active classification must return all direct Active project folders'

        $expectedFields = @('ProjectId', 'DisplayName', 'PhysicalName', 'CreatedAt', 'Status', 'ArchiveYear', 'Path', 'IdentityState', 'IsMutable', 'Warnings', 'IsPinned', 'LastOpenedAt')
        foreach ($rec in $records) {
            $fields = @($rec.PSObject.Properties.Name)
            Assert-True (($fields -join '|') -eq ($expectedFields -join '|')) 'ProjectRecord field contract changed'
            Assert-True ($rec.Warnings -is [System.Array]) 'Warnings must always be string[]'
            Assert-True ($rec.Status -eq 'Active') 'Active view records must have Status Active'
            Assert-True ($null -eq $rec.ArchiveYear) 'Active records must have null ArchiveYear'
        }

        $valid = $records | Where-Object { $_.PhysicalName -eq '2026-08-Catalog Alpha' } | Select-Object -First 1
        Assert-True ($null -ne $valid) 'valid identity fixture missing from catalog'
        Assert-True ($valid.IdentityState -eq 'Registered' -and $valid.IsMutable) 'valid identity must be mutable Registered'
        Assert-True ($valid.ProjectId -eq $guidValid) 'valid projectId must be lowercase GUID string'
        Assert-True ($valid.DisplayName -eq 'Catalog Alpha') 'valid displayName must match identity'
        Assert-True ($valid.CreatedAt -is [datetime]) 'Registered CreatedAt must be DateTime'
        Assert-True ($valid.Path -eq [IO.Path]::GetFullPath($validDir)) 'valid Path must be full project path'
        Assert-True (-not $valid.IsPinned -and $null -eq $valid.LastOpenedAt) 'classification alone must not invent preferences'

        $missing = $records | Where-Object { $_.PhysicalName -eq '2026-08-Missing Id' } | Select-Object -First 1
        Assert-True ($missing.IdentityState -eq 'Unregistered' -and -not $missing.IsMutable) 'missing identity must be immutable Unregistered'
        Assert-True ($null -eq $missing.ProjectId) 'Unregistered ProjectId must be null'
        Assert-True ((@($missing.Warnings) -join ' ') -match 'identity|登记|Unregistered|missing|未') 'Unregistered must warn'

        $malformed = $records | Where-Object { $_.PhysicalName -eq '2026-08-Bad Json' } | Select-Object -First 1
        Assert-True ($malformed.IdentityState -eq 'Damaged' -and -not $malformed.IsMutable) 'malformed JSON must be Damaged'
        Assert-True ((@($malformed.Warnings) -join ' ') -match 'JSON|Damaged|损坏|parse') 'Damaged must mention parse/JSON'

        $future = $records | Where-Object { $_.PhysicalName -eq '2026-08-Future Schema' } | Select-Object -First 1
        Assert-True ($future.IdentityState -eq 'FutureSchema' -and -not $future.IsMutable) 'schemaVersion 2 must be FutureSchema'
        Assert-True ((@($future.Warnings) -join ' ') -match 'schema|version|未来') 'FutureSchema must warn about schema'

        $mismatch = $records | Where-Object { $_.PhysicalName -eq '2026-08-Name Mismatch' } | Select-Object -First 1
        Assert-True ($mismatch.IdentityState -eq 'NameMismatch' -and -not $mismatch.IsMutable) 'display/physical mismatch must be NameMismatch'
        Assert-True ((@($mismatch.Warnings) -join ' ') -match 'name|Name|名称|mismatch|不一致') 'NameMismatch must warn'

        $reparse = $records | Where-Object { $_.PhysicalName -eq '2026-08-Reparse Project' } | Select-Object -First 1
        Assert-True ($reparse.IdentityState -eq 'ReparsePoint' -and -not $reparse.IsMutable) 'junction project must be ReparsePoint'
        Assert-True ((@($reparse.Warnings) -join ' ') -match 'reparse|Junction|联接|重解析') 'ReparsePoint must warn'

        $dups = @($records | Where-Object { $_.PhysicalName -in @('2026-08-Dup A', '2026-08-Dup B') })
        Assert-True ($dups.Count -eq 2) 'both duplicate-ID projects must appear'
        foreach ($d in $dups) {
            Assert-True ($d.IdentityState -eq 'DuplicateId' -and -not $d.IsMutable) 'duplicate IDs must be immutable DuplicateId'
            Assert-True ($d.ProjectId -eq $guidDup) 'duplicate records keep their projectId'
            Assert-True ((@($d.Warnings) -join ' ') -match 'duplicate|重复|Duplicate') 'DuplicateId must warn'
        }

        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $validDir 'ProjectSystem.json'))) -eq $validBytes) 'classification must not rewrite valid identity bytes'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $malformedDir 'ProjectSystem.json'))) -eq $malformedBytes) 'classification must not rewrite malformed identity bytes'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $futureDir 'ProjectSystem.json'))) -eq $futureBytes) 'classification must not rewrite future-schema bytes'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $mismatchDir 'ProjectSystem.json'))) -eq $mismatchBytes) 'classification must not rewrite mismatch identity bytes'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $dupA 'ProjectSystem.json'))) -eq $dupABytes) 'classification must not rewrite dup A identity bytes'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $dupB 'ProjectSystem.json'))) -eq $dupBBytes) 'classification must not rewrite dup B identity bytes'

        Write-Check -Name 'V1 identity classification returns exact states and immutable contract' -Ok $true
    }
    catch {
        Write-Check -Name 'V1 identity classification returns exact states and immutable contract' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 0h. V1 atomic project creation ----------
    Write-Host '--- 0h. V1 atomic project creation ---'
    try {
        $createArea = Join-Path $testRoot 'v1-atomic-create'
        $createRoot = Join-Path $createArea 'projects'
        $createSettings = Join-Path $createArea 'state\settings.json'
        New-Item -ItemType Directory -Path $createRoot, (Split-Path $createSettings) -Force | Out-Null
        $createReady = Initialize-ProjectSystemSettings -ProjectRoot $createRoot -SettingsPath $createSettings
        Assert-True ($createReady.Mode -eq 'Ready') 'atomic create requires Ready settings'
        $createActive = Join-Path $createRoot '10-Active'

        $createExport = Get-Command -Name New-ProjectSystemProject -Module ProjectSystem -ErrorAction SilentlyContinue
        Assert-True ($null -ne $createExport) 'New-ProjectSystemProject must be exported'

        $created = New-ProjectSystemProject -SettingsPath $createSettings -DisplayName 'Research Note' -CreatedAt ([datetime]'2026-08-11T00:00:00Z')
        Assert-True ($created.IdentityState -eq 'Registered' -and $created.IsMutable) 'created project must be mutable Registered'
        Assert-True ($created.PhysicalName -eq '2026-08-Research Note') 'physical name must be yyyy-MM-DisplayName'
        Assert-True ($created.DisplayName -eq 'Research Note') 'display name must match input'
        Assert-True ($created.Status -eq 'Active') 'created project must be Active'
        Assert-True ($created.Path -eq (Join-Path $createActive '2026-08-Research Note')) 'created path under Active'
        Assert-True ($null -ne $created.ProjectId -and $created.ProjectId -match '^[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}$') 'projectId must be lowercase GUID'
        $children = @(Get-ChildItem -LiteralPath $created.Path -Force | Select-Object -ExpandProperty Name)
        Assert-True (($children | Sort-Object) -join '|' -eq 'About This Project.md|ProjectSystem.json') 'quick create must create exactly two files'
        $idObj = Get-Content -LiteralPath (Join-Path $created.Path 'ProjectSystem.json') -Raw -Encoding utf8 | ConvertFrom-Json
        $idFields = @($idObj.PSObject.Properties.Name | Sort-Object)
        Assert-True (($idFields -join '|') -eq 'createdAt|displayName|projectId|schemaVersion') 'identity must have exactly four fields'
        Assert-True ([int]$idObj.schemaVersion -eq 1) 'schemaVersion must be 1'
        Assert-True ([string]$idObj.projectId -eq $created.ProjectId) 'identity projectId must match record'
        Assert-True ([string]$idObj.displayName -eq 'Research Note') 'identity displayName must match'
        $about = Get-Content -LiteralPath (Join-Path $created.Path 'About This Project.md') -Raw
        Assert-True ($about -match '(?m)^# Why this project exists$' -and $about -match '(?m)^# Idea source$' -and $about -match '(?m)^# First thing to try$') 'About headings missing'
        $stagingLeft = @(Get-ChildItem -LiteralPath $createActive -Force | Where-Object { $_.Name -like '.projectsystem-create-*' })
        Assert-True ($stagingLeft.Count -eq 0) 'successful create must leave no staging siblings'

        $dupThrew = $false
        try {
            New-ProjectSystemProject -SettingsPath $createSettings -DisplayName 'Research Note' -CreatedAt ([datetime]'2026-08-11T00:00:00Z') | Out-Null
        }
        catch {
            $dupThrew = $true
        }
        Assert-True $dupThrew 'duplicate final physical name must reject'
        Assert-True (Test-Path -LiteralPath $created.Path) 'collision must preserve existing project'

        $emptyThrew = $false
        try {
            New-ProjectSystemProject -SettingsPath $createSettings -DisplayName '   ' -CreatedAt ([datetime]'2026-08-11T00:00:00Z') | Out-Null
        }
        catch {
            $emptyThrew = $true
        }
        Assert-True $emptyThrew 'empty display name must reject'

        $longName = 'x' * 81
        $longThrew = $false
        try {
            New-ProjectSystemProject -SettingsPath $createSettings -DisplayName $longName -CreatedAt ([datetime]'2026-08-11T00:00:00Z') | Out-Null
        }
        catch {
            $longThrew = $true
        }
        Assert-True $longThrew '81-character display name must reject'

        # Collision marker preservation
        $collisionDir = Join-Path $createActive '2026-08-Collision Keep'
        New-Item -ItemType Directory -Path $collisionDir -Force | Out-Null
        $collisionMarker = Join-Path $collisionDir 'keep-me.txt'
        [IO.File]::WriteAllText($collisionMarker, 'COLLISION-MARKER', [Text.UTF8Encoding]::new($false))
        $collisionSha = (Get-FileHash -LiteralPath $collisionMarker -Algorithm SHA256).Hash
        $colThrew = $false
        try {
            New-ProjectSystemProject -SettingsPath $createSettings -DisplayName 'Collision Keep' -CreatedAt ([datetime]'2026-08-11T00:00:00Z') | Out-Null
        }
        catch {
            $colThrew = $true
        }
        Assert-True $colThrew 'final collision must reject without overwrite'
        Assert-True ((Get-FileHash -LiteralPath $collisionMarker -Algorithm SHA256).Hash -eq $collisionSha) 'collision marker bytes must be unchanged'

        # Injected private About-writer failure via module override: no final dir, no owned staging residue.
        $module = Get-Module -Name ProjectSystem -ErrorAction Stop
        $aboutCmd = & $module { Get-Command -Name Write-ProjectSystemAbout -CommandType Function -ErrorAction SilentlyContinue }
        Assert-True ($null -ne $aboutCmd) 'Write-ProjectSystemAbout must exist for fault injection'
        $faultMsg = 'INJECTED_ABOUT_WRITE_FAILURE'
        & $module {
            param($Msg)
            $script:ProjectSystemAboutWriterOverride = {
                param([string]$ProjectPath)
                throw $Msg
            }.GetNewClosure()
        } $faultMsg

        $faultThrew = $false
        $faultError = ''
        try {
            New-ProjectSystemProject -SettingsPath $createSettings -DisplayName 'Fault Inject' -CreatedAt ([datetime]'2026-08-11T00:00:00Z') | Out-Null
        }
        catch {
            $faultThrew = $true
            $faultError = $_.Exception.Message
        }
        finally {
            & $module { $script:ProjectSystemAboutWriterOverride = $null }
        }
        Assert-True $faultThrew 'injected About writer failure must surface'
        Assert-True ($faultError -match [regex]::Escape($faultMsg)) 'injected failure message must appear'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $createActive '2026-08-Fault Inject'))) 'fault inject must leave no final directory'
        $stagingAfterFault = @(Get-ChildItem -LiteralPath $createActive -Force | Where-Object { $_.Name -like '.projectsystem-create-*' })
        Assert-True ($stagingAfterFault.Count -eq 0) 'fault inject must leave no owned staging residue'
        Assert-True ((Get-FileHash -LiteralPath $collisionMarker -Algorithm SHA256).Hash -eq $collisionSha) 'fault inject must not touch unrelated collision marker'

        $afterRestore = New-ProjectSystemProject -SettingsPath $createSettings -DisplayName 'After Restore' -CreatedAt ([datetime]'2026-08-11T00:00:00Z')
        Assert-True ($afterRestore.IdentityState -eq 'Registered') 'create must work after clearing About writer override'
        Assert-True (Test-Path -LiteralPath $afterRestore.Path) 'post-restore create must exist'

        Write-Check -Name 'V1 atomic project creation is complete or absent with no staging residue' -Ok $true
    }
    catch {
        Write-Check -Name 'V1 atomic project creation is complete or absent with no staging residue' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 0i. V1 bounded catalog, search, registration ----------
    Write-Host '--- 0i. V1 bounded catalog, search, registration ---'
    try {
        $catalogArea = Join-Path $testRoot 'v1-bounded-catalog'
        $catalogRoot = Join-Path $catalogArea 'projects'
        $catalogSettings = Join-Path $catalogArea 'state\settings.json'
        New-Item -ItemType Directory -Path $catalogRoot, (Split-Path $catalogSettings) -Force | Out-Null
        $catReady = Initialize-ProjectSystemSettings -ProjectRoot $catalogRoot -SettingsPath $catalogSettings
        Assert-True ($catReady.Mode -eq 'Ready') 'catalog fixtures require Ready settings'
        $catActive = Join-Path $catalogRoot '10-Active'
        $catArchive = Join-Path $catalogRoot '90-Archive'
        $utf8 = [Text.UTF8Encoding]::new($false)

        function Write-CatIdentity {
            param($Dir, $Id, $Display, $Created)
            New-Item -ItemType Directory -Path $Dir -Force | Out-Null
            $json = [ordered]@{
                schemaVersion = 1
                projectId     = $Id
                displayName   = $Display
                createdAt     = $Created
            } | ConvertTo-Json -Compress
            [IO.File]::WriteAllText((Join-Path $Dir 'ProjectSystem.json'), $json, $utf8)
        }

        # Shuffled Active fixtures for search ranking on 'alpha'
        Write-CatIdentity -Dir (Join-Path $catActive '2026-08-Zeta alpha') -Id '11111111-1111-1111-1111-111111111101' -Display 'Zeta alpha' -Created '2026-08-01T00:00:00.0000000Z'
        Write-CatIdentity -Dir (Join-Path $catActive '2026-08-Alpha Draft') -Id '11111111-1111-1111-1111-111111111102' -Display 'Alpha Draft' -Created '2026-08-02T00:00:00.0000000Z'
        Write-CatIdentity -Dir (Join-Path $catActive '2026-08-alpha') -Id '11111111-1111-1111-1111-111111111103' -Display 'alpha' -Created '2026-08-03T00:00:00.0000000Z'
        Write-CatIdentity -Dir (Join-Path $catActive '2026-08-Other') -Id '11111111-1111-1111-1111-111111111104' -Display 'Other' -Created '2026-08-04T00:00:00.0000000Z'

        # Nested non-seam folder must never appear
        $nestedNoise = Join-Path $catActive '2026-08-Other\nested-should-not-appear'
        New-Item -ItemType Directory -Path $nestedNoise -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $nestedNoise 'secret.txt'), 'nope', $utf8)

        # Archive years
        $arch2025 = Join-Path $catArchive '2025'
        $arch2026 = Join-Path $catArchive '2026'
        New-Item -ItemType Directory -Path $arch2025, $arch2026 -Force | Out-Null
        Write-CatIdentity -Dir (Join-Path $arch2025 '2025-01-Old Year') -Id '11111111-1111-1111-1111-111111111201' -Display 'Old Year' -Created '2025-01-01T00:00:00.0000000Z'
        Write-CatIdentity -Dir (Join-Path $arch2026 '2026-08-Archived alpha') -Id '11111111-1111-1111-1111-111111111202' -Display 'Archived alpha' -Created '2026-08-05T00:00:00.0000000Z'

        # Desktop archive container seam
        $deskContainer = Join-Path $arch2026 '桌面归档-2026-08-08'
        New-Item -ItemType Directory -Path $deskContainer -Force | Out-Null
        Write-CatIdentity -Dir (Join-Path $deskContainer '2026-08-Desktop Saved') -Id '11111111-1111-1111-1111-111111111203' -Display 'Desktop Saved' -Created '2026-08-08T00:00:00.0000000Z'

        # Nested under non-container archive path must not appear
        $badNested = Join-Path $arch2026 '2026-08-Archived alpha\deep-nested'
        New-Item -ItemType Directory -Path $badNested -Force | Out-Null

        $previewExport = Get-Command -Name Get-ProjectSystemRegistrationPreview -Module ProjectSystem -ErrorAction SilentlyContinue
        $regExport = Get-Command -Name Invoke-ProjectSystemRegistration -Module ProjectSystem -ErrorAction SilentlyContinue
        Assert-True ($null -ne $previewExport -and $null -ne $regExport) 'registration commands must be exported'

        $activeOnly = @(Get-ProjectSystemProjects -SettingsPath $catalogSettings -View Active)
        Assert-True (@($activeOnly | Where-Object Status -ne 'Active').Count -eq 0) 'Active view must only return Active'
        Assert-True (@($activeOnly | Where-Object { $_.PhysicalName -eq 'nested-should-not-appear' }).Count -eq 0) 'nested non-seam Active path must not appear'
        Assert-True (@($activeOnly | Where-Object { $_.DisplayName -eq 'Archived alpha' }).Count -eq 0) 'Active view must exclude archive projects'

        $archiveOnly = @(Get-ProjectSystemProjects -SettingsPath $catalogSettings -View Archive)
        Assert-True (@($archiveOnly | Where-Object Status -ne 'Archive').Count -eq 0) 'Archive view must only return Archive'
        Assert-True (@($archiveOnly | Where-Object { $_.DisplayName -eq 'Archived alpha' -and $_.ArchiveYear -eq 2026 }).Count -eq 1) 'archive year project must appear with year'
        Assert-True (@($archiveOnly | Where-Object { $_.DisplayName -eq 'Desktop Saved' -and $_.ArchiveYear -eq 2026 }).Count -eq 1) 'desktop archive container child must appear'
        Assert-True (@($archiveOnly | Where-Object { $_.PhysicalName -eq 'deep-nested' }).Count -eq 0) 'nested under archive project must not appear'

        $year2025 = @(Get-ProjectSystemProjects -SettingsPath $catalogSettings -View Archive -ArchiveYear 2025)
        Assert-True (@($year2025).Count -eq 1 -and $year2025[0].DisplayName -eq 'Old Year') 'ArchiveYear filter must isolate year folders'

        $all = @(Get-ProjectSystemProjects -SettingsPath $catalogSettings -View All)
        Assert-True (@($all).Count -ge 7) 'All view must include Active and Archive seams'
        Assert-True (@($all | Where-Object { $_.Path -eq [IO.Path]::GetFullPath($nestedNoise) }).Count -eq 0) 'nested noise path must never appear in All'

        $names = @(Get-ProjectSystemProjects -SettingsPath $catalogSettings -View All -Query 'alpha' | ForEach-Object DisplayName)
        $expected = @('alpha', 'Alpha Draft', 'Zeta alpha', 'Archived alpha')
        Assert-True (($names -join '|') -eq ($expected -join '|')) 'search ranking changed'

        # Registration: unregistered ordinary folder
        $unregDir = Join-Path $catActive '2026-08-Unregistered Work'
        New-Item -ItemType Directory -Path $unregDir -Force | Out-Null
        $unregExtra = Join-Path $unregDir 'notes.txt'
        [IO.File]::WriteAllText($unregExtra, 'keep-me', $utf8)
        $manifestBefore = @(Get-ChildItem -LiteralPath $unregDir -File -Recurse -Force | Sort-Object FullName | ForEach-Object {
                '{0}|{1}' -f $_.FullName, (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
            })

        $fixedId = [guid]'22222222-2222-2222-2222-222222222222'
        $fixedCreated = [datetime]'2026-08-11T12:00:00Z'
        $preview = Get-ProjectSystemRegistrationPreview -Path $unregDir -SettingsPath $catalogSettings -CreatedAt $fixedCreated -ProjectId $fixedId
        Assert-True $preview.Ok 'preview of ordinary unregistered folder must succeed'
        Assert-True ($preview.DisplayName -eq 'Unregistered Work') 'preview display from physical yyyy-MM- prefix'
        Assert-True ($preview.ProposedProjectId -eq $fixedId.ToString('D').ToLowerInvariant()) 'preview must honor proposed ProjectId'
        $filesToCreate = @($preview.FilesToCreate)
        Assert-True ($filesToCreate.Count -eq 1) 'preview files to create is identity only'
        $manifestAfterPreview = @(Get-ChildItem -LiteralPath $unregDir -File -Recurse -Force | Sort-Object FullName | ForEach-Object {
                '{0}|{1}' -f $_.FullName, (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
            })
        Assert-True (($manifestAfterPreview -join "`n") -eq ($manifestBefore -join "`n")) 'preview must be zero-write'

        $noConfirmThrew = $false
        try {
            Invoke-ProjectSystemRegistration -Path $unregDir -SettingsPath $catalogSettings -ProjectId $fixedId -CreatedAt $fixedCreated | Out-Null
        }
        catch {
            $noConfirmThrew = $true
        }
        Assert-True $noConfirmThrew 'registration without -Confirmed must reject'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $unregDir 'ProjectSystem.json'))) 'unconfirmed registration must not write identity'

        $registered = Invoke-ProjectSystemRegistration -Path $unregDir -SettingsPath $catalogSettings -ProjectId $fixedId -CreatedAt $fixedCreated -Confirmed
        Assert-True ($registered.IdentityState -eq 'Registered' -and $registered.IsMutable) 'confirmed registration must return Registered'
        Assert-True ($registered.ProjectId -eq $fixedId.ToString('D').ToLowerInvariant()) 'registered ProjectId must match confirmed value'
        Assert-True (Test-Path -LiteralPath (Join-Path $unregDir 'ProjectSystem.json') -PathType Leaf) 'registration creates ProjectSystem.json'
        $manifestAfterReg = @(Get-ChildItem -LiteralPath $unregDir -File -Recurse -Force | Where-Object { $_.Name -ne 'ProjectSystem.json' } | Sort-Object FullName | ForEach-Object {
                '{0}|{1}' -f $_.FullName, (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
            })
        Assert-True (($manifestAfterReg -join "`n") -eq ($manifestBefore -join "`n")) 'registration must preserve existing ordinary-file SHA256 manifest (excluding new ProjectSystem.json)'
        Assert-True ((Get-Content -LiteralPath $unregExtra -Raw) -match 'keep-me') 'ordinary file content preserved'
        $onlyIdentityNew = @(Get-ChildItem -LiteralPath $unregDir -Force | Select-Object -ExpandProperty Name | Sort-Object)
        Assert-True ($onlyIdentityNew -contains 'ProjectSystem.json' -and $onlyIdentityNew -contains 'notes.txt') 'registration must not invent About or other files'

        # Reparse candidate rejects
        $reparseCand = Join-Path $catActive '2026-08-Reparse Candidate'
        $reparseTarget = Join-Path $catalogArea 'reparse-target'
        New-Item -ItemType Directory -Path $reparseTarget -Force | Out-Null
        New-Item -ItemType Junction -Path $reparseCand -Target $reparseTarget -Force | Out-Null
        $reparsePreview = Get-ProjectSystemRegistrationPreview -Path $reparseCand -SettingsPath $catalogSettings
        Assert-True (-not $reparsePreview.Ok) 'reparse candidate preview must fail'
        Assert-True ((@($reparsePreview.Blockers) -join ' ') -match 'reparse|Reparse|联接') 'reparse blockers must mention reparse'

        # Wrong seam: nested noise path
        $wrongSeam = Get-ProjectSystemRegistrationPreview -Path $nestedNoise -SettingsPath $catalogSettings
        Assert-True (-not $wrongSeam.Ok) 'nested non-seam path must not register'
        Assert-True ((@($wrongSeam.Blockers) -join ' ') -match 'seam|catalog|Path') 'wrong seam blocker message required'

        # --- Registration race / refuse-overwrite (public commands) ---
        # 1) Pre-existing ProjectSystem.json: preview blocks; confirm must not change seeded bytes.
        $existDir = Join-Path $catActive '2026-08-Already Registered'
        New-Item -ItemType Directory -Path $existDir -Force | Out-Null
        $seedA = [ordered]@{
            schemaVersion = 1
            projectId     = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
            displayName   = 'Already Registered'
            createdAt     = '2026-08-01T00:00:00.0000000Z'
        } | ConvertTo-Json -Compress
        $existIdentity = Join-Path $existDir 'ProjectSystem.json'
        [IO.File]::WriteAllText($existIdentity, $seedA, $utf8)
        $existBytesBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($existIdentity))
        $existPreview = Get-ProjectSystemRegistrationPreview -Path $existDir -SettingsPath $catalogSettings
        Assert-True (-not $existPreview.Ok) 'existing identity must block registration preview'
        Assert-True ((@($existPreview.Blockers) -join ' ') -match 'already exists|ProjectSystem.json|overwrite|拒绝|已存在') 'existing identity preview must refuse overwrite'
        $existConfirmThrew = $false
        try {
            Invoke-ProjectSystemRegistration `
                -Path $existDir `
                -SettingsPath $catalogSettings `
                -ProjectId ([guid]'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb') `
                -CreatedAt ([datetime]'2026-08-11T00:00:00Z') `
                -Confirmed | Out-Null
        }
        catch {
            $existConfirmThrew = $true
        }
        Assert-True $existConfirmThrew 'confirm must throw when ProjectSystem.json already exists'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($existIdentity)) -eq $existBytesBefore) 'pre-existing identity bytes must remain unchanged after refused registration'

        # 2) Race before confirm re-preview: identity appears after preview, before Invoke.
        $raceDir = Join-Path $catActive '2026-08-Race Register'
        New-Item -ItemType Directory -Path $raceDir -Force | Out-Null
        $racePreview = Get-ProjectSystemRegistrationPreview `
            -Path $raceDir `
            -SettingsPath $catalogSettings `
            -CreatedAt ([datetime]'2026-08-11T15:00:00Z') `
            -ProjectId ([guid]'cccccccc-cccc-cccc-cccc-cccccccccccc')
        Assert-True $racePreview.Ok 'race fixture preview must succeed while folder has no identity'
        $seedRace = [ordered]@{
            schemaVersion = 1
            projectId     = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
            displayName   = 'Race Register'
            createdAt     = '2026-08-01T00:00:00.0000000Z'
        } | ConvertTo-Json -Compress
        $raceIdentity = Join-Path $raceDir 'ProjectSystem.json'
        [IO.File]::WriteAllText($raceIdentity, $seedRace, $utf8)
        $raceBytesBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($raceIdentity))
        $raceThrew = $false
        $raceError = ''
        try {
            Invoke-ProjectSystemRegistration `
                -Path $raceDir `
                -SettingsPath $catalogSettings `
                -ProjectId ([guid]$racePreview.ProposedProjectId) `
                -CreatedAt ([datetime]$racePreview.ProposedCreatedAt) `
                -Confirmed | Out-Null
        }
        catch {
            $raceThrew = $true
            $raceError = $_.Exception.Message
        }
        Assert-True $raceThrew 'confirm after mid-flight identity appearance must throw (no-replace)'
        Assert-True ($raceError -match 'already exists|will not be overwritten|Registration blocked|ProjectSystem.json') 'race failure must mention refuse-overwrite / existing identity'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($raceIdentity)) -eq $raceBytesBefore) 'race: seeded identity bytes must not be replaced with bbbb/other id'
        $raceObj = Get-Content -LiteralPath $raceIdentity -Raw -Encoding utf8 | ConvertFrom-Json
        Assert-True ([string]$raceObj.projectId -eq 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa') 'race: seeded projectId aaaa must remain'
        Assert-True ([string]$raceObj.projectId -ne [string]$racePreview.ProposedProjectId) 'race: must not publish the preview ProposedProjectId over seed'

        # 3) Writer-level TOCTOU: public New-ProjectSystemProject path plants foreign identity
        # between temp write and no-replace publish via private pre-publish hook (not a public mock).
        $toctouName = 'Toctou Seed'
        $toctouFinal = Join-Path $catActive ('2026-08-' + $toctouName)
        Assert-True (-not (Test-Path -LiteralPath $toctouFinal)) 'toctou final must not exist before create'
        $module = Get-Module -Name ProjectSystem -ErrorAction Stop
        $seedToctou = [ordered]@{
            schemaVersion = 1
            projectId     = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
            displayName   = $toctouName
            createdAt     = '2026-08-01T00:00:00.0000000Z'
        } | ConvertTo-Json -Compress
        & $module {
            param($SeedJson, $Utf8)
            $script:ProjectSystemIdentityPrePublishHook = {
                param([string]$TargetPath)
                [IO.File]::WriteAllText($TargetPath, $SeedJson, $Utf8)
            }.GetNewClosure()
        } $seedToctou $utf8
        $toctouThrew = $false
        $toctouError = ''
        try {
            New-ProjectSystemProject -SettingsPath $catalogSettings -DisplayName $toctouName -CreatedAt ([datetime]'2026-08-11T00:00:00Z') | Out-Null
        }
        catch {
            $toctouThrew = $true
            $toctouError = $_.Exception.Message
        }
        finally {
            & $module { $script:ProjectSystemIdentityPrePublishHook = $null }
        }
        Assert-True $toctouThrew 'identity writer TOCTOU must throw rather than replace foreign ProjectSystem.json'
        Assert-True ($toctouError -match 'will not be overwritten|appeared before publish|already exists') 'TOCTOU error must refuse overwrite'
        # Staging cleaned; final must not be a successful Registered create with cccc/new id.
        $stagingLeft = @(Get-ChildItem -LiteralPath $catActive -Force | Where-Object { $_.Name -like '.projectsystem-create-*' })
        Assert-True ($stagingLeft.Count -eq 0) 'TOCTOU failure must leave no owned staging residue'
        if (Test-Path -LiteralPath $toctouFinal) {
            # If staging rename never happened, final may be absent; if hook wrote into staging then
            # rename occurred only after successful Move of identity — with no-replace, publish throws
            # before Move, so final should be absent. Fail closed if a final exists with non-seed id.
            $finalIdentity = Join-Path $toctouFinal 'ProjectSystem.json'
            if (Test-Path -LiteralPath $finalIdentity) {
                $finalObj = Get-Content -LiteralPath $finalIdentity -Raw -Encoding utf8 | ConvertFrom-Json
                Assert-True ([string]$finalObj.projectId -eq 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa') 'TOCTOU must not leave non-seed projectId in final path'
            }
        }
        Assert-True (-not (Test-Path -LiteralPath $toctouFinal)) 'TOCTOU refused create must leave no final project directory'

        Write-Check -Name 'V1 bounded catalog search and confirmed registration behave correctly' -Ok $true
    }
    catch {
        Write-Check -Name 'V1 bounded catalog search and confirmed registration behave correctly' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 0j. V1 local preferences and safe open ----------
    Write-Host '--- 0j. V1 local preferences and safe open ---'
    try {
        $prefArea = Join-Path $testRoot 'v1-prefs-open'
        $prefRoot = Join-Path $prefArea 'projects'
        $prefSettings = Join-Path $prefArea 'state\settings.json'
        New-Item -ItemType Directory -Path $prefRoot, (Split-Path $prefSettings) -Force | Out-Null
        $prefReady = Initialize-ProjectSystemSettings -ProjectRoot $prefRoot -SettingsPath $prefSettings
        Assert-True ($prefReady.Mode -eq 'Ready') 'preferences tests require Ready settings'

        $prefExport = Get-Command -Name Set-ProjectSystemProjectPreference -Module ProjectSystem -ErrorAction SilentlyContinue
        $openExport = Get-Command -Name Open-ProjectSystemProject -Module ProjectSystem -ErrorAction SilentlyContinue
        Assert-True ($null -ne $prefExport -and $null -ne $openExport) 'preference and open commands must be exported'

        $created = New-ProjectSystemProject -SettingsPath $prefSettings -DisplayName 'Pref Project' -CreatedAt ([datetime]'2026-08-11T00:00:00Z')
        Assert-True ($created.IdentityState -eq 'Registered') 'preference fixture must be Registered'
        $identityPath = Join-Path $created.Path 'ProjectSystem.json'
        $before = [Convert]::ToBase64String([IO.File]::ReadAllBytes($identityPath))

        Set-ProjectSystemProjectPreference -SettingsPath $prefSettings -ProjectId ([guid]$created.ProjectId) -IsPinned $true | Out-Null
        $opened = Open-ProjectSystemProject -SettingsPath $prefSettings -ProjectId ([guid]$created.ProjectId) -NoLaunch
        $after = [Convert]::ToBase64String([IO.File]::ReadAllBytes($identityPath))
        Assert-True ($before -eq $after) 'preferences must not rewrite project identity bytes'
        Assert-True ($opened.IsPinned -eq $true) 'opened record must reflect pin'
        Assert-True ($null -ne $opened.LastOpenedAt -and $opened.LastOpenedAt -is [datetime]) 'ById open must set LastOpenedAt'

        # Pin is an Active-list ordering preference, not only a persisted flag.
        $alpha = New-ProjectSystemProject -SettingsPath $prefSettings -DisplayName 'Alpha Project' -CreatedAt ([datetime]'2026-08-10T00:00:00Z')
        $activePinned = @(Get-ProjectSystemProjects -SettingsPath $prefSettings -View Active)
        Assert-True ($activePinned[0].ProjectId -eq $created.ProjectId) 'pinned Active project must sort before alphabetically earlier unpinned projects'
        Set-ProjectSystemProjectPreference -SettingsPath $prefSettings -ProjectId ([guid]$created.ProjectId) -IsPinned $false | Out-Null
        $activeUnpinned = @(Get-ProjectSystemProjects -SettingsPath $prefSettings -View Active)
        Assert-True ($activeUnpinned[0].ProjectId -eq $alpha.ProjectId) 'unpin must restore ordinary deterministic name ordering'
        Set-ProjectSystemProjectPreference -SettingsPath $prefSettings -ProjectId ([guid]$created.ProjectId) -IsPinned $true | Out-Null
        $pinArchivePlan = Get-ProjectSystemOperationPreview -SettingsPath $prefSettings -ProjectId ([guid]$created.ProjectId) -Kind Archive -ArchiveYear 2026
        $null = Invoke-ProjectSystemOperation -SettingsPath $prefSettings -Preview $pinArchivePlan -Confirmed
        $archivedPinned = @(Get-ProjectSystemProjects -SettingsPath $prefSettings -View Archive | Where-Object ProjectId -eq $created.ProjectId)
        Assert-True ($archivedPinned.Count -eq 1 -and $archivedPinned[0].IsPinned) 'archive must retain the local pin preference without changing project identity'
        $pinRestorePlan = Get-ProjectSystemOperationPreview -SettingsPath $prefSettings -ProjectId ([guid]$created.ProjectId) -Kind Restore
        $null = Invoke-ProjectSystemOperation -SettingsPath $prefSettings -Preview $pinRestorePlan -Confirmed
        $activeRestoredPinned = @(Get-ProjectSystemProjects -SettingsPath $prefSettings -View Active)
        Assert-True ($activeRestoredPinned[0].ProjectId -eq $created.ProjectId) 'restored project must regain its retained pinned ordering'

        $prefPath = Join-Path (Split-Path -Parent $prefSettings) 'preferences.json'
        Assert-True (Test-Path -LiteralPath $prefPath -PathType Leaf) 'preferences.json must live beside settings.json'
        $prefObj = Get-Content -LiteralPath $prefPath -Raw -Encoding utf8 | ConvertFrom-Json
        Assert-True ([int]$prefObj.schemaVersion -eq 1) 'preferences schemaVersion must be 1'
        $prefKeys = @($prefObj.projects.PSObject.Properties.Name)
        Assert-True ($prefKeys -contains $created.ProjectId) 'preferences keyed by lowercase ProjectId'
        Assert-True ([bool]$prefObj.projects.($created.ProjectId).isPinned) 'preferences isPinned true'

        $unknownThrew = $false
        try {
            Set-ProjectSystemProjectPreference -SettingsPath $prefSettings -ProjectId ([guid]::NewGuid()) -IsPinned $true | Out-Null
        }
        catch {
            $unknownThrew = $true
        }
        Assert-True $unknownThrew 'unknown ProjectId preference must reject'

        # Unregistered path open without preference writes
        $unreg = Join-Path (Join-Path $prefRoot '10-Active') '2026-08-Open Unreg'
        New-Item -ItemType Directory -Path $unreg -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $unreg 'x.txt'), 'x', [Text.UTF8Encoding]::new($false))
        $prefBytesBeforeUnreg = [Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath))
        $openedUnreg = Open-ProjectSystemProject -SettingsPath $prefSettings -Path $unreg -NoLaunch
        Assert-True ($openedUnreg.IdentityState -eq 'Unregistered') 'ByPath open of unregistered must re-resolve'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath)) -eq $prefBytesBeforeUnreg) 'ByPath open must not write preferences'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($identityPath)) -eq $before) 'ByPath open must not touch other identity files'

        # Damaged identity open via path
        $damagedDir = Join-Path (Join-Path $prefRoot '10-Active') '2026-08-Damaged Open'
        New-Item -ItemType Directory -Path $damagedDir -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $damagedDir 'ProjectSystem.json'), '{bad', [Text.UTF8Encoding]::new($false))
        $prefBytesBeforeDamaged = [Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath))
        $openedDamaged = Open-ProjectSystemProject -SettingsPath $prefSettings -Path $damagedDir -NoLaunch
        Assert-True ($openedDamaged.IdentityState -eq 'Damaged') 'ByPath open of damaged must re-resolve'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath)) -eq $prefBytesBeforeDamaged) 'damaged ByPath open must not write preferences'

        # Future schema open via path
        $futureDir = Join-Path (Join-Path $prefRoot '10-Active') '2026-08-Future Open'
        $futureJson = (@{
                schemaVersion = 9
                projectId     = '33333333-3333-3333-3333-333333333333'
                displayName   = 'Future Open'
                createdAt     = '2026-08-11T00:00:00.0000000Z'
            } | ConvertTo-Json -Compress)
        New-Item -ItemType Directory -Path $futureDir -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $futureDir 'ProjectSystem.json'), $futureJson, [Text.UTF8Encoding]::new($false))
        $prefBytesBeforeFuture = [Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath))
        $openedFuture = Open-ProjectSystemProject -SettingsPath $prefSettings -Path $futureDir -NoLaunch
        Assert-True ($openedFuture.IdentityState -eq 'FutureSchema') 'ByPath open of future schema must re-resolve'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath)) -eq $prefBytesBeforeFuture) 'future ByPath open must not write preferences'

        # Duplicate IDs: open by path only, no preference write
        $dupId = '44444444-4444-4444-4444-444444444444'
        $dup1 = Join-Path (Join-Path $prefRoot '10-Active') '2026-08-Dup Open A'
        $dup2 = Join-Path (Join-Path $prefRoot '10-Active') '2026-08-Dup Open B'
        foreach ($pair in @(@($dup1, 'Dup Open A'), @($dup2, 'Dup Open B'))) {
            $d = $pair[0]; $n = $pair[1]
            New-Item -ItemType Directory -Path $d -Force | Out-Null
            $j = (@{
                    schemaVersion = 1
                    projectId     = $dupId
                    displayName   = $n
                    createdAt     = '2026-08-11T00:00:00.0000000Z'
                } | ConvertTo-Json -Compress)
            [IO.File]::WriteAllText((Join-Path $d 'ProjectSystem.json'), $j, [Text.UTF8Encoding]::new($false))
        }
        $prefBytesBeforeDup = [Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath))
        $openedDup = Open-ProjectSystemProject -SettingsPath $prefSettings -Path $dup1 -NoLaunch
        Assert-True ($openedDup.IdentityState -eq 'DuplicateId') 'duplicate ByPath open must re-resolve as DuplicateId'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath)) -eq $prefBytesBeforeDup) 'duplicate ByPath open must not write preferences'
        $dupByIdThrew = $false
        try {
            Open-ProjectSystemProject -SettingsPath $prefSettings -ProjectId ([guid]$dupId) -NoLaunch | Out-Null
        }
        catch {
            $dupByIdThrew = $true
        }
        Assert-True $dupByIdThrew 'duplicate ProjectId cannot open uniquely by Id'

        # Damaged preferences: warn, no overwrite
        $malformedPref = '{"not":"valid-preferences"'
        [IO.File]::WriteAllText($prefPath, $malformedPref, [Text.UTF8Encoding]::new($false))
        $malformedPrefBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath))
        $listed = @(Get-ProjectSystemProjects -SettingsPath $prefSettings -View Active)
        Assert-True (@($listed | Where-Object { (@($_.Warnings) -join ' ') -match 'preference|preferences|偏好|damaged|损坏' }).Count -gt 0) 'damaged preferences must surface a warning on catalog read'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath)) -eq $malformedPrefBytes) 'catalog read must not rewrite damaged preferences'
        $writeThrew = $false
        try {
            Set-ProjectSystemProjectPreference -SettingsPath $prefSettings -ProjectId ([guid]$created.ProjectId) -IsPinned $false | Out-Null
        }
        catch {
            $writeThrew = $true
        }
        Assert-True $writeThrew 'preference write must refuse to overwrite damaged preferences'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath)) -eq $malformedPrefBytes) 'failed preference write must leave damaged bytes unchanged'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($identityPath)) -eq $before) 'preference refusal must not touch identity bytes'

        # Future-schema preferences refuse overwrite
        $futurePref = '{"schemaVersion":9,"projects":{}}'
        [IO.File]::WriteAllText($prefPath, $futurePref, [Text.UTF8Encoding]::new($false))
        $futurePrefBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath))
        $futureWriteThrew = $false
        try {
            Set-ProjectSystemProjectPreference -SettingsPath $prefSettings -ProjectId ([guid]$created.ProjectId) -IsPinned $true | Out-Null
        }
        catch {
            $futureWriteThrew = $true
        }
        Assert-True $futureWriteThrew 'future-schema preferences must refuse overwrite'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath)) -eq $futurePrefBytes) 'future-schema preferences bytes unchanged'

        Write-Check -Name 'V1 local preferences and safe open keep identity bytes local-only' -Ok $true
    }
    catch {
        Write-Check -Name 'V1 local preferences and safe open keep identity bytes local-only' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 0k. Review fixes: duplicate-ID, prefs fail-open, ordinal search, strict types ----------
    Write-Host '--- 0k. Review fixes (duplicate-ID, prefs open, ordinal search, types) ---'
    try {
        $revArea = Join-Path $testRoot 'v1-review-fixes'
        $revRoot = Join-Path $revArea 'projects'
        $revSettings = Join-Path $revArea 'state\settings.json'
        New-Item -ItemType Directory -Path $revRoot, (Split-Path $revSettings) -Force | Out-Null
        $revReady = Initialize-ProjectSystemSettings -ProjectRoot $revRoot -SettingsPath $revSettings
        Assert-True ($revReady.Mode -eq 'Ready') 'review-fix fixtures require Ready settings'
        $revActive = Join-Path $revRoot '10-Active'
        $revArchive = Join-Path $revRoot '90-Archive\2026'
        New-Item -ItemType Directory -Path $revArchive -Force | Out-Null
        $utf8 = [Text.UTF8Encoding]::new($false)

        # --- 1) Duplicate ProjectId: preview rejects; confirm zero-write ---
        $owner = New-ProjectSystemProject -SettingsPath $revSettings -DisplayName 'Id Owner' -CreatedAt ([datetime]'2026-08-11T00:00:00Z')
        $ownerId = [guid]$owner.ProjectId
        $ownerIdentity = Join-Path $owner.Path 'ProjectSystem.json'
        $ownerBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes($ownerIdentity))

        $dupCand = Join-Path $revActive '2026-08-Id Collider'
        New-Item -ItemType Directory -Path $dupCand -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $dupCand 'keep.txt'), 'keep-collider', $utf8)
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $dupCand 'ProjectSystem.json'))) 'collider starts without identity'

        $dupPreview = Get-ProjectSystemRegistrationPreview `
            -Path $dupCand `
            -SettingsPath $revSettings `
            -CreatedAt ([datetime]'2026-08-11T01:00:00Z') `
            -ProjectId $ownerId
        Assert-True (-not $dupPreview.Ok) 'preview must reject a ProjectId already present in the catalog'
        Assert-True ((@($dupPreview.Blockers) -join ' ') -match 'duplicate|ProjectId|already|已存在|重复') 'duplicate-ID preview must explain the conflict'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $dupCand 'ProjectSystem.json'))) 'duplicate-ID preview must not write identity'

        $dupConfirmThrew = $false
        try {
            Invoke-ProjectSystemRegistration `
                -Path $dupCand `
                -SettingsPath $revSettings `
                -ProjectId $ownerId `
                -CreatedAt ([datetime]'2026-08-11T01:00:00Z') `
                -Confirmed | Out-Null
        }
        catch {
            $dupConfirmThrew = $true
        }
        Assert-True $dupConfirmThrew 'confirm must throw for duplicate ProjectId'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $dupCand 'ProjectSystem.json'))) 'failed duplicate registration must leave target identity absent'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($ownerIdentity)) -eq $ownerBytes) 'owner identity bytes must be unchanged after refused duplicate registration'
        $ownerRec = @(Get-ProjectSystemProjects -SettingsPath $revSettings -View Active | Where-Object {
                ([string]$_.ProjectId).Equals($owner.ProjectId, [StringComparison]::Ordinal)
            })
        Assert-True (@($ownerRec).Count -eq 1 -and $ownerRec[0].IdentityState -eq 'Registered' -and $ownerRec[0].IsMutable) 'owner must remain unique mutable Registered (not forced DuplicateId by a failed write)'

        # Mid-flight: preview of free id, then another registration claims that id before confirm.
        $midCand = Join-Path $revActive '2026-08-Midflight Cand'
        New-Item -ItemType Directory -Path $midCand -Force | Out-Null
        $midId = [guid]'55555555-5555-5555-5555-555555555555'
        $midPreview = Get-ProjectSystemRegistrationPreview `
            -Path $midCand `
            -SettingsPath $revSettings `
            -CreatedAt ([datetime]'2026-08-11T02:00:00Z') `
            -ProjectId $midId
        Assert-True $midPreview.Ok 'mid-flight candidate preview must succeed while id is free'
        # Claim the id via a different path first (atomic create uses new guid; plant registered via registration of other folder)
        $claimer = Join-Path $revActive '2026-08-Midflight Claimer'
        New-Item -ItemType Directory -Path $claimer -Force | Out-Null
        $null = Invoke-ProjectSystemRegistration `
            -Path $claimer `
            -SettingsPath $revSettings `
            -ProjectId $midId `
            -CreatedAt ([datetime]'2026-08-11T02:00:00Z') `
            -Confirmed
        $claimerBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $claimer 'ProjectSystem.json')))
        $midThrew = $false
        try {
            Invoke-ProjectSystemRegistration `
                -Path $midCand `
                -SettingsPath $revSettings `
                -ProjectId ([guid]$midPreview.ProposedProjectId) `
                -CreatedAt ([datetime]$midPreview.ProposedCreatedAt) `
                -Confirmed | Out-Null
        }
        catch {
            $midThrew = $true
        }
        Assert-True $midThrew 'confirm must refuse after mid-flight id claim'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $midCand 'ProjectSystem.json'))) 'mid-flight refused confirm must leave candidate identity absent'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $claimer 'ProjectSystem.json'))) -eq $claimerBytes) 'claimer identity bytes unchanged after mid-flight refuse'

        Write-Check -Name 'duplicate ProjectId registration refuses with zero identity write' -Ok $true
    }
    catch {
        Write-Check -Name 'duplicate ProjectId registration refuses with zero identity write' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $prefRevArea = Join-Path $testRoot 'v1-review-prefs-open'
        $prefRevRoot = Join-Path $prefRevArea 'projects'
        $prefRevSettings = Join-Path $prefRevArea 'state\settings.json'
        New-Item -ItemType Directory -Path $prefRevRoot, (Split-Path $prefRevSettings) -Force | Out-Null
        $null = Initialize-ProjectSystemSettings -ProjectRoot $prefRevRoot -SettingsPath $prefRevSettings
        $utf8 = [Text.UTF8Encoding]::new($false)
        $reg = New-ProjectSystemProject -SettingsPath $prefRevSettings -DisplayName 'Openable' -CreatedAt ([datetime]'2026-08-11T00:00:00Z')
        $prefPath = Join-Path (Split-Path -Parent $prefRevSettings) 'preferences.json'
        # Seed a valid pref then damage it
        Set-ProjectSystemProjectPreference -SettingsPath $prefRevSettings -ProjectId ([guid]$reg.ProjectId) -IsPinned $true | Out-Null
        Assert-True (Test-Path -LiteralPath $prefPath) 'preferences file must exist before damage cases'

        # Malformed preferences: open ById still works; bytes unchanged; warning visible
        $malformed = '{not-json-prefs'
        [IO.File]::WriteAllText($prefPath, $malformed, $utf8)
        $malBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath))
        $openedMal = Open-ProjectSystemProject -SettingsPath $prefRevSettings -ProjectId ([guid]$reg.ProjectId) -NoLaunch
        Assert-True ($null -ne $openedMal -and $openedMal.Path -eq $reg.Path) 'malformed prefs must not block ById open resolve'
        Assert-True ((@($openedMal.Warnings) -join ' ') -match 'preference|preferences|损坏|damaged|overwrite') 'malformed prefs open must surface preference warning'
        Assert-True (-not $openedMal.IsPinned) 'damaged prefs must default unpinned'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath)) -eq $malBytes) 'malformed preferences bytes must not be overwritten by open'
        $writeMalThrew = $false
        try {
            Set-ProjectSystemProjectPreference -SettingsPath $prefRevSettings -ProjectId ([guid]$reg.ProjectId) -IsPinned $false | Out-Null
        }
        catch {
            $writeMalThrew = $true
        }
        Assert-True $writeMalThrew 'preference write must refuse damaged preferences'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath)) -eq $malBytes) 'refused write must leave damaged pref bytes unchanged'

        # Future-schema preferences
        $futurePref = '{"schemaVersion":9,"projects":{}}'
        [IO.File]::WriteAllText($prefPath, $futurePref, $utf8)
        $futBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath))
        $openedFut = Open-ProjectSystemProject -SettingsPath $prefRevSettings -ProjectId ([guid]$reg.ProjectId) -NoLaunch
        Assert-True ($null -ne $openedFut) 'future-schema prefs must not block open'
        Assert-True ((@($openedFut.Warnings) -join ' ') -match 'preference|schema|version|偏好') 'future-schema prefs must warn'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath)) -eq $futBytes) 'future-schema pref bytes unchanged after open'

        # Exclusively locked preferences file
        [IO.File]::WriteAllText($prefPath, '{"schemaVersion":1,"projects":{}}', $utf8)
        $lockBytesBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath))
        $lockStream = [IO.File]::Open($prefPath, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try {
            $openedLock = Open-ProjectSystemProject -SettingsPath $prefRevSettings -ProjectId ([guid]$reg.ProjectId) -NoLaunch
            Assert-True ($null -ne $openedLock -and $openedLock.Path -eq $reg.Path) 'locked preferences must not block ById open'
            Assert-True ((@($openedLock.Warnings) -join ' ') -match 'preference|preferences|lock|access|读取|损坏|damaged|unreadable') 'locked prefs must surface a warning'
        }
        finally {
            $lockStream.Dispose()
        }
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath)) -eq $lockBytesBefore) 'locked preference open must not rewrite bytes'

        # Strict isPinned types: string "false" damages store
        $stringPinned = (@{
                schemaVersion = 1
                projects      = @{
                    $reg.ProjectId = @{
                        isPinned     = 'false'
                        lastOpenedAt = $null
                    }
                }
            } | ConvertTo-Json -Depth 6)
        [IO.File]::WriteAllText($prefPath, $stringPinned, $utf8)
        $stringBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath))
        $listedString = @(Get-ProjectSystemProjects -SettingsPath $prefRevSettings -View Active | Where-Object {
                ([string]$_.ProjectId).Equals($reg.ProjectId, [StringComparison]::Ordinal)
            } | Select-Object -First 1)
        Assert-True ($null -ne $listedString) 'string isPinned prefs must still list the project'
        Assert-True (-not $listedString.IsPinned) 'string isPinned must not coerce to true; default unpinned'
        Assert-True ((@($listedString.Warnings) -join ' ') -match 'preference|isPinned|boolean|bool|类型|type') 'non-boolean isPinned must warn'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath)) -eq $stringBytes) 'non-boolean isPinned must not rewrite preference bytes'
        $stringWriteThrew = $false
        try {
            Set-ProjectSystemProjectPreference -SettingsPath $prefRevSettings -ProjectId ([guid]$reg.ProjectId) -IsPinned $true | Out-Null
        }
        catch {
            $stringWriteThrew = $true
        }
        Assert-True $stringWriteThrew 'preference write must refuse store with non-boolean isPinned'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath)) -eq $stringBytes) 'refused write leaves non-boolean isPinned bytes unchanged'

        # Number isPinned damages
        $numPinned = "{`"schemaVersion`":1,`"projects`":{`"$($reg.ProjectId)`":{`"isPinned`":1,`"lastOpenedAt`":null}}}"
        [IO.File]::WriteAllText($prefPath, $numPinned, $utf8)
        $numBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath))
        $listedNum = @(Get-ProjectSystemProjects -SettingsPath $prefRevSettings -View Active | Where-Object {
                ([string]$_.ProjectId).Equals($reg.ProjectId, [StringComparison]::Ordinal)
            } | Select-Object -First 1)
        Assert-True (-not $listedNum.IsPinned) 'numeric isPinned must not coerce to pinned'
        Assert-True ((@($listedNum.Warnings) -join ' ') -match 'preference|isPinned|boolean|bool|类型|type') 'numeric isPinned must warn'
        Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($prefPath)) -eq $numBytes) 'numeric isPinned bytes unchanged on read'

        Write-Check -Name 'damaged preferences never block open and wrong isPinned types are rejected' -Ok $true
    }
    catch {
        Write-Check -Name 'damaged preferences never block open and wrong isPinned types are rejected' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $ordArea = Join-Path $testRoot 'v1-review-ordinal-search'
        $ordRoot = Join-Path $ordArea 'projects'
        $ordSettings = Join-Path $ordArea 'state\settings.json'
        New-Item -ItemType Directory -Path $ordRoot, (Split-Path $ordSettings) -Force | Out-Null
        $null = Initialize-ProjectSystemSettings -ProjectRoot $ordRoot -SettingsPath $ordSettings
        $ordActive = Join-Path $ordRoot '10-Active'
        $ordArch = Join-Path $ordRoot '90-Archive\2026'
        New-Item -ItemType Directory -Path $ordArch -Force | Out-Null
        $utf8 = [Text.UTF8Encoding]::new($false)

        function Write-OrdIdentity {
            param($Dir, $Id, $Display, $Created)
            New-Item -ItemType Directory -Path $Dir -Force | Out-Null
            $json = [ordered]@{
                schemaVersion = 1
                projectId     = $Id
                displayName   = $Display
                createdAt     = $Created
            } | ConvertTo-Json -Compress
            [IO.File]::WriteAllText((Join-Path $Dir 'ProjectSystem.json'), $json, $utf8)
        }

        # Same display leaf in Active vs Archive (Windows paths differ by parent → path ordinal tie-break after Active-first).
        Write-OrdIdentity -Dir (Join-Path $ordActive '2026-08-Same Name') -Id '66666666-6666-6666-6666-666666666601' -Display 'Same Name' -Created '2026-08-01T00:00:00.0000000Z'
        Write-OrdIdentity -Dir (Join-Path $ordArch '2026-08-Same Name') -Id '66666666-6666-6666-6666-666666666602' -Display 'Same Name' -Created '2026-08-02T00:00:00.0000000Z'
        # Distinct physical names (case-colliding folder names are illegal on Windows NTFS).
        Write-OrdIdentity -Dir (Join-Path $ordActive '2026-08-ord-first') -Id '66666666-6666-6666-6666-666666666603' -Display 'ord-first' -Created '2026-08-03T00:00:00.0000000Z'
        Write-OrdIdentity -Dir (Join-Path $ordActive '2026-08-ord-second') -Id '66666666-6666-6666-6666-666666666604' -Display 'ord-second' -Created '2026-08-04T00:00:00.0000000Z'

        $pathsUnderInv = @(Get-ProjectSystemProjects -SettingsPath $ordSettings -View All -Query 'Same Name' | ForEach-Object Path)
        Assert-True (@($pathsUnderInv).Count -eq 2) 'same-name query must return Active and Archive'
        $activePath = [IO.Path]::GetFullPath((Join-Path $ordActive '2026-08-Same Name'))
        Assert-True ($pathsUnderInv[0].TrimEnd('\', '/').Equals($activePath.TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)) 'exact display match Active precedes Archive'

        $orderTr = $null
        $orderUs = $null
        $prevCulture = [System.Threading.Thread]::CurrentThread.CurrentCulture
        $prevUI = [System.Threading.Thread]::CurrentThread.CurrentUICulture
        try {
            $tr = [Globalization.CultureInfo]::GetCultureInfo('tr-TR')
            [System.Threading.Thread]::CurrentThread.CurrentCulture = $tr
            [System.Threading.Thread]::CurrentThread.CurrentUICulture = $tr
            $orderTr = @(Get-ProjectSystemProjects -SettingsPath $ordSettings -View Active -Query 'ord-' | ForEach-Object {
                    '{0}|{1}|{2}' -f $_.DisplayName, $_.PhysicalName, $_.Path
                })
            $en = [Globalization.CultureInfo]::GetCultureInfo('en-US')
            [System.Threading.Thread]::CurrentThread.CurrentCulture = $en
            [System.Threading.Thread]::CurrentThread.CurrentUICulture = $en
            $orderUs = @(Get-ProjectSystemProjects -SettingsPath $ordSettings -View Active -Query 'ord-' | ForEach-Object {
                    '{0}|{1}|{2}' -f $_.DisplayName, $_.PhysicalName, $_.Path
                })
        }
        finally {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = $prevCulture
            [System.Threading.Thread]::CurrentThread.CurrentUICulture = $prevUI
        }
        Assert-True (@($orderTr).Count -eq 2) 'ordinal query fixture count'
        Assert-True (($orderTr -join '||') -eq ($orderUs -join '||')) 'search order must be identical under tr-TR and en-US (ordinal, not culture)'
        Assert-True ($orderTr[0] -match 'ord-first' -and $orderTr[1] -match 'ord-second') 'ordinal-ignore-case display order is ord-first then ord-second'

        # Total order: All view without query uses ordinal display/physical/path
        $allPaths1 = @(Get-ProjectSystemProjects -SettingsPath $ordSettings -View All | ForEach-Object Path)
        $prevCulture2 = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('tr-TR')
            $allPaths2 = @(Get-ProjectSystemProjects -SettingsPath $ordSettings -View All | ForEach-Object Path)
        }
        finally {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = $prevCulture2
        }
        Assert-True (($allPaths1 -join '|') -eq ($allPaths2 -join '|')) 'unfiltered catalog order must be culture-stable'

        Write-Check -Name 'search ordering is ordinal-ignore-case with path total order' -Ok $true
    }
    catch {
        Write-Check -Name 'search ordering is ordinal-ignore-case with path total order' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 0l. Query comparison contract: invariant match, ordinal sort ----------
    Write-Host '--- 0l. Query comparison contract (invariant match / ordinal sort) ---'
    try {
        $uniArea = Join-Path $testRoot 'v1-query-unicode-contract'
        $uniRoot = Join-Path $uniArea 'projects'
        $uniSettings = Join-Path $uniArea 'state\settings.json'
        New-Item -ItemType Directory -Path $uniRoot, (Split-Path $uniSettings) -Force | Out-Null
        $uniReady = Initialize-ProjectSystemSettings -ProjectRoot $uniRoot -SettingsPath $uniSettings
        Assert-True ($uniReady.Mode -eq 'Ready') 'Unicode query fixture requires Ready settings'
        $uniActive = Join-Path $uniRoot '10-Active'
        $utf8 = [Text.UTF8Encoding]::new($false)

        # Precomposed café (U+00E9) as display; physical uses same NFC form after yyyy-MM- prefix.
        $nfcCafe = "caf$([char]0x00E9)"  # café NFC
        $nfdCafe = "cafe$([char]0x0301)"  # café NFD (e + combining acute)
        # PowerShell -eq/-cne are culture-aware and may treat NFC/NFD as equal; prove UTF-16 differ via Ordinal.
        Assert-True (-not $nfcCafe.Equals($nfdCafe, [StringComparison]::Ordinal)) 'fixture must use distinct NFC vs NFD UTF-16 sequences'
        Assert-True ($nfcCafe.Normalize([Text.NormalizationForm]::FormC).Equals(
                $nfdCafe.Normalize([Text.NormalizationForm]::FormC),
                [StringComparison]::Ordinal)) 'NFC/NFD must be canonically equivalent after FormC'

        $cafeDir = Join-Path $uniActive ("2026-08-" + $nfcCafe)
        New-Item -ItemType Directory -Path $cafeDir -Force | Out-Null
        $cafeJson = [ordered]@{
            schemaVersion = 1
            projectId     = '77777777-7777-7777-7777-777777777701'
            displayName   = $nfcCafe
            createdAt     = '2026-08-11T00:00:00.0000000Z'
        } | ConvertTo-Json -Compress
        [IO.File]::WriteAllText((Join-Path $cafeDir 'ProjectSystem.json'), $cafeJson, $utf8)

        # Sibling for ranking: same query is a contains hit only (not exact/prefix on full display).
        $otherDir = Join-Path $uniActive '2026-08-notes-about-cafe-topic'
        New-Item -ItemType Directory -Path $otherDir -Force | Out-Null
        $otherJson = [ordered]@{
            schemaVersion = 1
            projectId     = '77777777-7777-7777-7777-777777777702'
            displayName   = 'notes-about-cafe-topic'
            createdAt     = '2026-08-11T01:00:00.0000000Z'
        } | ConvertTo-Json -Compress
        [IO.File]::WriteAllText((Join-Path $otherDir 'ProjectSystem.json'), $otherJson, $utf8)

        # Prefix fixture: display starts with NFC café then more text.
        $prefixDir = Join-Path $uniActive ("2026-08-" + $nfcCafe + "-lab")
        New-Item -ItemType Directory -Path $prefixDir -Force | Out-Null
        $prefixDisplay = $nfcCafe + '-lab'
        $prefixJson = [ordered]@{
            schemaVersion = 1
            projectId     = '77777777-7777-7777-7777-777777777703'
            displayName   = $prefixDisplay
            createdAt     = '2026-08-11T02:00:00.0000000Z'
        } | ConvertTo-Json -Compress
        [IO.File]::WriteAllText((Join-Path $prefixDir 'ProjectSystem.json'), $prefixJson, $utf8)

        # Query uses NFD form — must hit precomposed display under invariant culture ignore-case.
        $hits = @(Get-ProjectSystemProjects -SettingsPath $uniSettings -View Active -Query $nfdCafe)
        Assert-True (@($hits).Count -ge 1) 'NFD query must hit at least the precomposed café project under invariant matching'
        $exact = @($hits | Where-Object { $_.DisplayName -eq $nfcCafe } | Select-Object -First 1)
        Assert-True ($null -ne $exact -and $exact.IdentityState -eq 'Registered') 'precomposed café display must match NFD query'
        Assert-True ($hits[0].DisplayName -eq $nfcCafe) 'exact invariant match (NFC display vs NFD query) must rank before prefix/contains'

        $prefixHit = @($hits | Where-Object { $_.DisplayName -eq $prefixDisplay } | Select-Object -First 1)
        Assert-True ($null -ne $prefixHit) 'display that starts with café must match NFD query as prefix/contains'
        $exactIdx = 0
        for ($i = 0; $i -lt $hits.Count; $i++) {
            if ($hits[$i].DisplayName -eq $nfcCafe) { $exactIdx = $i; break }
        }
        $prefixIdx = -1
        for ($i = 0; $i -lt $hits.Count; $i++) {
            if ($hits[$i].DisplayName -eq $prefixDisplay) { $prefixIdx = $i; break }
        }
        Assert-True ($prefixIdx -gt $exactIdx) 'exact café rank must precede prefix café-lab rank'

        # Culture must not reorder invariant-matched results (ordinal post-rank sort remains).
        $orderTr = $null
        $orderUs = $null
        $prevCulture = [System.Threading.Thread]::CurrentThread.CurrentCulture
        $prevUI = [System.Threading.Thread]::CurrentThread.CurrentUICulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('tr-TR')
            [System.Threading.Thread]::CurrentThread.CurrentUICulture = [Globalization.CultureInfo]::GetCultureInfo('tr-TR')
            $orderTr = @(Get-ProjectSystemProjects -SettingsPath $uniSettings -View Active -Query $nfdCafe | ForEach-Object {
                    '{0}|{1}' -f $_.DisplayName, $_.Path
                })
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('en-US')
            [System.Threading.Thread]::CurrentThread.CurrentUICulture = [Globalization.CultureInfo]::GetCultureInfo('en-US')
            $orderUs = @(Get-ProjectSystemProjects -SettingsPath $uniSettings -View Active -Query $nfdCafe | ForEach-Object {
                    '{0}|{1}' -f $_.DisplayName, $_.Path
                })
        }
        finally {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = $prevCulture
            [System.Threading.Thread]::CurrentThread.CurrentUICulture = $prevUI
        }
        Assert-True (@($orderTr).Count -ge 2) 'Unicode query must return multiple ranked hits'
        Assert-True (($orderTr -join '||') -eq ($orderUs -join '||')) 'Unicode query result order must be identical under tr-TR and en-US'

        Write-Check -Name 'query matching uses invariant culture for Unicode NFC/NFD while sort stays ordinal' -Ok $true
    }
    catch {
        Write-Check -Name 'query matching uses invariant culture for Unicode NFC/NFD while sort stays ordinal' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 0m. V1 lifecycle previews (non-mutating, stale reject) ----------
    Write-Host '--- 0m. V1 lifecycle previews ---'
    try {
        $lcRoot = Join-Path $testRoot 'lifecycle-core'
        $lcSettingsDir = Join-Path $lcRoot 'local-state'
        $lcProjectRoot = Join-Path $lcRoot 'projects'
        New-Item -ItemType Directory -Path $lcSettingsDir -Force | Out-Null
        New-Item -ItemType Directory -Path $lcProjectRoot -Force | Out-Null
        foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $lcProjectRoot $coreName) -Force | Out-Null
        }
        $lcSettings = Join-Path $lcSettingsDir 'settings.json'
        $null = Initialize-ProjectSystemSettings -ProjectRoot $lcProjectRoot -SettingsPath $lcSettings

        $active = New-ProjectSystemProject -SettingsPath $lcSettings -DisplayName 'Lifecycle Active'
        $markerPath = Join-Path $active.Path 'payload-marker.txt'
        Set-Content -LiteralPath $markerPath -Value 'lifecycle-payload' -Encoding utf8NoBOM

        $archivePreview = Get-ProjectSystemOperationPreview -SettingsPath $lcSettings -ProjectId ([guid]$active.ProjectId) -Kind Archive -ArchiveYear 2026
        Assert-True ($archivePreview.CanProceed) 'registered active project must produce archive preview'
        $expectedArchive = Join-Path (Join-Path (Join-Path $lcProjectRoot '90-Archive') '2026') $active.PhysicalName
        Assert-True ($archivePreview.TargetPath.Equals([IO.Path]::GetFullPath($expectedArchive), [StringComparison]::OrdinalIgnoreCase)) 'archive destination mismatch'
        Assert-True (-not (Test-Path -LiteralPath $expectedArchive)) 'archive preview must not create destination'
        Assert-True (Test-Path -LiteralPath $active.Path) 'archive preview must not move source'

        # Stale preview: content change after preview invalidates invoke.
        Set-Content -LiteralPath (Join-Path $active.Path 'changed-after-preview.txt') -Value 'changed' -Encoding utf8NoBOM
        $staleRejected = $false
        try {
            Invoke-ProjectSystemOperation -SettingsPath $lcSettings -Preview $archivePreview -Confirmed | Out-Null
        }
        catch {
            $staleRejected = $true
        }
        Assert-True $staleRejected 'changed project must invalidate preview before move'
        Assert-True (Test-Path -LiteralPath $active.Path) 'stale reject must leave source in place'
        Assert-True (-not (Test-Path -LiteralPath $expectedArchive)) 'stale reject must not create destination'

        # Restricted records cannot proceed.
        $damagedDir = Join-Path (Join-Path $lcProjectRoot '10-Active') '2026-08-Damaged LC'
        New-Item -ItemType Directory -Path $damagedDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $damagedDir 'ProjectSystem.json') -Value '{not-json' -Encoding utf8NoBOM
        $damagedRecs = @(Get-ProjectSystemProjects -SettingsPath $lcSettings -View Active | Where-Object { $_.PhysicalName -eq '2026-08-Damaged LC' })
        Assert-True ($damagedRecs.Count -eq 1) 'damaged fixture must appear in catalog'
        Assert-True (-not $damagedRecs[0].IsMutable) 'damaged record must not be mutable'

        # Invalid archive year
        $badYear = Get-ProjectSystemOperationPreview -SettingsPath $lcSettings -ProjectId ([guid]$active.ProjectId) -Kind Archive -ArchiveYear 1800
        Assert-True (-not $badYear.CanProceed) 'invalid archive year must block preview'

        # Collision: plant destination then preview archive
        $yearDir = Join-Path (Join-Path $lcProjectRoot '90-Archive') '2026'
        New-Item -ItemType Directory -Path $yearDir -Force | Out-Null
        $collideDest = Join-Path $yearDir $active.PhysicalName
        New-Item -ItemType Directory -Path $collideDest -Force | Out-Null
        $collidePreview = Get-ProjectSystemOperationPreview -SettingsPath $lcSettings -ProjectId ([guid]$active.ProjectId) -Kind Archive -ArchiveYear 2026
        Assert-True (-not $collidePreview.CanProceed) 'archive collision must block preview'
        Remove-Item -LiteralPath $collideDest -Recurse -Force

        foreach ($commandName in @(
                'Get-ProjectSystemOperationPreview', 'Invoke-ProjectSystemOperation',
                'Get-ProjectSystemUndoState', 'Invoke-ProjectSystemUndo',
                'Get-ProjectSystemIdentityRepairPreview', 'Invoke-ProjectSystemIdentityRepair'
            )) {
            $command = Get-Command -Name $commandName -Module ProjectSystem -ErrorAction SilentlyContinue
            Assert-True ($null -ne $command) "V1 lifecycle command must be exported: $commandName"
        }

        Write-Check -Name 'V1 lifecycle previews reject stale and restricted targets without writes' -Ok $true
    }
    catch {
        Write-Check -Name 'V1 lifecycle previews reject stale and restricted targets without writes' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 0n. V1 lifecycle execute rename/archive/restore + metadata rollback ----------
    Write-Host '--- 0n. V1 lifecycle execute + rollback ---'
    try {
        $exRoot = Join-Path $testRoot 'lifecycle-exec'
        $exSettingsDir = Join-Path $exRoot 'local-state'
        $exProjectRoot = Join-Path $exRoot 'projects'
        New-Item -ItemType Directory -Path $exSettingsDir -Force | Out-Null
        New-Item -ItemType Directory -Path $exProjectRoot -Force | Out-Null
        foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $exProjectRoot $coreName) -Force | Out-Null
        }
        $exSettings = Join-Path $exSettingsDir 'settings.json'
        $null = Initialize-ProjectSystemSettings -ProjectRoot $exProjectRoot -SettingsPath $exSettings

        $active = New-ProjectSystemProject -SettingsPath $exSettings -DisplayName 'Exec Active'
        $beforeIdentity = [IO.File]::ReadAllBytes((Join-Path $active.Path 'ProjectSystem.json'))
        Set-Content -LiteralPath (Join-Path $active.Path 'payload-marker.txt') -Value 'exec-payload' -Encoding utf8NoBOM

        $renamePreview = Get-ProjectSystemOperationPreview -SettingsPath $exSettings -ProjectId ([guid]$active.ProjectId) -Kind Rename -DisplayName 'Renamed'
        Assert-True ($renamePreview.CanProceed) 'rename preview must proceed for registered active'
        $null = Invoke-ProjectSystemOperation -SettingsPath $exSettings -Preview $renamePreview -Confirmed
        $renamed = @(Get-ProjectSystemProjects -SettingsPath $exSettings -View Active | Where-Object ProjectId -eq $active.ProjectId)
        Assert-True ($renamed.Count -eq 1) 'renamed project must be rediscovered'
        Assert-True ($renamed[0].DisplayName -eq 'Renamed') 'rename must update displayName'
        Assert-True (Test-Path -LiteralPath $renamed[0].Path) 'rename result path must exist'
        Assert-True ($renamed[0].PhysicalName -match 'Renamed$') 'rename must update physical name suffix'

        $archivePreview = Get-ProjectSystemOperationPreview -SettingsPath $exSettings -ProjectId ([guid]$active.ProjectId) -Kind Archive -ArchiveYear 2026
        $null = Invoke-ProjectSystemOperation -SettingsPath $exSettings -Preview $archivePreview -Confirmed
        $archived = @(Get-ProjectSystemProjects -SettingsPath $exSettings -View Archive -ArchiveYear 2026 | Where-Object ProjectId -eq $active.ProjectId)
        Assert-True ($archived.Count -eq 1) 'archive must place project under year folder'
        Assert-True ($archived[0].Status -eq 'Archive') 'archive status must be Archive'
        Assert-True (Test-Path -LiteralPath (Join-Path $archived[0].Path 'payload-marker.txt')) 'archive must preserve payload'

        $restorePreview = Get-ProjectSystemOperationPreview -SettingsPath $exSettings -ProjectId ([guid]$active.ProjectId) -Kind Restore
        $null = Invoke-ProjectSystemOperation -SettingsPath $exSettings -Preview $restorePreview -Confirmed
        $restored = @(Get-ProjectSystemProjects -SettingsPath $exSettings -View Active | Where-Object ProjectId -eq $active.ProjectId)
        Assert-True ($restored.Count -eq 1) 'restore must return project to Active'
        Assert-True ($restored[0].Status -eq 'Active') 'restore status must be Active'

        # Metadata-write fault after successful physical move must roll back.
        $faultProj = New-ProjectSystemProject -SettingsPath $exSettings -DisplayName 'Fault Move'
        $faultSource = $faultProj.Path
        $faultIdentityBefore = [IO.File]::ReadAllBytes((Join-Path $faultSource 'ProjectSystem.json'))
        Set-Content -LiteralPath (Join-Path $faultSource 'payload-marker.txt') -Value 'fault-payload' -Encoding utf8NoBOM
        $faultPreview = Get-ProjectSystemOperationPreview -SettingsPath $exSettings -ProjectId ([guid]$faultProj.ProjectId) -Kind Archive -ArchiveYear 2026
        Assert-True ($faultPreview.CanProceed) 'fault fixture archive preview must proceed'

        $module = Get-Module ProjectSystem
        & $module { $script:ProjectSystemLifecyclePostMoveHook = { param($p, $k) throw 'Injected post-move metadata failure' } }
        $faultThrew = $false
        try {
            Invoke-ProjectSystemOperation -SettingsPath $exSettings -Preview $faultPreview -Confirmed | Out-Null
        }
        catch {
            $faultThrew = ($_.Exception.Message -match 'Injected post-move metadata failure|Lifecycle operation failed')
        }
        finally {
            & $module { $script:ProjectSystemLifecyclePostMoveHook = $null }
        }
        Assert-True $faultThrew 'injected post-move failure must throw'
        Assert-True (Test-Path -LiteralPath $faultSource -PathType Container) 'rollback must restore source directory'
        $faultDest = $faultPreview.TargetPath
        Assert-True (-not (Test-Path -LiteralPath $faultDest)) 'rollback must remove destination'
        $faultIdentityAfter = [IO.File]::ReadAllBytes((Join-Path $faultSource 'ProjectSystem.json'))
        Assert-True ($faultIdentityAfter.Length -eq $faultIdentityBefore.Length) 'rollback must restore identity length'
        $identityBytesMatch = $true
        for ($i = 0; $i -lt $faultIdentityBefore.Length; $i++) {
            if ($faultIdentityAfter[$i] -ne $faultIdentityBefore[$i]) { $identityBytesMatch = $false; break }
        }
        Assert-True $identityBytesMatch 'rollback must restore exact identity bytes'
        Assert-True ((Get-Content -LiteralPath (Join-Path $faultSource 'payload-marker.txt') -Raw).Trim() -eq 'fault-payload') 'rollback must preserve payload marker'

        Write-Check -Name 'V1 lifecycle execute rename/archive/restore with metadata rollback' -Ok $true
    }
    catch {
        Write-Check -Name 'V1 lifecycle execute rename/archive/restore with metadata rollback' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 0o. V1 latest-only undo receipts ----------
    Write-Host '--- 0o. V1 latest undo ---'
    try {
        $unRoot = Join-Path $testRoot 'lifecycle-undo'
        $unSettingsDir = Join-Path $unRoot 'local-state'
        $unProjectRoot = Join-Path $unRoot 'projects'
        New-Item -ItemType Directory -Path $unSettingsDir -Force | Out-Null
        New-Item -ItemType Directory -Path $unProjectRoot -Force | Out-Null
        foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $unProjectRoot $coreName) -Force | Out-Null
        }
        $unSettings = Join-Path $unSettingsDir 'settings.json'
        $null = Initialize-ProjectSystemSettings -ProjectRoot $unProjectRoot -SettingsPath $unSettings

        $active = New-ProjectSystemProject -SettingsPath $unSettings -DisplayName 'Undo Active'
        $archive = Get-ProjectSystemOperationPreview -SettingsPath $unSettings -ProjectId ([guid]$active.ProjectId) -Kind Archive -ArchiveYear 2026
        $null = Invoke-ProjectSystemOperation -SettingsPath $unSettings -Preview $archive -Confirmed
        $undo = Get-ProjectSystemUndoState -SettingsPath $unSettings
        Assert-True ($undo.CanProceed -and $undo.Kind -eq 'Archive') 'latest archive receipt must be undoable'
        $null = Invoke-ProjectSystemUndo -SettingsPath $unSettings -Confirmed
        $back = @(Get-ProjectSystemProjects -SettingsPath $unSettings -View Active | Where-Object ProjectId -eq $active.ProjectId)
        Assert-True ($back.Count -eq 1) 'undo must restore active record'

        # Rename then undo
        $rename = Get-ProjectSystemOperationPreview -SettingsPath $unSettings -ProjectId ([guid]$active.ProjectId) -Kind Rename -DisplayName 'Undo Renamed'
        $null = Invoke-ProjectSystemOperation -SettingsPath $unSettings -Preview $rename -Confirmed
        $undo2 = Get-ProjectSystemUndoState -SettingsPath $unSettings
        Assert-True ($undo2.CanProceed -and $undo2.Kind -eq 'Rename') 'latest rename receipt must be undoable'
        $null = Invoke-ProjectSystemUndo -SettingsPath $unSettings -Confirmed
        $renamedBack = @(Get-ProjectSystemProjects -SettingsPath $unSettings -View Active | Where-Object ProjectId -eq $active.ProjectId)
        Assert-True ($renamedBack.Count -eq 1 -and $renamedBack[0].DisplayName -eq 'Undo Active') 'undo rename must restore displayName'

        # Identity-only rename (unprefixed manual register): sourcePath==targetPath must still be undoable.
        $manualDir = Join-Path (Join-Path $unProjectRoot '10-Active') 'ManualUnprefixedFolder'
        New-Item -ItemType Directory -Path $manualDir -Force | Out-Null
        $regPrev = Get-ProjectSystemRegistrationPreview -Path $manualDir -SettingsPath $unSettings
        Assert-True ($regPrev.Ok) "unprefixed registration preview must succeed: $(@($regPrev.Blockers) -join ' | ')"
        $null = Invoke-ProjectSystemRegistration `
            -Path $manualDir `
            -SettingsPath $unSettings `
            -ProjectId ([guid]$regPrev.ProposedProjectId) `
            -CreatedAt ([datetime]$regPrev.ProposedCreatedAt) `
            -Confirmed
        $manual = @(Get-ProjectSystemProjects -SettingsPath $unSettings -View Active | Where-Object {
                [IO.Path]::GetFullPath($_.Path).Equals([IO.Path]::GetFullPath($manualDir), [StringComparison]::OrdinalIgnoreCase)
            })
        Assert-True ($manual.Count -eq 1 -and $manual[0].IdentityState -eq 'Registered') 'manual unprefixed folder must register as Registered'
        $manualId = [guid]$manual[0].ProjectId
        $manualOrigDisplay = [string]$manual[0].DisplayName
        $manualOrigPath = [IO.Path]::GetFullPath($manual[0].Path)
        $identityRename = Get-ProjectSystemOperationPreview -SettingsPath $unSettings -ProjectId $manualId -Kind Rename -DisplayName 'Identity Only Renamed'
        Assert-True ($identityRename.CanProceed) "identity-only rename preview must proceed: $(@($identityRename.BlockingReasons) -join ' | ')"
        Assert-True (
            [IO.Path]::GetFullPath($identityRename.SourcePath).Equals(
                [IO.Path]::GetFullPath($identityRename.TargetPath),
                [StringComparison]::OrdinalIgnoreCase)
        ) 'unprefixed rename must keep the same physical path (identity-only)'
        $null = Invoke-ProjectSystemOperation -SettingsPath $unSettings -Preview $identityRename -Confirmed
        $afterIdRename = @(Get-ProjectSystemProjects -SettingsPath $unSettings -View Active | Where-Object ProjectId -eq $manualId)
        Assert-True ($afterIdRename.Count -eq 1 -and $afterIdRename[0].DisplayName -eq 'Identity Only Renamed') 'identity-only rename must update displayName'
        Assert-True (
            [IO.Path]::GetFullPath($afterIdRename[0].Path).Equals($manualOrigPath, [StringComparison]::OrdinalIgnoreCase)
        ) 'identity-only rename must not move the folder'
        $undoIdentity = Get-ProjectSystemUndoState -SettingsPath $unSettings
        Assert-True ($undoIdentity.CanProceed -and $undoIdentity.Kind -eq 'Rename') (
            "identity-only rename must be undoable; blockers=$(@($undoIdentity.BlockingReasons) -join ' | ')"
        )
        $null = Invoke-ProjectSystemUndo -SettingsPath $unSettings -Confirmed
        $manualRestored = @(Get-ProjectSystemProjects -SettingsPath $unSettings -View Active | Where-Object ProjectId -eq $manualId)
        Assert-True ($manualRestored.Count -eq 1) 'undo identity-only rename must keep project in catalog'
        Assert-True ($manualRestored[0].DisplayName -eq $manualOrigDisplay) 'undo identity-only rename must restore original displayName'
        Assert-True (
            [IO.Path]::GetFullPath($manualRestored[0].Path).Equals($manualOrigPath, [StringComparison]::OrdinalIgnoreCase)
        ) 'undo identity-only rename must keep physical path'

        # Two operations: only latest undoable
        $p1 = Get-ProjectSystemOperationPreview -SettingsPath $unSettings -ProjectId ([guid]$active.ProjectId) -Kind Archive -ArchiveYear 2026
        $null = Invoke-ProjectSystemOperation -SettingsPath $unSettings -Preview $p1 -Confirmed
        $p2 = Get-ProjectSystemOperationPreview -SettingsPath $unSettings -ProjectId ([guid]$active.ProjectId) -Kind Restore
        $null = Invoke-ProjectSystemOperation -SettingsPath $unSettings -Preview $p2 -Confirmed
        $latest = Get-ProjectSystemUndoState -SettingsPath $unSettings
        Assert-True ($latest.CanProceed -and $latest.Kind -eq 'Restore') 'only latest restore receipt must be undoable'

        # Stale receipt after external edit
        $editPath = (@(Get-ProjectSystemProjects -SettingsPath $unSettings -View Active | Where-Object ProjectId -eq $active.ProjectId))[0].Path
        Set-Content -LiteralPath (Join-Path $editPath 'ProjectSystem.json') -Value '{"schemaVersion":1,"projectId":"00000000-0000-0000-0000-000000000099","displayName":"Tampered","createdAt":"2026-01-01T00:00:00.0000000Z"}' -Encoding utf8NoBOM
        # Restore valid identity structure with same project id but different content to break hash
        $realId = [string]$active.ProjectId
        $tampered = @{
            schemaVersion = 1
            projectId     = $realId
            displayName   = 'Tampered'
            createdAt     = '2026-01-01T00:00:00.0000000Z'
        } | ConvertTo-Json
        [IO.File]::WriteAllText((Join-Path $editPath 'ProjectSystem.json'), $tampered + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
        $staleUndo = Get-ProjectSystemUndoState -SettingsPath $unSettings
        Assert-True (-not $staleUndo.CanProceed) 'external identity edit must block undo'
        $staleInvokeRejected = $false
        try {
            Invoke-ProjectSystemUndo -SettingsPath $unSettings -Confirmed | Out-Null
        }
        catch {
            $staleInvokeRejected = $true
        }
        Assert-True $staleInvokeRejected 'stale undo invoke must throw'
        $undoPath = Join-Path (Split-Path -Parent $unSettings) 'undo.json'
        Assert-True (Test-Path -LiteralPath $undoPath) 'rejected undo must leave receipt file'

        # Corrupt receipt
        Set-Content -LiteralPath $undoPath -Value '{bad' -Encoding utf8NoBOM
        $corrupt = Get-ProjectSystemUndoState -SettingsPath $unSettings
        Assert-True (-not $corrupt.CanProceed) 'corrupt receipt must be non-undoable'

        Write-Check -Name 'V1 latest-only undo receipts validate and reverse safely' -Ok $true
    }
    catch {
        Write-Check -Name 'V1 latest-only undo receipts validate and reverse safely' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 0p. V1 identity repair ----------
    Write-Host '--- 0p. V1 identity repair ---'
    try {
        $rpRoot = Join-Path $testRoot 'lifecycle-repair'
        $rpSettingsDir = Join-Path $rpRoot 'local-state'
        $rpProjectRoot = Join-Path $rpRoot 'projects'
        New-Item -ItemType Directory -Path $rpSettingsDir -Force | Out-Null
        New-Item -ItemType Directory -Path $rpProjectRoot -Force | Out-Null
        foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $rpProjectRoot $coreName) -Force | Out-Null
        }
        $rpSettings = Join-Path $rpSettingsDir 'settings.json'
        $null = Initialize-ProjectSystemSettings -ProjectRoot $rpProjectRoot -SettingsPath $rpSettings

        $damaged = New-ProjectSystemProject -SettingsPath $rpSettings -DisplayName 'Repair Me'
        $damagedId = [guid]$damaged.ProjectId
        $damagedPath = $damaged.Path
        $brokenPath = Join-Path $damagedPath 'ProjectSystem.broken.json'
        Set-Content -LiteralPath $brokenPath -Value 'older-broken-copy' -Encoding utf8NoBOM
        $currentBroken = '{not-json-current}'
        Set-Content -LiteralPath (Join-Path $damagedPath 'ProjectSystem.json') -Value $currentBroken -Encoding utf8NoBOM

        $repair = Get-ProjectSystemIdentityRepairPreview -SettingsPath $rpSettings -ProjectId $damagedId -RepairKind RecreateIdentity
        Assert-True ($repair.CanProceed) 'damaged project must produce recreate repair preview'
        $brokenBefore = Get-Content -LiteralPath $brokenPath -Raw
        Assert-True ($brokenBefore.Trim() -eq 'older-broken-copy') 'repair preview must not replace backup'

        # Inject new-identity write failure after backup replacement path begins.
        $module = Get-Module ProjectSystem
        & $module {
            $script:ProjectSystemIdentityRepairWriteOverride = {
                param($projectPath, $projectId, $displayName, $createdAt)
                throw 'Injected new identity write failure'
            }
        }
        $identityFailureThrown = $false
        try {
            Invoke-ProjectSystemIdentityRepair -SettingsPath $rpSettings -Preview $repair -Confirmed | Out-Null
        }
        catch {
            $identityFailureThrown = $_.Exception.Message -match 'Injected new identity write failure'
        }
        finally {
            & $module { $script:ProjectSystemIdentityRepairWriteOverride = $null }
        }
        # Re-preview after partial failure (backup may have been updated with current damage — allowed by plan).
        $identityNow = Get-Content -LiteralPath (Join-Path $damagedPath 'ProjectSystem.json') -Raw
        Assert-True ($identityFailureThrown) 'injected identity write failure must surface'
        Assert-True ($identityNow.Trim() -eq $currentBroken.Trim()) 'failed repair must retain current damaged identity'
        Assert-True ((@(Get-ChildItem -LiteralPath $damagedPath -Filter 'ProjectSystem.broken.json' -Force)).Count -eq 1) 'only one broken metadata backup is allowed'

        # Successful recreate
        $repair2 = Get-ProjectSystemIdentityRepairPreview -SettingsPath $rpSettings -ProjectId $damagedId -RepairKind RecreateIdentity
        Assert-True ($repair2.CanProceed) 'repair preview must proceed after failed attempt'
        $null = Invoke-ProjectSystemIdentityRepair -SettingsPath $rpSettings -Preview $repair2 -Confirmed
        $fixed = @(Get-ProjectSystemProjects -SettingsPath $rpSettings -View Active | Where-Object {
                [IO.Path]::GetFullPath($_.Path).Equals([IO.Path]::GetFullPath($damagedPath), [StringComparison]::OrdinalIgnoreCase)
            })
        Assert-True ($fixed.Count -eq 1) 'repaired project must reappear'
        Assert-True ($fixed[0].IdentityState -eq 'Registered') 'repair must yield Registered'
        Assert-True ($fixed[0].IsMutable) 'repaired project must be mutable'
        Assert-True ((@(Get-ChildItem -LiteralPath $damagedPath -Filter 'ProjectSystem.broken.json' -Force)).Count -le 1) 'at most one broken backup after success'
        $idObj = Get-Content -LiteralPath (Join-Path $damagedPath 'ProjectSystem.json') -Raw | ConvertFrom-Json
        $idProps = @($idObj.PSObject.Properties.Name | Sort-Object)
        Assert-True (($idProps -join '|') -eq 'createdAt|displayName|projectId|schemaVersion') 'portable identity must have exactly four V1 fields'

        # Future schema is open-only
        $future = New-ProjectSystemProject -SettingsPath $rpSettings -DisplayName 'Future Schema'
        $futureJson = @{
            schemaVersion = 99
            projectId     = [string]$future.ProjectId
            displayName   = 'Future Schema'
            createdAt     = '2026-01-01T00:00:00.0000000Z'
            extra         = 'x'
        } | ConvertTo-Json
        # Future schema detection requires schemaVersion > 1; extra fields may classify as Damaged.
        $futureOnly = '{"schemaVersion":99,"projectId":"' + [string]$future.ProjectId + '","displayName":"Future Schema","createdAt":"2026-01-01T00:00:00.0000000Z"}'
        [IO.File]::WriteAllText((Join-Path $future.Path 'ProjectSystem.json'), $futureOnly + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
        $futurePreview = Get-ProjectSystemIdentityRepairPreview -SettingsPath $rpSettings -ProjectId ([guid]$future.ProjectId) -RepairKind RecreateIdentity
        Assert-True (-not $futurePreview.CanProceed) 'future schema must block structural recreate'
        Assert-True ((@($futurePreview.BlockingReasons) -join ' ') -match 'open-only|Future') 'future schema blocking reason must mention open-only'

        Write-Check -Name 'V1 identity repair is explicit with single broken backup' -Ok $true
    }
    catch {
        Write-Check -Name 'V1 identity repair is explicit with single broken backup' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 0q. V1 templates catalog/preview/additive invoke ----------
    Write-Host '--- 0q. V1 templates ---'
    try {
        $tpRoot = Join-Path $testRoot 'templates-v1'
        $tpSettingsDir = Join-Path $tpRoot 'local-state'
        $tpProjectRoot = Join-Path $tpRoot 'projects'
        New-Item -ItemType Directory -Path $tpSettingsDir -Force | Out-Null
        New-Item -ItemType Directory -Path $tpProjectRoot -Force | Out-Null
        foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $tpProjectRoot $coreName) -Force | Out-Null
        }
        $tpSettings = Join-Path $tpSettingsDir 'settings.json'
        $null = Initialize-ProjectSystemSettings -ProjectRoot $tpProjectRoot -SettingsPath $tpSettings
        $null = Install-ProjectTemplates -RootPath $tpProjectRoot

        # Custom template content for additive tests
        $codeTpl = Join-Path (Join-Path $tpProjectRoot '_Templates') '代码'
        Set-Content -LiteralPath (Join-Path $codeTpl 'starter.md') -Value 'starter-from-template' -Encoding utf8NoBOM
        $docsDir = Join-Path $codeTpl 'docs'
        if (-not (Test-Path -LiteralPath $docsDir)) { New-Item -ItemType Directory -Path $docsDir -Force | Out-Null }
        Set-Content -LiteralPath (Join-Path $docsDir 'keep.txt') -Value 'template-keep' -Encoding utf8NoBOM

        $project = New-ProjectSystemProject -SettingsPath $tpSettings -DisplayName 'Template Target'
        # Existing file that must not be overwritten
        $docsInProj = Join-Path $project.Path 'docs'
        New-Item -ItemType Directory -Path $docsInProj -Force | Out-Null
        $existingFile = Join-Path $docsInProj 'keep.txt'
        Set-Content -LiteralPath $existingFile -Value 'user-keep' -Encoding utf8NoBOM
        $before = Get-Content -LiteralPath $existingFile -Raw

        $preview = Get-ProjectSystemTemplatePreview -SettingsPath $tpSettings -ProjectId ([guid]$project.ProjectId) -TemplateName '代码'
        Assert-True ($preview.CreateFiles -contains 'starter.md' -or @($preview.CreateFiles | Where-Object { $_ -eq 'starter.md' -or $_ -like '*starter.md' }).Count -gt 0) 'preview must plan starter.md'
        Assert-True ($preview.Skipped -contains 'docs\keep.txt' -or $preview.Skipped -contains 'docs/keep.txt') 'preview must skip existing docs\keep.txt'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $project.Path 'starter.md'))) 'template preview must not write starter.md'

        # Archive project with warning
        $archivedProj = New-ProjectSystemProject -SettingsPath $tpSettings -DisplayName 'Archived Template'
        $archPrev = Get-ProjectSystemOperationPreview -SettingsPath $tpSettings -ProjectId ([guid]$archivedProj.ProjectId) -Kind Archive -ArchiveYear 2026
        $null = Invoke-ProjectSystemOperation -SettingsPath $tpSettings -Preview $archPrev -Confirmed
        $archivePreview = Get-ProjectSystemTemplatePreview -SettingsPath $tpSettings -ProjectId ([guid]$archivedProj.ProjectId) -TemplateName '代码'
        Assert-True ($archivePreview.ProjectStatus -eq 'Archive') 'archive template preview status'
        Assert-True ($archivePreview.Warnings -contains '正在修改已归档项目；应用模板不会恢复项目或改变归档状态。') 'archive template warning'

        $result = Invoke-ProjectSystemTemplate -SettingsPath $tpSettings -Preview $preview -Confirmed
        Assert-True ((Get-Content -LiteralPath $existingFile -Raw) -eq $before) 'template apply must never overwrite existing file'
        Assert-True (Test-Path -LiteralPath (Join-Path $project.Path 'starter.md')) 'template apply must create missing starter.md'
        Assert-True ($result.Skipped -contains 'docs\keep.txt' -or $result.Skipped -contains 'docs/keep.txt' -or $result.Skipped -contains 'starter.md' -or -not $result.UndoCreated) 'skipped/undo contract'
        Assert-True (-not $result.UndoCreated) 'template apply must not create undo'

        $archiveBefore = @(Get-ProjectSystemProjects -SettingsPath $tpSettings -View Archive | Where-Object ProjectId -eq $archivedProj.ProjectId)[0]
        $archiveResult = Invoke-ProjectSystemTemplate -SettingsPath $tpSettings -Preview $archivePreview -Confirmed
        $archiveAfter = @(Get-ProjectSystemProjects -SettingsPath $tpSettings -View Archive | Where-Object ProjectId -eq $archivedProj.ProjectId)[0]
        Assert-True ($archiveAfter.Status -eq 'Archive') 'archive status must not change after template'
        Assert-True ($archiveAfter.Path.Equals($archiveBefore.Path, [StringComparison]::OrdinalIgnoreCase)) 'archive path must not change after template'
        Assert-True (-not $archiveResult.UndoCreated) 'archive template apply must not create undo'

        # Catalog legacy six
        $catalog = @(Get-ProjectSystemTemplateCatalog -SettingsPath $tpSettings)
        $legacyNames = @('代码', '写作', '设计', '研究', '学习', '混合')
        foreach ($n in $legacyNames) {
            $row = @($catalog | Where-Object Name -eq $n)
            Assert-True ($row.Count -eq 1) "catalog must include legacy template $n"
            Assert-True ($row[0].IsLegacy) "template $n must be marked IsLegacy"
            Assert-True ($row[0].IsEnabled) "template $n must be enabled"
        }

        # Custom bytes preserved in template after catalog
        $customTplBytes = Get-Content -LiteralPath (Join-Path $codeTpl 'starter.md') -Raw
        Assert-True ($customTplBytes.Trim() -eq 'starter-from-template') 'legacy template custom bytes must be preserved'

        Write-Check -Name 'V1 templates preview additive apply and preserve legacy catalog' -Ok $true
    }
    catch {
        Write-Check -Name 'V1 templates preview additive apply and preserve legacy catalog' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 0r. V1 home UI controls + SelfTest ----------
    Write-Host '--- 0r. V1 home UI ---'
    try {
        $uiRoot = Join-Path $testRoot 'home-ui'
        $uiSettingsDir = Join-Path $uiRoot 'local-state'
        $uiProjectRoot = Join-Path $uiRoot 'projects'
        New-Item -ItemType Directory -Path $uiSettingsDir -Force | Out-Null
        New-Item -ItemType Directory -Path $uiProjectRoot -Force | Out-Null
        foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $uiProjectRoot $coreName) -Force | Out-Null
        }
        $uiSettings = Join-Path $uiSettingsDir 'settings.json'
        $null = Initialize-ProjectSystemSettings -ProjectRoot $uiProjectRoot -SettingsPath $uiSettings
        $null = New-ProjectSystemProject -SettingsPath $uiSettings -DisplayName 'Home Listed'
        $homeArchived = New-ProjectSystemProject -SettingsPath $uiSettings -DisplayName 'Home Archived'
        $homeArchivePlan = Get-ProjectSystemOperationPreview -SettingsPath $uiSettings -ProjectId ([guid]$homeArchived.ProjectId) -Kind Archive -ArchiveYear 2026
        Assert-True $homeArchivePlan.CanProceed 'home UI archived fixture preview must proceed'
        $null = Invoke-ProjectSystemOperation -SettingsPath $uiSettings -Preview $homeArchivePlan -Confirmed

        $out = & pwsh -NoProfile -File $launcherPath -SelfTest -ProjectsRoot $uiProjectRoot -SettingsPath $uiSettings 2>&1 | Out-String
        $code = $LASTEXITCODE
        Assert-True ($code -eq 0) "SelfTest exit must be 0: $out"
        Assert-True ($out -match 'GUI_LOAD_OK=1') 'SelfTest GUI_LOAD_OK'
        Assert-True ($out -match 'HOME_CONTROLS_OK=1') 'SelfTest HOME_CONTROLS_OK'
        Assert-True ($out -match 'READY_PROJECT_CONTROLS_OK=1') 'SelfTest READY_PROJECT_CONTROLS_OK'
        Assert-True ($out -match 'HOME_SELECTION_MODEL_OK=1') 'visible list items must carry stable keys and their ProjectRecord'
        Assert-True ($out -match 'HOME_COMPILED_LIST_OK=1') 'visible list must use the compiled owner-drawn ProjectListBox'
        Assert-True ($out -match 'HOME_ACTION_STATE_OK=1') 'Active and Archive selections must expose only valid actions'
        Assert-True ($out -match 'HOME_TEMPLATE_OPTIONAL_OK=1') 'template selector must default to no template and update apply availability'
        Assert-True ($out -match 'RENAME_LAYOUT_OK=1') 'rename dialog controls must remain in bounds under DPI scaling'
        Assert-True ($out -match 'STATE_MODE=Ready') 'SelfTest Ready gate'

        # Structural: factory exposes home controls that only call public core (no direct Move-Item in launcher source for projects).
        $launcherSource = Get-Content -LiteralPath $launcherPath -Raw -Encoding UTF8
        Assert-True ($launcherSource -match 'Get-ProjectSystemProjects') 'launcher must call Get-ProjectSystemProjects'
        Assert-True ($launcherSource -match 'Get-ProjectSystemOperationPreview') 'launcher must call operation preview'
        Assert-True ($launcherSource -match 'Invoke-ProjectSystemOperation') 'launcher must call operation invoke'
        Assert-True ($launcherSource -match 'Get-ProjectSystemTemplateCatalog') 'launcher template selector must load the public core catalog'
        Assert-True ($launcherSource -match 'Get-ProjectSystemTemplatePreview') 'launcher must call template preview'
        Assert-True ($launcherSource -match 'Get-ProjectSystemIdentityRepairPreview') 'launcher must call repair preview'
        Assert-True ($launcherSource -notmatch 'Move-Item\s+-LiteralPath') 'launcher must not Move-Item project paths directly'
        Assert-True ($launcherSource -notmatch 'Move-ProjectToArchive|Move-ProjectToActive') 'visible home actions must not fall back to hidden legacy selections'
        Assert-True ($launcherSource -match 'New-Object ProjectSystemUi\.ProjectListBox') 'launcher must construct the compiled project list control'
        Assert-True ($launcherSource -notmatch '\$lstProjects\.Add_DrawItem') 'launcher must not run per-row drawing through a PowerShell event handler'

        $compiledListType = 'ProjectSystemUi.ProjectListBox' -as [type]
        $compiledItemType = 'ProjectSystemUi.ProjectListItem' -as [type]
        Assert-True ($null -ne $compiledListType -and $null -ne $compiledItemType) 'compiled project list types must load in the verification process'
        $drawList = [ProjectSystemUi.ProjectListBox]::new()
        $drawBitmap = $null
        $drawGraphics = $null
        try {
            $drawList.Size = [System.Drawing.Size]::new(900, 480)
            $drawList.ItemHeight = 32
            $drawList.Font = [System.Drawing.Font]::new('Microsoft YaHei UI', 14, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
            for ($i = 0; $i -lt 500; $i++) {
                $isArchive = ($i % 2) -eq 1
                $status = if ($isArchive) { 'Archive' } else { 'Active' }
                $record = [pscustomobject]@{ Status = $status; ProjectId = [guid]::NewGuid() }
                $item = [ProjectSystemUi.ProjectListItem]::new("性能项目 $i · $status", "id:$i", $record, $isArchive)
                [void]$drawList.Items.Add($item)
            }
            Assert-True (-not $drawList.Items[0].IsArchived -and $drawList.Items[1].IsArchived) 'compiled list items must preserve Active/Archive paint state'
            Assert-True ($drawList.ActiveTextColor -eq [System.Drawing.Color]::FromArgb(17, 24, 39)) 'Active rows must use the normal ink color'
            Assert-True ($drawList.ArchivedTextColor -eq [System.Drawing.Color]::FromArgb(107, 114, 128)) 'Archive rows must use muted text color'
            Assert-True ($drawList.SelectionFillColor -eq [System.Drawing.Color]::FromArgb(227, 235, 253)) 'selected rows must preserve the rounded pale-blue fill'
            Assert-True ($drawList.SelectionTextColor -eq [System.Drawing.Color]::FromArgb(30, 64, 175)) 'selected rows must preserve blue text'

            $drawBitmap = [System.Drawing.Bitmap]::new(900, 32)
            $drawGraphics = [System.Drawing.Graphics]::FromImage($drawBitmap)
            $bounds = [System.Drawing.Rectangle]::new(0, 0, 900, 32)
            foreach ($case in @(
                    @{ Index = 0; State = [System.Windows.Forms.DrawItemState]::None },
                    @{ Index = 0; State = [System.Windows.Forms.DrawItemState]::Selected },
                    @{ Index = 1; State = [System.Windows.Forms.DrawItemState]::None },
                    @{ Index = 1; State = [System.Windows.Forms.DrawItemState]::Selected }
                )) {
                $drawList.DrawProjectItem($drawGraphics, $bounds, $case.Index, $case.State)
            }

            [GC]::Collect()
            [GC]::WaitForPendingFinalizers()
            [GC]::Collect()
            $allocatedBefore = [GC]::GetAllocatedBytesForCurrentThread()
            $drawWatch = [Diagnostics.Stopwatch]::StartNew()
            for ($i = 0; $i -lt 2000; $i++) {
                $state = if (($i % 4) -eq 0) { [System.Windows.Forms.DrawItemState]::Selected } else { [System.Windows.Forms.DrawItemState]::None }
                $drawList.DrawProjectItem($drawGraphics, $bounds, ($i % 500), $state)
            }
            $drawWatch.Stop()
            $allocatedMb = ([GC]::GetAllocatedBytesForCurrentThread() - $allocatedBefore) / 1MB
            Assert-True ($drawWatch.ElapsedMilliseconds -lt 1500) "compiled list drawing must remain responsive; elapsed=$($drawWatch.ElapsedMilliseconds)ms"
            Assert-True ($allocatedMb -lt 64) "compiled list drawing must avoid PowerShell-level allocation churn; allocated=$([Math]::Round($allocatedMb, 1))MB"
        }
        finally {
            if ($null -ne $drawGraphics) { $drawGraphics.Dispose() }
            if ($null -ne $drawBitmap) { $drawBitmap.Dispose() }
            $drawList.Dispose()
        }

        $busyParseTokens = $null
        $busyParseErrors = $null
        $busyLauncherAst = [System.Management.Automation.Language.Parser]::ParseInput(
            $launcherSource,
            [ref]$busyParseTokens,
            [ref]$busyParseErrors
        )
        Assert-True ($busyParseErrors.Count -eq 0) 'launcher source must parse before busy helper verification'
        $busyHelperAst = $busyLauncherAst.Find({
                param($Node)
                $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                    $Node.Name -eq 'Invoke-LauncherBusyAction'
            }, $true)
        Assert-True ($null -ne $busyHelperAst) 'launcher must define the synchronous busy-state helper'
        Invoke-Expression $busyHelperAst.Extent.Text
        $busyForm = [System.Windows.Forms.Form]::new()
        $busyStatus = [System.Windows.Forms.Label]::new()
        $busyButton = [System.Windows.Forms.Button]::new()
        try {
            $busyButton.Enabled = $true
            $busySetStatus = { param($Text, $Kind) $busyStatus.Text = $Text }.GetNewClosure()
            $busyResult = Invoke-LauncherBusyAction -Form $busyForm -StatusLabel $busyStatus -Button $busyButton -SetStatus $busySetStatus -StatusText '正在准备测试……' -Action {
                Assert-True ($busyStatus.Text -eq '正在准备测试……') 'busy status must be visible before the synchronous action starts'
                Assert-True (-not $busyButton.Enabled) 'busy action must disable its trigger before work starts'
                Assert-True ($busyForm.UseWaitCursor -and $busyForm.Cursor -eq [System.Windows.Forms.Cursors]::WaitCursor) 'busy action must expose a wait cursor before work starts'
                'BUSY_OK'
            }.GetNewClosure()
            Assert-True ($busyResult -eq 'BUSY_OK') 'busy helper must return the action result'
            Assert-True ($busyButton.Enabled -and -not $busyForm.UseWaitCursor) 'busy helper must restore controls after success'

            $busyThrew = $false
            try {
                $null = Invoke-LauncherBusyAction -Form $busyForm -StatusLabel $busyStatus -Button $busyButton -SetStatus $busySetStatus -StatusText '正在失败测试……' -Action {
                    Assert-True (-not $busyButton.Enabled -and $busyForm.UseWaitCursor) 'failure path must enter busy state before work starts'
                    throw 'injected busy failure'
                }.GetNewClosure()
            }
            catch {
                $busyThrew = $_.Exception.Message -match 'injected busy failure'
            }
            Assert-True $busyThrew 'busy helper must propagate action failures'
            Assert-True ($busyButton.Enabled -and -not $busyForm.UseWaitCursor -and $busyForm.Cursor -ne [System.Windows.Forms.Cursors]::WaitCursor) 'busy helper must restore controls after failure'
            $busyStatus.Text = '最终结果'
            Assert-True ($busyStatus.Text -eq '最终结果') 'busy helper must not overwrite later final status text'
        }
        finally {
            $busyForm.Dispose()
        }

        Write-Check -Name 'V1 home UI SelfTest and core-only callbacks structure' -Ok $true -Detail "exit=$code drawMs=$($drawWatch.ElapsedMilliseconds) allocMB=$([Math]::Round($allocatedMb, 1))"
    }
    catch {
        Write-Check -Name 'V1 home UI SelfTest and core-only callbacks structure' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 0s. V1 distribution: setup/update/diagnostics/uninstall ----------
    Write-Host '--- 0s. V1 distribution ---'
    try {
        $distRoot = Join-Path $testRoot 'distribution-v1'
        $distProgram = Join-Path $distRoot 'program'
        $distDesktop = Join-Path $distRoot 'desktop'
        $distLocal = Join-Path $distRoot 'local-state'
        $distProjects = Join-Path $distRoot 'projects'
        $distBackup = Join-Path $distRoot 'backup'
        New-Item -ItemType Directory -Path $distProgram, $distDesktop, $distLocal, $distProjects, $distBackup -Force | Out-Null
        foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $distProjects $coreName) -Force | Out-Null
        }

        # Stage a minimal program copy for install/update/uninstall.
        # Use module directory as source of truth — earlier tests may rebind $ProgramRoot.
        $distSourceRoot = Split-Path -Parent $modulePath
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $distProgram 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $distSourceRoot 'src') -Destination (Join-Path $distProgram 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $distProgram 'ProjectLauncher.ps1') -Force
        Copy-Item -LiteralPath $installerPath -Destination (Join-Path $distProgram 'Install-ProjectSystem.ps1') -Force
        $setupCmd = Join-Path $distSourceRoot 'Setup.cmd'
        Assert-True (Test-Path -LiteralPath $setupCmd) 'Setup.cmd must exist'
        $setupText = Get-Content -LiteralPath $setupCmd -Raw
        Assert-True ($setupText -match 'pwsh') 'Setup.cmd must detect/hand off to pwsh'

        $distInstaller = Join-Path $distProgram 'Install-ProjectSystem.ps1'
        $installProc = Start-Process -FilePath 'pwsh' -ArgumentList @(
            '-NoProfile', '-File', $distInstaller,
            '-ProjectsRoot', $distProjects,
            '-ProgramRoot', $distProgram,
            '-DesktopPath', $distDesktop,
            '-LocalStateRoot', $distLocal,
            '-Confirmed'
        ) -Wait -PassThru -NoNewWindow
        Assert-True ($installProc.ExitCode -eq 0) "installer exit must be 0, was $($installProc.ExitCode)"
        Assert-True (Test-Path -LiteralPath (Join-Path $distDesktop 'ProjectSystem.lnk')) 'ProjectSystem.lnk'
        Assert-True (Test-Path -LiteralPath (Join-Path $distDesktop '正在进行的项目.lnk')) '正在进行的项目.lnk'
        Assert-True (Test-Path -LiteralPath (Join-Path $distDesktop '项目收件箱.lnk')) '项目收件箱.lnk'
        $distSettings = Join-Path $distLocal 'settings.json'
        Assert-True (Test-Path -LiteralPath $distSettings) 'settings from LocalStateRoot'

        Import-Module (Join-Path $distProgram 'ProjectSystem.psm1') -Force
        $proj = New-ProjectSystemProject -SettingsPath $distSettings -DisplayName 'Dist Sentinel'
        $sentinel = Join-Path $proj.Path 'sentinel.txt'
        Set-Content -LiteralPath $sentinel -Value 'project-bytes' -Encoding utf8NoBOM
        $beforeHash = (Get-FileHash -LiteralPath $sentinel -Algorithm SHA256).Hash

        $preview = Get-ProjectSystemDiagnosticPreview -LocalStateRoot $distLocal -HideProjectNames
        Assert-True ($preview.Text -notmatch [regex]::Escape($env:USERPROFILE)) 'diagnostics must redact user profile'
        Assert-True ($preview.Text -match 'Mode:') 'diagnostics must include mode'

        $updater = Join-Path $distSourceRoot 'Update-ProjectSystem.ps1'
        Assert-True (Test-Path -LiteralPath $updater) 'Update-ProjectSystem.ps1 must exist'
        $updProc = Start-Process -FilePath 'pwsh' -ArgumentList @(
            '-NoProfile', '-File', $updater,
            '-ProgramRoot', $distProgram,
            '-LocalStateRoot', $distLocal,
            '-BackupRoot', $distBackup,
            '-Confirm'
        ) -Wait -PassThru -NoNewWindow
        Assert-True ($updProc.ExitCode -eq 0) "updater exit must be 0, was $($updProc.ExitCode)"
        Assert-True ((Get-FileHash -LiteralPath $sentinel -Algorithm SHA256).Hash -eq $beforeHash) 'update must not touch project sentinel'
        $progBackups = @(Get-ChildItem -LiteralPath $distBackup -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'program-*' })
        Assert-True ($progBackups.Count -gt 0) 'updater must create program backup'

        $uninstaller = Join-Path $distSourceRoot 'Uninstall-ProjectSystem.ps1'
        Assert-True (Test-Path -LiteralPath $uninstaller) 'Uninstall-ProjectSystem.ps1 must exist'
        $null = & pwsh -NoProfile -File $uninstaller -ProgramRoot $distProgram -DesktopPath $distDesktop -LocalStateRoot $distLocal 2>&1 | Out-String
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $distDesktop 'ProjectSystem.lnk'))) 'uninstall removes ProjectSystem.lnk when verified'
        Assert-True (Test-Path -LiteralPath $distProgram) 'uninstall keeps program root by default'
        Assert-True (Test-Path -LiteralPath $distLocal) 'uninstall keeps local state by default'
        Assert-True (Test-Path -LiteralPath $sentinel) 'uninstall must not delete project files'
        Assert-True ((Get-FileHash -LiteralPath $sentinel -Algorithm SHA256).Hash -eq $beforeHash) 'uninstall must not alter project bytes'

        $readme = Get-Content -LiteralPath (Join-Path $distSourceRoot 'README.md') -Raw -Encoding UTF8
        foreach ($needle in @(
                'PowerShell 7', 'Windows 11', 'NTFS', 'LOCALAPPDATA', 'settings.json',
                '归档不是备份', '删除', '自动导入', '根迁移', '遥测', '收件箱', '撤销'
            )) {
            Assert-True ($readme -match [regex]::Escape($needle) -or $readme -match $needle) "README must disclose: $needle"
        }

        # Restore sole worktree module for remaining tests (avoid dual ProjectSystem modules).
        Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
        Import-Module $modulePath -Force

        Write-Check -Name 'V1 distribution setup update diagnostics uninstall on injected paths' -Ok $true
    }
    catch {
        Write-Check -Name 'V1 distribution setup update diagnostics uninstall on injected paths' -Ok $false -Detail $_.Exception.Message
        Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
        Import-Module $modulePath -Force -ErrorAction SilentlyContinue
    }

    # ---------- 0t. V1 final acceptance safety: uninstall DeleteLocalState boundaries ----------
    Write-Host '--- 0t. Uninstall DeleteLocalState path safety ---'
    try {
        $usRoot = Join-Path $testRoot 'uninstall-safety'
        $usProgram = Join-Path $usRoot 'program'
        $usDesktop = Join-Path $usRoot 'desktop'
        $usTree = Join-Path $usRoot 'tree'
        # LocalStateRoot is ANCESTOR of ProjectRoot (the critical bug case)
        $usLocal = $usTree
        $usProjects = Join-Path $usTree 'projects'
        New-Item -ItemType Directory -Path $usProgram, $usDesktop, $usLocal, $usProjects -Force | Out-Null
        foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $usProjects $coreName) -Force | Out-Null
        }
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $usProgram 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path (Split-Path -Parent $modulePath) 'src') -Destination (Join-Path $usProgram 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $usProgram 'ProjectLauncher.ps1') -Force

        $usSettings = Join-Path $usLocal 'settings.json'
        Import-Module (Join-Path $usProgram 'ProjectSystem.psm1') -Force
        $null = Initialize-ProjectSystemSettings -ProjectRoot $usProjects -SettingsPath $usSettings
        $proj = New-ProjectSystemProject -SettingsPath $usSettings -DisplayName 'Uninstall Sentinel'
        $sentinel = Join-Path $proj.Path 'sentinel.txt'
        Set-Content -LiteralPath $sentinel -Value 'keep-project-bytes' -Encoding utf8NoBOM
        $sentinelHash = (Get-FileHash -LiteralPath $sentinel -Algorithm SHA256).Hash

        $uninstaller = Join-Path (Split-Path -Parent $modulePath) 'Uninstall-ProjectSystem.ps1'
        $refused = $false
        $refuseMsg = ''
        try {
            $null = & pwsh -NoProfile -File $uninstaller `
                -ProgramRoot $usProgram `
                -DesktopPath $usDesktop `
                -LocalStateRoot $usLocal `
                -DeleteLocalState 2>&1
            if ($LASTEXITCODE -ne 0) { $refused = $true; $refuseMsg = 'exit nonzero' }
        }
        catch {
            $refused = $true
            $refuseMsg = $_.Exception.Message
        }
        # Also capture stderr from failed script via process
        $proc = Start-Process -FilePath 'pwsh' -ArgumentList @(
            '-NoProfile', '-File', $uninstaller,
            '-ProgramRoot', $usProgram,
            '-DesktopPath', $usDesktop,
            '-LocalStateRoot', $usLocal,
            '-DeleteLocalState'
        ) -Wait -PassThru -NoNewWindow -RedirectStandardError (Join-Path $usRoot 'unerr.txt') -RedirectStandardOutput (Join-Path $usRoot 'unout.txt')
        Assert-True ($proc.ExitCode -ne 0) "DeleteLocalState when LocalState is ancestor of ProjectRoot must refuse (exit=$($proc.ExitCode))"
        Assert-True (Test-Path -LiteralPath $sentinel -PathType Leaf) 'project sentinel must survive refused DeleteLocalState'
        Assert-True ((Get-FileHash -LiteralPath $sentinel -Algorithm SHA256).Hash -eq $sentinelHash) 'project sentinel hash must be unchanged'
        Assert-True (Test-Path -LiteralPath $usLocal) 'LocalStateRoot must not be deleted on refuse'
        Assert-True (Test-Path -LiteralPath $usProjects) 'ProjectRoot must not be deleted on refuse'
        Assert-True (Test-Path -LiteralPath $usProgram) 'ProgramRoot must remain'

        # Equal ProjectRoot == LocalStateRoot
        $eqLocal = Join-Path $usRoot 'eq-local-is-project'
        New-Item -ItemType Directory -Path $eqLocal -Force | Out-Null
        foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $eqLocal $coreName) -Force | Out-Null
        }
        $eqSettings = Join-Path $eqLocal 'settings.json'
        # Cannot put settings inside project root easily for Ready - use settings beside with project = eqLocal
        # Actually if LocalStateRoot == ProjectRoot, settings.json would be under project. Initialize may work.
        $eqSettingsPath = Join-Path $eqLocal 'settings.json'
        $null = Initialize-ProjectSystemSettings -ProjectRoot $eqLocal -SettingsPath $eqSettingsPath
        $eqSent = Join-Path (Join-Path $eqLocal '10-Active') 'keep.txt'
        New-Item -ItemType Directory -Path (Split-Path $eqSent) -Force | Out-Null
        Set-Content -LiteralPath $eqSent -Value 'eq-bytes' -Encoding utf8NoBOM
        $eqHash = (Get-FileHash -LiteralPath $eqSent -Algorithm SHA256).Hash
        $procEq = Start-Process -FilePath 'pwsh' -ArgumentList @(
            '-NoProfile', '-File', $uninstaller,
            '-ProgramRoot', $usProgram,
            '-DesktopPath', $usDesktop,
            '-LocalStateRoot', $eqLocal,
            '-DeleteLocalState'
        ) -Wait -PassThru -NoNewWindow
        Assert-True ($procEq.ExitCode -ne 0) 'DeleteLocalState must refuse when LocalStateRoot equals ProjectRoot'
        Assert-True (Test-Path -LiteralPath $eqSent) 'equal-root sentinel must survive'
        Assert-True ((Get-FileHash -LiteralPath $eqSent -Algorithm SHA256).Hash -eq $eqHash) 'equal-root sentinel hash unchanged'

        # Trailing separator / case: LocalStateRoot with trailing slash still refuses as ancestor
        $usLocalSlash = $usLocal + [IO.Path]::DirectorySeparatorChar
        $procSlash = Start-Process -FilePath 'pwsh' -ArgumentList @(
            '-NoProfile', '-File', $uninstaller,
            '-ProgramRoot', $usProgram,
            '-DesktopPath', $usDesktop,
            '-LocalStateRoot', $usLocalSlash,
            '-DeleteLocalState'
        ) -Wait -PassThru -NoNewWindow
        Assert-True ($procSlash.ExitCode -ne 0) 'trailing-separator LocalStateRoot ancestor must still refuse'
        Assert-True ((Get-FileHash -LiteralPath $sentinel -Algorithm SHA256).Hash -eq $sentinelHash) 'sentinel hash unchanged after slash variant'

        Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
        Import-Module $modulePath -Force
        Write-Check -Name 'V1 uninstall DeleteLocalState refuses project-related paths with zero deletes' -Ok $true
    }
    catch {
        Write-Check -Name 'V1 uninstall DeleteLocalState refuses project-related paths with zero deletes' -Ok $false -Detail $_.Exception.Message
        Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
        Import-Module $modulePath -Force -ErrorAction SilentlyContinue
    }

    # ---------- 0u. V1 uninstall exact shortcut ownership contract ----------
    Write-Host '--- 0u. Uninstall exact shortcut contract ---'
    try {
        $scRoot = Join-Path $testRoot 'shortcut-safety'
        $scProgram = Join-Path $scRoot 'program'
        $scDesktop = Join-Path $scRoot 'desktop'
        $scLocal = Join-Path $scRoot 'local-state'
        $scProjects = Join-Path $scRoot 'projects'
        New-Item -ItemType Directory -Path $scProgram, $scDesktop, $scLocal, $scProjects -Force | Out-Null
        foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $scProjects $coreName) -Force | Out-Null
        }
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $scProgram 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path (Split-Path -Parent $modulePath) 'src') -Destination (Join-Path $scProgram 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $scProgram 'ProjectLauncher.ps1') -Force
        Copy-Item -LiteralPath $installerPath -Destination (Join-Path $scProgram 'Install-ProjectSystem.ps1') -Force

        $scInstall = Start-Process -FilePath 'pwsh' -ArgumentList @(
            '-NoProfile', '-File', (Join-Path $scProgram 'Install-ProjectSystem.ps1'),
            '-ProjectsRoot', $scProjects,
            '-ProgramRoot', $scProgram,
            '-DesktopPath', $scDesktop,
            '-LocalStateRoot', $scLocal,
            '-Confirmed'
        ) -Wait -PassThru -NoNewWindow
        Assert-True ($scInstall.ExitCode -eq 0) "install for shortcut fixture exit=$($scInstall.ExitCode)"

        # Foreign ProjectSystem.lnk: notepad target, Arguments contain ProgramRoot only
        $foreignPath = Join-Path $scDesktop 'ProjectSystem.lnk'
        Assert-True (Test-Path -LiteralPath $foreignPath) 'owned shortcut must exist before foreign overwrite test'
        # Replace with foreign signature
        $shell = New-Object -ComObject WScript.Shell
        $foreign = $shell.CreateShortcut($foreignPath)
        $foreign.TargetPath = "$env:SystemRoot\System32\notepad.exe"
        $foreign.Arguments = "notes about $scProgram"
        $foreign.WorkingDirectory = $env:SystemRoot
        $foreign.Description = 'External unrelated shortcut'
        $foreign.Save()
        $foreignBytes = [IO.File]::ReadAllBytes($foreignPath)
        $foreignHash = (Get-FileHash -LiteralPath $foreignPath -Algorithm SHA256).Hash

        $uninstaller = Join-Path (Split-Path -Parent $modulePath) 'Uninstall-ProjectSystem.ps1'
        $unOut = & pwsh -NoProfile -File $uninstaller `
            -ProgramRoot $scProgram `
            -DesktopPath $scDesktop `
            -LocalStateRoot $scLocal 2>&1 | Out-String
        Assert-True (Test-Path -LiteralPath $foreignPath) 'foreign ProjectSystem.lnk must be retained'
        Assert-True ((Get-FileHash -LiteralPath $foreignPath -Algorithm SHA256).Hash -eq $foreignHash) 'foreign shortcut bytes/hash must be unchanged'
        $afterBytes = [IO.File]::ReadAllBytes($foreignPath)
        Assert-True ($afterBytes.Length -eq $foreignBytes.Length) 'foreign shortcut length unchanged'
        $same = $true
        for ($i = 0; $i -lt $foreignBytes.Length; $i++) {
            if ($afterBytes[$i] -ne $foreignBytes[$i]) { $same = $false; break }
        }
        Assert-True $same 'foreign shortcut exact bytes unchanged'

        # Owned Active/Inbox shortcuts should still be removable when signatures match —
        # reinstall owned ProjectSystem.lnk and prove it is removed.
        $pwshPath = (Get-Command pwsh.exe).Source
        $launcherSc = Join-Path $scProgram 'ProjectLauncher.ps1'
        $settingsSc = Join-Path $scLocal 'settings.json'
        $owned = $shell.CreateShortcut($foreignPath)
        $owned.TargetPath = $pwshPath
        $owned.Arguments = "-NoProfile -WindowStyle Hidden -File `"$launcherSc`" -SettingsPath `"$settingsSc`""
        $owned.WorkingDirectory = $scProgram
        $owned.Description = '打开 ProjectSystem 项目系统'
        $owned.Save()
        $un2 = & pwsh -NoProfile -File $uninstaller `
            -ProgramRoot $scProgram `
            -DesktopPath $scDesktop `
            -LocalStateRoot $scLocal 2>&1 | Out-String
        Assert-True (-not (Test-Path -LiteralPath $foreignPath)) 'exact-match ProjectSystem.lnk must be removed'

        Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
        Import-Module $modulePath -Force
        Write-Check -Name 'V1 uninstall removes only exact installer-contract shortcuts' -Ok $true
    }
    catch {
        Write-Check -Name 'V1 uninstall removes only exact installer-contract shortcuts' -Ok $false -Detail $_.Exception.Message
        Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
        Import-Module $modulePath -Force -ErrorAction SilentlyContinue
    }

    # ---------- 0v. V1 update staging publish rollback ----------
    Write-Host '--- 0v. Update staging publish rollback ---'
    try {
        $upRoot = Join-Path $testRoot 'update-safety'
        $upProgram = Join-Path $upRoot 'program'
        $upLocal = Join-Path $upRoot 'local-state'
        $upProjects = Join-Path $upRoot 'projects'
        $upBackup = Join-Path $upRoot 'backup'
        $upSource = Join-Path $upRoot 'source-program'
        New-Item -ItemType Directory -Path $upProgram, $upLocal, $upProjects, $upBackup, $upSource -Force | Out-Null
        foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $upProjects $coreName) -Force | Out-Null
        }

        $srcRoot = Split-Path -Parent $modulePath
        # Seed program with current tree
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $upProgram 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $srcRoot 'src') -Destination (Join-Path $upProgram 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $upProgram 'ProjectLauncher.ps1') -Force
        Set-Content -LiteralPath (Join-Path $upProgram 'OLD-MARKER.txt') -Value 'old-program' -Encoding utf8NoBOM

        # Source program with updated marker and same structure (src folder present)
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $upSource 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $srcRoot 'src') -Destination (Join-Path $upSource 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $upSource 'ProjectLauncher.ps1') -Force
        Set-Content -LiteralPath (Join-Path $upSource 'UPDATE-MARKER.txt') -Value 'new-program-content' -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $upSource 'src\Core\UPDATE-CORE.txt') -Value 'core-new' -Encoding utf8NoBOM

        $upSettings = Join-Path $upLocal 'settings.json'
        Import-Module (Join-Path $upProgram 'ProjectSystem.psm1') -Force
        $null = Initialize-ProjectSystemSettings -ProjectRoot $upProjects -SettingsPath $upSettings
        $upProj = New-ProjectSystemProject -SettingsPath $upSettings -DisplayName 'Update Project Sentinel'
        $upSent = Join-Path $upProj.Path 'project-sentinel.txt'
        Set-Content -LiteralPath $upSent -Value 'project-untouched' -Encoding utf8NoBOM
        $upSentHash = (Get-FileHash -LiteralPath $upSent -Algorithm SHA256).Hash

        $updater = Join-Path $srcRoot 'Update-ProjectSystem.ps1'
        $updProc = Start-Process -FilePath 'pwsh' -ArgumentList @(
            '-NoProfile', '-File', $updater,
            '-ProgramRoot', $upProgram,
            '-LocalStateRoot', $upLocal,
            '-BackupRoot', $upBackup,
            '-SourceProgramRoot', $upSource,
            '-Confirm'
        ) -Wait -PassThru -NoNewWindow
        Assert-True ($updProc.ExitCode -eq 0) "successful update exit must be 0, was $($updProc.ExitCode)"
        Assert-True (Test-Path -LiteralPath (Join-Path $upProgram 'UPDATE-MARKER.txt')) 'UPDATE-MARKER must land at ProgramRoot root'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path (Join-Path $upProgram 'src') 'src'))) 'update must not nest src\src'
        Assert-True (Test-Path -LiteralPath (Join-Path $upProgram 'src\Core\UPDATE-CORE.txt')) 'source src content must land under ProgramRoot\src'
        Assert-True ((Get-Content -LiteralPath (Join-Path $upProgram 'UPDATE-MARKER.txt') -Raw).Trim() -eq 'new-program-content') 'live marker content must match source'
        Assert-True ((Get-FileHash -LiteralPath $upSent -Algorithm SHA256).Hash -eq $upSentHash) 'update must not touch project sentinel'

        # Failure + exact rollback: inject bad module after staging by using a source that fails verification
        # Capture pre-update manifest, run update with source that has module then post-publish hook simulation:
        # Use source that overwrites module with invalid, then import fails → rollback.
        $preProgFiles = @(Get-ChildItem -LiteralPath $upProgram -Recurse -File -Force | ForEach-Object {
                $rel = $_.FullName.Substring((Join-Path $upProgram '').TrimEnd('\', '/').Length).TrimStart('\', '/')
                if (-not $rel) { $rel = $_.Name }
                # recompute
                $rootN = [IO.Path]::GetFullPath($upProgram).TrimEnd('\', '/')
                $fullN = [IO.Path]::GetFullPath($_.FullName)
                $r = $fullN.Substring($rootN.Length).TrimStart('\', '/')
                [pscustomobject]@{ Rel = $r; Hash = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash }
            })
        $preMap = @{}
        foreach ($f in $preProgFiles) { $preMap[$f.Rel] = $f.Hash }

        $badSource = Join-Path $upRoot 'bad-source'
        New-Item -ItemType Directory -Path $badSource -Force | Out-Null
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $badSource 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $srcRoot 'src') -Destination (Join-Path $badSource 'src') -Recurse -Force
        # Make module invalid so Import-Module fails after publish
        Set-Content -LiteralPath (Join-Path $badSource 'ProjectSystem.psm1') -Value 'this is not valid powershell {{{' -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $badSource 'NEW-FILE.txt') -Value 'should-vanish-on-rollback' -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $badSource 'UPDATE-MARKER.txt') -Value 'bad-marker' -Encoding utf8NoBOM

        $failBackup = Join-Path $upRoot 'backup-fail'
        $failProc = Start-Process -FilePath 'pwsh' -ArgumentList @(
            '-NoProfile', '-File', $updater,
            '-ProgramRoot', $upProgram,
            '-LocalStateRoot', $upLocal,
            '-BackupRoot', $failBackup,
            '-SourceProgramRoot', $badSource,
            '-Confirm'
        ) -Wait -PassThru -NoNewWindow
        Assert-True ($failProc.ExitCode -ne 0) "failed update must exit non-zero (exit=$($failProc.ExitCode))"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $upProgram 'NEW-FILE.txt'))) 'NEW-FILE.txt must vanish after failed update rollback'
        # Manifest equality: every pre file hash restored
        foreach ($kv in $preMap.GetEnumerator()) {
            $p = Join-Path $upProgram $kv.Key
            Assert-True (Test-Path -LiteralPath $p -PathType Leaf) "rollback must restore $($kv.Key)"
            Assert-True ((Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash -eq $kv.Value) "rollback hash must match for $($kv.Key)"
        }
        # No extra ordinary files beyond pre map
        $postFiles = @(Get-ChildItem -LiteralPath $upProgram -Recurse -File -Force | ForEach-Object {
                $rootN = [IO.Path]::GetFullPath($upProgram).TrimEnd('\', '/')
                $fullN = [IO.Path]::GetFullPath($_.FullName)
                $fullN.Substring($rootN.Length).TrimStart('\', '/')
            })
        foreach ($pf in $postFiles) {
            Assert-True ($preMap.ContainsKey($pf)) "rollback left unexpected file: $pf"
        }
        Assert-True ((Get-FileHash -LiteralPath $upSent -Algorithm SHA256).Hash -eq $upSentHash) 'failed update must not touch project'

        # Overlap refuse before write
        $overlapBackup = $upProgram  # BackupRoot equals ProgramRoot
        $overlapProc = Start-Process -FilePath 'pwsh' -ArgumentList @(
            '-NoProfile', '-File', $updater,
            '-ProgramRoot', $upProgram,
            '-LocalStateRoot', $upLocal,
            '-BackupRoot', $overlapBackup,
            '-SourceProgramRoot', $upSource,
            '-Confirm'
        ) -Wait -PassThru -NoNewWindow
        Assert-True ($overlapProc.ExitCode -ne 0) 'overlapping BackupRoot/ProgramRoot must refuse before write'

        Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
        Import-Module $modulePath -Force
        Write-Check -Name 'V1 update stages without nesting and rolls back exact program manifest' -Ok $true
    }
    catch {
        Write-Check -Name 'V1 update stages without nesting and rolls back exact program manifest' -Ok $false -Detail $_.Exception.Message
        Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
        Import-Module $modulePath -Force -ErrorAction SilentlyContinue
    }

    # ---------- 0w. V1 template TOCTOU no-replace publish ----------
    Write-Host '--- 0w. Template race no-replace ---'
    try {
        $trRoot = Join-Path $testRoot 'template-race'
        $trSettingsDir = Join-Path $trRoot 'local-state'
        $trProjectRoot = Join-Path $trRoot 'projects'
        New-Item -ItemType Directory -Path $trSettingsDir -Force | Out-Null
        New-Item -ItemType Directory -Path $trProjectRoot -Force | Out-Null
        foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $trProjectRoot $coreName) -Force | Out-Null
        }
        $trSettings = Join-Path $trSettingsDir 'settings.json'
        Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
        Import-Module $modulePath -Force
        $null = Initialize-ProjectSystemSettings -ProjectRoot $trProjectRoot -SettingsPath $trSettings
        $null = Install-ProjectTemplates -RootPath $trProjectRoot

        $codeTpl = Join-Path (Join-Path $trProjectRoot '_Templates') '代码'
        $raceRel = 'race-target.txt'
        Set-Content -LiteralPath (Join-Path $codeTpl $raceRel) -Value 'template-bytes' -Encoding utf8NoBOM

        $project = New-ProjectSystemProject -SettingsPath $trSettings -DisplayName 'Race Target'
        $preview = Get-ProjectSystemTemplatePreview -SettingsPath $trSettings -ProjectId ([guid]$project.ProjectId) -TemplateName '代码'
        Assert-True ($preview.CreateFiles -contains $raceRel -or @($preview.CreateFiles | Where-Object { $_ -eq $raceRel }).Count -eq 1) 'preview must plan race-target.txt'

        $foreignPath = Join-Path $project.Path $raceRel
        $module = Get-Module ProjectSystem
        & $module {
            $script:ProjectSystemTemplatePrePublishHook = {
                param($targetFull, $sourcePath)
                # Plant foreign file at the intended publish path between stage and Move.
                [IO.File]::WriteAllText($targetFull, 'foreign-bytes', [Text.UTF8Encoding]::new($false))
            }
        }
        try {
            $result = Invoke-ProjectSystemTemplate -SettingsPath $trSettings -Preview $preview -Confirmed
        }
        finally {
            & $module { $script:ProjectSystemTemplatePrePublishHook = $null }
        }

        Assert-True (Test-Path -LiteralPath $foreignPath -PathType Leaf) 'foreign file must still exist after template apply'
        $foreignRaw = [IO.File]::ReadAllText($foreignPath, [Text.UTF8Encoding]::new($false, $true))
        Assert-True ($foreignRaw.Trim() -eq 'foreign-bytes') 'foreign bytes must not be overwritten by template'
        $foreignHash = (Get-FileHash -LiteralPath $foreignPath -Algorithm SHA256).Hash
        # Re-hash after any later ops is same
        Assert-True ($result.Skipped -contains $raceRel) "race target must be Skipped; skipped=$(@($result.Skipped) -join ',')"
        Assert-True ($result.CreatedFiles -notcontains $raceRel) 'race target must not be listed as CreatedFiles'
        Assert-True ((Get-FileHash -LiteralPath $foreignPath -Algorithm SHA256).Hash -eq $foreignHash) 'foreign SHA256 must remain stable'
        Assert-True (-not $result.UndoCreated) 'template apply must not create undo'

        Write-Check -Name 'V1 template apply skips TOCTOU foreign targets without overwrite' -Ok $true
    }
    catch {
        Write-Check -Name 'V1 template apply skips TOCTOU foreign targets without overwrite' -Ok $false -Detail $_.Exception.Message
        $mod = Get-Module ProjectSystem -ErrorAction SilentlyContinue
        if ($mod) { & $mod { $script:ProjectSystemTemplatePrePublishHook = $null } }
        Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
        Import-Module $modulePath -Force -ErrorAction SilentlyContinue
    }

    # ---------- 0x. Uninstall refuses ancestor-junction LocalState (C1) ----------
    Write-Host '--- 0x. Uninstall ancestor junction boundary ---'
    try {
        $ujRoot = Join-Path $testRoot 'unjunc'
        $outside = Join-Path $ujRoot 'outside'
        $carrier = Join-Path $ujRoot 'carrier'
        $jump = Join-Path $carrier 'jump'
        $program = Join-Path $ujRoot 'program'
        $desktop = Join-Path $ujRoot 'desktop'
        New-Item -ItemType Directory -Path $outside, $carrier, $program, $desktop -Force | Out-Null
        New-Item -ItemType Junction -Path $jump -Target $outside -Force | Out-Null
        $localState = Join-Path $jump 'state'
        New-Item -ItemType Directory -Path $localState -Force | Out-Null
        # No settings file — leaf is ordinary, ancestor is junction (the critical case).
        $sentinel = Join-Path $outside 'state\sentinel-out.txt'
        # Ensure outside\state exists via the junction path
        Assert-True (Test-Path -LiteralPath $localState) 'junction local state dir must exist'
        Set-Content -LiteralPath (Join-Path $localState 'sentinel-out.txt') -Value 'outside-must-live' -Encoding utf8NoBOM
        Assert-True (Test-Path -LiteralPath $sentinel) 'outside sentinel must exist via junction write'
        $sentHash = (Get-FileHash -LiteralPath $sentinel -Algorithm SHA256).Hash

        $srcRoot = Split-Path -Parent $modulePath
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $program 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $srcRoot 'src') -Destination (Join-Path $program 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $program 'ProjectLauncher.ps1') -Force
        Copy-Item -LiteralPath (Join-Path $srcRoot 'Uninstall-ProjectSystem.ps1') -Destination (Join-Path $program 'Uninstall-ProjectSystem.ps1') -Force

        $errFile = Join-Path $ujRoot 'un-err.txt'
        $outFile = Join-Path $ujRoot 'un-out.txt'
        $proc = Start-Process -FilePath 'pwsh' -ArgumentList @(
            '-NoProfile', '-File', (Join-Path $program 'Uninstall-ProjectSystem.ps1'),
            '-ProgramRoot', $program,
            '-DesktopPath', $desktop,
            '-LocalStateRoot', $localState,
            '-DeleteLocalState'
        ) -Wait -PassThru -NoNewWindow -RedirectStandardError $errFile -RedirectStandardOutput $outFile
        $errText = if (Test-Path $errFile) { Get-Content -LiteralPath $errFile -Raw } else { '' }
        $outText = if (Test-Path $outFile) { Get-Content -LiteralPath $outFile -Raw } else { '' }
        Assert-True ($proc.ExitCode -ne 0) "uninstall via ancestor junction must refuse (exit=$($proc.ExitCode) err=$errText out=$outText)"
        Assert-True (($errText + $outText) -match 'reparse|junction|Refuse') "refuse reason must mention reparse/junction; got err=$errText out=$outText"
        Assert-True (Test-Path -LiteralPath $sentinel -PathType Leaf) 'outside sentinel must survive'
        Assert-True ((Get-FileHash -LiteralPath $sentinel -Algorithm SHA256).Hash -eq $sentHash) 'outside sentinel hash unchanged'
        Assert-True (Test-Path -LiteralPath $localState) 'local state leaf must not be deleted on refuse'
        Assert-True (Test-Path -LiteralPath $outside) 'outside root must remain'

        Write-Check -Name 'V1 uninstall refuses DeleteLocalState through ancestor junctions' -Ok $true
    }
    catch {
        Write-Check -Name 'V1 uninstall refuses DeleteLocalState through ancestor junctions' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 0y. Update refuses BackupRoot under ancestor junction (I1) ----------
    Write-Host '--- 0y. Update ancestor junction BackupRoot ---'
    try {
        $upj = Join-Path $testRoot 'upjunc'
        $out = Join-Path $upj 'outside'
        $carrier = Join-Path $upj 'carrier'
        $jump = Join-Path $carrier 'jump'
        $program = Join-Path $upj 'program'
        $local = Join-Path $upj 'local-state'
        $projects = Join-Path $upj 'projects'
        $source = Join-Path $upj 'source'
        New-Item -ItemType Directory -Path $out, $carrier, $program, $local, $projects, $source -Force | Out-Null
        foreach ($n in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $projects $n) -Force | Out-Null
        }
        New-Item -ItemType Junction -Path $jump -Target $out -Force | Out-Null
        $backupRoot = Join-Path $jump 'backup'
        $outSent = Join-Path $out 'outside-marker.txt'
        Set-Content -LiteralPath $outSent -Value 'no-backup-here' -Encoding utf8NoBOM
        $outHash = (Get-FileHash -LiteralPath $outSent -Algorithm SHA256).Hash
        $outBefore = @(Get-ChildItem -LiteralPath $out -Force | ForEach-Object Name | Sort-Object)

        $srcRoot = Split-Path -Parent $modulePath
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $program 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $srcRoot 'src') -Destination (Join-Path $program 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $program 'ProjectLauncher.ps1') -Force
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $source 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $srcRoot 'src') -Destination (Join-Path $source 'src') -Recurse -Force
        Set-Content -LiteralPath (Join-Path $source 'UPDATE-MARKER.txt') -Value 'new' -Encoding utf8NoBOM

        Import-Module (Join-Path $program 'ProjectSystem.psm1') -Force
        $null = Initialize-ProjectSystemSettings -ProjectRoot $projects -SettingsPath (Join-Path $local 'settings.json')

        $updater = Join-Path $srcRoot 'Update-ProjectSystem.ps1'
        $proc = Start-Process -FilePath 'pwsh' -ArgumentList @(
            '-NoProfile', '-File', $updater,
            '-ProgramRoot', $program,
            '-LocalStateRoot', $local,
            '-BackupRoot', $backupRoot,
            '-SourceProgramRoot', $source,
            '-Confirm'
        ) -Wait -PassThru -NoNewWindow
        Assert-True ($proc.ExitCode -ne 0) "update with junction BackupRoot must refuse (exit=$($proc.ExitCode))"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $out 'backup'))) 'outside must not gain backup directory'
        Assert-True ((Get-FileHash -LiteralPath $outSent -Algorithm SHA256).Hash -eq $outHash) 'outside marker hash unchanged'
        $outAfter = @(Get-ChildItem -LiteralPath $out -Force | ForEach-Object Name | Sort-Object)
        Assert-True (($outBefore -join '|') -eq ($outAfter -join '|')) 'outside directory listing must be unchanged'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $program 'UPDATE-MARKER.txt'))) 'program must not receive update when refused'

        Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
        Import-Module $modulePath -Force
        Write-Check -Name 'V1 update refuses BackupRoot under ancestor junctions before writes' -Ok $true
    }
    catch {
        Write-Check -Name 'V1 update refuses BackupRoot under ancestor junctions before writes' -Ok $false -Detail $_.Exception.Message
        Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
        Import-Module $modulePath -Force -ErrorAction SilentlyContinue
    }

    # ---------- 0z. Template refuses in-project junction escape (I2) ----------
    Write-Host '--- 0z. Template in-project junction escape ---'
    try {
        $tj = Join-Path $testRoot 'tpljunc'
        $settingsDir = Join-Path $tj 'local-state'
        $projRoot = Join-Path $tj 'projects'
        $outside = Join-Path $tj 'outside'
        New-Item -ItemType Directory -Path $settingsDir, $projRoot, $outside -Force | Out-Null
        foreach ($n in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $projRoot $n) -Force | Out-Null
        }
        $settings = Join-Path $settingsDir 'settings.json'
        Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
        Import-Module $modulePath -Force
        $null = Initialize-ProjectSystemSettings -ProjectRoot $projRoot -SettingsPath $settings
        $null = Install-ProjectTemplates -RootPath $projRoot

        $codeTpl = Join-Path (Join-Path $projRoot '_Templates') '代码'
        $escapeDir = Join-Path $codeTpl 'escape'
        New-Item -ItemType Directory -Path $escapeDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $escapeDir 'payload.txt') -Value 'template-payload' -Encoding utf8NoBOM

        $project = New-ProjectSystemProject -SettingsPath $settings -DisplayName 'Junc Escape'
        $juncInProject = Join-Path $project.Path 'escape'
        New-Item -ItemType Junction -Path $juncInProject -Target $outside -Force | Out-Null
        $juncTargetBefore = (Get-Item -LiteralPath $juncInProject -Force).Target
        $outsideBefore = @(Get-ChildItem -LiteralPath $outside -Force -ErrorAction SilentlyContinue | ForEach-Object Name | Sort-Object)

        $preview = Get-ProjectSystemTemplatePreview -SettingsPath $settings -ProjectId ([guid]$project.ProjectId) -TemplateName '代码'
        # Preview may list escape\payload.txt as create if escape is seen as missing relative — but on disk escape is junction.
        $result = Invoke-ProjectSystemTemplate -SettingsPath $settings -Preview $preview -Confirmed
        $outsidePayload = Join-Path $outside 'payload.txt'
        Assert-True (-not (Test-Path -LiteralPath $outsidePayload)) 'template must not create outside payload via junction'
        Assert-True ($result.CreatedFiles -notcontains 'escape\payload.txt' -and $result.CreatedFiles -notcontains 'escape/payload.txt') (
            "escape payload must not be CreatedFiles; created=$(@($result.CreatedFiles) -join ',')"
        )
        # Junction must remain and target unchanged
        Assert-True (Test-Path -LiteralPath $juncInProject) 'project junction must remain'
        $jItem = Get-Item -LiteralPath $juncInProject -Force
        Assert-True (($jItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) 'escape must still be reparse'
        $outsideAfter = @(Get-ChildItem -LiteralPath $outside -Force -ErrorAction SilentlyContinue | ForEach-Object Name | Sort-Object)
        Assert-True (($outsideBefore -join '|') -eq ($outsideAfter -join '|')) 'outside listing unchanged'

        Write-Check -Name 'V1 template refuses writes through in-project junctions' -Ok $true
    }
    catch {
        Write-Check -Name 'V1 template refuses writes through in-project junctions' -Ok $false -Detail $_.Exception.Message
        Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
        Import-Module $modulePath -Force -ErrorAction SilentlyContinue
    }

    # ---------- 0aa. Update incomplete backup does not wipe ProgramRoot (I3) ----------
    Write-Host '--- 0aa. Update incomplete backup safety ---'
    try {
        $ib = Join-Path $testRoot 'incbackup'
        $program = Join-Path $ib 'program'
        $local = Join-Path $ib 'local-state'
        $projects = Join-Path $ib 'projects'
        $backup = Join-Path $ib 'backup'
        $source = Join-Path $ib 'source'
        New-Item -ItemType Directory -Path $program, $local, $projects, $backup, $source -Force | Out-Null
        foreach ($n in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $projects $n) -Force | Out-Null
        }
        $srcRoot = Split-Path -Parent $modulePath
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $program 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $srcRoot 'src') -Destination (Join-Path $program 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $program 'ProjectLauncher.ps1') -Force
        Set-Content -LiteralPath (Join-Path $program 'KEEP-ME.txt') -Value 'pre-update-bytes' -Encoding utf8NoBOM
        # Source for update
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $source 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $srcRoot 'src') -Destination (Join-Path $source 'src') -Recurse -Force
        Set-Content -LiteralPath (Join-Path $source 'UPDATE-MARKER.txt') -Value 'should-not-apply' -Encoding utf8NoBOM

        Import-Module (Join-Path $program 'ProjectSystem.psm1') -Force
        $null = Initialize-ProjectSystemSettings -ProjectRoot $projects -SettingsPath (Join-Path $local 'settings.json')

        # Copy updater into program tree before pre-manifest so post-check is fair.
        Copy-Item -LiteralPath (Join-Path $srcRoot 'Update-ProjectSystem.ps1') -Destination (Join-Path $program 'Update-ProjectSystem.ps1') -Force
        $updater = Join-Path $program 'Update-ProjectSystem.ps1'

        # Capture pre-update ordinary-file manifest
        $preMap = @{}
        $progFull = [IO.Path]::GetFullPath($program).TrimEnd('\', '/')
        Get-ChildItem -LiteralPath $program -Recurse -File -Force | ForEach-Object {
            $rel = [IO.Path]::GetFullPath($_.FullName).Substring($progFull.Length).TrimStart('\', '/')
            $preMap[$rel] = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
        }
        # Inject mid-backup failure via global hook consumed by Update-ProjectSystem.ps1
        $hookScript = Join-Path $ib 'run-update-with-hook.ps1'
        @(
            '$ErrorActionPreference = ''Stop'''
            '$global:ProjectSystemUpdateBackupCopyHook = {'
            '    param($src, $dst)'
            '    throw "Injected mid-backup copy failure after $dst"'
            '}'
            'try {'
            '    $updater = $args[0]'
            '    $rest = @()'
            '    if ($args.Count -gt 1) { $rest = $args[1..($args.Count - 1)] }'
            '    & $updater @rest'
            '    if ($null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) { exit $LASTEXITCODE }'
            '    exit 0'
            '}'
            'catch {'
            '    Write-Error $_.Exception.Message'
            '    exit 1'
            '}'
            'finally {'
            '    Remove-Variable -Name ProjectSystemUpdateBackupCopyHook -Scope Global -ErrorAction SilentlyContinue'
            '}'
        ) -join "`n" | Set-Content -LiteralPath $hookScript -Encoding utf8NoBOM

        $errFile = Join-Path $ib 'ib-err.txt'
        $outFile = Join-Path $ib 'ib-out.txt'
        $proc = Start-Process -FilePath 'pwsh' -ArgumentList @(
            '-NoProfile', '-File', $hookScript, $updater,
            '-ProgramRoot', $program,
            '-LocalStateRoot', $local,
            '-BackupRoot', $backup,
            '-SourceProgramRoot', $source,
            '-Confirm'
        ) -Wait -PassThru -NoNewWindow -RedirectStandardError $errFile -RedirectStandardOutput $outFile
        $errText = if (Test-Path $errFile) { Get-Content -LiteralPath $errFile -Raw } else { '' }
        Assert-True ($proc.ExitCode -ne 0) "mid-backup failure must exit non-zero (exit=$($proc.ExitCode) err=$errText)"
        Assert-True ($errText -match 'Injected mid-backup|backup incomplete|ProgramRoot 未改动|备份未完成') (
            "must fail via backup path, not unrelated error; err=$errText"
        )
        Assert-True (Test-Path -LiteralPath (Join-Path $program 'KEEP-ME.txt')) 'KEEP-ME.txt must remain after incomplete backup'
        Assert-True ((Get-Content -LiteralPath (Join-Path $program 'KEEP-ME.txt') -Raw).Trim() -eq 'pre-update-bytes') 'KEEP-ME content unchanged'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $program 'UPDATE-MARKER.txt'))) 'update must not publish after incomplete backup'
        foreach ($kv in $preMap.GetEnumerator()) {
            $p = Join-Path $program $kv.Key
            Assert-True (Test-Path -LiteralPath $p -PathType Leaf) "ProgramRoot file missing after incomplete backup: $($kv.Key)"
            Assert-True ((Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash -eq $kv.Value) "hash changed for $($kv.Key)"
        }
        $postFiles = @(Get-ChildItem -LiteralPath $program -Recurse -File -Force | ForEach-Object {
                [IO.Path]::GetFullPath($_.FullName).Substring($progFull.Length).TrimStart('\', '/')
            })
        foreach ($pf in $postFiles) {
            Assert-True ($preMap.ContainsKey($pf)) "unexpected extra file after incomplete backup: $pf"
        }

        Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
        Import-Module $modulePath -Force
        Write-Check -Name 'V1 update incomplete backup leaves ProgramRoot fully unchanged' -Ok $true
    }
    catch {
        Write-Check -Name 'V1 update incomplete backup leaves ProgramRoot fully unchanged' -Ok $false -Detail $_.Exception.Message
        Remove-Variable -Name ProjectSystemUpdateBackupCopyHook -Scope Global -ErrorAction SilentlyContinue
        Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
        Import-Module $modulePath -Force -ErrorAction SilentlyContinue
    }

    # ---------- 1. Initialize directories ----------
    Write-Host '--- 1. Initialize directories ---'
    try {
        $paths = Initialize-ProjectSystemRoot -RootPath $testRoot
        $tpl = Install-ProjectTemplates -RootPath $testRoot
        $need = @(
            (Join-Path $testRoot '00-Inbox'),
            (Join-Path $testRoot '10-Active'),
            (Join-Path $testRoot '90-Archive'),
            (Join-Path $testRoot '_Templates'),
            (Join-Path $testRoot '_Shared')
        )
        $allExist = ($need | ForEach-Object { Test-Path -LiteralPath $_ }) -notcontains $false
        $typesOk = $true
        foreach ($t in @('代码', '写作', '设计', '研究', '学习', '混合')) {
            if (-not (Test-Path -LiteralPath (Join-Path $paths.Templates $t))) { $typesOk = $false }
        }
        Write-Check -Name '初始化目录（Inbox/Active/Archive/Templates/Shared + 六模板）' -Ok ($allExist -and $typesOk) -Detail "Created markers=$($tpl.Created.Count)"
    }
    catch {
        Write-Check -Name '初始化目录（Inbox/Active/Archive/Templates/Shared + 六模板）' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 2. Project type structures (five classic + independent 学习) ----------
    Write-Host '--- 2. Project type structures ---'
    $expected = @{
        '代码' = @('docs', 'src', 'tests', 'assets', 'data', 'output')
        '写作' = @('01-资料', '02-提纲', '03-草稿', '04-配图', '05-成稿')
        '设计' = @('01-需求', '02-参考', '03-素材', '04-源文件', '05-预览', '06-最终交付')
        '研究' = @('01-问题与范围', '02-资料', '03-笔记', '04-数据', '05-分析', '06-报告')
        '混合' = @('01-需求与资料', '02-研究', '03-文字', '04-设计', '05-代码', '06-数据', '07-最终交付')
    }
    $fixedDate = Get-Date '2026-08-08'
    foreach ($type in @('代码', '写作', '设计', '研究', '混合')) {
        try {
            $r = New-Project -RootPath $testRoot -Name "结构验证$type" -Type $type -Date $fixedDate
            $ok = $true
            $detailParts = @()
            if (-not (Test-Path -LiteralPath (Join-Path $r.Path '项目说明.md'))) {
                $ok = $false; $detailParts += '缺项目说明.md'
            }
            if (-not (Test-Path -LiteralPath (Join-Path $r.Path '99-临时文件'))) {
                $ok = $false; $detailParts += '缺99-临时文件'
            }
            foreach ($f in $expected[$type]) {
                if (-not (Test-Path -LiteralPath (Join-Path $r.Path $f))) {
                    $ok = $false; $detailParts += "缺$f"
                }
            }
            # No extra unexpected top-level dirs beyond expected + 99 + maybe nothing else critical
            $leaf = Split-Path -Leaf $r.Path
            $wantName = "2026-08-结构验证$type"
            if ($leaf -ne $wantName) {
                $ok = $false; $detailParts += "文件夹名=$leaf 期望=$wantName"
            }
            Write-Check -Name "类型结构：$type" -Ok $ok -Detail (($detailParts -join '; ') + " path=$($r.Path)")
        }
        catch {
            Write-Check -Name "类型结构：$type" -Ok $false -Detail $_.Exception.Message
        }
    }

    # ---------- 2b. 学习 type structure (new; does not replace old five) ----------
    Write-Host '--- 2b. 学习 project structure ---'
    try {
        $learnFolders = @('01-目标与计划', '02-学习资料', '03-学习笔记', '04-练习与作业', '05-复习与问题', '06-成果')
        $r = New-Project -RootPath $testRoot -Name '结构验证学习' -Type '学习' -Date $fixedDate
        $ok = $true
        $detailParts = @()
        if (-not (Test-Path -LiteralPath (Join-Path $r.Path '项目说明.md'))) {
            $ok = $false; $detailParts += '缺项目说明.md'
        }
        if (-not (Test-Path -LiteralPath (Join-Path $r.Path '99-临时文件'))) {
            $ok = $false; $detailParts += '缺99-临时文件'
        }
        if (Test-Path -LiteralPath (Join-Path $r.Path '模板说明.md')) {
            $ok = $false; $detailParts += '不应复制模板说明.md'
        }
        foreach ($f in $learnFolders) {
            if (-not (Test-Path -LiteralPath (Join-Path $r.Path $f))) {
                $ok = $false; $detailParts += "缺$f"
            }
        }
        $leaf = Split-Path -Leaf $r.Path
        if ($leaf -ne '2026-08-结构验证学习') {
            $ok = $false; $detailParts += "文件夹名=$leaf"
        }
        Write-Check -Name '类型结构：学习' -Ok $ok -Detail (($detailParts -join '; ') + " path=$($r.Path)")
    }
    catch {
        Write-Check -Name '类型结构：学习' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 3. Chinese and spaces in name ----------
    Write-Host '--- 3. Chinese and spaces ---'
    try {
        $r = New-Project -RootPath $testRoot -Name '  我的 测试项目  ' -Type '写作' -Date $fixedDate
        $leaf = Split-Path -Leaf $r.Path
        $ok = ($leaf -eq '2026-08-我的 测试项目') -and (Test-Path -LiteralPath $r.Path)
        Write-Check -Name '中文与空格名称（去首尾空白）' -Ok $ok -Detail "folder=$leaf"
    }
    catch {
        Write-Check -Name '中文与空格名称（去首尾空白）' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 3b. User template custom files are copied into new projects ----------
    Write-Host '--- 3b. Template copy (user custom files) ---'
    try {
        $writingTpl = Join-Path $testRoot '_Templates\写作'
        $extraDir = Join-Path $writingTpl '08-用户扩展'
        $customFile = Join-Path $writingTpl '默认大纲.md'
        $nestedDefault = Join-Path $writingTpl '01-资料\来自模板.txt'
        if (-not (Test-Path -LiteralPath $extraDir)) {
            New-Item -ItemType Directory -Path $extraDir -Force | Out-Null
        }
        Set-Content -LiteralPath $customFile -Value 'TEMPLATE-DEFAULT-OUTLINE-XYZ' -Encoding UTF8
        Set-Content -LiteralPath $nestedDefault -Value 'FROM-TEMPLATE-NESTED' -Encoding UTF8

        $rTpl = New-Project -RootPath $testRoot -Name '模板拷贝验证' -Type '写作' -Date $fixedDate
        $hasExtraDir = Test-Path -LiteralPath (Join-Path $rTpl.Path '08-用户扩展')
        $hasDefaultFile = $false
        $copied = Join-Path $rTpl.Path '默认大纲.md'
        if (Test-Path -LiteralPath $copied) {
            $hasDefaultFile = (Get-Content -LiteralPath $copied -Raw -Encoding UTF8) -match 'TEMPLATE-DEFAULT-OUTLINE-XYZ'
        }
        $hasNested = $false
        $nestedCopy = Join-Path $rTpl.Path '01-资料\来自模板.txt'
        if (Test-Path -LiteralPath $nestedCopy) {
            $hasNested = (Get-Content -LiteralPath $nestedCopy -Raw -Encoding UTF8) -match 'FROM-TEMPLATE-NESTED'
        }
        $hasReadme = Test-Path -LiteralPath (Join-Path $rTpl.Path '项目说明.md')
        $has99 = Test-Path -LiteralPath (Join-Path $rTpl.Path '99-临时文件')
        # Template meta must NOT be copied into project
        $noMeta = -not (Test-Path -LiteralPath (Join-Path $rTpl.Path '模板说明.md'))
        $ok = $hasExtraDir -and $hasDefaultFile -and $hasNested -and $hasReadme -and $has99 -and $noMeta
        Write-Check -Name '用户模板自定义文件/目录随新建项目拷贝' -Ok $ok -Detail "HAS_USER_EXTRA_DIR=$hasExtraDir HAS_DEFAULT_FILE=$hasDefaultFile nested=$hasNested readme=$hasReadme tmp99=$has99 noMeta=$noMeta path=$($rTpl.Path)"
    }
    catch {
        Write-Check -Name '用户模板自定义文件/目录随新建项目拷贝' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 4. Illegal chars, reserved, path traversal ----------
    Write-Host '--- 4. Illegal / reserved / traversal ---'
    $rejectCases = @(
        @{ N = ''; Label = '空名' },
        @{ N = 'bad/name'; Label = '斜杠' },
        @{ N = 'bad\name'; Label = '反斜杠' },
        @{ N = 'a:b'; Label = '冒号' },
        @{ N = 'a*b'; Label = '星号' },
        @{ N = 'a?b'; Label = '问号' },
        @{ N = 'a|b'; Label = '竖线' },
        @{ N = 'a<b>'; Label = '尖括号' },
        @{ N = 'end.'; Label = '末尾点' },
        @{ N = '.'; Label = '单点' },
        @{ N = '..'; Label = '双点' },
        @{ N = 'foo..bar'; Label = '内嵌..' },
        @{ N = 'CON'; Label = 'CON' },
        @{ N = 'prn'; Label = 'prn' },
        @{ N = 'NUL'; Label = 'NUL' },
        @{ N = 'COM1'; Label = 'COM1' },
        @{ N = 'LPT9'; Label = 'LPT9' }
    )
    $rejectOk = $true
    $rejectDetail = @()
    foreach ($c in $rejectCases) {
        $threw = $false
        try {
            New-Project -RootPath $testRoot -Name $c.N -Type '代码' -Date $fixedDate | Out-Null
        }
        catch {
            $threw = $true
        }
        if (-not $threw) {
            $rejectOk = $false
            $rejectDetail += "应拒绝却通过: $($c.Label)"
        }
    }
    # Ensure Active has no traversal artifact
    $activePath = Join-Path $testRoot '10-Active'
    $activeFull = [IO.Path]::GetFullPath($activePath)
    $badOutside = $false
    Get-ChildItem -LiteralPath $activePath -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        $p = [IO.Path]::GetFullPath($_.FullName)
        if (-not $p.StartsWith($activeFull, [StringComparison]::OrdinalIgnoreCase)) { $badOutside = $true }
    }
    if ($badOutside) {
        $rejectOk = $false
        $rejectDetail += '检测到路径逃逸'
    }
    Write-Check -Name '非法字符/保留名/路径穿越均拒绝' -Ok $rejectOk -Detail ($rejectDetail -join '; ')

    # ---------- 5. Duplicate project no overwrite ----------
    Write-Host '--- 5. Duplicate create ---'
    try {
        $markerFile = $null
        $r1 = New-Project -RootPath $testRoot -Name '重复测试' -Type '代码' -Date $fixedDate
        $markerFile = Join-Path $r1.Path 'marker-unique.txt'
        Set-Content -LiteralPath $markerFile -Value 'ORIGINAL-CONTENT-DO-NOT-LOSE' -Encoding UTF8
        $threw = $false
        try {
            New-Project -RootPath $testRoot -Name '重复测试' -Type '写作' -Date $fixedDate | Out-Null
        }
        catch {
            $threw = $true
        }
        $still = (Test-Path -LiteralPath $markerFile) -and ((Get-Content -LiteralPath $markerFile -Raw) -match 'ORIGINAL-CONTENT-DO-NOT-LOSE')
        $ok = $threw -and $still
        Write-Check -Name '重复项目拒绝且不覆盖原目录' -Ok $ok -Detail "threw=$threw still=$still"
    }
    catch {
        Write-Check -Name '重复项目拒绝且不覆盖原目录' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 6. Normal archive integrity ----------
    Write-Host '--- 6. Archive OK ---'
    try {
        $r = New-Project -RootPath $testRoot -Name '待归档项目' -Type '研究' -Date $fixedDate
        $probe = Join-Path $r.Path 'src-probe.txt'
        # research type has 02-资料 not src; put file in 项目说明 sibling
        $probe = Join-Path $r.Path '99-临时文件\keep-me.txt'
        Set-Content -LiteralPath $probe -Value 'ARCHIVE-PAYLOAD' -Encoding UTF8
        $folderName = $r.FolderName
        $arch = Move-ProjectToArchive -RootPath $testRoot -ProjectFolderName $folderName -Date $fixedDate
        $destProbe = Join-Path $arch.Path '99-临时文件\keep-me.txt'
        $srcGone = -not (Test-Path -LiteralPath $r.Path)
        $destOk = (Test-Path -LiteralPath $destProbe) -and ((Get-Content -LiteralPath $destProbe -Raw) -match 'ARCHIVE-PAYLOAD')
        $yearOk = $arch.Path -match '\\90-Archive\\2026\\'
        Write-Check -Name '正常归档且内容完整' -Ok ($srcGone -and $destOk -and $yearOk) -Detail "dest=$($arch.Path) srcGone=$srcGone"
    }
    catch {
        Write-Check -Name '正常归档且内容完整' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 7. Archive collision no overwrite ----------
    Write-Host '--- 7. Archive collision ---'
    try {
        $r = New-Project -RootPath $testRoot -Name '碰撞归档' -Type '设计' -Date $fixedDate
        $folderName = $r.FolderName
        $yearDir = Join-Path $testRoot '90-Archive\2026'
        if (-not (Test-Path -LiteralPath $yearDir)) {
            New-Item -ItemType Directory -Path $yearDir -Force | Out-Null
        }
        $collide = Join-Path $yearDir $folderName
        New-Item -ItemType Directory -Path $collide -Force | Out-Null
        $preExist = Join-Path $collide 'pre-existing.txt'
        Set-Content -LiteralPath $preExist -Value 'DO-NOT-OVERWRITE' -Encoding UTF8
        $srcMarker = Join-Path $r.Path 'source-safe.txt'
        Set-Content -LiteralPath $srcMarker -Value 'SOURCE-INTACT' -Encoding UTF8

        $threw = $false
        try {
            Move-ProjectToArchive -RootPath $testRoot -ProjectFolderName $folderName -Date $fixedDate | Out-Null
        }
        catch {
            $threw = $true
        }
        $srcStill = (Test-Path -LiteralPath $srcMarker) -and ((Get-Content -LiteralPath $srcMarker -Raw) -match 'SOURCE-INTACT')
        $destStill = (Test-Path -LiteralPath $preExist) -and ((Get-Content -LiteralPath $preExist -Raw) -match 'DO-NOT-OVERWRITE')
        Write-Check -Name '归档碰撞不覆盖（源保持不变）' -Ok ($threw -and $srcStill -and $destStill) -Detail "threw=$threw srcStill=$srcStill destStill=$destStill"
    }
    catch {
        Write-Check -Name '归档碰撞不覆盖（源保持不变）' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 8. Installer re-run preserves custom files ----------
    Write-Host '--- 8. Installer re-run preserves custom ---'
    try {
        # Simulate templates + custom file under a secondary root, invoke template install twice
        $instRoot = Join-Path $testRoot '_install_sim'
        Initialize-ProjectSystemRoot -RootPath $instRoot | Out-Null
        Install-ProjectTemplates -RootPath $instRoot | Out-Null
        $customTpl = Join-Path $instRoot '_Templates\代码\自定义保留.txt'
        Set-Content -LiteralPath $customTpl -Value 'USER-CUSTOM-TEMPLATE' -Encoding UTF8
        $customMarker = Join-Path $instRoot '_Templates\代码\模板说明.md'
        $before = Get-Content -LiteralPath $customMarker -Raw -Encoding UTF8
        Set-Content -LiteralPath $customMarker -Value "USER-EDITED-README`n$before" -Encoding UTF8

        # Second install must not wipe custom
        $r2 = Install-ProjectTemplates -RootPath $instRoot
        $customOk = (Test-Path -LiteralPath $customTpl) -and ((Get-Content -LiteralPath $customTpl -Raw) -match 'USER-CUSTOM-TEMPLATE')
        $editOk = (Get-Content -LiteralPath $customMarker -Raw -Encoding UTF8) -match 'USER-EDITED-README'

        # Also run the real V1 installer twice against a throwaway pair. Existing
        # legacy/config and template data must remain user-owned and unchanged.
        $simProgram = Join-Path $testRoot '_sim_program'
        $simProjects = Join-Path $testRoot '_sim_projects'
        $simDesktop = Join-Path $testRoot '_sim_desktop'
        $simSettings = Join-Path $testRoot '_sim_local_state\settings.json'
        New-Item -ItemType Directory -Force -Path $simProgram, $simProjects, $simDesktop | Out-Null
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $simProgram 'ProjectSystem.psm1') -Force
        Copy-Item -LiteralPath (Join-Path $ProgramRoot 'src') -Destination (Join-Path $simProgram 'src') -Recurse -Force
        Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $simProgram 'ProjectLauncher.ps1') -Force
        Copy-Item -LiteralPath $installerPath -Destination (Join-Path $simProgram 'Install-ProjectSystem.ps1') -Force
        $cfgPath = Join-Path $simProgram 'config.json'
        $legacyConfig = '{"ProjectsRoot":"C:/legacy-candidate","UserNote":"USER-CONFIG-MARKER-XYZ"}'
        [IO.File]::WriteAllText($cfgPath, $legacyConfig, [Text.UTF8Encoding]::new($false))
        $cfgBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($cfgPath))
        $userTplFile = Join-Path $simProjects '_Templates\写作\用户改过的.txt'
        New-Item -ItemType Directory -Path (Split-Path -Parent $userTplFile) -Force | Out-Null
        Set-Content -LiteralPath $userTplFile -Value 'KEEP-ME-ON-REINSTALL' -Encoding UTF8

        $simInstallerPath = Join-Path $simProgram 'Install-ProjectSystem.ps1'
        $firstOut = & pwsh -NoProfile -File $simInstallerPath -ProjectsRoot $simProjects -ProgramRoot $simProgram -SettingsPath $simSettings -DesktopPath $simDesktop -Confirmed 2>&1 | Out-String
        $firstCode = $LASTEXITCODE
        $secondOut = & pwsh -NoProfile -File $simInstallerPath -ProjectsRoot $simProjects -ProgramRoot $simProgram -SettingsPath $simSettings -DesktopPath $simDesktop -Confirmed 2>&1 | Out-String
        $secondCode = $LASTEXITCODE
        $cfgKept = [Convert]::ToBase64String([IO.File]::ReadAllBytes($cfgPath)) -eq $cfgBefore
        $tplKept = (Test-Path -LiteralPath $userTplFile) -and ((Get-Content -LiteralPath $userTplFile -Raw) -match 'KEEP-ME-ON-REINSTALL')
        $simState = Get-ProjectSystemState -SettingsPath $simSettings
        $noShared = -not (Test-Path -LiteralPath (Join-Path $simProjects '_Shared'))

        $ok = $customOk -and $editOk -and $cfgKept -and $tplKept -and ($firstCode -eq 0) -and ($secondCode -eq 0) -and ($simState.Mode -eq 'Ready') -and $noShared
        Write-Check -Name '安装器重复运行保留自定义文件' -Ok $ok -Detail "tplCustom=$customOk edit=$editOk cfg=$cfgKept simTpl=$tplKept first=$firstCode second=$secondCode ready=$($simState.Mode) noShared=$noShared"
    }
    catch {
        Write-Check -Name '安装器重复运行保留自定义文件' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 9. Three shortcuts targets/args ----------
    Write-Host '--- 9. Shortcuts ---'
    if ($SkipShortcutCheck) {
        Write-Check -Name '三个快捷方式目标与参数' -Ok $false -Detail 'SkipShortcutCheck set (not allowed as pass)'
    }
    else {
        try {
            # Use a throwaway desktop and program copy so verification never reads or writes real shortcuts.
            $shortcutRoot = Join-Path $testRoot '_shortcut_check'
            $shortcutProgram = Join-Path $shortcutRoot 'program'
            $shortcutProjects = Join-Path $shortcutRoot 'projects'
            $desktop = Join-Path $shortcutRoot 'desktop'
            $shortcutSettings = Join-Path $shortcutRoot 'local-state\settings.json'
            New-Item -ItemType Directory -Path $shortcutProgram, $shortcutProjects, $desktop -Force | Out-Null
            Copy-Item -LiteralPath $modulePath -Destination (Join-Path $shortcutProgram 'ProjectSystem.psm1') -Force
            Copy-Item -LiteralPath (Join-Path $ProgramRoot 'src') -Destination (Join-Path $shortcutProgram 'src') -Recurse -Force
            Copy-Item -LiteralPath $launcherPath -Destination (Join-Path $shortcutProgram 'ProjectLauncher.ps1') -Force
            Copy-Item -LiteralPath $installerPath -Destination (Join-Path $shortcutProgram 'Install-ProjectSystem.ps1') -Force
            $installOut = & pwsh -NoProfile -File (Join-Path $shortcutProgram 'Install-ProjectSystem.ps1') -ProjectsRoot $shortcutProjects -ProgramRoot $shortcutProgram -SettingsPath $shortcutSettings -DesktopPath $desktop -Confirmed 2>&1 | Out-String
            $installCode = $LASTEXITCODE
            $pwshPath = (Get-Command pwsh.exe).Source
            $wsh = New-Object -ComObject WScript.Shell

            $lnkNew = Join-Path $desktop 'ProjectSystem.lnk'
            $lnkActive = Join-Path $desktop '正在进行的项目.lnk'
            $lnkInbox = Join-Path $desktop '项目收件箱.lnk'
            $shortcutNames = @(Get-ChildItem -LiteralPath $desktop -File -Force | Select-Object -ExpandProperty Name | Sort-Object)
            $expectedShortcutNames = @('ProjectSystem.lnk', '正在进行的项目.lnk', '项目收件箱.lnk' | Sort-Object)

            $ok = ($installCode -eq 0)
            $details = @()
            if ($installCode -ne 0) { $details += "installerExit=$installCode out=$($installOut.Trim())" }

            if (-not (Test-Path -LiteralPath $lnkNew)) {
                $ok = $false; $details += '缺ProjectSystem.lnk'
            }
            else {
                $s = $wsh.CreateShortcut($lnkNew)
                if ($s.TargetPath -ne $pwshPath) {
                    # normalize case
                    if ([IO.Path]::GetFullPath($s.TargetPath).ToLowerInvariant() -ne [IO.Path]::GetFullPath($pwshPath).ToLowerInvariant()) {
                        $ok = $false; $details += "ProjectSystem目标=$($s.TargetPath)"
                    }
                }
                $args = $s.Arguments
                if ($args -notmatch '-NoProfile') { $ok = $false; $details += '缺-NoProfile' }
                if ($args -notmatch '-WindowStyle\s+Hidden') { $ok = $false; $details += '缺-WindowStyle Hidden' }
                if ($args -notmatch 'ProjectLauncher\.ps1') { $ok = $false; $details += '缺ProjectLauncher.ps1' }
                if ($args -notmatch '-SettingsPath') { $ok = $false; $details += '缺-SettingsPath' }
            }

            if (($shortcutNames -join '|') -ne ($expectedShortcutNames -join '|')) {
                $ok = $false; $details += "快捷方式集合=$($shortcutNames -join '|')"
            }

            $activeDir = Join-Path $shortcutProjects '10-Active'
            $inboxDir = Join-Path $shortcutProjects '00-Inbox'

            if (-not (Test-Path -LiteralPath $lnkActive)) {
                $ok = $false; $details += '缺正在进行的项目.lnk'
            }
            else {
                $s2 = $wsh.CreateShortcut($lnkActive)
                $t2 = [IO.Path]::GetFullPath($s2.TargetPath).TrimEnd('\')
                $a2 = [IO.Path]::GetFullPath($activeDir).TrimEnd('\')
                if ($t2.ToLowerInvariant() -ne $a2.ToLowerInvariant()) {
                    $ok = $false; $details += "进行中目标=$t2 期望=$a2"
                }
            }

            if (-not (Test-Path -LiteralPath $lnkInbox)) {
                $ok = $false; $details += '缺项目收件箱.lnk'
            }
            else {
                $s3 = $wsh.CreateShortcut($lnkInbox)
                $t3 = [IO.Path]::GetFullPath($s3.TargetPath).TrimEnd('\')
                $i3 = [IO.Path]::GetFullPath($inboxDir).TrimEnd('\')
                if ($t3.ToLowerInvariant() -ne $i3.ToLowerInvariant()) {
                    $ok = $false; $details += "收件箱目标=$t3 期望=$i3"
                }
            }

            Write-Check -Name '三个快捷方式目标与参数' -Ok $ok -Detail ("installerExit=$installCode; " + ($details -join '; '))
        }
        catch {
            Write-Check -Name '三个快捷方式目标与参数' -Ok $false -Detail $_.Exception.Message
        }
    }

    # ---------- 10. SelfTest ----------
    Write-Host '--- 10. SelfTest ---'
    if ($SkipSelfTest) {
        Write-Check -Name 'SelfTest GUI_LOAD_OK=1' -Ok $false -Detail 'SkipSelfTest set'
        Write-Check -Name 'SelfTest 模板下拉框与核心目录一致' -Ok $false -Detail 'SkipSelfTest set'
    }
    else {
        try {
            $selfTestRoot = Join-Path $testRoot 'v1-ready-selftest-root'
            $selfTestSettings = Join-Path $testRoot 'v1-ready-selftest-state\settings.json'
            New-Item -ItemType Directory -Path $selfTestRoot -Force | Out-Null
            $selfTestState = Initialize-ProjectSystemSettings -ProjectRoot $selfTestRoot -SettingsPath $selfTestSettings
            Assert-True ($selfTestState.Mode -eq 'Ready') 'ready launcher self-test requires explicit V1 setup'
            $out = & pwsh -NoProfile -File $launcherPath -SelfTest -ProjectsRoot $selfTestRoot -SettingsPath $selfTestSettings 2>&1 | Out-String
            $code = $LASTEXITCODE
            $ok = ($out -match 'GUI_LOAD_OK=1') -and ($out -match 'STATE_MODE=Ready') -and ($out -match 'READY_PROJECT_CONTROLS_OK=1') -and ($code -eq 0)
            Write-Check -Name 'SelfTest GUI_LOAD_OK=1' -Ok $ok -Detail "exit=$code out=$($out.Trim())"

            $selfTestCatalogNames = @(
                Get-ProjectSystemTemplateCatalog -SettingsPath $selfTestSettings |
                    Where-Object {
                        [bool]$_.IsEnabled -and
                        -not [string]::IsNullOrWhiteSpace([string]$_.Name) -and
                        -not ([string]$_.Name).Equals('不使用模板', [StringComparison]::OrdinalIgnoreCase)
                    } |
                    ForEach-Object { [string]$_.Name }
            )
            $wantList = (@('不使用模板') + $selfTestCatalogNames) -join ','
            $listOk = $false
            if ($out -match 'TYPE_LIST=([^\r\n]+)') {
                $got = $Matches[1].Trim()
                $listOk = ($got -eq $wantList) -and ($code -eq 0) -and ($out -match 'GUI_LOAD_OK=1')
                Write-Check -Name 'SelfTest 模板下拉框与核心目录一致' -Ok $listOk -Detail "want=$wantList got=$got exit=$code"
            }
            else {
                Write-Check -Name 'SelfTest 模板下拉框与核心目录一致' -Ok $false -Detail "缺少 TYPE_LIST 输出。out=$($out.Trim())"
            }
        }
        catch {
            Write-Check -Name 'SelfTest GUI_LOAD_OK=1' -Ok $false -Detail $_.Exception.Message
            Write-Check -Name 'SelfTest 模板下拉框与核心目录一致' -Ok $false -Detail $_.Exception.Message
        }
    }

    # ---------- Extra structural checks (count toward ≥12) ----------
    Write-Host '--- Extra structural ---'
    try {
        $exported = (Get-Module ProjectSystem).ExportedCommands.Keys
        $needFns = @('New-Project', 'Move-ProjectToArchive', 'Move-ProjectToActive', 'Get-ArchivedProjects', 'Initialize-ProjectSystemRoot', 'Test-ProjectName', 'Install-ProjectTemplates')
        $missing = @($needFns | Where-Object { $_ -notin $exported })
        Write-Check -Name '模块导出核心函数' -Ok ($missing.Count -eq 0) -Detail ($missing -join ',')
    }
    catch {
        Write-Check -Name '模块导出核心函数' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $v = Test-ProjectName -Name '合法名称'
        $v2 = Test-ProjectName -Name 'bad:name'
        Write-Check -Name 'Test-ProjectName 合法/非法判定' -Ok ($v.Ok -and -not $v2.Ok) -Detail "ok=$($v.Ok) bad=$($v2.Ok)"
    }
    catch {
        Write-Check -Name 'Test-ProjectName 合法/非法判定' -Ok $false -Detail $_.Exception.Message
    }

    try {
        # Template folder presence for each type matches Get-ProjectTypeFolders
        $tplRoot = Join-Path $testRoot '_Templates'
        $allTpl = $true
        $td = @()
        foreach ($type in @('代码', '写作', '设计', '研究', '学习', '混合')) {
            foreach ($f in (Get-ProjectTypeFolders -Type $type)) {
                $p = Join-Path (Join-Path $tplRoot $type) $f
                if (-not (Test-Path -LiteralPath $p)) { $allTpl = $false; $td += $p }
            }
        }
        Write-Check -Name '模板目录与类型结构一致' -Ok $allTpl -Detail ($td -join '; ')
    }
    catch {
        Write-Check -Name '模板目录与类型结构一致' -Ok $false -Detail $_.Exception.Message
    }

    try {
        # Archive only accepts Active direct children — nested path name rejected
        $threw = $false
        try {
            Move-ProjectToArchive -RootPath $testRoot -ProjectFolderName '..\..\Windows' | Out-Null
        }
        catch { $threw = $true }
        Write-Check -Name '归档拒绝路径穿越名称' -Ok $threw -Detail "threw=$threw"
    }
    catch {
        Write-Check -Name '归档拒绝路径穿越名称' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 11. Batch container expands to inner projects (not container, not nested) ----------
    Write-Host '--- 11. Batch archive container listing ---'
    try {
        $yearDir = Join-Path $testRoot '90-Archive\2026'
        if (-not (Test-Path -LiteralPath $yearDir)) {
            New-Item -ItemType Directory -Path $yearDir -Force | Out-Null
        }
        $container = Join-Path $yearDir '桌面归档-2026-08-08'
        $p1 = Join-Path $container '旧项甲'
        $p2 = Join-Path $container '旧项乙'
        $nested = Join-Path $p1 '内部子目录'
        New-Item -ItemType Directory -Path $nested -Force | Out-Null
        New-Item -ItemType Directory -Path $p2 -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $p1 'marker-a.txt') -Value 'A-CONTENT' -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $p2 'marker-b.txt') -Value 'B-CONTENT' -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $nested 'not-a-project.txt') -Value 'NESTED' -Encoding UTF8

        $listed = @(Get-ArchivedProjects -RootPath $testRoot)
        $names = @($listed | ForEach-Object { $_.Name })
        $rels = @($listed | ForEach-Object { $_.RelativePath })
        $hasA = $names -contains '旧项甲'
        $hasB = $names -contains '旧项乙'
        $hasNested = $names -contains '内部子目录'
        $hasContainer = $names -contains '桌面归档-2026-08-08'
        $relA = $rels | Where-Object { $_ -match '旧项甲$' } | Select-Object -First 1
        $relOk = $relA -and ($relA -match '桌面归档-2026-08-08')
        $ok = $hasA -and $hasB -and (-not $hasNested) -and (-not $hasContainer) -and $relOk
        Write-Check -Name '旧批量容器正确列出内部项目' -Ok $ok -Detail "hasA=$hasA hasB=$hasB hasNested=$hasNested hasContainer=$hasContainer relA=$relA count=$($listed.Count)"
    }
    catch {
        Write-Check -Name '旧批量容器正确列出内部项目' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 12. Restore then re-archive content integrity ----------
    Write-Host '--- 12. Restore then archive integrity ---'
    try {
        $r = New-Project -RootPath $testRoot -Name '恢复往返' -Type '写作' -Date $fixedDate
        $probe = Join-Path $r.Path '99-临时文件\roundtrip.txt'
        Set-Content -LiteralPath $probe -Value 'ROUND-TRIP-PAYLOAD-XYZ' -Encoding UTF8
        $extra = Join-Path $r.Path '01-资料\extra-note.md'
        Set-Content -LiteralPath $extra -Value 'EXTRA-NOTE' -Encoding UTF8
        $folderName = $r.FolderName
        $arch1 = Move-ProjectToArchive -RootPath $testRoot -ProjectFolderName $folderName -Date $fixedDate
        $rel = '2026\' + $folderName
        $rest = Move-ProjectToActive -RootPath $testRoot -RelativePath $rel
        $restProbe = Join-Path $rest.Path '99-临时文件\roundtrip.txt'
        $restExtra = Join-Path $rest.Path '01-资料\extra-note.md'
        $restOk = (Test-Path -LiteralPath $restProbe) -and ((Get-Content -LiteralPath $restProbe -Raw) -match 'ROUND-TRIP-PAYLOAD-XYZ') -and
        (Test-Path -LiteralPath $restExtra) -and ((Get-Content -LiteralPath $restExtra -Raw) -match 'EXTRA-NOTE') -and
        (-not (Test-Path -LiteralPath $arch1.Path))
        $arch2 = Move-ProjectToArchive -RootPath $testRoot -ProjectFolderName $folderName -Date $fixedDate
        $archProbe = Join-Path $arch2.Path '99-临时文件\roundtrip.txt'
        $archOk = (Test-Path -LiteralPath $archProbe) -and ((Get-Content -LiteralPath $archProbe -Raw) -match 'ROUND-TRIP-PAYLOAD-XYZ') -and
        (-not (Test-Path -LiteralPath $rest.Path))
        Write-Check -Name '普通项目恢复→归档内容完整' -Ok ($restOk -and $archOk) -Detail "restOk=$restOk archOk=$archOk files=$($arch2.FileCount)"
    }
    catch {
        Write-Check -Name '普通项目恢复→归档内容完整' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 13. Restore collision: red then green ----------
    Write-Host '--- 13. Restore collision red→green ---'
    try {
        $r = New-Project -RootPath $testRoot -Name '恢复碰撞' -Type '设计' -Date $fixedDate
        $folderName = $r.FolderName
        $srcMarker = Join-Path $r.Path 'src-restore-safe.txt'
        Set-Content -LiteralPath $srcMarker -Value 'RESTORE-SOURCE-INTACT' -Encoding UTF8
        Move-ProjectToArchive -RootPath $testRoot -ProjectFolderName $folderName -Date $fixedDate | Out-Null
        $archPath = Join-Path $testRoot "90-Archive\2026\$folderName"
        $archMarker = Join-Path $archPath 'src-restore-safe.txt'

        # Create colliding name in Active
        $collide = Join-Path $testRoot "10-Active\$folderName"
        New-Item -ItemType Directory -Path $collide -Force | Out-Null
        $preExist = Join-Path $collide 'active-pre-existing.txt'
        Set-Content -LiteralPath $preExist -Value 'ACTIVE-DO-NOT-OVERWRITE' -Encoding UTF8

        $threw = $false
        $errMsg = ''
        try {
            Move-ProjectToActive -RootPath $testRoot -RelativePath "2026\$folderName" | Out-Null
        }
        catch {
            $threw = $true
            $errMsg = $_.Exception.Message
        }
        $srcStill = (Test-Path -LiteralPath $archMarker) -and ((Get-Content -LiteralPath $archMarker -Raw) -match 'RESTORE-SOURCE-INTACT')
        $destStill = (Test-Path -LiteralPath $preExist) -and ((Get-Content -LiteralPath $preExist -Raw) -match 'ACTIVE-DO-NOT-OVERWRITE')
        $redOk = $threw -and $srcStill -and $destStill
        Write-Host "  [RED phase] threw=$threw srcStill=$srcStill destStill=$destStill" -ForegroundColor Yellow
        if ($errMsg) { Write-Host "  [RED msg] $($errMsg.Substring(0, [Math]::Min(160, $errMsg.Length)))" -ForegroundColor DarkYellow }

        # Clear collision then restore should succeed (green)
        Remove-Item -LiteralPath $collide -Recurse -Force
        $rest = Move-ProjectToActive -RootPath $testRoot -RelativePath "2026\$folderName"
        $greenProbe = Join-Path $rest.Path 'src-restore-safe.txt'
        $greenOk = (Test-Path -LiteralPath $greenProbe) -and ((Get-Content -LiteralPath $greenProbe -Raw) -match 'RESTORE-SOURCE-INTACT') -and
        (-not (Test-Path -LiteralPath $archPath))
        Write-Host "  [GREEN phase] restored=$($rest.Path) greenOk=$greenOk" -ForegroundColor Green

        Write-Check -Name '恢复同名碰撞拒绝且源目标均不变（红→绿）' -Ok ($redOk -and $greenOk) -Detail "redOk=$redOk greenOk=$greenOk threw=$threw"
    }
    catch {
        Write-Check -Name '恢复同名碰撞拒绝且源目标均不变（红→绿）' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 14. Internal junction restore↔archive targets correct both ways ----------
    Write-Host '--- 14. Junction-safe restore/archive ---'
    try {
        $r = New-Project -RootPath $testRoot -Name '联接往返' -Type '研究' -Date $fixedDate
        $folderName = $r.FolderName
        $realDir = Join-Path $r.Path '02-资料\realdata'
        New-Item -ItemType Directory -Path $realDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $realDir 'jdata.txt') -Value 'JUNCTION-DATA-OK' -Encoding UTF8
        $linkPath = Join-Path $r.Path '02-资料\link-to-real'
        New-Item -ItemType Junction -Path $linkPath -Target $realDir | Out-Null

        $arch = Move-ProjectToArchive -RootPath $testRoot -ProjectFolderName $folderName -Date $fixedDate
        $archLink = Join-Path $arch.Path '02-资料\link-to-real'
        $archReal = Join-Path $arch.Path '02-资料\realdata'
        $archTarget = [string]((Get-Item -LiteralPath $archLink -Force).Target)
        if ($archTarget -is [array] -or $archTarget -match ' ') {
            $tItem = Get-Item -LiteralPath $archLink -Force
            $archTarget = if ($tItem.Target -is [array]) { [string]$tItem.Target[0] } else { [string]$tItem.Target }
        }
        $archTargetFull = [IO.Path]::GetFullPath($archTarget).TrimEnd('\')
        $archRealFull = [IO.Path]::GetFullPath($archReal).TrimEnd('\')
        $archTargetOk = $archTargetFull.Equals($archRealFull, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $archTargetFull)
        $archDataOk = (Get-Content -LiteralPath (Join-Path $archTargetFull 'jdata.txt') -Raw) -match 'JUNCTION-DATA-OK'

        $rest = Move-ProjectToActive -RootPath $testRoot -RelativePath "2026\$folderName"
        $actLink = Join-Path $rest.Path '02-资料\link-to-real'
        $actReal = Join-Path $rest.Path '02-资料\realdata'
        $tItem2 = Get-Item -LiteralPath $actLink -Force
        $actTarget = if ($tItem2.Target -is [array]) { [string]$tItem2.Target[0] } else { [string]$tItem2.Target }
        $actTargetFull = [IO.Path]::GetFullPath($actTarget).TrimEnd('\')
        $actRealFull = [IO.Path]::GetFullPath($actReal).TrimEnd('\')
        $actTargetOk = $actTargetFull.Equals($actRealFull, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $actTargetFull)
        $actDataOk = (Get-Content -LiteralPath (Join-Path $actTargetFull 'jdata.txt') -Raw) -match 'JUNCTION-DATA-OK'
        $countOk = ($arch.JunctionCount -eq 1) -and ($rest.JunctionCount -eq 1)

        $ok = $archTargetOk -and $archDataOk -and $actTargetOk -and $actDataOk -and $countOk
        Write-Check -Name '带内部Junction恢复→归档后两次Target均正确' -Ok $ok -Detail "archT=$archTargetFull actT=$actTargetFull archOk=$archTargetOk actOk=$actTargetOk countOk=$countOk"
    }
    catch {
        Write-Check -Name '带内部Junction恢复→归档后两次Target均正确' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 15. Fault-injected second retarget rolls back all real junction state ----------
    Write-Host '--- 15. Fault-injected rollback safety ---'
    try {
        $rollbackRoot = Join-Path $testRoot '_rollback_fault'
        $rollbackSourceParent = Join-Path $rollbackRoot 'source-parent'
        $rollbackDestParent = Join-Path $rollbackRoot 'dest-parent'
        $rollbackSource = Join-Path $rollbackSourceParent 'RollbackFaultProject'
        $rollbackDest = Join-Path $rollbackDestParent 'RollbackFaultProject'
        New-Item -ItemType Directory -Path $rollbackSourceParent, $rollbackDestParent -Force | Out-Null
        New-Item -ItemType Directory -Path $rollbackSource -Force | Out-Null

        $targetOne = Join-Path $rollbackSource 'targets\one'
        $targetTwo = Join-Path $rollbackSource 'targets\two'
        $linkDir = Join-Path $rollbackSource 'links'
        New-Item -ItemType Directory -Path $targetOne, $targetTwo, $linkDir -Force | Out-Null
        $sentinelOne = Join-Path $targetOne 'sentinel-one.txt'
        $sentinelTwo = Join-Path $targetTwo 'sentinel-two.txt'
        Set-Content -LiteralPath $sentinelOne -Value 'ROLLBACK-SENTINEL-ONE' -Encoding UTF8
        Set-Content -LiteralPath $sentinelTwo -Value 'ROLLBACK-SENTINEL-TWO' -Encoding UTF8
        $linkOne = Join-Path $linkDir 'one-link'
        $linkTwo = Join-Path $linkDir 'two-link'
        New-Item -ItemType Junction -Path $linkOne -Target $targetOne -ErrorAction Stop | Out-Null
        New-Item -ItemType Junction -Path $linkTwo -Target $targetTwo -ErrorAction Stop | Out-Null
        $beforeLinkOne = Get-Item -LiteralPath $linkOne -Force -ErrorAction Stop
        $beforeLinkTwo = Get-Item -LiteralPath $linkTwo -Force -ErrorAction Stop
        $beforeRawTargetOne = if ($beforeLinkOne.Target -is [array]) { [string]$beforeLinkOne.Target[0] } else { [string]$beforeLinkOne.Target }
        $beforeRawTargetTwo = if ($beforeLinkTwo.Target -is [array]) { [string]$beforeLinkTwo.Target[0] } else { [string]$beforeLinkTwo.Target }

        $module = Get-Module ProjectSystem
        $faultState = [pscustomobject]@{ RetargetAttempts = 0 }
        & $module {
            param($State)
            $script:RollbackFaultState = $State
            $script:RollbackOriginalJunctionSetter = (Get-Command -Name Set-ProjectJunctionTarget -CommandType Function).ScriptBlock
            function script:Set-ProjectJunctionTarget {
                [CmdletBinding()]
                param(
                    [Parameter(Mandatory)][string]$JunctionPath,
                    [Parameter(Mandatory)][string]$NewTarget,
                    [string]$LinkType = '',
                    [string]$ExpectedTarget = ''
                )
                $script:RollbackFaultState.RetargetAttempts++
                if ($script:RollbackFaultState.RetargetAttempts -eq 2) {
                    $secondAttr = [System.IO.File]::GetAttributes($JunctionPath)
                    if (($secondAttr -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
                        throw "Fault fixture expected a reparse point: $JunctionPath"
                    }
                    [System.IO.Directory]::Delete($JunctionPath)
                    throw 'Injected second retarget failure after link deletion'
                }
                & $script:RollbackOriginalJunctionSetter @PSBoundParameters
            }
        } $faultState

        $moveThrew = $false
        $moveError = ''
        try {
            & $module {
                param($Source, $Dest, $SourceParent, $DestParent)
                Invoke-SafeProjectMove -SourcePath $Source -DestPath $Dest -SourceParent $SourceParent -DestParent $DestParent | Out-Null
            } $rollbackSource $rollbackDest $rollbackSourceParent $rollbackDestParent
        }
        catch {
            $moveThrew = $true
            $moveError = $_.Exception.Message
        }

        $sourceExists = Test-Path -LiteralPath $rollbackSource -PathType Container
        $destAbsent = -not (Test-Path -LiteralPath $rollbackDest)
        $sentinelsOk = (Test-Path -LiteralPath $sentinelOne) -and ((Get-Content -LiteralPath $sentinelOne -Raw) -match 'ROLLBACK-SENTINEL-ONE') -and
            (Test-Path -LiteralPath $sentinelTwo) -and ((Get-Content -LiteralPath $sentinelTwo -Raw) -match 'ROLLBACK-SENTINEL-TWO')

        $afterLinkOne = Get-Item -LiteralPath $linkOne -Force -ErrorAction Stop
        $afterLinkTwo = Get-Item -LiteralPath $linkTwo -Force -ErrorAction Stop
        $linkPathsExist = $true
        $afterTargetOne = if ($afterLinkOne.Target -is [array]) { [string]$afterLinkOne.Target[0] } else { [string]$afterLinkOne.Target }
        $afterTargetTwo = if ($afterLinkTwo.Target -is [array]) { [string]$afterLinkTwo.Target[0] } else { [string]$afterLinkTwo.Target }
        $rawTargetsOk = ($afterTargetOne -ceq $beforeRawTargetOne) -and ($afterTargetTwo -ceq $beforeRawTargetTwo)
        $afterTargetOneFull = [IO.Path]::GetFullPath($afterTargetOne).TrimEnd('\', '/')
        $afterTargetTwoFull = [IO.Path]::GetFullPath($afterTargetTwo).TrimEnd('\', '/')
        $expectedTargetOne = [IO.Path]::GetFullPath($targetOne).TrimEnd('\', '/')
        $expectedTargetTwo = [IO.Path]::GetFullPath($targetTwo).TrimEnd('\', '/')
        $targetsOk = $afterTargetOneFull.Equals($expectedTargetOne, [StringComparison]::OrdinalIgnoreCase) -and
            $afterTargetTwoFull.Equals($expectedTargetTwo, [StringComparison]::OrdinalIgnoreCase) -and
            (Test-Path -LiteralPath $afterTargetOneFull) -and (Test-Path -LiteralPath $afterTargetTwoFull)
        $typesOk = ([string]$afterLinkOne.LinkType -eq 'Junction') -and ([string]$afterLinkTwo.LinkType -eq 'Junction')
        $ok = $moveThrew -and ($moveError -match 'Injected second retarget failure after link deletion') -and $sourceExists -and $destAbsent -and
            $sentinelsOk -and $linkPathsExist -and $targetsOk -and $rawTargetsOk -and $typesOk
        Write-Check -Name '第二个Junction删除后重建失败仍完整回滚' -Ok $ok -Detail "threw=$moveThrew source=$sourceExists destAbsent=$destAbsent sentinels=$sentinelsOk links=$linkPathsExist targets=$targetsOk raw=$rawTargetsOk types=$typesOk"
    }
    catch {
        Write-Check -Name '第二个Junction删除后重建失败仍完整回滚' -Ok $false -Detail $_.Exception.Message
    }
    finally {
        # The fault injection modifies module-private state; reload the real module before later checks.
        Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
        Import-Module $modulePath -Force
    }

    # ---------- 16. Safety inventories fail closed on root enumeration failure ----------
    Write-Host '--- 16. Inventory fail-closed ---'
    try {
        $missingInventoryRoot = Join-Path $testRoot ('missing-inventory-' + [guid]::NewGuid().ToString('N'))
        $module = Get-Module ProjectSystem
        $manifestThrew = $false
        $reparseThrew = $false
        $manifestError = ''
        $reparseError = ''
        try {
            & $module { param($Root) Get-ProjectFileManifest -ProjectRoot $Root | Out-Null } $missingInventoryRoot
        }
        catch {
            $manifestThrew = $true
            $manifestError = $_.Exception.Message
        }
        try {
            & $module { param($Root) Get-ProjectReparseInventory -ProjectRoot $Root | Out-Null } $missingInventoryRoot
        }
        catch {
            $reparseThrew = $true
            $reparseError = $_.Exception.Message
        }
        $manifestDiagnostic = $manifestThrew -and $manifestError.Contains($missingInventoryRoot) -and ($manifestError -match '无法枚举项目目录')
        $reparseDiagnostic = $reparseThrew -and $reparseError.Contains($missingInventoryRoot) -and ($reparseError -match '无法枚举项目目录')
        Write-Check -Name '安全清单根读取失败时拒绝返回部分结果' -Ok ($manifestDiagnostic -and $reparseDiagnostic) -Detail "manifestThrew=$manifestThrew reparseThrew=$reparseThrew manifest=$manifestDiagnostic reparse=$reparseDiagnostic"
    }
    catch {
        Write-Check -Name '安全清单根读取失败时拒绝返回部分结果' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 17. Relative SymbolicLink target semantics use the link parent, not process CWD ----------
    Write-Host '--- 17. Relative SymbolicLink target semantics ---'
    try {
        $relativeTargetRoot = Join-Path $testRoot '_relative_symbolic_target'
        $relativeLinkPath = Join-Path $relativeTargetRoot 'links\relative-link'
        $relativeRawTarget = '..\targets\relative-target'
        $relativeExpected = Join-Path $relativeTargetRoot 'targets\relative-target'
        $absoluteExpected = Join-Path $relativeTargetRoot 'targets\absolute-target'
        New-Item -ItemType Directory -Path $relativeExpected, $absoluteExpected, (Split-Path -Parent $relativeLinkPath) -Force | Out-Null
        $module = Get-Module ProjectSystem
        $resolvedRelative = & $module {
            param($LinkPath, $RawTarget)
            Resolve-ProjectReparseTarget -LinkPath $LinkPath -RawTarget $RawTarget
        } $relativeLinkPath $relativeRawTarget
        $resolvedAbsolute = & $module {
            param($LinkPath, $RawTarget)
            Resolve-ProjectReparseTarget -LinkPath $LinkPath -RawTarget $RawTarget
        } $relativeLinkPath $absoluteExpected
        $relativeOk = ([IO.Path]::GetFullPath([string]$resolvedRelative).TrimEnd('\', '/')).Equals(
            [IO.Path]::GetFullPath($relativeExpected).TrimEnd('\', '/'),
            [StringComparison]::OrdinalIgnoreCase
        )
        $absoluteOk = ([IO.Path]::GetFullPath([string]$resolvedAbsolute).TrimEnd('\', '/')).Equals(
            [IO.Path]::GetFullPath($absoluteExpected).TrimEnd('\', '/'),
            [StringComparison]::OrdinalIgnoreCase
        )
        Write-Check -Name '相对SymbolicLink Target按联接父目录解析' -Ok ($relativeOk -and $absoluteOk) -Detail "relative=$relativeOk absolute=$absoluteOk resolvedRelative=$resolvedRelative"
    }
    catch {
        Write-Check -Name '相对SymbolicLink Target按联接父目录解析' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 18. Reparse move mapping preserves relative semantics and external destination ----------
    Write-Host '--- 18. Reparse move semantic mapping ---'
    try {
        $mappingSourceRoot = Join-Path $testRoot '_reparse_mapping_source'
        $mappingDestRoot = Join-Path $testRoot '_reparse_mapping_dest'
        $mappingExternal = Join-Path $testRoot '_reparse_mapping_external'
        $relativeRaw = '..\targets\relative-target'
        $relativeSourceTarget = Join-Path $mappingSourceRoot 'targets\relative-target'
        $relativeDestTarget = Join-Path $mappingDestRoot 'targets\relative-target'
        $absoluteSourceTarget = Join-Path $mappingSourceRoot 'targets\absolute-target'
        $absoluteDestTarget = Join-Path $mappingDestRoot 'targets\absolute-target'
        $module = Get-Module ProjectSystem
        $relativeSpec = & $module {
            param($Inventory, $DestRoot)
            Get-ProjectReparseMoveSpec -Inventory $Inventory -DestRoot $DestRoot
        } ([pscustomobject]@{
                RawTarget = $relativeRaw
                Target = $relativeSourceTarget
                IsInternal = $true
                InternalTargetRelative = 'targets\relative-target'
            }) $mappingDestRoot
        $absoluteSpec = & $module {
            param($Inventory, $DestRoot)
            Get-ProjectReparseMoveSpec -Inventory $Inventory -DestRoot $DestRoot
        } ([pscustomobject]@{
                RawTarget = $absoluteSourceTarget
                Target = $absoluteSourceTarget
                IsInternal = $true
                InternalTargetRelative = 'targets\absolute-target'
            }) $mappingDestRoot
        $externalRelativeSpec = & $module {
            param($Inventory, $DestRoot)
            Get-ProjectReparseMoveSpec -Inventory $Inventory -DestRoot $DestRoot
        } ([pscustomobject]@{
                RawTarget = '..\..\_reparse_mapping_external'
                Target = $mappingExternal
                IsInternal = $false
                InternalTargetRelative = $null
            }) $mappingDestRoot
        $relativeSpecOk = ($relativeSpec.RawTarget -ceq $relativeRaw) -and
            ([IO.Path]::GetFullPath([string]$relativeSpec.ExpectedTarget).TrimEnd('\', '/')).Equals([IO.Path]::GetFullPath($relativeDestTarget).TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)
        $absoluteSpecOk = ([IO.Path]::GetFullPath([string]$absoluteSpec.RawTarget).TrimEnd('\', '/')).Equals([IO.Path]::GetFullPath($absoluteDestTarget).TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase) -and
            ([IO.Path]::GetFullPath([string]$absoluteSpec.ExpectedTarget).TrimEnd('\', '/')).Equals([IO.Path]::GetFullPath($absoluteDestTarget).TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)
        $externalSpecOk = ([IO.Path]::GetFullPath([string]$externalRelativeSpec.RawTarget).TrimEnd('\', '/')).Equals([IO.Path]::GetFullPath($mappingExternal).TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase) -and
            ([IO.Path]::GetFullPath([string]$externalRelativeSpec.ExpectedTarget).TrimEnd('\', '/')).Equals([IO.Path]::GetFullPath($mappingExternal).TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)
        Write-Check -Name '重解析点移动保留相对语义及外部目标' -Ok ($relativeSpecOk -and $absoluteSpecOk -and $externalSpecOk) -Detail "relative=$relativeSpecOk absolute=$absoluteSpecOk external=$externalSpecOk"
    }
    catch {
        Write-Check -Name '重解析点移动保留相对语义及外部目标' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 19. Real directory SymbolicLink move and rollback when Windows grants the required privilege ----------
    Write-Host '--- 19. Directory SymbolicLink move and rollback ---'
    $symbolicRoot = Join-Path $testRoot '_symbolic_link_behavior'
    $symbolicSourceParent = Join-Path $symbolicRoot 'move-source-parent'
    $symbolicDestParent = Join-Path $symbolicRoot 'move-dest-parent'
    $symbolicSource = Join-Path $symbolicSourceParent 'SymbolicMoveProject'
    $symbolicDest = Join-Path $symbolicDestParent 'SymbolicMoveProject'
    $symbolicFixtureReady = $false
    $symbolicFixtureReason = ''
    try {
        New-Item -ItemType Directory -Path $symbolicSourceParent, $symbolicDestParent, $symbolicSource -Force | Out-Null
        $symbolicAbsOneTarget = Join-Path $symbolicSource 'targets\absolute-one'
        $symbolicAbsTwoTarget = Join-Path $symbolicSource 'targets\absolute-two'
        $symbolicRelativeTarget = Join-Path $symbolicSource 'targets\relative'
        $symbolicLinkDir = Join-Path $symbolicSource 'links'
        New-Item -ItemType Directory -Path $symbolicAbsOneTarget, $symbolicAbsTwoTarget, $symbolicRelativeTarget, $symbolicLinkDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $symbolicAbsOneTarget 'one.txt') -Value 'SYMLINK-ABS-ONE' -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $symbolicAbsTwoTarget 'two.txt') -Value 'SYMLINK-ABS-TWO' -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $symbolicRelativeTarget 'relative.txt') -Value 'SYMLINK-RELATIVE' -Encoding UTF8
        $symbolicAbsOneLink = Join-Path $symbolicLinkDir 'absolute-one-link'
        $symbolicAbsTwoLink = Join-Path $symbolicLinkDir 'absolute-two-link'
        $symbolicRelativeLink = Join-Path $symbolicLinkDir 'relative-link'
        New-Item -ItemType SymbolicLink -Path $symbolicAbsOneLink -Target $symbolicAbsOneTarget -ErrorAction Stop | Out-Null
        New-Item -ItemType SymbolicLink -Path $symbolicAbsTwoLink -Target $symbolicAbsTwoTarget -ErrorAction Stop | Out-Null
        New-Item -ItemType SymbolicLink -Path $symbolicRelativeLink -Target '..\targets\relative' -ErrorAction Stop | Out-Null
        $symbolicFixtureReady = $true
    }
    catch {
        $symbolicFixtureReason = $_.Exception.Message
    }

    if (-not $symbolicFixtureReady) {
        Write-Host "  [SKIP] 目录SymbolicLink实机回归未运行：$symbolicFixtureReason" -ForegroundColor DarkYellow
    }
    else {
        try {
            $symbolicAbsOneRawBefore = Get-TestLinkRawTarget -LinkPath $symbolicAbsOneLink
            $symbolicAbsTwoRawBefore = Get-TestLinkRawTarget -LinkPath $symbolicAbsTwoLink
            $symbolicRelativeRawBefore = Get-TestLinkRawTarget -LinkPath $symbolicRelativeLink
            $module = Get-Module ProjectSystem
            & $module {
                param($Source, $Dest, $SourceParent, $DestParent)
                Invoke-SafeProjectMove -SourcePath $Source -DestPath $Dest -SourceParent $SourceParent -DestParent $DestParent | Out-Null
            } $symbolicSource $symbolicDest $symbolicSourceParent $symbolicDestParent

            $symbolicDestAbsOneLink = Join-Path $symbolicDest 'links\absolute-one-link'
            $symbolicDestAbsTwoLink = Join-Path $symbolicDest 'links\absolute-two-link'
            $symbolicDestRelativeLink = Join-Path $symbolicDest 'links\relative-link'
            $symbolicDestAbsOneTarget = Join-Path $symbolicDest 'targets\absolute-one'
            $symbolicDestAbsTwoTarget = Join-Path $symbolicDest 'targets\absolute-two'
            $symbolicDestRelativeTarget = Join-Path $symbolicDest 'targets\relative'
            $symbolicDestAbsOneRaw = Get-TestLinkRawTarget -LinkPath $symbolicDestAbsOneLink
            $symbolicDestAbsTwoRaw = Get-TestLinkRawTarget -LinkPath $symbolicDestAbsTwoLink
            $symbolicDestRelativeRaw = Get-TestLinkRawTarget -LinkPath $symbolicDestRelativeLink
            $symbolicMoveTypesOk = ([string](Get-Item -LiteralPath $symbolicDestAbsOneLink -Force).LinkType -eq 'SymbolicLink') -and
                ([string](Get-Item -LiteralPath $symbolicDestAbsTwoLink -Force).LinkType -eq 'SymbolicLink') -and
                ([string](Get-Item -LiteralPath $symbolicDestRelativeLink -Force).LinkType -eq 'SymbolicLink')
            $symbolicMoveTargetsOk = (Resolve-TestLinkTarget -LinkPath $symbolicDestAbsOneLink -RawTarget $symbolicDestAbsOneRaw).Equals([IO.Path]::GetFullPath($symbolicDestAbsOneTarget).TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase) -and
                (Resolve-TestLinkTarget -LinkPath $symbolicDestAbsTwoLink -RawTarget $symbolicDestAbsTwoRaw).Equals([IO.Path]::GetFullPath($symbolicDestAbsTwoTarget).TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase) -and
                (Resolve-TestLinkTarget -LinkPath $symbolicDestRelativeLink -RawTarget $symbolicDestRelativeRaw).Equals([IO.Path]::GetFullPath($symbolicDestRelativeTarget).TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)
            $symbolicMoveRawOk = ($symbolicDestRelativeRaw -ceq $symbolicRelativeRawBefore)

            & $module {
                param($Source, $Dest, $SourceParent, $DestParent)
                Invoke-SafeProjectMove -SourcePath $Source -DestPath $Dest -SourceParent $SourceParent -DestParent $DestParent | Out-Null
            } $symbolicDest $symbolicSource $symbolicDestParent $symbolicSourceParent
            $symbolicReturnRawOk = ((Get-TestLinkRawTarget -LinkPath $symbolicAbsOneLink) -ceq $symbolicAbsOneRawBefore) -and
                ((Get-TestLinkRawTarget -LinkPath $symbolicAbsTwoLink) -ceq $symbolicAbsTwoRawBefore) -and
                ((Get-TestLinkRawTarget -LinkPath $symbolicRelativeLink) -ceq $symbolicRelativeRawBefore)

            $rollbackSourceParent = Join-Path $symbolicRoot 'rollback-source-parent'
            $rollbackDestParent = Join-Path $symbolicRoot 'rollback-dest-parent'
            $rollbackSource = Join-Path $rollbackSourceParent 'SymbolicRollbackProject'
            $rollbackDest = Join-Path $rollbackDestParent 'SymbolicRollbackProject'
            New-Item -ItemType Directory -Path $rollbackSourceParent, $rollbackDestParent, $rollbackSource -Force | Out-Null
            $rollbackAbsOneTarget = Join-Path $rollbackSource 'targets\absolute-one'
            $rollbackAbsTwoTarget = Join-Path $rollbackSource 'targets\absolute-two'
            $rollbackRelativeTarget = Join-Path $rollbackSource 'targets\relative'
            $rollbackLinkDir = Join-Path $rollbackSource 'links'
            New-Item -ItemType Directory -Path $rollbackAbsOneTarget, $rollbackAbsTwoTarget, $rollbackRelativeTarget, $rollbackLinkDir -Force | Out-Null
            $rollbackAbsOneLink = Join-Path $rollbackLinkDir 'absolute-one-link'
            $rollbackAbsTwoLink = Join-Path $rollbackLinkDir 'absolute-two-link'
            $rollbackRelativeLink = Join-Path $rollbackLinkDir 'relative-link'
            New-Item -ItemType SymbolicLink -Path $rollbackAbsOneLink -Target $rollbackAbsOneTarget -ErrorAction Stop | Out-Null
            New-Item -ItemType SymbolicLink -Path $rollbackAbsTwoLink -Target $rollbackAbsTwoTarget -ErrorAction Stop | Out-Null
            New-Item -ItemType SymbolicLink -Path $rollbackRelativeLink -Target '..\targets\relative' -ErrorAction Stop | Out-Null
            $rollbackAbsOneRawBefore = Get-TestLinkRawTarget -LinkPath $rollbackAbsOneLink
            $rollbackAbsTwoRawBefore = Get-TestLinkRawTarget -LinkPath $rollbackAbsTwoLink
            $rollbackRelativeRawBefore = Get-TestLinkRawTarget -LinkPath $rollbackRelativeLink

            $faultState = [pscustomobject]@{ RetargetAttempts = 0 }
            & $module {
                param($State)
                $script:RollbackFaultState = $State
                $script:RollbackOriginalJunctionSetter = (Get-Command -Name Set-ProjectJunctionTarget -CommandType Function).ScriptBlock
                function script:Set-ProjectJunctionTarget {
                    [CmdletBinding()]
                    param(
                        [Parameter(Mandatory)][string]$JunctionPath,
                        [Parameter(Mandatory)][string]$NewTarget,
                        [string]$LinkType = '',
                        [string]$ExpectedTarget = ''
                    )
                    $script:RollbackFaultState.RetargetAttempts++
                    if ($script:RollbackFaultState.RetargetAttempts -eq 2) {
                        [System.IO.Directory]::Delete($JunctionPath)
                        throw 'Injected second SymbolicLink recreate failure after link deletion'
                    }
                    & $script:RollbackOriginalJunctionSetter @PSBoundParameters
                }
            } $faultState
            $symbolicRollbackThrew = $false
            $symbolicRollbackError = ''
            try {
                & $module {
                    param($Source, $Dest, $SourceParent, $DestParent)
                    Invoke-SafeProjectMove -SourcePath $Source -DestPath $Dest -SourceParent $SourceParent -DestParent $DestParent | Out-Null
                } $rollbackSource $rollbackDest $rollbackSourceParent $rollbackDestParent
            }
            catch {
                $symbolicRollbackThrew = $true
                $symbolicRollbackError = $_.Exception.Message
            }
            finally {
                Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
                Import-Module $modulePath -Force
            }

            $rollbackLinks = @(Get-ChildItem -LiteralPath $rollbackLinkDir -Force | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint })
            $symbolicRollbackLinksOk = ($rollbackLinks.Count -eq 3) -and
                ([string](Get-Item -LiteralPath $rollbackAbsOneLink -Force).LinkType -eq 'SymbolicLink') -and
                ([string](Get-Item -LiteralPath $rollbackAbsTwoLink -Force).LinkType -eq 'SymbolicLink') -and
                ([string](Get-Item -LiteralPath $rollbackRelativeLink -Force).LinkType -eq 'SymbolicLink')
            $symbolicRollbackRawOk = ((Get-TestLinkRawTarget -LinkPath $rollbackAbsOneLink) -ceq $rollbackAbsOneRawBefore) -and
                ((Get-TestLinkRawTarget -LinkPath $rollbackAbsTwoLink) -ceq $rollbackAbsTwoRawBefore) -and
                ((Get-TestLinkRawTarget -LinkPath $rollbackRelativeLink) -ceq $rollbackRelativeRawBefore)
            $symbolicRollbackTargetsOk = (Resolve-TestLinkTarget -LinkPath $rollbackAbsOneLink -RawTarget (Get-TestLinkRawTarget -LinkPath $rollbackAbsOneLink)).Equals([IO.Path]::GetFullPath($rollbackAbsOneTarget).TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase) -and
                (Resolve-TestLinkTarget -LinkPath $rollbackAbsTwoLink -RawTarget (Get-TestLinkRawTarget -LinkPath $rollbackAbsTwoLink)).Equals([IO.Path]::GetFullPath($rollbackAbsTwoTarget).TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase) -and
                (Resolve-TestLinkTarget -LinkPath $rollbackRelativeLink -RawTarget (Get-TestLinkRawTarget -LinkPath $rollbackRelativeLink)).Equals([IO.Path]::GetFullPath($rollbackRelativeTarget).TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)
            $symbolicMoveAndRollbackOk = $symbolicMoveTypesOk -and $symbolicMoveTargetsOk -and $symbolicMoveRawOk -and $symbolicReturnRawOk -and
                $symbolicRollbackThrew -and ($symbolicRollbackError -match 'Injected second SymbolicLink recreate failure after link deletion') -and
                (Test-Path -LiteralPath $rollbackSource -PathType Container) -and (-not (Test-Path -LiteralPath $rollbackDest)) -and
                $symbolicRollbackLinksOk -and $symbolicRollbackRawOk -and $symbolicRollbackTargetsOk
            Write-Check -Name '目录SymbolicLink绝对相对移动与删除后回滚语义正确' -Ok $symbolicMoveAndRollbackOk -Detail "moveTypes=$symbolicMoveTypesOk moveTargets=$symbolicMoveTargetsOk moveRaw=$symbolicMoveRawOk returnRaw=$symbolicReturnRawOk rollbackThrew=$symbolicRollbackThrew rollbackLinks=$symbolicRollbackLinksOk rollbackRaw=$symbolicRollbackRawOk rollbackTargets=$symbolicRollbackTargetsOk"
        }
        catch {
            Write-Check -Name '目录SymbolicLink绝对相对移动与删除后回滚语义正确' -Ok $false -Detail $_.Exception.Message
        }
    }

    # ---------- 20. SymbolicLink capability preflight fails before Move-Item ----------
    Write-Host '--- 20. SymbolicLink capability preflight ---'
    try {
        $preflightRoot = Join-Path $testRoot '_symbolic_preflight'
        $preflightSourceParent = Join-Path $preflightRoot 'source-parent'
        $preflightDestParent = Join-Path $preflightRoot 'dest-parent'
        $preflightSource = Join-Path $preflightSourceParent 'PreflightProject'
        $preflightDest = Join-Path $preflightDestParent 'PreflightProject'
        $preflightTarget = Join-Path $preflightSource 'targets\internal'
        $preflightLinkDir = Join-Path $preflightSource 'links'
        $preflightLink = Join-Path $preflightLinkDir 'requires-symbolic-rewrite'
        New-Item -ItemType Directory -Path $preflightSourceParent, $preflightDestParent, $preflightTarget, $preflightLinkDir -Force | Out-Null
        $preflightSentinel = Join-Path $preflightSource 'source-sentinel.txt'
        Set-Content -LiteralPath $preflightSentinel -Value 'PREFLIGHT-SOURCE-UNCHANGED' -Encoding UTF8
        New-Item -ItemType Junction -Path $preflightLink -Target $preflightTarget -ErrorAction Stop | Out-Null
        $preflightRawBefore = Get-TestLinkRawTarget -LinkPath $preflightLink
        $preflightTargetFull = Resolve-TestLinkTarget -LinkPath $preflightLink -RawTarget $preflightRawBefore

        $forcedSymbolicInventory = [pscustomobject]@{
            RelativePath           = 'links\requires-symbolic-rewrite'
            RawTarget              = $preflightRawBefore
            Target                 = $preflightTargetFull
            LinkType               = 'SymbolicLink'
            IsInternal             = $true
            InternalTargetRelative = 'targets\internal'
        }
        $module = Get-Module ProjectSystem
        & $module {
            param($Inventory)
            $script:ForcedSymbolicInventory = $Inventory
            function script:Get-ProjectReparseInventory {
                [CmdletBinding()]
                param([Parameter(Mandatory)][string]$ProjectRoot)
                return @($script:ForcedSymbolicInventory)
            }
            function script:Move-Item {
                throw 'FAULT: Move-Item must not run when SymbolicLink preflight is unavailable'
            }
        } $forcedSymbolicInventory

        $preflightThrew = $false
        $preflightError = ''
        try {
            & $module {
                param($Source, $Dest, $SourceParent, $DestParent)
                Invoke-SafeProjectMove -SourcePath $Source -DestPath $Dest -SourceParent $SourceParent -DestParent $DestParent | Out-Null
            } $preflightSource $preflightDest $preflightSourceParent $preflightDestParent
        }
        catch {
            $preflightThrew = $true
            $preflightError = $_.Exception.Message
        }

        $preflightSourceUnchanged = (Test-Path -LiteralPath $preflightSource -PathType Container) -and
            (-not (Test-Path -LiteralPath $preflightDest)) -and
            ((Get-Content -LiteralPath $preflightSentinel -Raw) -match 'PREFLIGHT-SOURCE-UNCHANGED')
        $preflightLinkItem = Get-Item -LiteralPath $preflightLink -Force -ErrorAction Stop
        $preflightLinkUnchanged = ([string]$preflightLinkItem.LinkType -eq 'Junction') -and
            ((Get-TestLinkRawTarget -LinkPath $preflightLink) -ceq $preflightRawBefore) -and
            (Resolve-TestLinkTarget -LinkPath $preflightLink -RawTarget (Get-TestLinkRawTarget -LinkPath $preflightLink)).Equals($preflightTargetFull, [StringComparison]::OrdinalIgnoreCase)
        $preflightOk = $preflightThrew -and ($preflightError -match '目录 SymbolicLink 创建预检失败') -and
            ($preflightError -notmatch 'FAULT: Move-Item') -and $preflightSourceUnchanged -and $preflightLinkUnchanged
        Write-Check -Name 'SymbolicLink能力不可用时移动前拒绝且源保持不变' -Ok $preflightOk -Detail "threw=$preflightThrew sourceUnchanged=$preflightSourceUnchanged linkUnchanged=$preflightLinkUnchanged error=$preflightError"
    }
    catch {
        Write-Check -Name 'SymbolicLink能力不可用时移动前拒绝且源保持不变' -Ok $false -Detail $_.Exception.Message
    }
    finally {
        Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
        Import-Module $modulePath -Force
    }

    # ---------- 21. Rollback leaves an already-correct untouched external link alone ----------
    Write-Host '--- 21. Rollback avoids untouched link recreation ---'
    try {
        $untouchedRoot = Join-Path $testRoot '_rollback_untouched_link'
        $untouchedSourceParent = Join-Path $untouchedRoot 'source-parent'
        $untouchedDestParent = Join-Path $untouchedRoot 'dest-parent'
        $untouchedExternalRoot = Join-Path $untouchedRoot 'external-target'
        $untouchedSource = Join-Path $untouchedSourceParent 'UntouchedLinkProject'
        $untouchedDest = Join-Path $untouchedDestParent 'UntouchedLinkProject'
        $untouchedInternalTarget = Join-Path $untouchedSource 'targets\internal'
        $untouchedLinkDir = Join-Path $untouchedSource 'links'
        $untouchedExternalLink = Join-Path $untouchedLinkDir 'external-untouched'
        $untouchedInternalLink = Join-Path $untouchedLinkDir 'internal-fail'
        New-Item -ItemType Directory -Path $untouchedSourceParent, $untouchedDestParent, $untouchedExternalRoot, $untouchedInternalTarget, $untouchedLinkDir -Force | Out-Null
        $untouchedExternalSentinel = Join-Path $untouchedExternalRoot 'external-sentinel.txt'
        $untouchedInternalSentinel = Join-Path $untouchedInternalTarget 'internal-sentinel.txt'
        Set-Content -LiteralPath $untouchedExternalSentinel -Value 'EXTERNAL-UNTOUCHED' -Encoding UTF8
        Set-Content -LiteralPath $untouchedInternalSentinel -Value 'INTERNAL-ROLLBACK' -Encoding UTF8
        New-Item -ItemType Junction -Path $untouchedExternalLink -Target $untouchedExternalRoot -ErrorAction Stop | Out-Null
        New-Item -ItemType Junction -Path $untouchedInternalLink -Target $untouchedInternalTarget -ErrorAction Stop | Out-Null
        $untouchedExternalRawBefore = Get-TestLinkRawTarget -LinkPath $untouchedExternalLink
        $untouchedInternalRawBefore = Get-TestLinkRawTarget -LinkPath $untouchedInternalLink
        $untouchedExternalTargetFull = Resolve-TestLinkTarget -LinkPath $untouchedExternalLink -RawTarget $untouchedExternalRawBefore
        $untouchedInternalTargetFull = Resolve-TestLinkTarget -LinkPath $untouchedInternalLink -RawTarget $untouchedInternalRawBefore

        $module = Get-Module ProjectSystem
        $untouchedFaultState = [pscustomobject]@{ InternalFaultIssued = $false }
        & $module {
            param($State)
            $script:UntouchedFaultState = $State
            $script:UntouchedOriginalJunctionSetter = (Get-Command -Name Set-ProjectJunctionTarget -CommandType Function).ScriptBlock
            function script:Set-ProjectJunctionTarget {
                [CmdletBinding()]
                param(
                    [Parameter(Mandatory)][string]$JunctionPath,
                    [Parameter(Mandatory)][string]$NewTarget,
                    [string]$LinkType = '',
                    [string]$ExpectedTarget = ''
                )
                if ($JunctionPath -match '[\\/]internal-fail$' -and -not $script:UntouchedFaultState.InternalFaultIssued) {
                    $script:UntouchedFaultState.InternalFaultIssued = $true
                    throw 'Injected unrelated internal retarget failure'
                }
                if ($JunctionPath -match '[\\/]external-untouched$') {
                    throw 'FAULT: rollback tried to recreate an untouched external link'
                }
                & $script:UntouchedOriginalJunctionSetter @PSBoundParameters
            }
        } $untouchedFaultState

        $untouchedMoveThrew = $false
        $untouchedMoveError = ''
        try {
            & $module {
                param($Source, $Dest, $SourceParent, $DestParent)
                Invoke-SafeProjectMove -SourcePath $Source -DestPath $Dest -SourceParent $SourceParent -DestParent $DestParent | Out-Null
            } $untouchedSource $untouchedDest $untouchedSourceParent $untouchedDestParent
        }
        catch {
            $untouchedMoveThrew = $true
            $untouchedMoveError = $_.Exception.Message
        }

        $untouchedSourceStateOk = (Test-Path -LiteralPath $untouchedSource -PathType Container) -and (-not (Test-Path -LiteralPath $untouchedDest)) -and
            ((Get-Content -LiteralPath $untouchedExternalSentinel -Raw) -match 'EXTERNAL-UNTOUCHED') -and
            ((Get-Content -LiteralPath $untouchedInternalSentinel -Raw) -match 'INTERNAL-ROLLBACK')
        $untouchedExternalItem = Get-Item -LiteralPath $untouchedExternalLink -Force -ErrorAction Stop
        $untouchedInternalItem = Get-Item -LiteralPath $untouchedInternalLink -Force -ErrorAction Stop
        $untouchedLinksOk = ([string]$untouchedExternalItem.LinkType -eq 'Junction') -and
            ([string]$untouchedInternalItem.LinkType -eq 'Junction') -and
            ((Get-TestLinkRawTarget -LinkPath $untouchedExternalLink) -ceq $untouchedExternalRawBefore) -and
            ((Get-TestLinkRawTarget -LinkPath $untouchedInternalLink) -ceq $untouchedInternalRawBefore) -and
            (Resolve-TestLinkTarget -LinkPath $untouchedExternalLink -RawTarget (Get-TestLinkRawTarget -LinkPath $untouchedExternalLink)).Equals($untouchedExternalTargetFull, [StringComparison]::OrdinalIgnoreCase) -and
            (Resolve-TestLinkTarget -LinkPath $untouchedInternalLink -RawTarget (Get-TestLinkRawTarget -LinkPath $untouchedInternalLink)).Equals($untouchedInternalTargetFull, [StringComparison]::OrdinalIgnoreCase)
        $untouchedRollbackProved = $untouchedMoveThrew -and ($untouchedMoveError -match '安全移动失败；回滚验证完成') -and
            ($untouchedMoveError -match 'Injected unrelated internal retarget failure') -and
            ($untouchedMoveError -notmatch 'ROLLBACK-FAILED') -and ($untouchedMoveError -notmatch 'FAULT: rollback tried')
        $untouchedOk = $untouchedSourceStateOk -and $untouchedLinksOk -and $untouchedRollbackProved
        Write-Check -Name '无关失败回滚不重建未触及的外部联接' -Ok $untouchedOk -Detail "sourceState=$untouchedSourceStateOk links=$untouchedLinksOk rollbackProved=$untouchedRollbackProved error=$untouchedMoveError"
    }
    catch {
        Write-Check -Name '无关失败回滚不重建未触及的外部联接' -Ok $false -Detail $_.Exception.Message
    }
    finally {
        Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
        Import-Module $modulePath -Force
    }

    # ---------- 22. GUI new restore controls (SelfTest already ran; re-check output markers) ----------
    Write-Host '--- 22. GUI restore controls ---'
    if ($SkipSelfTest) {
        Write-Check -Name 'GUI新增恢复控件存在' -Ok $false -Detail 'SkipSelfTest set'
    }
    else {
        try {
            $restoreGuiRoot = Join-Path $testRoot 'v1-restore-gui-root'
            $restoreGuiSettings = Join-Path $testRoot 'v1-restore-gui-state\settings.json'
            New-Item -ItemType Directory -Path $restoreGuiRoot -Force | Out-Null
            $restoreGuiState = Initialize-ProjectSystemSettings -ProjectRoot $restoreGuiRoot -SettingsPath $restoreGuiSettings
            Assert-True ($restoreGuiState.Mode -eq 'Ready') 'restore GUI self-test requires explicit V1 setup'
            $out = & pwsh -NoProfile -File $launcherPath -SelfTest -ProjectsRoot $restoreGuiRoot -SettingsPath $restoreGuiSettings 2>&1 | Out-String
            $code = $LASTEXITCODE
            $ok = ($out -match 'GUI_LOAD_OK=1') -and ($out -match 'RESTORE_CONTROLS_OK=1') -and ($code -eq 0)
            Write-Check -Name 'GUI新增恢复控件存在' -Ok $ok -Detail "exit=$code hasRestore=$($out -match 'RESTORE_CONTROLS_OK=1')"
        }
        catch {
            Write-Check -Name 'GUI新增恢复控件存在' -Ok $false -Detail $_.Exception.Message
        }
    }

    # ---------- 23. Reject year dir / container / traversal for restore ----------
    Write-Host '--- 23. Restore path rejects ---'
    try {
        $rejYear = $false
        $rejContainer = $false
        $rejTravel = $false
        $rejNested = $false
        try { Move-ProjectToActive -RootPath $testRoot -RelativePath '2026' | Out-Null } catch { $rejYear = $true }
        try { Move-ProjectToActive -RootPath $testRoot -RelativePath '2026\桌面归档-2026-08-08' | Out-Null } catch { $rejContainer = $true }
        try { Move-ProjectToActive -RootPath $testRoot -RelativePath '..\..\Windows' | Out-Null } catch { $rejTravel = $true }
        try { Move-ProjectToActive -RootPath $testRoot -RelativePath '2026\桌面归档-2026-08-08\旧项甲\内部子目录' | Out-Null } catch { $rejNested = $true }
        $ok = $rejYear -and $rejContainer -and $rejTravel -and $rejNested
        Write-Check -Name '恢复拒绝年份/容器/穿越/内部子目录' -Ok $ok -Detail "year=$rejYear container=$rejContainer travel=$rejTravel nested=$rejNested"
    }
    catch {
        Write-Check -Name '恢复拒绝年份/容器/穿越/内部子目录' -Ok $false -Detail $_.Exception.Message
    }

    # ---------- 24. GUI callbacks survive form construction scope ----------
    Write-Host '--- 24. GUI callback scope ---'
    $interactionForm = $null
    try {
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing

        # Execute the real form factory from the launcher, then invoke callbacks only
        # after the factory has returned. This is the lifetime used by the real GUI.
        # Structure handlers also close over Assert-LauncherStructureReady; define it too.
        $launcherSource = Get-Content -LiteralPath $launcherPath -Raw -Encoding UTF8
        $parseTokens = $null
        $parseErrors = $null
        $launcherAst = [System.Management.Automation.Language.Parser]::ParseInput(
            $launcherSource,
            [ref]$parseTokens,
            [ref]$parseErrors
        )
        if ($parseErrors.Count -gt 0) {
            throw "启动器语法解析失败：$($parseErrors[0].Message)"
        }
        foreach ($helperName in @(
                'Assert-LauncherStructureReady',
                'Invoke-LauncherBusyAction',
                'Get-LauncherUpdateAvailableChoices',
                'Convert-LauncherUpdateCheckStatusToUi',
                'New-LauncherUpdateAvailablePrompt',
                'Start-LauncherPwshProcess',
                'New-LauncherUpdateHandshakePath',
                'Start-LauncherFormalUpdateProcess',
                'Read-LauncherUpdateHandshake',
                'Remove-LauncherUpdateHandshake',
                'Convert-LauncherUpdateChoiceResult',
                'Convert-LauncherUpdateCheckJson',
                'New-LauncherForm'
            )) {
            $helperAst = $launcherAst.Find({
                    param($Node)
                    $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                        $Node.Name -eq $helperName
                }, $true)
            if ($null -eq $helperAst) {
                throw "启动器缺少 $helperName"
            }
            Invoke-Expression $helperAst.Extent.Text
        }

        $interactionRoot = Join-Path $testRoot 'gui-interactions'
        $interactionSettings = Join-Path $testRoot 'gui-interactions-settings.json'
        New-Item -ItemType Directory -Path $interactionRoot -Force | Out-Null
        foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $interactionRoot $coreName) -Force | Out-Null
        }
        $interactionReady = Initialize-ProjectSystemSettings -ProjectRoot $interactionRoot -SettingsPath $interactionSettings
        Assert-True ($interactionReady.Mode -eq 'Ready') 'GUI callback scope requires a Ready V1 settings fixture'
        $interactionForm = New-LauncherForm -Root $interactionRoot -SettingsPath $interactionSettings
        $findControl = {
            param($Root, $Name)
            $stack = [System.Collections.Generic.Stack[object]]::new()
            $stack.Push($Root)
            while ($stack.Count -gt 0) {
                $c = $stack.Pop()
                if ($c -is [System.Windows.Forms.Control]) {
                    if ([string]$c.Name -eq $Name) { return $c }
                    foreach ($child in @($c.Controls)) { $stack.Push($child) }
                }
            }
            return $null
        }
        $onClick = [System.Windows.Forms.Control].GetMethod(
            'OnClick',
            [System.Reflection.BindingFlags]'Instance,NonPublic'
        )
        $eventErrors = [System.Collections.Generic.List[string]]::new()
        foreach ($buttonName in @('btnRefresh', 'btnArchive', 'btnRestore')) {
            $button = & $findControl $interactionForm $buttonName
            if ($null -eq $button) {
                $eventErrors.Add("缺少按钮：$buttonName")
                continue
            }
            try {
                $null = $onClick.Invoke($button, @([System.EventArgs]::Empty))
            }
            catch {
                $eventErrors.Add("$buttonName：$($_.Exception.GetBaseException().Message)")
            }
        }
        $statusControl = & $findControl $interactionForm 'lblStatus'
        $statusText = if ($null -ne $statusControl) { [string]$statusControl.Text } else { '' }
        # Empty selection should surface a non-mutating guidance message (V1 home wording).
        $callbacksOk = ($eventErrors.Count -eq 0) -and (
            $statusText -match '请先选择|请选择已完成|请选择可归档|就绪|刷新'
        )
        Write-Check -Name '窗口创建完成后刷新/归档/恢复回调仍可执行' -Ok $callbacksOk -Detail "errors=$($eventErrors -join ' | '); status=$statusText"
    }
    catch {
        Write-Check -Name '窗口创建完成后刷新/归档/恢复回调仍可执行' -Ok $false -Detail $_.Exception.Message
    }
    finally {
        if ($null -ne $interactionForm) {
            $interactionForm.Dispose()
        }
    }

    # ---------- 24b. Real update-check timer lifetime ----------
    Write-Host '--- 24b. Update-check timer lifetime ---'
    $updateTimerForm = $null
    $updateTimerDriver = $null
    try {
        $updateTimerArea = Join-Path $testRoot 'gui-update-timer'
        New-Item -ItemType Directory -Path $updateTimerArea -Force | Out-Null
        $updateTimerStub = Join-Path $updateTimerArea 'Maintenance-Stub.ps1'
        $updateTimerStubSource = @'
#Requires -Version 7.0
param(
    [string]$Action,
    [string]$ProgramRoot,
    [string]$SettingsPath,
    [switch]$Json,
    [int]$TimeoutSeconds
)
[pscustomobject][ordered]@{
    ok = $false
    status = 'InstallUnverifiable'
    statusText = '安装不可验证'
    installedVersion = ''
    latestVersion = ''
    releaseId = ''
    tag = ''
    assetId = ''
    digest = ''
    htmlUrl = ''
    userMessage = '当前安装无法验证。'
    technicalDetail = 'ProjectSystem.release.json is missing'
    rolledBack = $false
    backupPath = ''
} | ConvertTo-Json -Compress
'@
        [IO.File]::WriteAllText($updateTimerStub, $updateTimerStubSource, [Text.UTF8Encoding]::new($false))

        $updateTimerForm = New-LauncherForm `
            -Root $interactionRoot `
            -SettingsPath $interactionSettings `
            -MaintenancePath $updateTimerStub `
            -UpdateCheckTimeoutSeconds 2 `
            -UpdateHandshakeTimeoutSeconds 2
        $findUpdateControl = {
            param($Root, $Name)
            $stack = [System.Collections.Generic.Stack[object]]::new()
            $stack.Push($Root)
            while ($stack.Count -gt 0) {
                $control = $stack.Pop()
                if ($control -is [System.Windows.Forms.Control]) {
                    if ([string]$control.Name -eq $Name) { return $control }
                    foreach ($child in @($control.Controls)) { $stack.Push($child) }
                }
            }
            return $null
        }
        $updateButton = & $findUpdateControl $updateTimerForm 'btnCheckUpdate'
        $updateLabel = & $findUpdateControl $updateTimerForm 'lblUpdateStatus'
        Assert-True ($null -ne $updateButton -and $null -ne $updateLabel) 'update timer test controls'

        $updateTimerState = @{
            Clicked = $false
            Done = $false
            Started = [datetime]::UtcNow
        }
        $updateTimerDriver = New-Object System.Windows.Forms.Timer
        $updateTimerDriver.Interval = 100
        $updateTimerDriver.add_Tick({
                if (-not [bool]$updateTimerState.Clicked) {
                    $updateTimerState.Clicked = $true
                    $updateButton.PerformClick()
                    return
                }
                if ([string]$updateLabel.Text -ne '正在检查更新…') {
                    $updateTimerState.Done = $true
                    $updateTimerDriver.Stop()
                    $updateTimerForm.Close()
                    return
                }
                if (([datetime]::UtcNow - [datetime]$updateTimerState.Started).TotalSeconds -gt 4) {
                    $updateTimerDriver.Stop()
                    $updateTimerForm.Close()
                }
            }.GetNewClosure())
        $updateTimerForm.add_Shown({ $updateTimerDriver.Start() }.GetNewClosure())
        [void]$updateTimerForm.ShowDialog()

        Assert-True ([bool]$updateTimerState.Done) "real update-check timer never completed; label=$($updateLabel.Text)"
        Assert-True ([bool]$updateButton.Enabled) 'check-update button must be restored after result'
        Assert-True ([string]$updateLabel.Text -match '正式安装|无法在线更新') "source-tree feedback must be explicit: $($updateLabel.Text)"
        Write-Check -Name '真实主页检查更新会完成轮询并恢复按钮' -Ok $true
    }
    catch {
        Write-Check -Name '真实主页检查更新会完成轮询并恢复按钮' -Ok $false -Detail $_.Exception.Message
    }
    finally {
        if ($null -ne $updateTimerDriver) { $updateTimerDriver.Stop(); $updateTimerDriver.Dispose() }
        if ($null -ne $updateTimerForm) { $updateTimerForm.Dispose() }
    }

    # ---------- 24c. Real update-check terminal paths and handshake lifecycle ----------
    Write-Host '--- 24c. Update-check terminal paths / handshake lifecycle ---'
    $updateLifecycleArea = Join-Path $testRoot 'gui-update-lifecycle'
    New-Item -ItemType Directory -Path $updateLifecycleArea -Force | Out-Null
    $updateLifecycleStub = Join-Path $updateLifecycleArea 'Maintenance-Lifecycle-Stub.ps1'
    $updateLifecycleStubSource = @'
#Requires -Version 7.0
param(
    [string]$Action,
    [string]$ProgramRoot,
    [string]$SettingsPath,
    [switch]$Json,
    [int]$TimeoutSeconds,
    [switch]$ConfirmUpdate,
    [switch]$ShowProgress,
    [switch]$RestartHome,
    [string]$HandshakePath,
    [string]$ExpectedReleaseId,
    [string]$ExpectedTag,
    [string]$ExpectedAssetId,
    [string]$ExpectedDigest,
    [int]$WaitForPid,
    [string]$FixtureRoot
)
$mode = [string]$env:PROJECTSYSTEM_UI_TEST_MODE
$pidMarker = Join-Path $PSScriptRoot ($mode + '.pid')
$handshakeMarker = Join-Path $PSScriptRoot ($mode + '.handshake')

if ($Action -eq 'Check') {
    switch ($mode) {
        'Malformed' { 'not-json'; exit 0 }
        'Empty' { exit 0 }
        'CheckHang' {
            [IO.File]::WriteAllText($pidMarker, [string]$PID, [Text.UTF8Encoding]::new($false))
            Start-Sleep -Seconds 30
            exit 0
        }
    }
    $status = if ($mode -eq 'UpToDate') { 'UpToDate' } else { 'UpdateAvailable' }
    [pscustomobject][ordered]@{
        ok = $true
        status = $status
        statusText = $status
        installedVersion = '1.0.0'
        latestVersion = if ($status -eq 'UpToDate') { '1.0.0' } else { '1.0.1' }
        releaseId = 'fixture-release'
        tag = 'v1.0.1'
        assetId = 'fixture-asset'
        digest = ('a' * 64)
        htmlUrl = ''
        userMessage = $status
        technicalDetail = ''
        rolledBack = $false
        backupPath = ''
    } | ConvertTo-Json -Compress
    exit 0
}

if ($Action -eq 'Update') {
    [IO.File]::WriteAllText($pidMarker, [string]$PID, [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText($handshakeMarker, [string]$HandshakePath, [Text.UTF8Encoding]::new($false))
    switch ($mode) {
        'HandshakeSuccess' {
            [IO.File]::WriteAllText($HandshakePath, '{"ok":true,"phase":"eligible","detail":"fixture eligible"}', [Text.UTF8Encoding]::new($false))
            Start-Sleep -Seconds 2
            exit 0
        }
        'HandshakeFailure' {
            [IO.File]::WriteAllText($HandshakePath, '{"ok":false,"phase":"refused","detail":"fixture refused"}', [Text.UTF8Encoding]::new($false))
            Start-Sleep -Seconds 30
            exit 1
        }
        'HandshakeExit' { exit 1 }
        default {
            Start-Sleep -Seconds 30
            exit 0
        }
    }
}
exit 1
'@
    [IO.File]::WriteAllText($updateLifecycleStub, $updateLifecycleStubSource, [Text.UTF8Encoding]::new($false))

    function Invoke-VerifyLauncherModalScenario {
        param(
            [Parameter(Mandatory)]$Form,
            [Parameter(Mandatory)]$Button,
            [Parameter(Mandatory)]$Label,
            [Parameter(Mandatory)][scriptblock]$Completion,
            [int]$TimeoutMilliseconds = 6000
        )
        $driverState = @{
            Clicked = $false
            Completed = $false
            DriverClosed = $false
            TimedOut = $false
            Started = [datetime]::UtcNow
        }
        $driver = New-Object System.Windows.Forms.Timer
        $driver.Interval = 100
        $driver.add_Tick({
                if (-not [bool]$driverState.Clicked) {
                    $driverState.Clicked = $true
                    $Button.PerformClick()
                    return
                }
                if (& $Completion $Form $Button $Label) {
                    $driverState.Completed = $true
                    $driverState.DriverClosed = $true
                    $driver.Stop()
                    $Form.Close()
                    return
                }
                if (([datetime]::UtcNow - [datetime]$driverState.Started).TotalMilliseconds -gt $TimeoutMilliseconds) {
                    $driverState.TimedOut = $true
                    $driverState.DriverClosed = $true
                    $driver.Stop()
                    $Form.Close()
                }
            }.GetNewClosure())
        $Form.add_Shown({ $driver.Start() }.GetNewClosure())
        try {
            [void]$Form.ShowDialog()
        }
        finally {
            $driver.Stop()
            $driver.Dispose()
        }
        return [pscustomobject]$driverState
    }

    function Test-VerifyProcessAlive {
        param([AllowNull()][string]$PidText)
        if ([string]::IsNullOrWhiteSpace($PidText)) { return $false }
        return $null -ne (Get-Process -Id ([int]$PidText) -ErrorAction SilentlyContinue)
    }

    $previousUiTestMode = [Environment]::GetEnvironmentVariable('PROJECTSYSTEM_UI_TEST_MODE', 'Process')
    try {
        $checkTerminalDetails = [System.Collections.Generic.List[string]]::new()
        foreach ($checkCase in @(
                @{ Mode = 'UpToDate'; Match = '最新版本' },
                @{ Mode = 'Malformed'; Match = '检查更新失败' },
                @{ Mode = 'Empty'; Match = '检查更新失败' },
                @{ Mode = 'CheckHang'; Match = '检查更新超时' }
            )) {
            $env:PROJECTSYSTEM_UI_TEST_MODE = [string]$checkCase.Mode
            $caseForm = New-LauncherForm `
                -Root $interactionRoot `
                -SettingsPath $interactionSettings `
                -MaintenancePath $updateLifecycleStub `
                -UpdateCheckTimeoutSeconds 1 `
                -UpdateHandshakeTimeoutSeconds 1
            try {
                $caseButton = & $findUpdateControl $caseForm 'btnCheckUpdate'
                $caseLabel = & $findUpdateControl $caseForm 'lblUpdateStatus'
                $caseResult = Invoke-VerifyLauncherModalScenario `
                    -Form $caseForm `
                    -Button $caseButton `
                    -Label $caseLabel `
                    -Completion { param($f, $b, $l) $b.Enabled -and [string]$l.Text -ne '正在检查更新…' } `
                    -TimeoutMilliseconds 5000
                Assert-True ($caseResult.Completed -and -not $caseResult.TimedOut) "$($checkCase.Mode) must reach a UI terminal state"
                Assert-True ($caseButton.Enabled -and [string]$caseLabel.Text -match [string]$checkCase.Match) "$($checkCase.Mode) terminal UI: $($caseLabel.Text)"
                if ($checkCase.Mode -eq 'CheckHang') {
                    $pidPath = Join-Path $updateLifecycleArea 'CheckHang.pid'
                    $pidText = if (Test-Path -LiteralPath $pidPath) { Get-Content -LiteralPath $pidPath -Raw } else { '' }
                    Assert-True (-not (Test-VerifyProcessAlive $pidText)) 'timed-out check process tree must be terminated'
                }
                $checkTerminalDetails.Add("$($checkCase.Mode)=$($caseLabel.Text)")
            }
            finally {
                $caseForm.Dispose()
            }
        }
        Write-Check -Name '真实主页最新版、坏 JSON、空 JSON 和检查超时均统一收尾' -Ok $true -Detail ($checkTerminalDetails -join '; ')
    }
    catch {
        Write-Check -Name '真实主页最新版、坏 JSON、空 JSON 和检查超时均统一收尾' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $handshakeDetails = [System.Collections.Generic.List[string]]::new()
        foreach ($handshakeCase in @(
                @{ Mode = 'HandshakeSuccess'; Match = ''; AutoClose = $true },
                @{ Mode = 'HandshakeFailure'; Match = '无法开始更新'; AutoClose = $false },
                @{ Mode = 'HandshakeExit'; Match = '取得资格前已退出'; AutoClose = $false },
                @{ Mode = 'HandshakeTimeout'; Match = '更新启动超时'; AutoClose = $false }
            )) {
            $env:PROJECTSYSTEM_UI_TEST_MODE = [string]$handshakeCase.Mode
            $caseForm = New-LauncherForm `
                -Root $interactionRoot `
                -SettingsPath $interactionSettings `
                -MaintenancePath $updateLifecycleStub `
                -UpdateCheckTimeoutSeconds 2 `
                -UpdateHandshakeTimeoutSeconds 1 `
                -UpdateChoiceProvider { param($payload) 'Update' }
            try {
                $caseButton = & $findUpdateControl $caseForm 'btnCheckUpdate'
                $caseLabel = & $findUpdateControl $caseForm 'lblUpdateStatus'
                $caseResult = Invoke-VerifyLauncherModalScenario `
                    -Form $caseForm `
                    -Button $caseButton `
                    -Label $caseLabel `
                    -Completion { param($f, $b, $l) $b.Enabled -and [string]$l.Text -ne '正在检查更新…' -and [string]$l.Text -ne '发现新版本。' } `
                    -TimeoutMilliseconds 6000
                if ([bool]$handshakeCase.AutoClose) {
                    Assert-True (-not $caseResult.TimedOut -and -not $caseResult.DriverClosed) 'successful handshake must close the home form itself'
                }
                else {
                    Assert-True ($caseResult.Completed -and -not $caseResult.TimedOut) "$($handshakeCase.Mode) must keep the form responsive"
                    Assert-True ($caseButton.Enabled -and [string]$caseLabel.Text -match [string]$handshakeCase.Match) "$($handshakeCase.Mode) terminal UI: $($caseLabel.Text)"
                }
                $handshakePathMarker = Join-Path $updateLifecycleArea ($handshakeCase.Mode + '.handshake')
                $recordedHandshake = if (Test-Path -LiteralPath $handshakePathMarker) { (Get-Content -LiteralPath $handshakePathMarker -Raw).Trim() } else { '' }
                Assert-True (-not [string]::IsNullOrWhiteSpace($recordedHandshake) -and -not (Test-Path -LiteralPath $recordedHandshake)) "$($handshakeCase.Mode) handshake file must be cleaned"
                $pidPath = Join-Path $updateLifecycleArea ($handshakeCase.Mode + '.pid')
                $pidText = if (Test-Path -LiteralPath $pidPath) { (Get-Content -LiteralPath $pidPath -Raw).Trim() } else { '' }
                if ([bool]$handshakeCase.AutoClose) {
                    if (Test-VerifyProcessAlive $pidText) {
                        Wait-Process -Id ([int]$pidText) -Timeout 5 -ErrorAction SilentlyContinue
                    }
                }
                else {
                    Assert-True (-not (Test-VerifyProcessAlive $pidText)) "$($handshakeCase.Mode) pending updater must be terminated"
                }
                $handshakeDetails.Add("$($handshakeCase.Mode)=$($caseLabel.Text)")
            }
            finally {
                $caseForm.Dispose()
            }
        }
        Write-Check -Name '真实主页更新握手成功、拒绝、提前退出和超时均按终态清理' -Ok $true -Detail ($handshakeDetails -join '; ')
    }
    catch {
        Write-Check -Name '真实主页更新握手成功、拒绝、提前退出和超时均按终态清理' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $env:PROJECTSYSTEM_UI_TEST_MODE = 'ManualClose'
        $manualForm = New-LauncherForm `
            -Root $interactionRoot `
            -SettingsPath $interactionSettings `
            -MaintenancePath $updateLifecycleStub `
            -UpdateCheckTimeoutSeconds 2 `
            -UpdateHandshakeTimeoutSeconds 5 `
            -UpdateChoiceProvider { param($payload) 'Update' }
        try {
            $manualButton = & $findUpdateControl $manualForm 'btnCheckUpdate'
            $manualLabel = & $findUpdateControl $manualForm 'lblUpdateStatus'
            $manualPidPath = Join-Path $updateLifecycleArea 'ManualClose.pid'
            $manualResult = Invoke-VerifyLauncherModalScenario `
                -Form $manualForm `
                -Button $manualButton `
                -Label $manualLabel `
                -Completion { param($f, $b, $l) Test-Path -LiteralPath $manualPidPath } `
                -TimeoutMilliseconds 5000
            Assert-True ($manualResult.Completed -and -not $manualResult.TimedOut) 'manual close test must reach a pending updater'
            $manualPid = if (Test-Path -LiteralPath $manualPidPath) { (Get-Content -LiteralPath $manualPidPath -Raw).Trim() } else { '' }
            Assert-True (-not (Test-VerifyProcessAlive $manualPid)) 'closing home before handshake must terminate the pending updater'
            $manualHandshakeMarker = Join-Path $updateLifecycleArea 'ManualClose.handshake'
            $manualHandshake = if (Test-Path -LiteralPath $manualHandshakeMarker) { (Get-Content -LiteralPath $manualHandshakeMarker -Raw).Trim() } else { '' }
            Assert-True (-not [string]::IsNullOrWhiteSpace($manualHandshake) -and -not (Test-Path -LiteralPath $manualHandshake)) 'manual close must remove the pending handshake file'
            Write-Check -Name '握手完成前手动关闭主页不会留下可继续更新的孤儿进程' -Ok $true
        }
        finally {
            $manualForm.Dispose()
        }
    }
    catch {
        Write-Check -Name '握手完成前手动关闭主页不会留下可继续更新的孤儿进程' -Ok $false -Detail $_.Exception.Message
    }
    finally {
        [Environment]::SetEnvironmentVariable('PROJECTSYSTEM_UI_TEST_MODE', $previousUiTestMode, 'Process')
    }

    # ---------- 25. Formal release identity, bootstrap, update safety, UI ----------
    Write-Host '--- 25. Formal distribution / update ---'
    $sourceRoot = Split-Path -Parent $modulePath
    $distLoader = Join-Path $sourceRoot 'src\Distribution\Loader.ps1'
    . $distLoader

    function Get-VerifyAllRelatives([string]$Root) {
        $names = [System.Collections.Generic.List[string]]::new()
        if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return @() }
        $rootFull = [IO.Path]::GetFullPath($Root)
        foreach ($item in @(Get-ChildItem -LiteralPath $rootFull -Recurse -Force -ErrorAction SilentlyContinue)) {
            $rel = $item.FullName.Substring($rootFull.Length).TrimStart('\', '/')
            if (-not [string]::IsNullOrWhiteSpace($rel)) { $names.Add($rel) }
        }
        return @($names.ToArray() | Sort-Object)
    }

    function Get-VerifyTreeHashMap([string]$Root) {
        $map = [ordered]@{}
        if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return $map }
        $stack = [System.Collections.Generic.Stack[string]]::new()
        $stack.Push([IO.Path]::GetFullPath($Root))
        $rootFull = $stack.Peek()
        while ($stack.Count -gt 0) {
            $dir = $stack.Pop()
            foreach ($entry in @([IO.Directory]::EnumerateFileSystemEntries($dir))) {
                $attr = [IO.File]::GetAttributes($entry)
                if (($attr -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                if (($attr -band [IO.FileAttributes]::Directory) -ne 0) {
                    $stack.Push($entry)
                }
                else {
                    $rel = $entry.Substring($rootFull.Length).TrimStart('\', '/').Replace('/', '\')
                    $map[$rel] = (Get-FileHash -LiteralPath $entry -Algorithm SHA256).Hash
                }
            }
        }
        return $map
    }

    function New-VerifyReleaseFixture {
        param(
            [Parameter(Mandatory)][string]$FixtureRoot,
            [Parameter(Mandatory)][string]$ZipPath,
            [Parameter(Mandatory)][string]$Version,
            [int]$ReleaseId = 9001,
            [int]$AssetId = 9002,
            [string]$DigestOverride = ''
        )
        New-Item -ItemType Directory -Path (Join-Path $FixtureRoot 'assets') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $FixtureRoot 'releases') -Force | Out-Null
        $name = 'ProjectSystem-v{0}.zip' -f $Version
        Copy-Item -LiteralPath $ZipPath -Destination (Join-Path $FixtureRoot "assets\$name") -Force
        $sha = if ([string]::IsNullOrWhiteSpace($DigestOverride)) {
            (Get-FileHash -LiteralPath $ZipPath -Algorithm SHA256).Hash.ToLowerInvariant()
        }
        else {
            $DigestOverride.ToLowerInvariant()
        }
        $rel = [ordered]@{
            id          = $ReleaseId
            tag_name    = ('v' + $Version)
            draft       = $false
            prerelease  = $false
            immutable   = $true
            html_url    = "https://github.com/issacsmit/ProjectSystem/releases/tag/v$Version"
            assets      = @([ordered]@{
                    id                    = $AssetId
                    name                  = $name
                    browser_download_url  = 'fixture'
                    digest                = "sha256:$sha"
                })
        }
        $json = $rel | ConvertTo-Json -Depth 6
        Set-Content -LiteralPath (Join-Path $FixtureRoot 'latest.json') -Value $json -Encoding utf8
        Set-Content -LiteralPath (Join-Path $FixtureRoot "releases\$ReleaseId.json") -Value $json -Encoding utf8
        return [pscustomobject]@{ Digest = "sha256:$sha"; ReleaseId = [string]$ReleaseId; AssetId = [string]$AssetId; Tag = ('v' + $Version) }
    }

    $relArea = Join-Path $testRoot 'release-formal'
    New-Item -ItemType Directory -Path $relArea -Force | Out-Null
    $env:PROJECTSYSTEM_UPDATE_BACKUP_ROOT = Join-Path $relArea 'persistent-backups'
    New-Item -ItemType Directory -Path $env:PROJECTSYSTEM_UPDATE_BACKUP_ROOT -Force | Out-Null
    $art100 = Join-Path $relArea 'art-1.0.0'
    $art101 = Join-Path $relArea 'art-1.0.1'
    New-Item -ItemType Directory -Path $art100, $art101 -Force | Out-Null
    $buildScript = Join-Path $sourceRoot 'Build-ProjectSystemRelease.ps1'

    try {
        $invalidOut = & pwsh -NoProfile -File $buildScript -Version '1.0.0-beta' -SourceRoot $sourceRoot -OutputDirectory $art100 2>&1 | Out-String
        Assert-True ($LASTEXITCODE -ne 0) 'invalid SemVer must fail the build entry'
        Assert-True ($invalidOut -match 'strict stable SemVer|不是严格稳定') 'invalid SemVer must be rejected by the real build script'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $art100 'ProjectSystem-v1.0.0-beta.zip'))) 'invalid SemVer must not emit a zip'
        $build100 = & pwsh -NoProfile -File $buildScript -Version '1.0.0' -SourceRoot $sourceRoot -OutputDirectory $art100
        Assert-True ($LASTEXITCODE -eq 0) '1.0.0 build must succeed'
        $zip100 = Join-Path $art100 'ProjectSystem-v1.0.0.zip'
        $sha100 = Join-Path $art100 'ProjectSystem-v1.0.0.zip.sha256'
        Assert-True ((Test-Path -LiteralPath $zip100) -and (Test-Path -LiteralPath $sha100)) 'build must emit zip and sha256 sidecar'
        $payload100 = Join-Path $relArea 'payload-1.0.0'
        New-Item -ItemType Directory -Path $payload100 -Force | Out-Null
        $null = Expand-ProjectSystemReleasePackage -ZipPath $zip100 -DestinationRoot $payload100 -ExpectedSha256 ((Get-Content -LiteralPath $sha100 -TotalCount 1).Split(' ', 2)[0]) -ExpectedVersion '1.0.0' -ExpectedTag 'v1.0.0'
        $man = Get-Content -LiteralPath (Join-Path $payload100 'ProjectSystem.release.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        Assert-True ([int]$man.manifestSchemaVersion -eq 1) 'manifestSchemaVersion=1'
        Assert-True ([string]$man.productId -eq 'issacsmit.ProjectSystem') 'productId'
        Assert-True ([string]$man.programVersion -eq '1.0.0') 'programVersion'
        Assert-True ([int]$man.updateProtocolVersion -eq 1) 'updateProtocolVersion=1'
        Assert-True ([string]$man.minimumDirectUpgradeVersion -eq '1.0.0') 'minimumDirectUpgradeVersion'
        Assert-True ([int]$man.localStateSchemaVersion -eq 1) 'localStateSchemaVersion=1'
        Assert-True ([int]$man.projectIdentitySchemaVersion -eq 1) 'projectIdentitySchemaVersion=1'
        Assert-True ([string]$man.channel -eq 'stable') 'channel=stable'
        Write-Check -Name 'formal 1.0.0 build emits zip, sha256, and required manifest fields' -Ok $true
    }
    catch {
        Write-Check -Name 'formal 1.0.0 build emits zip, sha256, and required manifest fields' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $kinds = [ordered]@{}
        $missing = Join-Path $relArea 'reject-missing'
        Copy-Item -LiteralPath $payload100 -Destination $missing -Recurse -Force
        Remove-Item -LiteralPath (Join-Path $missing 'LICENSE') -Force
        $kinds['MissingFile'] = (Get-ProjectSystemReleaseVerification -Root $missing).Kind
        $extra = Join-Path $relArea 'reject-extra'
        Copy-Item -LiteralPath $payload100 -Destination $extra -Recurse -Force
        Set-Content -LiteralPath (Join-Path $extra 'extra.bin') -Value 'x' -Encoding utf8
        $kinds['ExtraFile'] = (Get-ProjectSystemReleaseVerification -Root $extra).Kind
        $hashBad = Join-Path $relArea 'reject-hash'
        Copy-Item -LiteralPath $payload100 -Destination $hashBad -Recurse -Force
        Set-Content -LiteralPath (Join-Path $hashBad 'LICENSE') -Value 'tampered' -Encoding utf8
        $kinds['HashMismatch'] = (Get-ProjectSystemReleaseVerification -Root $hashBad).Kind
        $kinds['VersionMismatch'] = (Get-ProjectSystemReleaseVerification -Root $payload100 -ExpectedVersion '9.9.9').Kind
        $trav = Join-Path $relArea 'reject-travel'
        Copy-Item -LiteralPath $payload100 -Destination $trav -Recurse -Force
        $travRaw = Get-Content -LiteralPath (Join-Path $trav 'ProjectSystem.release.json') -Raw -Encoding UTF8
        $travRaw = $travRaw -replace '"LICENSE":\s*"[0-9A-Fa-f]+"', '"LICENSE": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", "..\\escape.txt": "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"'
        Set-Content -LiteralPath (Join-Path $trav 'ProjectSystem.release.json') -Value $travRaw -Encoding utf8
        $kinds['PathTraversal'] = (Get-ProjectSystemReleaseVerification -Root $trav).Kind
        $case = Join-Path $relArea 'reject-case'
        Copy-Item -LiteralPath $payload100 -Destination $case -Recurse -Force
        $caseRaw = Get-Content -LiteralPath (Join-Path $case 'ProjectSystem.release.json') -Raw -Encoding UTF8
        $caseRaw = $caseRaw -replace '"LICENSE":\s*"[0-9A-Fa-f]+"', '"LICENSE": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", "license": "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"'
        Set-Content -LiteralPath (Join-Path $case 'ProjectSystem.release.json') -Value $caseRaw -Encoding utf8
        $kinds['CaseDuplicate'] = (Get-ProjectSystemReleaseVerification -Root $case).Kind
        $rp = Join-Path $relArea 'reject-reparse'
        Copy-Item -LiteralPath $payload100 -Destination $rp -Recurse -Force
        $junc = Join-Path $rp 'src\junc-extra'
        $juncTarget = Join-Path $rp 'src\Distribution'
        cmd /c mklink /J "$junc" "$juncTarget" | Out-Null
        $kinds['Reparse'] = (Get-ProjectSystemReleaseVerification -Root $rp).Kind
        foreach ($want in @('MissingFile', 'ExtraFile', 'HashMismatch', 'VersionMismatch', 'PathTraversal', 'CaseDuplicate', 'Reparse')) {
            Assert-True ($kinds[$want] -eq $want) "payload verify must refuse $want (was $($kinds[$want]))"
        }
        Write-Check -Name 'payload verify refuses missing extra travel reparse case-dupe hash and version mismatch' -Ok $true -Detail (($kinds.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join '; ')
    }
    catch {
        Write-Check -Name 'payload verify refuses missing extra travel reparse case-dupe hash and version mismatch' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $fix100 = Join-Path $relArea 'fixture-1.0.0'
        $null = New-VerifyReleaseFixture -FixtureRoot $fix100 -ZipPath $zip100 -Version '1.0.0' -ReleaseId 1100 -AssetId 2100
        $ghostProgram = Join-Path $relArea 'must-not-create-program'
        $bootScript = Join-Path $sourceRoot 'Bootstrap-ProjectSystem.ps1'
        $bootOut = & pwsh -NoProfile -File $bootScript -Mode Install -FixtureRoot $fix100 -ProgramRoot $ghostProgram -StopAfterAcquire -Json *>&1 | Out-String
        Assert-True ($LASTEXITCODE -eq 0) "bootstrap acquire exit 0: $bootOut"
        Assert-True ($bootOut -match 'BOOTSTRAP_PHASE=Verified') 'bootstrap must verify the release'
        Assert-True ($bootOut -match 'BOOTSTRAP_PROGRAMROOT_WRITTEN=0') 'bootstrap acquire must not write ProgramRoot'
        Assert-True (-not (Test-Path -LiteralPath $ghostProgram)) 'bootstrap acquire must leave ProgramRoot absent'
        Assert-True ($bootOut -match 'BOOTSTRAP_TEMP=') 'bootstrap must use an owned TEMP'
        Write-Check -Name 'bootstrap Install Acquire+Verify uses owned TEMP and does not write ProgramRoot' -Ok $true
    }
    catch {
        Write-Check -Name 'bootstrap Install Acquire+Verify uses owned TEMP and does not write ProgramRoot' -Ok $false -Detail $_.Exception.Message
    }

    $instArea = Join-Path $relArea 'install-cases'
    $instProjects = Join-Path $instArea 'projects'
    $instDesktop = Join-Path $instArea 'desktop'
    $instLocal = Join-Path $instArea 'local'
    $instProgram = Join-Path $instArea 'program'
    New-Item -ItemType Directory -Path $instProjects, $instDesktop, $instLocal -Force | Out-Null
    foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
        New-Item -ItemType Directory -Path (Join-Path $instProjects $coreName) -Force | Out-Null
    }
    Set-Content -LiteralPath (Join-Path $instProjects '00-Inbox\keep-me.txt') -Value 'inbox-bytes' -Encoding utf8
    $projectsBefore = Get-VerifyTreeHashMap $instProjects

    try {
        $installerFromPayload = Join-Path $payload100 'Install-ProjectSystem.ps1'
        $first = & pwsh -NoProfile -File $installerFromPayload -PayloadRoot $payload100 -ProgramRoot $instProgram -ProjectsRoot $instProjects -DesktopPath $instDesktop -LocalStateRoot $instLocal -Confirmed 2>&1 | Out-String
        Assert-True ($LASTEXITCODE -eq 0) "first publish exit 0: $first"
        Assert-True (Test-Path -LiteralPath (Join-Path $instProgram 'ProjectSystem.release.json')) 'first publish writes verified program'
        $id1 = Get-ProjectSystemInstallIdentity -ProgramRoot $instProgram
        Assert-True ($id1.Kind -eq 'Verified' -and $id1.Version -eq '1.0.0') 'first publish is a verified 1.0.0'
        $repair = & pwsh -NoProfile -File $installerFromPayload -PayloadRoot $payload100 -ProgramRoot $instProgram -ProjectsRoot $instProjects -DesktopPath $instDesktop -LocalStateRoot $instLocal -Confirmed *>&1 | Out-String
        Assert-True ($LASTEXITCODE -eq 0) "same-version repair exit 0: $repair"
        Assert-True ($repair -match '已验证同版本|仅补齐') 'same version only repairs settings/shortcuts'
        Write-Check -Name 'installer first-publishes missing target and same-version only repairs settings' -Ok $true
    }
    catch {
        Write-Check -Name 'installer first-publishes missing target and same-version only repairs settings' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $build101 = & pwsh -NoProfile -File $buildScript -Version '1.0.1' -SourceRoot $sourceRoot -OutputDirectory $art101
        Assert-True ($LASTEXITCODE -eq 0) '1.0.1 build must succeed'
        $zip101 = Join-Path $art101 'ProjectSystem-v1.0.1.zip'
        $payload101 = Join-Path $relArea 'payload-1.0.1'
        New-Item -ItemType Directory -Path $payload101 -Force | Out-Null
        $null = Expand-ProjectSystemReleasePackage -ZipPath $zip101 -DestinationRoot $payload101 -ExpectedVersion '1.0.1' -ExpectedTag 'v1.0.1'
        $diffOut = & pwsh -NoProfile -File (Join-Path $payload101 'Install-ProjectSystem.ps1') -PayloadRoot $payload101 -ProgramRoot $instProgram -ProjectsRoot $instProjects -DesktopPath $instDesktop -LocalStateRoot $instLocal -Confirmed *>&1 | Out-String
        Assert-True ($LASTEXITCODE -ne 0) 'different verified version must refuse overwrite'
        Assert-True ($diffOut -match '不同版本|检查更新|更新流程') 'different version must prompt update'
        $still = Get-ProjectSystemInstallIdentity -ProgramRoot $instProgram
        Assert-True ($still.Version -eq '1.0.0') 'different-version prompt must not overwrite program'
        $foreign = Join-Path $instArea 'foreign-program'
        New-Item -ItemType Directory -Path $foreign -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $foreign 'notes.txt') -Value 'not-ours' -Encoding utf8
        $foreignOut = & pwsh -NoProfile -File (Join-Path $payload100 'Install-ProjectSystem.ps1') -PayloadRoot $payload100 -ProgramRoot $foreign -ProjectsRoot $instProjects -DesktopPath $instDesktop -LocalStateRoot $instLocal -Confirmed *>&1 | Out-String
        Assert-True ($LASTEXITCODE -ne 0) 'unprovable ownership must fail closed'
        Assert-True ($foreignOut -match '无法证明|拒绝覆盖') 'unprovable ownership message'
        Assert-True ((Get-Content -LiteralPath (Join-Path $foreign 'notes.txt') -Raw) -match 'not-ours') 'fail-closed must not clobber user files'
        Write-Check -Name 'installer prompts on different version and fail-closes unprovable ownership' -Ok $true
    }
    catch {
        Write-Check -Name 'installer prompts on different version and fail-closes unprovable ownership' -Ok $false -Detail $_.Exception.Message
    }

    $maint = Join-Path $sourceRoot 'ProjectSystem-Maintenance.ps1'
    try {
        $checkLatest = & pwsh -NoProfile -File $maint -Action Check -ProgramRoot $instProgram -LocalStateRoot $instLocal -FixtureRoot $fix100 -Json -TimeoutSeconds 30 2>&1 | Out-String
        Assert-True ($checkLatest -match '"status":"UpToDate"' -and $checkLatest -match '最新版') 'check latest'
        $fix101 = Join-Path $relArea 'fixture-1.0.1'
        $meta101 = New-VerifyReleaseFixture -FixtureRoot $fix101 -ZipPath $zip101 -Version '1.0.1' -ReleaseId 1101 -AssetId 2101
        $checkAvail = & pwsh -NoProfile -File $maint -Action Check -ProgramRoot $instProgram -LocalStateRoot $instLocal -FixtureRoot $fix101 -Json -TimeoutSeconds 30 2>&1 | Out-String
        Assert-True ($checkAvail -match '"status":"UpdateAvailable"' -and $checkAvail -match '可更新') 'check available'
        $netFix = Join-Path $relArea 'fixture-net'
        New-Item -ItemType Directory -Path $netFix -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $netFix 'error.json') -Value '{"kind":"network"}' -Encoding utf8
        $checkNet = & pwsh -NoProfile -File $maint -Action Check -ProgramRoot $instProgram -LocalStateRoot $instLocal -FixtureRoot $netFix -Json 2>&1 | Out-String
        Assert-True ($checkNet -match '"status":"NetworkFailure"' -and $checkNet -match '网络失败') 'check network'
        $rateFix = Join-Path $relArea 'fixture-rate'
        New-Item -ItemType Directory -Path $rateFix -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $rateFix 'error.json') -Value '{"kind":"ratelimit"}' -Encoding utf8
        $checkRate = & pwsh -NoProfile -File $maint -Action Check -ProgramRoot $instProgram -LocalStateRoot $instLocal -FixtureRoot $rateFix -Json 2>&1 | Out-String
        Assert-True ($checkRate -match '"status":"RateLimited"' -and $checkRate -match '限流') 'check rate limit'
        $tamperProg = Join-Path $relArea 'tampered-program'
        Copy-Item -LiteralPath $instProgram -Destination $tamperProg -Recurse -Force
        Add-Content -LiteralPath (Join-Path $tamperProg 'LICENSE') -Value "`nTAMPER" -Encoding utf8
        $checkTamper = & pwsh -NoProfile -File $maint -Action Check -ProgramRoot $tamperProg -LocalStateRoot $instLocal -FixtureRoot $fix101 -Json 2>&1 | Out-String
        Assert-True ($checkTamper -match '"status":"InstallUnverifiable"' -and $checkTamper -match '安装不可验证') 'check tamper'
        $downFix = Join-Path $relArea 'fixture-downgrade'
        $null = New-VerifyReleaseFixture -FixtureRoot $downFix -ZipPath $zip100 -Version '1.0.0' -ReleaseId 1199 -AssetId 2199
        $fresh101 = Join-Path $relArea 'program-1.0.1-for-down'
        $null = Expand-ProjectSystemReleasePackage -ZipPath $zip101 -DestinationRoot $fresh101 -ExpectedVersion '1.0.1'
        $checkDown = & pwsh -NoProfile -File $maint -Action Check -ProgramRoot $fresh101 -LocalStateRoot $instLocal -FixtureRoot $downFix -Json 2>&1 | Out-String
        Assert-True ($checkDown -match '"status":"Incompatible"' -and $checkDown -match '不兼容') 'check downgrade incompatible'
        Write-Check -Name 'maintenance Check distinguishes latest updateable network ratelimit unverifiable incompatible' -Ok $true
    }
    catch {
        Write-Check -Name 'maintenance Check distinguishes latest updateable network ratelimit unverifiable incompatible' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $mismatchFix = Join-Path $relArea 'fixture-mismatch'
        $goodMeta = New-VerifyReleaseFixture -FixtureRoot $mismatchFix -ZipPath $zip101 -Version '1.0.1' -ReleaseId 1300 -AssetId 2300
        $reread = Get-Content -LiteralPath (Join-Path $mismatchFix 'latest.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $reread.assets[0].digest = 'sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff'
        ($reread | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath (Join-Path $mismatchFix 'releases\1300.json') -Encoding utf8
        $mismatchOut = & pwsh -NoProfile -File $maint -Action Update -ProgramRoot $instProgram -LocalStateRoot $instLocal -FixtureRoot $mismatchFix -ConfirmUpdate -ExpectedReleaseId $goodMeta.ReleaseId -ExpectedTag $goodMeta.Tag -ExpectedAssetId $goodMeta.AssetId -ExpectedDigest $goodMeta.Digest -Json 2>&1 | Out-String
        Assert-True ($LASTEXITCODE -ne 0) 'digest mismatch after re-read must refuse'
        Assert-True ($mismatchOut -match '下载前已变化|mismatch on re-read') 'mismatch message'
        $afterMismatch = Get-ProjectSystemInstallIdentity -ProgramRoot $instProgram
        Assert-True ($afterMismatch.Version -eq '1.0.0') 'mismatch must not change installed version'
        Write-Check -Name 'update re-read digest mismatch refuses before replacing the install' -Ok $true
    }
    catch {
        Write-Check -Name 'update re-read digest mismatch refuses before replacing the install' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $preProgram = Get-VerifyTreeHashMap $instProgram
        $preLocal = Get-VerifyTreeHashMap $instLocal
        $preProjects = Get-VerifyTreeHashMap $instProjects
        $env:PROJECTSYSTEM_TEST_FAIL_PHASE = 'selftest'
        $failOut = & pwsh -NoProfile -File $maint -Action Update -ProgramRoot $instProgram -LocalStateRoot $instLocal -FixtureRoot $fix101 -ConfirmUpdate -Json 2>&1 | Out-String
        Remove-Item Env:PROJECTSYSTEM_TEST_FAIL_PHASE -ErrorAction SilentlyContinue
        Assert-True ($LASTEXITCODE -ne 0) 'injected SelfTest failure must fail the update'
        Assert-True ($failOut -match '成对回滚|rolledBack":true') 'failure must report paired rollback'
        $postProgram = Get-VerifyTreeHashMap $instProgram
        $postLocal = Get-VerifyTreeHashMap $instLocal
        $postProjects = Get-VerifyTreeHashMap $instProjects
        Assert-True ((@($preProgram.Keys | Sort-Object) -join '|') -eq (@($postProgram.Keys | Sort-Object) -join '|')) 'program keys restored'
        foreach ($k in @($preProgram.Keys)) { Assert-True ($preProgram[$k] -eq $postProgram[$k]) "program hash $k" }
        foreach ($k in @($preLocal.Keys)) { Assert-True ($preLocal[$k] -eq $postLocal[$k]) "local hash $k" }
        foreach ($k in @($preProjects.Keys)) { Assert-True ($preProjects[$k] -eq $postProjects[$k]) "projects hash $k" }
        $env:PROJECTSYSTEM_TEST_FAIL_PHASE = 'migrate'
        $migOut = & pwsh -NoProfile -File $maint -Action Update -ProgramRoot $instProgram -LocalStateRoot $instLocal -FixtureRoot $fix101 -ConfirmUpdate -Json 2>&1 | Out-String
        Remove-Item Env:PROJECTSYSTEM_TEST_FAIL_PHASE -ErrorAction SilentlyContinue
        Assert-True ($migOut -match 'Injected migration failure' -and $migOut -match 'rolledBack":true') 'migration failure rolls back'
        $afterMig = Get-VerifyTreeHashMap $instProgram
        foreach ($k in @($preProgram.Keys)) { Assert-True ($preProgram[$k] -eq $afterMig[$k]) "program hash after migrate-fail $k" }
        Write-Check -Name 'migration and SelfTest failures restore program and local state as a pair' -Ok $true
    }
    catch {
        Write-Check -Name 'migration and SelfTest failures restore program and local state as a pair' -Ok $false -Detail $_.Exception.Message
        Remove-Item Env:PROJECTSYSTEM_TEST_FAIL_PHASE -ErrorAction SilentlyContinue
    }

    try {
        $heldMutex = [System.Threading.Mutex]::new($false, (Get-ProjectSystemUpdateMutexName))
        Assert-True ($heldMutex.WaitOne(0)) 'verifier must own the update mutex for the concurrency probe'
        try {
            $mutexOut = & pwsh -NoProfile -File $maint -Action Update -ProgramRoot $instProgram -LocalStateRoot $instLocal -FixtureRoot $fix101 -ConfirmUpdate -Json *>&1 | Out-String
            $mutexCode = $LASTEXITCODE
        }
        finally {
            $heldMutex.ReleaseMutex()
            $heldMutex.Dispose()
        }
        Assert-True ($mutexCode -eq 2 -or $mutexOut -match '已有更新|mutex busy') "concurrent update must hit the named mutex: $mutexOut"
        $stillAfterMutex = Get-ProjectSystemInstallIdentity -ProgramRoot $instProgram
        Assert-True ($stillAfterMutex.Version -eq '1.0.0') 'mutex refusal must not publish a new version'
        Write-Check -Name 'concurrent update is refused by the named mutex' -Ok $true
    }
    catch {
        Write-Check -Name 'concurrent update is refused by the named mutex' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $tamperUpdate = & pwsh -NoProfile -File $maint -Action Update -ProgramRoot $tamperProg -LocalStateRoot $instLocal -FixtureRoot $fix101 -ConfirmUpdate -Json 2>&1 | Out-String
        Assert-True ($tamperUpdate -match 'InstallUnverifiable|无法验证') 'tampered install refuses update'
        $preProjects2 = Get-VerifyTreeHashMap $instProjects
        $okUpd = & pwsh -NoProfile -File $maint -Action Update -ProgramRoot $instProgram -LocalStateRoot $instLocal -FixtureRoot $fix101 -ConfirmUpdate -Json 2>&1 | Out-String
        Assert-True ($LASTEXITCODE -eq 0) "successful update exit 0: $okUpd"
        $after = Get-ProjectSystemInstallIdentity -ProgramRoot $instProgram
        Assert-True ($after.Version -eq '1.0.1' -and $after.Kind -eq 'Verified') 'successful update lands verified 1.0.1'
        $postProjects2 = Get-VerifyTreeHashMap $instProjects
        Assert-True ((@($preProjects2.Keys | Sort-Object) -join '|') -eq (@($postProjects2.Keys | Sort-Object) -join '|')) 'ProjectsRoot keys unchanged'
        foreach ($k in @($preProjects2.Keys)) {
            Assert-True ($preProjects2[$k] -eq $postProjects2[$k]) "ProjectsRoot hash changed: $k"
        }
        Write-Check -Name 'successful 1.x update publishes 1.0.1 while ProjectsRoot hashes stay identical' -Ok $true
    }
    catch {
        Write-Check -Name 'successful 1.x update publishes 1.0.1 while ProjectsRoot hashes stay identical' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $launcherSource = Get-Content -LiteralPath $launcherPath -Raw -Encoding UTF8
        Assert-True ($launcherSource -match '检查更新') 'header must contain 检查更新'
        Assert-True ($launcherSource -match 'System\.Windows\.Forms\.Timer') 'check must poll with a WinForms Timer'
        Assert-True ($launcherSource -match '-NoProfile') 'check process must use -NoProfile'
        Assert-True ($launcherSource -notmatch 'DoEvents') 'check path must not use DoEvents'
        Assert-True ($launcherSource -notmatch 'Runspace') 'check path must not use a background Runspace'
        Assert-True ($launcherSource -match '稍后' -and $launcherSource -match '查看发布说明' -and $launcherSource -match '下载并更新') 'choice strings'
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($launcherSource, [ref]$tokens, [ref]$errors)
        Assert-True ($errors.Count -eq 0) 'launcher still parses'
        foreach ($fnName in @('Get-LauncherUpdateAvailableChoices', 'Convert-LauncherUpdateCheckStatusToUi', 'New-LauncherUpdateAvailablePrompt')) {
            $fnAst = $ast.Find({ param($Node) $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -eq $fnName }, $true)
            Assert-True ($null -ne $fnAst) "launcher must define $fnName"
            Invoke-Expression $fnAst.Extent.Text
        }
        $choices = @(Get-LauncherUpdateAvailableChoices)
        Assert-True (($choices -join '|') -eq '稍后|查看发布说明|下载并更新') 'choice mapping'
        $ui = Convert-LauncherUpdateCheckStatusToUi -Status 'UpdateAvailable'
        Assert-True ([bool]$ui.ShowChoices) 'update-available shows choices'
        $self = & pwsh -NoProfile -File $launcherPath -SelfTest -ProgramRoot $sourceRoot -SettingsPath (Join-Path $instLocal 'settings.json') 2>&1 | Out-String
        Assert-True ($self -match 'GUI_LOAD_OK=1') "SelfTest still loads after update UI: $self"
        $readme = Get-Content -LiteralPath (Join-Path $sourceRoot 'README.md') -Raw -Encoding UTF8
        foreach ($needle in @('PowerShell 7', 'Windows 11', 'NTFS', 'LOCALAPPDATA', 'settings.json', '归档不是备份', '删除', '自动导入', '根迁移', '遥测', '收件箱', '撤销', '自动更新', 'pwsh -NoProfile -File', 'TEMP', '可观察', '签名')) {
            Assert-True ($readme.Contains($needle) -or $readme -match [regex]::Escape($needle)) "README needle $needle"
        }
        Write-Check -Name 'home 检查更新 uses Process+Timer mapping and README one-liner remains' -Ok $true
    }
    catch {
        Write-Check -Name 'home 检查更新 uses Process+Timer mapping and README one-liner remains' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $defaultRoot = Get-ProjectSystemDefaultProgramRoot
        $expect = [IO.Path]::GetFullPath((Join-Path (Join-Path $env:LOCALAPPDATA 'Programs') 'ProjectSystem'))
        Assert-True ($defaultRoot.Equals($expect, [StringComparison]::OrdinalIgnoreCase)) "default ProgramRoot is $expect"
        Assert-True ((Get-Content -LiteralPath (Join-Path $sourceRoot 'Install-ProjectSystem.ps1') -Raw) -match 'Get-ProjectSystemDefaultProgramRoot') 'installer uses fixed default ProgramRoot'
        Write-Check -Name 'default ProgramRoot is LOCALAPPDATA Programs ProjectSystem' -Ok $true
    }
    catch {
        Write-Check -Name 'default ProgramRoot is LOCALAPPDATA Programs ProjectSystem' -Ok $false -Detail $_.Exception.Message
    }

    try {
        Assert-True (-not (Test-ProjectSystemStrictStableSemVer -Version 'v1.0.0')) 'v-prefix is not strict stable'
        Assert-True (-not (Test-ProjectSystemStrictStableSemVer -Version '01.0.0')) 'leading zero is not strict stable'
        Assert-True ((Convert-ProjectSystemReleaseTagToVersion -Tag 'v1.2.3') -eq '1.2.3') 'tag maps to version'
        Write-Check -Name 'strict SemVer rejects v-prefix and leading zeros' -Ok $true
    }
    catch {
        Write-Check -Name 'strict SemVer rejects v-prefix and leading zeros' -Ok $false -Detail $_.Exception.Message
    }

    try {
        foreach ($pair in @(
                @{ S = 'UpToDate'; T = '最新版' },
                @{ S = 'UpdateAvailable'; T = '可更新' },
                @{ S = 'NetworkFailure'; T = '网络失败' },
                @{ S = 'RateLimited'; T = '限流' },
                @{ S = 'InstallUnverifiable'; T = '安装不可验证' },
                @{ S = 'Incompatible'; T = '不兼容' }
            )) {
            Assert-True ((Get-ProjectSystemCheckStatusText -Status $pair.S) -eq $pair.T) "status text $($pair.S)"
        }
        Write-Check -Name 'Check JSON statusText contract uses the six Chinese labels' -Ok $true
    }
    catch {
        Write-Check -Name 'Check JSON statusText contract uses the six Chinese labels' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $localDefault = Get-ProjectSystemDefaultLocalStateRoot
        $wantLocal = [IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA 'ProjectSystem'))
        Assert-True ($localDefault.Equals($wantLocal, [StringComparison]::OrdinalIgnoreCase)) 'default LocalStateRoot'
        Write-Check -Name 'default LocalStateRoot remains LOCALAPPDATA ProjectSystem' -Ok $true
    }
    catch {
        Write-Check -Name 'default LocalStateRoot remains LOCALAPPDATA ProjectSystem' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $bootUpd = & pwsh -NoProfile -File (Join-Path $sourceRoot 'Bootstrap-ProjectSystem.ps1') -Mode Update -FixtureRoot $fix101 -ProgramRoot (Join-Path $relArea 'no-write-on-update-acquire') -StopAfterAcquire -Json *>&1 | Out-String
        Assert-True ($LASTEXITCODE -eq 0) "bootstrap update acquire: $bootUpd"
        Assert-True ($bootUpd -match 'BOOTSTRAP_PROGRAMROOT_WRITTEN=0') 'update acquire does not write ProgramRoot'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $relArea 'no-write-on-update-acquire'))) 'update acquire leaves ProgramRoot absent'
        Write-Check -Name 'bootstrap Update Acquire+Verify also refuses to write ProgramRoot' -Ok $true
    }
    catch {
        Write-Check -Name 'bootstrap Update Acquire+Verify also refuses to write ProgramRoot' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $maintSrc = Get-Content -LiteralPath $maint -Raw -Encoding UTF8
        Assert-True ($maintSrc -match 'Wait-MaintainLauncherPid') 'maintenance waits for launcher PID'
        Assert-True ($maintSrc -match 'Get-ProjectSystemUpdateMutexName') 'maintenance uses the named mutex'
        Assert-True ($maintSrc -match 'Restore-ProjectSystemPairedBackup') 'maintenance pairs rollback'
        Assert-True ($maintSrc -match 'ProjectsRoot') 'maintenance must isolate BackupRoot from ProjectsRoot'
        Assert-True ($maintSrc -notmatch 'Copy-Item[^\n]*ProjectsRoot|Remove-Item[^\n]*ProjectsRoot|Clear-ProjectSystemDirectoryContents[^\n]*Project') 'maintenance must not write or delete ProjectsRoot'
        Write-Check -Name 'maintenance waits for launcher PID and never names ProjectsRoot as a write target' -Ok $true
    }
    catch {
        Write-Check -Name 'maintenance waits for launcher PID and never names ProjectsRoot as a write target' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $prompt = New-LauncherUpdateAvailablePrompt -Body 'fixture'
        try {
            $findBtn = {
                param($Root, $Name)
                $stack = [System.Collections.Generic.Stack[object]]::new()
                $stack.Push($Root)
                while ($stack.Count -gt 0) {
                    $c = $stack.Pop()
                    if ($c -is [System.Windows.Forms.Control]) {
                        if ([string]$c.Name -eq $Name) { return $c }
                        foreach ($child in @($c.Controls)) { $stack.Push($child) }
                    }
                }
                return $null
            }
            $later = & $findBtn $prompt 'btnUpdateLater'
            $notes = & $findBtn $prompt 'btnUpdateNotes'
            $now = & $findBtn $prompt 'btnUpdateNow'
            Assert-True ($later.Text -eq '稍后') 'later button'
            Assert-True ($notes.Text -eq '查看发布说明') 'notes button'
            Assert-True ($now.Text -eq '下载并更新') 'update button'
        }
        finally {
            $prompt.Dispose()
        }
        Write-Check -Name 'update prompt buttons are 稍后 / 查看发布说明 / 下载并更新' -Ok $true
    }
    catch {
        Write-Check -Name 'update prompt buttons are 稍后 / 查看发布说明 / 下载并更新' -Ok $false -Detail $_.Exception.Message
    }

    function Sync-VerifyReleaseManifestTree([string]$Tree) {
        $manPath = Join-Path $Tree (Get-ProjectSystemManifestFileName)
        $raw = Get-Content -LiteralPath $manPath -Raw -Encoding UTF8
        $man = $raw | ConvertFrom-Json
        $hashes = Get-ProjectSystemOrdinaryFileHashMap -Root $Tree -ExcludeRelative @((Get-ProjectSystemManifestFileName))
        $filesObj = [ordered]@{}
        foreach ($k in @($hashes.Keys | Sort-Object)) {
            $filesObj[$k] = [string]$hashes[$k]
        }
        $man | Add-Member -NotePropertyName files -NotePropertyValue ([pscustomobject]$filesObj) -Force
        [IO.File]::WriteAllText($manPath, ($man | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
    }

    function New-VerifyMutatedReleaseZip {
        param(
            [Parameter(Mandatory)][string]$SourceZip,
            [Parameter(Mandatory)][string]$DestinationZip,
            [Parameter(Mandatory)][scriptblock]$Mutate
        )
        $work = Join-Path $relArea ('mutate-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::ExtractToDirectory($SourceZip, $work)
        & $Mutate $work
        Sync-VerifyReleaseManifestTree -Tree $work
        New-ProjectSystemReproducibleZip -SourceRoot $work -ZipPath $DestinationZip
        return $work
    }

    try {
        $isoDir = Join-Path $relArea 'empty-temp-bootstrap'
        New-Item -ItemType Directory -Path $isoDir -Force | Out-Null
        $isoBoot = Join-Path $isoDir 'Bootstrap-ProjectSystem.ps1'
        Copy-Item -LiteralPath (Join-Path $sourceRoot 'Bootstrap-ProjectSystem.ps1') -Destination $isoBoot -Force
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $isoDir 'src'))) 'isolated TEMP must not have src/Distribution'
        $isoProgram = Join-Path $relArea 'iso-must-not-exist'
        $isoOut = & pwsh -NoProfile -File $isoBoot -Mode Install -FixtureRoot $fix100 -ProgramRoot $isoProgram -StopAfterAcquire -Json *>&1 | Out-String
        Assert-True ($LASTEXITCODE -eq 0) "isolated bootstrap: $isoOut"
        Assert-True ($isoOut -match 'BOOTSTRAP_PHASE=Verified') 'isolated bootstrap verifies'
        Assert-True (-not (Test-Path -LiteralPath $isoProgram)) 'isolated bootstrap does not write ProgramRoot'
        Write-Check -Name 'standalone bootstrap runs from empty TEMP without sibling Distribution' -Ok $true
    }
    catch {
        Write-Check -Name 'standalone bootstrap runs from empty TEMP without sibling Distribution' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $spaceRoot = Join-Path $relArea 'path with space\中文目录'
        $spaceProgram = Join-Path $spaceRoot 'program files'
        $spaceProjects = Join-Path $spaceRoot 'my projects'
        $spaceDesktop = Join-Path $spaceRoot 'desktop dir'
        $spaceLocal = Join-Path $spaceRoot 'local state'
        New-Item -ItemType Directory -Path $spaceProjects, $spaceDesktop, $spaceLocal -Force | Out-Null
        foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $spaceProjects $coreName) -Force | Out-Null
        }
        Set-Content -LiteralPath (Join-Path $spaceProjects '00-Inbox\keep space.txt') -Value 'space-bytes' -Encoding utf8
        $spaceBefore = Get-VerifyTreeHashMap $spaceProjects
        $spaceBoot = & pwsh -NoProfile -File (Join-Path $sourceRoot 'Bootstrap-ProjectSystem.ps1') -Mode Install -FixtureRoot $fix100 -ProgramRoot $spaceProgram -ProjectsRoot $spaceProjects -DesktopPath $spaceDesktop -LocalStateRoot $spaceLocal -Confirmed *>&1 | Out-String
        Assert-True ($LASTEXITCODE -eq 0) "spaced install: $spaceBoot"
        Assert-True (Test-Path -LiteralPath (Join-Path $spaceProgram 'ProjectSystem.release.json')) 'spaced ProgramRoot published'
        $spaceId = Get-ProjectSystemInstallIdentity -ProgramRoot $spaceProgram
        Assert-True ($spaceId.Version -eq '1.0.0') 'spaced install is 1.0.0'
        $spaceAfterInstall = Get-VerifyTreeHashMap $spaceProjects
        foreach ($k in @($spaceBefore.Keys)) { Assert-True ($spaceBefore[$k] -eq $spaceAfterInstall[$k]) "projects hash after spaced install $k" }
        $spaceUpd = & pwsh -NoProfile -File $maint -Action Update -ProgramRoot $spaceProgram -LocalStateRoot $spaceLocal -SettingsPath (Join-Path $spaceLocal 'settings.json') -FixtureRoot $fix101 -ConfirmUpdate -Json *>&1 | Out-String
        Assert-True ($LASTEXITCODE -eq 0) "spaced update: $spaceUpd"
        $spaceAfter = Get-ProjectSystemInstallIdentity -ProgramRoot $spaceProgram
        Assert-True ($spaceAfter.Version -eq '1.0.1') 'spaced update lands 1.0.1'
        $spaceAfterUpd = Get-VerifyTreeHashMap $spaceProjects
        foreach ($k in @($spaceBefore.Keys)) { Assert-True ($spaceBefore[$k] -eq $spaceAfterUpd[$k]) "projects hash after spaced update $k" }
        Write-Check -Name 'first install and update succeed with spaces and Chinese in all roots' -Ok $true
    }
    catch {
        Write-Check -Name 'first install and update succeed with spaces and Chinese in all roots' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $restartSettings = Join-Path $spaceLocal 'settings.json'
        $restartProc = Start-ProjectSystemPwshProcess -ArgumentList @(
            '-NoProfile', '-File', $launcherPath,
            '-SelfTest',
            '-ProgramRoot', $spaceProgram,
            '-SettingsPath', $restartSettings
        ) -Wait -RedirectStandardOutput -NoNewWindow
        $restartOut = $restartProc.StandardOutput.ReadToEnd()
        Assert-True ($restartProc.ExitCode -eq 0) "restart SelfTest exit: $restartOut"
        Assert-True ($restartOut -match 'GUI_LOAD_OK=1') 'restart entry loads home'
        $bootSrc = Get-Content -LiteralPath (Join-Path $sourceRoot 'Bootstrap-ProjectSystem.ps1') -Raw -Encoding UTF8
        $launchSrc = Get-Content -LiteralPath $launcherPath -Raw -Encoding UTF8
        $maintSrc2 = Get-Content -LiteralPath $maint -Raw -Encoding UTF8
        Assert-True ($bootSrc -match 'ProcessStartInfo' -and $bootSrc -match 'ArgumentList\.Add') 'bootstrap uses ArgumentList.Add'
        Assert-True ($launchSrc -match 'Start-LauncherFormalUpdateProcess' -and $launchSrc -match 'ArgumentList\.Add') 'launcher update start uses ArgumentList.Add'
        Assert-True ($maintSrc2 -match 'Start-ProjectSystemPwshProcess') 'maintenance restart uses the per-argument helper'
        Write-Check -Name 'restart entry and handoff use ProcessStartInfo ArgumentList for spaced paths' -Ok $true
    }
    catch {
        Write-Check -Name 'restart entry and handoff use ProcessStartInfo ArgumentList for spaced paths' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $dualA = Join-Path $relArea 'dual-a'
        $dualB = Join-Path $relArea 'dual-b'
        New-Item -ItemType Directory -Path $dualA, $dualB -Force | Out-Null
        $null = & pwsh -NoProfile -File $buildScript -Version '1.0.0' -SourceRoot $sourceRoot -OutputDirectory $dualA
        $null = & pwsh -NoProfile -File $buildScript -Version '1.0.0' -SourceRoot $sourceRoot -OutputDirectory $dualB
        $hashA = (Get-FileHash -LiteralPath (Join-Path $dualA 'ProjectSystem-v1.0.0.zip') -Algorithm SHA256).Hash
        $hashB = (Get-FileHash -LiteralPath (Join-Path $dualB 'ProjectSystem-v1.0.0.zip') -Algorithm SHA256).Hash
        Assert-True ($hashA -eq $hashB) "dual-build ZIP hashes differ: $hashA vs $hashB"
        Assert-True (Test-Path -LiteralPath (Join-Path $dualA 'Bootstrap-ProjectSystem.ps1')) 'build emits standalone bootstrap asset'
        $bytesA = [IO.File]::ReadAllBytes((Join-Path $dualA 'ProjectSystem-v1.0.0.zip'))
        $bytesB = [IO.File]::ReadAllBytes((Join-Path $dualB 'ProjectSystem-v1.0.0.zip'))
        Assert-True ($bytesA.Length -eq $bytesB.Length) 'dual-build ZIP lengths'
        $same = $true
        for ($i = 0; $i -lt $bytesA.Length; $i++) {
            if ($bytesA[$i] -ne $bytesB[$i]) { $same = $false; break }
        }
        Assert-True $same 'dual-build ZIP bytes must be identical'
        Write-Check -Name 'two consecutive 1.0.0 builds produce identical ZIP bytes and SHA-256' -Ok $true
    }
    catch {
        Write-Check -Name 'two consecutive 1.0.0 builds produce identical ZIP bytes and SHA-256' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $zeroArea = Join-Path $relArea 'zero-residue'
        $zeroProgram = Join-Path $zeroArea 'program'
        $zeroDesktop = Join-Path $zeroArea 'desktop'
        $zeroLocal = Join-Path $zeroArea 'local'
        $missingProjects = Join-Path $zeroArea 'does-not-exist'
        New-Item -ItemType Directory -Path $zeroDesktop, $zeroLocal -Force | Out-Null
        $zeroOut = & pwsh -NoProfile -File (Join-Path $payload100 'Install-ProjectSystem.ps1') -PayloadRoot $payload100 -ProgramRoot $zeroProgram -ProjectsRoot $missingProjects -DesktopPath $zeroDesktop -LocalStateRoot $zeroLocal -Confirmed *>&1 | Out-String
        Assert-True ($LASTEXITCODE -ne 0) "invalid projects must fail: $zeroOut"
        Assert-True (-not (Test-Path -LiteralPath $zeroProgram)) 'invalid ProjectsRoot must not publish ProgramRoot'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $zeroLocal 'settings.json'))) 'invalid ProjectsRoot must not write settings'
        Assert-True (@(Get-ChildItem -LiteralPath $zeroDesktop -Force).Count -eq 0) 'invalid ProjectsRoot must not write shortcuts'
        Write-Check -Name 'invalid ProjectsRoot leaves no ProgramRoot settings or shortcuts' -Ok $true
    }
    catch {
        Write-Check -Name 'invalid ProjectsRoot leaves no ProgramRoot settings or shortcuts' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $emptyProg = Join-Path $relArea 'preexisting-empty-program'
        New-Item -ItemType Directory -Path $emptyProg -Force | Out-Null
        $emptyDesk = Join-Path $relArea 'empty-desk'
        $emptyLocal = Join-Path $relArea 'empty-local'
        $emptyProj = Join-Path $relArea 'empty-proj'
        New-Item -ItemType Directory -Path $emptyDesk, $emptyLocal, $emptyProj -Force | Out-Null
        foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $emptyProj $coreName) -Force | Out-Null
        }
        $emptyOut = & pwsh -NoProfile -File (Join-Path $payload100 'Install-ProjectSystem.ps1') -PayloadRoot $payload100 -ProgramRoot $emptyProg -ProjectsRoot $emptyProj -DesktopPath $emptyDesk -LocalStateRoot $emptyLocal -Confirmed *>&1 | Out-String
        Assert-True ($LASTEXITCODE -ne 0) "empty ProgramRoot must refuse: $emptyOut"
        Assert-True ($emptyOut -match '无法证明|拒绝覆盖|already exists') 'empty dir fail-closed message'
        Assert-True ((@(Get-ChildItem -LiteralPath $emptyProg -Force).Count) -eq 0) 'empty ProgramRoot stays empty'
        Write-Check -Name 'pre-existing empty ProgramRoot is fail-closed and stays empty' -Ok $true
    }
    catch {
        Write-Check -Name 'pre-existing empty ProgramRoot is fail-closed and stays empty' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $racePayload = Join-Path $relArea 'race-payload'
        if (Test-Path $racePayload) { Remove-Item $racePayload -Recurse -Force }
        Copy-Item -LiteralPath $payload100 -Destination $racePayload -Recurse -Force
        $own = Join-Path $racePayload 'src\Distribution\Ownership.ps1'
        $ownSrc = Get-Content -LiteralPath $own -Raw -Encoding UTF8
        $raceDest = Join-Path $relArea 'race-program'
        $inject = @"
New-Item -ItemType Directory -Path '$raceDest' -Force | Out-Null
Set-Content -LiteralPath (Join-Path '$raceDest' 'foreign.txt') -Value 'intruder' -Encoding utf8
"@
        Assert-True ($ownSrc.Contains('# === PROJECTSYSTEM_BEFORE_PROGRAM_MOVE ===')) 'publish needle present'
        $ownSrc = $ownSrc.Replace('# === PROJECTSYSTEM_BEFORE_PROGRAM_MOVE ===', $inject)
        [IO.File]::WriteAllText($own, $ownSrc, [Text.UTF8Encoding]::new($false))
        Sync-VerifyReleaseManifestTree -Tree $racePayload
        $raceDesk = Join-Path $relArea 'race-desk'
        $raceLocal = Join-Path $relArea 'race-local'
        $raceProj = Join-Path $relArea 'race-proj'
        New-Item -ItemType Directory -Path $raceDesk, $raceLocal, $raceProj -Force | Out-Null
        foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $raceProj $coreName) -Force | Out-Null
        }
        $raceOut = & pwsh -NoProfile -File (Join-Path $racePayload 'Install-ProjectSystem.ps1') -PayloadRoot $racePayload -ProgramRoot $raceDest -ProjectsRoot $raceProj -DesktopPath $raceDesk -LocalStateRoot $raceLocal -Confirmed *>&1 | Out-String
        Assert-True ($LASTEXITCODE -ne 0) "race publish must fail: $raceOut"
        Assert-True (Test-Path -LiteralPath (Join-Path $raceDest 'foreign.txt')) 'foreign object remains'
        Assert-True ((Get-Content -LiteralPath (Join-Path $raceDest 'foreign.txt') -Raw) -match 'intruder') 'foreign bytes unchanged'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $raceDest 'ProjectSystem.psm1'))) 'race must not publish over the foreign directory'
        Write-Check -Name 'first-publish race window does not overwrite a later foreign ProgramRoot' -Ok $true
    }
    catch {
        Write-Check -Name 'first-publish race window does not overwrite a later foreign ProgramRoot' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $schemaArea = Join-Path $relArea 'schema-fixtures'
        New-Item -ItemType Directory -Path $schemaArea -Force | Out-Null
        $zip12 = Join-Path $schemaArea 'ProjectSystem-v1.0.1-schema2.zip'
        $null = New-VerifyMutatedReleaseZip -SourceZip $zip101 -DestinationZip $zip12 -Mutate {
            param($tree)
            $manPath = Join-Path $tree (Get-ProjectSystemManifestFileName)
            $man = Get-Content -LiteralPath $manPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $man.localStateSchemaVersion = 2
            [IO.File]::WriteAllText($manPath, ($man | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        }
        $fix12 = Join-Path $schemaArea 'fixture-12'
        $null = New-VerifyReleaseFixture -FixtureRoot $fix12 -ZipPath $zip12 -Version '1.0.1' -ReleaseId 1401 -AssetId 2401
        $s12Prog = Join-Path $schemaArea 'prog-12'
        $s12Local = Join-Path $schemaArea 'local-12'
        $s12Desk = Join-Path $schemaArea 'desk-12'
        $s12Proj = Join-Path $schemaArea 'proj-12'
        New-Item -ItemType Directory -Path $s12Desk, $s12Local, $s12Proj -Force | Out-Null
        foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $s12Proj $coreName) -Force | Out-Null
        }
        Set-Content -LiteralPath (Join-Path $s12Proj '10-Active\sentinel-12.txt') -Value 'schema-12' -Encoding utf8
        $s12Before = Get-VerifyTreeHashMap $s12Proj
        $null = & pwsh -NoProfile -File (Join-Path $payload100 'Install-ProjectSystem.ps1') -PayloadRoot $payload100 -ProgramRoot $s12Prog -ProjectsRoot $s12Proj -DesktopPath $s12Desk -LocalStateRoot $s12Local -Confirmed
        Assert-True ($LASTEXITCODE -eq 0) 'schema fixture base install'
        $s12Upd = & pwsh -NoProfile -File $maint -Action Update -ProgramRoot $s12Prog -LocalStateRoot $s12Local -FixtureRoot $fix12 -ConfirmUpdate -Json *>&1 | Out-String
        Assert-True ($LASTEXITCODE -eq 0) "schema 1→2 update: $s12Upd"
        Assert-True (Test-Path -LiteralPath (Join-Path $s12Local 'local-state.schema')) '1→2 migrator wrote marker'
        Assert-True ((Get-Content -LiteralPath (Join-Path $s12Local 'local-state.schema') -Raw).Trim() -eq '2') 'marker is 2'
        $s12After = Get-VerifyTreeHashMap $s12Proj
        foreach ($k in @($s12Before.Keys)) { Assert-True ($s12Before[$k] -eq $s12After[$k]) "projects hash schema12 $k" }
        Write-Check -Name 'target schema 1 to 2 migrator actually runs and leaves ProjectsRoot unchanged' -Ok $true
    }
    catch {
        Write-Check -Name 'target schema 1 to 2 migrator actually runs and leaves ProjectsRoot unchanged' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $zipMissing = Join-Path $schemaArea 'ProjectSystem-v1.0.1-missing12.zip'
        $null = New-VerifyMutatedReleaseZip -SourceZip $zip101 -DestinationZip $zipMissing -Mutate {
            param($tree)
            $manPath = Join-Path $tree (Get-ProjectSystemManifestFileName)
            $man = Get-Content -LiteralPath $manPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $man.localStateSchemaVersion = 2
            [IO.File]::WriteAllText($manPath, ($man | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
            $mig = Join-Path $tree 'src\Distribution\Migrations.ps1'
            [IO.File]::WriteAllText($mig, "function Invoke-ProjectSystemLocalStateMigrate_PLACEHOLDER { }`r`n", [Text.UTF8Encoding]::new($false))
        }
        $fixMissing = Join-Path $schemaArea 'fixture-missing12'
        $null = New-VerifyReleaseFixture -FixtureRoot $fixMissing -ZipPath $zipMissing -Version '1.0.1' -ReleaseId 1402 -AssetId 2402
        $missProg = Join-Path $schemaArea 'prog-missing'
        $missLocal = Join-Path $schemaArea 'local-missing'
        $missDesk = Join-Path $schemaArea 'desk-missing'
        $missProj = Join-Path $schemaArea 'proj-missing'
        New-Item -ItemType Directory -Path $missDesk, $missLocal, $missProj -Force | Out-Null
        foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $missProj $coreName) -Force | Out-Null
        }
        $null = & pwsh -NoProfile -File (Join-Path $payload100 'Install-ProjectSystem.ps1') -PayloadRoot $payload100 -ProgramRoot $missProg -ProjectsRoot $missProj -DesktopPath $missDesk -LocalStateRoot $missLocal -Confirmed
        $preProg = Get-VerifyTreeHashMap $missProg
        $preLocal = Get-VerifyTreeHashMap $missLocal
        $missOut = & pwsh -NoProfile -File $maint -Action Update -ProgramRoot $missProg -LocalStateRoot $missLocal -FixtureRoot $fixMissing -ConfirmUpdate -Json *>&1 | Out-String
        Assert-True ($LASTEXITCODE -ne 0) "missing 1→2 must refuse: $missOut"
        Assert-True ($missOut -match 'Missing continuous local-state migration|缺少连续') 'missing migrator message'
        $postProg = Get-VerifyTreeHashMap $missProg
        $postLocal = Get-VerifyTreeHashMap $missLocal
        foreach ($k in @($preProg.Keys)) { Assert-True ($preProg[$k] -eq $postProg[$k]) "program unchanged missing12 $k" }
        foreach ($k in @($preLocal.Keys)) { Assert-True ($preLocal[$k] -eq $postLocal[$k]) "local unchanged missing12 $k" }
        Write-Check -Name 'missing 1 to 2 migrator refuses before backup or publish' -Ok $true
    }
    catch {
        Write-Check -Name 'missing 1 to 2 migrator refuses before backup or publish' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $zipProto = Join-Path $schemaArea 'ProjectSystem-v1.0.1-proto2.zip'
        $null = New-VerifyMutatedReleaseZip -SourceZip $zip101 -DestinationZip $zipProto -Mutate {
            param($tree)
            $manPath = Join-Path $tree (Get-ProjectSystemManifestFileName)
            $man = Get-Content -LiteralPath $manPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $man.updateProtocolVersion = 2
            [IO.File]::WriteAllText($manPath, ($man | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        }
        $fixProto = Join-Path $schemaArea 'fixture-proto2'
        $null = New-VerifyReleaseFixture -FixtureRoot $fixProto -ZipPath $zipProto -Version '1.0.1' -ReleaseId 1403 -AssetId 2403
        $protoOut = & pwsh -NoProfile -File $maint -Action Update -ProgramRoot $missProg -LocalStateRoot $missLocal -FixtureRoot $fixProto -ConfirmUpdate -Json *>&1 | Out-String
        Assert-True ($LASTEXITCODE -ne 0) "protocol 2 must refuse: $protoOut"
        Assert-True ($protoOut -match 'newer than this bootstrap|新版 bootstrap|update protocol 2') 'protocol-too-new message'
        $zipMin = Join-Path $schemaArea 'ProjectSystem-v1.0.1-minhigh.zip'
        $null = New-VerifyMutatedReleaseZip -SourceZip $zip101 -DestinationZip $zipMin -Mutate {
            param($tree)
            $manPath = Join-Path $tree (Get-ProjectSystemManifestFileName)
            $man = Get-Content -LiteralPath $manPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $man.minimumDirectUpgradeVersion = '9.0.0'
            [IO.File]::WriteAllText($manPath, ($man | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        }
        $fixMin = Join-Path $schemaArea 'fixture-minhigh'
        $null = New-VerifyReleaseFixture -FixtureRoot $fixMin -ZipPath $zipMin -Version '1.0.1' -ReleaseId 1404 -AssetId 2404
        $minOut = & pwsh -NoProfile -File $maint -Action Update -ProgramRoot $missProg -LocalStateRoot $missLocal -FixtureRoot $fixMin -ConfirmUpdate -Json *>&1 | Out-String
        Assert-True ($LASTEXITCODE -ne 0) "high minDirect must refuse: $minOut"
        Assert-True ($minOut -match 'minimumDirectUpgradeVersion 9.0.0|below target') 'min-upgrade message'
        Write-Check -Name 'target protocol too new and minimumDirectUpgradeVersion too high refuse before write' -Ok $true
    }
    catch {
        Write-Check -Name 'target protocol too new and minimumDirectUpgradeVersion too high refuse before write' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $readme2 = Get-Content -LiteralPath (Join-Path $sourceRoot 'README.md') -Raw -Encoding UTF8
        Assert-True ($readme2 -match [regex]::Escape("Invoke-WebRequest 'https://github.com/issacsmit/ProjectSystem/releases/latest/download/Bootstrap-ProjectSystem.ps1'")) 'README one-liner downloads bootstrap asset'
        Assert-True ($readme2 -match [regex]::Escape("pwsh -NoProfile -File `$p -Mode Install")) 'README one-liner runs the TEMP script'
        $progSrc = Get-Content -LiteralPath $maint -Raw -Encoding UTF8
        Assert-True ($progSrc -match 'lblMaintainProgress' -and $progSrc -match '更新成功' -and $progSrc -match '更新失败') 'ShowProgress has visible status and result'
        $hsSrc = Get-Content -LiteralPath $launcherPath -Raw -Encoding UTF8
        Assert-True ($hsSrc -match 'HandshakePath' -and $hsSrc -match 'Read-LauncherUpdateHandshake') 'launcher waits for handshake'
        Assert-True ($hsSrc -notmatch 'Start-Process -FilePath \(Get-Command pwsh') 'launcher update no longer uses Start-Process ArgumentList string array'
        Write-Check -Name 'README one-liner and update handshake/progress UX are present' -Ok $true
    }
    catch {
        Write-Check -Name 'README one-liner and update handshake/progress UX are present' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $protoArea = Join-Path $relArea 'coherent-proto2'
        New-Item -ItemType Directory -Path $protoArea -Force | Out-Null
        $zipProto2 = Join-Path $protoArea 'ProjectSystem-v1.0.1-coherent-proto2.zip'
        $null = New-VerifyMutatedReleaseZip -SourceZip $zip101 -DestinationZip $zipProto2 -Mutate {
            param($tree)
            $manPath = Join-Path $tree (Get-ProjectSystemManifestFileName)
            $man = Get-Content -LiteralPath $manPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $man.updateProtocolVersion = 2
            [IO.File]::WriteAllText($manPath, ($man | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
            $constPath = Join-Path $tree 'src\Distribution\Constants.ps1'
            $constSrc = Get-Content -LiteralPath $constPath -Raw -Encoding UTF8
            $constSrc2 = [regex]::Replace($constSrc, '(function\s+Get-ProjectSystemUpdateProtocolVersion\s*\{(?:.|\n)*?return\s+)1(\s*\})', '${1}2${2}')
            Assert-True ($constSrc2 -ne $constSrc -and $constSrc2 -match 'Get-ProjectSystemUpdateProtocolVersion[\s\S]*return 2') 'coherent proto fixture must change Constants.ps1'
            [IO.File]::WriteAllText($constPath, $constSrc2, [Text.UTF8Encoding]::new($false))
        }
        $fixProto2 = Join-Path $protoArea 'fixture'
        $null = New-VerifyReleaseFixture -FixtureRoot $fixProto2 -ZipPath $zipProto2 -Version '1.0.1' -ReleaseId 1502 -AssetId 2502
        $cpProg = Join-Path $protoArea 'program'
        $cpLocal = Join-Path $protoArea 'local'
        $cpDesk = Join-Path $protoArea 'desk'
        $cpProj = Join-Path $protoArea 'projects'
        New-Item -ItemType Directory -Path $cpDesk, $cpLocal, $cpProj -Force | Out-Null
        foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $cpProj $coreName) -Force | Out-Null
        }
        Set-Content -LiteralPath (Join-Path $cpProj '10-Active\keep.txt') -Value 'proto-keep' -Encoding utf8
        $null = & pwsh -NoProfile -File (Join-Path $payload100 'Install-ProjectSystem.ps1') -PayloadRoot $payload100 -ProgramRoot $cpProg -ProjectsRoot $cpProj -DesktopPath $cpDesk -LocalStateRoot $cpLocal -Confirmed
        $preP = Get-VerifyTreeHashMap $cpProg
        $preL = Get-VerifyTreeHashMap $cpLocal
        $preJ = Get-VerifyTreeHashMap $cpProj
        $cpOut = & pwsh -NoProfile -File $maint -Action Update -ProgramRoot $cpProg -LocalStateRoot $cpLocal -FixtureRoot $fixProto2 -ConfirmUpdate -Json *>&1 | Out-String
        $cpCode = $LASTEXITCODE
        $afterId = Get-ProjectSystemInstallIdentity -ProgramRoot $cpProg
        $postP = Get-VerifyTreeHashMap $cpProg
        $postL = Get-VerifyTreeHashMap $cpLocal
        $postJ = Get-VerifyTreeHashMap $cpProj
        Assert-True ($cpCode -ne 0) "COHERENT_PROTO_UPDATE_EXIT=$cpCode out=$cpOut"
        Assert-True ($afterId.Version -eq '1.0.0') "COHERENT_PROTO_AFTER=$($afterId.Version)"
        Assert-True ($cpOut -match 'newer than this bootstrap|新版 Bootstrap|update protocol 2') 'coherent proto2 must be refused by current maintenance'
        foreach ($k in @($preP.Keys)) { Assert-True ($preP[$k] -eq $postP[$k]) "program hash proto2 $k" }
        foreach ($k in @($preL.Keys)) { Assert-True ($preL[$k] -eq $postL[$k]) "local hash proto2 $k" }
        foreach ($k in @($preJ.Keys)) { Assert-True ($preJ[$k] -eq $postJ[$k]) "projects hash proto2 $k" }
        $bootSrc = Get-Content -LiteralPath (Join-Path $sourceRoot 'Bootstrap-ProjectSystem.ps1') -Raw -Encoding UTF8
        Assert-True ($bootSrc -match 'ProjectSystem-Maintenance.ps1') 'standalone bootstrap still hands off to payload Maintenance'
        Write-Check -Name 'coherent protocol 2 package is refused by current maintenance before any write' -Ok $true -Detail "COHERENT_PROTO_UPDATE_EXIT=$cpCode COHERENT_PROTO_AFTER=$($afterId.Version) COHERENT_PROTO_REFUSED=True"
    }
    catch {
        Write-Check -Name 'coherent protocol 2 package is refused by current maintenance before any write' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $swapArea = Join-Path $relArea 'swap-after-publish'
        $swapPayload = Join-Path $swapArea 'payload'
        $swapProg = Join-Path $swapArea 'program'
        $swapAside = Join-Path $swapArea 'program-aside'
        $swapDesk = Join-Path $swapArea 'desk'
        $swapLocal = Join-Path $swapArea 'local'
        $swapProj = Join-Path $swapArea 'projects'
        New-Item -ItemType Directory -Path $swapDesk, $swapLocal, $swapProj -Force | Out-Null
        foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $swapProj $coreName) -Force | Out-Null
        }
        Copy-Item -LiteralPath $payload100 -Destination $swapPayload -Recurse -Force
        $instSrcPath = Join-Path $swapPayload 'Install-ProjectSystem.ps1'
        $instSrc = Get-Content -LiteralPath $instSrcPath -Raw -Encoding UTF8
        Assert-True ($instSrc.Contains('# === PROJECTSYSTEM_AFTER_PROGRAM_PUBLISH ===')) 'after-publish needle present'
        $inject = @"
Move-Item -LiteralPath `$ProgramRoot -Destination '$swapAside' -Force
New-Item -ItemType Directory -Path `$ProgramRoot -Force | Out-Null
Set-Content -LiteralPath (Join-Path `$ProgramRoot 'foreign.txt') -Value 'swap-foreign-bytes' -Encoding utf8
throw 'injected post-publish swap failure'
"@
        $instSrc = $instSrc.Replace('# === PROJECTSYSTEM_AFTER_PROGRAM_PUBLISH ===', $inject)
        [IO.File]::WriteAllText($instSrcPath, $instSrc, [Text.UTF8Encoding]::new($false))
        Sync-VerifyReleaseManifestTree -Tree $swapPayload
        $swapOut = & pwsh -NoProfile -File $instSrcPath -PayloadRoot $swapPayload -ProgramRoot $swapProg -ProjectsRoot $swapProj -DesktopPath $swapDesk -LocalStateRoot $swapLocal -Confirmed *>&1 | Out-String
        $swapCode = $LASTEXITCODE
        $foreignPath = Join-Path $swapProg 'foreign.txt'
        $foreignExists = Test-Path -LiteralPath $foreignPath -PathType Leaf
        $foreignBytes = if ($foreignExists) { Get-Content -LiteralPath $foreignPath -Raw -Encoding UTF8 } else { '' }
        Assert-True ($swapCode -ne 0) "SWAP_CLEANUP_EXIT=$swapCode out=$swapOut"
        Assert-True $foreignExists 'SWAP_FOREIGN_SURVIVES'
        Assert-True (Test-Path -LiteralPath $swapProg) 'SWAP_FOREIGN_DIR_EXISTS'
        Assert-True ($foreignBytes -match 'swap-foreign-bytes') 'foreign.txt bytes must be unchanged'
        Assert-True ($instSrc -notmatch 'Remove-Item -LiteralPath \$ProgramRoot -Recurse') 'installer must not recurse-delete ProgramRoot on catch'
        Write-Check -Name 'post-publish ProgramRoot swap does not recurse-delete a foreign replacement' -Ok $true -Detail "SWAP_CLEANUP_EXIT=$swapCode SWAP_FOREIGN_SURVIVES=$foreignExists SWAP_FOREIGN_DIR_EXISTS=$([bool](Test-Path $swapProg))"
    }
    catch {
        Write-Check -Name 'post-publish ProgramRoot swap does not recurse-delete a foreign replacement' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $rbArea = Join-Path $relArea 'restore-fail'
        $rbProg = Join-Path $rbArea 'program'
        $rbLocal = Join-Path $rbArea 'local'
        $rbDesk = Join-Path $rbArea 'desk'
        $rbProj = Join-Path $rbArea 'projects'
        $rbBackup = Join-Path $rbArea 'backup-keep'
        New-Item -ItemType Directory -Path $rbDesk, $rbLocal, $rbProj, $rbBackup -Force | Out-Null
        foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $rbProj $coreName) -Force | Out-Null
        }
        Set-Content -LiteralPath (Join-Path $rbProj '00-Inbox\root.txt') -Value 'projects-stay' -Encoding utf8
        $null = & pwsh -NoProfile -File (Join-Path $payload100 'Install-ProjectSystem.ps1') -PayloadRoot $payload100 -ProgramRoot $rbProg -ProjectsRoot $rbProj -DesktopPath $rbDesk -LocalStateRoot $rbLocal -Confirmed
        $preProg = Get-VerifyTreeHashMap $rbProg
        $preLocal = Get-VerifyTreeHashMap $rbLocal
        $preProj = Get-VerifyTreeHashMap $rbProj
        $env:PROJECTSYSTEM_TEST_FAIL_PHASE = 'selftest'
        $env:PROJECTSYSTEM_TEST_FAIL_RESTORE = '1'
        $rbOut = & pwsh -NoProfile -File $maint -Action Update -ProgramRoot $rbProg -LocalStateRoot $rbLocal -FixtureRoot $fix101 -BackupRoot $rbBackup -ConfirmUpdate -Json *>&1 | Out-String
        $rbCode = $LASTEXITCODE
        Remove-Item Env:PROJECTSYSTEM_TEST_FAIL_PHASE -ErrorAction SilentlyContinue
        Remove-Item Env:PROJECTSYSTEM_TEST_FAIL_RESTORE -ErrorAction SilentlyContinue
        Assert-True ($rbCode -ne 0) "restore-fail exit=$rbCode out=$rbOut"
        Assert-True ($rbOut -match '"status":"RollbackFailed"' -or $rbOut -match 'ROLLBACK-FAILED') 'must report RollbackFailed'
        Assert-True ($rbOut -match '"backupPath":' ) 'result includes backupPath'
        $progBak = @(Get-ChildItem -LiteralPath $rbBackup -Directory | Where-Object { $_.Name -like 'program-*' } | Select-Object -First 1)
        $localBak = @(Get-ChildItem -LiteralPath $rbBackup -Directory | Where-Object { $_.Name -like 'local-state-*' } | Select-Object -First 1)
        Assert-True ($null -ne $progBak -and (Test-Path -LiteralPath $progBak.FullName)) 'program backup remains'
        Assert-True ($null -ne $localBak -and (Test-Path -LiteralPath $localBak.FullName)) 'local-state backup remains'
        $bakProg = Get-VerifyTreeHashMap $progBak.FullName
        $bakLocal = Get-VerifyTreeHashMap $localBak.FullName
        foreach ($k in @($preProg.Keys)) { Assert-True ($bakProg[$k] -eq $preProg[$k]) "backup program hash $k" }
        foreach ($k in @($preLocal.Keys)) { Assert-True ($bakLocal[$k] -eq $preLocal[$k]) "backup local hash $k" }
        $postProj = Get-VerifyTreeHashMap $rbProj
        foreach ($k in @($preProj.Keys)) { Assert-True ($preProj[$k] -eq $postProj[$k]) "projects hash restore-fail $k" }
        $defaultBak = Get-ProjectSystemDefaultUpdateBackupRoot
        $wantBak = [IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA 'ProjectSystem-UpdateBackups'))
        Assert-True ($defaultBak.Equals($wantBak, [StringComparison]::OrdinalIgnoreCase)) 'default backup root is LOCALAPPDATA ProjectSystem-UpdateBackups'
        Write-Check -Name 'SelfTest plus restore failure keeps BackupPath and pre-update backup hashes' -Ok $true -Detail "exit=$rbCode backup=$rbBackup"
    }
    catch {
        Remove-Item Env:PROJECTSYSTEM_TEST_FAIL_PHASE -ErrorAction SilentlyContinue
        Remove-Item Env:PROJECTSYSTEM_TEST_FAIL_RESTORE -ErrorAction SilentlyContinue
        Write-Check -Name 'SelfTest plus restore failure keeps BackupPath and pre-update backup hashes' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $isoArea = Join-Path $relArea 'backup-isolation'
        $isoProg = Join-Path $isoArea 'program'
        $isoLocal = Join-Path $isoArea 'local'
        $isoDesk = Join-Path $isoArea 'desk'
        $isoProj = Join-Path $isoArea 'projects'
        New-Item -ItemType Directory -Path $isoDesk, $isoLocal, $isoProj -Force | Out-Null
        foreach ($coreName in @('00-Inbox', '10-Active', '90-Archive', '_Templates')) {
            New-Item -ItemType Directory -Path (Join-Path $isoProj $coreName) -Force | Out-Null
        }
        Set-Content -LiteralPath (Join-Path $isoProj '00-Inbox\keep-iso.txt') -Value 'iso-bytes' -Encoding utf8
        $null = & pwsh -NoProfile -File (Join-Path $payload100 'Install-ProjectSystem.ps1') -PayloadRoot $payload100 -ProgramRoot $isoProg -ProjectsRoot $isoProj -DesktopPath $isoDesk -LocalStateRoot $isoLocal -Confirmed
        Assert-True ($LASTEXITCODE -eq 0) 'isolation fixture install'
        $preP = Get-VerifyTreeHashMap $isoProg
        $preL = Get-VerifyTreeHashMap $isoLocal
        $preJ = Get-VerifyTreeHashMap $isoProj
        $preNames = Get-VerifyAllRelatives $isoProj
        $cases = @(
            @{ Name = 'equal'; Path = $isoProj },
            @{ Name = 'missing-child'; Path = (Join-Path (Join-Path $isoProj 'no-such-parent') 'backups') },
            @{ Name = 'ancestor'; Path = $isoArea },
            @{ Name = 'inbox'; Path = (Join-Path $isoProj '00-Inbox') }
        )
        foreach ($case in $cases) {
            $missingParent = Join-Path $isoProj 'no-such-parent'
            Assert-True (-not (Test-Path -LiteralPath $missingParent)) "precheck parent must not exist before $($case.Name)"
            $out = & pwsh -NoProfile -File $maint -Action Update -ProgramRoot $isoProg -LocalStateRoot $isoLocal -SettingsPath (Join-Path $isoLocal 'settings.json') -FixtureRoot $fix101 -BackupRoot $case.Path -ConfirmUpdate -Json *>&1 | Out-String
            Assert-True ($LASTEXITCODE -ne 0) "dangerous BackupRoot $($case.Name) must refuse: $out"
            Assert-True ($out -match 'disjoint|ProjectsRoot|BackupRoot must be') "dangerous $($case.Name) message: $out"
            Assert-True (-not (Test-Path -LiteralPath $missingParent)) "must not create missing parent for $($case.Name)"
            $postP = Get-VerifyTreeHashMap $isoProg
            $postL = Get-VerifyTreeHashMap $isoLocal
            $postJ = Get-VerifyTreeHashMap $isoProj
            $postNames = Get-VerifyAllRelatives $isoProj
            foreach ($k in @($preP.Keys)) { Assert-True ($preP[$k] -eq $postP[$k]) "program hash $($case.Name) $k" }
            foreach ($k in @($preL.Keys)) { Assert-True ($preL[$k] -eq $postL[$k]) "local hash $($case.Name) $k" }
            foreach ($k in @($preJ.Keys)) { Assert-True ($preJ[$k] -eq $postJ[$k]) "projects hash $($case.Name) $k" }
            Assert-True (($preNames -join '|') -eq ($postNames -join '|')) "ProjectsRoot entries changed for $($case.Name): $($postNames -join ',')"
        }
        Write-Check -Name 'explicit BackupRoot equal nested ancestor or inbox under ProjectsRoot is refused with zero writes' -Ok $true
    }
    catch {
        Write-Check -Name 'explicit BackupRoot equal nested ancestor or inbox under ProjectsRoot is refused with zero writes' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $savedEnv = $env:PROJECTSYSTEM_UPDATE_BACKUP_ROOT
        $envCases = @(
            @{ Name = 'env-equal'; Path = $isoProj },
            @{ Name = 'env-missing-child'; Path = (Join-Path (Join-Path $isoProj 'no-such-parent') 'backups') },
            @{ Name = 'env-ancestor'; Path = $isoArea },
            @{ Name = 'env-inbox'; Path = (Join-Path $isoProj '00-Inbox') }
        )
        foreach ($case in $envCases) {
            $env:PROJECTSYSTEM_UPDATE_BACKUP_ROOT = $case.Path
            $missingParent = Join-Path $isoProj 'no-such-parent'
            Assert-True (-not (Test-Path -LiteralPath $missingParent)) "env precheck parent must not exist before $($case.Name)"
            $preP = Get-VerifyTreeHashMap $isoProg
            $preL = Get-VerifyTreeHashMap $isoLocal
            $preJ = Get-VerifyTreeHashMap $isoProj
            $preNames = Get-VerifyAllRelatives $isoProj
            $envOut = & pwsh -NoProfile -File $maint -Action Update -ProgramRoot $isoProg -LocalStateRoot $isoLocal -SettingsPath (Join-Path $isoLocal 'settings.json') -FixtureRoot $fix101 -ConfirmUpdate -Json *>&1 | Out-String
            $envCode = $LASTEXITCODE
            Assert-True ($envCode -ne 0) "env dangerous BackupRoot $($case.Name) must refuse: $envOut"
            Assert-True ($envOut -match 'disjoint|ProjectsRoot|BackupRoot must be') "env dangerous $($case.Name) message: $envOut"
            Assert-True (-not (Test-Path -LiteralPath $missingParent)) "env must not create missing parent for $($case.Name)"
            $postJ = Get-VerifyTreeHashMap $isoProj
            $postNames = Get-VerifyAllRelatives $isoProj
            foreach ($k in @($preJ.Keys)) { Assert-True ($preJ[$k] -eq $postJ[$k]) "env projects hash $($case.Name) $k" }
            Assert-True (($preNames -join '|') -eq ($postNames -join '|')) "env $($case.Name) must not add ProjectsRoot entries"
            foreach ($k in @($preP.Keys)) { Assert-True ($preP[$k] -eq (Get-VerifyTreeHashMap $isoProg)[$k]) "env program hash $($case.Name) $k" }
            foreach ($k in @($preL.Keys)) { Assert-True ($preL[$k] -eq (Get-VerifyTreeHashMap $isoLocal)[$k]) "env local hash $($case.Name) $k" }
        }
        if ([string]::IsNullOrWhiteSpace($savedEnv)) { Remove-Item Env:PROJECTSYSTEM_UPDATE_BACKUP_ROOT -ErrorAction SilentlyContinue } else { $env:PROJECTSYSTEM_UPDATE_BACKUP_ROOT = $savedEnv }
        Write-Check -Name 'PROJECTSYSTEM_UPDATE_BACKUP_ROOT aimed at ProjectsRoot is refused with zero writes' -Ok $true
    }
    catch {
        if (-not [string]::IsNullOrWhiteSpace($savedEnv)) { $env:PROJECTSYSTEM_UPDATE_BACKUP_ROOT = $savedEnv } else { Remove-Item Env:PROJECTSYSTEM_UPDATE_BACKUP_ROOT -ErrorAction SilentlyContinue }
        Write-Check -Name 'PROJECTSYSTEM_UPDATE_BACKUP_ROOT aimed at ProjectsRoot is refused with zero writes' -Ok $false -Detail $_.Exception.Message
    }

    try {
        $okBackup = Join-Path $isoArea 'safe-backup'
        $preJ = Get-VerifyTreeHashMap $isoProj
        $okOut = & pwsh -NoProfile -File $maint -Action Update -ProgramRoot $isoProg -LocalStateRoot $isoLocal -SettingsPath (Join-Path $isoLocal 'settings.json') -FixtureRoot $fix101 -BackupRoot $okBackup -ConfirmUpdate -Json *>&1 | Out-String
        Assert-True ($LASTEXITCODE -eq 0) "disjoint BackupRoot must update: $okOut"
        $after = Get-ProjectSystemInstallIdentity -ProgramRoot $isoProg
        Assert-True ($after.Version -eq '1.0.1' -and $after.Kind -eq 'Verified') 'disjoint backup update lands 1.0.1'
        $postJ = Get-VerifyTreeHashMap $isoProj
        foreach ($k in @($preJ.Keys)) { Assert-True ($preJ[$k] -eq $postJ[$k]) "safe update projects hash $k" }
        Assert-True (Test-Path -LiteralPath $okBackup) 'safe BackupRoot is created only after isolation checks'
        Write-Check -Name 'disjoint BackupRoot still allows a successful 1.x update' -Ok $true
    }
    catch {
        Write-Check -Name 'disjoint BackupRoot still allows a successful 1.x update' -Ok $false -Detail $_.Exception.Message
    }
}
finally {
    # Cleanup only this run's temp root after path validation
    try {
        $tempParentFull = [IO.Path]::GetFullPath($tempParent)
        $testRootFull = [IO.Path]::GetFullPath($testRoot)
        if ($testRootFull.StartsWith($tempParentFull, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $testRootFull)) {
            Remove-Item -LiteralPath $testRootFull -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    catch {
        Write-Host "(cleanup note: $($_.Exception.Message))" -ForegroundColor DarkYellow
    }
}

Write-Host ''
Write-Host '=== SUMMARY ===' -ForegroundColor Cyan
Write-Host "TOTAL=$script:Total"
Write-Host "PASSED=$script:Passed"
Write-Host "FAILED=$script:Failed"

if ($script:Failed -gt 0) {
    exit 1
}
exit 0
