#Requires -Version 7.0
<#
.SYNOPSIS
  Single-file Acquire+Verify for the latest formal GitHub Release, then hand off
  to staged install/maintain from the verified payload. Never writes ProgramRoot.
  This script is a standalone Release asset: it must run from an empty TEMP
  directory without a sibling src/Distribution tree.
#>
[CmdletBinding()]
param(
    [ValidateSet('Install', 'Update')]
    [string]$Mode = 'Install',
    [string]$FixtureRoot = '',
    [string]$ApiBaseUrl = '',
    [string]$ProgramRoot = '',
    [string]$ProjectsRoot = '',
    [string]$DesktopPath = '',
    [string]$SettingsPath = '',
    [string]$LocalStateRoot = '',
    [string]$ExpectedReleaseId = '',
    [string]$ExpectedTag = '',
    [string]$ExpectedAssetId = '',
    [string]$ExpectedDigest = '',
    [int]$WaitForPid = 0,
    [switch]$Confirmed,
    [switch]$Interactive,
    [switch]$StopAfterAcquire,
    [switch]$Json
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-BootstrapLine([string]$Message) {
    Write-Host "[bootstrap] $Message"
}

function Test-BootstrapStrictStableSemVer([string]$Version) {
    return [bool]($Version -cmatch '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$')
}

function Convert-BootstrapTagToVersion([string]$Tag) {
    $t = $Tag.Trim()
    if ($t.StartsWith('v', [StringComparison]::OrdinalIgnoreCase)) {
        $t = $t.Substring(1)
    }
    if (-not (Test-BootstrapStrictStableSemVer $t)) {
        throw "Release tag 不能映射到严格稳定 SemVer：$Tag"
    }
    return $t
}

function Get-BootstrapFileSha256([string]$Path) {
    return ((Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToUpperInvariant())
}

function New-BootstrapOwnedTemp {
    $root = [IO.Path]::GetTempPath()
    $name = 'ProjectSystem-bootstrap-{0}-{1}' -f [datetime]::UtcNow.ToString('yyyyMMddHHmmss'), [guid]::NewGuid().ToString('N')
    $path = Join-Path $root $name
    $item = New-Item -ItemType Directory -Path $path -Force
    if ($item -isnot [IO.DirectoryInfo] -or (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
        throw "Failed to create owned TEMP directory: $path"
    }
    return [IO.Path]::GetFullPath($item.FullName)
}

function Remove-BootstrapOwnedTemp([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) {
        return
    }
    $full = [IO.Path]::GetFullPath($Path)
    $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/')
    $leaf = Split-Path -Leaf $full
    if (-not $full.StartsWith($temp + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Refuse to delete directory that is not under TEMP: $full"
    }
    if (-not $leaf.StartsWith('ProjectSystem-bootstrap-', [StringComparison]::OrdinalIgnoreCase)) {
        throw "Refuse to delete directory not owned by bootstrap: $full"
    }
    Remove-Item -LiteralPath $full -Recurse -Force -ErrorAction Stop
}

function Get-BootstrapReleaseIdentity($Release) {
    $immutable = $false
    if ($null -ne $Release.PSObject.Properties['immutable']) { $immutable = [bool]$Release.immutable }
    $draft = $true
    if ($null -ne $Release.PSObject.Properties['draft']) { $draft = [bool]$Release.draft }
    $prerelease = $true
    if ($null -ne $Release.PSObject.Properties['prerelease']) { $prerelease = [bool]$Release.prerelease }
    if (-not $immutable -or $draft -or $prerelease) {
        throw 'Release is not an accepted formal channel (require immutable=true, not draft, not prerelease).'
    }
    $tag = [string]$Release.tag_name
    $version = Convert-BootstrapTagToVersion $tag
    $zipName = 'ProjectSystem-v{0}.zip' -f $version
    $asset = @($Release.assets) | Where-Object { [string]$_.name -eq $zipName } | Select-Object -First 1
    if ($null -eq $asset) {
        throw "Release is missing required ZIP asset $zipName"
    }
    $digest = [string]$asset.digest
    if ([string]::IsNullOrWhiteSpace($digest) -or -not ($digest -match '^sha256:[A-Fa-f0-9]{64}$')) {
        throw 'Release ZIP asset is missing a sha256 digest.'
    }
    $url = [string]$asset.browser_download_url
    return [pscustomobject][ordered]@{
        ReleaseId   = [string]$Release.id
        Tag         = $tag
        Version     = $version
        AssetId     = [string]$asset.id
        AssetName   = [string]$asset.name
        Digest      = $digest.ToLowerInvariant()
        DownloadUrl = $url
        HtmlUrl     = [string]$Release.html_url
    }
}

function Invoke-BootstrapGitHubLatest {
    param([string]$FixtureRoot, [string]$ApiBaseUrl)
    if (-not [string]::IsNullOrWhiteSpace($FixtureRoot)) {
        $errorPath = Join-Path $FixtureRoot 'error.json'
        if (Test-Path -LiteralPath $errorPath -PathType Leaf) {
            $err = Get-Content -LiteralPath $errorPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $kind = [string]$err.kind
            if ($kind -eq 'ratelimit') {
                return [pscustomobject]@{ Ok = $false; Status = 'RateLimited'; Identity = $null; Detail = 'GitHub API rate limit (fixture).' }
            }
            return [pscustomobject]@{ Ok = $false; Status = 'NetworkFailure'; Identity = $null; Detail = "GitHub fixture error kind=$kind" }
        }
        $latestPath = Join-Path $FixtureRoot 'latest.json'
        if (-not (Test-Path -LiteralPath $latestPath -PathType Leaf)) {
            return [pscustomobject]@{ Ok = $false; Status = 'NetworkFailure'; Identity = $null; Detail = 'Fixture JSON missing: latest.json' }
        }
        $obj = Get-Content -LiteralPath $latestPath -Raw -Encoding UTF8 | ConvertFrom-Json
        try {
            return [pscustomobject]@{ Ok = $true; Status = 'Ok'; Identity = (Get-BootstrapReleaseIdentity $obj); Detail = 'fixture' }
        }
        catch {
            return [pscustomobject]@{ Ok = $false; Status = 'Incompatible'; Identity = $null; Detail = $_.Exception.Message }
        }
    }
    $base = if (-not [string]::IsNullOrWhiteSpace($ApiBaseUrl)) { $ApiBaseUrl.TrimEnd('/') } else { 'https://api.github.com' }
    $uri = $base + '/repos/issacsmit/ProjectSystem/releases/latest'
    try {
        $response = Invoke-WebRequest -Uri $uri -Headers @{ 'User-Agent' = 'ProjectSystem-Bootstrap'; Accept = 'application/vnd.github+json' } -Method Get -SkipHttpErrorCheck
        if ([int]$response.StatusCode -eq 403 -or [int]$response.StatusCode -eq 429) {
            return [pscustomobject]@{ Ok = $false; Status = 'RateLimited'; Identity = $null; Detail = "HTTP $($response.StatusCode)" }
        }
        if ([int]$response.StatusCode -lt 200 -or [int]$response.StatusCode -ge 300) {
            return [pscustomobject]@{ Ok = $false; Status = 'NetworkFailure'; Identity = $null; Detail = "HTTP $($response.StatusCode)" }
        }
        $obj = $response.Content | ConvertFrom-Json
        return [pscustomobject]@{ Ok = $true; Status = 'Ok'; Identity = (Get-BootstrapReleaseIdentity $obj); Detail = $uri }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Status = 'NetworkFailure'; Identity = $null; Detail = $_.Exception.Message }
    }
}

function Save-BootstrapAsset {
    param($Identity, [string]$DestinationPath, [string]$FixtureRoot)
    $dest = [IO.Path]::GetFullPath($DestinationPath)
    $parent = Split-Path -Parent $dest
    if (-not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    if (-not [string]::IsNullOrWhiteSpace($FixtureRoot)) {
        $from = Join-Path (Join-Path $FixtureRoot 'assets') $Identity.AssetName
        if (-not (Test-Path -LiteralPath $from -PathType Leaf)) {
            throw "Fixture asset is missing: $($Identity.AssetName)"
        }
        Copy-Item -LiteralPath $from -Destination $dest -Force
        return
    }
    if ([string]::IsNullOrWhiteSpace([string]$Identity.DownloadUrl)) {
        throw 'Release asset has no download URL.'
    }
    Invoke-WebRequest -Uri ([string]$Identity.DownloadUrl) -OutFile $dest -Headers @{ 'User-Agent' = 'ProjectSystem-Bootstrap' } | Out-Null
}

function Assert-BootstrapZipEntriesSafe([string]$ZipPath, [string]$DestinationRoot) {
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $dest = [IO.Path]::GetFullPath($DestinationRoot).TrimEnd('\', '/')
    $destPrefix = $dest + [IO.Path]::DirectorySeparatorChar
    $archive = [IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        foreach ($entry in @($archive.Entries)) {
            $name = [string]$entry.FullName
            if ([string]::IsNullOrWhiteSpace($name)) { continue }
            $normalized = $name.Replace('/', '\')
            if ($normalized.Contains('..') -or [IO.Path]::IsPathRooted($normalized)) {
                throw "ZIP contains an unsafe path: $name"
            }
            $full = [IO.Path]::GetFullPath((Join-Path $dest $normalized))
            if (-not ($full.Equals($dest, [StringComparison]::OrdinalIgnoreCase) -or $full.StartsWith($destPrefix, [StringComparison]::OrdinalIgnoreCase))) {
                throw "ZIP entry would extract outside destination: $name"
            }
        }
    }
    finally {
        $archive.Dispose()
    }
}

function Start-BootstrapPwsh {
    param([string[]]$ArgumentList)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = (Get-Command pwsh.exe -ErrorAction Stop).Source
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    foreach ($arg in @($ArgumentList)) {
        [void]$psi.ArgumentList.Add([string]$arg)
    }
    $proc = [System.Diagnostics.Process]::Start($psi)
    if ($null -eq $proc) {
        throw 'Failed to start staged pwsh.'
    }
    $proc.WaitForExit()
    return $proc
}

function Write-BootstrapJsonResult {
    param($Ok, $Status, $LatestVersion, $ReleaseId, $Tag, $AssetId, $Digest, $HtmlUrl, $UserMessage, $TechnicalDetail)
    $obj = [pscustomobject][ordered]@{
        ok               = [bool]$Ok
        status           = [string]$Status
        statusText       = [string]$Status
        installedVersion = ''
        latestVersion    = [string]$LatestVersion
        releaseId        = [string]$ReleaseId
        tag              = [string]$Tag
        assetId          = [string]$AssetId
        digest           = [string]$Digest
        htmlUrl          = [string]$HtmlUrl
        userMessage      = [string]$UserMessage
        technicalDetail  = [string]$TechnicalDetail
        rolledBack       = $false
    }
    Write-Output ($obj | ConvertTo-Json -Compress)
}

$ownedTemp = $null
try {
    $ownedTemp = New-BootstrapOwnedTemp
    Write-BootstrapLine "owned TEMP=$ownedTemp"
    Write-Output 'BOOTSTRAP_PHASE=Acquire'

    $latest = Invoke-BootstrapGitHubLatest -FixtureRoot $FixtureRoot -ApiBaseUrl $ApiBaseUrl
    if (-not $latest.Ok) {
        if ($Json) {
            Write-BootstrapJsonResult -Ok $false -Status $latest.Status -UserMessage '无法获取正式发布。' -TechnicalDetail $latest.Detail
        }
        throw "$($latest.Status): $($latest.Detail)"
    }
    $identity = $latest.Identity
    if (-not [string]::IsNullOrWhiteSpace($ExpectedReleaseId) -or -not [string]::IsNullOrWhiteSpace($ExpectedTag) -or -not [string]::IsNullOrWhiteSpace($ExpectedAssetId) -or -not [string]::IsNullOrWhiteSpace($ExpectedDigest)) {
        $expDigest = $ExpectedDigest
        if (-not [string]::IsNullOrWhiteSpace($expDigest)) { $expDigest = $expDigest.ToLowerInvariant() }
        if (([string]$identity.ReleaseId -cne $ExpectedReleaseId -and -not [string]::IsNullOrWhiteSpace($ExpectedReleaseId)) -or
            ([string]$identity.Tag -cne $ExpectedTag -and -not [string]::IsNullOrWhiteSpace($ExpectedTag)) -or
            ([string]$identity.AssetId -cne $ExpectedAssetId -and -not [string]::IsNullOrWhiteSpace($ExpectedAssetId)) -or
            ([string]$identity.Digest -cne $expDigest -and -not [string]::IsNullOrWhiteSpace($ExpectedDigest))) {
            throw 'Release identity does not match the expected releaseId/tag/assetId/digest.'
        }
    }

    $zipPath = Join-Path $ownedTemp $identity.AssetName
    Save-BootstrapAsset -Identity $identity -DestinationPath $zipPath -FixtureRoot $FixtureRoot
    $want = $identity.Digest
    if ($want.StartsWith('sha256:', [StringComparison]::OrdinalIgnoreCase)) {
        $want = $want.Substring(7)
    }
    $actual = Get-BootstrapFileSha256 $zipPath
    if ($actual -cne $want.ToUpperInvariant()) {
        throw 'Release ZIP SHA-256 does not match the expected digest.'
    }
    $payloadDir = Join-Path $ownedTemp 'payload'
    New-Item -ItemType Directory -Path $payloadDir -Force | Out-Null
    Assert-BootstrapZipEntriesSafe -ZipPath $zipPath -DestinationRoot $payloadDir
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $payloadDir, $true)

    $payloadLoader = Join-Path $payloadDir (Join-Path 'src' (Join-Path 'Distribution' 'Loader.ps1'))
    if (-not (Test-Path -LiteralPath $payloadLoader -PathType Leaf)) {
        throw 'Staged payload is missing src/Distribution; refuse to continue.'
    }
    . $payloadLoader
    $null = Assert-ProjectSystemReleaseTree -Root $payloadDir -ExpectedVersion $identity.Version -ExpectedTag $identity.Tag

    Write-Output 'BOOTSTRAP_PHASE=Verified'
    Write-Output "BOOTSTRAP_TEMP=$ownedTemp"
    Write-Output 'BOOTSTRAP_PROGRAMROOT_WRITTEN=0'
    Write-Output ("BOOTSTRAP_VERSION={0}" -f $identity.Version)

    if ($StopAfterAcquire) {
        if ($Json) {
            Write-BootstrapJsonResult -Ok $true -Status 'UpToDate' -LatestVersion $identity.Version -ReleaseId $identity.ReleaseId -Tag $identity.Tag -AssetId $identity.AssetId -Digest $identity.Digest -HtmlUrl $identity.HtmlUrl -UserMessage 'Acquire+Verify 完成；未写入 ProgramRoot。' -TechnicalDetail $ownedTemp
        }
        Write-Output 'BOOTSTRAP_PHASE=StopAfterAcquire'
        exit 0
    }

    Write-Output 'BOOTSTRAP_PHASE=InvokeStaged'
    $handoff = [System.Collections.Generic.List[string]]::new()
    if ($Mode -eq 'Install') {
        $installer = Join-Path $payloadDir 'Install-ProjectSystem.ps1'
        if (-not (Test-Path -LiteralPath $installer -PathType Leaf)) {
            throw 'Staged payload is missing Install-ProjectSystem.ps1'
        }
        foreach ($item in @('-NoProfile', '-File', $installer, '-PayloadRoot', $payloadDir)) { [void]$handoff.Add($item) }
        if (-not [string]::IsNullOrWhiteSpace($ProgramRoot)) { [void]$handoff.Add('-ProgramRoot'); [void]$handoff.Add($ProgramRoot) }
        if (-not [string]::IsNullOrWhiteSpace($ProjectsRoot)) { [void]$handoff.Add('-ProjectsRoot'); [void]$handoff.Add($ProjectsRoot) }
        if (-not [string]::IsNullOrWhiteSpace($DesktopPath)) { [void]$handoff.Add('-DesktopPath'); [void]$handoff.Add($DesktopPath) }
        if (-not [string]::IsNullOrWhiteSpace($SettingsPath)) { [void]$handoff.Add('-SettingsPath'); [void]$handoff.Add($SettingsPath) }
        if (-not [string]::IsNullOrWhiteSpace($LocalStateRoot)) { [void]$handoff.Add('-LocalStateRoot'); [void]$handoff.Add($LocalStateRoot) }
        if ($Confirmed) { [void]$handoff.Add('-Confirmed') }
        if ($Interactive) { [void]$handoff.Add('-Interactive') }
    }
    else {
        $maintenance = Join-Path $payloadDir 'ProjectSystem-Maintenance.ps1'
        if (-not (Test-Path -LiteralPath $maintenance -PathType Leaf)) {
            throw 'Staged payload is missing ProjectSystem-Maintenance.ps1'
        }
        foreach ($item in @('-NoProfile', '-File', $maintenance, '-Action', 'Update')) { [void]$handoff.Add($item) }
        if (-not [string]::IsNullOrWhiteSpace($ProgramRoot)) { [void]$handoff.Add('-ProgramRoot'); [void]$handoff.Add($ProgramRoot) }
        if (-not [string]::IsNullOrWhiteSpace($LocalStateRoot)) { [void]$handoff.Add('-LocalStateRoot'); [void]$handoff.Add($LocalStateRoot) }
        if (-not [string]::IsNullOrWhiteSpace($SettingsPath)) { [void]$handoff.Add('-SettingsPath'); [void]$handoff.Add($SettingsPath) }
        if (-not [string]::IsNullOrWhiteSpace($FixtureRoot)) { [void]$handoff.Add('-FixtureRoot'); [void]$handoff.Add($FixtureRoot) }
        if (-not [string]::IsNullOrWhiteSpace($ApiBaseUrl)) { [void]$handoff.Add('-ApiBaseUrl'); [void]$handoff.Add($ApiBaseUrl) }
        if (-not [string]::IsNullOrWhiteSpace($ExpectedReleaseId)) { [void]$handoff.Add('-ExpectedReleaseId'); [void]$handoff.Add($ExpectedReleaseId) }
        if (-not [string]::IsNullOrWhiteSpace($ExpectedTag)) { [void]$handoff.Add('-ExpectedTag'); [void]$handoff.Add($ExpectedTag) }
        if (-not [string]::IsNullOrWhiteSpace($ExpectedAssetId)) { [void]$handoff.Add('-ExpectedAssetId'); [void]$handoff.Add($ExpectedAssetId) }
        if (-not [string]::IsNullOrWhiteSpace($ExpectedDigest)) { [void]$handoff.Add('-ExpectedDigest'); [void]$handoff.Add($ExpectedDigest) }
        if ($WaitForPid -gt 0) { [void]$handoff.Add('-WaitForPid'); [void]$handoff.Add([string]$WaitForPid) }
        if ($Confirmed) { [void]$handoff.Add('-ConfirmUpdate') }
        if ($Json) { [void]$handoff.Add('-Json') }
    }

    $proc = Start-BootstrapPwsh -ArgumentList @($handoff.ToArray())
    if ($proc.ExitCode -ne 0) {
        throw "Staged $Mode exited with code $($proc.ExitCode)."
    }
    Write-Output 'BOOTSTRAP_PHASE=Done'
    exit 0
}
catch {
    Write-Host "bootstrap 失败：$($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
finally {
    if (-not [string]::IsNullOrWhiteSpace($ownedTemp)) {
        try {
            Remove-BootstrapOwnedTemp $ownedTemp
        }
        catch {
            Write-Host "bootstrap 临时目录未能清理：$($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
}
