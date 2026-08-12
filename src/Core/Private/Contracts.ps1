function New-ProjectSystemState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][bool]$Ok,
        [Parameter(Mandatory)][ValidateSet('Ready', 'FirstRun', 'Blocked')][string]$Mode,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SettingsPath,
        [AllowNull()][object]$ProjectRoot,
        [object[]]$Problems = @(),
        [AllowEmptyString()][string]$UserMessage = '',
        [AllowEmptyString()][string]$NextStep = '',
        [AllowEmptyString()][string]$TechnicalDetail = ''
    )

    if ($Mode -ne 'Ready' -and [string]::IsNullOrWhiteSpace($UserMessage)) {
        throw "State '$Mode' requires a user message."
    }
    if ($Mode -ne 'Ready' -and [string]::IsNullOrWhiteSpace($NextStep)) {
        throw "State '$Mode' requires a next step."
    }

    return [pscustomobject][ordered]@{
        Ok              = $Ok
        Mode            = $Mode
        SettingsPath    = [IO.Path]::GetFullPath($SettingsPath)
        ProjectRoot     = $ProjectRoot
        Problems        = @($Problems)
        UserMessage     = $UserMessage
        NextStep        = $NextStep
        TechnicalDetail = $TechnicalDetail
    }
}
