# Azure Local Deployment Structure

## Active entry points

| File | Responsibility |
| --- | --- |
| [main.bicep](azure/bicep/main.bicep) | Azure infrastructure and Azure Local bootstrap parameters |
| [azuredeploy.json](azure/ARM/azuredeploy.json) | Generated portal/CLI ARM template |
| [Deploy-AzureLocal.ps1](azure/scripts/Deploy-AzureLocal.ps1) | PIM, resource providers, resource group, ARM, and completion monitoring |
| [Bootstrap-AzureLocal.ps1](artifacts/Bootstrap-AzureLocal.ps1) | Downloads scripts, stores secrets in private Key Vault, installs underlay features, schedules SYSTEM initialization |
| [AzureLocalLab.psm1](artifacts/AzureLocalLab.psm1) | Names, virtual hardware, image integrity, single-node cluster parameters, bounded waits, strict completion gate |
| [Initialize-AzureLocal.ps1](artifacts/Initialize-AzureLocal.ps1) | AD/DNS, Azure Local OS, Arc registration, cloud Validate/Deploy, workloads, final verification |
| [Deploy-AzureLocalWorkloads.ps1](artifacts/Deploy-AzureLocalWorkloads.ps1) | Clustered Windows/Linux VMs, applications, SQL AG, Arc, TLS, VPN, and migration tooling |
| [Test-AzureLocalDeployment.ps1](artifacts/Test-AzureLocalDeployment.ps1) | Live platform and workload acceptance checks |
| [Connect-AzureLocalVm.ps1](artifacts/Connect-AzureLocalVm.ps1) | Authenticated node, Windows, and Linux shells/commands |
| [Remove-AzureLocal.ps1](azure/scripts/Remove-AzureLocal.ps1) | Guarded resource-group cleanup and soft-deleted vault cleanup |

The existing IIS, PostgreSQL, VPN, and SQL availability-group payloads are reused. The previous
standalone orchestration (`Bootstrap.ps1`, `ArcServersLogonScript.ps1`, and the `hyper-v` reference
assets) is retained for compatibility/reference but is **not** the active deployment path.

## Topology and names

The Azure resource group defaults to `AzureLocal`, the project to `AzureLocal-Test`, and the
server prefix to `AzLocal`. The prefix accepts one to seven letters/digits, beginning with a
letter. Every configured Windows/Linux server name is validated to remain under 15 characters.

| Server | Location | Role |
| --- | --- | --- |
| `AzLocal-Host` | Central US Azure VM | 16-vCPU / 128-GB evaluation underlay; 1-TB SSD |
| `AzLocal-dc` | Underlay guest | AD/DNS, 4 GB RAM, `10.10.1.4` |
| `AzLocal-node` | Underlay guest | Actual Azure Local OS, 80 GB static RAM, `10.10.1.10` |
| `AzLocal-cl` | Azure Local | Single-node cluster identity |
| `AzLocal-SQL` | Azure Local CSV | IIS, AdventureWorks, SQL primary, `10.10.1.101` |
| `AzLocal-SQL2` | Azure Local CSV | SQL synchronous secondary, `10.10.1.103` |
| `AzLocal-pgsql` | Azure Local CSV | PostgreSQL, Java/Tomcat, Apache, VPN, `10.10.1.102` |
| `AzLocal-am` | Underlay guest | Azure Migrate appliance, `10.10.1.104` |

Azure Local validates infrastructure-pool addresses by pinging the lab gateway, `10.10.1.1`.
The underlay allows ICMPv4 echo only on its internal lab interface, to that gateway, from
`10.10.1.0/24`; it does not open public inbound ICMP.

The application VMs are native clustered VMs, projected separately as Arc-enabled servers.
They are not represented as Arc-enabled Azure Local VM lifecycle resources. The resource
bridge and Azure Local control plane are nevertheless genuinely deployed and health-checked.

## Deployment sequence

1. The wrapper checks PIM Owner access, prepares the new group, registers the Azure Local/Arc
   providers, and resolves the resource-provider enterprise application's tenant-specific object ID.
2. ARM creates Azure networking, Bastion, the Windows evaluation host, private management Key Vault,
   monitoring, managed database targets, and secured Virtual WAN resources.
