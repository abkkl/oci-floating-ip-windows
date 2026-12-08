#Requires -Version 7.1
[CmdletBinding()]
param(
    [ValidateSet('Check', 'TestMetadata', 'Sync', 'Install', 'Enable')][string] $Mode = 'Check',
    [string] $SettingsPath = (Join-Path $PSScriptRoot 'settings.json')
)

$LogPath = Join-Path $PSScriptRoot 'oci-vip.log'

# The inbox FailoverClusters module is queried in Windows PowerShell. Its output is read-only.
$ClusterProbe = @'
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
Import-Module FailoverClusters
[pscustomobject]@{
    Node = $env:COMPUTERNAME
    Resources = @(foreach ($role in (Get-ClusterGroup)) {
        foreach ($ip in ($role | Get-ClusterResource | Where-Object { $_.ResourceType.Name -eq 'IP Address' })) {
            [pscustomobject]@{
                Address = [string](($ip | Get-ClusterParameter -Name Address).Value)
                Role = $role.Name
                Resource = $ip.Name
                RoleOwner = $role.OwnerNode.Name
                IpOwner = $ip.OwnerNode.Name
                State = [string]$ip.State
            }
        }
    })
} | ConvertTo-Json -Depth 4 -Compress
'@

function Read-VipSettings([string] $Path) {
    $settings = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable
    if ($settings.region -notmatch '^[a-z0-9-]+$' -or $settings.subnetId -notmatch '^ocid1\.subnet\.[a-z0-9.-]+$') {
        throw 'Configure a valid OCI region and subnet ID.'
    }
    if ($settings.allowedVnicIds -isnot [array] -or $settings.allowedVnicIds.Count -lt 2 -or
        @($settings.allowedVnicIds | Sort-Object -Unique).Count -ne $settings.allowedVnicIds.Count -or
        @($settings.allowedVnicIds -notmatch '^ocid1\.vnic\.[a-z0-9.-]+$').Count -ne 0) {
        throw 'Configure at least two distinct allowed VNIC IDs.'
    }
    if ($settings.vips -isnot [array] -or $settings.vips.Count -eq 0) {
        throw 'Configure at least one secondary IPv4 address.'
    }
    $addresses = [Collections.Generic.HashSet[string]]::new()
    $ids = [Collections.Generic.HashSet[string]]::new()
    foreach ($vip in $settings.vips) {
        $parsed = $null
        if (-not [ipaddress]::TryParse($vip.address, [ref] $parsed) -or $parsed.AddressFamily -ne 'InterNetwork' -or
            $parsed.ToString() -ne $vip.address -or $vip.privateIpId -notmatch '^ocid1\.privateip\.[a-z0-9.-]+$' -or
            -not $addresses.Add($vip.address) -or -not $ids.Add($vip.privateIpId)) {
            throw 'Configure distinct IPv4 addresses and distinct private IP IDs.'
        }
    }
    $schedule = $settings.schedule
    if ($schedule.taskName -notmatch '^[A-Za-z0-9_-]{1,64}$' -or
        ($schedule.intervalMinutes -isnot [long] -and $schedule.intervalMinutes -isnot [int]) -or
        $schedule.intervalMinutes -lt 1 -or $schedule.intervalMinutes -gt 44640 -or
        ($schedule.startupDelaySeconds -isnot [long] -and $schedule.startupDelaySeconds -isnot [int]) -or
        $schedule.startupDelaySeconds -lt 0 -or
        ($schedule.executionTimeoutSeconds -isnot [long] -and $schedule.executionTimeoutSeconds -isnot [int]) -or
        $schedule.executionTimeoutSeconds -lt 1 -or
        ($null -ne $schedule.eventQueryFile -and $schedule.eventQueryFile -isnot [string])) {
        throw 'Configure a task name, interval (1–44640 minutes), startup delay (0 seconds or more), and execution timeout (1 second or more).'
    }
    return $settings
}

function Write-VipLog([string] $Message) {
    $line = '{0:o} {1}' -f [DateTimeOffset]::Now, $Message
    Add-Content -LiteralPath $LogPath -Value $line -Encoding utf8 -ErrorAction Stop
    Write-Host $line
}

