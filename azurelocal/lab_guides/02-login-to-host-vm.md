# Lab 02: Login to Host VM

Connect to the Azure evaluation VM through Bastion and verify the actual Azure Local cluster and
its Windows/Linux workloads. The outer VM is only the nested-virtualization underlay.

## Outcomes

- Connect to the Windows host VM without exposing RDP to the public internet.
- Confirm the Azure Local OS node and cloud-deployed cluster are healthy.
- Verify application VMs are inside Azure Local, not beside it on the outer host.

## Prerequisites

- Completed [Lab 01 - Azure Deployment](01-azure-deployment.md).
- The client VM and Bastion show a running or successful state.
- The Windows admin username and password from the lab credential flow.

## Part 1: Connect with Azure Bastion

1. In the Azure portal, open the demo resource group.
2. Open the deployed client/host VM.
3. Select **Connect > Bastion**.

   ![Open the Bastion connection flow for the host VM.](images/20-connectviabastion.png)

4. Select **Bastion** as the connection type.
5. Enter the Windows username and password. Use the generated value from the deployed Key Vault or the lab credential flow; do not use a password copied from source control.

   ![Enter the host VM credentials in Bastion.](images/21-bastioncreds.png)

6. Select **Connect** and wait for the browser-based Windows session to open.

## Part 2: Confirm the host bootstrap

1. On the host desktop, open **Azure Local logs**.
2. Read `DeploymentStatus.json` in `C:\AzureLocal\Logs`. Initialization runs as SYSTEM and does not
   require an interactive session.

   ![Open the deployment status report on the host.](images/22-deploymentstatus.png)

3. Confirm cloud **Validate** and **Deploy** complete for `AzLocal-cl` in East US.
4. Require the final worker state **Succeeded**, then inspect `Health.json`. The gate verifies real
   node/storage/resource-bridge health, guest placement, names, replication, applications, Arc, and VPN.
5. Expect these outer guests: `AzLocal-dc`, `AzLocal-node`, and `AzLocal-am`. The application guests
   `AzLocal-SQL`, `AzLocal-SQL2`, and `AzLocal-pgsql` belong to **AzLocal-node**.

   ![Confirm Hyper-V is available on the host.](images/23-hyper-v.png)

6. If the worker is still running, allow it to continue. Do not repeatedly restart it. The existing
   18:00 Central auto-stop remains enabled and is not extended by deployment.

## Part 3: Validate the host environment

1. On the outer VM, open PowerShell as administrator and run
   `C:\AzureLocal\Scripts\Test-AzureLocalDeployment.ps1`. Every check must pass.
2. Confirm that the host can resolve the nested VM names.
3. Use `C:\AzureLocal\Scripts\Connect-AzureLocalVm.ps1 -Target Node -Command 'Get-VM'` to inspect
   the workload VMs on Azure Local.
4. Open `https://AzLocal-SQL/` and `https://AzLocal-pgsql/` from the outer VM. The lab CA is trusted there.
5. From the host, verify the Ubuntu `azure-vwan` strongSwan connection reports **ESTABLISHED** and that the SQL VM route for `10.16.0.0/16` uses `10.10.1.102` as its next hop.
6. Leave the host session open or record the host VM and resource group names for the Azure Migrate setup.

## Expected environment

The Azure VM hosts management guests and the real Azure Local node. Native clustered application
VMs are individually Arc-enabled as servers; they are not Arc-managed Azure Local VM lifecycle resources.

| VM | Workload |
| --- | --- |
| `AzLocal-node` | Azure Local OS, single-node cluster, CSV, resource bridge |
| `AzLocal-dc` | AD/DNS outside the cluster |
| `AzLocal-SQL` | IIS storefront and SQL primary, hosted on Azure Local |
| `AzLocal-SQL2` | SQL synchronous secondary, hosted on Azure Local |
| `AzLocal-pgsql` | Java/Tomcat, PostgreSQL, Apache, VPN, hosted on Azure Local |
| `AzLocal-am` | Azure Migrate appliance outside the cluster |

Use the provisioned Key Vault password, not the public evaluation images' factory password:

```powershell
C:\AzureLocal\Scripts\Connect-AzureLocalVm.ps1 -Target Windows
C:\AzureLocal\Scripts\Connect-AzureLocalVm.ps1 -Target SQL2 -Command 'Get-Service MSSQLSERVER'
C:\AzureLocal\Scripts\Connect-AzureLocalVm.ps1 -Target Linux -Command 'sudo ipsec status azure-vwan'
```

## Troubleshooting

- **Bastion cannot connect:** Verify the VM is running, the Bastion deployment succeeded, and the correct subscription and directory are selected.
- **Credentials fail:** Retrieve the current generated credential from Key Vault or the lab credential flow. Do not reset the password unless the lab owner directs you to do so.
- **Workload VMs are missing:** Inspect Azure Local, not just the outer host. Workloads start only after cloud cluster deployment succeeds.
- **Initialization failed:** Read `C:\AzureLocal\Logs\Initialize-AzureLocal.log` and the failed Azure
  deployment. Correct the cause before rerunning `C:\AzureLocal\Scripts\Initialize-AzureLocal.ps1`.
  Do not start a second worker while its scheduled task is running.
- **The vWAN tunnel is down:** Confirm Ubuntu owns `10.10.1.102`, the gateway is provisioned,
  and UDP 500/4500 maps from the outer host to Ubuntu. Use the networking guide's diagnostics.

Continue with [Lab 03 - Azure Migrate Setup](03-azure-migrate-setup.md).
