#Requires -Version 7.0
Set-StrictMode -Version Latest

function Test-ProjectSystemStrictStableSemVer {
    param([AllowNull()][AllowEmptyString()][string]$Version)
    if ([string]::IsNullOrWhiteSpace($Version)) {
        return $false
    }
    return [bool]($Version -cmatch '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$')
}

function ConvertFrom-ProjectSystemStrictStableSemVer {
    param([Parameter(Mandatory)][string]$Version)
    if (-not (Test-ProjectSystemStrictStableSemVer -Version $Version)) {
        throw "不是严格稳定 SemVer（只接受 X.Y.Z，且无前导零/预发布/构建元数据）：$Version"
    }
    $parts = $Version.Split('.')
    return [pscustomobject]@{
        Major = [int]$parts[0]
        Minor = [int]$parts[1]
        Patch = [int]$parts[2]
        Text  = $Version
    }
}

function Compare-ProjectSystemSemVer {
    param(
        [Parameter(Mandatory)][string]$Left,
        [Parameter(Mandatory)][string]$Right
    )
    $a = ConvertFrom-ProjectSystemStrictStableSemVer -Version $Left
    $b = ConvertFrom-ProjectSystemStrictStableSemVer -Version $Right
    if ($a.Major -ne $b.Major) { return [Math]::Sign($a.Major - $b.Major) }
    if ($a.Minor -ne $b.Minor) { return [Math]::Sign($a.Minor - $b.Minor) }
    return [Math]::Sign($a.Patch - $b.Patch)
}

function Convert-ProjectSystemReleaseTagToVersion {
    param([Parameter(Mandatory)][string]$Tag)
    $tag = $Tag.Trim()
    if ($tag.StartsWith('v', [StringComparison]::OrdinalIgnoreCase)) {
        $tag = $tag.Substring(1)
    }
    if (-not (Test-ProjectSystemStrictStableSemVer -Version $tag)) {
        throw "Release tag 不能映射到严格稳定 SemVer：$Tag"
    }
    return $tag
}

function Get-ProjectSystemReleaseTagForVersion {
    param([Parameter(Mandatory)][string]$Version)
    $parsed = ConvertFrom-ProjectSystemStrictStableSemVer -Version $Version
    return ('v' + $parsed.Text)
}
