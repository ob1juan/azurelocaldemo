# Azure Local Evaluation Lab

Deploy a real, single-node Azure Local hyperconverged cluster in an Azure VM for education,
Azure Arc management, and migration exercises.

> This is a virtual evaluation, not a supported production Azure Local deployment. Hyper-V
> remains only as the nested-virtualization underlay required to evaluate Azure Local in Azure.
> The Linux-based Azure Local small-form-factor (SFF) preview does not support these Windows,
> SQL Server, and Azure Local VM workloads; this lab deliberately uses the VM-capable
> single-node deployment instead.

## Getting Started Lab Path

Use the guided lab sequence below to run the full demo from a new subscription through migration and modernization outcomes:

1. [Prerequisites - Trial Entra Tenant and Azure Subscription](azurelocal/lab_guides/00-prerequisites-azure-trial-setup.md)
2. [Lab 01 - Azure Deployment](azurelocal/lab_guides/01-azure-deployment.md)
3. [Lab 02 - Login to Host VM](azurelocal/lab_guides/02-login-to-host-vm.md)
4. [Lab 03 - Azure Migrate Setup](azurelocal/lab_guides/03-azure-migrate-setup.md)
5. [Lab 04 - Migrate SQL Server with Azure Database Migration Service](azurelocal/lab_guides/04-sql-database-migration.md)

Each lab guide is written to be runnable independently, but the best experience is to follow them in order.

## Azure Local Architecture

This repository provisions an Azure Local evaluation environment with Windows and Linux workloads,
**Azure Arc** management, and SQL modernization exercises.

The Azure Migrate appliance is available for optional evaluation only. Azure Local is not listed
as a supported Hyper-V source host in Microsoft's assessment/migration matrices; see
[Lab 03](azurelocal/lab_guides/03-azure-migrate-setup.md) before attempting discovery or replication.
SQL database migration in Lab 04 connects directly to SQL Server and does not require that workflow.

The outer Azure VM is `Standard_E16s_v5` (16 vCPUs, 128 GB RAM), with a 1 TB SSD data disk.
It hosts an AD/DNS VM, an Azure Migrate appliance, and **one actual Azure Local OS node**
with 80 GB static RAM, two teamed uplinks, Secure Boot, vTPM, and four capacity disks.

The node is Arc-registered and deployed through Azure Local's cloud **Validate**, then **Deploy**
operations, including Storage Spaces Direct and the Arc resource bridge. The application VMs run
on this node's cluster shared storage, not beside it on the outer Azure VM:

- **AzLocal-SQL**: IIS/ASP.NET Web Forms, SQL Server, and AdventureWorks.
- **AzLocal-SQL2**: synchronous SQL availability-group secondary.
- **AzLocal-pgsql**: PostgreSQL and Java/Tomcat behind Apache, plus the strongSwan VPN endpoint.

These are native clustered VMs, individually Arc-enabled as servers. They are **not** presented
as Arc-enabled Azure Local VM lifecycle resources. Application database and availability-group
names remain compatible with the existing exercises.

### Architecture Diagram

```mermaid
graph TD
    subgraph Azure Cloud
        Arc[Azure Arc]
        Migrate[Azure Migrate]
        Monitor[Azure Monitor / Log Analytics]
        Defender[Microsoft Defender for Cloud]
        vWAN[Azure Virtual WAN Hub]
        Firewall[Azure Firewall Standard]
        AzureVNet[Azure Local lab VNet]
        LocalControl[Azure Local control plane / resource bridge]
    end

    subgraph Azure evaluation VM
        Underlay[AzLocal-Host]
        DC[AzLocal-dc / AD and DNS]
        Appliance[AzLocal-am / Migrate appliance]
        subgraph Single-node Azure Local cluster
            LocalNode[AzLocal-node / Azure Local OS]
            WinIIS["AzLocal-SQL<br>(IIS / SQL primary)"]
            WinSQL["AzLocal-SQL2<br>(SQL secondary)"]
            Ubuntu["Linux VM<br>(Apache / PostgreSQL)"]
        end
        Underlay --> DC
        Underlay --> Appliance
        Underlay --> LocalNode
        LocalNode --> WinIIS
        LocalNode --> WinSQL
        LocalNode --> Ubuntu
    end

    WinIIS -.-> |Onboarded via Arc| Arc
    WinSQL -.-> |Onboarded via Arc| Arc
    Ubuntu -.-> |Onboarded via Arc| Arc
    Ubuntu ==>|IKEv2 / IPsec S2S| vWAN
    vWAN --> Firewall
    Firewall --> AzureVNet

    Arc -.-> Monitor
    Arc -.-> Defender

    LocalNode -.-> LocalControl
    Migrate -.-> |Optional evaluation discovery| LocalNode
```

The Azure Local lab network (`10.10.1.0/24`) connects to the Azure VNet through IKEv2/IPsec
and Azure Firewall Standard in the secured Virtual WAN hub. See
[Azure Local private networking](azurelocal/VWAN_NETWORKING.md).

## Deploy Azure Local

