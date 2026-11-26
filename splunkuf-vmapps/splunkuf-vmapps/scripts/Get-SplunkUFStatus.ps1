<#
.SYNOPSIS
  Report VM Application status for Splunk UF on tagged VMs, optionally waiting
  until every VM reports success (for use as a pipeline gate).

.EXAMPLE
  ./scripts/Get-SplunkUFStatus.ps1 -Version 9.3.1 -TagValue pilot -WaitMinutes 30
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Version,
    [string[]]$Subscriptions,
    [string]$TagName = 'splunkuf',
    [string]$TagValue = 'enabled',
    [string[]]$AppNames = @('splunkuf-win', 'splunkuf-linux'),
    [int]$WaitMinutes = 0
)

$ErrorActionPreference = 'Stop'
function Invoke-Az {
    $out = & az @args
    if ($LASTEXITCODE -ne 0) { throw "az $($args -join ' ') failed ($LASTEXITCODE)" }
    $out
}
if (-not $Subscriptions) { $Subscriptions = @(Invoke-Az account show --query id -o tsv) }

function Get-Report {
    foreach ($sub in $Subscriptions) {
        $vms = Invoke-Az vm list --subscription $sub --query "[?tags.$TagName=='$TagValue'].id" -o json | ConvertFrom-Json
        foreach ($id in $vms) {
            $iv  = Invoke-Az vm get-instance-view --ids $id -o json | ConvertFrom-Json
            $ext = @($iv.instanceView.extensions | Where-Object { $_.name -like '*VMApplicationManager*' -or $_.type -like '*VMApplicationManager*' })
            $assigned = @($iv.applicationProfile.galleryApplications.packageReferenceId |
                Where-Object { $_ } | Where-Object { $p = $_; $AppNames | Where-Object { $p -match "/applications/$_/" } })
            $power = ($iv.instanceView.statuses | Where-Object code -like 'PowerState/*').displayStatus

            $msgs  = @($ext | ForEach-Object { $_.statuses + $_.substatuses } | Where-Object { $_ })
            $state = if ($power -ne 'VM running') { 'NotRunning' }
                     elseif (-not ($assigned | Where-Object { $_ -match "/versions/$([regex]::Escape($Version))$" })) { 'WrongVersion' }
                     elseif ($msgs | Where-Object { $_.level -eq 'Error' -or $_.code -match 'failed|error' }) { 'Failed' }
                     elseif ($msgs | Where-Object { $_.code -match 'succeeded' }) { 'Succeeded' }
                     else { 'Pending' }

            [pscustomobject]@{
                VM       = $iv.name
                Power    = $power
                Assigned = ($assigned | ForEach-Object { ($_ -split '/')[-3] + ':' + ($_ -split '/')[-1] }) -join ', '
                State    = $state
                Detail   = (($msgs | Where-Object { $_.message } | Select-Object -First 1).message -replace '\s+', ' ')
            }
        }
    }
}

$deadline = (Get-Date).AddMinutes($WaitMinutes)
do {
    $report = @(Get-Report)
    $pending = @($report | Where-Object State -eq 'Pending')
    if ($WaitMinutes -le 0 -or $pending.Count -eq 0) { break }
    Write-Host "$($pending.Count) VM(s) pending; rechecking in 60s..."
    Start-Sleep -Seconds 60
} while ((Get-Date) -lt $deadline)

$report | Sort-Object State, VM | Format-Table VM, Power, Assigned, State, Detail -AutoSize -Wrap | Out-String -Width 250

$bad = @($report | Where-Object { $_.State -in 'Failed', 'WrongVersion', 'Pending' })
if ($bad.Count) {
    Write-Warning "$($bad.Count) VM(s) not healthy. Logs on the VM: C:\ProgramData\SplunkUF-VMApp or /var/log/splunkuf-vmapp"
    exit 1
}
