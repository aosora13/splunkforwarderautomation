<#
.SYNOPSIS
  Build the Windows/Linux UF bundles, upload to staging storage, and publish a new
  VM Application version for each OS in the Compute Gallery.

.EXAMPLE
  ./scripts/Publish-SplunkUF.ps1 -Version 9.3.1 `
    -GalleryResourceGroup rg-shared-tools -GalleryName gal_shared_tools `
    -StorageAccount stsharedtools -Container vmapps `
    -WindowsMsi \\fs01\installers\splunk\splunkforwarder-9.3.1-x64-release.msi `
    -LinuxRpm   \\fs01\installers\splunk\splunkforwarder-9.3.1.x86_64.rpm `
    -DeploymentServer ds.contoso.gov:8089

.NOTES
  Requires: pwsh 7+, az CLI logged in to AzureUSGovernment, tar (built into Win10/Server 2019+).
  Identity needs: Storage Blob Data Contributor on the container (+ "Generate user delegation key"),
  Contributor on the gallery.
  Uses 'az rest' with JSON body files so cmd/PowerShell quoting can't mangle the manage commands.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version,
    [Parameter(Mandatory)][string]$GalleryResourceGroup,
    [Parameter(Mandatory)][string]$GalleryName,
    [Parameter(Mandatory)][string]$StorageAccount,
    [string]$Container = 'vmapps',
    [string]$WindowsMsi,
    [string]$LinuxRpm,
    [string]$LinuxDeb,
    [string]$DeploymentServer = '',
    [string]$WindowsAppName = 'splunkuf-win',
    [string]$LinuxAppName = 'splunkuf-linux',
    [string[]]$TargetRegions = @('usgovvirginia'),
    [int]$ReplicaCount = 1,
    [string]$ApiVersion = '2023-07-03',
    [int]$TimeoutMinutes = 45
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if (-not $WindowsMsi -and -not $LinuxRpm -and -not $LinuxDeb) {
    throw 'Provide at least one of -WindowsMsi, -LinuxRpm, -LinuxDeb.'
}

$repoRoot = Split-Path $PSScriptRoot -Parent
$work     = Join-Path ([IO.Path]::GetTempPath()) "splunkuf-$Version-$([guid]::NewGuid().ToString('N').Substring(0,8))"
New-Item -ItemType Directory -Path $work -Force | Out-Null

function Invoke-Az {
    $out = & az @args
    if ($LASTEXITCODE -ne 0) { throw "az $($args -join ' ') failed ($LASTEXITCODE)" }
    $out
}

$subId = Invoke-Az account show --query id -o tsv
$arm   = (Invoke-Az cloud show --query endpoints.resourceManager -o tsv).TrimEnd('/')
$galleryId = "/subscriptions/$subId/resourceGroups/$GalleryResourceGroup/providers/Microsoft.Compute/galleries/$GalleryName"
$location  = Invoke-Az resource show --ids $galleryId --query location -o tsv

# --- VM App manage commands -------------------------------------------------
# The package is downloaded into a per-version folder, named exactly after the
# application (no extension). Each command renames, extracts to .\pkg, runs installer.
# install and update are the same: the installers are idempotent and version-aware.
function Get-WinCmd([string]$app, [string]$action) {
    "(if exist $app move /y $app $app.zip) & " +
    "powershell -NoProfile -ExecutionPolicy Bypass -Command Expand-Archive -Path .\$app.zip -DestinationPath .\pkg -Force & " +
    "powershell -NoProfile -ExecutionPolicy Bypass -File .\pkg\install.ps1 -Action $action"
}
function Get-LinuxCmd([string]$app, [string]$action) {
    "if [ -f $app ]; then mv -f $app $app.tgz; fi; mkdir -p pkg && tar -xzf $app.tgz -C pkg && bash pkg/install.sh $action"
}

function New-Bundle {
    param([string]$Name, [string]$InstallerSource, [string[]]$Payload, [ValidateSet('zip','tgz')]$Format)
    $stage = Join-Path $work $Name
    New-Item -ItemType Directory -Path $stage -Force | Out-Null
    Copy-Item $InstallerSource -Destination $stage
    foreach ($p in $Payload) {
        if (-not (Test-Path $p)) { throw "Payload not found: $p" }
        Copy-Item $p -Destination $stage
    }
    # LF line endings matter for the Linux side; harmless on Windows.
    [IO.File]::WriteAllText((Join-Path $stage 'VERSION'), "$Version`n")
    [IO.File]::WriteAllText((Join-Path $stage 'config.env'), "DEPLOYMENT_SERVER=$DeploymentServer`n")

    if ($Format -eq 'zip') {
        $out = Join-Path $work "$Name-$Version.zip"
        Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $out -Force
    } else {
        $sh = Join-Path $stage 'install.sh'
        [IO.File]::WriteAllText($sh, ((Get-Content $sh -Raw) -replace "`r`n", "`n"))
        $out = Join-Path $work "$Name-$Version.tgz"
        & tar -czf $out -C $stage .
        if ($LASTEXITCODE -ne 0) { throw 'tar failed' }
    }
    $out
}

