function Get-ProjectSystemTemplateCatalog {
    <#
    .SYNOPSIS
      List templates under _Templates with legacy labels. Non-mutating.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SettingsPath
    )

    return @(Get-ProjectSystemTemplateCatalogInternal -SettingsPath $SettingsPath)
}

function Get-ProjectSystemTemplatePreview {
    <#
    .SYNOPSIS
      Preview additive template application. Zero writes.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SettingsPath,
        [Parameter(Mandatory)][guid]$ProjectId,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$TemplateName
    )

    return Get-ProjectSystemTemplatePreviewInternal `
        -SettingsPath $SettingsPath `
        -ProjectId $ProjectId `
        -TemplateName $TemplateName
}

function Invoke-ProjectSystemTemplate {
    <#
    .SYNOPSIS
      Apply an additive-only template preview. Never overwrites, deletes, moves, or writes undo.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SettingsPath,
        [Parameter(Mandatory)]$Preview,
        [switch]$Confirmed
    )

    return Invoke-ProjectSystemTemplateInternal -SettingsPath $SettingsPath -Preview $Preview -Confirmed:$Confirmed
}
