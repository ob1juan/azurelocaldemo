# Migration Demo Deployment & Directory Structure Guide

This document provides a comprehensive overview of the folder and file structure for the `azurelocal` environment, along with a mapping of how the deployment transitions from native Azure infrastructure to the nested Hyper-V virtual machines.

## Repository Folder Structure

The `azurelocal` directory is organized into three primary pillars: Azure Infrastructure, Orchestration Artifacts, and Hyper-V/OS Configurations.

```text
azurelocal/
├── azure/                    # Azure native infrastructure-as-code
│   ├── ARM/                  # ARM Templates (azuredeploy.json)
│   └── bicep/                # Bicep equivalents for Azure deployments
│
├── artifacts/                # Automated scripts, payloads, and wrappers
│   ├── Bootstrap.ps1         # Initial script run by Azure Custom Script Extension
│   ├── ArcServersLogonScript.ps1 # Primary orchestrator for nested VMs
│   ├── DeploymentStatus.ps1  # HTML report generator for deployment progress
│   ├── apim/                 # Azure API Management manifests and configs
│   ├── dsc/                  # Desired State Configuration (DSC) for Hyper-V/VMs
│   ├── iis/                  # IIS and legacy ASP.NET Web Forms payloads
│   ├── postgres/             # Ubuntu Bash scripts (Configure-Postgres.sh)
│   └── monitoring/           # Azure Monitor Workbook templates
│
└── hyper-v/                  # Hyper-V specific automation
    ├── host/                 # Configurations for the Hyper-V parent host
    ├── guests/               # Base layouts for the nested VMs (iis, sql, ubuntu)
    └── powershell/modules/   # Custom Jumpstart PowerShell modules
```

## Deployment Flow Mapping: Azure to Hyper-V Nested VMs

The deployment simulates an on-premises datacenter migrating to Azure. To achieve this, it relies on "nested virtualization," where an Azure VM acts as a Hyper-V host encapsulating multiple smaller VMs. 

Here is the step-by-step mapping of how the deployment flows from the cloud down to the nested on-premises workloads:

### Step 1: Azure Infrastructure Provisioning
1. **Trigger:** The user clicks "Deploy to Azure" and submits the ARM template (`azure/ARM/azuredeploy.json`).
2. **Prerequisites:** A subscription-scoped ARM deployment registers required Azure features before dependent resources are created. The Azure CLI equivalent is available at `azure/scripts/Register-DeploymentPrerequisites.sh` for manual deployments.
3. **Azure Resources:** Azure provisions the base Network (VNet), Bastion, Storage, the core **Client VM** (a Windows Server Azure VM that supports nested virtualization), and a secured Standard Virtual WAN hub.
   - The Azure VNet is connected to the virtual hub; routing intent manages connection association and propagation without explicit route-table configuration.
   - Azure Firewall Standard and private-traffic routing intent inspect traffic between the VNet and the Hyper-V branch.
   - A Virtual WAN VPN gateway and site advertise the Hyper-V `10.10.1.0/24` prefix.
   - A dedicated public IP on the client VM carries symmetric IKEv2/IPsec NAT-T traffic to the nested Ubuntu endpoint; the host subnet NAT Gateway is omitted so outbound packets use that same address.
4. **Bridge to Host:** The ARM template adds a Custom Script Extension to the Client VM, injecting `Bootstrap.ps1` from the `artifacts/` folder to run upon VM creation.

### Step 2: Hyper-V Host Bootstrap 
1. **Execution Context:** Native Azure VM (Client VM).
2. **Action (`Bootstrap.ps1`):** 
   - Downloads the `artifacts/` folder payloads locally to `C:\ArcBox`.
   - Installs the Hyper-V Windows feature on the Client VM.
   - Configures the internal Hyper-V Virtual Switch so nested VMs can route traffic.
   - Restarts the Azure VM to finalize Hyper-V installation and triggers auto-logon.

