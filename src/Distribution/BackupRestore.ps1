#Requires -Version 7.0
Set-StrictMode -Version Latest

function New-ProjectSystemPairedBackup {
    param(
        [Parameter(Mandatory)][string]$ProgramRoot,
        [Parameter(Mandatory)][string]$LocalStateRoot,
        [Parameter(Mandatory)][string]$BackupRoot
    )
    $program = Get-ProjectSystemDistributionNormalizedPath -Path $ProgramRoot
    $local = Get-ProjectSystemDistributionNormalizedPath -Path $LocalStateRoot
    $backup = Get-ProjectSystemDistributionNormalizedPath -Path $BackupRoot
    Assert-ProjectSystemDistributionPathComponentsNoReparse -Path $program -Label 'ProgramRoot'
    Assert-ProjectSystemDistributionPathComponentsNoReparse -Path $local -Label 'LocalStateRoot'
    Assert-ProjectSystemDistributionPathComponentsNoReparse -Path $backup -Label 'BackupRoot'
    if (-not (Test-Path -LiteralPath $backup)) {
        New-Item -ItemType Directory -Path $backup -Force | Out-Null
    }
    Assert-ProjectSystemDistributionPathComponentsNoReparse -Path $backup -Label 'BackupRoot'
    $createdItem = Get-Item -LiteralPath $backup -Force -ErrorAction Stop
    if ($createdItem -isnot [IO.DirectoryInfo] -or (($createdItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
        throw "BackupRoot is not an ordinary directory after create: $backup"
    }
    $stamp = (Get-Date).ToString('yyyyMMddHHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $programBackup = Join-Path $backup ("program-" + $stamp)
    $localBackup = Join-Path $backup ("local-state-" + $stamp)
    New-Item -ItemType Directory -Path $programBackup -Force | Out-Null
    New-Item -ItemType Directory -Path $localBackup -Force | Out-Null

    $preProgram = Get-ProjectSystemOrdinaryFileHashMap -Root $program
    $preLocal = @{}
    if (Test-Path -LiteralPath $local -PathType Container) {
        $preLocal = Get-ProjectSystemOrdinaryFileHashMap -Root $local
        Copy-ProjectSystemDirectoryTreeExact -SourceRoot $local -DestinationRoot $localBackup
    }
    if (Test-Path -LiteralPath $program -PathType Container) {
        Copy-ProjectSystemDirectoryTreeExact -SourceRoot $program -DestinationRoot $programBackup
    }
    $bakProgram = Get-ProjectSystemOrdinaryFileHashMap -Root $programBackup
    $bakLocal = Get-ProjectSystemOrdinaryFileHashMap -Root $localBackup
    if (-not (Compare-ProjectSystemHashMapExact -Expected $preProgram -Actual $bakProgram)) {
        throw 'Program backup ordinary-file hashes do not match the live ProgramRoot.'
    }
    if (-not (Compare-ProjectSystemHashMapExact -Expected $preLocal -Actual $bakLocal)) {
        throw 'Local-state backup ordinary-file hashes do not match the live LocalStateRoot.'
    }
    return [pscustomobject][ordered]@{
        BackupRoot           = $backup
        ProgramBackup        = $programBackup
        LocalStateBackup     = $localBackup
        ProgramManifest      = $preProgram
        LocalStateManifest   = $preLocal
        Complete             = $true
    }
}

function Clear-ProjectSystemDirectoryContents {
    param([Parameter(Mandatory)][string]$Root)
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
        New-Item -ItemType Directory -Path $Root -Force | Out-Null
        return
    }
    foreach ($child in @(Get-ChildItem -LiteralPath $Root -Force -ErrorAction SilentlyContinue)) {
        if (Test-ProjectSystemDistributionReparse -Path $child.FullName) {
            throw "Refuse to clear reparse point while restoring: $($child.FullName)"
        }
        Remove-Item -LiteralPath $child.FullName -Recurse -Force -ErrorAction Stop
    }
}

function Restore-ProjectSystemPairedBackup {
    param(
        [Parameter(Mandatory)]$Backup,
        [Parameter(Mandatory)][string]$ProgramRoot,
        [Parameter(Mandatory)][string]$LocalStateRoot
    )
    if ($env:PROJECTSYSTEM_TEST_FAIL_RESTORE -eq '1') {
        throw 'Injected restore failure.'
    }
    $program = Get-ProjectSystemDistributionNormalizedPath -Path $ProgramRoot
    $local = Get-ProjectSystemDistributionNormalizedPath -Path $LocalStateRoot
    Clear-ProjectSystemDirectoryContents -Root $program
    if (Test-Path -LiteralPath $Backup.ProgramBackup -PathType Container) {
        Copy-ProjectSystemDirectoryTreeExact -SourceRoot $Backup.ProgramBackup -DestinationRoot $program
    }
    if (Test-Path -LiteralPath $local) {
        Clear-ProjectSystemDirectoryContents -Root $local
    }
    elseif (Test-Path -LiteralPath $Backup.LocalStateBackup -PathType Container) {
        New-Item -ItemType Directory -Path $local -Force | Out-Null
    }
    if (Test-Path -LiteralPath $Backup.LocalStateBackup -PathType Container) {
        Copy-ProjectSystemDirectoryTreeExact -SourceRoot $Backup.LocalStateBackup -DestinationRoot $local
    }
    $afterProgram = Get-ProjectSystemOrdinaryFileHashMap -Root $program
    $afterLocal = if (Test-Path -LiteralPath $local) { Get-ProjectSystemOrdinaryFileHashMap -Root $local } else { @{} }
    if (-not (Compare-ProjectSystemHashMapExact -Expected $Backup.ProgramManifest -Actual $afterProgram)) {
        throw 'Paired rollback failed: ProgramRoot hashes do not match the pre-update backup.'
    }
    if (-not (Compare-ProjectSystemHashMapExact -Expected $Backup.LocalStateManifest -Actual $afterLocal)) {
        throw 'Paired rollback failed: LocalStateRoot hashes do not match the pre-update backup.'
    }
}