3. The extension runs `Bootstrap-AzureLocal.ps1`. It stages scripts in `C:\AzureLocal\Scripts`,
   nonsecret settings in `C:\AzureLocal\Configuration.json`, and logs in `C:\AzureLocal\Logs`.
   Initialization continues as SYSTEM after restart, without requiring interactive logon.
4. The worker downloads Microsoft evaluation images and verifies their SHA256 companions.
   It creates AD/DNS and the real Azure Local node, with Secure Boot, vTPM, nested virtualization,
   two MAC-spoofing/team-capable uplinks, a package disk, and four raw capacity disks.
5. AD artifacts and the deployment account are prepared. The node is Arc-registered in **East US**.
   Cloud deployment follows [Microsoft Azure Arc Jumpstart LocalBox](https://github.com/microsoft/azure_arc/tree/7d50a3e0f50800527909a725b3dcda5d1217178f/azure_jumpstart_localbox):
   run **Validate**, then **Deploy**, against its pinned cluster template. Rather than LocalBox's
   two-node topology, this lab uses Microsoft's [single-server network pattern](https://learn.microsoft.com/azure/azure-local/plan/single-server-deployment):
   one management/compute intent, two teamed adapters, no storage network intent, and no witness.
6. The worker waits for Azure to report the provisioned cluster connected and the resource bridge
   behind its custom location running. Only then does it create the three application VMs on
   cluster shared storage. Existing application/AG payloads run there. Factory image passwords
   are replaced before onboarding. Guest IMDS access is blocked.
7. The worker installs Arc/SQL extensions, TLS certificates and HTTPS remoting, the VPN endpoint,
   the Migrate appliance, and Integration Runtime. Live verification must pass before the status
   becomes `Succeeded`. The initialization startup task is then removed.

## Completion and access

ARM success is only infrastructure completion. The wrapper waits for
`C:\AzureLocal\Logs\DeploymentStatus.json`. `Health.json` contains the live acceptance results;
missing checks, non-boolean checks, and any failed check reject completion.

After the outer VM starts, allow a few minutes for the nested Arc node and resource bridge
to report online. Use the cluster's overall connectivity status to confirm it is connected;
the cluster agent can separately report `ConnectedRecently`.

On the outer host:

```powershell
Get-Content C:\AzureLocal\Logs\DeploymentStatus.json -Raw
C:\AzureLocal\Scripts\Test-AzureLocalDeployment.ps1
C:\AzureLocal\Scripts\Connect-AzureLocalVm.ps1 -Target Node
C:\AzureLocal\Scripts\Connect-AzureLocalVm.ps1 -Target Windows
C:\AzureLocal\Scripts\Connect-AzureLocalVm.ps1 -Target SQL2 -Command 'Get-Service MSSQLSERVER'
C:\AzureLocal\Scripts\Connect-AzureLocalVm.ps1 -Target Linux
```

Windows commands traverse the Azure Local node using PowerShell Direct. The domain deployment
user signs in to the joined node; SQL guests retain their own local administrator login.
Interactive SQL guest shells use certificate-validated HTTPS WinRM. Linux uses SSH. Credentials remain in the private
management Key Vault. Managed modernization endpoints and the administrator username are in the
nonsecret configuration; retrieve `managedDatabaseAdminPassword` through `Get-AzKeyVaultSecret`.

## Boundaries and operational constraints

- Virtual Azure Local deployments are educational evaluations, unsupported by Microsoft Support.
  Production requires validated Azure Local hardware. This is not the Linux SFF preview.
- Compute, workload storage, and networking stay in Central US. Azure Local registration and its
  associated control-plane Key Vault/diagnostic storage use the supported East US region.
- WDAC is disabled for this virtual lab, matching the pinned upstream LocalBox configuration;
  this is not a production security baseline.
- Keep the existing **18:00 Central Standard Time** auto-stop schedule. It is not disabled or
  extended for deployment. Leave enough time for several hours of initialization.
- An infrastructure-only run is a staging/recovery option, not deployment success.
- Existing `MigrationDemo` resources are left untouched. No cleanup is performed on that group.
- VM shutdown does not stop disk, Firewall, Virtual WAN, gateway, Bastion, or managed-database charges.

See [Azure Local private networking](VWAN_NETWORKING.md) and
[Lab 01](lab_guides/01-azure-deployment.md).