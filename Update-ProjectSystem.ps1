#Requires -Version 7.0
<#
.SYNOPSIS
  Explicit update of ProjectSystem program files and local state only.
  Stages a complete tree, validates, then publishes without nested copies.
  Never touches project libraries or project identity files.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ProgramRoot,
    [Parameter(Mandatory)][string]$LocalStateRoot,
    [Parameter(Mandatory)][string]$BackupRoot,
    [string]$SourceProgramRoot = '',
    [switch]$Confirm
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not $Confirm) {
    throw '更新需要明确确认；未修改程序、设置或项目。'
}

function Get-ProjectSystemUpdateNormalizedPath {
    param([Parameter(Mandatory)][string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'Path is empty.' }
    if ($Path.StartsWith('\\')) { throw "UNC paths are refused for update safety: $Path" }
    return [IO.Path]::GetFullPath($Path).TrimEnd([char[]]@('\', '/'))
}

function Assert-ProjectSystemUpdatePathComponentsNoReparse {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Label
    )
    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw "Update refused: ${Label} is empty. No writes performed."
    }
    if ($Path.StartsWith('\\')) {
        throw "Update refused: ${Label} is UNC ($Path). No writes performed."
    }
    try {
        $full = [IO.Path]::GetFullPath($Path)
    }
    catch {
        throw "Update refused: ${Label} cannot be normalized ($Path). No writes performed."
    }
    $fullTrim = $full.TrimEnd([char[]]@('\', '/'))
    $volRoot = [IO.Path]::GetPathRoot($full)
    if ([string]::IsNullOrWhiteSpace($volRoot)) {
        throw "Update refused: ${Label} has no volume root. No writes performed."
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
        try {
            $exists = Test-Path -LiteralPath $component
        }
        catch {
            throw "Update refused: cannot probe ${Label} component $component — $($_.Exception.Message). No writes performed."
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
            throw "Update refused: cannot read attributes for ${Label} component $component — $($_.Exception.Message). No writes performed."
        }
        if (($attr -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Update refused: ${Label} path component is a reparse point/junction: $component. No writes performed."
        }
    }
    if (-not $sawExisting) {
        throw "Update refused: no existing ancestor for ${Label} ($Path). No writes performed."
    }
}

function Get-ProjectSystemUpdatePathRelation {
    param(
        [Parameter(Mandatory)][string]$PathA,
        [Parameter(Mandatory)][string]$PathB
    )
    $a = Get-ProjectSystemUpdateNormalizedPath -Path $PathA
    $b = Get-ProjectSystemUpdateNormalizedPath -Path $PathB
    if ($a.Equals($b, [StringComparison]::OrdinalIgnoreCase)) { return 'Equal' }
    $aPrefix = $a + [IO.Path]::DirectorySeparatorChar
    $bPrefix = $b + [IO.Path]::DirectorySeparatorChar
    if ($b.StartsWith($aPrefix, [StringComparison]::OrdinalIgnoreCase)) { return 'Ancestor' }
    if ($a.StartsWith($bPrefix, [StringComparison]::OrdinalIgnoreCase)) { return 'Descendant' }
    return 'Unrelated'
}

function Assert-ProjectSystemUpdateRootsSafe {
    param(
        [Parameter(Mandatory)][string[]]$Paths,
        [Parameter(Mandatory)][string[]]$Labels
    )
    for ($i = 0; $i -lt $Paths.Count; $i++) {
        if (-not [string]::IsNullOrWhiteSpace($Paths[$i])) {
            Assert-ProjectSystemUpdatePathComponentsNoReparse -Path $Paths[$i] -Label $Labels[$i]
        }
        for ($j = $i + 1; $j -lt $Paths.Count; $j++) {
            if ([string]::IsNullOrWhiteSpace($Paths[$i]) -or [string]::IsNullOrWhiteSpace($Paths[$j])) { continue }
            $rel = Get-ProjectSystemUpdatePathRelation -PathA $Paths[$i] -PathB $Paths[$j]
            if ($rel -ne 'Unrelated') {
                throw "Update refused: $($Labels[$i]) and $($Labels[$j]) are not disjoint (relation=$rel). No writes performed."
            }
        }
    }
}

function Get-ProjectSystemOrdinaryFileManifest {
    param([Parameter(Mandatory)][string]$Root)
    $root = Get-ProjectSystemUpdateNormalizedPath -Path $Root
    $map = [ordered]@{}
    if (-not (Test-Path -LiteralPath $root -PathType Container)) {
        return $map
    }
    $stack = [System.Collections.Generic.Stack[string]]::new()
    $stack.Push($root)
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        foreach ($entry in @([IO.Directory]::EnumerateFileSystemEntries($dir))) {
            try {
                $attr = [IO.File]::GetAttributes($entry)
            }
            catch { throw "Cannot read attributes: $entry" }
            $isReparse = ($attr -band [IO.FileAttributes]::ReparsePoint) -ne 0
            $isDir = ($attr -band [IO.FileAttributes]::Directory) -ne 0
            if ($isDir) {
                if (-not $isReparse) { $stack.Push($entry) }
            }
            elseif (-not $isReparse) {
                $rel = $entry.Substring($root.Length).TrimStart([char[]]@('\', '/')).Replace('/', '\')
                $hash = (Get-FileHash -LiteralPath $entry -Algorithm SHA256).Hash
                $map[$rel] = $hash
            }
        }
    }
    return $map
}

function Compare-ProjectSystemOrdinaryFileManifest {
    param(
        [Parameter(Mandatory)]$Expected,
        [Parameter(Mandatory)]$Actual
    )
    $expKeys = @($Expected.Keys | Sort-Object)
    $actKeys = @($Actual.Keys | Sort-Object)
    if (($expKeys -join '|') -ne ($actKeys -join '|')) {
        return $false
    }
    foreach ($k in $expKeys) {
        if ([string]$Expected[$k] -ne [string]$Actual[$k]) { return $false }
    }
    return $true
}

function Copy-ProjectSystemTreeContents {
    param(
        [Parameter(Mandatory)][string]$SourceRoot,
        [Parameter(Mandatory)][string]$DestRoot,
        [string[]]$ExcludeNames = @(),
        [switch]$IsBackupCopy
    )
    $src = Get-ProjectSystemUpdateNormalizedPath -Path $SourceRoot
    $dst = Get-ProjectSystemUpdateNormalizedPath -Path $DestRoot
    if (-not (Test-Path -LiteralPath $dst -PathType Container)) {
        New-Item -ItemType Directory -Path $dst -Force | Out-Null
    }
    $exclude = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($n in $ExcludeNames) { [void]$exclude.Add($n) }

    foreach ($child in @(Get-ChildItem -LiteralPath $src -Force -ErrorAction Stop)) {
        if ($exclude.Contains($child.Name)) { continue }
        $destPath = Join-Path $dst $child.Name
        if ($child.PSIsContainer) {
            if (-not (Test-Path -LiteralPath $destPath)) {
                New-Item -ItemType Directory -Path $destPath -Force | Out-Null
            }
            Copy-ProjectSystemTreeContents -SourceRoot $child.FullName -DestRoot $destPath -ExcludeNames @() -IsBackupCopy:$IsBackupCopy
        }
        else {
            Copy-Item -LiteralPath $child.FullName -Destination $destPath -Force -ErrorAction Stop
            if ($IsBackupCopy) {
                $backupHook = Get-Variable -Name ProjectSystemUpdateBackupCopyHook -Scope Global -ErrorAction SilentlyContinue
                if ($null -ne $backupHook -and $null -ne $backupHook.Value) {
                    & $backupHook.Value $child.FullName $destPath
                }
            }
        }
    }
}

function Publish-ProjectSystemStagedTree {
    param(
        [Parameter(Mandatory)][string]$StagingRoot,
        [Parameter(Mandatory)][string]$ProgramRoot
    )
    $stage = Get-ProjectSystemUpdateNormalizedPath -Path $StagingRoot
    $prog = Get-ProjectSystemUpdateNormalizedPath -Path $ProgramRoot

    # Remove program top-level items that will be replaced; then copy staged children into place.
    foreach ($child in @(Get-ChildItem -LiteralPath $stage -Force -ErrorAction Stop)) {
        $dest = Join-Path $prog $child.Name
        if (Test-Path -LiteralPath $dest) {
            Remove-Item -LiteralPath $dest -Recurse -Force -ErrorAction Stop
        }
        if ($child.PSIsContainer) {
            New-Item -ItemType Directory -Path $dest -Force | Out-Null
            Copy-ProjectSystemTreeContents -SourceRoot $child.FullName -DestRoot $dest
        }
        else {
            Copy-Item -LiteralPath $child.FullName -Destination $dest -Force -ErrorAction Stop
        }
    }
}

function Restore-ProjectSystemProgramFromBackup {
    param(
        [Parameter(Mandatory)][string]$BackupProgram,
        [Parameter(Mandatory)][string]$ProgramRoot,
        [Parameter(Mandatory)]$ExpectedManifest
    )
    $prog = Get-ProjectSystemUpdateNormalizedPath -Path $ProgramRoot
    $bak = Get-ProjectSystemUpdateNormalizedPath -Path $BackupProgram

    # Delete anything currently in program not present in expected manifest (or extra dirs).
    if (Test-Path -LiteralPath $prog -PathType Container) {
        foreach ($child in @(Get-ChildItem -LiteralPath $prog -Force -ErrorAction SilentlyContinue)) {
            Remove-Item -LiteralPath $child.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    else {
        New-Item -ItemType Directory -Path $prog -Force | Out-Null
    }

    if (Test-Path -LiteralPath $bak -PathType Container) {
        Copy-ProjectSystemTreeContents -SourceRoot $bak -DestRoot $prog
    }

    $after = Get-ProjectSystemOrdinaryFileManifest -Root $prog
    if (-not (Compare-ProjectSystemOrdinaryFileManifest -Expected $ExpectedManifest -Actual $after)) {
        throw 'Rollback could not restore ProgramRoot ordinary-file manifest exactly.'
    }
}

# --- main ---
$ProgramRoot = Get-ProjectSystemUpdateNormalizedPath -Path $ProgramRoot
$LocalStateRoot = Get-ProjectSystemUpdateNormalizedPath -Path $LocalStateRoot
$BackupRoot = Get-ProjectSystemUpdateNormalizedPath -Path $BackupRoot
$SettingsPath = Join-Path $LocalStateRoot 'settings.json'
$SourceProgramRootNorm = $null
if (-not [string]::IsNullOrWhiteSpace($SourceProgramRoot)) {
    $SourceProgramRootNorm = Get-ProjectSystemUpdateNormalizedPath -Path $SourceProgramRoot
}

$modulePath = Join-Path $ProgramRoot 'ProjectSystem.psm1'
if (-not (Test-Path -LiteralPath $modulePath)) {
    throw "ProgramRoot missing ProjectSystem.psm1: $ProgramRoot"
}
Import-Module $modulePath -Force
$state = Get-ProjectSystemState -SettingsPath $SettingsPath
$projectRoot = $null
if ($null -ne $state -and -not [string]::IsNullOrWhiteSpace([string]$state.ProjectRoot)) {
    $projectRoot = Get-ProjectSystemUpdateNormalizedPath -Path ([string]$state.ProjectRoot)
}

# Refuse overlapping roots before any write.
$paths = [System.Collections.Generic.List[string]]::new()
$labels = [System.Collections.Generic.List[string]]::new()
$paths.Add($ProgramRoot); $labels.Add('ProgramRoot')
$paths.Add($LocalStateRoot); $labels.Add('LocalStateRoot')
$paths.Add($BackupRoot); $labels.Add('BackupRoot')
if ($null -ne $projectRoot) { $paths.Add($projectRoot); $labels.Add('ProjectRoot') }
if ($null -ne $SourceProgramRootNorm) { $paths.Add($SourceProgramRootNorm); $labels.Add('SourceProgramRoot') }
Assert-ProjectSystemUpdateRootsSafe -Paths @($paths.ToArray()) -Labels @($labels.ToArray())

$preManifest = Get-ProjectSystemOrdinaryFileManifest -Root $ProgramRoot
$stamp = (Get-Date).ToString('yyyyMMddHHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
$backupProgram = Join-Path $BackupRoot ("program-" + $stamp)
$backupLocal = Join-Path $BackupRoot ("local-state-" + $stamp)
$stagingRoot = Join-Path $BackupRoot ("staging-" + $stamp)

$rolledBack = $false
$verified = $false
$published = $false
$backupComplete = $false
$createdBackupRoot = $false
try {
    if (-not (Test-Path -LiteralPath $BackupRoot -PathType Container)) {
        New-Item -ItemType Directory -Path $BackupRoot -Force | Out-Null
        $createdBackupRoot = $true
    }

    # Backup current program + local state; only mark complete after manifest proof.
    New-Item -ItemType Directory -Path $backupProgram -Force | Out-Null
    if (Test-Path -LiteralPath $ProgramRoot) {
        Copy-ProjectSystemTreeContents -SourceRoot $ProgramRoot -DestRoot $backupProgram -IsBackupCopy
    }
    $backupManifest = Get-ProjectSystemOrdinaryFileManifest -Root $backupProgram
    if (-not (Compare-ProjectSystemOrdinaryFileManifest -Expected $preManifest -Actual $backupManifest)) {
        throw 'Program backup incomplete: ordinary-file manifest does not match pre-update ProgramRoot.'
    }
    if (Test-Path -LiteralPath $LocalStateRoot) {
        New-Item -ItemType Directory -Path $backupLocal -Force | Out-Null
        Copy-ProjectSystemTreeContents -SourceRoot $LocalStateRoot -DestRoot $backupLocal
    }
    $backupComplete = $true

    if ($null -ne $SourceProgramRootNorm) {
        if (-not (Test-Path -LiteralPath (Join-Path $SourceProgramRootNorm 'ProjectSystem.psm1'))) {
            throw "SourceProgramRoot missing ProjectSystem.psm1: $SourceProgramRootNorm"
        }

        # Stage complete tree first
        New-Item -ItemType Directory -Path $stagingRoot -Force | Out-Null
        Copy-ProjectSystemTreeContents `
            -SourceRoot $SourceProgramRootNorm `
            -DestRoot $stagingRoot `
            -ExcludeNames @('.git', '.scratch', '.worktrees')

        # Validate staged layout: module present, no accidental nested src\src from source root mis-copy
        $stagedModule = Join-Path $stagingRoot 'ProjectSystem.psm1'
        if (-not (Test-Path -LiteralPath $stagedModule -PathType Leaf)) {
            throw "Staged tree missing ProjectSystem.psm1: $stagedModule"
        }
        $nestedSrc = Join-Path (Join-Path $stagingRoot 'src') 'src'
        if (Test-Path -LiteralPath $nestedSrc) {
            throw "Staged tree has nested src\src; refusing publish."
        }

        # Optional content fingerprint: if source has a marker file, it must be in staging
        $sourceMarker = Join-Path $SourceProgramRootNorm 'UPDATE-MARKER.txt'
        if (Test-Path -LiteralPath $sourceMarker -PathType Leaf) {
            $stagedMarker = Join-Path $stagingRoot 'UPDATE-MARKER.txt'
            if (-not (Test-Path -LiteralPath $stagedMarker -PathType Leaf)) {
                throw 'Staged tree missing UPDATE-MARKER.txt present in source.'
            }
            $srcHash = (Get-FileHash -LiteralPath $sourceMarker -Algorithm SHA256).Hash
            $stgHash = (Get-FileHash -LiteralPath $stagedMarker -Algorithm SHA256).Hash
            if ($srcHash -ne $stgHash) {
                throw 'Staged UPDATE-MARKER.txt hash does not match source.'
            }
        }

        Publish-ProjectSystemStagedTree -StagingRoot $stagingRoot -ProgramRoot $ProgramRoot
        $published = $true

        # Success proof: real content from source is live
        if (Test-Path -LiteralPath $sourceMarker -PathType Leaf) {
            $liveMarker = Join-Path $ProgramRoot 'UPDATE-MARKER.txt'
            if (-not (Test-Path -LiteralPath $liveMarker -PathType Leaf)) {
                throw 'Publish failed: UPDATE-MARKER.txt not present under ProgramRoot.'
            }
            $liveHash = (Get-FileHash -LiteralPath $liveMarker -Algorithm SHA256).Hash
            $srcHash2 = (Get-FileHash -LiteralPath $sourceMarker -Algorithm SHA256).Hash
            if ($liveHash -ne $srcHash2) {
                throw 'Publish failed: UPDATE-MARKER.txt hash mismatch under ProgramRoot.'
            }
        }

        # No nested src\src after publish
        if (Test-Path -LiteralPath (Join-Path (Join-Path $ProgramRoot 'src') 'src')) {
            throw 'Publish produced nested ProgramRoot\src\src.'
        }
    }

    Remove-Module ProjectSystem -Force -ErrorAction SilentlyContinue
    Import-Module (Join-Path $ProgramRoot 'ProjectSystem.psm1') -Force
    $stateAfter = Get-ProjectSystemState -SettingsPath $SettingsPath
    if ($null -eq $stateAfter) {
        throw 'Settings state unreadable after update.'
    }
    # Accept Ready/FirstRun/Blocked — not inventing roots; mode just must be a known contract.
    if ([string]::IsNullOrWhiteSpace([string]$stateAfter.Mode)) {
        throw 'Settings mode empty after update.'
    }
    $verified = $true

    # Clean staging after success
    if (Test-Path -LiteralPath $stagingRoot) {
        Remove-Item -LiteralPath $stagingRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    return [pscustomobject][ordered]@{
        Ok              = $true
        BackupPath      = $BackupRoot
        BackupProgram   = $backupProgram
        BackupLocal     = $backupLocal
        Verified        = $verified
        RolledBack      = $false
        SettingsMode    = [string]$stateAfter.Mode
        UserMessage     = '更新完成（仅程序与本机状态；未触碰项目库）。'
        TechnicalDetail = "settingsModeBefore=$($state.Mode); published=$published; backupComplete=$backupComplete"
    }
}
catch {
    $err = $_
    $rolledBack = $false
    try {
        if ($backupComplete) {
            Restore-ProjectSystemProgramFromBackup `
                -BackupProgram $backupProgram `
                -ProgramRoot $ProgramRoot `
                -ExpectedManifest $preManifest
            $rolledBack = $true
        }
        if (-not $backupComplete) {
            if (Test-Path -LiteralPath $backupProgram) {
                Remove-Item -LiteralPath $backupProgram -Recurse -Force -ErrorAction SilentlyContinue
            }
            if (Test-Path -LiteralPath $backupLocal) {
                Remove-Item -LiteralPath $backupLocal -Recurse -Force -ErrorAction SilentlyContinue
            }
            if ($createdBackupRoot -and (Test-Path -LiteralPath $BackupRoot)) {
                $left = @(Get-ChildItem -LiteralPath $BackupRoot -Force -ErrorAction SilentlyContinue)
                if ($left.Count -eq 0) {
                    Remove-Item -LiteralPath $BackupRoot -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }
    catch {
        throw "ROLLBACK-FAILED: update failed and ProgramRoot could not be restored exactly. original=$($err.Exception.Message); rollback=$($_.Exception.Message)"
    }
    finally {
        if (Test-Path -LiteralPath $stagingRoot) {
            Remove-Item -LiteralPath $stagingRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    if ($backupComplete -and $rolledBack) {
        throw "更新失败；已从备份精确恢复程序文件。$($err.Exception.Message)"
    }
    throw "更新失败；ProgramRoot 未改动（备份未完成或写入前拒绝）。$($err.Exception.Message)"
}
