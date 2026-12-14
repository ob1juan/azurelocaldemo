# Lab 01: Azure Deployment

Deploy the single-node Azure Local evaluation lab, verify the real cluster and applications,
and record the values needed to connect to its Azure evaluation host.

## Outcomes

- Deploy the Azure Local ARM template.
- Provision the Azure client VM, virtual network, Bastion, Key Vault, storage, secured Virtual WAN hub, VPN gateway, and Azure Firewall Standard.
- Confirm Azure Local cloud deployment and end-to-end workload checks, not just ARM completion.

## Prerequisites

- Completed [Prerequisites - Trial Entra Tenant and Azure Subscription](00-prerequisites-azure-trial-setup.md).
- Subscription Owner access, including resource-provider registration and role assignments.
- Central US quota for 16 ESv5 vCPUs and a `Standard_E16s_v5` VM (128 GB RAM), plus 1 TB SSD storage.
- A supported Azure Local registration region: use East US while keeping compute/networking in Central US.
- Access to the `azurelocaldemo` repository and its `azurelocal` path.

## Part 1: Start the deployment

1. Open the Azure portal: https://portal.azure.com.
2. Confirm that the directory and subscription from the prerequisite guide are selected.
3. Open the repository deployment experience or select **Create a resource > Template deployment (deploy using custom templates)**.
4. Select **Build your own template in the editor**, open `azure/ARM/azuredeploy.json`, and select **Save**. Alternatively, use the repository's **Deploy to Azure** button if it is available.

   ![Start the migration demo template deployment.](images/14-template-start.png)

5. Select or create a resource group for the demo.

   Use **AzureLocal**. Leave an existing **MigrationDemo** group untouched.

   ![Select the resource group for the deployment.](images/15-resource-group.png)

6. Complete the template parameters:
   - **Region:** `centralus` for compute, networking, and workload storage.
   - **Azure Local region:** `eastus` for registration/control-plane resources; Central US is not supported for cluster registration.
   - **HCI resource provider object ID:** the tenant-specific enterprise-application object ID, resolved automatically by the CLI wrapper.
   - **Naming prefix:** one to seven alphanumeric characters beginning with a letter; default `AzLocal`. Windows/Linux server names remain under 15 characters.
   - **Migration project name:** `AzureLocal-Test`.
   - **Windows admin username:** use the value required by the lab.
   - **Deploy Bastion:** leave enabled so the host can be accessed without exposing RDP publicly.
   - **Bastion SKU:** use **Basic** unless the lab owner specifies another SKU.
   - **SQL Server edition:** use **Developer** for the demo unless a licensed edition is required.
   - **Virtual hub address prefix:** leave `10.20.0.0/23` unless it overlaps another connected network.
   - **VPN shared key:** the template generates a deployment-specific IPsec key automatically, stores it in Key Vault, and does not expose it as a parameter.
   - **GitHub account, repository, path, and branch:** verify that they point to the source artifacts for this environment.
   - **Auto-shutdown:** keep enabled at `1800`, `Central Standard Time`. It is not suspended during initialization.

   ![Enter the migration demo deployment parameters.](images/16-template-info.png)

7. Select **Review + create**.

   ![Review the deployment configuration.](images/17-validation.png)

8. Resolve any validation errors, review the estimated resources and terms, and select **Create**.

### Command-line alternative

Run the deployment wrapper from the repository root:

```powershell
az login
.\azurelocal\azure\scripts\Deploy-AzureLocal.ps1 `
    -Subscription '<subscription-name-or-id>' `
    -ResourceGroupName AzureLocal `
    -Location centralus `
    -AzureLocalRegion eastus `
    -NamingPrefix AzLocal `
    -MigrateProjectName AzureLocal-Test `
    -DeployBastion:$true `
    -SqlServerEdition Developer
```

The wrapper activates PIM Owner when needed, prepares the resource group, creates applicable policy
exemptions, registers required Azure Local/Arc providers, resolves the resource-provider identity,
and calls `az deployment group create`. It then waits for actual Azure Local/workload verification.
Add `-ValidateOnly` to validate ARM without deploying resources (group/provider preparation still occurs).
To inspect every available option, run:

```powershell
Get-Help .\azurelocal\azure\scripts\Deploy-AzureLocal.ps1 -Detailed
```

