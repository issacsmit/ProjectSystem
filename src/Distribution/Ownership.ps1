#Requires -Version 7.0
Set-StrictMode -Version Latest

function Get-ProjectSystemInstallIdentity {
    param(
        [Parameter(Mandatory)][string]$ProgramRoot,
        [string]$ExpectedVersion = ''
    )
    if ([string]::IsNullOrWhiteSpace($ProgramRoot)) {
        throw 'ProgramRoot is empty.'
    }
    if (-not (Test-Path -LiteralPath $ProgramRoot)) {
        return [pscustomobject][ordered]@{
            Kind     = 'Absent'
            Version  = $null
            Manifest = $null
            Problems = @('ProgramRoot does not exist')
        }
    }
    $item = Get-Item -LiteralPath $ProgramRoot -Force -ErrorAction Stop
    if ($item -isnot [IO.DirectoryInfo]) {
        return [pscustomobject][ordered]@{
            Kind     = 'Unprovable'
            Version  = $null
            Manifest = $null
            Problems = @('ProgramRoot exists and is not a directory')
        }
    }
    if (Test-ProjectSystemDistributionReparse -Path $ProgramRoot) {
        return [pscustomobject][ordered]@{
            Kind     = 'Unprovable'
            Version  = $null
            Manifest = $null
            Problems = @('ProgramRoot is a reparse point')
        }
    }
    $children = @(Get-ChildItem -LiteralPath $ProgramRoot -Force -ErrorAction SilentlyContinue)
    if ($children.Count -eq 0) {
        return [pscustomobject][ordered]@{
            Kind     = 'Unprovable'
            Version  = $null
            Manifest = $null
            Problems = @('ProgramRoot exists but is empty; ownership cannot be proved')
        }
    }
    $verification = Get-ProjectSystemReleaseVerification -Root $ProgramRoot -ExpectedVersion $ExpectedVersion
    if ($verification.Ok) {
        $kind = 'Verified'
        if (-not [string]::IsNullOrWhiteSpace($ExpectedVersion) -and [string]$verification.Manifest.programVersion -ceq $ExpectedVersion) {
            $kind = 'VerifiedSame'
        }
        return [pscustomobject][ordered]@{
            Kind     = $kind
            Version  = [string]$verification.Manifest.programVersion
            Manifest = $verification.Manifest
            Problems = @()
        }
    }
    return [pscustomobject][ordered]@{
        Kind     = 'Unprovable'
        Version  = $null
        Manifest = $verification.Manifest
        Problems = @($verification.Problems)
        DetailKind = $verification.Kind
    }
}

function Compare-ProjectSystemInstallToPayload {
    param(
        [Parameter(Mandatory)]$InstallIdentity,
        [Parameter(Mandatory)]$PayloadVerification
    )
    if ($InstallIdentity.Kind -eq 'Absent') {
        return 'Absent'
    }
    if ($InstallIdentity.Kind -eq 'Unprovable' -or -not $PayloadVerification.Ok) {
        return 'Unprovable'
    }
    $installed = [string]$InstallIdentity.Version
    $payload = [string]$PayloadVerification.Manifest.programVersion
    if ($installed -ceq $payload) {
        return 'VerifiedSame'
    }
    return 'VerifiedDifferent'
}

function Copy-ProjectSystemManifestFiles {
    param(
        [Parameter(Mandatory)][string]$SourceRoot,
        [Parameter(Mandatory)][string]$DestinationRoot,
        [Parameter(Mandatory)]$Manifest
    )
    $source = Get-ProjectSystemDistributionNormalizedPath -Path $SourceRoot
    $dest = Get-ProjectSystemDistributionNormalizedPath -Path $DestinationRoot
    if (-not (Test-Path -LiteralPath $dest -PathType Container)) {
        New-Item -ItemType Directory -Path $dest -Force | Out-Null
    }
    $manifestName = Get-ProjectSystemManifestFileName
    $fromManifest = Join-Path $source $manifestName
    if (-not (Test-Path -LiteralPath $fromManifest -PathType Leaf)) {
        throw "Source is missing $manifestName"
    }
    Copy-Item -LiteralPath $fromManifest -Destination (Join-Path $dest $manifestName) -Force
    $fileMap = Get-ProjectSystemManifestFileMap -Manifest $Manifest
    foreach ($rel in @($fileMap.Keys)) {
        $from = Join-Path $source $rel
        $to = Join-Path $dest $rel
        if (-not (Test-Path -LiteralPath $from -PathType Leaf)) {
            throw "Source is missing payload file: $rel"
        }
        $parent = Split-Path -Parent $to
        if (-not (Test-Path -LiteralPath $parent)) {
            New-Item -ItemType Directory -Path $parent -Force | Out-Null
        }
        Copy-Item -LiteralPath $from -Destination $to -Force
    }
}

