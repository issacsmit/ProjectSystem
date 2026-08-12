# Optional module-scoped override used only by verifier fault injection. Production leaves this $null.
$script:ProjectSystemAboutWriterOverride = $null

function Write-ProjectSystemAbout {
    <#
    .SYNOPSIS
      Write the minimal About This Project.md with three required H1 headings.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectPath
    )

    if ($null -ne $script:ProjectSystemAboutWriterOverride) {
        & $script:ProjectSystemAboutWriterOverride $ProjectPath
        return
    }

    $fullPath = [IO.Path]::GetFullPath($ProjectPath)
    $aboutPath = Join-Path $fullPath 'About This Project.md'
    $content = @(
        '# Why this project exists'
        ''
        '# Idea source'
        ''
        '# First thing to try'
        ''
    ) -join "`n"
    [IO.File]::WriteAllText($aboutPath, $content, [Text.UTF8Encoding]::new($false))

    $readBack = [IO.File]::ReadAllText($aboutPath, [Text.UTF8Encoding]::new($false, $true))
    if ($readBack -notmatch '(?m)^# Why this project exists$') {
        throw 'About This Project.md missing heading: Why this project exists'
    }
    if ($readBack -notmatch '(?m)^# Idea source$') {
        throw 'About This Project.md missing heading: Idea source'
    }
    if ($readBack -notmatch '(?m)^# First thing to try$') {
        throw 'About This Project.md missing heading: First thing to try'
    }
}

function New-ProjectSystemProjectInternal {
    <#
    .SYNOPSIS
      Create a minimal project under 10-Active via same-level staging then atomic rename.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SettingsPath,
        [Parameter(Mandatory)][string]$DisplayName,
        [datetime]$CreatedAt = [datetime]::UtcNow
    )

    $state = Get-ProjectSystemState -SettingsPath $SettingsPath
    if (-not $state.Ok -or $state.Mode -ne 'Ready') {
        throw "ProjectSystem is not Ready: $($state.UserMessage)"
    }

    $layout = Test-ProjectSystemV1Layout -RootPath $state.ProjectRoot
    if (-not $layout.Ok) {
        throw "V1 layout is unsafe: $(@($layout.Problems) -join ' | ')"
    }

    $nameCheck = Test-ProjectSystemDisplayName -Name $DisplayName
    if (-not $nameCheck.Ok) {
        throw "Invalid display name: $($nameCheck.Message)"
    }
    $validatedName = $nameCheck.Name

    $createdUtc = if ($CreatedAt.Kind -eq [DateTimeKind]::Unspecified) {
        [datetime]::SpecifyKind($CreatedAt, [DateTimeKind]::Utc)
    }
    else {
        $CreatedAt.ToUniversalTime()
    }

    $active = Join-Path $state.ProjectRoot '10-Active'
    $activeFull = [IO.Path]::GetFullPath($active)
    $physicalName = '{0:yyyy-MM}-{1}' -f $createdUtc, $validatedName
    $final = Join-Path $activeFull $physicalName
    $finalFull = [IO.Path]::GetFullPath($final)

    # Both must be direct children of Active.
    if ([IO.Path]::GetDirectoryName($finalFull) -ne $activeFull) {
        throw "Final project path is not a direct child of Active: $finalFull"
    }
    if (Test-Path -LiteralPath $finalFull) {
        throw "Project directory already exists and will not be overwritten: $finalFull"
    }

    $stagingName = '.projectsystem-create-' + [guid]::NewGuid().ToString('N')
    $staging = Join-Path $activeFull $stagingName
    if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($staging)) -ne $activeFull) {
        throw "Staging path is not a direct child of Active: $staging"
    }
    if (Test-Path -LiteralPath $staging) {
        throw "Staging path unexpectedly already exists: $staging"
    }

    $projectId = [guid]::NewGuid()
    $createdStaging = $false
    try {
        New-Item -ItemType Directory -Path $staging -Force | Out-Null
        $createdStaging = $true

        $null = Write-ProjectSystemIdentityAtomic `
            -ProjectPath $staging `
            -ProjectId $projectId `
            -DisplayName $validatedName `
            -CreatedAt $createdUtc

        Write-ProjectSystemAbout -ProjectPath $staging

        # Final still must not exist immediately before rename.
        if (Test-Path -LiteralPath $finalFull) {
            throw "Project directory appeared before rename and will not be overwritten: $finalFull"
        }

        [IO.Directory]::Move($staging, $finalFull)
        $createdStaging = $false

        $records = @(Get-ProjectSystemProjects -SettingsPath $SettingsPath -View Active)
        $match = @($records | Where-Object {
                $_.Path.TrimEnd('\', '/').Equals($finalFull.TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)
            })
        if ($match.Count -ne 1) {
            throw "Created project could not be re-read uniquely from the catalog: $finalFull"
        }
        if ($match[0].IdentityState -ne 'Registered' -or -not $match[0].IsMutable) {
            throw "Created project is not a mutable Registered record: $($match[0].IdentityState)"
        }
        return $match[0]
    }
    catch {
        if ($createdStaging -and (Test-Path -LiteralPath $staging)) {
            try {
                $stagingItem = Get-Item -LiteralPath $staging -Force -ErrorAction Stop
                $isOwnedStaging =
                    $stagingItem.Name -eq $stagingName -and
                    [IO.Path]::GetFullPath($stagingItem.Parent.FullName) -eq $activeFull -and
                    ($stagingItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0
                if ($isOwnedStaging) {
                    Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction Stop
                }
            }
            catch {
                # Best-effort cleanup only for proven owned staging; surface original error.
            }
        }
        throw
    }
}
