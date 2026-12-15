#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-AzureLocalLabConfiguration {
    param(
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z][A-Za-z0-9]{0,6}$')][string]$NamingPrefix
    )

    [pscustomobject]@{
        NamingPrefix = $NamingPrefix
        Names = [pscustomobject]@{
            Host = "$NamingPrefix-Host"
            DomainController = "$NamingPrefix-dc"
            Node = "$NamingPrefix-node"
            Cluster = "$NamingPrefix-cl"
            PrimarySql = "$NamingPrefix-SQL"
            SecondarySql = "$NamingPrefix-SQL2"
            Linux = "$NamingPrefix-pgsql"
            Appliance = "$NamingPrefix-am"
        }
        Domain = 'azurelocal.lab'
        DomainNetbios = 'AZURELOCAL'
        CustomLocationName = "$($NamingPrefix.ToLowerInvariant())-cl-location"
        OrganizationalUnit = 'OU=Cluster,OU=AzureLocal,DC=azurelocal,DC=lab'
        DeploymentUser = 'azl-lcm'
        Network = '10.10.1.0/24'
        Gateway = '10.10.1.1'
        DomainControllerAddress = '10.10.1.4'
        NodeAddress = '10.10.1.10'
        PoolStart = '10.10.1.50'
        PoolEnd = '10.10.1.79'
        PrimarySqlAddress = '10.10.1.101'
        LinuxAddress = '10.10.1.102'
        SecondarySqlAddress = '10.10.1.103'
        ApplianceAddress = '10.10.1.104'
        Switch = 'AzureLocalLab'
        DataPath = 'F:\AzureLocal'
    }
}

function New-AzureLocalNodeCredential {
    param(
        [Parameter(Mandatory)]$Configuration,
        [Parameter(Mandatory)][securestring]$Password
    )

    [pscredential]::new("$($Configuration.DomainNetbios)\$($Configuration.DeploymentUser)", $Password)
}

function Get-AzureLocalClusterParameters {
    param(
        [Parameter(Mandatory)]$Configuration,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$ResourceGroup,
        [Parameter(Mandatory)][string]$Region,
        [Parameter(Mandatory)][string]$TenantId,
        [Parameter(Mandatory)][string]$HciResourceProviderObjectId,
        [Parameter(Mandatory)][securestring]$Password,
        [Parameter(Mandatory)][string]$UniqueSuffix
    )

    @{
        deploymentMode = 'Validate'
        clusterName = $Configuration.Names.Cluster
        location = $Region
        tenantId = $TenantId
        keyVaultName = "azlkv$UniqueSuffix"
        diagnosticStorageAccountName = "azldiag$UniqueSuffix"
        clusterWitnessStorageAccountName = "azlwit$UniqueSuffix"
        witnessType = 'No Witness'
        localAdminUserName = 'Administrator'
        localAdminPassword = $Password
        AzureStackLCMAdminUsername = $Configuration.DeploymentUser
        # This spelling is part of the pinned upstream template's parameter contract.
        AzureStackLCMAdminPasssword = $Password
        hciResourceProviderObjectID = $HciResourceProviderObjectId
        arcNodeResourceIds = @("/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.HybridCompute/machines/$($Configuration.Names.Node)")
        domainFqdn = $Configuration.Domain
        namingPrefix = $Configuration.NamingPrefix
        adouPath = $Configuration.OrganizationalUnit
        wdacEnforced = $false
        subnetMask = '255.255.255.0'
        defaultGateway = $Configuration.Gateway
        startingIPAddress = $Configuration.PoolStart
        endingIPAddress = $Configuration.PoolEnd
        dnsServers = @($Configuration.DomainControllerAddress)
        useDhcp = $false
        physicalNodesSettings = @(@{ name = $Configuration.Names.Node; ipv4Address = $Configuration.NodeAddress })
        networkingType = 'singleServerDeployment'
        networkingPattern = 'convergedManagementCompute'
        intentList = @(@{
            name = 'ManagementCompute'
            trafficType = @('Management', 'Compute')
            adapter = @('Port1', 'Port2')
            overrideVirtualSwitchConfiguration = $false
            virtualSwitchConfigurationOverrides = @{ enableIov = ''; loadBalancingAlgorithm = '' }
            overrideQosPolicy = $true
            qosPolicyOverrides = @{
                priorityValue8021Action_Cluster = '7'
                priorityValue8021Action_SMB = '3'
                bandwidthPercentage_SMB = '50'
            }
            overrideAdapterProperty = $true
            adapterPropertyOverrides = @{ jumboPacket = '9014'; networkDirect = 'Disabled'; networkDirectTechnology = 'RoCEv2' }
        })
        storageNetworkList = @()
        storageConnectivitySwitchless = $false
        # Static storage addressing is validated even when no storage intent exists.
        enableStorageAutoIp = $true
        customLocation = $Configuration.CustomLocationName
    }
}

