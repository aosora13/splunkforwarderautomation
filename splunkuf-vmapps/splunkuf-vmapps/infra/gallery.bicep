// Azure Compute Gallery + VM Application definitions for Splunk Universal Forwarder.
// One-time deployment. Versions are published per release by scripts/Publish-SplunkUF.ps1.
//
//   az cloud set --name AzureUSGovernment
//   az deployment group create -g rg-shared-tools -f infra/gallery.bicep -p galleryName=gal_shared_tools

@description('Gallery name (letters, numbers, underscores, periods).')
param galleryName string

param location string = resourceGroup().location

@description('VM Application definition names. Keep these in sync with the scripts.')
param windowsAppName string = 'splunkuf-win'
param linuxAppName string = 'splunkuf-linux'

param tags object = {
  workload: 'splunk-uf'
}

resource gallery 'Microsoft.Compute/galleries@2023-07-03' = {
  name: galleryName
  location: location
  tags: tags
  properties: {
    description: 'Shared VM Applications (agents/tooling)'
  }
}

resource appWindows 'Microsoft.Compute/galleries/applications@2023-07-03' = {
  parent: gallery
  name: windowsAppName
  location: location
  tags: tags
  properties: {
    supportedOSType: 'Windows'
    description: 'Splunk Universal Forwarder (Windows MSI bundle)'
  }
}

resource appLinux 'Microsoft.Compute/galleries/applications@2023-07-03' = {
  parent: gallery
  name: linuxAppName
  location: location
  tags: tags
  properties: {
    supportedOSType: 'Linux'
    description: 'Splunk Universal Forwarder (RPM/DEB bundle)'
  }
}

output galleryId string = gallery.id
output windowsAppId string = appWindows.id
output linuxAppId string = appLinux.id
