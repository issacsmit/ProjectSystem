#Requires -Version 7.0
Set-StrictMode -Version Latest

function Invoke-ProjectSystemLocalStateMigrate_1_2 {
    param(
        [Parameter(Mandatory)][string]$SourceRoot,
        [Parameter(Mandatory)][string]$DestinationRoot
    )
    $dest = Get-ProjectSystemDistributionNormalizedPath -Path $DestinationRoot
    if (-not (Test-Path -LiteralPath $dest -PathType Container)) {
        throw "Migration 1→2 destination is missing: $dest"
    }
    $marker = Join-Path $dest 'local-state.schema'
    [IO.File]::WriteAllText($marker, "2$([Environment]::NewLine)", [Text.UTF8Encoding]::new($false))
}

function Import-ProjectSystemTargetMigrationsOnly {
    <#
    .SYNOPSIS
      Load only hashed, protocol-compatible migrators from a verified payload.
      Does not load target Constants, Paths, Ownership, BackupRestore, or gates.
    #>
    param([Parameter(Mandatory)][string]$PayloadRoot)
    $mig = Join-Path $PayloadRoot (Join-Path 'src' (Join-Path 'Distribution' 'Migrations.ps1'))
    if (-not (Test-Path -LiteralPath $mig -PathType Leaf)) {
        return
    }
    foreach ($cmd in @(Get-Command -CommandType Function -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'Invoke-ProjectSystemLocalStateMigrate_*' })) {
        Remove-Item -LiteralPath ('function:' + $cmd.Name) -Force -ErrorAction SilentlyContinue
    }
    . $mig
}