function Get-AzureLocalResourceProperties {
    param([string]$ResourceId, [string]$ApiVersion)

    $response = Invoke-AzRestMethod -Path "${ResourceId}?api-version=$ApiVersion" -Method GET
    if ($response.StatusCode -eq 404) { return $null }
    if ($response.StatusCode -ne 200) { throw "Azure Local resource query for '$ResourceId' failed: HTTP $($response.StatusCode)." }
    ($response.Content | ConvertFrom-Json).properties
}

function Get-AzureLocalControlPlaneHealth {
    param(
        [Parameter(Mandatory)][string]$ResourceGroupId,
        [Parameter(Mandatory)]$Configuration
    )

    $cluster = Get-AzureLocalResourceProperties -ResourceId "$ResourceGroupId/providers/Microsoft.AzureStackHCI/clusters/$($Configuration.Names.Cluster)" -ApiVersion '2024-09-01-preview' |
        Select-Object provisioningState, connectivityStatus
    $location = Get-AzureLocalResourceProperties -ResourceId "$ResourceGroupId/providers/Microsoft.ExtendedLocation/customLocations/$($Configuration.CustomLocationName)" -ApiVersion '2021-08-15' |
        Select-Object provisioningState, hostResourceId
    $bridge = $null
    $bridgePrefix = [regex]::Escape("$ResourceGroupId/providers/Microsoft.ResourceConnector/appliances/")
    if ($location -and $location.provisioningState -eq 'Succeeded' -and $location.hostResourceId -match "^${bridgePrefix}[^/?]+$") {
        $bridge = Get-AzureLocalResourceProperties -ResourceId $location.hostResourceId -ApiVersion '2022-10-27' |
            Select-Object provisioningState, status
    }

    [pscustomobject]@{
        ClusterConnected = $cluster -and $cluster.provisioningState -eq 'Succeeded' -and $cluster.connectivityStatus -eq 'Connected'
        ResourceBridgeRunning = $bridge -and $bridge.provisioningState -eq 'Succeeded' -and $bridge.status -eq 'Running'
    }
}

function Wait-AzureLocalCondition {
    param(
        [Parameter(Mandatory)][string]$Description,
        [Parameter(Mandatory)][scriptblock]$Condition,
        [int]$TimeoutSeconds = 1800,
        [int]$IntervalSeconds = 15
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        if (& $Condition) { return }
        if ((Get-Date) -ge $deadline) { break }
        Write-Host "Waiting: $Description"
        Start-Sleep -Seconds $IntervalSeconds
    } while ((Get-Date) -lt $deadline)
    throw "Timed out after $TimeoutSeconds seconds: $Description"
}

function Wait-AzureLocalPowerShellDirect {
    param(
        [Parameter(Mandatory)][string]$VMName,
        [Parameter(Mandatory)][pscredential]$Credential,
        [int]$TimeoutSeconds = 1800,
        [pscredential]$FallbackCredential,
        [switch]$PassThru
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $lastFailure = 'The guest has not responded.'
    do {
        foreach ($candidate in @($Credential, $FallbackCredential) | Where-Object { $null -ne $_ }) {
            try {
                $name = Invoke-Command -VMName $VMName -Credential $candidate -ScriptBlock { $env:COMPUTERNAME } -ErrorAction Stop
                if ($name) {
                    if ($PassThru) { return $candidate }
                    return
                }
            } catch {
                $lastFailure = $_.Exception.Message
                Write-Verbose "PowerShell Direct to '$VMName' is not ready: $lastFailure"
            }
        }
        Start-Sleep -Seconds 15
    } while ((Get-Date) -lt $deadline)
    throw "PowerShell Direct to '$VMName' was not ready after $TimeoutSeconds seconds. $lastFailure"
}

function Save-AzureLocalImage {
    param(
        [Parameter(Mandatory)][uri]$Uri,
        [Parameter(Mandatory)][string]$Path,
        [uri]$HashUri
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        $partial = "$Path.download"
        Invoke-WebRequest -UseBasicParsing -Uri $Uri -OutFile $partial -ErrorAction Stop
        if ((Get-Item -LiteralPath $partial).Length -eq 0) { throw "Image download is empty: $Uri" }
        Move-Item -LiteralPath $partial -Destination $Path -Force
    }
    if ($HashUri) {
        $content = (Invoke-WebRequest -UseBasicParsing -Uri $HashUri -ErrorAction Stop).Content
        $expected = if ($content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($content).Trim() } else { $content.ToString().Trim() }
        if ($expected -notmatch '^[a-fA-F0-9]{64}$') { throw "Invalid SHA256 companion: $HashUri" }
        $stream = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read, 1MB, [IO.FileOptions]::SequentialScan)
        try {
            $algorithm = [Security.Cryptography.SHA256]::Create()
            try {
                $actual = ([BitConverter]::ToString($algorithm.ComputeHash($stream))).Replace('-', '')
            } finally {
                $algorithm.Dispose()
            }
        } finally {
            $stream.Dispose()
        }
        if ($actual -ne $expected) {
            throw "SHA256 verification failed for '$Path'. Remove the damaged image before retrying."
        }
    }
    if ((Get-Item -LiteralPath $Path).Length -eq 0) { throw "Image file is empty: $Path" }
}

