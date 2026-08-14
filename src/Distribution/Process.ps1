#Requires -Version 7.0
Set-StrictMode -Version Latest

function Start-ProjectSystemPwshProcess {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]]$ArgumentList,
        [switch]$Wait,
        [switch]$NoNewWindow,
        [switch]$RedirectStandardOutput,
        [switch]$RedirectStandardError
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = (Get-Command pwsh.exe -ErrorAction Stop).Source
    $psi.UseShellExecute = $false
    if ($NoNewWindow) {
        $psi.CreateNoWindow = $true
    }
    $psi.RedirectStandardOutput = [bool]$RedirectStandardOutput
    $psi.RedirectStandardError = [bool]$RedirectStandardError
    foreach ($arg in @($ArgumentList)) {
        [void]$psi.ArgumentList.Add([string]$arg)
    }
    $proc = [System.Diagnostics.Process]::Start($psi)
    if ($null -eq $proc) {
        throw 'Failed to start pwsh.'
    }
    if ($Wait) {
        $proc.WaitForExit()
    }
    return $proc
}

function New-ProjectSystemUpdateHandshakePath {
    $temp = [IO.Path]::GetTempPath()
    $name = 'ProjectSystem-handshake-' + [guid]::NewGuid().ToString('N') + '.json'
    return [IO.Path]::GetFullPath((Join-Path $temp $name))
}

function Test-ProjectSystemUpdateHandshakePath {
    param([Parameter(Mandatory)][string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) {
        return $false
    }
    try {
        $full = [IO.Path]::GetFullPath($Path)
        $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/')
        $leaf = Split-Path -Leaf $full
        return $full.StartsWith($temp + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and
            $leaf.StartsWith('ProjectSystem-handshake-', [StringComparison]::OrdinalIgnoreCase) -and
            $leaf.EndsWith('.json', [StringComparison]::OrdinalIgnoreCase)
    }
    catch {
        return $false
    }
}

function Write-ProjectSystemUpdateHandshake {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][bool]$Ok,
        [string]$Phase = '',
        [string]$Detail = ''
    )
    if (-not (Test-ProjectSystemUpdateHandshakePath -Path $Path)) {
        throw "Refuse to write handshake outside owned TEMP: $Path"
    }
    $obj = [pscustomobject][ordered]@{
        ok     = [bool]$Ok
        phase  = [string]$Phase
        detail = [string]$Detail
    }
    $json = $obj | ConvertTo-Json -Compress
    $tmp = $Path + '.tmp'
    [IO.File]::WriteAllText($tmp, $json, [Text.UTF8Encoding]::new($false))
    if (Test-Path -LiteralPath $Path) {
        Remove-Item -LiteralPath $Path -Force
    }
    [IO.File]::Move($tmp, $Path)
}

function Read-ProjectSystemUpdateHandshake {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $null
    }
    return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json)
}
