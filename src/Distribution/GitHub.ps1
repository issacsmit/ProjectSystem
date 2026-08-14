#Requires -Version 7.0
Set-StrictMode -Version Latest

function Get-ProjectSystemGitHubApiBaseUrl {
    param([string]$ApiBaseUrl = '')
    if (-not [string]::IsNullOrWhiteSpace($ApiBaseUrl)) {
        return $ApiBaseUrl.TrimEnd('/')
    }
    if (-not [string]::IsNullOrWhiteSpace($env:PROJECTSYSTEM_GITHUB_API_BASE)) {
        return $env:PROJECTSYSTEM_GITHUB_API_BASE.TrimEnd('/')
    }
    return 'https://api.github.com'
}

function Get-ProjectSystemGitHubFixtureRoot {
    param([string]$FixtureRoot = '')
    if (-not [string]::IsNullOrWhiteSpace($FixtureRoot)) {
        return (Get-ProjectSystemDistributionNormalizedPath -Path $FixtureRoot)
    }
    if (-not [string]::IsNullOrWhiteSpace($env:PROJECTSYSTEM_GITHUB_FIXTURE_ROOT)) {
        return (Get-ProjectSystemDistributionNormalizedPath -Path $env:PROJECTSYSTEM_GITHUB_FIXTURE_ROOT)
    }
    return $null
}

function Get-ProjectSystemGitHubLatestReleasePath {
    return ('/repos/{0}/{1}/releases/latest' -f (Get-ProjectSystemGitHubOwner), (Get-ProjectSystemGitHubRepo))
}

function Get-ProjectSystemGitHubReleaseByIdPath {
    param([Parameter(Mandatory)][string]$ReleaseId)
    return ('/repos/{0}/{1}/releases/{2}' -f (Get-ProjectSystemGitHubOwner), (Get-ProjectSystemGitHubRepo), $ReleaseId)
}

function Read-ProjectSystemGitHubFixtureError {
    param([Parameter(Mandatory)][string]$FixtureRoot)
    $errorPath = Join-Path $FixtureRoot 'error.json'
    if (-not (Test-Path -LiteralPath $errorPath -PathType Leaf)) {
        return $null
    }
    return (Get-Content -LiteralPath $errorPath -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Invoke-ProjectSystemGitHubJsonRequest {
    param(
        [Parameter(Mandatory)][string]$ApiPath,
        [string]$FixtureRoot = '',
        [string]$ApiBaseUrl = ''
    )

    $fixture = Get-ProjectSystemGitHubFixtureRoot -FixtureRoot $FixtureRoot
    if (-not [string]::IsNullOrWhiteSpace($fixture)) {
        $fixtureError = Read-ProjectSystemGitHubFixtureError -FixtureRoot $fixture
        if ($null -ne $fixtureError) {
            $kind = [string]$fixtureError.kind
            if ($kind -eq 'ratelimit') {
                return [pscustomobject]@{ Ok = $false; Status = 'RateLimited'; Object = $null; Detail = 'GitHub API rate limit (fixture).' }
            }
            if ($kind -eq 'network') {
                return [pscustomobject]@{ Ok = $false; Status = 'NetworkFailure'; Object = $null; Detail = 'GitHub API network failure (fixture).' }
            }
            return [pscustomobject]@{ Ok = $false; Status = 'NetworkFailure'; Object = $null; Detail = "GitHub fixture error kind=$kind" }
        }

        $relative = $null
        if ($ApiPath -match '/releases/latest$') {
            $relative = 'latest.json'
        }
        elseif ($ApiPath -match '/releases/([^/]+)$') {
            $relative = Join-Path 'releases' ($Matches[1] + '.json')
        }
        else {
            return [pscustomobject]@{ Ok = $false; Status = 'NetworkFailure'; Object = $null; Detail = "Unsupported fixture API path: $ApiPath" }
        }
        $path = Join-Path $fixture $relative
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            return [pscustomobject]@{ Ok = $false; Status = 'NetworkFailure'; Object = $null; Detail = "Fixture JSON missing: $relative" }
        }
        $obj = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
        return [pscustomobject]@{ Ok = $true; Status = 'Ok'; Object = $obj; Detail = 'fixture' }
    }

    $base = Get-ProjectSystemGitHubApiBaseUrl -ApiBaseUrl $ApiBaseUrl
    $uri = $base + $ApiPath
    try {
        $headers = @{
            'User-Agent' = 'ProjectSystem-Bootstrap'
            'Accept'     = 'application/vnd.github+json'
        }
        $response = Invoke-WebRequest -Uri $uri -Headers $headers -Method Get -SkipHttpErrorCheck
        if ([int]$response.StatusCode -eq 403 -or [int]$response.StatusCode -eq 429) {
            return [pscustomobject]@{ Ok = $false; Status = 'RateLimited'; Object = $null; Detail = "HTTP $($response.StatusCode)" }
        }
        if ([int]$response.StatusCode -lt 200 -or [int]$response.StatusCode -ge 300) {
            return [pscustomobject]@{ Ok = $false; Status = 'NetworkFailure'; Object = $null; Detail = "HTTP $($response.StatusCode)" }
        }
        $obj = $response.Content | ConvertFrom-Json
        return [pscustomobject]@{ Ok = $true; Status = 'Ok'; Object = $obj; Detail = $uri }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Status = 'NetworkFailure'; Object = $null; Detail = $_.Exception.Message }
    }
}