function Mount-AzureLocalVhd {
    param([Parameter(Mandatory)][string]$Path)

    for ($attempt = 1; $attempt -le 24; $attempt++) {
        try {
            return Mount-VHD -Path $Path -Passthru -ErrorAction Stop
        } catch {
            if ($_.Exception.Message -notmatch '0x80070020' -or $attempt -eq 24) { throw }
            Write-Warning "The offline VHD is temporarily in use; retrying mount ($attempt/24)."
            Start-Sleep -Seconds 5
        }
    }
}

function New-AzureLocalWindowsVM {
    param(
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z][A-Za-z0-9-]{0,13}$')][string]$Name,
        [Parameter(Mandatory)][string]$ParentVhd,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$SwitchName,
        [Parameter(Mandatory)][securestring]$Password,
        [Parameter(Mandatory)][string]$Address,
        [Parameter(Mandatory)][string]$DnsAddress,
        [Parameter(Mandatory)][string]$Gateway,
        [Parameter(Mandatory)][long]$MemoryBytes,
        [int]$ProcessorCount = 2,
        [ValidateSet(1, 2)][int]$Generation = 2,
        [ValidateScript({ $null = [TimeZoneInfo]::FindSystemTimeZoneById($_); $true })][string]$TimeZone = 'Central Standard Time',
        [switch]$AzureLocalNode
    )

    $existing = Get-VM -Name $Name -ErrorAction SilentlyContinue
    if ($existing) {
        if ($existing.Generation -ne $Generation -or $existing.Notes -ne 'AzureLocalLabConfigured') {
            throw "VM '$Name' has an incomplete or incompatible configuration. Inspect it before retrying."
        }
        return
    }
    $vmPath = Join-Path $Path $Name
    New-Item -ItemType Directory -Path $vmPath -Force | Out-Null
    $osDisk = Join-Path $vmPath ("OS" + [IO.Path]::GetExtension($ParentVhd))
    if (-not (Test-Path -LiteralPath $osDisk)) {
        New-VHD -Path $osDisk -ParentPath $ParentVhd -Differencing | Out-Null
    }
    if ($AzureLocalNode) {
        $features = Install-WindowsFeature -Vhd $osDisk -Name Hyper-V, Failover-Clustering -IncludeAllSubFeature -IncludeManagementTools
        if (-not $features.Success) { throw "Could not install Azure Local prerequisites in '$osDisk'." }
    }
    New-VM -Name $Name -Generation $Generation -MemoryStartupBytes $MemoryBytes -VHDPath $osDisk -Path $vmPath -SwitchName $SwitchName | Out-Null
    Set-VM -Name $Name -AutomaticStartAction Start -AutomaticStopAction ShutDown -CheckpointType Disabled
    Set-VMMemory -VMName $Name -DynamicMemoryEnabled $false
    Set-VMProcessor -VMName $Name -Count $ProcessorCount
    Rename-VMNetworkAdapter -VMName $Name -Name 'Network Adapter' -NewName 'Port1'
    $staticMac = '00155D' + ([guid]::NewGuid().ToString('N').Substring(0, 6))
    Set-VMNetworkAdapter -VMName $Name -Name Port1 -StaticMacAddress $staticMac
    $mac = (Get-VMNetworkAdapter -VMName $Name -Name Port1).MacAddress -replace '(.{2})(?!$)', '$1-'
    if ($AzureLocalNode) {
        Add-VMNetworkAdapter -VMName $Name -Name Port2 -SwitchName $SwitchName
        Set-VMNetworkAdapter -VMName $Name -MacAddressSpoofing On -AllowTeaming On
        Set-VMProcessor -VMName $Name -ExposeVirtualizationExtensions $true
        Set-VMKeyProtector -VMName $Name -NewLocalKeyProtector
        Enable-VMTPM -VMName $Name
        Disable-VMIntegrationService -VMName $Name -Name 'Time Synchronization'
        foreach ($index in 1..5) {
            $dataDisk = Join-Path $vmPath "Data$index.vhdx"
            New-VHD -Path $dataDisk -Dynamic -SizeBytes 256GB -LogicalSectorSizeBytes 4096 -PhysicalSectorSizeBytes 4096 | Out-Null
            Add-VMHardDiskDrive -VMName $Name -Path $dataDisk
        }
    }
    if ($Generation -eq 2) { Set-VMFirmware -VMName $Name -EnableSecureBoot On -SecureBootTemplate MicrosoftWindows }
    $mount = Mount-AzureLocalVhd -Path $osDisk
    $temporaryLetters = @()
    try {
        foreach ($partition in @($mount | Get-Disk | Get-Partition | Where-Object Type -in @('Basic', 'IFS'))) {
            if (-not $partition.DriveLetter) {
                $partition | Add-PartitionAccessPath -AssignDriveLetter
                $mountedPartition = Get-Partition -DiskNumber $partition.DiskNumber -PartitionNumber $partition.PartitionNumber
                $temporaryLetters += @{
                    DiskNumber = $partition.DiskNumber
                    PartitionNumber = $partition.PartitionNumber
                    AccessPath = "$($mountedPartition.DriveLetter):\"
                }
            }
        }
        $osVolume = $mount | Get-Disk | Get-Partition | Get-Volume |
            Where-Object { $_.DriveLetter -and (Test-Path "$($_.DriveLetter):\Windows\System32") } | Select-Object -First 1
        if ($null -eq $osVolume) { throw "Cannot find the Windows partition in '$osDisk'." }
        $passwordText = [pscredential]::new('Administrator', $Password).GetNetworkCredential().Password
        $encodedPassword = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes("${passwordText}AdministratorPassword"))
        $answer = @"
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
  <settings pass="specialize">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS"><ComputerName>$Name</ComputerName><TimeZone>$TimeZone</TimeZone></component>
    <component name="Microsoft-Windows-TCPIP" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <Interfaces><Interface wcm:action="add"><Identifier>$mac</Identifier><Ipv4Settings><DhcpEnabled>false</DhcpEnabled></Ipv4Settings><UnicastIpAddresses><IpAddress wcm:action="add" wcm:keyValue="1">$Address/24</IpAddress></UnicastIpAddresses><Routes><Route wcm:action="add"><Identifier>0</Identifier><Prefix>0.0.0.0/0</Prefix><NextHopAddress>$Gateway</NextHopAddress><Metric>10</Metric></Route></Routes></Interface></Interfaces>
    </component>
    <component name="Microsoft-Windows-DNS-Client" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS"><Interfaces><Interface wcm:action="add"><Identifier>$mac</Identifier><DNSServerSearchOrder><IpAddress wcm:action="add" wcm:keyValue="1">$DnsAddress</IpAddress></DNSServerSearchOrder></Interface></Interfaces></component>
  </settings>
  <settings pass="oobeSystem"><component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS"><UserAccounts><AdministratorPassword><Value>$encodedPassword</Value><PlainText>false</PlainText></AdministratorPassword></UserAccounts><OOBE><HideEULAPage>true</HideEULAPage><HideLocalAccountScreen>true</HideLocalAccountScreen><HideOnlineAccountScreens>true</HideOnlineAccountScreens><HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE><ProtectYourPC>3</ProtectYourPC></OOBE></component></settings>
