#Requires -Version 7.0
Set-StrictMode -Version Latest

function Test-ProjectSystemManifestRelativePath {
    param([Parameter(Mandatory)][string]$RelativePath)
    if ([string]::IsNullOrWhiteSpace($RelativePath)) {
        return $false
    }
    $normalized = $RelativePath.Replace('/', '\')
    if ($normalized.StartsWith('\') -or [IO.Path]::IsPathRooted($normalized)) {
        return $false
    }
    $parts = @($normalized -split '\\+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($parts.Count -eq 0) {
        return $false
    }
    foreach ($part in $parts) {
        if ($part -eq '.' -or $part -eq '..') {
            return $false
        }
        if ($part.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0) {
            return $false
        }
    }
    return $true
}

function ConvertTo-ProjectSystemReleaseManifestObject {
    param(
        [Parameter(Mandatory)][string]$ProgramVersion,
        [Parameter(Mandatory)]$FileHashMap
    )
    $version = (ConvertFrom-ProjectSystemStrictStableSemVer -Version $ProgramVersion).Text
    $files = [ordered]@{}
    foreach ($key in @($FileHashMap.Keys | Sort-Object)) {
        $rel = ([string]$key).Replace('/', '\')
        if (-not (Test-ProjectSystemManifestRelativePath -RelativePath $rel)) {
            throw "Manifest file path is not a safe relative payload path: $key"
        }
        if ($rel.Equals((Get-ProjectSystemManifestFileName), [StringComparison]::OrdinalIgnoreCase)) {
            throw 'Manifest must not hash itself.'
        }
        $hash = ([string]$FileHashMap[$key]).ToUpperInvariant()
        if ($hash -notmatch '^[0-9A-F]{64}$') {
            throw "Manifest hash for $rel is not SHA-256 hex."
        }
        $files[$rel] = $hash
    }
    return [pscustomobject][ordered]@{
        manifestSchemaVersion          = [int](Get-ProjectSystemManifestSchemaVersion)
        productId                      = [string](Get-ProjectSystemProductId)
        programVersion                 = $version
        updateProtocolVersion          = [int](Get-ProjectSystemUpdateProtocolVersion)
        minimumDirectUpgradeVersion    = [string](Get-ProjectSystemMinimumDirectUpgradeVersion)
        localStateSchemaVersion        = [int](Get-ProjectSystemLocalStateSchemaVersion)
        projectIdentitySchemaVersion   = [int](Get-ProjectSystemProjectIdentitySchemaVersion)
        channel                        = [string](Get-ProjectSystemReleaseChannel)
        files                          = [pscustomobject]$files
    }
}

function ConvertTo-ProjectSystemReleaseManifestJson {
    param([Parameter(Mandatory)]$Manifest)
    return ($Manifest | ConvertTo-Json -Depth 8)
}

function Read-ProjectSystemReleaseManifestRaw {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Release manifest is missing: $Path"
    }
    if (Test-ProjectSystemDistributionReparse -Path $Path) {
        throw "Release manifest is a reparse point: $Path"
    }
    return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8)
}

function Get-ProjectSystemManifestCaseDuplicatePaths {
    param([Parameter(Mandatory)][string]$RawJson)
    $dupes = [System.Collections.Generic.List[string]]::new()
    $doc = [System.Text.Json.JsonDocument]::Parse($RawJson)
    try {
        $root = $doc.RootElement
        $hasFiles = $false
        $filesElement = $root
        foreach ($prop in $root.EnumerateObject()) {
            if ($prop.Name -eq 'files') {
                $hasFiles = $true
                $filesElement = $prop.Value
                break
            }
        }
        if (-not $hasFiles) {
            return @()
        }
        $seen = @{}
        foreach ($prop in $filesElement.EnumerateObject()) {
            $norm = $prop.Name.Replace('/', '\').ToLowerInvariant()
            if ($seen.ContainsKey($norm)) {
                $dupes.Add("$($prop.Name) / $($seen[$norm])")
            }
            else {
                $seen[$norm] = $prop.Name
            }
        }
    }
    finally {
        $doc.Dispose()
    }
    return @($dupes.ToArray())
}

function Read-ProjectSystemReleaseManifest {
    param([Parameter(Mandatory)][string]$Path)
    $raw = Read-ProjectSystemReleaseManifestRaw -Path $Path
    $obj = $raw | ConvertFrom-Json -ErrorAction Stop
    return $obj
}

function Get-ProjectSystemManifestFileMap {
    param([Parameter(Mandatory)]$Manifest)
    $map = [ordered]@{}
    $files = $Manifest.files
    if ($null -eq $files) {
        throw 'Release manifest is missing files.'
    }
    foreach ($prop in @($files.PSObject.Properties)) {
        $rel = ([string]$prop.Name).Replace('/', '\')
        $map[$rel] = ([string]$prop.Value).ToUpperInvariant()
    }
    return $map
}

function Get-ProjectSystemReleaseVerification {
    param(
        [Parameter(Mandatory)][string]$Root,
        [string]$ExpectedVersion = '',
        [string]$ExpectedTag = ''
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    $kind = 'Unprovable'
    $manifest = $null
    $result = {
        param($Ok, $Kind, $Problems, $Manifest)
        return [pscustomobject][ordered]@{
            Ok       = [bool]$Ok
            Kind     = [string]$Kind
            Problems = @($Problems)
            Manifest = $Manifest
        }
    }

    try {
        if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
            return & $result $false 'Absent' @('payload root does not exist') $null
        }
        Assert-ProjectSystemDistributionPathComponentsNoReparse -Path $Root -Label 'payload root'
        if (Test-ProjectSystemDistributionReparse -Path $Root) {
            return & $result $false 'Reparse' @('payload root is a reparse point') $null
        }

        $manifestPath = Join-Path $Root (Get-ProjectSystemManifestFileName)
        if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
            return & $result $false 'MissingManifest' @('ProjectSystem.release.json is missing') $null
        }
        $rawManifest = Read-ProjectSystemReleaseManifestRaw -Path $manifestPath
        $caseDupes = @(Get-ProjectSystemManifestCaseDuplicatePaths -RawJson $rawManifest)
        if ($caseDupes.Count -gt 0) {
            return & $result $false 'CaseDuplicate' @("case-duplicate path: $($caseDupes[0])") $null
        }
        $manifest = $rawManifest | ConvertFrom-Json -ErrorAction Stop

        $schemaProp = $manifest.PSObject.Properties['manifestSchemaVersion']
        if ($null -eq $schemaProp) {
            $problems.Add('missing field manifestSchemaVersion')
        }
        elseif (($schemaProp.Value -isnot [int]) -and ($schemaProp.Value -isnot [long])) {
            $problems.Add('manifestSchemaVersion must be an integer')
        }
        elseif ([int]$schemaProp.Value -ne [int](Get-ProjectSystemManifestSchemaVersion)) {
            $problems.Add("unsupported manifestSchemaVersion $($schemaProp.Value)")
        }

        $productProp = $manifest.PSObject.Properties['productId']
        if ($null -eq $productProp -or [string]::IsNullOrWhiteSpace([string]$productProp.Value)) {
            $problems.Add('missing field productId')
        }
        elseif ([string]$productProp.Value -cne [string](Get-ProjectSystemProductId)) {
            $problems.Add("productId expected $(Get-ProjectSystemProductId) actual $($productProp.Value)")
        }

        if ($null -eq $manifest.PSObject.Properties['programVersion']) {
            $problems.Add('missing field programVersion')
        }
        elseif (-not (Test-ProjectSystemStrictStableSemVer -Version ([string]$manifest.programVersion))) {
            $problems.Add("programVersion is not strict stable SemVer: $($manifest.programVersion)")
        }

        $channelProp = $manifest.PSObject.Properties['channel']
        if ($null -eq $channelProp -or [string]::IsNullOrWhiteSpace([string]$channelProp.Value)) {
            $problems.Add('channel must be a nonempty string')
        }

        $protocolProp = $manifest.PSObject.Properties['updateProtocolVersion']
        if ($null -eq $protocolProp) {
            $problems.Add('missing field updateProtocolVersion')
        }
        elseif (($protocolProp.Value -isnot [int]) -and ($protocolProp.Value -isnot [long])) {
            $problems.Add('updateProtocolVersion must be an integer')
        }
        elseif ([int]$protocolProp.Value -lt 1) {
            $problems.Add('updateProtocolVersion must be >= 1')
        }

        $minProp = $manifest.PSObject.Properties['minimumDirectUpgradeVersion']
        if ($null -eq $minProp) {
            $problems.Add('missing field minimumDirectUpgradeVersion')
        }
        elseif (-not (Test-ProjectSystemStrictStableSemVer -Version ([string]$minProp.Value))) {
            $problems.Add("minimumDirectUpgradeVersion is not strict stable SemVer: $($minProp.Value)")
        }

        foreach ($intField in @('localStateSchemaVersion', 'projectIdentitySchemaVersion')) {
            $p = $manifest.PSObject.Properties[$intField]
            if ($null -eq $p) {
                $problems.Add("missing field $intField")
            }
            elseif (($p.Value -isnot [int]) -and ($p.Value -isnot [long])) {
                $problems.Add("$intField must be an integer")
            }
            elseif ([int]$p.Value -lt 1) {
                $problems.Add("$intField must be >= 1")
            }
        }

        if ($null -eq $manifest.PSObject.Properties['files']) {
            $problems.Add('missing field files')
        }
        if ($problems.Count -gt 0) {
            return & $result $false 'FieldInvalid' $problems.ToArray() $manifest
        }

        if (-not [string]::IsNullOrWhiteSpace($ExpectedVersion)) {
            if ([string]$manifest.programVersion -cne $ExpectedVersion) {
                return & $result $false 'VersionMismatch' @("programVersion $($manifest.programVersion) != $ExpectedVersion") $manifest
            }
        }
        if (-not [string]::IsNullOrWhiteSpace($ExpectedTag)) {
            $tagVersion = Convert-ProjectSystemReleaseTagToVersion -Tag $ExpectedTag
            if ([string]$manifest.programVersion -cne $tagVersion) {
                return & $result $false 'VersionMismatch' @("tag $ExpectedTag does not match programVersion $($manifest.programVersion)") $manifest
            }
        }

        $fileMap = Get-ProjectSystemManifestFileMap -Manifest $manifest
        $seenCase = @{}
        foreach ($rel in @($fileMap.Keys)) {
            if (-not (Test-ProjectSystemManifestRelativePath -RelativePath $rel)) {
                return & $result $false 'PathTraversal' @("unsafe or traversing path: $rel") $manifest
            }
            $caseKey = $rel.Replace('/', '\').ToLowerInvariant()
            if ($seenCase.ContainsKey($caseKey)) {
                return & $result $false 'CaseDuplicate' @("case-duplicate path: $rel / $($seenCase[$caseKey])") $manifest
            }
            $seenCase[$caseKey] = $rel
            $hash = ([string]$fileMap[$rel]).ToUpperInvariant()
            if ($hash -notmatch '^[0-9A-F]{64}$') {
                return & $result $false 'HashMismatch' @("invalid hash for $rel") $manifest
            }
        }

        $actual = $null
        try {
            $actual = Get-ProjectSystemOrdinaryFileHashMap -Root $Root -ExcludeRelative @((Get-ProjectSystemManifestFileName))
        }
        catch {
            $msg = $_.Exception.Message
            if ($msg -match 'Reparse point') {
                return & $result $false 'Reparse' @($msg) $manifest
            }
            throw
        }

        foreach ($rel in @($fileMap.Keys)) {
            $norm = $rel.Replace('/', '\')
            if (-not $actual.Contains($norm)) {
                return & $result $false 'MissingFile' @("missing payload file: $norm") $manifest
            }
            if ([string]$actual[$norm] -cne ([string]$fileMap[$rel]).ToUpperInvariant()) {
                return & $result $false 'HashMismatch' @("hash mismatch: $norm") $manifest
            }
        }
        foreach ($rel in @($actual.Keys)) {
            if (-not $fileMap.Contains($rel)) {
                return & $result $false 'ExtraFile' @("extra payload file: $rel") $manifest
            }
        }

        return & $result $true 'Valid' @() $manifest
    }
    catch {
        return & $result $false $kind @($_.Exception.Message) $manifest
    }
}

function Assert-ProjectSystemReleaseTree {
    param(
        [Parameter(Mandatory)][string]$Root,
        [string]$ExpectedVersion = '',
        [string]$ExpectedTag = ''
    )
    $verification = Get-ProjectSystemReleaseVerification -Root $Root -ExpectedVersion $ExpectedVersion -ExpectedTag $ExpectedTag
    if (-not $verification.Ok) {
        throw ("Release payload verification failed ($($verification.Kind)): " + (@($verification.Problems) -join ' | '))
    }
    return $verification
}