function Get-ProjectSystemReleaseAssetIdentity {
    param([Parameter(Mandatory)]$Release)
    if ($null -eq $Release) {
        throw 'Release object is null.'
    }
    $immutable = $false
    if ($null -ne $Release.PSObject.Properties['immutable']) {
        $immutable = [bool]$Release.immutable
    }
    $draft = $true
    if ($null -ne $Release.PSObject.Properties['draft']) {
        $draft = [bool]$Release.draft
    }
    $prerelease = $true
    if ($null -ne $Release.PSObject.Properties['prerelease']) {
        $prerelease = [bool]$Release.prerelease
    }
    if (-not $immutable -or $draft -or $prerelease) {
        throw 'Release is not an accepted formal channel (require immutable=true, not draft, not prerelease).'
    }
    $tag = [string]$Release.tag_name
    $version = Convert-ProjectSystemReleaseTagToVersion -Tag $tag
    $zipName = Get-ProjectSystemReleasePackageFileName -Version $version
    $asset = @($Release.assets) | Where-Object { [string]$_.name -eq $zipName } | Select-Object -First 1
    if ($null -eq $asset) {
        throw "Release is missing required ZIP asset $zipName"
    }
    $digest = [string]$asset.digest
    if ([string]::IsNullOrWhiteSpace($digest) -or -not ($digest -match '^sha256:[A-Fa-f0-9]{64}$')) {
        throw 'Release ZIP asset is missing a sha256 digest.'
    }
    $url = [string]$asset.browser_download_url
    if ([string]::IsNullOrWhiteSpace($url) -and $null -ne $asset.PSObject.Properties['url']) {
        $url = [string]$asset.url
    }
    return [pscustomobject][ordered]@{
        ReleaseId    = [string]$Release.id
        Tag          = $tag
        Version      = $version
        AssetId      = [string]$asset.id
        AssetName    = [string]$asset.name
        Digest       = $digest.ToLowerInvariant()
        DownloadUrl  = $url
        HtmlUrl      = [string]$Release.html_url
        Immutable    = $true
        Draft        = $false
        Prerelease   = $false
    }
}

