#Requires -Version 5.1
[CmdletBinding()]
param([string]$ConfigurationPath = 'C:\AzureLocal\Configuration.json')

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Import-Module (Join-Path $PSScriptRoot AzureLocalLab.psm1) -Force
Import-Module Az.Accounts -RequiredVersion 5.5.5
Import-Module Az.Resources -RequiredVersion 9.0.0
Import-Module Az.KeyVault -RequiredVersion 6.4.1
Import-Module Posh-SSH -RequiredVersion 3.2.7
$settings = Get-Content -LiteralPath $ConfigurationPath -Raw | ConvertFrom-Json
$lab = Get-AzureLocalLabConfiguration -NamingPrefix $settings.NamingPrefix
Connect-AzAccount -Identity -Tenant $settings.TenantId -Subscription $settings.SubscriptionId | Out-Null
$password = (Get-AzKeyVaultSecret -VaultName $settings.KeyVaultName -Name windowsAdminPassword).SecretValue
$credential = [pscredential]::new('Administrator', $password)
$nodeCredential = New-AzureLocalNodeCredential -Configuration $lab -Password $password
$nodeSession = New-PSSession -VMName $lab.Names.Node -Credential $nodeCredential
$ssh = $null
try {
    $clusterId = "/subscriptions/$($settings.SubscriptionId)/resourceGroups/$($settings.ResourceGroup)/providers/Microsoft.AzureStackHCI/clusters/$($lab.Names.Cluster)"
    $clusterResponse = Invoke-AzRestMethod -Path "${clusterId}?api-version=2024-09-01-preview" -Method GET
    $deploymentResponse = Invoke-AzRestMethod -Path "$clusterId/deploymentSettings/default?api-version=2024-09-01-preview" -Method GET
    if ($clusterResponse.StatusCode -ne 200 -or $deploymentResponse.StatusCode -ne 200) { throw 'Cannot query the deployed Azure Local cluster and deployment settings.' }
    $cluster = $clusterResponse.Content | ConvertFrom-Json
    $deployment = ($deploymentResponse.Content | ConvertFrom-Json).properties
    $nodeHealth = Invoke-Command -Session $nodeSession -ArgumentList $lab, $credential -ScriptBlock {
        param($Lab, $Credential)
        $ErrorActionPreference = 'Stop'
        Import-Module FailoverClusters
        $clusterNode = @(Get-ClusterNode)
        $pools = @(Get-StoragePool -IsPrimordial $false | Where-Object FriendlyName -like 'S2D*')
        $workloadNames = @($Lab.Names.PrimarySql, $Lab.Names.SecondarySql, $Lab.Names.Linux)
        $workloads = @(Get-VM -Name $workloadNames)
        $actualNames = @($env:COMPUTERNAME, (Get-Cluster).Name)
        foreach ($name in @($Lab.Names.PrimarySql, $Lab.Names.SecondarySql)) {
            $actualNames += Invoke-Command -VMName $name -Credential $Credential -ScriptBlock { $env:COMPUTERNAME }
        }
        & C:\AzureLocal\Scripts\Initialize-ArcBoxSqlAvailabilityGroup.ps1 -PrimaryVmName $Lab.Names.PrimarySql -SecondaryVmName $Lab.Names.SecondarySql -PrimaryIPAddress $Lab.PrimarySqlAddress -SecondaryIPAddress $Lab.SecondarySqlAddress -Credential $Credential -VerifyOnly | Out-Null
        [pscustomobject]@{
            NodeUp = $clusterNode.Count -eq 1 -and $clusterNode[0].Name -eq $Lab.Names.Node -and $clusterNode[0].State -eq 'Up'
            StorageHealthy = $pools.Count -gt 0 -and @($pools | Where-Object HealthStatus -ne Healthy).Count -eq 0 -and @(Get-ClusterSharedVolume | Where-Object State -ne Online).Count -eq 0
            WorkloadsOnAzureLocal = $workloads.Count -eq 3 -and @($workloads | Where-Object { $_.State -ne 'Running' -or $_.Path -notlike 'C:\ClusterStorage\*' }).Count -eq 0
            ActualNames = $actualNames
            SqlAvailabilityGroupHealthy = $true
        }
    }
    $ssh = New-SSHSession -ComputerName $lab.LinuxAddress -Credential ([pscredential]::new('jumpstart', $password)) -AcceptKey -ConnectionTimeout 30
    $linuxName = Invoke-SSHCommand -SSHSession $ssh -Command hostname -ErrorAction Stop
    if ($linuxName.ExitStatus -ne 0) { throw 'Cannot read the Linux server hostname.' }
    $vpn = Invoke-SSHCommand -SSHSession $ssh -Command "sudo ipsec status azure-vwan | grep -q 'ESTABLISHED'" -ErrorAction Stop
    $domainName = Invoke-Command -VMName $lab.Names.DomainController -Credential ([pscredential]::new("$($lab.DomainNetbios)\Administrator", $password)) -ScriptBlock { $env:COMPUTERNAME }
    $applianceName = Invoke-Command -VMName $lab.Names.Appliance -Credential $credential -ScriptBlock { $env:COMPUTERNAME }
    $actualNames = @($env:COMPUTERNAME, $domainName, $applianceName) + @($nodeHealth.ActualNames) + @($linuxName.Output[0].Trim())
    $expectedNames = @($lab.Names.Host, $lab.Names.DomainController, $lab.Names.Node, $lab.Names.Cluster, $lab.Names.PrimarySql, $lab.Names.SecondarySql, $lab.Names.Linux, $lab.Names.Appliance)
    $serverNamesValid = @($actualNames | Where-Object { $_.Length -ge 15 -or $_ -notmatch '^[A-Za-z][A-Za-z0-9-]+$' }).Count -eq 0 -and
        @(Compare-Object ($expectedNames | Sort-Object) ($actualNames | Sort-Object)).Count -eq 0
    $arcStates = @{}
    $sqlExtensionsHealthy = $true
    foreach ($name in @($lab.Names.PrimarySql, $lab.Names.SecondarySql, $lab.Names.Linux)) {
        $id = "/subscriptions/$($settings.SubscriptionId)/resourceGroups/$($settings.ResourceGroup)/providers/Microsoft.HybridCompute/machines/$name"
        $arc = Invoke-AzRestMethod -Path "${id}?api-version=2024-07-10" -Method GET
        if ($arc.StatusCode -ne 200) { throw "Cannot query Arc workload '$name'." }
        $arcStates[$name] = ($arc.Content | ConvertFrom-Json).properties.status
        if ($name -ne $lab.Names.Linux) {
            $extension = Invoke-AzRestMethod -Path "$id/extensions/WindowsAgent.SqlServer?api-version=2024-07-10" -Method GET
            if ($extension.StatusCode -ne 200) { throw "Cannot query the SQL Arc extension on '$name'." }
            $sqlExtensionsHealthy = $sqlExtensionsHealthy -and ($extension.Content | ConvertFrom-Json).properties.provisioningState -eq 'Succeeded'
        }
    }
    $bridges = @(Get-AzResource -ResourceGroupName $settings.ResourceGroup -ResourceType Microsoft.ResourceConnector/appliances -ExpandProperties)
    $windowsApp = Invoke-WebRequest -UseBasicParsing -Uri "http://$($lab.PrimarySqlAddress)/" -TimeoutSec 60
    $linuxApp = Invoke-WebRequest -UseBasicParsing -Uri "http://$($lab.LinuxAddress)/" -TimeoutSec 60
    $windowsHttpsApp = Invoke-WebRequest -UseBasicParsing -Uri "https://$($lab.Names.PrimarySql)/" -TimeoutSec 60
    $linuxHttpsApp = Invoke-WebRequest -UseBasicParsing -Uri "https://$($lab.Names.Linux)/" -TimeoutSec 60
    $outerWorkloads = @(Get-VM | Where-Object { $_.Name -in @($lab.Names.PrimarySql, $lab.Names.SecondarySql, $lab.Names.Linux) })
    $health = [pscustomobject][ordered]@{
        ClusterDeploymentSucceeded = $deployment.deploymentMode -eq 'Deploy' -and $deployment.provisioningState -eq 'Succeeded' -and $deployment.reportedProperties.deploymentStatus.status -in @('Success', 'Succeeded')
        ClusterConnected = $cluster.properties.connectivityStatus -eq 'Connected'
        NodeUp = [bool]$nodeHealth.NodeUp
        StorageHealthy = [bool]$nodeHealth.StorageHealthy
        ResourceBridgeRunning = $bridges.Count -eq 1 -and $bridges[0].Properties.status -eq 'Running'
        WorkloadsOnAzureLocal = [bool]$nodeHealth.WorkloadsOnAzureLocal -and $outerWorkloads.Count -eq 0
        ServerNamesValid = [bool]$serverNamesValid
        SqlAvailabilityGroupHealthy = [bool]$nodeHealth.SqlAvailabilityGroupHealthy
        WindowsApplicationHealthy = $windowsApp.StatusCode -eq 200 -and $windowsApp.Content -match 'AdventureWorks' -and $windowsHttpsApp.StatusCode -eq 200 -and $windowsHttpsApp.Content -match 'AdventureWorks'
        LinuxApplicationHealthy = $linuxApp.StatusCode -eq 200 -and $linuxApp.Content -match 'AdventureWorks' -and $linuxHttpsApp.StatusCode -eq 200 -and $linuxHttpsApp.Content -match 'AdventureWorks'
        WindowsArcConnected = $arcStates[$lab.Names.PrimarySql] -eq 'Connected' -and $arcStates[$lab.Names.SecondarySql] -eq 'Connected'
        LinuxArcConnected = $arcStates[$lab.Names.Linux] -eq 'Connected'
        SqlArcExtensionHealthy = [bool]$sqlExtensionsHealthy
        VpnConnected = $vpn.ExitStatus -eq 0
        ManagementToolsReady = [bool](Get-Service DIAHostService -ErrorAction SilentlyContinue) -and (Test-NetConnection -ComputerName $lab.ApplianceAddress -Port 44368 -InformationLevel Quiet -WarningAction SilentlyContinue)
        ServerNames = $actualNames
        AzureComputeRegion = $settings.AzureLocation
        AzureLocalRegistrationRegion = $settings.AzureLocalRegion
        VerifiedAt = [DateTimeOffset]::UtcNow.ToString('o')
    }
    $health | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath C:\AzureLocal\Logs\Health.json -Encoding UTF8
    if (-not (Test-AzureLocalCompletion -Health $health)) {
        $failed = @($health.PSObject.Properties | Where-Object { $_.Value -is [bool] -and -not $_.Value } | Select-Object -ExpandProperty Name)
        throw "Azure Local verification failed: $($failed -join ', '). See C:\AzureLocal\Logs\Health.json."
    }
    $health
} finally {
    if ($ssh) { Remove-SSHSession -SSHSession $ssh | Out-Null }
    Remove-PSSession $nodeSession
    $password = $null
}
