# OCI WSFC VIP Failover

One PowerShell script and one Windows Scheduled Task per node move existing OCI secondary IPv4 addresses to the Windows Server Failover Cluster (WSFC) node that owns each online IP resource. The script identifies the local VNIC through OCI IMDSv2, matches WSFC resources by IPv4 address, and authenticates to OCI using Instance Principal. Allowed VNICs and VIPs share one OCI subnet. Each VIP is updated independently with its own ETag.

## Quick start

1. On both nodes, use PowerShell 7.1+ and install the OCI Core module as Administrator. The Windows Failover Clustering tools must already be installed.

   ```powershell
   Install-Module OCI.PSModules.Core -Scope AllUsers
   ```

2. Copy `settings.example.json` to `settings.json` and fill in the region, subnet OCID, allowed VNIC OCIDs, and VIP entries. Use the same file on both nodes. Store the script, settings, and optional event XML in a local directory writable only by Administrators and SYSTEM.
3. Configure OCI IAM as shown below. From the package directory on both nodes, check metadata and install the read-only task.

   ```powershell
   .\Sync-OciVip.ps1 -Mode TestMetadata
   .\Sync-OciVip.ps1 -Mode Install
   ```

4. Verify the two `CHECK` entries in `oci-vip.log` for a two-VIP configuration. Then enable writes during an approved test window and test failover and failback.

   ```powershell
   .\Sync-OciVip.ps1 -Mode Enable
   ```

`Install` creates or updates one read-only task, starts it once as SYSTEM, and leaves it scheduled. `Enable` updates that same task to move IPs. The default script invocation is read-only. Use `-SettingsPath .\settings.tav.json` on every invocation if using a private file directly. To stop automation, disable the configured task on both nodes and let any running invocation finish before moving VIPs manually.

## Settings

| Setting | Purpose | Example |
|---|---|---|
| `region`, `subnetId` | OCI region and subnet for the VIPs | `us-ashburn-1`, subnet OCID |
| `allowedVnicIds` | Approved VNIC OCIDs in that subnet | Two node VNIC OCIDs |
| `vips` | WSFC IPv4 addresses and corresponding OCI secondary Private IP OCIDs | `address` and `privateIpId` per entry |
| `schedule.taskName` | Windows task name | `OCI-WSFC-VIP` |
| `schedule.intervalMinutes` | Periodic interval in whole minutes | `1` |
| `schedule.startupDelaySeconds` | Delay after Windows startup | `30` |
| `schedule.executionTimeoutSeconds` | Limit for a scheduled execution | `90` |
| `schedule.eventQueryFile` | Event Viewer `QueryList` XML path, relative to settings or absolute | `null` |

The script reads VIP and VNIC settings on each run. Rerun `Install` or `Enable` as appropriate after changing the schedule to register the updated task. A run already in progress causes a new local trigger to be skipped. The next trigger rechecks current ownership and assignments.

## Optional WSFC event trigger

1. In a planned test move, find the relevant WSFC role or IP-resource event in Event Viewer on the destination node. Verify the channel, event provider, and event ID in both failover directions.
2. In Event Viewer, open **Create Custom View → XML** and save the query text as `wsfc-event.local.xml`. Include both verified event selectors in the same `QueryList` if the two VIPs belong to separate roles.
3. Set `schedule.eventQueryFile` to that filename and rerun `Install` on both nodes. Use Task Scheduler History to confirm event-triggered runs while the task is in read-only mode. Then rerun `Enable` in the approved window.

The event starts the task. Current WSFC ownership and resource state determine eligibility. The periodic trigger also handles an early or missed event. [Microsoft Event Trigger](https://learn.microsoft.com/en-us/windows/win32/taskschd/eventtrigger-subscription)

## OCI IAM

Create a Dynamic Group in the Default identity domain with this matching rule, substituting the two Compute instance OCIDs.

```text
ANY {instance.id = '<NODE_A_INSTANCE_OCID>', instance.id = '<NODE_B_INSTANCE_OCID>'}
```

If the group is named `WSFC-VIP-Failover`, use the following policy and substitute the relevant compartment OCIDs. Add the VNIC statement for each applicable compartment when the VNICs span compartments.

```text
Allow dynamic-group WSFC-VIP-Failover to use private-ips in compartment id <VIP_COMPARTMENT_OCID> where any {request.permission = 'PRIVATE_IP_READ', request.permission = 'PRIVATE_IP_UPDATE'}
Allow dynamic-group WSFC-VIP-Failover to use vnics in compartment id <VNIC_COMPARTMENT_OCID> where any {request.permission = 'VNIC_ASSIGN', request.permission = 'VNIC_UNASSIGN'}
```

[OCI Instance Principal](https://docs.oracle.com/en-us/iaas/Content/Identity/Tasks/callingservicesfrominstances.htm) · [OCI Networking permissions](https://docs.oracle.com/en-us/iaas/Content/Identity/Reference/corepolicyreference.htm)

## Read-only verification and publication

`-Mode TestMetadata` uses a local IMDSv2 GET on `169.254.169.254` and prints the approved local VNIC. Run it **inside each OCI VM**. It leaves the task and VIPs untouched. `-Mode Check` also reads WSFC and calls OCI `GetPrivateIp` as the VM's Instance Principal. Both modes leave the OCI VIP assignments unchanged. OCI NSGs and security lists do not enforce rules on IPv4 link-local IMDS traffic. [OCI IMDS](https://docs.oracle.com/en-us/iaas/Content/Compute/Tasks/gettingmetadata.htm) · [OCI Security Rules](https://docs.oracle.com/en-us/iaas/Content/Network/Concepts/securityrules.htm)

Run `pwsh -NoProfile -File ./Test-SyncOciVip.ps1` for the local logic tests. The tests load the OCI module and mock VM and OCI traffic. Before publishing, commit the contents of this generic bundle. The sample uses documentation IP addresses and placeholder OCIDs. Put populated settings beside the script for deployment. The `.gitignore` covers `settings.json`, private `settings.*.json`, logs, and `*.local.xml`.
