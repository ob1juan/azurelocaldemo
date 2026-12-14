# Azure Virtual WAN and Azure Local private networking

The Azure Local evaluation lab connects application VMs on its real single-node cluster to Azure
through a secured Virtual WAN hub. The outer Azure VM provides only the evaluation underlay,
NAT, and access to management services.

## Address plan

| Network | Prefix | Purpose |
| --- | --- | --- |
| Azure Local lab VNet | `10.16.0.0/16` | Azure host VM, Bastion, and private endpoints |
| Azure Virtual WAN hub | `10.20.0.0/23` | Managed virtual hub infrastructure |
| Azure Local lab network | `10.10.1.0/24` | Cluster, workload VMs, and management guests |
| AD/DNS VM | `10.10.1.4` | `azurelocal.lab`; forwards external queries through the underlay |
| Azure Local node | `10.10.1.10` | Two teamed management/compute uplinks |
| Infrastructure pool | `10.10.1.50`-`10.10.1.79` | Azure Local/Arc infrastructure; outside DHCP |
| SQL primary / secondary | `10.10.1.101` / `10.10.1.103` | Cluster-hosted Windows workloads |
| Ubuntu VPN endpoint | `10.10.1.102` | Cluster-hosted PostgreSQL and strongSwan endpoint |
| Migrate appliance | `10.10.1.104` | Management VM on the underlay |

DHCP uses `.100`-`.199`, with MAC reservations for the application VMs. The single-server Azure
Local configuration has one management/compute Network ATC intent across `Port1` and `Port2`,
no storage network intent, and no cloud witness. Do not copy two-node LocalBox storage-network
settings into this deployment.

The prefixes must not overlap. Change `virtualHubAddressPrefix` at deployment time if `10.20.0.0/23` conflicts with another connected network.

## Traffic flow

1. The Azure Local Windows workloads send `10.16.0.0/16` traffic to `10.10.1.102` through persistent guest routes.
2. Ubuntu forwards the packet into an IKEv2/IPsec tunnel terminated by the Azure Virtual WAN VPN gateway.
3. The outer evaluation VM translates IKE/IPsec NAT-T traffic and exposes UDP 500/4500 through its dedicated public IP.
4. The Virtual WAN hub learns `10.10.1.0/24` from the VPN site and advertises it to the connected Azure VNet.
5. Virtual hub routing intent sends private branch-to-VNet traffic through Azure Firewall Standard. The firewall policy allows only the two configured private prefixes in either direction.

The Azure VNet does not need a user-defined route table for the lab prefix. Routing intent manages
the hub connection's route-table association and propagation. The Azure VM NIC has IP forwarding
enabled for the nested endpoint scenario. Management/bootstrap traffic also uses the underlay NAT.

The host VM's static instance-level public IP is both the configured VPN-site address and the outbound address for IKEv2/IPsec. The host subnet therefore does not use an Azure NAT Gateway. Attaching a subnet NAT Gateway would change the tunnel's outbound source while inbound UDP 500/4500 still targets the VM public IP, causing asymmetric VPN traffic.

## VPN protocol

Azure Virtual WAN site-to-site VPN supports IKEv1/IKEv2 IPsec, not OpenVPN. The Ubuntu VM therefore uses strongSwan with IKEv2, AES-256, SHA-256, DH group 14, and PFS group 14 for the actual site-to-site tunnel.

OpenVPN remains installed for optional exercises; it is not the Virtual WAN site-to-site transport.

## Provisioned Azure resources

- Standard Azure Virtual WAN
- Standard Virtual WAN hub with routing-intent-managed connection associations and propagation
- Azure Firewall Standard in the secured virtual hub
- Firewall policy and bidirectional private-prefix network rules
- Virtual hub private-traffic routing intent
- Virtual WAN VPN gateway
- VPN site and IKEv2/IPsec connection for `10.10.1.0/24`
- Hub connection to the Azure Local lab VNet
- Dedicated public IP, symmetric instance-level egress, and NSG rules for the evaluation host VPN endpoint

## Secrets

Bootstrap stores the generated VPN key in the private management Key Vault as `vwanVpnSharedKey`.
The worker retrieves it using the outer VM's managed identity and transfers it over SSH in a
temporary mode-600 file, which the VPN configuration script removes. No desktop secret copy is created.

Do not put the pre-shared key in documentation, logs, or source control.

## Validation

On the outer host, run:

```powershell
C:\AzureLocal\Scripts\Test-AzureLocalDeployment.ps1
C:\AzureLocal\Scripts\Connect-AzureLocalVm.ps1 -Target Linux -Command 'sudo ipsec status azure-vwan'
C:\AzureLocal\Scripts\Connect-AzureLocalVm.ps1 -Target Windows -Command 'Get-NetRoute -DestinationPrefix 10.16.0.0/16'
```

The deployment refuses success unless strongSwan reports `ESTABLISHED`. Also confirm the secured
hub, VPN connection, firewall, routing intent, UDP NAT mappings, Linux forwarding, and Windows
routes in the Azure portal and guest outputs.

If the tunnel is down, check that Ubuntu owns `10.10.1.102`, the Azure gateway has finished
provisioning, and inbound UDP 500/4500 reaches the host public IP and maps to Ubuntu. Inspect
`C:\AzureLocal\Logs\Initialize-AzureLocal.log`; rerun initialization only after correcting the
failure and confirming no previous initialization task is still running.

## Cost

Azure Firewall, the virtual hub, and the VPN gateway accrue charges even after the 18:00 Central
compute shutdown. Delete the `AzureLocal` lab resource group when finished; leave other groups alone.
