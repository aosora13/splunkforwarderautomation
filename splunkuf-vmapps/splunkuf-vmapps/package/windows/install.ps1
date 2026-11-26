<#
.SYNOPSIS
  Idempotent Splunk UF install / upgrade / remove. Runs inside the VM Application
  download folder (extracted to .\pkg by the VM App install command).

  Bundle layout (built by Publish-SplunkUF.ps1):
    pkg\install.ps1
    pkg\splunkforwarder-<ver>-x64-release.msi
    pkg\VERSION        -> e.g. 9.3.1
    pkg\config.env     -> DEPLOYMENT_SERVER=ds.contoso.gov:8089

  Exit codes: 0 ok, 1 error, 2 refused downgrade.
#>
[CmdletBinding()]
param(
    [ValidateSet('install', 'remove')]
    [string]$Action = 'install'
)

$ErrorActionPreference = 'Stop'
$here    = $PSScriptRoot
$logDir  = 'C:\ProgramData\SplunkUF-VMApp'
$stamp   = Get-Date -Format 'yyyyMMdd-HHmmss'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
Start-Transcript -Path (Join-Path $logDir "$Action-$stamp.log") | Out-Null

function Get-InstalledUF {
    $keys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    Get-ItemProperty -Path $keys -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -eq 'UniversalForwarder' } |
        Select-Object -First 1
}

function ConvertTo-Ver([string]$v) {
    # "9.3.1.0" / "9.3.1" -> [version]9.3.1
    $parts = ($v -split '[^\d]+' | Where-Object { $_ -ne '' })[0..2]
    [version]($parts -join '.')
}

function Invoke-Msi([string[]]$MsiArgs) {
    Write-Host "msiexec $($MsiArgs -join ' ')"
    $p = Start-Process -FilePath msiexec.exe -ArgumentList $MsiArgs -Wait -PassThru
    if ($p.ExitCode -notin 0, 1641, 3010) { throw "msiexec failed with exit code $($p.ExitCode)" }
    if ($p.ExitCode -in 1641, 3010) { Write-Warning 'msiexec reports a reboot is required.' }
}

function Start-UFService {
    $svc = Get-Service -Name SplunkForwarder -ErrorAction SilentlyContinue
    if (-not $svc) { throw 'SplunkForwarder service not found after install.' }
    if ($svc.StartType -ne 'Automatic') { Set-Service -Name SplunkForwarder -StartupType Automatic }
    if ($svc.Status -ne 'Running') { Start-Service -Name SplunkForwarder }
    Write-Host "SplunkForwarder service: $((Get-Service SplunkForwarder).Status)"
}

try {
    $installed = Get-InstalledUF

    if ($Action -eq 'remove') {
        if (-not $installed) { Write-Host 'UF not installed; nothing to remove.'; exit 0 }
        Invoke-Msi @('/x', $installed.PSChildName, '/quiet', '/norestart', '/L*v', (Join-Path $logDir "msi-remove-$stamp.log"))
        Write-Host 'UF removed.'
        exit 0
    }

    $target = ConvertTo-Ver (Get-Content (Join-Path $here 'VERSION') -Raw).Trim()
    $cfg    = ConvertFrom-StringData (Get-Content (Join-Path $here 'config.env') -Raw)
    $msi    = Get-ChildItem -Path $here -Filter '*.msi' | Select-Object -First 1
    if (-not $msi) { throw "No MSI found in $here" }

    if ($installed) {
        $current = ConvertTo-Ver $installed.DisplayVersion
        Write-Host "Installed UF: $current  Target: $target"
        if ($current -eq $target) { Write-Host 'Already at target version.'; Start-UFService; exit 0 }
        if ($current -gt $target) { Write-Error "Refusing downgrade $current -> $target."; exit 2 }

        # In-place upgrade keeps existing config/outputs/deploymentclient.
        Invoke-Msi @('/i', "`"$($msi.FullName)`"", 'AGREETOLICENSE=Yes', '/quiet', '/norestart',
                     '/L*v', (Join-Path $logDir "msi-upgrade-$stamp.log"))
    }
    else {
        Write-Host "Fresh install of UF $target"
        $msiArgs = @('/i', "`"$($msi.FullName)`"", 'AGREETOLICENSE=Yes', 'GENRANDOMPASSWORD=1',
                     'SERVICESTARTTYPE=auto', 'LAUNCHSPLUNK=1', '/quiet', '/norestart',
                     '/L*v', (Join-Path $logDir "msi-install-$stamp.log"))
        if ($cfg.DEPLOYMENT_SERVER) { $msiArgs += "DEPLOYMENT_SERVER=`"$($cfg.DEPLOYMENT_SERVER)`"" }
        Invoke-Msi $msiArgs
    }

    Start-UFService
    $after = Get-InstalledUF
    Write-Host "UF now at $($after.DisplayVersion)"
    exit 0
}
catch {
    Write-Error $_
    exit 1
}
finally {
    Stop-Transcript | Out-Null
}