function Get-LocalVnic([string[]] $AllowedVnicIds) {
    $metadata = Invoke-RestMethod -Uri 'http://169.254.169.254/opc/v2/vnics/' `
        -Headers @{ Authorization = 'Bearer Oracle' } -NoProxy -MaximumRedirection 0 -TimeoutSec 5
    $localVnics = @($metadata | Where-Object { $AllowedVnicIds -contains $_.vnicId })
    if ($localVnics.Count -ne 1) {
        throw "Expected exactly one approved VNIC in OCI instance metadata, found $($localVnics.Count)."
    }
    return $localVnics[0].vnicId
}

function Get-ClusterSnapshot {
    $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $command = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($ClusterProbe))
    $output = & $windowsPowerShell -NoLogo -NoProfile -NonInteractive -EncodedCommand $command
    if ($LASTEXITCODE -ne 0) {
        throw "WSFC query failed with exit code $LASTEXITCODE."
    }
    $snapshot = ($output -join "`n") | ConvertFrom-Json
    if (-not $snapshot.Node) { throw 'WSFC query did not return the local Windows node name.' }
    return $snapshot
}

function Get-VipResource($Snapshot, [string] $Address) {
    $resources = @($Snapshot.Resources | Where-Object { $_.Address -eq $Address })
    if ($resources.Count -ne 1) {
        throw "Expected one WSFC IP Address resource for $Address, found $($resources.Count)."
    }
    return $resources[0]
}

function Test-LocalOwner($Snapshot, $Resource) {
    return ($Snapshot.Node -eq $Resource.RoleOwner -and $Snapshot.Node -eq $Resource.IpOwner -and $Resource.State -eq 'Online')
}

function Move-OciVip([string] $PrivateIpId, [string] $VnicId, [string] $ETag, [hashtable] $OciOptions) {
    $details = [Oci.CoreService.Models.UpdatePrivateIpDetails]::new()
    $details.VnicId = $VnicId
    return Update-OCIVirtualNetworkPrivateIp -PrivateIpId $PrivateIpId -UpdatePrivateIpDetails $details `
        -IfMatch $ETag -FullResponse @OciOptions
}

function Invoke-VipCheck($Settings, [switch] $ReadOnly) {
    $localVnic = Get-LocalVnic $Settings.allowedVnicIds
    $snapshot = Get-ClusterSnapshot
    $ociOptions = @{ AuthType = 'InstancePrincipal'; Region = $Settings.region; NoRetry = $true; TimeOutInMillis = 8000 }
    $results = [ordered]@{}
    foreach ($vip in $Settings.vips) {
        $address = $vip.address
        try {
            $resource = Get-VipResource $snapshot $address
            $localOwner = Test-LocalOwner $snapshot $resource
            if (-not $localOwner -and -not $ReadOnly) {
                $results[$address] = 'Ineligible'
                continue
            }

            $ipId = $vip.privateIpId
            $response = Get-OCIVirtualNetworkPrivateIp -PrivateIpId $ipId -FullResponse @ociOptions
            $ip = $response.PrivateIp
            if ($ip.Id -ne $ipId -or $ip.IpAddress -ne $address -or $ip.IsPrimary -ne $false -or
                $ip.SubnetId -ne $Settings.subnetId -or $ip.VnicId -notin $Settings.allowedVnicIds) {
                throw 'The OCI IP does not match the approved secondary IP, subnet and VNIC pair.'
            }

            if ($ReadOnly) {
                Write-VipLog "CHECK $address node=$($snapshot.Node) role=$($resource.Role) resource=$($resource.Resource) owner=$($resource.RoleOwner) state=$($resource.State) current=$($ip.VnicId) local=$localVnic eligible=$localOwner"
                $results[$address] = 'Checked'
                continue
            }
            if ($ip.VnicId -eq $localVnic) {
                $results[$address] = 'AlreadyAssigned'
                continue
            }
            if (-not $response.ETag) { throw 'The OCI response has no ETag.' }

            $latest = Get-ClusterSnapshot
            $currentResource = Get-VipResource $latest $address
            if (-not (Test-LocalOwner $latest $currentResource) -or
                $currentResource.Role -ne $resource.Role -or $currentResource.Resource -ne $resource.Resource) {
                Write-VipLog "DEFER $address WSFC ownership changed."
                $results[$address] = 'OwnerChanged'
                continue
            }
            $updated = Move-OciVip $ipId $localVnic $response.ETag $ociOptions
            if ($updated.PrivateIp.VnicId -ne $localVnic) { throw 'OCI did not confirm assignment to the local VNIC.' }
            Write-VipLog "MOVED $address from=$($ip.VnicId) to=$localVnic request=$($updated.OpcRequestId)"
            $results[$address] = 'Moved'
        } catch {
            Write-VipLog "ERROR ${address} $($_.Exception.Message)"
            $results[$address] = 'Failed'
        }
    }
    return $results
}

function New-VipTaskXml([string] $ActionMode, [string] $Executable, [string] $ScriptFile,
                        [string] $ConfigFile, $Schedule, [string] $EventQuery) {
    $command = [Security.SecurityElement]::Escape($Executable)
    $arguments = [Security.SecurityElement]::Escape("-NoLogo -NoProfile -NonInteractive -File `"$ScriptFile`" -SettingsPath `"$ConfigFile`" -Mode $ActionMode")
    $start = (Get-Date).AddMinutes(1).ToString('yyyy-MM-ddTHH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
    $interval = [Xml.XmlConvert]::ToString([TimeSpan]::FromMinutes($Schedule.intervalMinutes))
    $startupDelay = [Xml.XmlConvert]::ToString([TimeSpan]::FromSeconds($Schedule.startupDelaySeconds))
    $executionTimeout = [Xml.XmlConvert]::ToString([TimeSpan]::FromSeconds($Schedule.executionTimeoutSeconds))
    $eventTrigger = ''
    if ($EventQuery) {
        if (([xml] $EventQuery).DocumentElement.Name -ne 'QueryList') {
            throw 'The event query must be a Windows Event Viewer QueryList.'
        }
        $subscription = [Security.SecurityElement]::Escape($EventQuery)
        $eventTrigger = "<EventTrigger><Subscription>$subscription</Subscription></EventTrigger>"
    }
    return @"
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <Triggers>
    <BootTrigger><Delay>$startupDelay</Delay></BootTrigger>
    <TimeTrigger><StartBoundary>$start</StartBoundary><Repetition><Interval>$interval</Interval></Repetition></TimeTrigger>
    $eventTrigger
  </Triggers>
  <Principals><Principal id="System"><UserId>S-1-5-18</UserId></Principal></Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <StartWhenAvailable>true</StartWhenAvailable>
    <ExecutionTimeLimit>$executionTimeout</ExecutionTimeLimit>
  </Settings>
  <Actions Context="System"><Exec><Command>$command</Command><Arguments>$arguments</Arguments></Exec></Actions>
</Task>
"@
}

