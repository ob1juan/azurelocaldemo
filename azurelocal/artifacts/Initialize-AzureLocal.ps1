#Requires -Version 5.1
[CmdletBinding()]
param([string]$ConfigurationPath = 'C:\AzureLocal\Configuration.json')

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Import-Module (Join-Path $PSScriptRoot 'AzureLocalLab.psm1') -Force
Import-Module Az.Accounts -RequiredVersion 5.5.5
Import-Module Az.Resources -RequiredVersion 9.0.0
Import-Module Az.KeyVault -RequiredVersion 6.4.1
$settings = Get-Content -LiteralPath $ConfigurationPath -Raw | ConvertFrom-Json
$lab = Get-AzureLocalLabConfiguration -NamingPrefix $settings.NamingPrefix
$step = 'Starting Azure Local initialization'
Start-Transcript -Path 'C:\AzureLocal\Logs\Initialize-AzureLocal.log' -Append
try {
    Connect-AzAccount -Identity -Tenant $settings.TenantId -Subscription $settings.SubscriptionId | Out-Null
    $winlogon = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
    foreach ($valueName in @('AutoAdminLogon', 'DefaultUserName', 'DefaultDomainName', 'DefaultPassword', 'ForceAutoLogon')) {
        if ((Get-Item $winlogon).GetValueNames() -contains $valueName) { Remove-ItemProperty $winlogon -Name $valueName }
    }
    $password = Get-AzKeyVaultSecret -VaultName $settings.KeyVaultName -Name windowsAdminPassword
    $credential = [pscredential]::new('Administrator', $password.SecretValue)
    $domainCredential = [pscredential]::new("$($lab.DomainNetbios)\Administrator", $password.SecretValue)
    $resourceGroupId = "/subscriptions/$($settings.SubscriptionId)/resourceGroups/$($settings.ResourceGroup)"

    $step = 'Evaluation underlay network'
    Set-AzureLocalDeploymentStatus -State Running -Step $step
    $vmms = Get-Service vmms
    if ($vmms.Status -ne 'Running') { Start-Service vmms }
    $vmms.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Running, [timespan]::FromMinutes(5))
    if (-not (Get-VMSwitch -Name $lab.Switch -ErrorAction SilentlyContinue)) {
        New-VMSwitch -Name $lab.Switch -SwitchType Internal | Out-Null
    }
    $adapter = Get-NetAdapter -Name "vEthernet ($($lab.Switch))"
    if (-not (Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object IPAddress -eq $lab.Gateway)) {
        New-NetIPAddress -InterfaceIndex $adapter.ifIndex -IPAddress $lab.Gateway -PrefixLength 24 | Out-Null
    }
    if (-not (Get-NetFirewallRule -Name 'AzureLocalLab-Gateway-ICMPv4' -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -Name 'AzureLocalLab-Gateway-ICMPv4' -DisplayName 'Azure Local gateway validation' -Direction Inbound -Action Allow -Protocol ICMPv4 -IcmpType 8 -InterfaceAlias $adapter.Name -LocalAddress $lab.Gateway -RemoteAddress $lab.Network | Out-Null
    }
    if (-not (Get-NetNat -Name AzureLocalLab -ErrorAction SilentlyContinue)) {
        New-NetNat -Name AzureLocalLab -InternalIPInterfaceAddressPrefix $lab.Network | Out-Null
    }
    Set-DnsServerForwarder -IPAddress 168.63.129.16
    Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ServerAddresses $lab.Gateway
    foreach ($entry in @(
        @{ Name = $lab.Names.Node; Address = $lab.NodeAddress },
        @{ Name = $lab.Names.DomainController; Address = $lab.DomainControllerAddress },
        @{ Name = $lab.Names.PrimarySql; Address = $lab.PrimarySqlAddress },
        @{ Name = $lab.Names.SecondarySql; Address = $lab.SecondarySqlAddress },
        @{ Name = $lab.Names.Linux; Address = $lab.LinuxAddress },
        @{ Name = $lab.Names.Appliance; Address = $lab.ApplianceAddress }
    )) {
        $hostsPath = "$env:windir\System32\drivers\etc\hosts"
        $pattern = "(?m)^\s*$([regex]::Escape($entry.Address))\s+$([regex]::Escape($entry.Name))(\s|$)"
        if ((Get-Content $hostsPath -Raw) -notmatch $pattern) {
            Add-Content -LiteralPath $hostsPath -Value "$($entry.Address)`t$($entry.Name) $($entry.Name).$($lab.Domain)"
        }
    }
    if (-not (Get-DhcpServerv4Scope | Where-Object ScopeId -eq '10.10.1.0')) {
        Add-DhcpServerv4Scope -Name AzureLocalLab -StartRange 10.10.1.100 -EndRange 10.10.1.199 -SubnetMask 255.255.255.0
    }
    Set-DhcpServerv4OptionValue -ScopeId 10.10.1.0 -Router $lab.Gateway -DnsDomain $lab.Domain
    Get-DhcpServerv4Binding | ForEach-Object {
        Set-DhcpServerv4Binding -InterfaceAlias $_.InterfaceAlias -BindingState ($_.InterfaceAlias -eq $adapter.Name)
    }
    Set-NetIPInterface -InterfaceIndex $adapter.ifIndex -Forwarding Enabled
    foreach ($port in @(500, 4500)) {
        if (-not (Get-NetNatStaticMapping | Where-Object { $_.NatName -eq 'AzureLocalLab' -and $_.Protocol -in @('UDP', 17) -and $_.ExternalPort -eq $port })) {
            Add-NetNatStaticMapping -NatName AzureLocalLab -Protocol UDP -ExternalIPAddress 0.0.0.0/0 -ExternalPort $port -InternalIPAddress $lab.LinuxAddress -InternalPort $port | Out-Null
        }
    }

    $step = 'Verified Azure Local and Windows evaluation images'
    Set-AzureLocalDeploymentStatus -State Running -Step $step
    $imagePath = Join-Path $lab.DataPath Images
    $nodeImage = Join-Path $imagePath AzLocal2608.vhdx
    $dcImage = Join-Path $imagePath WinServerApril2024.vhdx
    Save-AzureLocalImage -Uri 'https://azlocalvhds.blob.core.windows.net/images/AzLocal2608.vhdx' -HashUri 'https://azlocalvhds.blob.core.windows.net/images/AzLocal2608.sha256' -Path $nodeImage
    Save-AzureLocalImage -Uri 'https://jumpstartprodsg.blob.core.windows.net/hcibox23h2/WinServerApril2024.vhdx' -HashUri 'https://jumpstartprodsg.blob.core.windows.net/hcibox23h2/WinServerApril2024.sha256' -Path $dcImage

    $step = 'Active Directory and DNS'
    Set-AzureLocalDeploymentStatus -State Running -Step $step
    New-AzureLocalWindowsVM -Name $lab.Names.DomainController -ParentVhd $dcImage -Path $lab.DataPath -SwitchName $lab.Switch -Password $password.SecretValue -Address $lab.DomainControllerAddress -DnsAddress $lab.Gateway -Gateway $lab.Gateway -MemoryBytes 4GB -TimeZone $settings.TimeZone
    if ((Get-VM -Name $lab.Names.DomainController).State -ne 'Running') { Start-VM -Name $lab.Names.DomainController | Out-Null }
    $dcIsPromoted = Test-Path 'C:\AzureLocal\DomainCreated'
    if (-not $dcIsPromoted) {
        Wait-AzureLocalPowerShellDirect -VMName $lab.Names.DomainController -Credential $credential
        $restart = Invoke-Command -VMName $lab.Names.DomainController -Credential $credential -ArgumentList $lab, $password.SecretValue -ScriptBlock {
            param($Lab, $Password)
            $ErrorActionPreference = 'Stop'
            if ((Get-CimInstance Win32_ComputerSystem).DomainRole -ge 4) { return $false }
            $feature = Install-WindowsFeature AD-Domain-Services -IncludeManagementTools
            if (-not $feature.Success) { throw 'Active Directory Domain Services installation failed.' }
            Install-ADDSForest -DomainName $Lab.Domain -DomainNetbiosName $Lab.DomainNetbios -SafeModeAdministratorPassword $Password -InstallDns -Force -NoRebootOnCompletion | Out-Null
            & shutdown.exe /r /t 10
            if ($LASTEXITCODE -ne 0) { throw 'The domain controller restart could not be scheduled.' }
            return $true
        }
        if ($restart) { Start-Sleep -Seconds 90 }
    }
    Wait-AzureLocalPowerShellDirect -VMName $lab.Names.DomainController -Credential $domainCredential
    Invoke-Command -VMName $lab.Names.DomainController -Credential $domainCredential -ArgumentList $lab, $password.SecretValue -ScriptBlock {
        param($Lab, $Password)
        $ErrorActionPreference = 'Stop'
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Import-Module ActiveDirectory
        Set-DnsServerForwarder -IPAddress $Lab.Gateway
        if (-not (Get-ADOrganizationalUnit -Filter "Name -eq 'AzureLocal'")) {
            New-ADOrganizationalUnit -Name AzureLocal -Path 'DC=azurelocal,DC=lab'
        }
        if (-not (Get-KdsRootKey)) { Add-KdsRootKey -EffectiveTime ((Get-Date).AddHours(-10)) | Out-Null }
        if (-not (Get-ADUser -Filter "SamAccountName -eq '$($Lab.DeploymentUser)'")) {
            Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force | Out-Null
            if (-not (Get-Module -ListAvailable AsHciADArtifactsPreCreationTool)) {
                Install-Module AsHciADArtifactsPreCreationTool -Repository PSGallery -Force
            }
            Import-Module AsHciADArtifactsPreCreationTool
            $deploymentCredential = [pscredential]::new($Lab.DeploymentUser, $Password)
            New-HciAdObjectsPreCreation -AzureStackLCMUserCredential $deploymentCredential -AsHciOUName $Lab.OrganizationalUnit
        }
        foreach ($record in @(
            @{ Name = $Lab.Names.PrimarySql; Address = $Lab.PrimarySqlAddress },
            @{ Name = $Lab.Names.SecondarySql; Address = $Lab.SecondarySqlAddress },
            @{ Name = $Lab.Names.Linux; Address = $Lab.LinuxAddress },
            @{ Name = $Lab.Names.Appliance; Address = $Lab.ApplianceAddress }
        )) {
            if (-not (Get-DnsServerResourceRecord -ZoneName $Lab.Domain -Name $record.Name -RRType A -ErrorAction SilentlyContinue)) {
                Add-DnsServerResourceRecordA -ZoneName $Lab.Domain -Name $record.Name -IPv4Address $record.Address
            }
        }
        Remove-Item 'C:\Windows\Panther\Unattend.xml' -Force -ErrorAction SilentlyContinue
    }
    New-Item -ItemType File -Path 'C:\AzureLocal\DomainCreated' -Force | Out-Null
    Set-DhcpServerv4OptionValue -ScopeId 10.10.1.0 -DnsServer $lab.DomainControllerAddress

    $step = 'Azure Local operating system and virtual hardware'
    Set-AzureLocalDeploymentStatus -State Running -Step $step
    New-AzureLocalWindowsVM -Name $lab.Names.Node -ParentVhd $nodeImage -Path $lab.DataPath -SwitchName $lab.Switch -Password $password.SecretValue -Address $lab.NodeAddress -DnsAddress $lab.DomainControllerAddress -Gateway $lab.Gateway -MemoryBytes 80GB -ProcessorCount 12 -TimeZone $settings.TimeZone -AzureLocalNode
    Set-VM -Name $lab.Names.Node -AutomaticStartDelay 60
    if ((Get-VM -Name $lab.Names.Node).State -ne 'Running') { Start-VM -Name $lab.Names.Node | Out-Null }
    $deploymentCredential = New-AzureLocalNodeCredential -Configuration $lab -Password $password.SecretValue
    $nodeCredential = Wait-AzureLocalPowerShellDirect -VMName $lab.Names.Node -Credential $credential -FallbackCredential $deploymentCredential -PassThru
    $adapters = @(Get-VMNetworkAdapter -VMName $lab.Names.Node | Select-Object Name, MacAddress)
    Invoke-Command -VMName $lab.Names.Node -Credential $nodeCredential -ArgumentList (,$adapters) -ScriptBlock {
        param($Adapters)
        $ErrorActionPreference = 'Stop'
        if ((Get-CimInstance Win32_OperatingSystem).Caption -notmatch 'Azure (Stack HCI|Local)') {
            throw 'The cluster node is not running the Azure Local operating system.'
        }
        if (Test-Path HKLM:\Cluster) { return }
        foreach ($adapter in $Adapters) {
            $nic = Get-NetAdapter | Where-Object { ($_.MacAddress -replace '-', '') -eq $adapter.MacAddress }
            if (-not $nic) { throw "Cannot find Azure Local uplink '$($adapter.Name)'." }
            if ($nic.Name -ne $adapter.Name) { $nic | Rename-NetAdapter -NewName $adapter.Name }
        }
        Set-NetIPInterface -InterfaceAlias Port2 -AddressFamily IPv4 -Dhcp Disabled
        Get-NetIPAddress -InterfaceAlias Port2 -AddressFamily IPv4 -ErrorAction SilentlyContinue | Remove-NetIPAddress -Confirm:$false
        Get-NetRoute -InterfaceAlias Port2 -DestinationPrefix 0.0.0.0/0 -ErrorAction SilentlyContinue | Remove-NetRoute -Confirm:$false
        if ((Get-Disk -Number 1).PartitionStyle -eq 'RAW') {
            Get-Disk -Number 1 | Initialize-Disk -PartitionStyle GPT -PassThru |
                New-Partition -UseMaximumSize -DriveLetter D |
                Format-Volume -FileSystem NTFS -NewFileSystemLabel AzureLocalData -Confirm:$false | Out-Null
        }
        Get-PhysicalDisk | Where-Object CanPool | Set-PhysicalDisk -MediaType SSD
        if (-not (Get-NetFirewallRule -DisplayName 'Block Azure host IMDS' -ErrorAction SilentlyContinue)) {
            New-NetFirewallRule -DisplayName 'Block Azure host IMDS' -Direction Outbound -RemoteAddress 169.254.169.254 -Action Block | Out-Null
        }
        Set-LocalUser -Name Administrator -PasswordNeverExpires $true
        Remove-Item 'C:\Windows\Panther\Unattend.xml' -Force -ErrorAction SilentlyContinue
    }

    $step = 'Azure Local Arc registration'
    Set-AzureLocalDeploymentStatus -State Running -Step $step
    Wait-AzureLocalCondition -Description 'Azure Local image bootstrap modules' -TimeoutSeconds 1800 -Condition {
        try {
            Invoke-Command -VMName $lab.Names.Node -Credential $nodeCredential -ErrorAction Stop -ScriptBlock {
                [bool](Get-Command Invoke-AzStackHciArcInitialization -ErrorAction SilentlyContinue)
            }
        } catch [System.Management.Automation.Remoting.PSRemotingTransportException] {
            Write-Verbose "The Azure Local image is still restarting during bootstrap: $($_.Exception.Message)"
            $false
        }
    }
    $nodeResourceId = "$resourceGroupId/providers/Microsoft.HybridCompute/machines/$($lab.Names.Node)"
    $nodeResources = @(Get-AzResource -ResourceGroupName $settings.ResourceGroup -ResourceType Microsoft.HybridCompute/machines |
        Where-Object Name -eq $lab.Names.Node)
    if ($nodeResources.Count -eq 0) {
        $token = Get-AzureLocalArmToken
        $accountId = (Get-AzContext).Account.Id
        Invoke-Command -VMName $lab.Names.Node -Credential $nodeCredential -ArgumentList $settings, $token, $accountId -ScriptBlock {
            param($Settings, $Token, $AccountId)
            $ErrorActionPreference = 'Stop'
            Invoke-AzStackHciArcInitialization -SubscriptionID $Settings.SubscriptionId -ResourceGroup $Settings.ResourceGroup -TenantID $Settings.TenantId -Region $Settings.AzureLocalRegion -Cloud AzureCloud -ArmAccessToken $Token -AccountID $AccountId
        }
        $token = $null
    }
    Wait-AzureLocalCondition -Description 'Azure Local node Arc connectivity' -TimeoutSeconds 1800 -Condition {
        $response = Invoke-AzRestMethod -Path "${nodeResourceId}?api-version=2024-07-10" -Method GET
        if ($response.StatusCode -ne 200) { throw "Arc node query failed: HTTP $($response.StatusCode)." }
        ($response.Content | ConvertFrom-Json).properties.status -eq 'Connected'
    }

    $step = 'Azure Local cloud validation and deployment'
    Set-AzureLocalDeploymentStatus -State Running -Step $step -Message 'The workload host is now the Azure Local node, not the outer Azure VM.'
    $suffixBytes = [Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes("$resourceGroupId/$($lab.Names.Cluster)"))
    $suffix = ([BitConverter]::ToString($suffixBytes) -replace '-', '').Substring(0, 12).ToLowerInvariant()
    $clusterParameters = Get-AzureLocalClusterParameters -Configuration $lab -SubscriptionId $settings.SubscriptionId -ResourceGroup $settings.ResourceGroup -Region $settings.AzureLocalRegion -TenantId $settings.TenantId -HciResourceProviderObjectId $settings.HciResourceProviderObjectId -Password $password.SecretValue -UniqueSuffix $suffix
    $upstreamCommit = '7d50a3e0f50800527909a725b3dcda5d1217178f'
    $clusterTemplate = "https://raw.githubusercontent.com/microsoft/azure_arc/$upstreamCommit/azure_jumpstart_localbox/artifacts/azlocal.json"
    $completedClusterDeployment = Get-AzResourceGroupDeployment -ResourceGroupName $settings.ResourceGroup |
        Where-Object { $_.DeploymentName -eq 'AzureLocal-Cluster-Deploy' -and $_.ProvisioningState -eq 'Succeeded' }
    foreach ($mode in @('Validate', 'Deploy')) {
        if ($completedClusterDeployment) { break }
        $clusterParameters.deploymentMode = $mode
        $deploymentName = "AzureLocal-Cluster-$mode"
        Set-AzureLocalDeploymentStatus -State Running -Step "Azure Local cluster $mode"
        $job = New-AzResourceGroupDeployment -Name $deploymentName -ResourceGroupName $settings.ResourceGroup -TemplateUri $clusterTemplate -TemplateParameterObject $clusterParameters -Mode Incremental -AsJob
        try {
            if (-not (Wait-Job -Job $job -Timeout 12600)) { throw "Azure Local cluster $mode exceeded 3.5 hours. Inspect the Azure deployment before retrying." }
            $deployment = Receive-Job -Job $job -ErrorAction Stop
            if ($job.State -ne 'Completed' -or $deployment.ProvisioningState -ne 'Succeeded') {
                throw "Azure Local cluster $mode did not succeed. Inspect deployment '$deploymentName'."
            }
        } finally {
            if ($job.State -eq 'Running') { Stop-Job -Job $job }
            Remove-Job -Job $job -Force
        }
    }

    $step = 'Azure Local control plane readiness'
    Set-AzureLocalDeploymentStatus -State Running -Step $step
    Wait-AzureLocalCondition -Description 'connected Azure Local cluster and running resource bridge' -TimeoutSeconds 900 -Condition {
        $controlPlane = Get-AzureLocalControlPlaneHealth -ResourceGroupId $resourceGroupId -Configuration $lab
        $controlPlane.ClusterConnected -and $controlPlane.ResourceBridgeRunning
    }

    $step = 'Workloads on Azure Local'
    Set-AzureLocalDeploymentStatus -State Running -Step $step
    & (Join-Path $PSScriptRoot 'Deploy-AzureLocalWorkloads.ps1') -ConfigurationPath $ConfigurationPath
    $step = 'End-to-end Azure Local verification'
    Set-AzureLocalDeploymentStatus -State Running -Step $step
    & (Join-Path $PSScriptRoot 'Test-AzureLocalDeployment.ps1') -ConfigurationPath $ConfigurationPath
    Update-AzTag -ResourceId $resourceGroupId -Operation Merge -Tag @{ Platform = 'Azure Local'; DeploymentStatus = 'Succeeded' } | Out-Null
    if (Get-ScheduledTask -TaskName 'Initialize Azure Local' -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName 'Initialize Azure Local' -Confirm:$false
    }
    Set-AzureLocalDeploymentStatus -State Succeeded -Step 'Complete' -Message 'Azure Local, resource bridge, workloads, replication, applications, Arc, and VPN verified.'
} catch {
    Set-AzureLocalDeploymentStatus -State Failed -Step $step -Message $_.Exception.Message
    Write-Error -ErrorRecord $_
    exit 1
} finally {
    $password = $null
    Stop-Transcript
}
