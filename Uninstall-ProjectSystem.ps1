#Requires -Version 7.0
<#
.SYNOPSIS
  Conservative uninstall: remove only verified ProjectSystem desktop shortcuts.
  Program directory and local state remain unless -DeleteLocalState is set.
  Never deletes project libraries.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ProgramRoot,
    [Parameter(Mandatory)][string]$DesktopPath,
    [Parameter(Mandatory)][string]$LocalStateRoot,
    [switch]$DeleteLocalState
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-ProjectSystemNormalizedFullPath {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw 'Path is empty.'
    }
    if ($Path.StartsWith('\\')) {
        throw "UNC paths are refused for uninstall safety: $Path"
    }
    $full = [IO.Path]::GetFullPath($Path).TrimEnd([char[]]@('\', '/'))
    # Volume root like C: or C:\
    $root = [IO.Path]::GetPathRoot($full)
    if (-not [string]::IsNullOrWhiteSpace($root)) {
        $rootNorm = $root.TrimEnd([char[]]@('\', '/'))
        if ($full.Equals($rootNorm, [StringComparison]::OrdinalIgnoreCase) -or
            $full.Equals($root.TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)) {
            # Allow non-root paths only
            if ($full.Length -le $rootNorm.Length) {
                throw "Volume root paths are refused for uninstall safety: $Path"
            }
        }
    }
    return $full
}

function Test-ProjectSystemPathIsReparse {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        return (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)
    }
    catch {
        return $true  # indeterminate → treat as unsafe
    }
}

function Assert-ProjectSystemPathComponentsNoReparse {
    <#
    .SYNOPSIS
      Walk every existing component from volume root to Path (or nearest existing ancestor).
      Refuse UNC, volume-root targets, reparse/junction, unreadable attributes.
    #>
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

    try {
        $full = [IO.Path]::GetFullPath($Path)
    }
    catch {
        throw "Refuse ${Label}: path cannot be normalized ($Path) — $($_.Exception.Message)"
    }

    $fullTrim = $full.TrimEnd([char[]]@('\', '/'))
    $volRoot = [IO.Path]::GetPathRoot($full)
    if ([string]::IsNullOrWhiteSpace($volRoot)) {
        throw "Refuse ${Label}: cannot resolve volume root for $Path"
    }
    $volNorm = $volRoot.TrimEnd([char[]]@('\', '/'))
    if ($fullTrim.Equals($volNorm, [StringComparison]::OrdinalIgnoreCase) -or
        $fullTrim.Equals($volRoot.TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)) {
        if ($fullTrim.Length -le $volNorm.Length) {
            throw "Refuse ${Label}: volume root is not a safe LocalStateRoot ($Path)."
        }
    }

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
        if (-not $exists) {
            continue
        }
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

function Get-ProjectSystemPathRelation {
    <#
    .SYNOPSIS
      Equal | Ancestor (a is ancestor of b) | Descendant (a is descendant of b) | Unrelated | Unsafe
    #>
    param(
        [Parameter(Mandatory)][string]$PathA,
        [Parameter(Mandatory)][string]$PathB
    )
    try {
        $a = Get-ProjectSystemNormalizedFullPath -Path $PathA
        $b = Get-ProjectSystemNormalizedFullPath -Path $PathB
    }
    catch {
        return 'Unsafe'
    }
    if ($a.Equals($b, [StringComparison]::OrdinalIgnoreCase)) {
        return 'Equal'
    }
    $aPrefix = $a + [IO.Path]::DirectorySeparatorChar
    $bPrefix = $b + [IO.Path]::DirectorySeparatorChar
    if ($b.StartsWith($aPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        return 'Ancestor'  # A is ancestor of B
    }
    if ($a.StartsWith($bPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        return 'Descendant'  # A is descendant of B
    }
    return 'Unrelated'
}

function Test-ProjectSystemShortcutPathEqual {
    param(
        [AllowNull()][string]$Actual,
        [AllowNull()][string]$Expected
    )
    if ([string]::IsNullOrWhiteSpace($Actual) -or [string]::IsNullOrWhiteSpace($Expected)) {
        return ([string]::IsNullOrWhiteSpace($Actual) -and [string]::IsNullOrWhiteSpace($Expected))
    }
    try {
        $actualPath = [IO.Path]::GetFullPath($Actual).TrimEnd([char[]]@('\', '/'))
        $expectedPath = [IO.Path]::GetFullPath($Expected).TrimEnd([char[]]@('\', '/'))
        return $actualPath.Equals($expectedPath, [StringComparison]::OrdinalIgnoreCase)
    }
    catch {
        return $false
    }
}

function Get-ProjectSystemInstallerShortcutSpecs {
    param(
        [Parameter(Mandatory)][string]$ProgramRoot,
        [Parameter(Mandatory)][string]$DesktopPath,
        [Parameter(Mandatory)][string]$SettingsPath,
        [AllowNull()][string]$ProjectRoot
    )

    $pwshPath = (Get-Command pwsh.exe -ErrorAction Stop).Source
    $launcher = Join-Path $ProgramRoot 'ProjectLauncher.ps1'
    $specs = [System.Collections.Generic.List[object]]::new()

    $specs.Add([pscustomobject]@{
            Name             = 'ProjectSystem.lnk'
            Path             = Join-Path $DesktopPath 'ProjectSystem.lnk'
            TargetPath       = $pwshPath
            Arguments        = "-NoProfile -WindowStyle Hidden -File `"$launcher`" -SettingsPath `"$SettingsPath`""
            WorkingDirectory = $ProgramRoot
            Description      = '打开 ProjectSystem 项目系统'
        })

    if (-not [string]::IsNullOrWhiteSpace($ProjectRoot)) {
        $activePath = Join-Path $ProjectRoot '10-Active'
        $inboxPath = Join-Path $ProjectRoot '00-Inbox'
        $specs.Add([pscustomobject]@{
                Name             = '正在进行的项目.lnk'
                Path             = Join-Path $DesktopPath '正在进行的项目.lnk'
                TargetPath       = $activePath
                Arguments        = ''
                WorkingDirectory = $activePath
                Description      = '打开正在进行的项目文件夹'
            })
        $specs.Add([pscustomobject]@{
                Name             = '项目收件箱.lnk'
                Path             = Join-Path $DesktopPath '项目收件箱.lnk'
                TargetPath       = $inboxPath
                Arguments        = ''
                WorkingDirectory = $inboxPath
                Description      = '打开项目收件箱'
            })
    }

    return @($specs.ToArray())
}

function Test-ProjectSystemShortcutMatchesSpec {
    param(
        [Parameter(Mandatory)]$Shortcut,
        [Parameter(Mandatory)]$Spec
    )

    $actualArguments = if ($null -eq $Shortcut.Arguments) { '' } else { [string]$Shortcut.Arguments }
    $actualDescription = if ($null -eq $Shortcut.Description) { '' } else { [string]$Shortcut.Description }
    $targetOk = Test-ProjectSystemShortcutPathEqual -Actual ([string]$Shortcut.TargetPath) -Expected ([string]$Spec.TargetPath)
    $argsOk = $actualArguments -ceq [string]$Spec.Arguments
    $workOk = Test-ProjectSystemShortcutPathEqual -Actual ([string]$Shortcut.WorkingDirectory) -Expected ([string]$Spec.WorkingDirectory)
    $descOk = $actualDescription -ceq [string]$Spec.Description
    return ($targetOk -and $argsOk -and $workOk -and $descOk)
}

# --- main ---
$ProgramRoot = Get-ProjectSystemNormalizedFullPath -Path $ProgramRoot
$DesktopPath = Get-ProjectSystemNormalizedFullPath -Path $DesktopPath
$LocalStateRoot = Get-ProjectSystemNormalizedFullPath -Path $LocalStateRoot
$SettingsPath = Join-Path $LocalStateRoot 'settings.json'

$modulePath = Join-Path $ProgramRoot 'ProjectSystem.psm1'
if (Test-Path -LiteralPath $modulePath) {
    Import-Module $modulePath -Force
}

$state = $null
$projectRoot = $null
try {
    $state = Get-ProjectSystemState -SettingsPath $SettingsPath
    if ($null -ne $state -and -not [string]::IsNullOrWhiteSpace([string]$state.ProjectRoot)) {
        $projectRoot = Get-ProjectSystemNormalizedFullPath -Path ([string]$state.ProjectRoot)
    }
}
catch {
    $state = $null
    $projectRoot = $null
}

$shell = New-Object -ComObject WScript.Shell
$removed = [System.Collections.Generic.List[string]]::new()
$skipped = [System.Collections.Generic.List[string]]::new()

$expectedSpecs = @(Get-ProjectSystemInstallerShortcutSpecs `
        -ProgramRoot $ProgramRoot `
        -DesktopPath $DesktopPath `
        -SettingsPath $SettingsPath `
        -ProjectRoot $projectRoot)

# Always consider the three known names; if no project root, only ProjectSystem.lnk can match.
$knownNames = @('ProjectSystem.lnk', '正在进行的项目.lnk', '项目收件箱.lnk')
foreach ($name in $knownNames) {
    $path = Join-Path $DesktopPath $name
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        $skipped.Add("missing:$name")
        continue
    }
    try {
        $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        if ($item -isnot [IO.FileInfo] -or (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
            $skipped.Add("unsafe:$name")
            continue
        }
        $sc = $shell.CreateShortcut($path)
        $spec = @($expectedSpecs | Where-Object { $_.Name -eq $name } | Select-Object -First 1)
        if ($null -eq $spec -or $spec.Count -eq 0) {
            $skipped.Add("foreign:$name")
            continue
        }
        if (Test-ProjectSystemShortcutMatchesSpec -Shortcut $sc -Spec $spec[0]) {
            Remove-Item -LiteralPath $path -Force
            $removed.Add($name)
        }
        else {
            $skipped.Add("foreign:$name")
        }
    }
    catch {
        $skipped.Add("error:${name}:$($_.Exception.Message)")
    }
}

$localDeleted = $false
if ($DeleteLocalState) {
    # Always walk path components before any delete (covers ancestor junctions even when leaf is ordinary).
    Assert-ProjectSystemPathComponentsNoReparse -Path $LocalStateRoot -Label 'LocalStateRoot'
    Assert-ProjectSystemPathComponentsNoReparse -Path $ProgramRoot -Label 'ProgramRoot'

    if (Test-Path -LiteralPath $LocalStateRoot) {
        # Fail closed: refuse reparse / junction LocalStateRoot leaf
        if (Test-ProjectSystemPathIsReparse -Path $LocalStateRoot) {
            throw "Refuse to delete LocalStateRoot that is a reparse point: $LocalStateRoot"
        }

        # Refuse any equal / ancestor / descendant relationship with ProgramRoot
        $relProgram = Get-ProjectSystemPathRelation -PathA $LocalStateRoot -PathB $ProgramRoot
        if ($relProgram -eq 'Unsafe' -or $relProgram -ne 'Unrelated') {
            throw "Refuse to delete LocalStateRoot related to ProgramRoot (relation=$relProgram)."
        }

        # Refuse any equal / ancestor / descendant relationship with ProjectRoot
        if (-not [string]::IsNullOrWhiteSpace($projectRoot)) {
            Assert-ProjectSystemPathComponentsNoReparse -Path $projectRoot -Label 'ProjectRoot'
            $relProject = Get-ProjectSystemPathRelation -PathA $LocalStateRoot -PathB $projectRoot
            if ($relProject -eq 'Unsafe' -or $relProject -ne 'Unrelated') {
                throw "Refuse to delete LocalStateRoot related to ProjectRoot (relation=$relProject)."
            }
            if (Test-ProjectSystemPathIsReparse -Path $projectRoot) {
                throw "Refuse to delete LocalStateRoot while ProjectRoot is a reparse point: $projectRoot"
            }
        }
        else {
            if (Test-Path -LiteralPath $SettingsPath -PathType Leaf) {
                throw 'Refuse to delete LocalStateRoot when ProjectRoot cannot be safely resolved from settings.'
            }
        }

        Remove-Item -LiteralPath $LocalStateRoot -Recurse -Force
        $localDeleted = $true
    }
}

return [pscustomobject][ordered]@{
    Ok                = $true
    RemovedShortcuts  = @($removed.ToArray())
    SkippedShortcuts  = @($skipped.ToArray())
    LocalStateDeleted = $localDeleted
    ProgramRootKept   = $true
    UserMessage       = if ($localDeleted) {
        '已移除已验证的快捷方式，并按请求删除本机状态。程序目录与项目库保留。'
    }
    else {
        '已移除已验证的快捷方式。程序目录与本机状态默认保留；项目库未动。'
    }
}
