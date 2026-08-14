#Requires -Version 7.0
Set-StrictMode -Version Latest

$script:ProjectSystemDistributionDir = $PSScriptRoot
foreach ($name in @(
        'Constants.ps1'
        'SemVer.ps1'
        'Paths.ps1'
        'Manifest.ps1'
        'Payload.ps1'
        'GitHub.ps1'
        'Ownership.ps1'
        'VersionGate.ps1'
        'Migrations.ps1'
        'BackupRestore.ps1'
        'Contract.ps1'
        'Process.ps1'
    )) {
    . (Join-Path $script:ProjectSystemDistributionDir $name)
}
