#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$adminUsername,
    [Parameter(Mandatory)][string]$windowsAdminPasswordBase64,
    [Parameter(Mandatory)][string]$managedDatabaseAdminUsername,
    [Parameter(Mandatory)][string]$managedDatabaseAdminPasswordBase64,
    [Parameter(Mandatory)][string]$azureSqlServerFqdn,
    [Parameter(Mandatory)][string]$azureSqlDatabaseName,
    [Parameter(Mandatory)][string]$azurePostgresqlServerFqdn,
    [Parameter(Mandatory)][string]$azurePostgresqlDatabaseName,
    [Parameter(Mandatory)][string]$vpnSharedKeyBase64,
    [Parameter(Mandatory)][string]$vpnSitePublicIp,
    [Parameter(Mandatory)][string]$vpnGatewayPublicIp,
    [Parameter(Mandatory)][string]$azureVnetAddressPrefix,
    [Parameter(Mandatory)][string]$hyperVNetworkAddressPrefix,
    [Parameter(Mandatory)][string]$ubuntuVpnGatewayIp,
    [Parameter(Mandatory)][string]$tenantId,
    [Parameter(Mandatory)][string]$subscriptionId,
    [Parameter(Mandatory)][string]$resourceGroup,
    [Parameter(Mandatory)][string]$azureLocation,
    [Parameter(Mandatory)][string]$templateBaseUrl,
    [string]$flavor,
    [string]$rdpPort,
    [string]$vmAutologon,
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z][A-Za-z0-9]{0,6}$')][string]$namingPrefix,
    [string]$debugEnabled,
    [ValidateSet('Developer', 'Enterprise')][string]$sqlServerEdition,
    [string]$autoShutdownEnabled,
    [Parameter(Mandatory)][string]$autoShutdownTimezone,
    [Parameter(Mandatory)][string]$azureLocalRegion,
    [Parameter(Mandatory)][guid]$hciResourceProviderObjectId
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$root = 'C:\AzureLocal'
New-Item -ItemType Directory -Path "$root\Logs", "$root\Scripts" -Force | Out-Null
Add-Content -LiteralPath "$root\Logs\Bootstrap.log" -Value "$([DateTimeOffset]::UtcNow.ToString('o')) Azure Local bootstrap started."
try {
    foreach ($artifact in @(
        'AzureLocalLab.psm1', 'Initialize-AzureLocal.ps1', 'Deploy-AzureLocalWorkloads.ps1',
        'Test-AzureLocalDeployment.ps1', 'Connect-AzureLocalVm.ps1',
        'Initialize-ArcBoxSqlAvailabilityGroup.ps1', 'Configure-UbuntuDns.sh', 'Configure-VwanVpn.sh',
        'iis/Initialize-ArcBoxSqlDemo.ps1', 'iis/Configure-IIS.ps1', 'postgres/Configure-Postgres.sh'
    )) {
        $fileName = ($artifact -split '/')[-1]
        Invoke-WebRequest -UseBasicParsing -Uri "${templateBaseUrl}artifacts/$artifact" -OutFile "$root\Scripts\$fileName"
    }
    Import-Module "$root\Scripts\AzureLocalLab.psm1" -Force
    Set-AzureLocalDeploymentStatus -State Running -Step 'Azure VM bootstrap' -Message 'Preparing the Azure Local evaluation underlay.'
    Set-TimeZone -Id $autoShutdownTimezone
    $rawDisks = @(Get-Disk | Where-Object PartitionStyle -eq RAW)
    if ($rawDisks.Count -gt 1) { throw 'More than one uninitialized disk exists; refusing to choose a data disk implicitly.' }
    if ($rawDisks.Count -eq 1) {
        $rawDisks[0] | Initialize-Disk -PartitionStyle GPT -PassThru |
            New-Partition -UseMaximumSize -DriveLetter F |
            Format-Volume -FileSystem NTFS -NewFileSystemLabel AzureLocal -Confirm:$false | Out-Null
    }
    if (-not (Test-Path 'F:\')) { throw 'The Azure Local data volume F: is unavailable.' }
    New-Item -ItemType Directory -Path 'F:\AzureLocal', 'F:\AzureLocal\Images' -Force | Out-Null

    Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force | Out-Null
    foreach ($module in @(
        @{ Name = 'Az.Accounts'; Version = '5.5.5' },
        @{ Name = 'Az.Resources'; Version = '9.0.0' },
        @{ Name = 'Az.KeyVault'; Version = '6.4.1' },
        @{ Name = 'Posh-SSH'; Version = '3.2.7' }
    )) {
        if (-not (Get-Module -ListAvailable -Name $module.Name | Where-Object Version -eq $module.Version)) {
            Install-Module -Name $module.Name -RequiredVersion $module.Version -Scope AllUsers -Repository PSGallery -Force -AllowClobber
        }
    }
    Import-Module Az.Accounts -RequiredVersion 5.5.5 -Force
    Import-Module Az.Resources -RequiredVersion 9.0.0 -Force
    Import-Module Az.KeyVault -RequiredVersion 6.4.1 -Force
    Connect-AzAccount -Identity -Tenant $tenantId -Subscription $subscriptionId | Out-Null
    $vaults = @(Get-AzKeyVault -ResourceGroupName $resourceGroup | Where-Object VaultName -like "$namingPrefix*")
    if ($vaults.Count -ne 1) { throw "Expected one management Key Vault with prefix '$namingPrefix'; found $($vaults.Count)." }
    $vaultName = $vaults[0].VaultName
    foreach ($secret in @{
        windowsAdminPassword = $windowsAdminPasswordBase64
        managedDatabaseAdminPassword = $managedDatabaseAdminPasswordBase64
        vwanVpnSharedKey = $vpnSharedKeyBase64
    }.GetEnumerator()) {
        $text = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($secret.Value))
        Set-AzKeyVaultSecret -VaultName $vaultName -Name $secret.Key -SecretValue (ConvertTo-SecureString $text -AsPlainText -Force) | Out-Null
        $text = $null
    }
    Set-AzKeyVaultSecret -VaultName $vaultName -Name managedDatabaseAdminUsername -SecretValue (ConvertTo-SecureString $managedDatabaseAdminUsername -AsPlainText -Force) | Out-Null
    $configuration = [ordered]@{
        NamingPrefix = $namingPrefix
        AdminUsername = $adminUsername
        TenantId = $tenantId
        SubscriptionId = $subscriptionId
        ResourceGroup = $resourceGroup
        AzureLocation = $azureLocation
        AzureLocalRegion = $azureLocalRegion
        HciResourceProviderObjectId = $hciResourceProviderObjectId.ToString()
        KeyVaultName = $vaultName
        TemplateBaseUrl = $templateBaseUrl
        SqlServerEdition = $sqlServerEdition
        ManagedDatabaseAdminUsername = $managedDatabaseAdminUsername
        AzureSqlServerFqdn = $azureSqlServerFqdn
        AzureSqlDatabaseName = $azureSqlDatabaseName
        AzurePostgresqlServerFqdn = $azurePostgresqlServerFqdn
        AzurePostgresqlDatabaseName = $azurePostgresqlDatabaseName
        VpnSitePublicIp = $vpnSitePublicIp
        VpnGatewayPublicIp = $vpnGatewayPublicIp
        AzureVnetAddressPrefix = $azureVnetAddressPrefix
        HyperVNetworkAddressPrefix = $hyperVNetworkAddressPrefix
        UbuntuVpnGatewayIp = $ubuntuVpnGatewayIp
        TimeZone = $autoShutdownTimezone
    }
    $configuration | ConvertTo-Json | Set-Content -LiteralPath "$root\Configuration.json" -Encoding UTF8
    [Environment]::SetEnvironmentVariable('namingPrefix', $namingPrefix, 'Machine')
    if ($vmAutologon -eq 'true') {
        $winlogon = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
        $password = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($windowsAdminPasswordBase64))
        Set-ItemProperty $winlogon AutoAdminLogon '1'
        Set-ItemProperty $winlogon DefaultUserName $adminUsername
        Set-ItemProperty $winlogon DefaultDomainName $env:COMPUTERNAME
        Set-ItemProperty $winlogon DefaultPassword $password
        $password = $null
    }
    if ($rdpPort -and [int]$rdpPort -ne 3389) {
        Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' PortNumber ([int]$rdpPort)
        if (-not (Get-NetFirewallRule -DisplayName 'Azure Local RDP' -ErrorAction SilentlyContinue)) {
            New-NetFirewallRule -DisplayName 'Azure Local RDP' -Direction Inbound -Protocol TCP -LocalPort ([int]$rdpPort) -Action Allow | Out-Null
        }
    }
    $features = Install-WindowsFeature -Name Hyper-V, RSAT-Hyper-V-Tools, DNS, DHCP -IncludeManagementTools
    if (-not $features.Success) { throw 'The Azure Local evaluation underlay features did not install successfully.' }
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '-NoProfile -ExecutionPolicy Bypass -File C:\AzureLocal\Scripts\Initialize-AzureLocal.ps1'
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -StartWhenAvailable
    Register-ScheduledTask -TaskName 'Initialize Azure Local' -Action $action -Trigger $trigger -Settings $settings -User SYSTEM -RunLevel Highest -Force | Out-Null
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut('C:\Users\Public\Desktop\Azure Local logs.lnk')
    $shortcut.TargetPath = "$root\Logs"
    $shortcut.Save()
    if ($features.RestartNeeded -eq 'Yes') {
        Set-AzureLocalDeploymentStatus -State Running -Step 'Azure VM restart' -Message 'Initialization resumes automatically after restart; interactive sign-in is not required.'
        & shutdown.exe /r /t 30 /c 'Continue Azure Local initialization'
        if ($LASTEXITCODE -ne 0) { throw "Could not schedule the Azure Local host restart (exit $LASTEXITCODE)." }
    } else {
        Start-ScheduledTask -TaskName 'Initialize Azure Local'
    }
} catch {
    @{ state = 'Failed'; step = 'Azure VM bootstrap'; message = $_.Exception.Message; updatedAt = [DateTimeOffset]::UtcNow.ToString('o') } |
        ConvertTo-Json | Set-Content -LiteralPath "$root\Logs\DeploymentStatus.json" -Encoding UTF8
    Add-Content -LiteralPath "$root\Logs\Bootstrap.log" -Value "$([DateTimeOffset]::UtcNow.ToString('o')) Bootstrap failed: $($_.Exception.Message)"
    throw
} finally {
    $windowsAdminPasswordBase64 = $null
    $managedDatabaseAdminPasswordBase64 = $null
    $vpnSharedKeyBase64 = $null
}