function Publish-ProjectSystemPayloadToProgramRoot {
    param(
        [Parameter(Mandatory)][string]$PayloadRoot,
        [Parameter(Mandatory)][string]$ProgramRoot
    )
    $payload = Get-ProjectSystemDistributionNormalizedPath -Path $PayloadRoot
    $program = Get-ProjectSystemDistributionNormalizedPath -Path $ProgramRoot
    $verification = Assert-ProjectSystemReleaseTree -Root $payload
    $stage = New-ProjectSystemSameVolumeStagingDirectory -TargetPath $program
    try {
        Copy-ProjectSystemManifestFiles -SourceRoot $payload -DestinationRoot $stage -Manifest $verification.Manifest
        $null = Assert-ProjectSystemReleaseTree -Root $stage -ExpectedVersion ([string]$verification.Manifest.programVersion)
        if (Test-Path -LiteralPath $program) {
            throw "Refuse to publish: ProgramRoot already exists (empty directories are a conflict). Only a completely missing target may be published."
        }
        # === PROJECTSYSTEM_BEFORE_PROGRAM_MOVE ===
        [IO.Directory]::Move($stage, $program)
        $stage = $null
        $null = Assert-ProjectSystemReleaseTree -Root $program -ExpectedVersion ([string]$verification.Manifest.programVersion)
    }
    finally {
        if (-not [string]::IsNullOrWhiteSpace($stage) -and (Test-Path -LiteralPath $stage)) {
            Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Resolve-ProjectSystemInstallerPublishDecision {
    param(
        [Parameter(Mandatory)][string]$PayloadRoot,
        [Parameter(Mandatory)][string]$ProgramRoot
    )
    $payload = Get-ProjectSystemDistributionNormalizedPath -Path $PayloadRoot
    $program = Get-ProjectSystemDistributionNormalizedPath -Path $ProgramRoot
    if ($payload.Equals($program, [StringComparison]::OrdinalIgnoreCase)) {
        return [pscustomobject][ordered]@{
            Action   = 'ConfigureOnly'
            Reason   = 'PayloadRoot equals ProgramRoot (in-place / injected source tree).'
            Identity = $null
        }
    }
    $payloadVerification = Get-ProjectSystemReleaseVerification -Root $payload
    if (-not $payloadVerification.Ok) {
        throw ("Formal install requires a verified release payload: " + (@($payloadVerification.Problems) -join ' | '))
    }
    $identity = Get-ProjectSystemInstallIdentity -ProgramRoot $program
    $relation = Compare-ProjectSystemInstallToPayload -InstallIdentity $identity -PayloadVerification $payloadVerification
    switch ($relation) {
        'Absent' {
            return [pscustomobject][ordered]@{
                Action   = 'FirstPublish'
                Reason   = 'ProgramRoot does not exist.'
                Identity = $identity
                Payload  = $payloadVerification
            }
        }
        'VerifiedSame' {
            return [pscustomobject][ordered]@{
                Action   = 'RepairSettings'
                Reason   = 'Verified same version; only settings/shortcuts will be repaired.'
                Identity = $identity
                Payload  = $payloadVerification
            }
        }
        'VerifiedDifferent' {
            return [pscustomobject][ordered]@{
                Action   = 'PromptUpdate'
                Reason   = "Verified different version (installed=$($identity.Version), payload=$($payloadVerification.Manifest.programVersion))."
                Identity = $identity
                Payload  = $payloadVerification
            }
        }
        default {
            return [pscustomobject][ordered]@{
                Action   = 'FailClosed'
                Reason   = 'ProgramRoot exists but ownership cannot be proved.'
                Identity = $identity
                Payload  = $payloadVerification
            }
        }
    }
}