</unattend>
"@
        $panther = "$($osVolume.DriveLetter):\Windows\Panther"
        New-Item -ItemType Directory -Path $panther -Force | Out-Null
        $answer | Set-Content -LiteralPath (Join-Path $panther 'Unattend.xml') -Encoding UTF8
        Set-VM -Name $Name -Notes AzureLocalLabConfigured
    } finally {
        $passwordText = $null
        try {
            foreach ($accessPath in $temporaryLetters) { Remove-PartitionAccessPath @accessPath }
        } finally {
            Dismount-VHD -Path $osDisk
        }
    }
}

function Get-AzureLocalArmToken {
    $token = (Get-AzAccessToken -ResourceUrl 'https://management.azure.com/').Token
    if ($token -is [securestring]) { return [pscredential]::new('token', $token).GetNetworkCredential().Password }
    return $token
}

function New-AzureLocalSshSession {
    param(
        [Parameter(Mandatory)][string]$Address,
        [Parameter(Mandatory)][pscredential]$Credential,
        [pscredential]$FallbackCredential,
        [int]$TimeoutSeconds = 600
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        foreach ($candidate in @($Credential, $FallbackCredential) | Where-Object { $null -ne $_ }) {
            try {
                return New-SSHSession -ComputerName $Address -Credential $candidate -AcceptKey -ConnectionTimeout 30 -ErrorAction Stop
            } catch {
                $lastFailure = $_.Exception.Message
                Write-Verbose "SSH to '$Address' is not ready: $lastFailure"
            }
        }
        Start-Sleep -Seconds 15
    } while ((Get-Date) -lt $deadline)
    throw "SSH to '$Address' was not ready after $TimeoutSeconds seconds. $lastFailure"
}

