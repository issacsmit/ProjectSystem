#Requires -Version 7.0
Set-StrictMode -Version Latest

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

function Get-ProjectSystemReleasePackageFileName {
    param([Parameter(Mandatory)][string]$Version)
    $parsed = ConvertFrom-ProjectSystemStrictStableSemVer -Version $Version
    return ('ProjectSystem-v{0}.zip' -f $parsed.Text)
}

function Copy-ProjectSystemReleaseSourceTree {
    param(
        [Parameter(Mandatory)][string]$SourceRoot,
        [Parameter(Mandatory)][string]$DestinationRoot
    )
    $source = Get-ProjectSystemDistributionNormalizedPath -Path $SourceRoot
    $dest = Get-ProjectSystemDistributionNormalizedPath -Path $DestinationRoot
    if (-not (Test-Path -LiteralPath $dest -PathType Container)) {
        New-Item -ItemType Directory -Path $dest -Force | Out-Null
    }
    foreach ($name in @(Get-ProjectSystemReleasePayloadRootNames)) {
        $from = Join-Path $source $name
        if (-not (Test-Path -LiteralPath $from -PathType Leaf)) {
            throw "Release payload is missing required file: $from"
        }
        if (Test-ProjectSystemDistributionReparse -Path $from) {
            throw "Release payload file is a reparse point: $from"
        }
        Copy-Item -LiteralPath $from -Destination (Join-Path $dest $name) -Force
    }
    foreach ($relDir in @(Get-ProjectSystemReleasePayloadSourceDirectories)) {
        $fromDir = Join-Path $source $relDir
        if (-not (Test-Path -LiteralPath $fromDir -PathType Container)) {
            throw "Release payload is missing required directory: $fromDir"
        }
        $toDir = Join-Path $dest $relDir
        New-Item -ItemType Directory -Path $toDir -Force | Out-Null
        $stack = [System.Collections.Generic.Stack[string]]::new()
        $stack.Push($fromDir)
        while ($stack.Count -gt 0) {
            $dir = $stack.Pop()
            foreach ($entry in @([IO.Directory]::EnumerateFileSystemEntries($dir))) {
                $attr = [IO.File]::GetAttributes($entry)
                if (($attr -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                    throw "Release payload contains a reparse point: $entry"
                }
                $rel = Get-ProjectSystemRelativePayloadPath -Root $fromDir -FullPath $entry
                $target = Join-Path $toDir $rel
                if (($attr -band [IO.FileAttributes]::Directory) -ne 0) {
                    if (-not (Test-Path -LiteralPath $target)) {
                        New-Item -ItemType Directory -Path $target -Force | Out-Null
                    }
                    $stack.Push($entry)
                }
                else {
                    $parent = Split-Path -Parent $target
                    if (-not (Test-Path -LiteralPath $parent)) {
                        New-Item -ItemType Directory -Path $parent -Force | Out-Null
                    }
                    Copy-Item -LiteralPath $entry -Destination $target -Force
                }
            }
        }
    }
}

function New-ProjectSystemReleaseManifestInTree {
    param(
        [Parameter(Mandatory)][string]$TreeRoot,
        [Parameter(Mandatory)][string]$ProgramVersion
    )
    $hashes = Get-ProjectSystemOrdinaryFileHashMap -Root $TreeRoot -ExcludeRelative @((Get-ProjectSystemManifestFileName))
    $manifest = ConvertTo-ProjectSystemReleaseManifestObject -ProgramVersion $ProgramVersion -FileHashMap $hashes
    $json = ConvertTo-ProjectSystemReleaseManifestJson -Manifest $manifest
    $path = Join-Path $TreeRoot (Get-ProjectSystemManifestFileName)
    [IO.File]::WriteAllText($path, $json, [Text.UTF8Encoding]::new($false))
    return $manifest
}

function Assert-ProjectSystemZipEntriesSafe {
    param(
        [Parameter(Mandatory)][string]$ZipPath,
        [Parameter(Mandatory)][string]$DestinationRoot
    )
    $dest = Get-ProjectSystemDistributionNormalizedPath -Path $DestinationRoot
    $destPrefix = $dest + [IO.Path]::DirectorySeparatorChar
    $archive = [IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        $seenCase = @{}
        foreach ($entry in @($archive.Entries)) {
            $name = [string]$entry.FullName
            if ([string]::IsNullOrWhiteSpace($name)) { continue }
            $normalized = $name.Replace('/', '\')
            if (-not (Test-ProjectSystemManifestRelativePath -RelativePath $normalized.TrimEnd('\'))) {
                if ($normalized.EndsWith('\') -or $normalized.EndsWith('/')) {
                    $dirRel = $normalized.TrimEnd('\', '/')
                    if (-not (Test-ProjectSystemManifestRelativePath -RelativePath $dirRel)) {
                        throw "ZIP contains an unsafe path: $name"
                    }
                }
                else {
                    throw "ZIP contains an unsafe path: $name"
                }
            }
            $full = [IO.Path]::GetFullPath((Join-Path $dest $normalized))
            if (-not ($full.Equals($dest, [StringComparison]::OrdinalIgnoreCase) -or $full.StartsWith($destPrefix, [StringComparison]::OrdinalIgnoreCase))) {
                throw "ZIP entry would extract outside destination: $name"
            }
            if (-not ($normalized.EndsWith('\') -or $name.EndsWith('/'))) {
                $caseKey = $normalized.ToLowerInvariant()
                if ($seenCase.ContainsKey($caseKey)) {
                    throw "ZIP contains case-duplicate path: $name"
                }
                $seenCase[$caseKey] = $name
            }
        }
    }
    finally {
        $archive.Dispose()
    }
}

function Expand-ProjectSystemReleasePackage {
    param(
        [Parameter(Mandatory)][string]$ZipPath,
        [Parameter(Mandatory)][string]$DestinationRoot,
        [string]$ExpectedSha256 = '',
        [string]$ExpectedVersion = '',
        [string]$ExpectedTag = ''
    )
    $zip = Get-ProjectSystemDistributionNormalizedPath -Path $ZipPath
    if (-not (Test-Path -LiteralPath $zip -PathType Leaf)) {
        throw "Release ZIP is missing: $zip"
    }
    if (Test-ProjectSystemDistributionReparse -Path $zip) {
        throw "Release ZIP is a reparse point: $zip"
    }
    if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
        $actual = Get-ProjectSystemFileSha256Hex -Path $zip
        $want = $ExpectedSha256.Trim()
        if ($want.StartsWith('sha256:', [StringComparison]::OrdinalIgnoreCase)) {
            $want = $want.Substring(7)
        }
        if ($actual -cne $want.ToUpperInvariant()) {
            throw "Release ZIP SHA-256 does not match the expected digest."
        }
    }
    $dest = Get-ProjectSystemDistributionNormalizedPath -Path $DestinationRoot
    if (-not (Test-Path -LiteralPath $dest)) {
        New-Item -ItemType Directory -Path $dest -Force | Out-Null
    }
    Assert-ProjectSystemZipEntriesSafe -ZipPath $zip -DestinationRoot $dest
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $dest, $true)
    return (Assert-ProjectSystemReleaseTree -Root $dest -ExpectedVersion $ExpectedVersion -ExpectedTag $ExpectedTag)
}

function New-ProjectSystemReproducibleZip {
    param(
        [Parameter(Mandatory)][string]$SourceRoot,
        [Parameter(Mandatory)][string]$ZipPath
    )
    $source = Get-ProjectSystemDistributionNormalizedPath -Path $SourceRoot
    if (Test-Path -LiteralPath $ZipPath) {
        Remove-Item -LiteralPath $ZipPath -Force
    }
    $files = [System.Collections.Generic.List[string]]::new()
    $stack = [System.Collections.Generic.Stack[string]]::new()
    $stack.Push($source)
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        foreach ($entry in @([IO.Directory]::EnumerateFileSystemEntries($dir))) {
            $attr = [IO.File]::GetAttributes($entry)
            if (($attr -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Refuse to zip a reparse point: $entry"
            }
            if (($attr -band [IO.FileAttributes]::Directory) -ne 0) {
                $stack.Push($entry)
            }
            else {
                $files.Add($entry)
            }
        }
    }
    $ordered = @($files.ToArray() | Sort-Object { Get-ProjectSystemRelativePayloadPath -Root $source -FullPath $_ } -CaseSensitive)
    $fixedTime = [DateTimeOffset]::new(2001, 1, 1, 0, 0, 0, [TimeSpan]::Zero)
    $stream = [IO.File]::Open($ZipPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try {
        $archive = New-Object System.IO.Compression.ZipArchive($stream, [IO.Compression.ZipArchiveMode]::Create, $false)
        try {
            foreach ($full in $ordered) {
                $rel = (Get-ProjectSystemRelativePayloadPath -Root $source -FullPath $full).Replace('\', '/')
                $entry = $archive.CreateEntry($rel, [IO.Compression.CompressionLevel]::Optimal)
                $entry.LastWriteTime = $fixedTime
                $dest = $entry.Open()
                try {
                    $src = [IO.File]::OpenRead($full)
                    try {
                        $src.CopyTo($dest)
                    }
                    finally {
                        $src.Dispose()
                    }
                }
                finally {
                    $dest.Dispose()
                }
            }
        }
        finally {
            $archive.Dispose()
        }
    }
    finally {
        $stream.Dispose()
    }
}

function New-ProjectSystemReleasePackage {
    param(
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][string]$SourceRoot,
        [Parameter(Mandatory)][string]$OutputDirectory
    )
    if (-not (Test-ProjectSystemStrictStableSemVer -Version $Version)) {
        throw "Build refused: version is not a strict stable SemVer: $Version"
    }
    $source = Get-ProjectSystemDistributionNormalizedPath -Path $SourceRoot
    $output = Get-ProjectSystemDistributionNormalizedPath -Path $OutputDirectory
    if (-not (Test-Path -LiteralPath $output -PathType Container)) {
        New-Item -ItemType Directory -Path $output -Force | Out-Null
    }
    $stage = Join-Path $output ('.build-stage-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $stage -Force | Out-Null
    try {
        Copy-ProjectSystemReleaseSourceTree -SourceRoot $source -DestinationRoot $stage
        $manifest = New-ProjectSystemReleaseManifestInTree -TreeRoot $stage -ProgramVersion $Version
        Assert-ProjectSystemReleaseTree -Root $stage -ExpectedVersion $Version -ExpectedTag (Get-ProjectSystemReleaseTagForVersion -Version $Version)
        $zipName = Get-ProjectSystemReleasePackageFileName -Version $Version
        $zipPath = Join-Path $output $zipName
        if (Test-Path -LiteralPath $zipPath) {
            Remove-Item -LiteralPath $zipPath -Force
        }
        New-ProjectSystemReproducibleZip -SourceRoot $stage -ZipPath $zipPath
        $sha = Get-ProjectSystemFileSha256Hex -Path $zipPath
        $shaPath = $zipPath + '.sha256'
        $shaLine = '{0}  {1}' -f $sha, $zipName
        [IO.File]::WriteAllText($shaPath, $shaLine + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
        $bootstrapName = 'Bootstrap-ProjectSystem.ps1'
        $bootstrapSource = Join-Path $source $bootstrapName
        $bootstrapOut = Join-Path $output $bootstrapName
        Copy-Item -LiteralPath $bootstrapSource -Destination $bootstrapOut -Force
        return [pscustomobject][ordered]@{
            Ok             = $true
            Version        = $Version
            ZipPath        = $zipPath
            Sha256Path     = $shaPath
            Sha256         = $sha
            Manifest       = $manifest
            PackageName    = $zipName
            BootstrapPath  = $bootstrapOut
        }
    }
    finally {
        if (Test-Path -LiteralPath $stage) {
            Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Read-ProjectSystemSha256Sidecar {
    param([Parameter(Mandatory)][string]$Path)
    $line = ((Get-Content -LiteralPath $Path -TotalCount 1 -Encoding UTF8) + '')
    if ($line -notmatch '^\s*([A-Fa-f0-9]{64})\s+\*?(\S+)\s*$') {
        throw "SHA-256 sidecar is malformed: $Path"
    }
    return [pscustomobject]@{
        Hash     = $Matches[1].ToUpperInvariant()
        FileName = $Matches[2]
    }
}
