<#
.SYNOPSIS
  Point tagged Azure VMs at a specific Splunk UF VM Application version.
  Picks the Windows or Linux app per VM, keeps any other VM Apps already assigned.

.DESCRIPTION
  Targets VMs with tag <TagName>=<TagValue> (default splunkuf=enabled) in the current
  subscription (or -Subscriptions). Use rings: tag a pilot set splunkuf=pilot first.

  Changing the version on a VM triggers the VM App 'update' command, which runs the
  idempotent installer. Deallocated VMs pick it up on next start.

.EXAMPLE
  ./scripts/Set-SplunkUFVersion.ps1 -Version 9.3.1 -GalleryResourceGroup rg-shared-tools `
    -GallerySubscription <subId> -GalleryName gal_shared_tools -TagValue pilot -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version,
    [Parameter(Mandatory)][string]$GalleryResourceGroup,
    [Parameter(Mandatory)][string]$GalleryName,
    [string]$GallerySubscription,
    [string[]]$Subscriptions,
    [string]$TagName = 'splunkuf',
    [string]$TagValue = 'enabled',
    [string]$WindowsAppName = 'splunkuf-win',
    [string]$LinuxAppName = 'splunkuf-linux',
    [string]$ApiVersion = '2024-07-01'
)

$ErrorActionPreference = 'Stop'

function Invoke-Az {
    $out = & az @args
    if ($LASTEXITCODE -ne 0) { throw "az $($args -join ' ') failed ($LASTEXITCODE)" }
    $out
}

$arm = (Invoke-Az cloud show --query endpoints.resourceManager -o tsv).TrimEnd('/')
if (-not $GallerySubscription) { $GallerySubscription = Invoke-Az account show --query id -o tsv }
if (-not $Subscriptions)       { $Subscriptions = @(Invoke-Az account show --query id -o tsv) }

$galleryId = "/subscriptions/$GallerySubscription/resourceGroups/$GalleryResourceGroup/providers/Microsoft.Compute/galleries/$GalleryName"
$appIds = @{
    Windows = "$galleryId/applications/$WindowsAppName"
    Linux   = "$galleryId/applications/$LinuxAppName"
}

$work = Join-Path ([IO.Path]::GetTempPath()) "splunkuf-assign-$([guid]::NewGuid().ToString('N').Substring(0,8))"
New-Item -ItemType Directory -Path $work -Force | Out-Null
$results = [System.Collections.Generic.List[object]]::new()

foreach ($sub in $Subscriptions) {
    $vms = Invoke-Az vm list --subscription $sub `
        --query "[?tags.$TagName=='$TagValue'].{id:id, name:name, os:storageProfile.osDisk.osType}" -o json |
        ConvertFrom-Json

    foreach ($vm in $vms) {
        $appDefId  = $appIds[$vm.os]
        $versionId = "$appDefId/versions/$Version"

        $uri = "$arm$($vm.id)?api-version=$ApiVersion"
        $current = Invoke-Az rest --method get --uri $uri | ConvertFrom-Json
        $existing = @()
        if ($current.properties.PSObject.Properties['applicationProfile'] -and
            $current.properties.applicationProfile.galleryApplications) {
            $existing = @($current.properties.applicationProfile.galleryApplications)
        }

        $already = $existing | Where-Object { $_.packageReferenceId -ieq $versionId }
        if ($already) {
            $results.Add([pscustomobject]@{ VM = $vm.name; OS = $vm.os; Action = 'NoChange' }); continue
        }

        # Drop any other version of this app, keep unrelated VM Apps untouched.
        $kept = @($existing | Where-Object { -not $_.packageReferenceId.StartsWith("$appDefId/", [StringComparison]::OrdinalIgnoreCase) })
        $apps = $kept + @([ordered]@{
            packageReferenceId              = $versionId
            order                           = 1
            treatFailureAsDeploymentFailure = $false
            enableAutomaticUpgrade          = $false
        })

        if ($PSCmdlet.ShouldProcess($vm.name, "Set $($vm.os) UF app -> $Version")) {
            $bodyFile = Join-Path $work "$($vm.name).json"
            @{ properties = @{ applicationProfile = @{ galleryApplications = $apps } } } |
                ConvertTo-Json -Depth 10 | Set-Content -Path $bodyFile -Encoding utf8NoBOM
            # ARM PATCH returns once accepted; the VM App installs asynchronously.
            Invoke-Az rest --method patch --uri $uri --body "@$bodyFile" --headers 'Content-Type=application/json' | Out-Null
            $results.Add([pscustomobject]@{ VM = $vm.name; OS = $vm.os; Action = "Set $Version" })
        } else {
            $results.Add([pscustomobject]@{ VM = $vm.name; OS = $vm.os; Action = "WhatIf $Version" })
        }
    }
}

Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
$results | Format-Table -AutoSize | Out-String -Width 250
if ($results.Count -eq 0) { Write-Warning "No VMs found with tag $TagName=$TagValue" }