if ($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference = 'Stop'
    $configFile = (Resolve-Path -LiteralPath $SettingsPath).Path
    $settings = Read-VipSettings $configFile
    if ($Mode -eq 'TestMetadata') {
        [pscustomobject]@{ computerName = $env:COMPUTERNAME; vnicId = Get-LocalVnic $settings.allowedVnicIds }
        return
    }
    if ($Mode -in 'Install', 'Enable') {
        $schedule = $settings.schedule
        $taskName = $schedule.taskName
        $eventQuery = if ($schedule.eventQueryFile) {
            $path = [IO.Path]::GetFullPath($schedule.eventQueryFile, (Split-Path -Parent $configFile))
            Get-Content -LiteralPath $path -Raw
        }
        $taskMode = if ($Mode -eq 'Install') { 'Check' } else { 'Sync' }
        $xml = New-VipTaskXml $taskMode (Join-Path $PSHOME 'pwsh.exe') $PSCommandPath $configFile $schedule $eventQuery
        $taskFile = New-TemporaryFile
        try {
            Set-Content -LiteralPath $taskFile.FullName -Value $xml -Encoding unicode
            & schtasks.exe /Create /TN $TaskName /XML $taskFile.FullName /F
            if ($LASTEXITCODE -ne 0) { throw "Task registration failed with exit code $LASTEXITCODE." }
            if ($Mode -eq 'Install') {
                & schtasks.exe /Run /TN $TaskName
                if ($LASTEXITCODE -ne 0) { throw "Could not start the read-only task. Exit code: $LASTEXITCODE." }
            }
        } finally {
            Remove-Item -LiteralPath $taskFile.FullName -Force
        }
    } else {
        try {
            Import-Module OCI.PSModules.Core
            $results = Invoke-VipCheck $settings -ReadOnly:($Mode -eq 'Check')
            exit [int]($results.Values -contains 'Failed')
        } catch {
            Write-VipLog "ERROR $($_.Exception.Message)"
            exit 1
        }
    }
}
