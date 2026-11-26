# Splunk UF via Azure Compute Gallery VM Applications

Rolls out and upgrades the Splunk Universal Forwarder to Azure VMs (Windows and Linux) through VM Applications. Each release is one pipeline run with one parameter. Arc machines aren't covered yet (VM Apps for Arc is preview).

```
infra/gallery.bicep              gallery + splunkuf-win / splunkuf-linux definitions (one-time)
package/windows/install.ps1      idempotent MSI install/upgrade/remove
package/linux/install.sh         idempotent RPM/DEB install/upgrade/remove (splunkfwd, systemd)
scripts/Publish-SplunkUF.ps1     bundle -> blob -> gallery version (waits for replication)
scripts/Set-SplunkUFVersion.ps1  assign version to tagged VMs (merges with other VM Apps)
scripts/Get-SplunkUFStatus.ps1   status report / pipeline gate
pipelines/azure-pipelines.yml    publish -> pilot -> approval -> all
```

## One-time setup

1. `az cloud set --name AzureUSGovernment`
2. Deploy the gallery:
   `az deployment group create -g rg-shared-tools -f infra/gallery.bicep -p galleryName=gal_shared_tools`
3. Create a staging storage account and container (`vmapps`). The pipeline identity needs **Storage Blob Data Contributor** on it, plus **Contributor** on the gallery RG and on the VM RGs (or a custom role with `Microsoft.Compute/virtualMachines/write` and `galleries/applications/versions/*`).
4. Tag the VMs: `splunkuf=pilot` for a few test boxes and `splunkuf=enabled` for everything else. Moving a VM between rings is just a tag change.
5. In ADO Server, create the `splunkuf-prod` environment with an approval check, then edit the variables at the top of the pipeline.

## Per release

Run the pipeline with `ufVersion=9.x.y` and the paths to the MSI, RPM and/or DEB. Running it by hand looks like this:

```powershell
./scripts/Publish-SplunkUF.ps1 -Version 9.3.1 -GalleryResourceGroup rg-shared-tools -GalleryName gal_shared_tools `
  -StorageAccount stsharedtools -WindowsMsi .\splunkforwarder-9.3.1-x64-release.msi -LinuxRpm .\splunkforwarder-9.3.1.x86_64.rpm `
  -DeploymentServer ds.contoso.gov:8089
./scripts/Set-SplunkUFVersion.ps1 -Version 9.3.1 -GalleryResourceGroup rg-shared-tools -GalleryName gal_shared_tools -TagValue pilot -WhatIf
./scripts/Get-SplunkUFStatus.ps1 -Version 9.3.1 -TagValue pilot -WaitMinutes 30
```

Rollback means pointing the VMs back at the old version. The installers refuse to downgrade (exit 2), so for a real rollback you remove the app from the VM (which runs the remove action) and then assign the old version.

## How the installers behave

- **Same version installed:** they make sure the service is running and exit 0. Re-running is always safe.
- **Older version installed:** they do an in-place upgrade. Existing `outputs.conf` and deployment client config are kept.
- **Fresh install:** Windows uses `GENRANDOMPASSWORD=1` and `DEPLOYMENT_SERVER`. Linux seeds a random admin password and writes the `org_deploymentclient` app, runs a first start as `splunkfwd` (license and migration), then enables systemd boot-start.
- **Logs:** `C:\ProgramData\SplunkUF-VMApp\` on Windows, `/var/log/splunkuf-vmapp/` on Linux. The MSI verbose log is next to the transcript.

## Gotchas

- **Test first.** Run each OS on one pilot VM before tagging the fleet. Pay attention to the Linux upgrade path from your current UF version, and test the first-install path on a clean image.
- **Storage reachability.** The gallery fetches the bundle from staging storage using the SAS, during replication only. If the storage firewall blocks the gallery service, replication fails. VMs download from gallery-managed storage, not from your account.
- **Quoting.** Versions are created through `az rest` with JSON body files on purpose. Passing the `&`-chained cmd commands through `az.cmd` mangles them.
- **Gov API versions.** If a PUT is rejected, try another `-ApiVersion` (gallery `2023-07-03`, VM `2024-07-01`).
- **Deallocated VMs** pick up the new version on their next start, and the status script reports them as `NotRunning`.
- **Line endings.** `.gitattributes` forces LF for `install.sh`, and the publish script also converts it. A CRLF `install.sh` fails with `$'\r': command not found`.
- **`enableAutomaticUpgrade`** is set to false deliberately so every rollout goes through the pipeline rings. If you'd rather VMs follow `latest` automatically, flip it in `Set-SplunkUFVersion.ps1`, after checking how it behaves in Gov.