function Save-ProjectSystemGitHubAsset {
    param(
        [Parameter(Mandatory)]$AssetIdentity,
        [Parameter(Mandatory)][string]$DestinationPath,
        [string]$FixtureRoot = '',
        [string]$ApiBaseUrl = ''
    )
    $dest = [IO.Path]::GetFullPath($DestinationPath)
    $parent = Split-Path -Parent $dest
    if (-not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $fixture = Get-ProjectSystemGitHubFixtureRoot -FixtureRoot $FixtureRoot
    if (-not [string]::IsNullOrWhiteSpace($fixture)) {
        $from = Join-Path (Join-Path $fixture 'assets') $AssetIdentity.AssetName
        if (-not (Test-Path -LiteralPath $from -PathType Leaf)) {
            throw "Fixture asset is missing: $($AssetIdentity.AssetName)"
        }
        Copy-Item -LiteralPath $from -Destination $dest -Force
        return $dest
    }
    $url = [string]$AssetIdentity.DownloadUrl
    if ([string]::IsNullOrWhiteSpace($url)) {
        throw 'Release asset has no download URL.'
    }
    if (-not [string]::IsNullOrWhiteSpace($ApiBaseUrl) -and $url.StartsWith('/')) {
        $url = (Get-ProjectSystemGitHubApiBaseUrl -ApiBaseUrl $ApiBaseUrl) + $url
    }
    Invoke-WebRequest -Uri $url -OutFile $dest -Headers @{ 'User-Agent' = 'ProjectSystem-Bootstrap' } | Out-Null
    return $dest
}

function Get-ProjectSystemLatestStableReleaseIdentity {
    param(
        [string]$FixtureRoot = '',
        [string]$ApiBaseUrl = ''
    )
    $response = Invoke-ProjectSystemGitHubJsonRequest -ApiPath (Get-ProjectSystemGitHubLatestReleasePath) -FixtureRoot $FixtureRoot -ApiBaseUrl $ApiBaseUrl
    if (-not $response.Ok) {
        return [pscustomobject]@{
            Ok       = $false
            Status   = $response.Status
            Identity = $null
            Detail   = $response.Detail
        }
    }
    try {
        $identity = Get-ProjectSystemReleaseAssetIdentity -Release $response.Object
        return [pscustomobject]@{
            Ok       = $true
            Status   = 'Ok'
            Identity = $identity
            Detail   = $response.Detail
            Release  = $response.Object
        }
    }
    catch {
        return [pscustomobject]@{
            Ok       = $false
            Status   = 'Incompatible'
            Identity = $null
            Detail   = $_.Exception.Message
        }
    }
}

function Get-ProjectSystemReleaseIdentityById {
    param(
        [Parameter(Mandatory)][string]$ReleaseId,
        [string]$FixtureRoot = '',
        [string]$ApiBaseUrl = ''
    )
    $response = Invoke-ProjectSystemGitHubJsonRequest -ApiPath (Get-ProjectSystemGitHubReleaseByIdPath -ReleaseId $ReleaseId) -FixtureRoot $FixtureRoot -ApiBaseUrl $ApiBaseUrl
    if (-not $response.Ok) {
        return [pscustomobject]@{
            Ok       = $false
            Status   = $response.Status
            Identity = $null
            Detail   = $response.Detail
        }
    }
    try {
        $identity = Get-ProjectSystemReleaseAssetIdentity -Release $response.Object
        return [pscustomobject]@{
            Ok       = $true
            Status   = 'Ok'
            Identity = $identity
            Detail   = $response.Detail
            Release  = $response.Object
        }
    }
    catch {
        return [pscustomobject]@{
            Ok       = $false
            Status   = 'Incompatible'
            Identity = $null
            Detail   = $_.Exception.Message
        }
    }
}

function Test-ProjectSystemReleaseIdentityMatch {
    param(
        [Parameter(Mandatory)]$Expected,
        [Parameter(Mandatory)]$Actual
    )
    $fields = @('ReleaseId', 'Tag', 'AssetId', 'Digest')
    foreach ($field in $fields) {
        $left = ([string]$Expected.$field)
        $right = ([string]$Actual.$field)
        if ($field -eq 'Digest') {
            $left = $left.ToLowerInvariant()
            $right = $right.ToLowerInvariant()
        }
        if ($left -cne $right) {
            return $false
        }
    }
    return $true
}
