#Requires -Version 7.0
<#
.SYNOPSIS
  Build a reproducible ProjectSystem release ZIP and sibling SHA-256 sidecar.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Version,
    [string]$SourceRoot = $PSScriptRoot,
    [string]$OutputDirectory = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot (Join-Path 'src' (Join-Path 'Distribution' 'Loader.ps1')))

if ([string]::IsNullOrWhiteSpace($OutputDirectory)) {
    $OutputDirectory = Join-Path $PSScriptRoot 'artifacts'
}

$result = New-ProjectSystemReleasePackage -Version $Version -SourceRoot $SourceRoot -OutputDirectory $OutputDirectory
Write-Output $result
if (-not $result.Ok) {
    exit 1
}
exit 0