The wrapper registers the required resource providers, resolves the tenant-specific Azure Local
resource-provider identity, deploys the infrastructure, and waits for **end-to-end** verification:


```powershell
az login
.\azurelocal\azure\scripts\Deploy-AzureLocal.ps1 `
    -Subscription '<subscription-name-or-id>' `
    -ResourceGroupName AzureLocal `
    -Location centralus `
    -AzureLocalRegion eastus `
    -NamingPrefix AzLocal `
    -MigrateProjectName AzureLocal-Test `
    -SqlServerEdition Developer
```

Compute, workload storage, and networking stay in **Central US**. Azure Local registration and its
control-plane resources use **East US**, because Azure Local cluster registration is not available
in Central US. This is separate from the Azure resource group's location.

Use a fresh resource group; existing `MigrationDemo` resources are not migrated, renamed, or deleted.
The default prefix is limited to seven letters/digits, starting with a letter, so all configured
Windows and Linux server names remain **strictly shorter than 15 characters**.

The script checks PIM Owner access and prepares applicable policy exemptions. Run
`Get-Help .\azurelocal\azure\scripts\Deploy-AzureLocal.ps1 -Detailed` for the full list. Boolean
parameters use PowerShell syntax such as `-DeployBastion:$false`. Add `-ValidateOnly` to run ARM
validation without deploying the template resources (resource-group preparation and provider
registration still occur). `-TemplateFile` selects a locally built ARM template.
`-InfrastructureOnly` is an explicit staging/recovery option, **not** a completed lab.
`-NoWait` returns after starting ARM and does not verify Azure Local completion.

For portal deployment, register the required providers first and supply
`hciResourceProviderObjectId`, the **object ID** of the
`Microsoft.AzureStackHCI Resource Provider` enterprise application, not its application ID:

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Fob1juan%2Fazurelocaldemo%2Fmain%2Fazurelocal%2Fazure%2FARM%2Fazuredeploy.json)

Allow several hours. Initialization runs as SYSTEM after restart; interactive sign-in is not required.
ARM success alone is insufficient. On the outer VM, inspect
`C:\AzureLocal\Logs\DeploymentStatus.json` and run
`C:\AzureLocal\Scripts\Test-AzureLocalDeployment.ps1`. The gate requires cloud cluster deployment,
node/storage/resource-bridge health, correct guest placement and hostnames, SQL replication,
HTTP/HTTPS application responses, Arc connectivity/SQL extensions, and the established VPN.

The existing auto-stop schedule remains **18:00 Central Standard Time**. The deployment does not
disable or move it. Start early enough to complete before shutdown; network resources and disks
continue accruing charges after the compute VM stops.

The deployment includes a Standard Virtual WAN hub, VPN gateway, Azure Firewall Standard, and managed
database targets. Delete the lab resource group when finished. Do not run `Remove-AzureLocal.ps1`
while deployment is active; the script rejects that race unless explicitly overridden.

The removal script purges Key Vaults that were soft-deleted from the selected resource group, including
when the resource group itself has already been removed. To purge those leftovers without deleting a
new or partially deployed resource group, run:

```powershell
.\azurelocal\azure\scripts\Remove-AzureLocal.ps1 `
    -PurgeOnly `
    -ResourceGroupName AzureLocal `
    -Subscription '<subscription-name-or-id>'
```

Review the displayed vault inventory before confirming. `-Force` can suppress that confirmation for
intentional automation. Recovery Services deleted vaults cannot be permanently purged on demand by
the Azure CLI and remain subject to their service retention period.

## Demo Usage Summary

At a high level, run the demo as follows:

1. Prepare the Entra tenant, Azure subscription, and budget controls using [Prerequisites - Trial Entra Tenant and Azure Subscription](azurelocal/lab_guides/00-prerequisites-azure-trial-setup.md).
2. Deploy Azure Local using [Lab 01 - Azure Deployment](azurelocal/lab_guides/01-azure-deployment.md).
3. Connect to and validate the nested environment using [Lab 02 - Login to Host VM](azurelocal/lab_guides/02-login-to-host-vm.md).
4. Review the support limitations before the optional [Lab 03 - Azure Migrate Setup](azurelocal/lab_guides/03-azure-migrate-setup.md) evaluation.
5. Migrate the SQL Server database to Azure SQL Database using [Lab 04 - Migrate SQL Server with Azure Database Migration Service](azurelocal/lab_guides/04-sql-database-migration.md).

### Product and support references

- [Azure Local virtual deployment requirements](https://learn.microsoft.com/azure/azure-local/deploy/deployment-virtual)
- [Single-server deployment networking](https://learn.microsoft.com/azure/azure-local/plan/single-server-deployment)
- [Deployment-type workload support, including SFF limitations](https://learn.microsoft.com/azure/azure-local/plan/find-your-deployment-type)
- [Pinned Microsoft LocalBox cluster template](https://github.com/microsoft/azure_arc/blob/7d50a3e0f50800527909a725b3dcda5d1217178f/azure_jumpstart_localbox/artifacts/azlocal.json)