### Step 3: Nested VM Provisioning & App Configuration
1. **Execution Context:** Client VM (now acting as the Hyper-V Host), running on user logon.
2. **Action (`ArcServersLogonScript.ps1`):**
   - **Infrastructure Provisioning:** Uses `SetupADDS.ps1` and `common.dsc.yml` to spin up Active Directory, and provisions the three nested Hyper-V guests:
     - `migdem-iis` (Windows Server + IIS)
     - `migdem-sql` (Windows Server + SQL Server)
     - `migdem-ubuntu` (Ubuntu Linux)
    - **Private Network Connectivity:** Configures Hyper-V NAT mappings for UDP 500/4500, installs strongSwan on Ubuntu, establishes the IKEv2/IPsec tunnel to Azure Virtual WAN, enables Linux forwarding, and adds the Azure VNet route to the nested Windows workload through Ubuntu (`10.10.1.102`). OpenVPN is installed and enabled for optional lab use but is not the Azure site-to-site protocol.
   - **Application Configuration:**
     - Connects to the **SQL VM** via PowerShell Direct, deploying the AdventureWorks database and the IIS-hosted ASP.NET Framework Web Forms storefront.
     - Connects to the **Ubuntu VM** via SSH, transferring `Configure-Postgres.sh` to install PostgreSQL plus a Java/Tomcat storefront fronted by Apache HTTPD.
    - **Command-line Access:** Bootstrap deploys `C:\ArcBox\Connect-ArcBoxVm.ps1` on the Hyper-V host. It uses the provisioned PowerShell Direct credential for Windows and the host SSH key for Linux:
       - Interactive Windows session: `C:\ArcBox\Connect-ArcBoxVm.ps1 -Target Windows`
       - Interactive Linux session: `C:\ArcBox\Connect-ArcBoxVm.ps1 -Target Linux`
       - Copilot/automation command: `C:\ArcBox\Connect-ArcBoxVm.ps1 -Target Windows -Command 'Get-Website'`
       - Copilot/automation command: `C:\ArcBox\Connect-ArcBoxVm.ps1 -Target Linux -Command 'sudo systemctl status apache2'`
    - **Managed Modernization Targets:** The deployment creates an `AdventureWorks` Azure SQL database and an `adventureworks` Azure Database for PostgreSQL Flexible Server database.
       - Azure SQL defaults to the serverless free offer with auto-pause. Set `useAzureSqlFreeLimit = false` when the subscription already uses its free database; this selects the low-cost Basic DTU tier instead.
       - PostgreSQL uses the burstable `Standard_B1ms` SKU, 32 GB local storage, seven-day local backup retention, and no high availability.
       - On the Hyper-V host, endpoints are available in `$env:azureSqlServerFqdn` and `$env:azurePostgresqlServerFqdn`; database names use the matching `*DatabaseName` variables.
       - Retrieve the shared administrator login with `Get-Secret managedDatabaseAdminUsername -AsPlainText` and its password with `Get-Secret managedDatabaseAdminPassword -AsPlainText`.

### Step 4: Azure Arc Hybrid Onboarding
1. **Execution Context:** Nested Hyper-V VMs.
2. **Action (`installArcAgent*.ps1 / .sh`):**
   - `ArcServersLogonScript.ps1` executes the Arc onboarding scripts inside each target VM.
   - The on-premises nested VMs authenticate using the Service Principal or Managed Identity provided during the ARM template deployment.
   - The VMs project themselves back into the Azure portal as **Azure Arc-enabled servers**, ready for Azure Migrate assessments and centralized Microsoft Defender/Monitor management.

---

### Summary
- **Azure ARM (`azuredeploy.json`)** gets you the Cloud environment and a bare metal "Datacenter" (Client VM).
- **Host Bootstrap (`Bootstrap.ps1`)** turns that bare metal into a Hyper-V Hypervisor.
- **Nested Orchestration (`ArcServersLogonScript.ps1`)** populates your datacenter with active VMs and Legacy Apps.
- **Secured Virtual WAN** connects the private Hyper-V network to the Azure VNet through Ubuntu and Azure Firewall Standard.
- **Arc Scripts** hook those legacy applications back into Azure for hybrid management and migration planning.

See [Azure Virtual WAN and Hyper-V private networking](VWAN_NETWORKING.md) for the full address plan and troubleshooting guidance.