The deployment, resource-group creation, and removal scripts all import the shared
[`PimOwnerPreflight.psm1`](../azure/scripts/PimOwnerPreflight.psm1) module. Keep the module beside
the scripts when copying them. New PIM Owner activations retain the eight-hour duration.
At each preflight, an active Owner schedule with less than two hours remaining is extended
to expire two hours from the current UTC time. Permanent assignments and schedules with
at least two hours remaining are unchanged. Extensions honor `-WhatIf` where supported;
Azure PIM policy failures or approval requirements stop the script rather than silently
continuing with expiring access. Expiring group assignments must be extended by their owner.

## Part 2: Monitor deployment

1. Open the resource group and select **Deployments**.
2. Select the active deployment and monitor the operation list.
3. ARM **Succeeded** means the Azure infrastructure and bootstrap extension completed. Initialization
   continues as SYSTEM after restart, without requiring user logon. Allow several hours for AD,
   the real Azure Local node, cloud **Validate** then **Deploy**, the resource bridge, and workloads.

   ![Deployment completed successfully.](images/18-deploymentcomplete.png)

4. Open **Resources** and confirm that the resource group contains the client VM, virtual network, Bastion, Key Vault, storage, Azure Migrate resources, Virtual WAN, virtual hub, VPN gateway, VPN site, and Azure Firewall.

5. Also confirm the `AzLocal-cl` Azure Local cluster, Arc-registered `AzLocal-node`, resource bridge,
   and three Arc-enabled application servers. On the outer host, inspect
   `C:\AzureLocal\Logs\DeploymentStatus.json` and run
   `C:\AzureLocal\Scripts\Test-AzureLocalDeployment.ps1`. Require every check to pass.

`-InfrastructureOnly` is for staging/recovery and intentionally skips cluster initialization.
`-NoWait` does not verify completion. Neither option means the lab is ready.

   ![Review the deployed resources.](images/19-resources.png)

## Part 3: Capture connection values

Record these values in the lab notes:

- Resource group name
- Subscription name and ID
- Deployment region
- Client/host VM name
- Bastion name
- Windows admin username
- Key Vault name
- Azure Migrate project name
- Virtual WAN hub name
- Azure Local VPN site public IP
- Azure Local registration region, node name, and cluster name

Do not copy generated passwords into this guide or commit them to the repository. Retrieve credentials from the deployed Key Vault or the lab-provided credential flow.

## Deployment checks

- ARM and the Azure Local worker both report **Succeeded**.
- The real Azure Local cluster is connected, its single node/storage are healthy, and the resource bridge is running.
- SQL, SQL2, and Linux VMs run on Azure Local cluster shared storage, not on the outer Azure VM.
- Actual Windows/Linux names are under 15 characters.
- SQL AG replication, HTTP/HTTPS applications, Arc/SQL extensions, and the VPN pass live verification.
- The client VM is running.
- Bastion is provisioned and attached to the virtual network.
- The Azure VNet connection, VPN gateway, VPN site, and secured Virtual WAN hub are provisioned.
- Azure Firewall uses the Standard tier and the hub has private-traffic routing intent.
- The client VM has a static public IP for the VPN site, and its subnet has no NAT Gateway association that could change the tunnel's outbound source address.
- The Key Vault and storage resources are available.
- The Azure Migrate project resource exists.
- No unexpected resources were created in another subscription or directory.

## Troubleshooting

- **Validation fails:** Review the parameter values, region availability, provider registration, and subscription quota.
- **Deployment fails:** Open the failed operation in the deployment details and correct the reported resource or permission issue before redeploying.
- **Bastion is unavailable:** Confirm that the Bastion deployment completed and that the selected SKU is supported in the chosen region.
- **Virtual WAN deployment appears slow:** Virtual hub, VPN gateway, and firewall provisioning commonly take significantly longer than basic VNet resources. Wait for their operations to finish before diagnosing the Ubuntu tunnel.
- **Unexpected charges are a concern:** Stop the deployment, review Cost Management, and delete the demo resource group when the lab is complete.

Azure Firewall, the hub, gateway, disks, Bastion, and managed databases continue accruing charges after
the 18:00 Central compute shutdown. This unsupported virtual evaluation is not the Linux-only SFF
preview and must not be used as a production baseline. Review
[Azure Local private networking](../VWAN_NETWORKING.md).

Continue with [Lab 02 - Login to Host VM](02-login-to-host-vm.md).