function Get-AzureLocalLinuxTimeZone {
    param([Parameter(Mandatory)][string]$WindowsTimeZone)
    $zones = @{
        'UTC' = 'Etc/UTC'; 'Hawaiian Standard Time' = 'Pacific/Honolulu'; 'Alaskan Standard Time' = 'America/Anchorage'
        'Pacific Standard Time' = 'America/Los_Angeles'; 'Mountain Standard Time' = 'America/Denver'
        'Central Standard Time' = 'America/Chicago'; 'Eastern Standard Time' = 'America/New_York'
        'Atlantic Standard Time' = 'America/Halifax'; 'E. South America Standard Time' = 'America/Sao_Paulo'
        'Argentina Standard Time' = 'America/Argentina/Buenos_Aires'; 'Greenwich Standard Time' = 'Atlantic/Reykjavik'
        'GMT Standard Time' = 'Europe/London'; 'W. Europe Standard Time' = 'Europe/Berlin'
        'Central Europe Standard Time' = 'Europe/Budapest'; 'Romance Standard Time' = 'Europe/Paris'
        'South Africa Standard Time' = 'Africa/Johannesburg'; 'E. Africa Standard Time' = 'Africa/Nairobi'
        'Arabian Standard Time' = 'Asia/Dubai'; 'Russian Standard Time' = 'Europe/Moscow'
        'India Standard Time' = 'Asia/Kolkata'; 'China Standard Time' = 'Asia/Shanghai'
        'Singapore Standard Time' = 'Asia/Singapore'; 'Tokyo Standard Time' = 'Asia/Tokyo'
        'AUS Eastern Standard Time' = 'Australia/Sydney'; 'New Zealand Standard Time' = 'Pacific/Auckland'
    }
    if (-not $zones.ContainsKey($WindowsTimeZone)) { throw "No Linux time-zone mapping exists for '$WindowsTimeZone'." }
    return $zones[$WindowsTimeZone]
}

function Set-AzureLocalDeploymentStatus {
    param(
        [Parameter(Mandatory)][ValidateSet('Running', 'Failed', 'Succeeded')][string]$State,
        [Parameter(Mandatory)][string]$Step,
        [string]$Message,
        [string]$Path = 'C:\AzureLocal\Logs\DeploymentStatus.json'
    )

    [ordered]@{
        state = $State
        step = $Step
        message = $Message
        updatedAt = [DateTimeOffset]::UtcNow.ToString('o')
    } | ConvertTo-Json | Set-Content -LiteralPath $Path -Encoding UTF8
    Write-Host "Azure Local [$State] ${Step}: $Message"
}

function Test-AzureLocalCompletion {
    param([Parameter(Mandatory)]$Health)

    $checks = @(
        'ClusterDeploymentSucceeded', 'ClusterConnected', 'NodeUp', 'StorageHealthy',
        'ResourceBridgeRunning', 'WorkloadsOnAzureLocal', 'ServerNamesValid',
        'SqlAvailabilityGroupHealthy', 'WindowsApplicationHealthy', 'LinuxApplicationHealthy',
        'WindowsArcConnected', 'LinuxArcConnected', 'SqlArcExtensionHealthy', 'VpnConnected', 'ManagementToolsReady'
    )
    foreach ($check in $checks) {
        if (-not $Health.PSObject.Properties[$check] -or $Health.$check -isnot [bool] -or -not $Health.$check) { return $false }
    }
    return $true
}

Export-ModuleMember -Function Get-AzureLocalLabConfiguration, New-AzureLocalNodeCredential, Get-AzureLocalClusterParameters,
    Get-AzureLocalControlPlaneHealth,
    Wait-AzureLocalCondition, Wait-AzureLocalPowerShellDirect, Save-AzureLocalImage,
    New-AzureLocalWindowsVM, Get-AzureLocalArmToken, Set-AzureLocalDeploymentStatus,
    Test-AzureLocalCompletion, New-AzureLocalSshSession, Get-AzureLocalLinuxTimeZone