function Publish-AppVersion {
    param([string]$AppName, [string]$BundlePath, [string]$InstallCmd, [string]$RemoveCmd)

    $blobName = "$AppName/$Version/$(Split-Path $BundlePath -Leaf)"
    Write-Host "Uploading $blobName"
    Invoke-Az storage blob upload --account-name $StorageAccount --container-name $Container `
        --name $blobName --file $BundlePath --auth-mode login --overwrite true --only-show-errors | Out-Null

    # Short-lived user delegation SAS: only needed while the gallery replicates the package.
    $expiry = (Get-Date).ToUniversalTime().AddHours(4).ToString('yyyy-MM-ddTHH:mmZ')
    $sas = Invoke-Az storage blob generate-sas --account-name $StorageAccount --container-name $Container `
        --name $blobName --permissions r --expiry $expiry --auth-mode login --as-user --full-uri -o tsv

    $body = @{
        location   = $location
        properties = @{
            publishingProfile = @{
                source        = @{ mediaLink = $sas }
                manageActions = @{ install = $InstallCmd; remove = $RemoveCmd; update = $InstallCmd }
                targetRegions = @($TargetRegions | ForEach-Object {
                    @{ name = $_; regionalReplicaCount = $ReplicaCount; storageAccountType = 'Standard_LRS' } })
                excludeFromLatest = $false
            }
            safetyProfile = @{ allowDeletionOfReplicatedLocations = $true }
        }
    }
    $bodyFile = Join-Path $work "$AppName-body.json"
    $body | ConvertTo-Json -Depth 10 | Set-Content -Path $bodyFile -Encoding utf8NoBOM

    $versionId = "$galleryId/applications/$AppName/versions/$Version"
    $uri = "$arm$versionId`?api-version=$ApiVersion"
    Write-Host "Creating VM App version $versionId"
    Invoke-Az rest --method put --uri $uri --body "@$bodyFile" --headers 'Content-Type=application/json' | Out-Null

    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    do {
        Start-Sleep -Seconds 20
        $state = Invoke-Az rest --method get --uri $uri --query properties.provisioningState -o tsv
        Write-Host "  $AppName $Version : $state"
        if ($state -eq 'Failed') { throw "Gallery replication failed for $AppName $Version" }
    } while ($state -ne 'Succeeded' -and (Get-Date) -lt $deadline)
    if ($state -ne 'Succeeded') { throw "Timed out waiting for $AppName $Version" }
    $versionId
}

$published = @{}

if ($WindowsMsi) {
    $bundle = New-Bundle -Name $WindowsAppName -Format zip `
        -InstallerSource (Join-Path $repoRoot 'package/windows/install.ps1') -Payload @($WindowsMsi)
    $published.Windows = Publish-AppVersion -AppName $WindowsAppName -BundlePath $bundle `
        -InstallCmd (Get-WinCmd $WindowsAppName 'install') -RemoveCmd (Get-WinCmd $WindowsAppName 'remove')
}

if ($LinuxRpm -or $LinuxDeb) {
    $payload = @($LinuxRpm, $LinuxDeb) | Where-Object { $_ }
    $bundle = New-Bundle -Name $LinuxAppName -Format tgz `
        -InstallerSource (Join-Path $repoRoot 'package/linux/install.sh') -Payload $payload
    $published.Linux = Publish-AppVersion -AppName $LinuxAppName -BundlePath $bundle `
        -InstallCmd (Get-LinuxCmd $LinuxAppName 'install') -RemoveCmd (Get-LinuxCmd $LinuxAppName 'remove')
}

Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
Write-Host "Published:"; $published.GetEnumerator() | ForEach-Object { Write-Host "  $($_.Key): $($_.Value)" }
