function Get-ProjectSystemLegacyTemplateNames {
    return [string[]]@('代码', '写作', '设计', '研究', '学习', '混合')
}

function Get-ProjectSystemTemplateRoot {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$SettingsPath)

    $state = Get-ProjectSystemState -SettingsPath $SettingsPath
    if (-not $state.Ok -or $state.Mode -ne 'Ready') {
        throw "ProjectSystem is not Ready: $($state.UserMessage)"
    }
    $layout = Test-ProjectSystemV1Layout -RootPath $state.ProjectRoot
    if (-not $layout.Ok) {
        throw "V1 layout is unsafe: $(@($layout.Problems) -join ' | ')"
    }
    $templates = Join-Path $state.ProjectRoot '_Templates'
    return [pscustomobject]@{
        State         = $state
        TemplatesRoot = [IO.Path]::GetFullPath($templates)
    }
}

function Get-ProjectSystemTemplateRelativeEntries {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$TemplatePath)

    $root = [IO.Path]::GetFullPath($TemplatePath).TrimEnd('\', '/')
    $dirs = [System.Collections.Generic.List[string]]::new()
    $files = [System.Collections.Generic.List[string]]::new()
    if (-not (Test-Path -LiteralPath $root -PathType Container)) {
        return [pscustomobject]@{ Directories = @(); Files = @() }
    }

    $stack = [System.Collections.Generic.Stack[string]]::new()
    $stack.Push($root)
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        foreach ($entry in @([IO.Directory]::EnumerateFileSystemEntries($dir))) {
            $attr = [IO.File]::GetAttributes($entry)
            if (($attr -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                continue
            }
            $isDir = ($attr -band [IO.FileAttributes]::Directory) -ne 0
            $rel = Get-RelativePathUnderRoot -FullPath $entry -RootPath $root
            $rel = $rel.Replace('/', '\')
            if ($isDir) {
                if (-not [string]::IsNullOrWhiteSpace($rel)) {
                    $dirs.Add($rel)
                }
                $stack.Push($entry)
            }
            else {
                $files.Add($rel)
            }
        }
    }

    return [pscustomobject]@{
        Directories = @($dirs | Sort-Object)
        Files       = @($files | Sort-Object)
    }
}

function Get-ProjectSystemTemplateCatalogInternal {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$SettingsPath)

    $info = Get-ProjectSystemTemplateRoot -SettingsPath $SettingsPath
    $legacy = [System.Collections.Generic.HashSet[string]]::new(
        [string[]](Get-ProjectSystemLegacyTemplateNames),
        [StringComparer]::OrdinalIgnoreCase
    )
    $rows = [System.Collections.Generic.List[object]]::new()
    if (-not (Test-Path -LiteralPath $info.TemplatesRoot -PathType Container)) {
        return @()
    }

    foreach ($dir in @(Get-ChildItem -LiteralPath $info.TemplatesRoot -Force -ErrorAction Stop | Sort-Object Name)) {
        $isDir = ($dir.Attributes -band [IO.FileAttributes]::Directory) -ne 0
        if (-not $isDir) { continue }
        if (($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
        $entries = Get-ProjectSystemTemplateRelativeEntries -TemplatePath $dir.FullName
        $count = @($entries.Directories).Count + @($entries.Files).Count
        $rows.Add([pscustomobject][ordered]@{
                Name      = $dir.Name
                Path      = $dir.FullName
                IsLegacy  = $legacy.Contains($dir.Name)
                IsEnabled = $true
                ItemCount = $count
            })
    }
    return @($rows.ToArray())
}

function Get-ProjectSystemTemplatePreviewInternal {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SettingsPath,
        [Parameter(Mandatory)][guid]$ProjectId,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$TemplateName
    )

    $info = Get-ProjectSystemTemplateRoot -SettingsPath $SettingsPath
    $resolved = Resolve-ProjectSystemCatalogRecordById -SettingsPath $SettingsPath -ProjectId $ProjectId
    if (-not $resolved.Ok) {
        throw $resolved.Message
    }
    $project = $resolved.Record
    if (-not [bool]$project.IsMutable -or [string]$project.IdentityState -ne 'Registered') {
        throw "Template apply requires a mutable Registered project (IdentityState=$($project.IdentityState))."
    }

    $templatePath = Join-Path $info.TemplatesRoot $TemplateName
    $templateFull = [IO.Path]::GetFullPath($templatePath)
    $templatesRootFull = [IO.Path]::GetFullPath($info.TemplatesRoot).TrimEnd('\', '/')
    if (-not $templateFull.StartsWith($templatesRootFull + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and
        -not $templateFull.Equals($templatesRootFull, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Template path escapes _Templates: $templateFull"
    }
    if (-not (Test-Path -LiteralPath $templateFull -PathType Container)) {
        throw "Template not found: $TemplateName"
    }
    $tplItem = Get-Item -LiteralPath $templateFull -Force
    if (($tplItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Template path is a reparse point and cannot be applied: $templateFull"
    }

    $entries = Get-ProjectSystemTemplateRelativeEntries -TemplatePath $templateFull
    $createDirs = [System.Collections.Generic.List[string]]::new()
    $createFiles = [System.Collections.Generic.List[string]]::new()
    $skipped = [System.Collections.Generic.List[string]]::new()
    $projectPath = [IO.Path]::GetFullPath($project.Path)

    foreach ($rel in @($entries.Directories)) {
        $target = Join-Path $projectPath $rel
        if (Test-Path -LiteralPath $target) {
            $skipped.Add($rel)
        }
        else {
            $createDirs.Add($rel)
        }
    }
    foreach ($rel in @($entries.Files)) {
        $target = Join-Path $projectPath $rel
        if (Test-Path -LiteralPath $target) {
            $skipped.Add($rel)
        }
        else {
            $createFiles.Add($rel)
        }
    }

    $warnings = [System.Collections.Generic.List[string]]::new()
    if ([string]$project.Status -eq 'Archive') {
        $warnings.Add('正在修改已归档项目；应用模板不会恢复项目或改变归档状态。')
    }

    $planId = [guid]::NewGuid().ToString('N')
    $contentHash = Get-ProjectSystemContentHashText -Text ((@($createDirs) + @($createFiles) + @($skipped)) -join '|')
    return [pscustomobject][ordered]@{
        PlanId            = $planId
        ProjectId         = $ProjectId.ToString('D').ToLowerInvariant()
        ProjectStatus     = [string]$project.Status
        ProjectPath       = $projectPath
        Warnings          = @($warnings.ToArray())
        TemplateName      = $TemplateName
        TemplatePath      = $templateFull
        CreateDirectories = @($createDirs.ToArray())
        CreateFiles       = @($createFiles.ToArray())
        Skipped           = @($skipped.ToArray())
        ContentHash       = $contentHash
        CanProceed        = $true
    }
}

# Optional verifier TOCTOU seam: runs after staging write, before no-replace publish.
# Production leaves this $null. Must not skip the no-replace gate.
if (-not (Get-Variable -Name ProjectSystemTemplatePrePublishHook -Scope Script -ErrorAction SilentlyContinue)) {
    $script:ProjectSystemTemplatePrePublishHook = $null
}

function Test-ProjectSystemTemplatePathHasReparseComponent {
    <#
    .SYNOPSIS
      Walk components from ProjectRoot to CandidatePath. True if any reparse/unreadable.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [Parameter(Mandatory)][string]$CandidatePath
    )

    try {
        $root = [IO.Path]::GetFullPath($ProjectRoot).TrimEnd([char[]]@('\', '/'))
        $cand = [IO.Path]::GetFullPath($CandidatePath).TrimEnd([char[]]@('\', '/'))
    }
    catch {
        return $true
    }

    $rootPrefix = $root + [IO.Path]::DirectorySeparatorChar
    if (-not ($cand.Equals($root, [StringComparison]::OrdinalIgnoreCase) -or
            $cand.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase))) {
        return $true
    }

    $relative = ''
    if ($cand.Length -gt $root.Length) {
        $relative = $cand.Substring($root.Length).TrimStart([char[]]@('\', '/'))
    }
    $parts = @()
    if (-not [string]::IsNullOrWhiteSpace($relative)) {
        $parts = $relative -split '[\\/]+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    }

    $chain = [System.Collections.Generic.List[string]]::new()
    $chain.Add($root)
    $acc = $root
    foreach ($part in $parts) {
        $acc = Join-Path $acc $part
        $chain.Add($acc)
    }

    foreach ($component in $chain) {
        if (-not (Test-Path -LiteralPath $component)) {
            break
        }
        try {
            $attr = [IO.File]::GetAttributes($component)
        }
        catch {
            return $true
        }
        if (($attr -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            return $true
        }
    }
    return $false
}

function Invoke-ProjectSystemTemplateInternal {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SettingsPath,
        [Parameter(Mandatory)]$Preview,
        [switch]$Confirmed
    )

    if (-not $Confirmed) {
        throw 'Template apply requires -Confirmed. No files were changed.'
    }
    if ($null -eq $Preview -or [string]::IsNullOrWhiteSpace([string]$Preview.PlanId)) {
        throw 'Template preview is missing PlanId.'
    }

    $fresh = Get-ProjectSystemTemplatePreviewInternal `
        -SettingsPath $SettingsPath `
        -ProjectId ([guid]$Preview.ProjectId) `
        -TemplateName ([string]$Preview.TemplateName)

    # Stale plan detection: paths and planned sets must match (PlanId itself is one-shot; compare content).
    if (-not [string]$fresh.ProjectPath.Equals([string]$Preview.ProjectPath, [StringComparison]::OrdinalIgnoreCase)) {
        throw '模板预览已过期或未确认，请重新预览后确认。'
    }
    if ([string]$fresh.ContentHash -ne [string]$Preview.ContentHash) {
        throw '模板预览已过期或未确认，请重新预览后确认。'
    }
    if ([string]$fresh.TemplatePath -ne [string]$Preview.TemplatePath) {
        throw '模板预览已过期或未确认，请重新预览后确认。'
    }

    $projectPath = [IO.Path]::GetFullPath($fresh.ProjectPath)
    $templatePath = [IO.Path]::GetFullPath($fresh.TemplatePath)
    $createdDirs = [System.Collections.Generic.List[string]]::new()
    $createdFiles = [System.Collections.Generic.List[string]]::new()
    $skipped = [System.Collections.Generic.List[string]]::new()

    if (Test-ProjectSystemTemplatePathHasReparseComponent -ProjectRoot $projectPath -CandidatePath $projectPath) {
        throw "Template apply refused: project path has a reparse component: $projectPath"
    }

    # Directory-first additive create; skip existing; never overwrite; never follow junctions out of project.
    foreach ($rel in @($fresh.CreateDirectories)) {
        $target = Join-Path $projectPath $rel
        $targetFull = [IO.Path]::GetFullPath($target)
        Assert-PathUnderParent -FullPath $targetFull -ParentPath $projectPath -What '模板目录' | Out-Null
        if (Test-ProjectSystemTemplatePathHasReparseComponent -ProjectRoot $projectPath -CandidatePath $targetFull) {
            $skipped.Add($rel)
            continue
        }
        if (Test-Path -LiteralPath $targetFull) {
            $skipped.Add($rel)
            continue
        }
        try {
            $null = New-Item -ItemType Directory -Path $targetFull -ErrorAction Stop
            if (Test-ProjectSystemTemplatePathHasReparseComponent -ProjectRoot $projectPath -CandidatePath $targetFull) {
                $skipped.Add($rel)
                continue
            }
            $createdDirs.Add($rel)
        }
        catch {
            if (Test-Path -LiteralPath $targetFull) {
                $skipped.Add($rel)
            }
            else {
                throw
            }
        }
    }

    foreach ($rel in @($fresh.CreateFiles)) {
        $source = Join-Path $templatePath $rel
        $target = Join-Path $projectPath $rel
        $targetFull = [IO.Path]::GetFullPath($target)
        Assert-PathUnderParent -FullPath $targetFull -ParentPath $projectPath -What '模板文件' | Out-Null
        if (Test-ProjectSystemTemplatePathHasReparseComponent -ProjectRoot $projectPath -CandidatePath $targetFull) {
            $skipped.Add($rel)
            continue
        }
        if (Test-Path -LiteralPath $targetFull) {
            $skipped.Add($rel)
            continue
        }

        $parent = Split-Path -Parent $targetFull
        if (Test-ProjectSystemTemplatePathHasReparseComponent -ProjectRoot $projectPath -CandidatePath $parent) {
            $skipped.Add($rel)
            continue
        }
        if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
            try {
                $null = New-Item -ItemType Directory -Path $parent -ErrorAction Stop
            }
            catch {
                if (-not (Test-Path -LiteralPath $parent -PathType Container)) { throw }
            }
        }
        if (Test-ProjectSystemTemplatePathHasReparseComponent -ProjectRoot $projectPath -CandidatePath $parent) {
            $skipped.Add($rel)
            continue
        }

        $stageName = '.projectsystem-tpl-' + [guid]::NewGuid().ToString('N') + '.tmp'
        $stagePath = Join-Path $parent $stageName
        $ownedStage = $false
        try {
            Copy-Item -LiteralPath $source -Destination $stagePath -ErrorAction Stop
            $ownedStage = $true

            if ($null -ne $script:ProjectSystemTemplatePrePublishHook) {
                & $script:ProjectSystemTemplatePrePublishHook $targetFull $source
            }

            if (Test-ProjectSystemTemplatePathHasReparseComponent -ProjectRoot $projectPath -CandidatePath $targetFull) {
                $skipped.Add($rel)
                continue
            }
            if (Test-Path -LiteralPath $targetFull) {
                $skipped.Add($rel)
                continue
            }

            [IO.File]::Move($stagePath, $targetFull)
            $ownedStage = $false
            $createdFiles.Add($rel)
        }
        catch {
            if (Test-Path -LiteralPath $targetFull) {
                if (-not $skipped.Contains($rel)) { $skipped.Add($rel) }
            }
            else {
                throw
            }
        }
        finally {
            if ($ownedStage -and (Test-Path -LiteralPath $stagePath -PathType Leaf)) {
                $stageItem = Get-Item -LiteralPath $stagePath -Force -ErrorAction SilentlyContinue
                if ($null -ne $stageItem -and $stageItem.Name -eq $stageName -and $stageItem.DirectoryName -eq $parent) {
                    if (-not (Test-ProjectSystemTemplatePathHasReparseComponent -ProjectRoot $projectPath -CandidatePath $parent)) {
                        Remove-Item -LiteralPath $stagePath -Force -ErrorAction SilentlyContinue
                    }
                }
            }
        }
    }

    foreach ($rel in @($fresh.Skipped)) {
        if (-not $skipped.Contains($rel)) {
            $skipped.Add($rel)
        }
    }

    # Status/path must remain unchanged.
    $after = Resolve-ProjectSystemCatalogRecordById -SettingsPath $SettingsPath -ProjectId ([guid]$Preview.ProjectId)
    if (-not $after.Ok) {
        throw "Template apply could not re-read project: $($after.Message)"
    }
    if ([string]$after.Record.Status -ne [string]$Preview.ProjectStatus) {
        throw 'Template apply must not change project status.'
    }
    if (-not [IO.Path]::GetFullPath($after.Record.Path).Equals($projectPath, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Template apply must not change project path.'
    }

    return [pscustomobject][ordered]@{
        Ok                 = $true
        PlanId             = [string]$Preview.PlanId
        ProjectId          = [string]$Preview.ProjectId
        CreatedDirectories = @($createdDirs.ToArray())
        CreatedFiles       = @($createdFiles.ToArray())
        Skipped            = @($skipped.ToArray())
        UndoCreated        = $false
        ProjectStatus      = [string]$after.Record.Status
        ProjectPath        = [IO.Path]::GetFullPath($after.Record.Path)
    }
}
