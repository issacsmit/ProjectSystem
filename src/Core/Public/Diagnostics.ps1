function Get-ProjectSystemDiagnosticPreview {
    <#
    .SYNOPSIS
      Build a redacted diagnostic text preview from local state. Never writes.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$LocalStateRoot,
        [switch]$HideProjectNames
    )

    $localRoot = [IO.Path]::GetFullPath($LocalStateRoot)
    $settingsPath = Join-Path $localRoot 'settings.json'
    $state = Get-ProjectSystemState -SettingsPath $settingsPath

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('ProjectSystem diagnostic preview (redacted)')
    $lines.Add("Mode: $($state.Mode)")
    $lines.Add("Ok: $($state.Ok)")
    $lines.Add("SettingsPath: $(Get-ProjectSystemRedactedPath -Path $state.SettingsPath)")
    if (-not [string]::IsNullOrWhiteSpace([string]$state.ProjectRoot)) {
        $lines.Add("ProjectRoot: $(Get-ProjectSystemRedactedPath -Path $state.ProjectRoot)")
    }
    $lines.Add("UserMessage: $($state.UserMessage)")
    $lines.Add("NextStep: $($state.NextStep)")
    foreach ($p in @($state.Problems)) {
        $lines.Add("Problem: $(Get-ProjectSystemRedactedPath -Path ([string]$p))")
    }

    if ($state.Ok -and $state.Mode -eq 'Ready' -and -not $HideProjectNames) {
        try {
            $projects = @(Get-ProjectSystemProjects -SettingsPath $settingsPath -View All)
            $lines.Add("ProjectCount: $($projects.Count)")
            foreach ($proj in $projects) {
                $lines.Add("Project: $($proj.DisplayName) [$($proj.Status)] state=$($proj.IdentityState)")
            }
        }
        catch {
            $lines.Add("ProjectListError: $($_.Exception.Message)")
        }
    }
    elseif ($HideProjectNames) {
        $lines.Add('Project names hidden (-HideProjectNames).')
    }

    $text = ($lines -join [Environment]::NewLine)
    # Hard redaction of profile path fragments.
    $profile = [Environment]::GetFolderPath('UserProfile')
    if (-not [string]::IsNullOrWhiteSpace($profile)) {
        $text = $text.Replace($profile, '<USERPROFILE>')
        $text = $text.Replace($profile.Replace('\', '/'), '<USERPROFILE>')
    }
    $localApp = [Environment]::GetFolderPath('LocalApplicationData')
    if (-not [string]::IsNullOrWhiteSpace($localApp)) {
        $text = $text.Replace($localApp, '<LOCALAPPDATA>')
    }

    return [pscustomobject][ordered]@{
        Text          = $text
        Mode          = [string]$state.Mode
        SettingsPath  = [string]$state.SettingsPath
        HideNames     = [bool]$HideProjectNames
    }
}

function Get-ProjectSystemRedactedPath {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }
    $p = $Path
    $profile = [Environment]::GetFolderPath('UserProfile')
    if (-not [string]::IsNullOrWhiteSpace($profile) -and $p.StartsWith($profile, [StringComparison]::OrdinalIgnoreCase)) {
        $p = '<USERPROFILE>' + $p.Substring($profile.Length)
    }
    $localApp = [Environment]::GetFolderPath('LocalApplicationData')
    if (-not [string]::IsNullOrWhiteSpace($localApp) -and $p.StartsWith($localApp, [StringComparison]::OrdinalIgnoreCase)) {
        $p = '<LOCALAPPDATA>' + $p.Substring($localApp.Length)
    }
    return $p
}
