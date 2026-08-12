function Get-ProjectSystemOperationPreview {
    <#
    .SYNOPSIS
      Non-mutating preview for Rename|Archive|Restore. Builds an immutable precondition token.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SettingsPath,
        [Parameter(Mandatory)][guid]$ProjectId,
        [Parameter(Mandatory)][ValidateSet('Rename', 'Archive', 'Restore')][string]$Kind,
        [string]$DisplayName,
        [Nullable[int]]$ArchiveYear = $null
    )

    $params = @{
        SettingsPath = $SettingsPath
        ProjectId    = $ProjectId
        Kind         = $Kind
    }
    if ($PSBoundParameters.ContainsKey('DisplayName')) {
        $params['DisplayName'] = $DisplayName
    }
    if ($PSBoundParameters.ContainsKey('ArchiveYear') -and $null -ne $ArchiveYear) {
        $params['ArchiveYear'] = [int]$ArchiveYear
    }
    return Get-ProjectSystemOperationPreviewInternal @params
}

function Invoke-ProjectSystemOperation {
    <#
    .SYNOPSIS
      Confirm and execute a lifecycle preview through the safe-move transaction.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SettingsPath,
        [Parameter(Mandatory)]$Preview,
        [switch]$Confirmed
    )

    return Invoke-ProjectSystemOperationCore -SettingsPath $SettingsPath -Preview $Preview -Confirmed:$Confirmed
}

function Get-ProjectSystemUndoState {
    <#
    .SYNOPSIS
      Read and validate the latest local undo receipt without mutating anything.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SettingsPath
    )

    return Get-ProjectSystemUndoStateInternal -SettingsPath $SettingsPath
}

function Invoke-ProjectSystemUndo {
    <#
    .SYNOPSIS
      Undo only the latest successful rename/archive/restore when the receipt still validates.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SettingsPath,
        [switch]$Confirmed
    )

    return Invoke-ProjectSystemUndoInternal -SettingsPath $SettingsPath -Confirmed:$Confirmed
}

function Get-ProjectSystemIdentityRepairPreview {
    <#
    .SYNOPSIS
      Non-mutating identity repair preview. Writes nothing.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SettingsPath,
        [Parameter(Mandatory)][guid]$ProjectId,
        [Parameter()]
        [ValidateSet('RecreateIdentity', 'SelectDuplicateOriginal', 'RepairMetadataFromPhysicalName', 'RenamePhysicalFolder')]
        [string]$RepairKind = 'RecreateIdentity'
    )

    return Get-ProjectSystemIdentityRepairPreviewInternal `
        -SettingsPath $SettingsPath `
        -ProjectId $ProjectId `
        -RepairKind $RepairKind
}

function Invoke-ProjectSystemIdentityRepair {
    <#
    .SYNOPSIS
      Confirm and execute an identity repair preview. At most one broken backup is retained.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SettingsPath,
        [Parameter(Mandatory)]$Preview,
        [switch]$Confirmed
    )

    return Invoke-ProjectSystemIdentityRepairInternal -SettingsPath $SettingsPath -Preview $Preview -Confirmed:$Confirmed
}
