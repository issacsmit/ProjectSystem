#Requires -Version 7.0
Set-StrictMode -Version Latest

function Get-ProjectSystemDistributionNormalizedPath {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw 'Path is empty.'
    }
    if ($Path.StartsWith('\\')) {
        throw "UNC paths are refused: $Path"
    }
    return [IO.Path]::GetFullPath($Path).TrimEnd([char[]]@('\', '/'))
}

function Test-ProjectSystemDistributionReparse {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    try {
        $attr = [IO.File]::GetAttributes($Path)
        return (($attr -band [IO.FileAttributes]::ReparsePoint) -ne 0)
    }
    catch {
        return $true
    }
}

function Assert-ProjectSystemDistributionPathComponentsNoReparse {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Label
    )
    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw "Refuse ${Label}: path is empty."
    }
    if ($Path.StartsWith('\\')) {
        throw "Refuse ${Label}: UNC paths are not allowed ($Path)."
    }
    $full = [IO.Path]::GetFullPath($Path)
    $fullTrim = $full.TrimEnd([char[]]@('\', '/'))
    $volRoot = [IO.Path]::GetPathRoot($full)
    if ([string]::IsNullOrWhiteSpace($volRoot)) {
        throw "Refuse ${Label}: cannot resolve volume root for $Path"
    }
    $volNorm = $volRoot.TrimEnd([char[]]@('\', '/'))
    $relative = $fullTrim
    if ($relative.StartsWith($volRoot, [StringComparison]::OrdinalIgnoreCase)) {
        $relative = $relative.Substring($volRoot.Length).TrimStart([char[]]@('\', '/'))
    }
    elseif ($relative.StartsWith($volNorm, [StringComparison]::OrdinalIgnoreCase)) {
        $relative = $relative.Substring($volNorm.Length).TrimStart([char[]]@('\', '/'))
    }
    $parts = @()
    if (-not [string]::IsNullOrWhiteSpace($relative)) {
        $parts = $relative -split '[\\/]+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    }
    $acc = $volRoot
    if (-not $acc.EndsWith('\') -and -not $acc.EndsWith('/')) {
        $acc = $acc + [IO.Path]::DirectorySeparatorChar
    }
    $chain = [System.Collections.Generic.List[string]]::new()
    $chain.Add($acc)
    foreach ($part in $parts) {
        $acc = Join-Path $acc.TrimEnd([char[]]@('\', '/')) $part
        $chain.Add($acc)
    }
    $sawExisting = $false
    foreach ($component in $chain) {
        $exists = $false
        try {
            $exists = Test-Path -LiteralPath $component
        }
        catch {
            throw "Refuse ${Label}: cannot probe path component $component — $($_.Exception.Message)"
        }
        if (-not $exists) { continue }
        $sawExisting = $true
        $compTrim = $component.TrimEnd([char[]]@('\', '/'))
        $isVolRoot = $compTrim.Equals($volNorm, [StringComparison]::OrdinalIgnoreCase) -or
            $component.Equals($volRoot, [StringComparison]::OrdinalIgnoreCase)
        if ($isVolRoot) { continue }
        try {
            $attr = [IO.File]::GetAttributes($component)
        }
        catch {
            throw "Refuse ${Label}: cannot read attributes for $component — $($_.Exception.Message)"
        }
        if (($attr -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refuse ${Label}: path component is a reparse point/junction: $component"
        }
    }
    if (-not $sawExisting) {
        throw "Refuse ${Label}: no existing ancestor could be verified for $Path"
    }
}

function Get-ProjectSystemDistributionPathRelation {
    param(
        [Parameter(Mandatory)][string]$PathA,
        [Parameter(Mandatory)][string]$PathB
    )
    $a = Get-ProjectSystemDistributionNormalizedPath -Path $PathA
    $b = Get-ProjectSystemDistributionNormalizedPath -Path $PathB
    if ($a.Equals($b, [StringComparison]::OrdinalIgnoreCase)) { return 'Equal' }
    $aPrefix = $a + [IO.Path]::DirectorySeparatorChar
    $bPrefix = $b + [IO.Path]::DirectorySeparatorChar
    if ($b.StartsWith($aPrefix, [StringComparison]::OrdinalIgnoreCase)) { return 'Ancestor' }
    if ($a.StartsWith($bPrefix, [StringComparison]::OrdinalIgnoreCase)) { return 'Descendant' }
    return 'Unrelated'
}

function Get-ProjectSystemFileSha256Hex {
    param([Parameter(Mandatory)][string]$Path)
    return ((Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToUpperInvariant())
}

function Get-ProjectSystemRelativePayloadPath {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$FullPath
    )
    $root = Get-ProjectSystemDistributionNormalizedPath -Path $Root
    $full = Get-ProjectSystemDistributionNormalizedPath -Path $FullPath
    if (-not $full.StartsWith($root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and
        -not $full.Equals($root, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Path is outside payload root: $FullPath"
    }
    if ($full.Equals($root, [StringComparison]::OrdinalIgnoreCase)) {
        return ''
    }
    return $full.Substring($root.Length).TrimStart([char[]]@('\', '/')).Replace('/', '\')
}

function New-ProjectSystemOwnedTempDirectory {
    param([string]$Prefix = 'ProjectSystem')
    $tempRoot = [IO.Path]::GetTempPath()
    if ([string]::IsNullOrWhiteSpace($tempRoot)) {
        throw 'TEMP is unavailable.'
    }
    $name = '{0}-{1}-{2}' -f $Prefix, [datetime]::UtcNow.ToString('yyyyMMddHHmmss'), [guid]::NewGuid().ToString('N')
    $path = Join-Path $tempRoot $name
    $item = New-Item -ItemType Directory -Path $path -Force
    if ($item -isnot [IO.DirectoryInfo] -or (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
        throw "Failed to create owned TEMP directory: $path"
    }
    return [IO.Path]::GetFullPath($item.FullName)
}

function Remove-ProjectSystemOwnedDirectory {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$OwnerPrefix
    )
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) {
        return
    }
    $full = Get-ProjectSystemDistributionNormalizedPath -Path $Path
    $leaf = Split-Path -Leaf $full
    $tempRoot = Get-ProjectSystemDistributionNormalizedPath -Path ([IO.Path]::GetTempPath())
    $rel = Get-ProjectSystemDistributionPathRelation -PathA $tempRoot -PathB $full
    if ($rel -ne 'Ancestor') {
        throw "Refuse to delete directory that is not under TEMP: $full"
    }
    if (-not $leaf.StartsWith($OwnerPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Refuse to delete directory not owned by $OwnerPrefix : $full"
    }
    if (Test-ProjectSystemDistributionReparse -Path $full) {
        throw "Refuse to delete reparse-point directory: $full"
    }
    Remove-Item -LiteralPath $full -Recurse -Force -ErrorAction Stop
}

function New-ProjectSystemSameVolumeStagingDirectory {
    param([Parameter(Mandatory)][string]$TargetPath)
    $target = [IO.Path]::GetFullPath($TargetPath)
    $parent = Split-Path -Parent $target
    if ([string]::IsNullOrWhiteSpace($parent)) {
        throw "Cannot stage beside target: $TargetPath"
    }
    if (-not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    Assert-ProjectSystemDistributionPathComponentsNoReparse -Path $parent -Label 'staging parent'
    $parentRoot = [IO.Path]::GetPathRoot($parent)
    $targetRoot = [IO.Path]::GetPathRoot($target)
    if (-not $parentRoot.Equals($targetRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Staging parent is not on the same volume as target: $target"
    }
    $stage = Join-Path $parent ('.ProjectSystem-stage-' + [guid]::NewGuid().ToString('N'))
    $item = New-Item -ItemType Directory -Path $stage -Force
    if ($item -isnot [IO.DirectoryInfo] -or (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
        throw "Failed to create same-volume staging directory: $stage"
    }
    return [IO.Path]::GetFullPath($item.FullName)
}

function Get-ProjectSystemOrdinaryFileHashMap {
    param(
        [Parameter(Mandatory)][string]$Root,
        [string[]]$ExcludeRelative = @()
    )
    $root = Get-ProjectSystemDistributionNormalizedPath -Path $Root
    $exclude = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($name in @($ExcludeRelative)) {
        if (-not [string]::IsNullOrWhiteSpace($name)) {
            [void]$exclude.Add($name.Replace('/', '\'))
        }
    }
    $map = [ordered]@{}
    if (-not (Test-Path -LiteralPath $root -PathType Container)) {
        return $map
    }
    $stack = [System.Collections.Generic.Stack[string]]::new()
    $stack.Push($root)
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        foreach ($entry in @([IO.Directory]::EnumerateFileSystemEntries($dir))) {
            $attr = [IO.File]::GetAttributes($entry)
            $isReparse = ($attr -band [IO.FileAttributes]::ReparsePoint) -ne 0
            $isDir = ($attr -band [IO.FileAttributes]::Directory) -ne 0
            if ($isReparse) {
                throw "Reparse point is not an ordinary payload entry: $entry"
            }
            if ($isDir) {
                $stack.Push($entry)
                continue
            }
            $rel = Get-ProjectSystemRelativePayloadPath -Root $root -FullPath $entry
            if ($exclude.Contains($rel)) {
                continue
            }
            $map[$rel] = Get-ProjectSystemFileSha256Hex -Path $entry
        }
    }
    return $map
}

function Compare-ProjectSystemHashMapExact {
    param(
        [Parameter(Mandatory)]$Expected,
        [Parameter(Mandatory)]$Actual
    )
    $expKeys = @($Expected.Keys | Sort-Object)
    $actKeys = @($Actual.Keys | Sort-Object)
    if (($expKeys -join '|') -cne ($actKeys -join '|')) {
        return $false
    }
    foreach ($key in $expKeys) {
        if ([string]$Expected[$key] -cne [string]$Actual[$key]) {
            return $false
        }
    }
    return $true
}
