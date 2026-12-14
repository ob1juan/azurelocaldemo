param(
    # One or more deployment component names to force re-run, even if a previous run already marked
    # them Completed (e.g. -ForceComponents 'ArcBox-Ubuntu VM','Certificates Setup').
    [string[]]$ForceComponents = @(),

    # Force every deployment component to re-run, ignoring previously recorded Completed status.
    [switch]$ForceAllComponents
)

$ErrorActionPreference = if ([string]::IsNullOrWhiteSpace($env:ErrorActionPreference)) { 'Continue' } else { $env:ErrorActionPreference }

$Env:ArcBoxDir = 'C:\ArcBox'
$Env:ArcBoxLogsDir = "$Env:ArcBoxDir\Logs"
$Env:ArcBoxVMDir = 'F:\Virtual Machines'
$Env:ArcBoxIconDir = "$Env:ArcBoxDir\Icons"
$Env:ArcBoxTestsDir = "$Env:ArcBoxDir\Tests"
$Env:ArcBoxDscDir = "$Env:ArcBoxDir\DSC"
$agentScript = "$Env:ArcBoxDir\agentScript"

# Set variables to execute remote powershell scripts on guest VMs
$nestedVMArcBoxDir = $Env:ArcBoxDir
$tenantId = $env:tenantId
$subscriptionId = $env:subscriptionId
$azureLocation = $env:azureLocation
$resourceGroup = $env:resourceGroup
$namingPrefix = $env:namingPrefix
$autoShutdownTimezone = $env:autoShutdownTimezone
$virtualWanEnabled = [string]::Equals($env:virtualWanEnabled, 'true', [System.StringComparison]::OrdinalIgnoreCase)
$vpnSitePublicIp = $env:vpnSitePublicIp
$vpnGatewayPublicIp = $env:vpnGatewayPublicIp
$azureVnetAddressPrefix = $env:azureVnetAddressPrefix
$hyperVNetworkAddressPrefix = $env:hyperVNetworkAddressPrefix
$ubuntuVpnGatewayIp = if ([string]::IsNullOrWhiteSpace($env:ubuntuVpnGatewayIp)) { '10.10.1.102' } else { $env:ubuntuVpnGatewayIp }

# Shared ArcBox VHD source used by SQL/Ubuntu VM downloads.
$vhdSourceFolder = 'https://jumpstartprodsg.blob.core.windows.net/arcbox/prod/*'

# Default Microsoft fwlink for Azure Migrate appliance Hyper-V VHD.
$defaultAzureMigrateApplianceVhdUrl = 'https://go.microsoft.com/fwlink/?linkid=2191848'

# Default Microsoft short link for the Azure Site Recovery Provider installer.
$defaultAzureSiteRecoveryProviderUrl = 'https://aka.ms/downloaddra_cus'

$integrationRuntimeVersion = [version]'5.62.9520.4'
$integrationRuntimeUrl = 'https://download.microsoft.com/download/e/4/7/e4771905-1079-445b-8bf9-8a1a075d8a10/IntegrationRuntime_5.62.9520.4.msi'
$integrationRuntimeInstallerPath = Join-Path -Path $Env:ArcBoxDir -ChildPath 'IntegrationRuntime_5.62.9520.4.msi'
$integrationRuntimeInstallLogPath = Join-Path -Path $Env:ArcBoxLogsDir -ChildPath 'IntegrationRuntime-install.log'

function Write-Header {
    param(
        [string]$Title
    )

    Write-Host
    Write-Host ('#' * ($Title.Length + 8))
    Write-Host "# - $Title"
    Write-Host ('#' * ($Title.Length + 8))
    Write-Host
}

# Archive existing log file and create new one
$logFilePath = "$Env:ArcBoxLogsDir\ArcServersLogonScript.log"
if (Test-Path $logFilePath) {
    $archivefile = "$Env:ArcBoxLogsDir\ArcServersLogonScript-" + (Get-Date -Format 'yyyyMMddHHmmss')
    Rename-Item -Path $logFilePath -NewName $archivefile -Force
}

Start-Transcript -Path $logFilePath -Force -ErrorAction SilentlyContinue

$DeploymentStatusScript = Join-Path -Path $Env:ArcBoxDir -ChildPath 'DeploymentStatus.ps1'
$CurrentDeploymentComponent = 'Hyper-V network setup'

# Resolve which components should be forced to re-run. Values can come from the script parameters
# or, so the behavior also works when the script is relaunched by the scheduled task, from the
# 'forceComponents' / 'forceAllComponents' environment variables. Component names match the -Name
# values passed to Start-/Complete-DeploymentComponent (e.g. 'ArcBox-Ubuntu VM').
if ((-not $ForceComponents -or $ForceComponents.Count -eq 0) -and -not [string]::IsNullOrWhiteSpace($env:forceComponents)) {
    $ForceComponents = @($env:forceComponents -split '[;,]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}
if (-not $ForceAllComponents -and $env:forceAllComponents -eq 'true') {
    $ForceAllComponents = $true
}
$script:ForceComponents = @($ForceComponents | Where-Object { $_ })
$script:ForceAllComponents = [bool]$ForceAllComponents
if ($script:ForceAllComponents) {
    Write-Host 'Force re-run requested for ALL deployment components; previously completed components will be re-deployed.'
} elseif ($script:ForceComponents.Count -gt 0) {
    Write-Host "Force re-run requested for components: $($script:ForceComponents -join ', ')"
}

function Start-DeploymentComponent {
    param(
        [string]$Name,
        [string]$Message = ''
    )

    $script:CurrentDeploymentComponent = $Name
    if (Test-Path $script:DeploymentStatusScript) {
        & $script:DeploymentStatusScript -Action Start -Component $Name -Message $Message
    }
}

function Test-ComponentCompleted {
    param([string]$Name)

    # Honor on-demand force re-run requests: treating a component as "not completed" makes the
    # guarding 'if (-not (Test-ComponentCompleted ...))' block execute again.
    if ($script:ForceAllComponents) {
        return $false
    }
    if ($script:ForceComponents -and ($script:ForceComponents -contains $Name)) {
        return $false
    }

    $statusFile = "$Env:ArcBoxLogsDir\DeploymentStatus.json"
    if (Test-Path $statusFile) {
        $state = Get-Content $statusFile -Raw | ConvertFrom-Json
        $comp = @($state.Components | Where-Object { $_.Name -eq $Name })
        if ($comp.Count -gt 0 -and $comp[0].Status -eq 'Completed') {
            return $true
        }
    }
    return $false
}

function Complete-DeploymentComponent {
    param(
        [string]$Name = $script:CurrentDeploymentComponent,
        [string]$Message = '',
        [ValidateSet('Completed', 'Failed', 'Skipped')]
        [string]$Status = 'Completed'
    )

    if (Test-Path $script:DeploymentStatusScript) {
        & $script:DeploymentStatusScript -Action Complete -Component $Name -Status $Status -Message $Message
    }
}

# Retries transient Azure failures a bounded number of times so a run can finish without being
# re-run, while still giving up rather than blocking the remaining components forever.
function Invoke-ArcBoxWithRetry {
    param(
        [Parameter(Mandatory = $true)][scriptblock]$ScriptBlock,
        [string]$Operation = 'Azure operation',
        [int]$MaxAttempts = 5,
        [int]$DelaySeconds = 15
    )

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            return & $ScriptBlock
        } catch {
            if ($attempt -eq $MaxAttempts) {
                throw
            }
            Write-Warning "$Operation failed (attempt $attempt of $MaxAttempts): $($_.Exception.Message)"
            Start-Sleep -Seconds $DelaySeconds
        }
    }
}

function Get-ArcBoxInstalledIntegrationRuntime {
    param(
        [Parameter(Mandatory = $true)][version]$MinimumVersion
    )

    $uninstallPaths = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )

    $matchingInstallations = foreach ($uninstallPath in $uninstallPaths) {
        Get-ItemProperty -Path $uninstallPath -ErrorAction SilentlyContinue |
            Where-Object { $_.DisplayName -like 'Microsoft Integration Runtime*' } |
            ForEach-Object {
                try {
                    if ([version]$_.DisplayVersion -ge $MinimumVersion) {
                        $_
                    }
                } catch { }
            }
    }

    return $matchingInstallations |
        Sort-Object -Property { [version]$_.DisplayVersion } -Descending |
        Select-Object -First 1
}

# Task Scheduler hands this task a cached environment block, so the PATH entry added by the Azure
# CLI install earlier in the same boot is not visible yet. Refresh it and fall back to the
# default install directory before any az command runs.
function Initialize-ArcBoxAzureCli {
    if (Get-Command az -ErrorAction SilentlyContinue) {
        return
    }

    $registryPath = @(
        [Environment]::GetEnvironmentVariable('Path', 'Machine')
        [Environment]::GetEnvironmentVariable('Path', 'User')
    ) | Where-Object { $_ }
    if ($registryPath) {
        $env:PATH = $registryPath -join ';'
    }

    if (Get-Command az -ErrorAction SilentlyContinue) {
        Write-Host 'Azure CLI resolved after refreshing PATH from the registry.'
        return
    }

    $cliDirectories = @(
        (Join-Path $env:ProgramFiles 'Microsoft SDKs\Azure\CLI2\wbin')
        (Join-Path ${env:ProgramFiles(x86)} 'Microsoft SDKs\Azure\CLI2\wbin')
    ) | Where-Object { $_ }

    foreach ($cliDirectory in $cliDirectories) {
        if (Test-Path (Join-Path $cliDirectory 'az.cmd')) {
            $env:PATH = "$env:PATH;$cliDirectory"
            Write-Host "Azure CLI resolved from '$cliDirectory'."
            return
        }
    }

    Write-Warning 'Azure CLI is unavailable after refreshing PATH; installing the current Windows MSI.'
    $installerPath = Join-Path $env:TEMP 'AzureCLI.msi'
    $installerUrl = 'https://aka.ms/installazurecliwindowsx64'
    $downloadProgressPreference = $ProgressPreference
    $ProgressPreference = 'SilentlyContinue'
    try {
        Invoke-WebRequest -UseBasicParsing -Uri $installerUrl -OutFile $installerPath -ErrorAction Stop
    } finally {
        $ProgressPreference = $downloadProgressPreference
    }

    $installation = Start-Process msiexec.exe -Wait -PassThru -ArgumentList "/I `"$installerPath`" /quiet /norestart"
    Remove-Item $installerPath -Force -ErrorAction SilentlyContinue
    if ($installation.ExitCode -notin @(0, 3010)) {
        throw "Azure CLI MSI installation failed with exit code $($installation.ExitCode)."
    }

    $registryPath = @(
        [Environment]::GetEnvironmentVariable('Path', 'Machine')
        [Environment]::GetEnvironmentVariable('Path', 'User')
    ) | Where-Object { $_ }
    if ($registryPath) {
        $env:PATH = $registryPath -join ';'
    }

    if (Get-Command az -ErrorAction SilentlyContinue) {
        Write-Host 'Azure CLI resolved after MSI installation.'
        return
    }

    foreach ($cliDirectory in $cliDirectories) {
        if (Test-Path (Join-Path $cliDirectory 'az.cmd')) {
            $env:PATH = "$env:PATH;$cliDirectory"
            Write-Host "Azure CLI resolved from '$cliDirectory' after MSI installation."
            return
        }
    }

    throw 'Azure CLI MSI installation completed, but az.exe could not be resolved.'
}

function Initialize-ArcBoxAzCopy {
    if (Get-Command azcopy -ErrorAction SilentlyContinue) {
        return
    }

    $azCopyDirectory = Join-Path $env:ProgramFiles 'AzCopy'
    $azCopyPath = Join-Path $azCopyDirectory 'azcopy.exe'
    if (Test-Path $azCopyPath) {
        $env:PATH = "$env:PATH;$azCopyDirectory"
        return
    }

    Write-Warning 'AzCopy is unavailable; installing the current Windows ZIP package.'
    $downloadPath = Join-Path $env:TEMP 'azcopy.zip'
    $extractPath = Join-Path $env:TEMP 'azcopy'
    $downloadProgressPreference = $ProgressPreference
    $ProgressPreference = 'SilentlyContinue'
    try {
        Invoke-WebRequest -UseBasicParsing -Uri 'https://aka.ms/downloadazcopy-v10-windows' -OutFile $downloadPath -ErrorAction Stop
    } finally {
        $ProgressPreference = $downloadProgressPreference
    }

    Remove-Item $extractPath -Recurse -Force -ErrorAction SilentlyContinue
    Expand-Archive -Path $downloadPath -DestinationPath $extractPath -Force
    $downloadedAzCopy = Get-ChildItem -Path $extractPath -Filter azcopy.exe -Recurse -File |
        Select-Object -First 1
    if ($null -eq $downloadedAzCopy) {
        throw 'AzCopy archive did not contain azcopy.exe.'
    }

    New-Item -Path $azCopyDirectory -ItemType Directory -Force | Out-Null
    Copy-Item -Path $downloadedAzCopy.FullName -Destination $azCopyPath -Force
    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    if (($machinePath -split ';') -notcontains $azCopyDirectory) {
        [Environment]::SetEnvironmentVariable('Path', "$machinePath;$azCopyDirectory".Trim(';'), [EnvironmentVariableTarget]::Machine)
    }
    $env:PATH = "$env:PATH;$azCopyDirectory"
    Remove-Item $downloadPath -Force -ErrorAction SilentlyContinue
    Remove-Item $extractPath -Recurse -Force -ErrorAction SilentlyContinue
    & $azCopyPath --version | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "AzCopy verification failed with exit code $LASTEXITCODE."
    }
}

function ConvertTo-ArcBoxDhcpClientId {
    param(
        [Parameter(Mandatory = $true)][string]$MacAddress,
        # Use only when the DHCP server reports a client ID that retains the hardware-type byte.
        [switch]$IncludeHardwareTypePrefix
    )

    $hex = ($MacAddress -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
    if ($hex.Length -ne 12) {
        throw "Invalid MAC address '$MacAddress'. Expected 12 hexadecimal digits."
    }

    if ($IncludeHardwareTypePrefix) {
        $hex = '01' + $hex
    }

    return (($hex -split '(.{2})' | Where-Object { $_ }) -join '-')
}

function Get-ArcBoxHostDnsServers {
    <#
    .SYNOPSIS
    Returns the DNS servers to hand to the nested VMs over DHCP, matching the upstream ArcBox
    configuration.

    .DESCRIPTION
    The upstream Microsoft ArcBox (azure_jumpstart_arcbox/artifacts/ArcServersLogonScript.ps1)
    hands the nested VMs Azure's platform DNS server (168.63.129.16) over DHCP option 6. That
    address IS reachable from the nested VMs even though they sit behind New-NetNat on
    10.10.1.0/24: their queries are source-NAT'd to the Hyper-V host's primary NIC IP (a real
    Azure VM IP), so Azure's platform DNS answers them and the response is routed back through the
    NAT. Earlier revisions of this script incorrectly excluded 168.63.129.16 on the assumption
    that nested guests could not use it and substituted public resolvers; that is what broke name
    resolution inside the Ubuntu/SQL guests. This function now mirrors upstream by leading with
    168.63.129.16, then appending any genuinely host-configured resolvers (e.g. a custom VNet DNS
    server), and finally public resolvers only as a last-resort safety net.
    #>
    param(
        [string]$InternalInterfaceAlias = 'vEthernet (InternalNATSwitch)'
    )

    # Azure's platform DNS server. This is the primary resolver the upstream ArcBox hands to the
    # nested VMs and is reachable from them through the NAT (see the .DESCRIPTION above).
    $azurePlatformDns = '168.63.129.16'
    $dnsServers = @($azurePlatformDns)

    # Discover any additional resolvers the host is actually configured with (e.g. a custom VNet
    # DNS server) so custom-DNS deployments keep working. Prefer the default-route interface, then
    # fall back to any other up adapter.
    $hostDnsServers = @()
    $defaultRoute = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Sort-Object -Property RouteMetric, InterfaceMetric |
        Select-Object -First 1

    if ($null -ne $defaultRoute) {
        $hostDnsServers = @(Get-DnsClientServerAddress -InterfaceIndex $defaultRoute.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Select-Object -ExpandProperty ServerAddresses)
    }

    if ($hostDnsServers.Count -eq 0) {
        $candidateInterfaceIndexes = @(Get-NetAdapter -ErrorAction SilentlyContinue |
            Where-Object { $_.Status -eq 'Up' -and $_.Name -ne $InternalInterfaceAlias -and $_.Name -notlike 'vEthernet*' } |
            Select-Object -ExpandProperty ifIndex)

        foreach ($interfaceIndex in $candidateInterfaceIndexes) {
            $hostDnsServers += @(Get-DnsClientServerAddress -InterfaceIndex $interfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                Select-Object -ExpandProperty ServerAddresses)
        }
    }

    # Append host-configured resolvers after the Azure platform DNS, skipping the NAT gateway
    # (10.10.1.1 is a router, not a DNS server) and any duplicate of the platform DNS.
    foreach ($hostDnsServer in $hostDnsServers) {
        if ($hostDnsServer -match '^\d+\.\d+\.\d+\.\d+$' -and $hostDnsServer -ne '10.10.1.1' -and $dnsServers -notcontains $hostDnsServer) {
            $dnsServers += $hostDnsServer
        }
    }

    # Keep public resolvers reachable via the NAT only as a final fallback so the nested VMs can
    # still resolve names (apt packages, Azure Arc onboarding endpoints, app stacks) in the rare
    # case the platform and host resolvers are both unavailable.
    foreach ($publicFallback in @('1.1.1.1', '8.8.8.8')) {
        if ($dnsServers -notcontains $publicFallback) {
            $dnsServers += $publicFallback
        }
    }

    return $dnsServers
}

function Get-ArcBoxHostDnsSuffix {
    <#
    .SYNOPSIS
    Returns the host's connection-specific DNS suffix, handed to the nested VMs as DHCP option 015
    (DnsDomain) so they resolve short names in the same domain as the host (matches upstream ArcBox,
    which uses Get-DnsClient ... ConnectionSpecificSuffix).
    #>
    param(
        [string]$InternalInterfaceAlias = 'vEthernet (InternalNATSwitch)'
    )

    $defaultRoute = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Sort-Object -Property RouteMetric, InterfaceMetric |
        Select-Object -First 1

    if ($null -ne $defaultRoute) {
        $suffix = (Get-DnsClient -InterfaceIndex $defaultRoute.InterfaceIndex -ErrorAction SilentlyContinue |
            Select-Object -First 1 -ExpandProperty ConnectionSpecificSuffix)
        if (-not [string]::IsNullOrWhiteSpace($suffix)) {
            return $suffix
        }
    }

    $suffix = Get-DnsClient -ErrorAction SilentlyContinue |
        Where-Object { $_.InterfaceAlias -ne $InternalInterfaceAlias -and $_.InterfaceAlias -notlike 'vEthernet*' -and -not [string]::IsNullOrWhiteSpace($_.ConnectionSpecificSuffix) } |
        Select-Object -First 1 -ExpandProperty ConnectionSpecificSuffix
    return $suffix
}

function Ensure-ArcBoxDhcpScope {
    <#
    .SYNOPSIS
    Configures the Hyper-V host DHCP service for the ArcBox InternalNAT network.

    .DESCRIPTION
    New-NetNat only provides NAT; it does not hand out addresses. The Ubuntu image uses DHCP for
    initial networking, so the host must provide a real DHCP scope. The
    DHCP role is installed on demand when missing; this function makes the runtime configuration
    idempotent and can be called safely after re-runs or partial deployments.
    #>
    param(
        [string]$ScopeId = '10.10.1.0',
        [string]$ScopeName = 'ArcBox Internal NAT',
        [string]$StartRange = '10.10.1.100',
        [string]$EndRange = '10.10.1.200',
        [string]$SubnetMask = '255.255.255.0',
        [string]$Router = '10.10.1.1',
        [string[]]$DnsServers = @(),
        [string]$DnsDomain = '',
        [timespan]$LeaseDuration = ([timespan]::FromDays(1)),
        [string]$InterfaceAlias = 'vEthernet (InternalNATSwitch)'
    )

    if ($DnsServers.Count -eq 0) {
        $DnsServers = @(Get-ArcBoxHostDnsServers -InternalInterfaceAlias $InterfaceAlias)
    }

    if ([string]::IsNullOrWhiteSpace($DnsDomain)) {
        $DnsDomain = Get-ArcBoxHostDnsSuffix -InternalInterfaceAlias $InterfaceAlias
    }

    if (-not (Get-Command -Name Get-DhcpServerv4Scope -ErrorAction SilentlyContinue)) {
        Import-Module DhcpServer -ErrorAction SilentlyContinue
    }
    if (-not (Get-Command -Name Get-DhcpServerv4Scope -ErrorAction SilentlyContinue) -and $PSVersionTable.PSEdition -eq 'Core') {
        Import-Module DhcpServer -UseWindowsPowerShell -ErrorAction SilentlyContinue
    }

    if (-not (Get-Command -Name Get-DhcpServerv4Scope -ErrorAction SilentlyContinue)) {
        Import-Module ServerManager -ErrorAction SilentlyContinue
        if (-not (Get-Command -Name Install-WindowsFeature -ErrorAction SilentlyContinue) -and $PSVersionTable.PSEdition -eq 'Core') {
            Import-Module ServerManager -UseWindowsPowerShell -ErrorAction SilentlyContinue
        }

        if (Get-Command -Name Install-WindowsFeature -ErrorAction SilentlyContinue) {
            Install-WindowsFeature -Name DHCP -IncludeManagementTools -ErrorAction Stop | Out-Null
        } else {
            throw 'DHCP Server PowerShell cmdlets are not available and Install-WindowsFeature was not found. Install the Windows DHCP Server role on the Hyper-V host.'
        }

        Import-Module DhcpServer -ErrorAction SilentlyContinue
        if (-not (Get-Command -Name Get-DhcpServerv4Scope -ErrorAction SilentlyContinue) -and $PSVersionTable.PSEdition -eq 'Core') {
            Import-Module DhcpServer -UseWindowsPowerShell -ErrorAction Stop
        }
    }

    if (Get-Command -Name Add-DhcpServerSecurityGroup -ErrorAction SilentlyContinue) {
        Add-DhcpServerSecurityGroup -ErrorAction SilentlyContinue
    }
    Set-Service -Name DHCPServer -StartupType Automatic -ErrorAction SilentlyContinue
    if ((Get-Service -Name DHCPServer -ErrorAction Stop).Status -ne 'Running') {
        Start-Service -Name DHCPServer -ErrorAction Stop
    }

    $scope = Get-DhcpServerv4Scope -ScopeId $ScopeId -ErrorAction SilentlyContinue
    if ($null -eq $scope) {
        Add-DhcpServerv4Scope -Name $ScopeName -StartRange $StartRange -EndRange $EndRange -SubnetMask $SubnetMask -LeaseDuration $LeaseDuration -State Active -ErrorAction Stop | Out-Null
    } else {
        Set-DhcpServerv4Scope -ScopeId $ScopeId -Name $ScopeName -LeaseDuration $LeaseDuration -State Active -ErrorAction Stop
    }

    Write-Host "Configuring DHCP DNS servers from Azure VM DNS settings: $($DnsServers -join ', ')"
    # Match upstream ArcBox: set the DNS server list, the DNS domain (option 015), and the router
    # (option 003) so nested VMs resolve names through the Azure platform DNS via the host NAT.
    if ([string]::IsNullOrWhiteSpace($DnsDomain)) {
        Set-DhcpServerv4OptionValue -ScopeId $ScopeId -Router $Router -DnsServer $DnsServers -ErrorAction Stop
    } else {
        Write-Host "Configuring DHCP DNS domain (connection-specific suffix): $DnsDomain"
        Set-DhcpServerv4OptionValue -ScopeId $ScopeId -Router $Router -DnsServer $DnsServers -DnsDomain $DnsDomain -ErrorAction Stop
    }

    if (Get-NetAdapter -Name $InterfaceAlias -ErrorAction SilentlyContinue) {
        $bindings = @(Get-DhcpServerv4Binding -ErrorAction SilentlyContinue)
        foreach ($binding in $bindings) {
            Set-DhcpServerv4Binding -InterfaceAlias $binding.InterfaceAlias -BindingState ($binding.InterfaceAlias -eq $InterfaceAlias) -ErrorAction SilentlyContinue
        }
        Set-DhcpServerv4Binding -InterfaceAlias $InterfaceAlias -BindingState $true -ErrorAction SilentlyContinue
    } else {
        Write-Warning "DHCP scope '$ScopeName' is configured, but interface '$InterfaceAlias' was not found for DHCP binding."
    }
}

function Ensure-ArcBoxVpnNatMappings {
    <#
    .SYNOPSIS
    Forwards IKEv2 and IPsec NAT-T from the Azure VM public endpoint to the nested Ubuntu gateway.

    .DESCRIPTION
    The Ubuntu VM initiates and terminates the strongSwan tunnel, while the Windows Hyper-V host
    performs two layers of NAT (Hyper-V NAT and the Azure public IP mapping). Static UDP mappings
    also let either Azure VPN gateway instance re-establish the tunnel after an idle timeout.
    #>
    param(
        [string]$NatName = 'InternalNat',
        [string]$InternalIPAddress = '10.10.1.102'
    )

    foreach ($port in @(500, 4500)) {
        $matchingMapping = @(Get-NetNatStaticMapping -NatName $NatName -ErrorAction SilentlyContinue |
            Where-Object {
                $_.Protocol -eq 'UDP' -and
                $_.ExternalPort -eq $port -and
                [string]$_.InternalIPAddress -eq $InternalIPAddress -and
                $_.InternalPort -eq $port
            })
        if ($matchingMapping.Count -gt 0) {
            continue
        }

        Get-NetNatStaticMapping -NatName $NatName -ErrorAction SilentlyContinue |
            Where-Object { $_.Protocol -eq 'UDP' -and $_.ExternalPort -eq $port } |
            ForEach-Object {
                Remove-NetNatStaticMapping -StaticMappingID $_.StaticMappingID -Confirm:$false -ErrorAction SilentlyContinue
            }

        Add-NetNatStaticMapping -NatName $NatName -Protocol UDP -ExternalIPAddress '0.0.0.0/0' -ExternalPort $port -InternalIPAddress $InternalIPAddress -InternalPort $port -ErrorAction Stop | Out-Null
    }

    $firewallRuleName = 'ArcBox-vWAN-IKEv2-IPsec'
    Get-NetFirewallRule -Name $firewallRuleName -ErrorAction SilentlyContinue |
        Remove-NetFirewallRule -ErrorAction SilentlyContinue
    New-NetFirewallRule -Name $firewallRuleName -DisplayName 'ArcBox vWAN IKEv2/IPsec' -Direction Inbound -Action Allow -Protocol UDP -LocalPort 500, 4500 -Profile Any | Out-Null
}

function Set-ArcBoxDhcpReservation {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$IPAddress,
        [Parameter(Mandatory = $true)][string]$MacAddress,
        [string]$CurrentIPAddress = '',
        [string]$ScopeId = '10.10.1.0',
        # Windows DHCP reports the ArcBox networkd MAC client ID without this optional prefix.
        [switch]$IncludeHardwareTypePrefix
    )

    Ensure-ArcBoxDhcpScope -ScopeId $ScopeId

    $clientId = ConvertTo-ArcBoxDhcpClientId -MacAddress $MacAddress -IncludeHardwareTypePrefix:$IncludeHardwareTypePrefix
    $normalizedClientId = ($clientId -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
    $normalizedMacAddress = ($MacAddress -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
    $existingReservations = @(Get-DhcpServerv4Reservation -ScopeId $ScopeId -ErrorAction SilentlyContinue)
    foreach ($reservation in $existingReservations) {
        $reservationClientId = ([string]$reservation.ClientId -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
        if ($reservation.IPAddress.IPAddressToString -eq $IPAddress -or
            $reservationClientId -eq $normalizedClientId -or
            $reservationClientId.EndsWith($normalizedMacAddress)) {
            Remove-DhcpServerv4Reservation -ScopeId $ScopeId -ClientId $reservation.ClientId -ErrorAction SilentlyContinue
        }
    }

    # Clear both the target lease and any dynamic lease the guest obtained under its old DUID.
    # Otherwise networkd can renew that still-valid lease instead of requesting the reservation.
    Get-DhcpServerv4Lease -ScopeId $ScopeId -ErrorAction SilentlyContinue |
        Where-Object {
            $leaseClientId = ([string]$_.ClientId -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
            $_.IPAddress.IPAddressToString -eq $IPAddress -or
            (-not [string]::IsNullOrWhiteSpace($CurrentIPAddress) -and $_.IPAddress.IPAddressToString -eq $CurrentIPAddress) -or
            $leaseClientId -eq $normalizedClientId -or
            $leaseClientId.EndsWith($normalizedMacAddress)
        } |
        ForEach-Object { Remove-DhcpServerv4Lease -IPAddress $_.IPAddress -ErrorAction SilentlyContinue }

    Add-DhcpServerv4Reservation -ScopeId $ScopeId -IPAddress $IPAddress -ClientId $clientId -Name $Name -Description "ArcBox reserved address for $Name" -ErrorAction Stop | Out-Null

    Write-Host "DHCP reservation configured: $Name ($clientId) -> $IPAddress"
}

function Set-HostFileEntry {
    param(
        [string]$HostName,
        [string]$IPAddress
    )

    if ([string]::IsNullOrWhiteSpace($HostName) -or [string]::IsNullOrWhiteSpace($IPAddress)) {
        throw "Host file entry requires both host name and IP address. HostName='$HostName', IPAddress='$IPAddress'."
    }

    $hostsPath = Join-Path -Path $env:SystemRoot -ChildPath 'System32\drivers\etc\hosts'
    $existingLines = if (Test-Path $hostsPath) { Get-Content -Path $hostsPath } else { @() }
    $updatedLines = @(
        foreach ($existingLine in $existingLines) {
            $line = [string]$existingLine
            $tokens = @($line -split '\s+' | Where-Object { $_ })
            if ($tokens.Count -lt 2 -or $tokens[0].StartsWith('#')) {
                # Drop previously written malformed entries for this host. A corrupted line such as
                # "10.10.1.102`tArcBox-pgsql" (literal backtick+t, no whitespace) tokenizes as a
                # single token, so it would otherwise be preserved forever and keep the bad IP/host
                # mapping. Remove it when the single token references this host name.
                if ($tokens.Count -eq 1 -and -not $tokens[0].StartsWith('#') -and $tokens[0] -like "*$HostName") {
                    continue
                }
                $line
                continue
            }

            $aliases = @($tokens[1..($tokens.Count - 1)])
            if (-not ($aliases -contains $HostName)) {
                $line
            }
        }
    )

    # Separate the address and host name with a single space, matching the Windows hosts file's own
    # guidance ("separated by at least one space"). An earlier revision used a single-quoted "`t",
    # which is the literal characters backtick+t (not a tab) and mashed the IP and host name into one
    # invalid token (e.g. "10.10.1.102`tArcBox-pgsql"), corrupting the file; a literal space avoids
    # any escape-sequence ambiguity entirely.
    $updatedLines += ('{0} {1}' -f $IPAddress, $HostName)
    Set-Content -Path $hostsPath -Value $updatedLines -Encoding ASCII -Force
    Write-Output "Updated hosts file: $HostName -> $IPAddress"
}

function Wait-ArcBoxVmRunning {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [int]$TimeoutSeconds = 600
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        $vm = Get-VM -Name $Name -ErrorAction Stop
        if ($vm.State -eq 'Running') {
            Write-Host "VM $Name is running."
            return
        }

        if ($vm.State -eq 'Off' -or $vm.State -eq 'Saved') {
            Write-Host "Starting VM $Name. Current state: $($vm.State)"
            Start-VM -Name $Name | Out-Null
        } elseif ($vm.State -eq 'Paused') {
            Write-Host "Resuming VM $Name. Current state: $($vm.State)"
            Resume-VM -Name $Name | Out-Null
        }

        Write-Host "Waiting for VM $Name to start. Current state: $($vm.State)"
        Start-Sleep -Seconds 10
    } while ((Get-Date) -lt $deadline)

    throw "Timed out waiting for VM $Name to reach Running state."
}

function Wait-ArcBoxVmIPv4 {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [int]$TimeoutSeconds = 600
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        $ipAddress = Get-VM -Name $Name -ErrorAction Stop |
            Select-Object -ExpandProperty NetworkAdapters |
            Select-Object -ExpandProperty IPAddresses |
            Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' } |
            Select-Object -First 1

        if (-not [string]::IsNullOrWhiteSpace($ipAddress)) {
            Write-Host "VM $Name has IPv4 address $ipAddress."
            return $ipAddress
        }

        Write-Host "Waiting for VM $Name to report an IPv4 address."
        Start-Sleep -Seconds 10
    } while ((Get-Date) -lt $deadline)

    throw "Timed out waiting for VM $Name to report an IPv4 address."
}

function Get-ArcBoxVmInternalIPv4 {
    <#
    .SYNOPSIS
    Returns the IPv4 address a VM actually obtained on the ArcBox internal subnet, read over
    Hyper-V KVP (no host-to-guest networking required).

    .DESCRIPTION
    Ubuntu's default netplan/systemd-networkd sends a DUID-based DHCP client identifier (RFC 4361)
    rather than its MAC, so the Hyper-V host's MAC-based reservation is frequently not matched and
    the VM receives the first free pool address instead of its reserved IP. Callers should therefore
    use whichever internal-subnet address the VM actually leased rather than assuming the reservation.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$SubnetPrefix = '10.10.1.',
        [int]$TimeoutSeconds = 600
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        $ipAddress = @(Get-VM -Name $Name -ErrorAction Stop |
            Select-Object -ExpandProperty NetworkAdapters |
            Select-Object -ExpandProperty IPAddresses |
            Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' -and $_.StartsWith($SubnetPrefix) }) |
            Select-Object -First 1

        if (-not [string]::IsNullOrWhiteSpace($ipAddress)) {
            Write-Host "VM $Name reported internal IPv4 address $ipAddress."
            return $ipAddress
        }

        Write-Host "Waiting for VM $Name to report an IPv4 address in $SubnetPrefix*."
        Start-Sleep -Seconds 10
    } while ((Get-Date) -lt $deadline)

    throw "Timed out waiting for VM $Name to report an internal IPv4 address in $SubnetPrefix*."
}

function Set-ArcBoxLinuxVmAuthorizedKey {
    <#
    .SYNOPSIS
    Installs the host's SSH public key into a nested Linux VM's authorized_keys using a one-time
    password-authenticated SSH session, so all later key-based SSH/PowerShell-remoting calls work.

    .DESCRIPTION
    The cloud-init seed that previously delivered ssh_authorized_keys was removed, and the Hyper-V
    VMBus file-copy path (Copy-VMFile / Guest Service Interface) is not serviced by this Ubuntu
    image's guest daemon (it fails with 0x80004005). Because the image ships the 'jumpstart' user
    with a known password and SSH is reachable over the host DHCP network, this uses that password
    once (via the Posh-SSH module, which supports password credentials on both Windows PowerShell
    5.1 and PowerShell 7) to append the public key and set correct ~/.ssh ownership/permissions.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$IPAddress,
        [Parameter(Mandatory = $true)][string]$PublicKeyPath,
        [Parameter(Mandatory = $true)][string]$UserName,
        [Parameter(Mandatory = $true)][string]$Password,
        [int]$TimeoutSeconds = 600
    )

    if (-not (Test-Path -Path $PublicKeyPath)) {
        throw "SSH public key not found for installation on '$IPAddress': $PublicKeyPath"
    }

    # After the first run the key is already installed, so prefer the generated id file: probe
    # key-based auth non-interactively and, if it already works, skip the password bootstrap (and
    # the Posh-SSH/password dependency) entirely. The private key sits next to the public key.
    $privateKeyPath = $PublicKeyPath -replace '\.pub$', ''
    if (Test-Path -Path $privateKeyPath) {
        & ssh -i $privateKeyPath -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 "$UserName@$IPAddress" 'true' 2>$null
        if ($LASTEXITCODE -eq 0) {
            Write-Host "SSH key auth to '$UserName@$IPAddress' already works; using the generated id file."
            return
        }
    }

    if (-not (Get-Module -ListAvailable -Name Posh-SSH)) {
        Write-Host 'Installing Posh-SSH module for the password-authenticated SSH key bootstrap.'
        try { Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -ErrorAction SilentlyContinue | Out-Null } catch { }
        if ((Get-PSRepository -Name PSGallery -ErrorAction SilentlyContinue).InstallationPolicy -ne 'Trusted') {
            Set-PSRepository -Name PSGallery -InstallationPolicy Trusted -ErrorAction SilentlyContinue
        }
        Install-Module -Name Posh-SSH -Scope AllUsers -Force -AllowClobber -ErrorAction Stop
    }
    Import-Module Posh-SSH -ErrorAction Stop

    $securePassword = ConvertTo-SecureString -String $Password -AsPlainText -Force
    $credential = New-Object System.Management.Automation.PSCredential ($UserName, $securePassword)

    # Wait until the guest accepts a password SSH session, then install the key. Retry because the
    # VM may still be finishing first boot when this runs.
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $session = $null
    while ($null -eq $session) {
        try {
            $session = New-SSHSession -ComputerName $IPAddress -Credential $credential -AcceptKey -Force -ConnectionTimeout 30 -ErrorAction Stop
        } catch {
            if ((Get-Date) -ge $deadline) {
                throw "Timed out waiting to bootstrap the SSH key on '$IPAddress' using password authentication: $($_.Exception.Message)"
            }
            Write-Host "Waiting for password SSH on '$IPAddress' to bootstrap the SSH key: $($_.Exception.Message)"
            Start-Sleep -Seconds 10
        }
    }

    try {
        # The public key is a single line with no single quotes, so it is safe inside single quotes.
        $publicKey = (Get-Content -Path $PublicKeyPath -Raw).Trim()
        $installKeyCommand = "mkdir -p ~/.ssh && chmod 700 ~/.ssh && touch ~/.ssh/authorized_keys && grep -qxF '$publicKey' ~/.ssh/authorized_keys || printf '%s\n' '$publicKey' >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
        $result = Invoke-SSHCommand -SessionId $session.SessionId -Command $installKeyCommand -ErrorAction Stop
        if ($result.ExitStatus -ne 0) {
            throw "Failed to install SSH public key on '$IPAddress' (exit $($result.ExitStatus)): $($result.Output -join '; ')"
        }
        Write-Host "Installed SSH public key into '$UserName@${IPAddress}:~/.ssh/authorized_keys'."
    } finally {
        Remove-SSHSession -SessionId $session.SessionId -ErrorAction SilentlyContinue | Out-Null
    }
}

function Wait-ArcBoxWindowsVmReady {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][pscredential]$Credential,
        [int]$TimeoutSeconds = 600
    )

    Wait-ArcBoxVmRunning -Name $Name -TimeoutSeconds $TimeoutSeconds
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        try {
            $ready = Invoke-Command -VMName $Name -Credential $Credential -ScriptBlock { 'ready' } -ErrorAction Stop
            if ($ready -contains 'ready') {
                Write-Host "Windows VM $Name is ready for PowerShell Direct commands."
                return
            }
        } catch {
            Write-Host "Waiting for Windows VM $Name PowerShell Direct readiness: $($_.Exception.Message)"
        }

        Start-Sleep -Seconds 10
    } while ((Get-Date) -lt $deadline)

    throw "Timed out waiting for Windows VM $Name to accept PowerShell Direct commands."
}

function Wait-ArcBoxLinuxSshReady {
    param(
        [Parameter(Mandatory = $true)][string]$IPAddress,
        [Parameter(Mandatory = $true)][string]$KeyFilePath,
        [Parameter(Mandatory = $true)][string]$UserName,
        [int]$TimeoutSeconds = 600
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        $session = $null
        try {
            $session = New-PSSession -HostName $IPAddress -KeyFilePath $KeyFilePath -UserName $UserName -ErrorAction Stop
            $ready = Invoke-Command -Session $session -ScriptBlock { 'ready' } -ErrorAction Stop
            if ($ready -contains 'ready') {
                Write-Host "Linux VM at $IPAddress is ready for SSH PowerShell commands."
                return
            }
        } catch {
            Write-Host "Waiting for Linux VM at $IPAddress SSH readiness: $($_.Exception.Message)"
        } finally {
            if ($null -ne $session) {
                Remove-PSSession $session -ErrorAction SilentlyContinue
            }
        }

        Start-Sleep -Seconds 10
    } while ((Get-Date) -lt $deadline)

    throw "Timed out waiting for Linux VM at $IPAddress to accept SSH PowerShell commands."
}

function Copy-FileToLinuxVm {
    <#
    .SYNOPSIS
    Reliably copies a file from the Hyper-V host to a nested Linux VM using scp.
    Normalizes CRLF line endings so shell scripts are not broken by Windows line endings.
    Retries transient failures and throws if the copy ultimately fails.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$LocalPath,
        [Parameter(Mandatory = $true)][string]$RemotePath,
        [Parameter(Mandatory = $true)][string]$IPAddress,
        [Parameter(Mandatory = $true)][string]$KeyFilePath,
        [Parameter(Mandatory = $true)][string]$UserName,
        [int]$TimeoutSeconds = 600,
        [switch]$NormalizeLineEndings
    )

    if (-not (Test-Path -Path $LocalPath)) {
        throw "Local file not found for copy to Linux VM: $LocalPath"
    }

    $sourcePath = $LocalPath
    $tempPath = $null
    if ($NormalizeLineEndings) {
        $tempPath = Join-Path -Path $env:TEMP -ChildPath ('arcbox-' + [System.IO.Path]::GetFileName($LocalPath))
        $content = [System.IO.File]::ReadAllText($LocalPath) -replace "`r`n", "`n" -replace "`r", "`n"
        [System.IO.File]::WriteAllText($tempPath, $content, (New-Object System.Text.UTF8Encoding($false)))
        $sourcePath = $tempPath
    }

    try {
        $target = '{0}@{1}:{2}' -f $UserName, $IPAddress, $RemotePath
        $attempt = 0
        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        while ($true) {
            $attempt++
            $scpOutput = & scp -i $KeyFilePath -o StrictHostKeyChecking=accept-new -o BatchMode=yes -o ConnectTimeout=30 $sourcePath $target 2>&1
            if ($LASTEXITCODE -eq 0) {
                Write-Host "Copied '$LocalPath' to '${IPAddress}:$RemotePath'."
                return
            }

            if ((Get-Date) -ge $deadline) {
                throw "Failed to copy '$LocalPath' to '${IPAddress}:$RemotePath' after $attempt attempts within $TimeoutSeconds seconds (scp exit code $LASTEXITCODE). $scpOutput"
            }

            Write-Host "scp attempt $attempt for '$RemotePath' failed (exit code $LASTEXITCODE). Retrying in 10 seconds..."
            Start-Sleep -Seconds 10
        }
    } finally {
        if ($tempPath -and (Test-Path $tempPath)) {
            Remove-Item -Path $tempPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-ArcBoxLinuxScript {
    <#
    .SYNOPSIS
    Runs a bash command inside a remote Linux PowerShell session, surfaces its output,
    and throws when the command exits with a non-zero status so callers can detect failures.
    #>
    param(
        [Parameter(Mandatory = $true)]$Session,
        [Parameter(Mandatory = $true)][string]$Command
    )

    $result = Invoke-Command -Session $Session -ScriptBlock {
        param($innerCommand)
        $output = bash -c $innerCommand 2>&1
        [pscustomobject]@{
            ExitCode = $LASTEXITCODE
            Output   = ($output | Out-String)
        }
    } -ArgumentList $Command

    if (-not [string]::IsNullOrWhiteSpace($result.Output)) {
        Write-Host $result.Output
    }

    if ($result.ExitCode -ne 0) {
        $errorOutput = [string]$result.Output
        if (-not [string]::IsNullOrWhiteSpace($errorOutput)) {
            $errorOutput = [regex]::Replace($errorOutput, '\s+', ' ').Trim()
            if ($errorOutput.Length -gt 1200) {
                $errorOutput = $errorOutput.Substring(0, 1197) + '...'
            }
            throw "Remote Linux command failed with exit code $($result.ExitCode): $Command Output: $errorOutput"
        }

        throw "Remote Linux command failed with exit code $($result.ExitCode): $Command"
    }
}

function Copy-FileToWindowsVm {
    <#
    .SYNOPSIS
    Reliably copies a file from the Hyper-V host to a nested Windows VM over PowerShell Direct
    (VMBus). Unlike Copy-VMFile -FileSource Host, this does NOT require the Hyper-V Guest Service
    Interface integration component (which is disabled by default), so it works against the
    nested VMs as-is. Retries transient failures, verifies the file landed, and throws on failure.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$VMName,
        [Parameter(Mandatory = $true)][pscredential]$Credential,
        [Parameter(Mandatory = $true)][string]$LocalPath,
        [Parameter(Mandatory = $true)][string]$RemotePath,
        [int]$TimeoutSeconds = 600
    )

    if (-not (Test-Path -Path $LocalPath)) {
        throw "Local file not found for copy to Windows VM: $LocalPath"
    }

    $attempt = 0
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ($true) {
        $attempt++
        $session = $null
        try {
            $session = New-PSSession -VMName $VMName -Credential $Credential -ErrorAction Stop

            $remoteDir = Split-Path -Path $RemotePath -Parent
            if ($remoteDir) {
                Invoke-Command -Session $session -ScriptBlock {
                    param($dir)
                    if (-not (Test-Path -Path $dir)) { New-Item -Path $dir -ItemType Directory -Force | Out-Null }
                } -ArgumentList $remoteDir -ErrorAction Stop
            }

            Copy-Item -Path $LocalPath -Destination $RemotePath -ToSession $session -Force -ErrorAction Stop

            $exists = Invoke-Command -Session $session -ScriptBlock {
                param($path)
                Test-Path -Path $path
            } -ArgumentList $RemotePath -ErrorAction Stop
            if (-not $exists) {
                throw "File '$RemotePath' was not found on '$VMName' after copy."
            }

            Write-Host "Copied '$LocalPath' to '${VMName}:$RemotePath'."
            return
        } catch {
            if ((Get-Date) -ge $deadline) {
                throw "Failed to copy '$LocalPath' to '${VMName}:$RemotePath' after $attempt attempts within $TimeoutSeconds seconds. $($_.Exception.Message)"
            }
            Write-Host "Copy attempt $attempt for '$RemotePath' on '$VMName' failed ($($_.Exception.Message)). Retrying in 10 seconds..."
            Start-Sleep -Seconds 10
        } finally {
            if ($null -ne $session) {
                Remove-PSSession $session -ErrorAction SilentlyContinue
            }
        }
    }
}

# Maps the Windows time zone IDs accepted by the ARM/Bicep template (and Azure DevTest Labs
# auto-shutdown schedule) to their IANA equivalents, which Linux (timedatectl) requires.
$script:WindowsToIanaTimeZone = @{
    'UTC'                            = 'Etc/UTC'
    'Hawaiian Standard Time'         = 'Pacific/Honolulu'
    'Alaskan Standard Time'          = 'America/Anchorage'
    'Pacific Standard Time'          = 'America/Los_Angeles'
    'Mountain Standard Time'         = 'America/Denver'
    'Central Standard Time'          = 'America/Chicago'
    'Eastern Standard Time'          = 'America/New_York'
    'Atlantic Standard Time'         = 'America/Halifax'
    'E. South America Standard Time' = 'America/Sao_Paulo'
    'Argentina Standard Time'        = 'America/Argentina/Buenos_Aires'
    'Greenwich Standard Time'        = 'Atlantic/Reykjavik'
    'GMT Standard Time'              = 'Europe/London'
    'W. Europe Standard Time'        = 'Europe/Berlin'
    'Central Europe Standard Time'   = 'Europe/Budapest'
    'Romance Standard Time'          = 'Europe/Paris'
    'South Africa Standard Time'     = 'Africa/Johannesburg'
    'E. Africa Standard Time'        = 'Africa/Nairobi'
    'Arabian Standard Time'          = 'Asia/Dubai'
    'Russian Standard Time'          = 'Europe/Moscow'
    'India Standard Time'            = 'Asia/Kolkata'
    'China Standard Time'            = 'Asia/Shanghai'
    'Singapore Standard Time'        = 'Asia/Singapore'
    'Tokyo Standard Time'            = 'Asia/Tokyo'
    'AUS Eastern Standard Time'      = 'Australia/Sydney'
    'New Zealand Standard Time'      = 'Pacific/Auckland'
}

function ConvertTo-IanaTimeZone {
    <#
    .SYNOPSIS
    Returns the IANA time zone name for a given Windows time zone ID, for use on Linux.
    #>
    param([Parameter(Mandatory = $true)][string]$WindowsTimeZoneId)

    if ($script:WindowsToIanaTimeZone.ContainsKey($WindowsTimeZoneId)) {
        return $script:WindowsToIanaTimeZone[$WindowsTimeZoneId]
    }
    throw "No IANA time zone mapping is defined for Windows time zone ID '$WindowsTimeZoneId'."
}

trap {
    if (Test-Path $DeploymentStatusScript) {
        Complete-DeploymentComponent -Name $CurrentDeploymentComponent -Status Failed -Message $_.Exception.Message
        & $DeploymentStatusScript -Action Report -Open
    }
    try { Stop-Transcript } catch { }
    throw $_
}

# Remove registry keys that are used to automatically logon the user (only used for first-time setup)
$registryPath = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
$keys = @('AutoAdminLogon', 'DefaultUserName', 'DefaultDomainName', 'DefaultPassword', 'ForceAutoLogon')

foreach ($key in $keys) {
    try {
        Get-ItemProperty -Path $registryPath -Name $key -ErrorAction Stop | Out-Null
        Remove-ItemProperty -Path $registryPath -Name $key
        Write-Host "Removed registry key that are used to automatically logon the user: $key"
    } catch {
        Write-Verbose "Key $key does not exist."
    }
}

# Create desktop shortcut for Logs-folder
$WshShell = New-Object -ComObject WScript.Shell
$LogsPath = 'C:\ArcBox\Logs'
$Shortcut = $WshShell.CreateShortcut("$Env:USERPROFILE\Desktop\Logs.lnk")
$Shortcut.TargetPath = $LogsPath
$shortcut.WindowStyle = 3
$shortcut.Save()

$Shortcut = $WshShell.CreateShortcut("$Env:USERPROFILE\Desktop\Refresh Azure Deployment Status.lnk")
$Shortcut.TargetPath = "$env:windir\System32\WindowsPowerShell\v1.0\powershell.exe"
$Shortcut.Arguments = "-NoProfile -ExecutionPolicy Bypass -File C:\ArcBox\DeploymentStatus.ps1 -Action Report -Open"
$shortcut.Save()

# Configure Windows Terminal as the default terminal application
$registryPath = 'HKCU:\Console\%%Startup'

if (Test-Path $registryPath) {
    Set-ItemProperty -Path $registryPath -Name 'DelegationConsole' -Value '{2EACA947-7F5F-4CFA-BA87-8F7FBEEFBE69}'
    Set-ItemProperty -Path $registryPath -Name 'DelegationTerminal' -Value '{E12CFF52-A866-4C77-9A90-F570A7AA2C6B}'
} else {
    New-Item -Path $registryPath -Force | Out-Null
    Set-ItemProperty -Path $registryPath -Name 'DelegationConsole' -Value '{2EACA947-7F5F-4CFA-BA87-8F7FBEEFBE69}'
    Set-ItemProperty -Path $registryPath -Name 'DelegationTerminal' -Value '{E12CFF52-A866-4C77-9A90-F570A7AA2C6B}'
}


################################################
# Setup Hyper-V server before deploying VMs for each flavor
################################################
if ($Env:flavor -ne 'DevOps') {
    # Shared, deterministic values are defined here (outside the per-component blocks) so that
    # re-running the script to retry only failed components still has every variable it needs,
    # even when earlier components are skipped because they already completed.
    $nestedWindowsUsername = 'Administrator'
    $nestedWindowsPassword = 'JS123!!'
    $secWindowsPassword = ConvertTo-SecureString $nestedWindowsPassword -AsPlainText -Force
    $winCreds = New-Object System.Management.Automation.PSCredential ($nestedWindowsUsername, $secWindowsPassword)
    $SQLvmName = "$namingPrefix-SQL"
    $SQLvmvhdPath = "$Env:ArcBoxVMDir\$namingPrefix-SQL.vhdx"
    $sqlSecondaryVmName = "$namingPrefix-SQL2"
    $sqlSecondaryVhdPath = "$Env:ArcBoxVMDir\$sqlSecondaryVmName.vhdx"
    $sqlSecondaryIp = '10.10.1.103'
    $azureMigrateApplianceVmName = "$namingPrefix-am"
    $azureMigrateApplianceVhdPath = "$Env:ArcBoxVMDir\$azureMigrateApplianceVmName.vhd"
    $azureMigrateApplianceZipPath = "$Env:ArcBoxVMDir\$azureMigrateApplianceVmName.zip"
    $azureMigrateApplianceExtractPath = Join-Path -Path $Env:ArcBoxVMDir -ChildPath "$azureMigrateApplianceVmName-extract"
    $azureMigrateApplianceSwitchName = 'InternalNATSwitch'
    $azureMigrateApplianceVhdUrl = if ([string]::IsNullOrWhiteSpace($env:azureMigrateApplianceVhdUrl)) { $defaultAzureMigrateApplianceVhdUrl } else { $env:azureMigrateApplianceVhdUrl }
    $azureSiteRecoveryProviderUrl = if ([string]::IsNullOrWhiteSpace($env:azureSiteRecoveryProviderUrl)) { $defaultAzureSiteRecoveryProviderUrl } else { $env:azureSiteRecoveryProviderUrl }
    $hyperVHostDesktopPath = Join-Path -Path $Env:USERPROFILE -ChildPath 'Desktop'
    $azureSiteRecoveryProviderInstallerPath = Join-Path -Path $hyperVHostDesktopPath -ChildPath 'MicrosoftAzureSiteRecoveryProvider.exe'
    # Default to the SQL VM's DHCP reservation address; the actual DHCP-assigned IP is discovered
    # over Hyper-V KVP once the VM is running (Windows honors the MAC reservation, so this matches).
    $SQLvmIp = '10.10.1.101'

    if (-not (Test-ComponentCompleted -Name 'Hyper-V network setup')) {
        Start-DeploymentComponent -Name 'Hyper-V network setup' -Message 'Configuring NAT, VM credentials, and Hyper-V host shortcuts.'
        try {

        # Create the NAT network
        Write-Host 'Creating Internal NAT'
        $natName = 'InternalNat'
        $netNat = Get-NetNat -Name $natName -ErrorAction SilentlyContinue
        if ($null -eq $netNat) {
            New-NetNat -Name $natName -InternalIPInterfaceAddressPrefix 10.10.1.0/24
        }

        if ($virtualWanEnabled) {
            Write-Host "Forwarding IKEv2/IPsec NAT-T to the nested Ubuntu gateway at $ubuntuVpnGatewayIp"
            Ensure-ArcBoxVpnNatMappings -NatName $natName -InternalIPAddress $ubuntuVpnGatewayIp
        }

        Write-Host 'Configuring DHCP scope for Internal NAT'
        Ensure-ArcBoxDhcpScope

        Write-Host 'Creating VM Credentials'
        # Hard-coded username and password for the nested VMs
        $nestedWindowsUsername = 'Administrator'
        $nestedWindowsPassword = 'JS123!!'
        
        # Create Windows credential object
        $secWindowsPassword = ConvertTo-SecureString $nestedWindowsPassword -AsPlainText -Force
        $winCreds = New-Object System.Management.Automation.PSCredential ($nestedWindowsUsername, $secWindowsPassword)

        # Creating Hyper-V Manager desktop shortcut
        Write-Host 'Creating Hyper-V Shortcut'
        Copy-Item -Path 'C:\ProgramData\Microsoft\Windows\Start Menu\Programs\Administrative Tools\Hyper-V Manager.lnk' -Destination 'C:\Users\All Users\Desktop' -Force

        $cliDir = New-Item -Path "$Env:ArcBoxDir\.cli\" -Name '.servers' -ItemType Directory -Force
        if (-not $($cliDir.Parent.Attributes.HasFlag([System.IO.FileAttributes]::Hidden))) {
            $folder = Get-Item $cliDir.Parent.FullName -ErrorAction SilentlyContinue
            $folder.Attributes += [System.IO.FileAttributes]::Hidden
        }

        Complete-DeploymentComponent -Name 'Hyper-V network setup' -Message 'NAT, credentials, and Hyper-V host shortcuts are ready.'
        } catch {
            Write-Warning "Component 'Hyper-V network setup' failed: $($_.Exception.Message)"
            Complete-DeploymentComponent -Name 'Hyper-V network setup' -Status Failed -Message $_.Exception.Message
        }
    }

    if (-not (Test-ComponentCompleted -Name 'Azure Site Recovery Provider download')) {
        Start-DeploymentComponent -Name 'Azure Site Recovery Provider download' -Message 'Downloading the Azure Site Recovery Provider installer to the Hyper-V host desktop.'
        try {

        Write-Header 'Download Azure Site Recovery Provider'

        if (-not (Test-Path -Path $hyperVHostDesktopPath)) {
            New-Item -Path $hyperVHostDesktopPath -ItemType Directory -Force | Out-Null
        }

        $existingAsrProviderInstaller = Get-Item -Path $azureSiteRecoveryProviderInstallerPath -ErrorAction SilentlyContinue
        if ($null -eq $existingAsrProviderInstaller -or $existingAsrProviderInstaller.Length -eq 0) {
            if ($null -ne $existingAsrProviderInstaller -and $existingAsrProviderInstaller.Length -eq 0) {
                Remove-Item -Path $azureSiteRecoveryProviderInstallerPath -Force -ErrorAction SilentlyContinue
            }

            $bitsTransferAvailable = $null -ne (Get-Command Start-BitsTransfer -ErrorAction SilentlyContinue)
            if ($bitsTransferAvailable) {
                Write-Host "Downloading Azure Site Recovery Provider via BITS: $azureSiteRecoveryProviderUrl"
                Start-BitsTransfer -Source "$azureSiteRecoveryProviderUrl" -Destination "$azureSiteRecoveryProviderInstallerPath" -ErrorAction Stop
            } else {
                Write-Host "Downloading Azure Site Recovery Provider via WebRequest: $azureSiteRecoveryProviderUrl"
                $progressPreference = $ProgressPreference
                $ProgressPreference = 'SilentlyContinue'
                try {
                    Invoke-WebRequest -Uri "$azureSiteRecoveryProviderUrl" -OutFile "$azureSiteRecoveryProviderInstallerPath" -UseBasicParsing -ErrorAction Stop
                } finally {
                    $ProgressPreference = $progressPreference
                }
            }
        } else {
            Write-Host "Azure Site Recovery Provider installer already exists on the Hyper-V host desktop: $azureSiteRecoveryProviderInstallerPath"
        }

        if (-not (Test-Path $azureSiteRecoveryProviderInstallerPath) -or (Get-Item $azureSiteRecoveryProviderInstallerPath).Length -eq 0) {
            throw "Download of Azure Site Recovery Provider failed - file not found or empty: $azureSiteRecoveryProviderInstallerPath"
        }

        Complete-DeploymentComponent -Name 'Azure Site Recovery Provider download' -Message "Azure Site Recovery Provider installer is available on the Hyper-V host desktop: $azureSiteRecoveryProviderInstallerPath"
        } catch {
            Write-Warning "Component 'Azure Site Recovery Provider download' failed: $($_.Exception.Message)"
            Complete-DeploymentComponent -Name 'Azure Site Recovery Provider download' -Status Failed -Message $_.Exception.Message
        }
    }

    if (-not (Test-ComponentCompleted -Name 'Azure resource provider registration')) {
        Start-DeploymentComponent -Name 'Azure resource provider registration' -Message 'Logging in with managed identity and registering required Arc, Azure Migrate, and Data Migration providers.'
        try {

        # Required for CLI commands
        Write-Header 'Az CLI Login'
        # The orchestrator can install Azure CLI itself if the WinGet package phase was delayed or failed.
        Invoke-ArcBoxWithRetry -Operation 'Azure CLI managed identity login' -MaxAttempts 20 -DelaySeconds 30 -ScriptBlock {
            Initialize-ArcBoxAzureCli
            az login --identity --only-show-errors | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "az login --identity exited with code $LASTEXITCODE." }
            az account set -s $subscriptionId --only-show-errors
            if ($LASTEXITCODE -ne 0) { throw "az account set exited with code $LASTEXITCODE." }
        }

        Write-Header 'Register Arc, Azure Migrate, and Data Migration resource providers'
        $requiredResourceProviders = @(
            'Microsoft.HybridCompute'
            'Microsoft.GuestConfiguration'
            'Microsoft.Migrate'
            'Microsoft.DataMigration'
        )

        $unregisteredProviders = @()
        foreach ($providerNamespace in $requiredResourceProviders) {
            try {
                Invoke-ArcBoxWithRetry -Operation "Registering resource provider $providerNamespace" -ScriptBlock {
                    $registrationState = (az provider show --namespace $providerNamespace --query registrationState -o tsv --only-show-errors)
                    if ($registrationState -ne 'Registered') {
                        Write-Host "Registering provider $providerNamespace"
                        az provider register --namespace $providerNamespace --wait --only-show-errors
                        $registrationState = (az provider show --namespace $providerNamespace --query registrationState -o tsv --only-show-errors)
                    }

                    if ($registrationState -ne 'Registered') {
                        throw "Provider $providerNamespace is in state '$registrationState'. Expected 'Registered'."
                    }
                }

                Write-Host "Provider $providerNamespace is Registered"
            } catch {
                Write-Warning "Provider $providerNamespace could not be registered: $($_.Exception.Message)"
                $unregisteredProviders += $providerNamespace
            }
        }

        if ($unregisteredProviders.Count -gt 0) {
            throw "Resource providers not registered: $($unregisteredProviders -join ', ')."
        }

        Complete-DeploymentComponent -Name 'Azure resource provider registration' -Message 'Required Arc, Azure Migrate, and Data Migration resource providers are registered.'
        } catch {
            Write-Warning "Component 'Azure resource provider registration' failed: $($_.Exception.Message)"
            Complete-DeploymentComponent -Name 'Azure resource provider registration' -Status Failed -Message $_.Exception.Message
        }
    }

    # Components below depend on this context, so a failure here is reported but must not abort the run.
    Write-Header 'Az PowerShell Login'
    try {
        Invoke-ArcBoxWithRetry -Operation 'Az PowerShell managed identity login' -ScriptBlock {
            Connect-AzAccount -Identity -Tenant $tenantId -Subscription $subscriptionId -ErrorAction Stop | Out-Null
        }
    } catch {
        Write-Warning "Az PowerShell login failed; components that require an Azure context will fail: $($_.Exception.Message)"
    }

    if (-not (Test-ComponentCompleted -Name 'Azure Migrate Appliance VM')) {
        Start-DeploymentComponent -Name 'Azure Migrate Appliance VM' -Message "Downloading the Azure Migrate appliance ZIP, extracting the VHD, and creating Hyper-V VM $azureMigrateApplianceVmName."
        try {

        Write-Header 'Preparing Azure Migrate Appliance VM'
        Write-Host "Arc onboarding is intentionally skipped for $azureMigrateApplianceVmName. This VM is deployed only for Azure Migrate appliance usage."

        if (-not (Test-Path $azureMigrateApplianceVhdPath)) {
            Write-Host 'Azure Migrate appliance VHD not found locally. Downloading ZIP package and extracting appliance VHD...'

            if ([string]::IsNullOrWhiteSpace($azureMigrateApplianceVhdUrl)) {
                throw "Azure Migrate appliance VHD URL is empty. Set environment variable 'azureMigrateApplianceVhdUrl' and rerun."
            }

            if (Test-Path $azureMigrateApplianceZipPath) {
                Remove-Item -Path $azureMigrateApplianceZipPath -Force -ErrorAction SilentlyContinue
            }
            if (Test-Path $azureMigrateApplianceExtractPath) {
                Remove-Item -Path $azureMigrateApplianceExtractPath -Recurse -Force -ErrorAction SilentlyContinue
            }

            # azcopy is designed for Azure Blob/File Storage and cannot follow HTTP fwlink redirects.
            # Use BITS (Background Intelligent Transfer Service) instead, which handles arbitrary HTTPS
            # downloads including multi-step redirects. Fall back to Invoke-WebRequest if BITS is unavailable.
            $bitsTransferAvailable = $null -ne (Get-Command Start-BitsTransfer -ErrorAction SilentlyContinue)
            if ($bitsTransferAvailable) {
                Write-Host "Downloading Azure Migrate appliance package via BITS: $azureMigrateApplianceVhdUrl"
                Start-BitsTransfer -Source "$azureMigrateApplianceVhdUrl" -Destination "$azureMigrateApplianceZipPath" -ErrorAction Stop
            } else {
                Write-Host "Downloading Azure Migrate appliance package via WebRequest: $azureMigrateApplianceVhdUrl"
                $progressPreference = $ProgressPreference
                $ProgressPreference = 'SilentlyContinue'
                try {
                    Invoke-WebRequest -Uri "$azureMigrateApplianceVhdUrl" -OutFile "$azureMigrateApplianceZipPath" -UseBasicParsing -ErrorAction Stop
                } finally {
                    $ProgressPreference = $progressPreference
                }
            }

            if (-not (Test-Path $azureMigrateApplianceZipPath) -or (Get-Item $azureMigrateApplianceZipPath).Length -eq 0) {
                throw "Download of Azure Migrate appliance package failed - file not found or empty: $azureMigrateApplianceZipPath"
            }

            Expand-Archive -Path $azureMigrateApplianceZipPath -DestinationPath $azureMigrateApplianceExtractPath -Force
            $extractedApplianceVhd = Get-ChildItem -Path $azureMigrateApplianceExtractPath -Filter '*.vhd' -Recurse -File -ErrorAction SilentlyContinue |
                Sort-Object -Property FullName |
                Select-Object -First 1

            if ($null -eq $extractedApplianceVhd) {
                throw "No .vhd file was found after extracting '$azureMigrateApplianceZipPath'."
            }

            Move-Item -Path $extractedApplianceVhd.FullName -Destination $azureMigrateApplianceVhdPath -Force
            Remove-Item -Path $azureMigrateApplianceExtractPath -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $azureMigrateApplianceZipPath -Force -ErrorAction SilentlyContinue
        }

        if (-not (Get-VMSwitch -Name $azureMigrateApplianceSwitchName -ErrorAction SilentlyContinue)) {
            throw "Hyper-V switch '$azureMigrateApplianceSwitchName' was not found."
        }

        $existingApplianceVm = Get-VM -Name $azureMigrateApplianceVmName -ErrorAction SilentlyContinue
        if ($null -eq $existingApplianceVm) {
            New-VM -Name $azureMigrateApplianceVmName -Generation 1 -MemoryStartupBytes 8GB -Path $Env:ArcBoxVMDir -SwitchName $azureMigrateApplianceSwitchName -VHDPath $azureMigrateApplianceVhdPath | Out-Null
            Set-VMProcessor -VMName $azureMigrateApplianceVmName -Count 4
        } else {
            Write-Host "Azure Migrate appliance VM '$azureMigrateApplianceVmName' already exists."
        }

        Set-VM -Name $azureMigrateApplianceVmName -AutomaticStopAction ShutDown -AutomaticStartAction Start
        if ((Get-VM -Name $azureMigrateApplianceVmName).State -ne 'Running') {
            Start-VM -Name $azureMigrateApplianceVmName | Out-Null
        }

        $azureMigrateApplianceIp = Wait-ArcBoxVmIPv4 -Name $azureMigrateApplianceVmName
        Set-HostFileEntry -HostName $azureMigrateApplianceVmName -IPAddress $azureMigrateApplianceIp

        # Create a local shortcut that opens Hyper-V VM console (vmconnect) directly to the
        # Azure Migrate appliance VM. The deployment status report links to this shortcut.
        $applianceConsoleShortcutPath = Join-Path -Path $Env:ArcBoxLogsDir -ChildPath 'Open Azure Migrate Appliance Console.lnk'
        $applianceConsoleShortcut = $WshShell.CreateShortcut($applianceConsoleShortcutPath)
        $applianceConsoleShortcut.TargetPath = "$env:windir\System32\vmconnect.exe"
        $applianceConsoleShortcut.Arguments = "localhost $azureMigrateApplianceVmName"
        $applianceConsoleShortcut.WorkingDirectory = "$env:windir\System32"
        $applianceConsoleShortcut.IconLocation = "$env:windir\System32\vmconnect.exe,0"
        $applianceConsoleShortcut.Save()

        Complete-DeploymentComponent -Name 'Azure Migrate Appliance VM' -Message "Azure Migrate appliance VM '$azureMigrateApplianceVmName' is running at $azureMigrateApplianceIp (not Arc-enabled)."
        } catch {
            Write-Warning "Component 'Azure Migrate Appliance VM' failed: $($_.Exception.Message)"
            Complete-DeploymentComponent -Name 'Azure Migrate Appliance VM' -Status Failed -Message $_.Exception.Message
        }
    }

    $existingVMDisk = Get-AzDisk -ResourceGroupName $env:resourceGroup | Where-Object name -Like *VMsDisk

    # Update disk IOPS and throughput before downloading nested VMs
    az disk update --resource-group $env:resourceGroup --name $existingVMDisk.Name --disk-iops-read-write 80000 --disk-mbps-read-write 1200
    Initialize-ArcBoxAzCopy

    $vhdImageToDownload = 'ArcBox-SQL-DEV.vhdx'
    if ($Env:sqlServerEdition -eq 'Standard') {
        $vhdImageToDownload = 'ArcBox-SQL-STD.vhdx'
    } elseif ($Env:sqlServerEdition -eq 'Enterprise') {
        $vhdImageToDownload = 'ArcBox-SQL-ENT.vhdx'
    }


    if (-not (Test-ComponentCompleted -Name 'ArcBox-SQL VM')) {
        Start-DeploymentComponent -Name 'ArcBox-SQL VM' -Message 'Downloading SQL VHD and creating the nested SQL Hyper-V VM.'
        try {

        Write-Host 'Fetching SQL VM'
        $SQLvmName = "$namingPrefix-SQL"
        $SQLvmvhdPath = "$Env:ArcBoxVMDir\$namingPrefix-SQL.vhdx"

        # Verify if VHD files already downloaded especially when re-running this script
        if (!(Test-Path $SQLvmvhdPath)) {
            Write-Output 'Downloading nested VMs VHDX file for SQL. This can take some time, hold tight...'
            azcopy cp $vhdSourceFolder $Env:ArcBoxVMDir --include-pattern "$vhdImageToDownload" --recursive=true --check-length=false --log-level=ERROR

            # Rename VHD file
            Rename-Item -Path "$Env:ArcBoxVMDir\$vhdImageToDownload" -NewName $SQLvmvhdPath -Force
        }

        # Create the nested VMs if not already created
        Write-Header 'Create Hyper-V VMs'

        # Create the nested SQL VMs
        $sqlDscConfigurationFile = "$Env:ArcBoxDscDir\virtual_machines_sql.dsc.yml"
        (Get-Content -Path $sqlDscConfigurationFile) -replace 'namingPrefixStage', $namingPrefix | Set-Content -Path $sqlDscConfigurationFile
        winget configure --file C:\ArcBox\DSC\virtual_machines_sql.dsc.yml --accept-configuration-agreements --disable-interactivity

        $sqlVmMacAddress = (Get-VMNetworkAdapter -VMName $SQLvmName -ErrorAction Stop | Select-Object -First 1 -ExpandProperty MacAddress)
        Set-ArcBoxDhcpReservation -Name $SQLvmName -IPAddress '10.10.1.101' -MacAddress $sqlVmMacAddress

        # Restarting Windows VM Network Adapters
        Write-Host 'Restarting Network Adapters'
        Wait-ArcBoxWindowsVmReady -Name $SQLvmName -Credential $winCreds
        Invoke-Command -VMName $SQLvmName -ScriptBlock { Get-NetAdapter | Restart-NetAdapter } -Credential $winCreds

        Write-Host 'Ensuring nested SQL VM uses DHCP for IP and DNS'
        Invoke-Command -VMName $SQLvmName -ScriptBlock {
            $netAdapter = Get-NetAdapter | Where-Object { $_.Status -eq 'Up' } | Select-Object -First 1
            if ($netAdapter) {
                # Use the host DHCP scope (which provides the gateway, DNS, and a MAC reservation for
                # this VM) instead of a fixed IP. Clear any static configuration first, then renew.
                Remove-NetIPAddress -InterfaceAlias $netAdapter.Name -AddressFamily IPv4 -Confirm:$false -ErrorAction SilentlyContinue
                Remove-NetRoute -InterfaceAlias $netAdapter.Name -AddressFamily IPv4 -Confirm:$false -ErrorAction SilentlyContinue
                Set-NetIPInterface -InterfaceAlias $netAdapter.Name -AddressFamily IPv4 -Dhcp Enabled
                Set-DnsClientServerAddress -InterfaceAlias $netAdapter.Name -ResetServerAddresses
                ipconfig /renew | Out-Null
            }
        } -Credential $winCreds

        Start-Sleep -Seconds 20
        Wait-ArcBoxWindowsVmReady -Name $SQLvmName -Credential $winCreds

        # Discover the DHCP-assigned address via Hyper-V KVP rather than assuming a fixed IP. Windows
        # honors the host's MAC-based reservation, so this is normally 10.10.1.101.
        $SQLvmIp = Get-ArcBoxVmInternalIPv4 -Name $SQLvmName -SubnetPrefix '10.10.1.'
        Write-Host "SQL VM is reachable at DHCP-assigned IPv4 $SQLvmIp."

        # Rename server if hostname is not as ArcBox-SQL or doesn't match naming prefix
        $hostname = Invoke-Command -VMName $SQLvmName -ScriptBlock { hostname } -Credential $winCreds

        if ($hostname -ne $SQLvmName) {

            Write-Header 'Renaming the nested SQL VM'
            Invoke-Command -VMName $SQLvmName -ScriptBlock { Rename-Computer -NewName $using:SQLvmName -Restart } -Credential $winCreds

            Write-Host 'Waiting for the nested Windows SQL VM to come back online.'
            Wait-ArcBoxWindowsVmReady -Name $SQLvmName -Credential $winCreds
            Write-Host 'VM has rebooted successfully!'
        }

        # Enable Windows Firewall rule for SQL Server
        Invoke-Command -VMName $SQLvmName -ScriptBlock { New-NetFirewallRule -DisplayName 'Allow SQL Server TCP 1433' -Direction Inbound -Protocol TCP -LocalPort 1433 -Action Allow } -Credential $winCreds

        # Copy installation script to nested Windows VMs
        Write-Output 'Transferring installation script to nested Windows VMs...'
        Copy-FileToWindowsVm -VMName $SQLvmName -Credential $winCreds -LocalPath "$agentScript\installArcAgent.ps1" -RemotePath "$nestedVMArcBoxDir\installArcAgent.ps1"

        Complete-DeploymentComponent -Name 'ArcBox-SQL VM' -Message 'SQL VM is created, renamed, networked, and ready for Arc onboarding.'
        } catch {
            Write-Warning "Component 'ArcBox-SQL VM' failed: $($_.Exception.Message)"
            Complete-DeploymentComponent -Name 'ArcBox-SQL VM' -Status Failed -Message $_.Exception.Message
        }
    }

    if (-not (Test-ComponentCompleted -Name 'ArcBox-SQL2 VM')) {
        Start-DeploymentComponent -Name 'ArcBox-SQL2 VM' -Message 'Creating an independent SQL replica from the original SQL image.'
        try {
            if (-not (Test-Path -LiteralPath $sqlSecondaryVhdPath)) {
                azcopy cp $vhdSourceFolder $Env:ArcBoxVMDir --include-pattern "$vhdImageToDownload" --recursive=true --overwrite=true --check-length=false --log-level=ERROR
                if ($LASTEXITCODE -ne 0) { throw "SQL2 image download exited with code $LASTEXITCODE." }
                $downloadedVhd = Join-Path $Env:ArcBoxVMDir $vhdImageToDownload
                if (-not (Test-VHD -Path $downloadedVhd -ErrorAction Stop)) {
                    throw "The downloaded SQL2 image is not a valid VHD: $downloadedVhd"
                }
                Move-Item -LiteralPath $downloadedVhd -Destination $sqlSecondaryVhdPath -ErrorAction Stop
            }
            $secondaryVm = Get-VM -Name $sqlSecondaryVmName -ErrorAction SilentlyContinue
            $newSecondaryVm = $null -eq $secondaryVm
            if ($newSecondaryVm) {
                New-VM -Name $sqlSecondaryVmName -Generation 2 -MemoryStartupBytes 6GB `
                    -Path $Env:ArcBoxVMDir -SwitchName 'InternalNATSwitch' -VHDPath $sqlSecondaryVhdPath -ErrorAction Stop | Out-Null
                Set-VMProcessor -VMName $sqlSecondaryVmName -Count 2 -ErrorAction Stop
            }
            Set-VM -Name $sqlSecondaryVmName -AutomaticStartAction Start -AutomaticStopAction ShutDown -ErrorAction Stop
            if ((Get-VM -Name $sqlSecondaryVmName).State -ne 'Running') {
                Start-VM -Name $sqlSecondaryVmName -ErrorAction Stop | Out-Null
            }
            $secondaryMac = Get-VMNetworkAdapter -VMName $sqlSecondaryVmName -ErrorAction Stop | Select-Object -First 1 -ExpandProperty MacAddress
            Set-ArcBoxDhcpReservation -Name $sqlSecondaryVmName -IPAddress $sqlSecondaryIp -MacAddress $secondaryMac
            Wait-ArcBoxWindowsVmReady -Name $sqlSecondaryVmName -Credential $winCreds
            Invoke-Command -VMName $sqlSecondaryVmName -Credential $winCreds -ErrorAction Stop -ScriptBlock {
                param($NewReplica)
                $ErrorActionPreference = 'Stop'
                $adapter = Get-NetAdapter | Where-Object Status -eq 'Up' | Select-Object -First 1
                if ($null -eq $adapter) { throw 'SQL2 has no active network adapter.' }
                if ($NewReplica) {
                    New-Item -Path 'C:\ArcBox' -ItemType Directory -Force | Out-Null
                    New-Item -Path 'C:\ArcBox\SqlAvailabilityReplica.pending' -ItemType File -Force | Out-Null
                }
                if ((Get-NetIPInterface -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4).Dhcp -ne 'Enabled') {
                    Remove-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -Confirm:$false
                    Remove-NetRoute -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -Confirm:$false
                    Set-NetIPInterface -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -Dhcp Enabled
                }
                Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ResetServerAddresses
                ipconfig /renew | Out-Null
                if ($LASTEXITCODE -ne 0) { throw "SQL2 DHCP renewal exited with code $LASTEXITCODE." }
            } -ArgumentList $newSecondaryVm
            $secondaryHostname = Invoke-Command -VMName $sqlSecondaryVmName -Credential $winCreds -ScriptBlock { $env:COMPUTERNAME } -ErrorAction Stop
            if ($secondaryHostname -ne $sqlSecondaryVmName) {
                Invoke-Command -VMName $sqlSecondaryVmName -Credential $winCreds -ScriptBlock {
                    Rename-Computer -NewName $using:sqlSecondaryVmName -Restart -ErrorAction Stop
                } -ErrorAction Stop
                Start-Sleep -Seconds 20
                Wait-ArcBoxWindowsVmReady -Name $sqlSecondaryVmName -Credential $winCreds
            }
            $actualSecondaryIp = Get-ArcBoxVmInternalIPv4 -Name $sqlSecondaryVmName -SubnetPrefix '10.10.1.'
            if ($actualSecondaryIp -ne $sqlSecondaryIp) {
                throw "SQL2 acquired '$actualSecondaryIp' instead of reserved address '$sqlSecondaryIp'."
            }
            Set-HostFileEntry -HostName $sqlSecondaryVmName -IPAddress $sqlSecondaryIp
            Complete-DeploymentComponent -Name 'ArcBox-SQL2 VM' -Message "SQL2 is running at $sqlSecondaryIp with its own VHD."
        } catch {
            Write-Warning "Component 'ArcBox-SQL2 VM' failed: $($_.Exception.Message)"
            Complete-DeploymentComponent -Name 'ArcBox-SQL2 VM' -Status Failed -Message $_.Exception.Message
        }
    }

    if (-not (Test-ComponentCompleted -Name 'ArcBox-SQL Arc onboarding')) {
        Start-DeploymentComponent -Name 'ArcBox-SQL Arc onboarding' -Message 'Installing the Azure Connected Machine agent on the SQL VM.'
        try {

        Write-Header 'Onboarding Arc-enabled servers'

        # Onboarding the nested VMs as Azure Arc-enabled servers
        Write-Output 'Onboarding the nested Windows VMs as Azure Arc-enabled servers'
        $accessToken = ConvertFrom-SecureString ((Get-AzAccessToken -AsSecureString).Token) -AsPlainText
        Invoke-Command -VMName $SQLvmName -ScriptBlock { powershell -File $Using:nestedVMArcBoxDir\installArcAgent.ps1 -accessToken $using:accessToken, -tenantId $Using:tenantId, -subscriptionId $Using:subscriptionId, -resourceGroup $Using:resourceGroup, -azureLocation $Using:azureLocation } -Credential $winCreds
        Write-Output 'Azure Arc client installation command completed on SQL VM.'

        # Installing the Azure Connected Machine agent only onboards the server; the SQL Server Arc
        # extension (WindowsAgent.SqlServer) must be installed separately, otherwise the SQL instance
        # is never surfaced as an Arc-enabled SQL Server resource. Install it from the host using the
        # managed identity context already established with Connect-AzAccount -Identity.
        Write-Header 'Installing SQL Server - Azure Arc extension on the SQL VM'

        if (-not (Get-Module -ListAvailable -Name Az.ConnectedMachine)) {
            Write-Host 'Installing Az.ConnectedMachine module for the SQL Server Arc extension.'
            try { Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -ErrorAction SilentlyContinue | Out-Null } catch { }
            if ((Get-PSRepository -Name PSGallery -ErrorAction SilentlyContinue).InstallationPolicy -ne 'Trusted') {
                Set-PSRepository -Name PSGallery -InstallationPolicy Trusted -ErrorAction SilentlyContinue
            }
            Install-Module -Name Az.ConnectedMachine -Scope AllUsers -Force -AllowClobber -ErrorAction Stop
        }
        Import-Module Az.ConnectedMachine -ErrorAction Stop

        # The Arc-enabled server resource is created by 'azcmagent connect' running inside the VM, so
        # it may not be visible in Azure the instant the command returns. Poll until it appears before
        # assigning roles or installing the extension. The Arc machine name is the VM's hostname,
        # which was set to $SQLvmName earlier in this script.
        $sqlArcMachine = $null
        $sqlArcDeadline = (Get-Date).AddSeconds(600)
        do {
            $sqlArcMachine = Get-AzConnectedMachine -ResourceGroupName $resourceGroup -Name $SQLvmName -ErrorAction SilentlyContinue
            if ($null -ne $sqlArcMachine) { break }
            Write-Host "Waiting for Arc-enabled server '$SQLvmName' to register in resource group '$resourceGroup'."
            Start-Sleep -Seconds 15
        } while ((Get-Date) -lt $sqlArcDeadline)

        if ($null -eq $sqlArcMachine) {
            throw "Arc-enabled server '$SQLvmName' did not register in resource group '$resourceGroup'; cannot install the SQL Server Arc extension."
        }

        # The SQL Server Arc extension uses the Arc machine's managed identity to create the SQL
        # Server - Azure Arc resources, which requires the 'Azure Connected SQL Server Onboarding'
        # role on the resource group. Assign it if it is not already present.
        $sqlArcIdentityPrincipalId = $sqlArcMachine.IdentityPrincipalId
        if (-not [string]::IsNullOrWhiteSpace($sqlArcIdentityPrincipalId)) {
            $existingSqlOnboardingRole = Get-AzRoleAssignment -ObjectId $sqlArcIdentityPrincipalId -RoleDefinitionName 'Azure Connected SQL Server Onboarding' -ResourceGroupName $resourceGroup -ErrorAction SilentlyContinue
            if (-not $existingSqlOnboardingRole) {
                Write-Host "Assigning 'Azure Connected SQL Server Onboarding' role to the SQL Arc machine identity."
                New-AzRoleAssignment -ObjectId $sqlArcIdentityPrincipalId -RoleDefinitionName 'Azure Connected SQL Server Onboarding' -ResourceGroupName $resourceGroup -ErrorAction SilentlyContinue | Out-Null
            }
        } else {
            Write-Warning "Arc-enabled server '$SQLvmName' has no managed identity principal id; the SQL Server Arc extension may be unable to create SQL resources."
        }

        $sqlExtensionName = 'WindowsAgent.SqlServer'
        $sqlExtensionSettings = @{ SqlManagement = @{ IsEnabled = $true } }
        $sqlExtensionTerminalStates = @('Succeeded', 'Failed', 'Canceled', 'Cancelled')
        $sqlExtension = $null
        $shouldCreateSqlExtension = $true
        $sqlExtensionDeadline = (Get-Date).AddSeconds(900)

        do {
            $existingSqlExtension = Get-AzConnectedMachineExtension -ResourceGroupName $resourceGroup -MachineName $SQLvmName -Name $sqlExtensionName -ErrorAction SilentlyContinue
            if ($null -eq $existingSqlExtension) {
                break
            }

            switch ([string]$existingSqlExtension.ProvisioningState) {
                'Succeeded' {
                    Write-Output "SQL Server - Azure Arc extension is already installed on '$SQLvmName'."
                    $sqlExtension = $existingSqlExtension
                    $shouldCreateSqlExtension = $false
                    break
                }
                'Failed' {
                    Write-Warning "Existing SQL Server - Azure Arc extension on '$SQLvmName' is in Failed state. Removing it before retrying."
                    Remove-AzConnectedMachineExtension -ResourceGroupName $resourceGroup -MachineName $SQLvmName -Name $sqlExtensionName -Force -ErrorAction Stop
                    Start-Sleep -Seconds 15
                }
                'Canceled' {
                    Write-Warning "Existing SQL Server - Azure Arc extension on '$SQLvmName' is in Canceled state. Removing it before retrying."
                    Remove-AzConnectedMachineExtension -ResourceGroupName $resourceGroup -MachineName $SQLvmName -Name $sqlExtensionName -Force -ErrorAction Stop
                    Start-Sleep -Seconds 15
                }
                'Cancelled' {
                    Write-Warning "Existing SQL Server - Azure Arc extension on '$SQLvmName' is in Cancelled state. Removing it before retrying."
                    Remove-AzConnectedMachineExtension -ResourceGroupName $resourceGroup -MachineName $SQLvmName -Name $sqlExtensionName -Force -ErrorAction Stop
                    Start-Sleep -Seconds 15
                }
                default {
                    Write-Host "Existing SQL Server - Azure Arc extension on '$SQLvmName' is still processing with state '$($existingSqlExtension.ProvisioningState)'. Waiting before retrying."
                    Start-Sleep -Seconds 20
                }
            }
        } while ($shouldCreateSqlExtension -and -not $sqlExtension -and (Get-Date) -lt $sqlExtensionDeadline)

        if ($shouldCreateSqlExtension -and -not $sqlExtension) {
            $existingSqlExtension = Get-AzConnectedMachineExtension -ResourceGroupName $resourceGroup -MachineName $SQLvmName -Name $sqlExtensionName -ErrorAction SilentlyContinue
            if ($null -ne $existingSqlExtension -and $existingSqlExtension.ProvisioningState -notin $sqlExtensionTerminalStates) {
                throw "SQL Server - Azure Arc extension '$sqlExtensionName' on '$SQLvmName' is still processing with state '$($existingSqlExtension.ProvisioningState)'."
            }

            Write-Host 'Installing SQL Server - Azure Arc extension (WindowsAgent.SqlServer). This may take several minutes.'
            $null = New-AzConnectedMachineExtension -Name $sqlExtensionName -ResourceGroupName $resourceGroup -MachineName $SQLvmName -Location $azureLocation -Publisher 'Microsoft.AzureData' -ExtensionType 'WindowsAgent.SqlServer' -Settings $sqlExtensionSettings -ErrorAction Stop

            do {
                $sqlExtension = Get-AzConnectedMachineExtension -ResourceGroupName $resourceGroup -MachineName $SQLvmName -Name $sqlExtensionName -ErrorAction SilentlyContinue
                if ($null -eq $sqlExtension) {
                    Start-Sleep -Seconds 15
                    continue
                }

                if ($sqlExtension.ProvisioningState -eq 'Succeeded') {
                    break
                }
                if ($sqlExtension.ProvisioningState -in @('Failed', 'Canceled', 'Cancelled')) {
                    throw "SQL Server - Azure Arc extension installation reported '$($sqlExtension.ProvisioningState)' on '$SQLvmName'."
                }

                Write-Host "Waiting for SQL Server - Azure Arc extension on '$SQLvmName' to finish. Current state: $($sqlExtension.ProvisioningState)"
                Start-Sleep -Seconds 20
            } while ((Get-Date) -lt $sqlExtensionDeadline)
        }

        if ($null -eq $sqlExtension -or $sqlExtension.ProvisioningState -ne 'Succeeded') {
            throw "SQL Server - Azure Arc extension installation did not reach Succeeded state on '$SQLvmName'."
        }

        Write-Output "SQL Server - Azure Arc extension is in Succeeded state on '$SQLvmName'."

        Complete-DeploymentComponent -Name 'ArcBox-SQL Arc onboarding' -Message 'SQL VM Azure Connected Machine onboarding and SQL Server Arc extension completed.'
        } catch {
            Write-Warning "Component 'ArcBox-SQL Arc onboarding' failed: $($_.Exception.Message)"
            Complete-DeploymentComponent -Name 'ArcBox-SQL Arc onboarding' -Status Failed -Message $_.Exception.Message
        }
    }

    # Deploy the single Ubuntu nested VM and configure the two legacy app stacks.
    if ($Env:flavor -eq 'ITPro') {
        # Shared, deterministic values for the Ubuntu nested VM and its app stacks are defined here
        # (outside the per-component blocks) so re-runs that retry only failed components still have
        # every variable they need, even when the 'ArcBox-Ubuntu VM' component is skipped.
        $ubuntuVmName = "$namingPrefix-pgsql"
        # Default to the reserved VPN address, but discover the current address so re-runs can still
        # reach and repair a VM that retained an older dynamic lease before the MAC-based DHCP client
        # identifier was configured.
        $ubuntuVmIp = '10.10.1.102'
        try {
            $ubuntuDiscoveredIp = @(Get-VM -Name $ubuntuVmName -ErrorAction SilentlyContinue |
                Select-Object -ExpandProperty NetworkAdapters -ErrorAction SilentlyContinue |
                Select-Object -ExpandProperty IPAddresses -ErrorAction SilentlyContinue |
                Where-Object { $_ -match '^10\.10\.1\.\d+$' }) | Select-Object -First 1
            if (-not [string]::IsNullOrWhiteSpace($ubuntuDiscoveredIp)) {
                $ubuntuVmIp = $ubuntuDiscoveredIp
            }
        } catch { }
        $nestedLinuxUsername = 'jumpstart'
        $nestedLinuxPassword = 'JS123!!'
        $sshDir = Join-Path -Path $Env:USERPROFILE -ChildPath '.ssh'
        $sshKeyPath = Join-Path -Path $sshDir -ChildPath 'id_rsa'

        # Track whether the Ubuntu VM is actually provisioned and reachable this run. The app-stack
        # components below depend on SSH to the VM, so they must be skipped (not hung on a connection
        # timeout) when the VM component did not complete. Seed it from the persisted status so a
        # re-run that only retries the app stacks still proceeds when the VM was created earlier.
        # If a previous run created a Generation 1 Ubuntu VM, ignore the completed status and repair
        # the VM configuration as Generation 2 so Azure Migrate can migrate it.
        $ubuntuVmComponentCompleted = Test-ComponentCompleted -Name 'ArcBox-Ubuntu VM'
        $existingUbuntuVmForGenerationCheck = Get-VM -Name $ubuntuVmName -ErrorAction SilentlyContinue
        $ubuntuVmNeedsGenerationRepair = ($null -ne $existingUbuntuVmForGenerationCheck -and $existingUbuntuVmForGenerationCheck.Generation -ne 2)
        if ($ubuntuVmNeedsGenerationRepair) {
            Write-Warning "Ubuntu VM '$ubuntuVmName' is Generation $($existingUbuntuVmForGenerationCheck.Generation). Re-running the Ubuntu VM component to recreate it as Generation 2 for Azure Migrate."
        }
        $ubuntuVmReady = $ubuntuVmComponentCompleted -and -not $ubuntuVmNeedsGenerationRepair

        if (-not $ubuntuVmComponentCompleted -or $ubuntuVmNeedsGenerationRepair) {
            Start-DeploymentComponent -Name 'ArcBox-Ubuntu VM' -Message 'Downloading Ubuntu VHD and creating the nested Ubuntu Hyper-V VM as Generation 2 so the UEFI image boots correctly.'
            try {

            Write-Header 'Fetching Ubuntu VM'

            $ubuntuVmName = "$namingPrefix-pgsql"
            $ubuntuVhdPath = "${Env:ArcBoxVMDir}\$namingPrefix-pgsql.vhdx"
            $ubuntuSourceVhdName = 'ArcBox-Ubuntu-01.vhdx'
            $ubuntuSourceVhdPath = Join-Path -Path $Env:ArcBoxVMDir -ChildPath $ubuntuSourceVhdName

            # Verify if VHD file is already downloaded especially when re-running this script
            if (!(Test-Path $ubuntuVhdPath)) {
                $Env:AZCOPY_BUFFER_GB = 4
                if (!(Test-Path $ubuntuSourceVhdPath)) {
                    Write-Output 'Downloading nested Ubuntu VHDX file. This can take some time, hold tight...'
                    azcopy cp $vhdSourceFolder $Env:ArcBoxVMDir --include-pattern $ubuntuSourceVhdName --recursive=true --check-length=false --log-level=ERROR
                }

                if (!(Test-Path $ubuntuSourceVhdPath)) {
                    throw "Unable to locate downloaded VHDX file $ubuntuSourceVhdName"
                }

                Move-Item -Path $ubuntuSourceVhdPath -Destination $ubuntuVhdPath -Force
            }

            # Update disk IOPS and throughput after downloading nested VMs (note: a disk's performance tier can be downgraded only once every 12 hours)
            az disk update --resource-group $env:resourceGroup --name $existingVMDisk.Name --disk-iops-read-write $existingVMDisk.DiskIOPSReadWrite --disk-mbps-read-write $existingVMDisk.DiskMBpsReadWrite

            $existingUbuntuVm = Get-VM -Name $ubuntuVmName -ErrorAction SilentlyContinue
            if ($existingUbuntuVm -and $existingUbuntuVm.Generation -ne 2) {
                Write-Warning "Ubuntu VM '$ubuntuVmName' is Generation $($existingUbuntuVm.Generation), but the downloaded Ubuntu VHD requires Generation 2. Recreating the VM configuration as Generation 2 and retaining the existing VHD."
                if ($existingUbuntuVm.State -ne 'Off') {
                    Stop-VM -Name $ubuntuVmName -Force
                }
                Remove-VM -Name $ubuntuVmName -Force
            }

            # Create the nested Ubuntu VM if not already created
            Write-Header 'Create Hyper-V VM'
            $serversDscConfigurationFile = "$Env:ArcBoxDscDir\virtual_machines_itpro.dsc.yml"
            $serversDscConfiguration = (Get-Content -Path $serversDscConfigurationFile -Raw) -replace 'namingPrefixStage', $namingPrefix
            $serversDscConfiguration = $serversDscConfiguration -replace '(?m)^(\s*)Generation:\s*\d+\s*$', '${1}Generation: 2'
            if ($serversDscConfiguration -match '(?m)^\s*SecureBoot:\s*') {
                $serversDscConfiguration = $serversDscConfiguration -replace '(?m)^(\s*)SecureBoot:\s*\S+\s*$', '${1}SecureBoot: false'
            } else {
                $serversDscConfiguration = $serversDscConfiguration -replace '(?m)^(\s*EnableGuestService:\s*true\s*)$', "`$1`n        SecureBoot: false"
            }
            Set-Content -Path $serversDscConfigurationFile -Value $serversDscConfiguration
            winget configure --file C:\ArcBox\DSC\virtual_machines_itpro.dsc.yml --accept-configuration-agreements --disable-interactivity

            $ubuntuVmGeneration = (Get-VM -Name $ubuntuVmName -ErrorAction Stop).Generation
            if ($ubuntuVmGeneration -ne 2) {
                throw "Ubuntu VM '$ubuntuVmName' was created as Generation $ubuntuVmGeneration; expected Generation 2 for the downloaded Ubuntu VHD."
            }

            $ubuntuVmMacAddressRaw = (Get-VMNetworkAdapter -VMName $ubuntuVmName -ErrorAction Stop | Select-Object -First 1 -ExpandProperty MacAddress)
            if ([string]::IsNullOrWhiteSpace($ubuntuVmMacAddressRaw)) {
                throw "Unable to determine MAC address for Ubuntu VM '$ubuntuVmName'. Cannot configure DHCP reservation."
            }
            # Match the plain MAC client ID reported by Windows DHCP for networkd's MAC identifier.
            Set-ArcBoxDhcpReservation -Name $ubuntuVmName -IPAddress $ubuntuVpnGatewayIp -MacAddress $ubuntuVmMacAddressRaw
            if (Get-VM -Name $SQLvmName -ErrorAction SilentlyContinue) {
                $sqlVmMacAddress = (Get-VMNetworkAdapter -VMName $SQLvmName -ErrorAction Stop | Select-Object -First 1 -ExpandProperty MacAddress)
                Set-ArcBoxDhcpReservation -Name $SQLvmName -IPAddress $SQLvmIp -MacAddress $sqlVmMacAddress
            }

            # Configure automatic start & stop action for the nested Windows VM
            foreach ($nestedVm in Get-VM -Name $SQLvmName) {
                if ($nestedVm.State -eq 'Running') {
                    Stop-VM -Force -Name $nestedVm.Name
                }
                Set-VM -Name $nestedVm.Name -AutomaticStopAction ShutDown -AutomaticStartAction Start
                Start-VM -Name $nestedVm.Name
            }

            Wait-ArcBoxWindowsVmReady -Name $SQLvmName -Credential $winCreds

            Write-Header 'Creating VM Credentials'
            # Hard-coded username and password for the nested Linux VM
            $nestedLinuxUsername = 'jumpstart'
            $nestedLinuxPassword = 'JS123!!'

            # Configuring SSH for accessing Linux VMs
            Write-Output 'Generating SSH key for accessing nested Linux VMs'

            $sshDir = Join-Path -Path $Env:USERPROFILE -ChildPath '.ssh'
            $sshKeyPath = Join-Path -Path $sshDir -ChildPath 'id_rsa'
            $null = New-Item -Path $sshDir -ItemType Directory -Force
            if (!(Test-Path $sshKeyPath)) {
                ssh-keygen -t rsa -N '' -f $sshKeyPath
            }

            # Automatically accept unseen keys but will refuse connections for changed or invalid hostkeys.
            $sshConfigPath = Join-Path -Path $sshDir -ChildPath 'config'
            if (!(Test-Path $sshConfigPath) -or -not (Select-String -Path $sshConfigPath -Pattern '^StrictHostKeyChecking=accept-new$' -Quiet)) {
                Add-Content -Path $sshConfigPath -Value 'StrictHostKeyChecking=accept-new'
            }

            Set-VM -Name $ubuntuVmName -AutomaticStopAction ShutDown -AutomaticStartAction Start

            if ((Get-VM -Name $ubuntuVmName).State -ne 'Running') {
                Start-VM -Name $ubuntuVmName
            }

            Wait-ArcBoxVmRunning -Name $ubuntuVmName

            # Wait-ArcBoxVmRunning only confirms the Hyper-V "Running" state, which is reached well
            # before the guest OS has finished booting and started sshd. Connecting to SSH (or the
            # password bootstrap below) immediately races the boot and intermittently fails. Give the
            # guest a fixed grace period to finish first boot and bring up networking/SSH before the
            # first connection attempt; the Wait-/retry helpers below still cover any remaining delay.
            Write-Host 'Waiting for the nested Ubuntu VM to finish booting before connecting over SSH.'
            Start-Sleep -Seconds 90

            # Ubuntu's default netplan/systemd-networkd sends a DUID-based DHCP client identifier
            # (RFC 4361), not its MAC, so the Hyper-V host's MAC-based reservation for 10.10.1.102 is
            # frequently not matched and the VM instead leases the first free pool address (e.g.
            # 10.10.1.100). Rather than assume the reserved address and time out on SSH, use whichever
            # 10.10.1.x address the VM actually obtained, reported over Hyper-V KVP (which works
            # without host-to-guest networking). KVP reports a moment after boot, so this polls.
            $ubuntuVmIp = Get-ArcBoxVmInternalIPv4 -Name $ubuntuVmName -SubnetPrefix '10.10.1.'
            Write-Host "Ubuntu VM is reachable at DHCP-assigned IPv4 $ubuntuVmIp."

            # The cloud-init seed that previously delivered the host's SSH public key was removed, and
            # the Hyper-V VMBus file-copy path is not serviced by this image (Copy-VMFile fails with
            # 0x80004005). Bootstrap the key once over password SSH so every key-based SSH/PowerShell
            # remoting call below works.
            Set-ArcBoxLinuxVmAuthorizedKey -IPAddress $ubuntuVmIp -PublicKeyPath "$sshKeyPath.pub" -UserName $nestedLinuxUsername -Password $nestedLinuxPassword

            Wait-ArcBoxLinuxSshReady -IPAddress $ubuntuVmIp -KeyFilePath $sshKeyPath -UserName $nestedLinuxUsername

            # Make DNS work on the nested Ubuntu VM. Configure-UbuntuDns.sh pins the DHCP client-id to
            # the interface MAC so the host's MAC-based reservation matches and the scope's DNS
            # (option 6) is delivered and used, configures systemd-resolved, and writes a guaranteed
            # /etc/resolv.conf as a fallback so resolution is never left empty (apt, Arc onboarding,
            # and the app stacks all depend on it). Resolvers come from the same host-derived values
            # used for the DHCP scope, with public resolvers as a fallback baked into the script.
            Write-Output 'Configuring DNS on the nested Ubuntu VM'
            $ubuntuDnsServers = (@(Get-ArcBoxHostDnsServers) -join ' ')
            $ubuntuDnsSearch = Get-ArcBoxHostDnsSuffix
            Copy-FileToLinuxVm -LocalPath "$Env:ArcBoxDir\Configure-UbuntuDns.sh" -RemotePath "/home/$nestedLinuxUsername/Configure-UbuntuDns.sh" -IPAddress $ubuntuVmIp -KeyFilePath $sshKeyPath -UserName $nestedLinuxUsername -NormalizeLineEndings
            $ubuntuDnsSession = New-PSSession -HostName $ubuntuVmIp -KeyFilePath $sshKeyPath -UserName $nestedLinuxUsername -ErrorAction Stop
            try {
                Invoke-Command -Session $ubuntuDnsSession -ScriptBlock {
                    chmod +x "/home/$using:nestedLinuxUsername/Configure-UbuntuDns.sh"
                } -ErrorAction Stop
                Invoke-ArcBoxLinuxScript -Session $ubuntuDnsSession -Command "DNS_SERVERS='$ubuntuDnsServers' DNS_SEARCH='$ubuntuDnsSearch' bash /home/$nestedLinuxUsername/Configure-UbuntuDns.sh"
            } finally {
                Remove-PSSession $ubuntuDnsSession -ErrorAction SilentlyContinue
            }

            # Configure-UbuntuDns.sh pinned the DHCP client-id to MAC and schedules a netplan apply a
            # few seconds after it returns. That renews the DHCP lease (typically moving the VM onto
            # its reserved 10.10.1.102 address) and briefly bounces the link, dropping the SSH session
            # used above. Let the renewal settle, then re-discover whichever internal IP the VM now
            # holds over Hyper-V KVP and re-establish SSH before continuing.
            Start-Sleep -Seconds 20
            $ubuntuVmIp = Get-ArcBoxVmInternalIPv4 -Name $ubuntuVmName -SubnetPrefix '10.10.1.'
            Write-Host "Ubuntu VM internal IPv4 after DNS/DHCP configuration: $ubuntuVmIp."
            Wait-ArcBoxLinuxSshReady -IPAddress $ubuntuVmIp -KeyFilePath $sshKeyPath -UserName $nestedLinuxUsername

            Write-Output 'Ensuring nested Ubuntu VM hostname matches its Hyper-V name'
            Invoke-Command -HostName $ubuntuVmIp -KeyFilePath $sshKeyPath -UserName $nestedLinuxUsername -ScriptBlock {
                if ((hostname) -cne $using:ubuntuVmName) {
                    Invoke-Expression "sudo hostnamectl set-hostname $using:ubuntuVmName"
                }

                # hostnamectl changes the hostname but does NOT update /etc/hosts. Without a
                # loopback mapping for the new name, every later 'sudo' and the Azure Arc
                # 'azcmagent connect' emit "sudo: unable to resolve host <name>: Name or service
                # not known" and onboarding can hang or fail. Add the Debian/Ubuntu-style
                # 127.0.1.1 entry idempotently so the hostname always resolves locally. The
                # hostname is passed as a positional arg to a literal (single-quoted) here-string
                # piped to 'bash -s' to avoid any PowerShell/shell quoting ambiguity.
                $ensureHostsEntryScript = @'
set -e
HN="$1"
if ! grep -qE "^127\.0\.1\.1[[:space:]]+${HN}([[:space:]]|$)" /etc/hosts; then
    echo "127.0.1.1 ${HN}" | sudo tee -a /etc/hosts >/dev/null
fi
'@
                $ensureHostsEntryScript | bash -s -- $using:ubuntuVmName
            }

            Write-Host 'Waiting for the nested Linux VM to accept SSH commands.'

            Wait-ArcBoxWindowsVmReady -Name $SQLvmName -Credential $winCreds
            if (Get-VM -Name $SQLvmName -ErrorAction SilentlyContinue) {
                $SQLvmIp = Get-ArcBoxVmInternalIPv4 -Name $SQLvmName -SubnetPrefix '10.10.1.'
            }
            Wait-ArcBoxLinuxSshReady -IPAddress $ubuntuVmIp -KeyFilePath $sshKeyPath -UserName $nestedLinuxUsername

            Write-Output "SQL VM IP    : $SQLvmIp"
            Write-Output "Ubuntu VM IP : $ubuntuVmIp"
            Set-HostFileEntry -HostName $SQLvmName -IPAddress $SQLvmIp
            Set-HostFileEntry -HostName $ubuntuVmName -IPAddress $ubuntuVmIp

            Complete-DeploymentComponent -Name 'ArcBox-Ubuntu VM' -Message "Ubuntu VM is created and reachable at $ubuntuVmIp."
            $ubuntuVmReady = $true
            } catch {
                Write-Warning "Component 'ArcBox-Ubuntu VM' failed: $($_.Exception.Message)"
                try {
                    if ((Get-VM -Name $ubuntuVmName -ErrorAction SilentlyContinue).State -eq 'Off') {
                        Start-VM -Name $ubuntuVmName -ErrorAction SilentlyContinue
                    }
                } catch { }
                Complete-DeploymentComponent -Name 'ArcBox-Ubuntu VM' -Status Failed -Message $_.Exception.Message
            }
        }

        if ($virtualWanEnabled -and -not (Test-ComponentCompleted -Name 'Hyper-V to Azure vWAN VPN')) {
            Start-DeploymentComponent -Name 'Hyper-V to Azure vWAN VPN' -Message 'Configuring the nested Ubuntu strongSwan endpoint and private routes through the secured Virtual WAN hub.'
            $vpnSession = $null
            $vpnSharedKey = $null
            try {
                if (-not $ubuntuVmReady) {
                    throw "Ubuntu VM '$ubuntuVmName' is not ready; the Virtual WAN VPN endpoint cannot be configured."
                }
                foreach ($requiredValue in @{
                    vpnSitePublicIp = $vpnSitePublicIp
                    vpnGatewayPublicIp = $vpnGatewayPublicIp
                    azureVnetAddressPrefix = $azureVnetAddressPrefix
                    hyperVNetworkAddressPrefix = $hyperVNetworkAddressPrefix
                }.GetEnumerator()) {
                    if ([string]::IsNullOrWhiteSpace([string]$requiredValue.Value)) {
                        throw "Required Virtual WAN setting '$($requiredValue.Key)' is empty."
                    }
                }

                if ($ubuntuVmIp -ne $ubuntuVpnGatewayIp) {
                    Write-Host "Moving Ubuntu VPN endpoint '$ubuntuVmName' from '$ubuntuVmIp' onto its required address '$ubuntuVpnGatewayIp'."
                    $ubuntuVmMacAddressRaw = Get-VMNetworkAdapter -VMName $ubuntuVmName -ErrorAction Stop |
                        Select-Object -First 1 -ExpandProperty MacAddress
                    Set-ArcBoxDhcpReservation -Name $ubuntuVmName -IPAddress $ubuntuVpnGatewayIp -MacAddress $ubuntuVmMacAddressRaw -CurrentIPAddress $ubuntuVmIp

                    Wait-ArcBoxLinuxSshReady -IPAddress $ubuntuVmIp -KeyFilePath $sshKeyPath -UserName $nestedLinuxUsername
                    $addressRenewSession = New-PSSession -HostName $ubuntuVmIp -KeyFilePath $sshKeyPath -UserName $nestedLinuxUsername -ErrorAction Stop
                    try {
                        # netplan may consider the existing configuration unchanged and retain the
                        # current lease. Restart networkd after applying it to force a fresh DHCP
                        # request with the MAC client identifier used by the reservation.
                        Invoke-ArcBoxLinuxScript -Session $addressRenewSession -Command "sudo nohup sh -c 'sleep 5 && netplan apply && systemctl restart systemd-networkd' </dev/null >/dev/null 2>&1 &"
                    } finally {
                        Remove-PSSession $addressRenewSession -ErrorAction SilentlyContinue
                    }

                    $addressRenewDeadline = (Get-Date).AddSeconds(180)
                    do {
                        Start-Sleep -Seconds 10
                        $ubuntuVmAddresses = @(Get-VMNetworkAdapter -VMName $ubuntuVmName -ErrorAction Stop |
                            Select-Object -ExpandProperty IPAddresses |
                            Where-Object { $_ -match '^10\.10\.1\.\d+$' })
                        if ($ubuntuVpnGatewayIp -in $ubuntuVmAddresses) {
                            $ubuntuVmIp = $ubuntuVpnGatewayIp
                            break
                        }
                        Write-Host "Waiting for '$ubuntuVmName' to acquire reserved address '$ubuntuVpnGatewayIp'. Current addresses: $($ubuntuVmAddresses -join ', ')"
                    } while ((Get-Date) -lt $addressRenewDeadline)

                    if ($ubuntuVmIp -ne $ubuntuVpnGatewayIp) {
                        throw "Ubuntu VPN endpoint '$ubuntuVmName' did not acquire required address '$ubuntuVpnGatewayIp' after its DHCP reservation was renewed."
                    }

                }

                Set-HostFileEntry -HostName $ubuntuVmName -IPAddress $ubuntuVmIp
                $ubuntuWebsiteShortcutPath = Join-Path $env:USERPROFILE 'Desktop\Ubuntu Website.lnk'
                if (Test-Path $ubuntuWebsiteShortcutPath) {
                    $ubuntuWebsiteShortcut = $WshShell.CreateShortcut($ubuntuWebsiteShortcutPath)
                    $ubuntuWebsiteShortcut.TargetPath = "http://$ubuntuVmIp/"
                    $ubuntuWebsiteShortcut.Save()
                }

                Ensure-ArcBoxVpnNatMappings -InternalIPAddress $ubuntuVpnGatewayIp
                Wait-ArcBoxLinuxSshReady -IPAddress $ubuntuVmIp -KeyFilePath $sshKeyPath -UserName $nestedLinuxUsername
                $vpnConfigLocalPath = Join-Path -Path $Env:ArcBoxDir -ChildPath 'Configure-VwanVpn.sh'
                $vpnConfigRemotePath = "/home/$nestedLinuxUsername/Configure-VwanVpn.sh"
                Copy-FileToLinuxVm -LocalPath $vpnConfigLocalPath -RemotePath $vpnConfigRemotePath -IPAddress $ubuntuVmIp -KeyFilePath $sshKeyPath -UserName $nestedLinuxUsername -NormalizeLineEndings

                Import-Module Az.KeyVault -RequiredVersion 6.4.1 -Force
                $vpnSharedKey = Get-AzKeyVaultSecret -VaultName $env:keyVaultName -Name 'vwanVpnSharedKey' -AsPlainText -ErrorAction Stop
                if ([string]::IsNullOrWhiteSpace($vpnSharedKey)) {
                    throw "Key Vault secret 'vwanVpnSharedKey' is empty."
                }

                $remoteSharedKeyPath = "/home/$nestedLinuxUsername/.arcbox-vwan.psk"
                $vpnSession = New-PSSession -HostName $ubuntuVmIp -KeyFilePath $sshKeyPath -UserName $nestedLinuxUsername -ErrorAction Stop
                Invoke-Command -Session $vpnSession -ScriptBlock {
                    param($SharedKeyPath, $SharedKey, $VpnScriptPath)
                    [System.IO.File]::WriteAllText($SharedKeyPath, $SharedKey, [System.Text.UTF8Encoding]::new($false))
                    chmod 600 $SharedKeyPath
                    chmod +x $VpnScriptPath
                } -ArgumentList $remoteSharedKeyPath, $vpnSharedKey, $vpnConfigRemotePath -ErrorAction Stop

                $vpnCommand = "VPN_SHARED_KEY_FILE='$remoteSharedKeyPath' VPN_SITE_PUBLIC_IP='$vpnSitePublicIp' VPN_GATEWAY_PUBLIC_IP='$vpnGatewayPublicIp' HYPERV_NETWORK_PREFIX='$hyperVNetworkAddressPrefix' AZURE_NETWORK_PREFIX='$azureVnetAddressPrefix' bash '$vpnConfigRemotePath'"
                Invoke-ArcBoxLinuxScript -Session $vpnSession -Command $vpnCommand

                foreach ($sqlRouteVm in @($SQLvmName, $sqlSecondaryVmName)) {
                    if (-not (Get-VM -Name $sqlRouteVm -ErrorAction SilentlyContinue)) { continue }
                    Invoke-Command -VMName $sqlRouteVm -Credential $winCreds -ScriptBlock {
                        param($DestinationPrefix, $NextHop)
                        $adapter = Get-NetAdapter | Where-Object { $_.Status -eq 'Up' } | Select-Object -First 1
                        if ($null -eq $adapter) {
                            throw 'No active network adapter was found for the Azure vWAN route.'
                        }

                        Get-NetRoute -DestinationPrefix $DestinationPrefix -ErrorAction SilentlyContinue |
                            Where-Object { $_.NextHop -ne $NextHop -or $_.InterfaceIndex -ne $adapter.ifIndex } |
                            Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue

                        $route = Get-NetRoute -DestinationPrefix $DestinationPrefix -ErrorAction SilentlyContinue |
                            Where-Object { $_.NextHop -eq $NextHop -and $_.InterfaceIndex -eq $adapter.ifIndex } |
                            Select-Object -First 1
                        if ($null -eq $route) {
                            # Omitting PolicyStore creates both active and persistent routes.
                            New-NetRoute -DestinationPrefix $DestinationPrefix -InterfaceIndex $adapter.ifIndex -NextHop $NextHop -RouteMetric 5 -ErrorAction Stop | Out-Null
                        }
                    } -ArgumentList $azureVnetAddressPrefix, $ubuntuVpnGatewayIp -ErrorAction Stop
                }

                Complete-DeploymentComponent -Name 'Hyper-V to Azure vWAN VPN' -Message "IKEv2/IPsec is established from $hyperVNetworkAddressPrefix to $azureVnetAddressPrefix through Azure Firewall Standard."
            } catch {
                Write-Warning "Component 'Hyper-V to Azure vWAN VPN' failed: $($_.Exception.Message)"
                Complete-DeploymentComponent -Name 'Hyper-V to Azure vWAN VPN' -Status Failed -Message $_.Exception.Message
            } finally {
                $vpnSharedKey = $null
                if ($null -ne $vpnSession) {
                    Remove-PSSession $vpnSession -ErrorAction SilentlyContinue
                }
            }
        }

        $arcBoxWebSqlSecret = 'ArcBoxWeb1!'
        $arcBoxWebPgSecret = 'ArcBoxWeb1!'
        $arcBoxWebPgUser = 'arcboxweb'
        $arcBoxWebPgDb = 'arcboxdemo'
        $arcBoxSqlDb = 'ArcBoxDemo'
        $arcBoxWebSqlUser = 'arcboxweb'

        if (-not (Test-ComponentCompleted -Name 'ArcBox-SQL website and database')) {
            Start-DeploymentComponent -Name 'ArcBox-SQL website and database' -Message 'Seeding the AdventureWorksLT SQL database and configuring IIS/ASP.NET on the SQL VM.'
            try {
            Write-Header 'Seeding AdventureWorksLT SQL Server and configuring IIS on SQL VM'
            Wait-ArcBoxWindowsVmReady -Name $SQLvmName -Credential $winCreds
            Copy-FileToWindowsVm -VMName $SQLvmName -Credential $winCreds -LocalPath "$Env:ArcBoxDir\Initialize-ArcBoxSqlDemo.ps1" -RemotePath "$nestedVMArcBoxDir\Initialize-ArcBoxSqlDemo.ps1"
            Copy-FileToWindowsVm -VMName $SQLvmName -Credential $winCreds -LocalPath "$Env:ArcBoxDir\Configure-IIS.ps1" -RemotePath "$nestedVMArcBoxDir\Configure-IIS.ps1"
            $artifactBaseUrl = $Env:templateBaseUrl
            Invoke-Command -VMName $SQLvmName -ScriptBlock {
                Set-ExecutionPolicy -ExecutionPolicy Bypass -Scope Process -Force
                $secureSqlSecret = ConvertTo-SecureString -String $Using:arcBoxWebSqlSecret -AsPlainText -Force
                $webSqlCredential = New-Object System.Management.Automation.PSCredential ($Using:arcBoxWebSqlUser, $secureSqlSecret)
                & (Join-Path -Path $Using:nestedVMArcBoxDir -ChildPath 'Initialize-ArcBoxSqlDemo.ps1') -WebSqlCredential $webSqlCredential
                powershell.exe -ExecutionPolicy Bypass -File $Using:nestedVMArcBoxDir\Configure-IIS.ps1 `
                    -SqlServerAddress 'localhost' `
                    -SqlDatabase $Using:arcBoxSqlDb `
                    -SqlUser $Using:arcBoxWebSqlUser `
                    -SqlPassword $Using:arcBoxWebSqlSecret `
                    -ArtifactBaseUrl $Using:artifactBaseUrl
            } -Credential $winCreds
            Complete-DeploymentComponent -Name 'ArcBox-SQL website and database' -Message "AdventureWorks SQL Server storefront is configured at http://$SQLvmIp/."
            
            $Shortcut = $WshShell.CreateShortcut("$Env:USERPROFILE\Desktop\IIS Website.lnk")
            $Shortcut.TargetPath = "http://$SQLvmIp/"
            $shortcut.Save()
            } catch {
                Write-Warning "Component 'ArcBox-SQL website and database' failed: $($_.Exception.Message)"
                Complete-DeploymentComponent -Name 'ArcBox-SQL website and database' -Status Failed -Message $_.Exception.Message
            }
        }

        if (-not (Test-ComponentCompleted -Name 'SQL Server availability group')) {
            Start-DeploymentComponent -Name 'SQL Server availability group' -Message 'Seeding both SQL databases and verifying synchronous clusterless replication.'
            try {
                Wait-ArcBoxWindowsVmReady -Name $SQLvmName -Credential $winCreds
                Wait-ArcBoxWindowsVmReady -Name $sqlSecondaryVmName -Credential $winCreds
                & (Join-Path $Env:ArcBoxDir 'Initialize-ArcBoxSqlAvailabilityGroup.ps1') `
                    -PrimaryVmName $SQLvmName -SecondaryVmName $sqlSecondaryVmName `
                    -PrimaryIPAddress $SQLvmIp -SecondaryIPAddress $sqlSecondaryIp -Credential $winCreds
                Complete-DeploymentComponent -Name 'SQL Server availability group' -Message 'ArcBoxDemo and AdventureWorksLT2022 are online and SYNCHRONIZED on both replicas; replicated test writes verified.'
            } catch {
                Write-Warning "Component 'SQL Server availability group' failed: $($_.Exception.Message)"
                Complete-DeploymentComponent -Name 'SQL Server availability group' -Status Failed -Message $_.Exception.Message
            }
        }

        if ($ubuntuVmReady -and -not (Test-ComponentCompleted -Name 'ArcBox-Ubuntu website and database')) {
            Start-DeploymentComponent -Name 'ArcBox-Ubuntu website and database' -Message 'Installing the AdventureWorksLT PostgreSQL conversion and Java/Tomcat storefront on Ubuntu, fronted by Apache.'
            try {
            Write-Header 'Installing PostgreSQL Java/Tomcat storefront on Ubuntu VM'
            Wait-ArcBoxLinuxSshReady -IPAddress $ubuntuVmIp -KeyFilePath $sshKeyPath -UserName $nestedLinuxUsername

            # Copy the configuration script to the Ubuntu VM using scp with retries and CRLF
            # normalization so Windows line endings do not break the bash script.
            Copy-FileToLinuxVm -LocalPath "$Env:ArcBoxDir\Configure-Postgres.sh" -RemotePath "/home/$nestedLinuxUsername/Configure-Postgres.sh" -IPAddress $ubuntuVmIp -KeyFilePath $sshKeyPath -UserName $nestedLinuxUsername -NormalizeLineEndings

            $ubuntuSession = New-PSSession -HostName $ubuntuVmIp -KeyFilePath $sshKeyPath -UserName $nestedLinuxUsername -ErrorAction Stop
            try {
                Invoke-Command -Session $ubuntuSession -ScriptBlock {
                    chmod +x "/home/$using:nestedLinuxUsername/Configure-Postgres.sh"
                } -ErrorAction Stop
                Invoke-ArcBoxLinuxScript -Session $ubuntuSession -Command "WEB_USER='$arcBoxWebPgUser' WEB_PASSWORD='$arcBoxWebPgSecret' WEB_DB='$arcBoxWebPgDb' ALLOW_CIDR='10.10.1.0/24' bash /home/$nestedLinuxUsername/Configure-Postgres.sh"
            } finally {
                Remove-PSSession $ubuntuSession -ErrorAction SilentlyContinue
            }
            Complete-DeploymentComponent -Name 'ArcBox-Ubuntu website and database' -Message "AdventureWorks Java/Tomcat storefront is configured through Apache at http://$ubuntuVmIp/."
            
            $Shortcut = $WshShell.CreateShortcut("$Env:USERPROFILE\Desktop\Ubuntu Website.lnk")
            $Shortcut.TargetPath = "http://$ubuntuVmIp/"
            $shortcut.Save()
            } catch {
                Write-Warning "Component 'ArcBox-Ubuntu website and database' failed: $($_.Exception.Message)"
                Complete-DeploymentComponent -Name 'ArcBox-Ubuntu website and database' -Status Failed -Message $_.Exception.Message
            }
        }

        if ($ubuntuVmReady -and -not (Test-ComponentCompleted -Name 'ArcBox-Ubuntu Arc onboarding')) {
            Start-DeploymentComponent -Name 'ArcBox-Ubuntu Arc onboarding' -Message 'Installing the Azure Connected Machine agent on the Ubuntu VM.'
            try {
            # Update Linux VM onboarding script connect to Azure Arc, get new token as it might have been expired by the time execution reached this line.
            $accessToken = ConvertFrom-SecureString ((Get-AzAccessToken -AsSecureString).Token) -AsPlainText
            (Get-Content -Path "$agentScript\installArcAgentUbuntu.sh" -Raw) -replace '\$accessToken', "'$accessToken'" -replace '\$resourceGroup', "'$resourceGroup'" -replace '\$tenantId', "'$Env:tenantId'" -replace '\$azureLocation', "'$Env:azureLocation'" -replace '\$subscriptionId', "'$subscriptionId'" | Set-Content -Path "$agentScript\installArcAgentModifiedUbuntu.sh"

            # Copy installation script to nested Linux VM using scp with retries and CRLF normalization
            Write-Output 'Transferring installation script to nested Linux VM...'
            Wait-ArcBoxLinuxSshReady -IPAddress $ubuntuVmIp -KeyFilePath $sshKeyPath -UserName $nestedLinuxUsername
            Copy-FileToLinuxVm -LocalPath "$agentScript\installArcAgentModifiedUbuntu.sh" -RemotePath "/home/$nestedLinuxUsername/installArcAgentModifiedUbuntu.sh" -IPAddress $ubuntuVmIp -KeyFilePath $sshKeyPath -UserName $nestedLinuxUsername -NormalizeLineEndings

            Write-Header 'Onboarding Arc-enabled servers'

            Write-Output 'Onboarding the nested Linux VM as an Azure Arc-enabled server'
            $ubuntuSession = New-PSSession -HostName $ubuntuVmIp -KeyFilePath $sshKeyPath -UserName $nestedLinuxUsername -ErrorAction Stop
            try {
                Invoke-Command -Session $ubuntuSession -ScriptBlock {
                    chmod +x "/home/$using:nestedLinuxUsername/installArcAgentModifiedUbuntu.sh"
                } -ErrorAction Stop
                Invoke-ArcBoxLinuxScript -Session $ubuntuSession -Command "sudo sh /home/$nestedLinuxUsername/installArcAgentModifiedUbuntu.sh"
            } finally {
                Remove-PSSession $ubuntuSession -ErrorAction SilentlyContinue
            }
            Complete-DeploymentComponent -Name 'ArcBox-Ubuntu Arc onboarding' -Message 'Ubuntu VM Azure Connected Machine onboarding command completed.'
            } catch {
                Write-Warning "Component 'ArcBox-Ubuntu Arc onboarding' failed: $($_.Exception.Message)"
                Complete-DeploymentComponent -Name 'ArcBox-Ubuntu Arc onboarding' -Status Failed -Message $_.Exception.Message
            }
        }


        if (-not $ubuntuVmReady) {
            Write-Warning "Skipping Ubuntu app-stack and Arc onboarding components because the 'ArcBox-Ubuntu VM' component did not complete (the VM is not reachable over SSH). Re-run after the VM component succeeds, e.g. -ForceComponents 'ArcBox-Ubuntu VM'."
        }

        Write-Header 'Setting up Self-Signed Certificates'
        if (-not (Test-ComponentCompleted -Name 'Certificates Setup')) {
            Start-DeploymentComponent -Name 'Certificates Setup' -Message 'Generating and installing self-signed certificates'
            try {
            $cert = New-SelfSignedCertificate -DnsName "$SQLvmName","$ubuntuVmName" -CertStoreLocation Cert:\LocalMachine\My -KeyExportPolicy Exportable
            $rootStore = New-Object System.Security.Cryptography.X509Certificates.X509Store -ArgumentList Root, LocalMachine
            $rootStore.Open('ReadWrite')
            $rootStore.Add($cert)
            $rootStore.Close()
            
            $pfxPassword = ConvertTo-SecureString -String "ArcBoxSSL123!" -Force -AsPlainText
            $pfxBytes = $cert.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx, $pfxPassword)
            
            $certBytes = $cert.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert)
            $certBase64 = [Convert]::ToBase64String($certBytes)

            Invoke-Command -VMName $SQLvmName -Credential $winCreds -ScriptBlock {
                $ErrorActionPreference = 'Stop'
                $certB64 = $using:certBase64
                $bytes = [Convert]::FromBase64String($certB64)
                $pfxBytes = $using:pfxBytes
                
                $innerCert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2(,$bytes)
                $rStore = New-Object System.Security.Cryptography.X509Certificates.X509Store([System.Security.Cryptography.X509Certificates.StoreName]::Root, [System.Security.Cryptography.X509Certificates.StoreLocation]::LocalMachine)
                $rStore.Open('ReadWrite')
                $rStore.Add($innerCert)
                $rStore.Close()

                $flags = [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]"PersistKeySet, MachineKeySet"
                $pfxCert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($pfxBytes, "ArcBoxSSL123!", $flags)
                $mStore = New-Object System.Security.Cryptography.X509Certificates.X509Store([System.Security.Cryptography.X509Certificates.StoreName]::My, [System.Security.Cryptography.X509Certificates.StoreLocation]::LocalMachine)
                $mStore.Open('ReadWrite')
                $mStore.Add($pfxCert)
                $mStore.Close()

                Import-Module WebAdministration
                if (-not (Test-Path 'IIS:\Sites\ArcBoxApp')) {
                    throw "IIS site 'ArcBoxApp' does not exist; cannot bind the HTTPS certificate. Ensure the 'ArcBox-SQL website and database' component completed first."
                }

                # Ensure the HTTPS site binding exists (idempotent).
                $bindingExists = Get-WebBinding -Name 'ArcBoxApp' -Port 443 -Protocol https -ErrorAction SilentlyContinue
                if (-not $bindingExists) {
                    New-WebBinding -Name 'ArcBoxApp' -IPAddress '*' -Port 443 -Protocol https
                }

                # Always (re)assign the certificate to the SSL binding so a re-run repairs a partial setup.
                $certItem = Get-ChildItem -Path "Cert:\LocalMachine\My\$($pfxCert.Thumbprint)"
                if (Test-Path 'IIS:\SslBindings\0.0.0.0!443') {
                    Remove-Item -Path 'IIS:\SslBindings\0.0.0.0!443' -Force
                }
                New-Item -Path 'IIS:\SslBindings\0.0.0.0!443' -Value $certItem -Force | Out-Null

                New-NetFirewallRule -DisplayName 'Allow HTTPS 443' -Direction Inbound -Protocol TCP -LocalPort 443 -Action Allow -ErrorAction SilentlyContinue | Out-Null

                # Verify the SSL binding resolved to our certificate.
                $sslBinding = Get-Item -Path 'IIS:\SslBindings\0.0.0.0!443'
                if ($sslBinding.Thumbprint -ne $pfxCert.Thumbprint) {
                    throw "IIS HTTPS binding on 'ArcBoxApp' did not resolve to the expected certificate thumbprint."
                }
            }
            
            $ubuntuCertFileName = "$ubuntuVmName-host-ca.cer"
            $ubuntuPfxFileName = "$ubuntuVmName-site-cert.pfx"
            $ubuntuCertLocalPath = Join-Path -Path $env:TEMP -ChildPath $ubuntuCertFileName
            $ubuntuPfxLocalPath = Join-Path -Path $env:TEMP -ChildPath $ubuntuPfxFileName
            [System.IO.File]::WriteAllBytes($ubuntuCertLocalPath, $certBytes)
            [System.IO.File]::WriteAllBytes($ubuntuPfxLocalPath, $pfxBytes)

            try {
                Copy-FileToLinuxVm -LocalPath $ubuntuCertLocalPath -RemotePath "/home/$nestedLinuxUsername/$ubuntuCertFileName" -IPAddress $ubuntuVmIp -KeyFilePath $sshKeyPath -UserName $nestedLinuxUsername
                Copy-FileToLinuxVm -LocalPath $ubuntuPfxLocalPath -RemotePath "/home/$nestedLinuxUsername/$ubuntuPfxFileName" -IPAddress $ubuntuVmIp -KeyFilePath $sshKeyPath -UserName $nestedLinuxUsername

                # Trust the host CA, extract the Apache key/cert from the transferred PFX, and
                # enable SSL without embedding the large certificate payload in the remote command.
                $apacheSslScript = @"
set -euo pipefail
CERT_PATH='/home/$nestedLinuxUsername/$ubuntuCertFileName'
PFX_PATH='/home/$nestedLinuxUsername/$ubuntuPfxFileName'
PASSWORD='ArcBoxSSL123!'

sudo install -m 644 "`$CERT_PATH" /usr/local/share/ca-certificates/hyperv-host.crt
sudo update-ca-certificates
sudo install -m 600 "`$PFX_PATH" /tmp/cert.pfx

LEGACY=''
if openssl version | grep -qE 'OpenSSL 3'; then LEGACY='-legacy'; fi
sudo openssl pkcs12 `$LEGACY -in /tmp/cert.pfx -nocerts -nodes -passin pass:"`$PASSWORD" -out /etc/ssl/private/apache-selfsigned.key
sudo openssl pkcs12 `$LEGACY -in /tmp/cert.pfx -clcerts -nokeys -passin pass:"`$PASSWORD" -out /etc/ssl/certs/apache-selfsigned.crt
sudo rm -f /tmp/cert.pfx "`$CERT_PATH" "`$PFX_PATH"

sudo test -s /etc/ssl/private/apache-selfsigned.key
sudo test -s /etc/ssl/certs/apache-selfsigned.crt
sudo openssl x509 -in /etc/ssl/certs/apache-selfsigned.crt -noout
sudo chmod 600 /etc/ssl/private/apache-selfsigned.key

sudo a2enmod ssl proxy proxy_http headers
sudo tee /etc/apache2/sites-available/arcbox-tomcat-ssl.conf > /dev/null <<'APACHE'
<IfModule mod_ssl.c>
<VirtualHost *:443>
    ServerName arcbox-java.local
    SSLEngine on
    SSLCertificateFile /etc/ssl/certs/apache-selfsigned.crt
    SSLCertificateKeyFile /etc/ssl/private/apache-selfsigned.key
    ProxyPreserveHost On
    RequestHeader set X-Forwarded-Proto "https"
    ProxyPass / http://127.0.0.1:8080/arcbox/
    ProxyPassReverse / http://127.0.0.1:8080/arcbox/
    ErrorLog `${APACHE_LOG_DIR}/arcbox-tomcat-ssl-error.log
    CustomLog `${APACHE_LOG_DIR}/arcbox-tomcat-ssl-access.log combined
</VirtualHost>
</IfModule>
APACHE
sudo a2dissite default-ssl >/dev/null 2>&1 || true
sudo a2ensite arcbox-tomcat-ssl
sudo apache2ctl configtest
sudo systemctl restart apache2
sudo systemctl is-active --quiet apache2
sudo ufw allow 'Apache Full' >/dev/null 2>&1 || true
"@

                $ubuntuSession = New-PSSession -HostName $ubuntuVmIp -KeyFilePath $sshKeyPath -UserName $nestedLinuxUsername -ErrorAction Stop
                try {
                    Invoke-ArcBoxLinuxScript -Session $ubuntuSession -Command $apacheSslScript
                } finally {
                    Remove-PSSession $ubuntuSession -ErrorAction SilentlyContinue
                }
            } finally {
                Remove-Item -Path $ubuntuCertLocalPath -Force -ErrorAction SilentlyContinue
                Remove-Item -Path $ubuntuPfxLocalPath -Force -ErrorAction SilentlyContinue
            }

            # Verify HTTPS (port 443) is actually reachable on both VMs so this component only
            # reports success when SSL is genuinely serving on the SQL (IIS) and Ubuntu (Apache) VMs.
            Write-Header 'Verifying HTTPS connectivity to both VMs'
            foreach ($endpoint in @(
                    [pscustomobject]@{ Name = $SQLvmName; IPAddress = $SQLvmIp },
                    [pscustomobject]@{ Name = $ubuntuVmName; IPAddress = $ubuntuVmIp }
                )) {
                $reachable = $false
                for ($i = 0; $i -lt 12; $i++) {
                    if ((Test-NetConnection -ComputerName $endpoint.IPAddress -Port 443 -WarningAction SilentlyContinue).TcpTestSucceeded) {
                        $reachable = $true
                        break
                    }
                    Start-Sleep -Seconds 10
                }
                if (-not $reachable) {
                    throw "HTTPS (port 443) is not reachable on $($endpoint.Name) at $($endpoint.IPAddress)."
                }
                Write-Host "HTTPS endpoint reachable on $($endpoint.Name) ($($endpoint.IPAddress):443)."
            }

            Complete-DeploymentComponent -Name 'Certificates Setup' -Message 'Certificates configured and HTTPS verified on both VMs.'
            } catch {
                Write-Warning "Component 'Certificates Setup' failed: $($_.Exception.Message)"
                Complete-DeploymentComponent -Name 'Certificates Setup' -Status Failed -Message $_.Exception.Message
            }
        }

        if (-not (Test-ComponentCompleted -Name 'Time zone configuration')) {
            Start-DeploymentComponent -Name 'Time zone configuration' -Message 'Aligning the Hyper-V host and nested VMs to the template time zone.'
            try {
            if ([string]::IsNullOrWhiteSpace($autoShutdownTimezone)) {
                Write-Warning "No autoShutdownTimezone value was provided; skipping time zone configuration."
                Complete-DeploymentComponent -Name 'Time zone configuration' -Status Skipped -Message 'No time zone value supplied by the template.'
            } else {
                Write-Header "Configuring time zone '$autoShutdownTimezone' on host and nested VMs"

                # Host (Hyper-V / Client VM) - Windows time zone ID. Idempotent.
                Set-TimeZone -Id $autoShutdownTimezone

                # Nested SQL replicas use the same Windows time zone ID.
                Invoke-Command -VMName @($SQLvmName, $sqlSecondaryVmName) -Credential $winCreds -ScriptBlock {
                    Set-TimeZone -Id $using:autoShutdownTimezone
                } -ErrorAction Stop

                # Nested Ubuntu VM (Linux) via SSH - timedatectl requires the IANA name.
                $ianaTimeZone = ConvertTo-IanaTimeZone -WindowsTimeZoneId $autoShutdownTimezone
                Wait-ArcBoxLinuxSshReady -IPAddress $ubuntuVmIp -KeyFilePath $sshKeyPath -UserName $nestedLinuxUsername
                $ubuntuSession = New-PSSession -HostName $ubuntuVmIp -KeyFilePath $sshKeyPath -UserName $nestedLinuxUsername -ErrorAction Stop
                try {
                    Invoke-ArcBoxLinuxScript -Session $ubuntuSession -Command "sudo timedatectl set-timezone '$ianaTimeZone'"
                } finally {
                    Remove-PSSession $ubuntuSession -ErrorAction SilentlyContinue
                }

                Complete-DeploymentComponent -Name 'Time zone configuration' -Message "Time zone set to '$autoShutdownTimezone' (Linux: '$ianaTimeZone') on host and both nested VMs."
            }
            } catch {
                Write-Warning "Component 'Time zone configuration' failed: $($_.Exception.Message)"
                Complete-DeploymentComponent -Name 'Time zone configuration' -Status Failed -Message $_.Exception.Message
            }
        }

        Write-Header "AdventureWorks SQL Server storefront reachable at https://$SQLvmName/"
        Write-Header "AdventureWorks Java/Tomcat storefront reachable at https://$ubuntuVmName/"
    }

    if (-not (Test-ComponentCompleted -Name 'Re-enable auto-shutdown')) {
        Start-DeploymentComponent -Name 'Re-enable auto-shutdown' -Message 'Ensuring the Azure VM auto-shutdown schedule is enabled.'
        try {
        if ($env:autoShutdownEnabled -eq 'true') {
            Write-Header 'Ensuring Azure VM Auto-shutdown is enabled'

            $shutdownSchedule = Get-AzResource -ResourceType 'Microsoft.DevTestLab/schedules' -ResourceGroupName $env:resourceGroup -ErrorAction Stop | Where-Object { $_.Name -like "shutdown-computevm-*" } | Select-Object -First 1
            if ($null -eq $shutdownSchedule) {
                Write-Warning 'Auto-shutdown schedule resource was not found; nothing to enable.'
                Complete-DeploymentComponent -Name 'Re-enable auto-shutdown' -Status Skipped -Message 'Auto-shutdown schedule resource not found.'
            } else {
                $apiVersion = '2018-09-15'
                $Uri = "https://management.azure.com$($shutdownSchedule.ResourceId)?api-version=$apiVersion"
                $scheduleResponse = Invoke-AzRestMethod -Method GET -Uri $Uri
                $ScheduleSettings = $scheduleResponse.Content | ConvertFrom-Json
                $ScheduleSettings.properties.status = 'Enabled'
                $body = $ScheduleSettings | ConvertTo-Json -Depth 30
                $putResponse = Invoke-AzRestMethod -Method PUT -Uri $Uri -Payload $body
                if ($putResponse.StatusCode -ge 200 -and $putResponse.StatusCode -lt 300) {
                    Complete-DeploymentComponent -Name 'Re-enable auto-shutdown' -Message "Auto-shutdown schedule '$($shutdownSchedule.Name)' is enabled."
                } else {
                    throw "Failed to enable auto-shutdown schedule. Status code: $($putResponse.StatusCode). Body: $($putResponse.Content)"
                }
            }
        } else {
            Write-Output 'Auto-shutdown is disabled by the template; nothing to enable.'
            Complete-DeploymentComponent -Name 'Re-enable auto-shutdown' -Status Skipped -Message 'Auto-shutdown is disabled by the template.'
        }
        } catch {
            Write-Warning "Component 'Re-enable auto-shutdown' failed: $($_.Exception.Message)"
            Complete-DeploymentComponent -Name 'Re-enable auto-shutdown' -Status Failed -Message $_.Exception.Message
        }
    }

    if (-not (Test-ComponentCompleted -Name 'SQL Server Integration Runtime')) {
        Start-DeploymentComponent -Name 'SQL Server Integration Runtime' -Message "Downloading and installing Microsoft Integration Runtime $integrationRuntimeVersion on the Hyper-V host."
        try {
        Write-Header "Installing Microsoft Integration Runtime $integrationRuntimeVersion"

        $installedIntegrationRuntime = Get-ArcBoxInstalledIntegrationRuntime -MinimumVersion $integrationRuntimeVersion
        if ($null -eq $installedIntegrationRuntime) {
            $existingIntegrationRuntimeInstaller = Get-Item -Path $integrationRuntimeInstallerPath -ErrorAction SilentlyContinue
            if ($null -eq $existingIntegrationRuntimeInstaller -or $existingIntegrationRuntimeInstaller.Length -eq 0) {
                Remove-Item -Path $integrationRuntimeInstallerPath -Force -ErrorAction SilentlyContinue
                if (Get-Command Start-BitsTransfer -ErrorAction SilentlyContinue) {
                    Write-Host "Downloading Microsoft Integration Runtime via BITS: $integrationRuntimeUrl"
                    Start-BitsTransfer -Source $integrationRuntimeUrl -Destination $integrationRuntimeInstallerPath -ErrorAction Stop
                } else {
                    Write-Host "Downloading Microsoft Integration Runtime via WebRequest: $integrationRuntimeUrl"
                    $progressPreference = $ProgressPreference
                    $ProgressPreference = 'SilentlyContinue'
                    try {
                        Invoke-WebRequest -Uri $integrationRuntimeUrl -OutFile $integrationRuntimeInstallerPath -UseBasicParsing -ErrorAction Stop
                    } finally {
                        $ProgressPreference = $progressPreference
                    }
                }
            } else {
                Write-Host "Microsoft Integration Runtime installer already exists: $integrationRuntimeInstallerPath"
            }

            if (-not (Test-Path $integrationRuntimeInstallerPath) -or (Get-Item $integrationRuntimeInstallerPath).Length -eq 0) {
                throw "Microsoft Integration Runtime download failed - file not found or empty: $integrationRuntimeInstallerPath"
            }

            $installerSignature = Get-AuthenticodeSignature -FilePath $integrationRuntimeInstallerPath
            if ($installerSignature.Status -ne 'Valid' -or $installerSignature.SignerCertificate.Subject -notmatch 'Microsoft') {
                throw "Microsoft Integration Runtime installer signature validation failed. Status: $($installerSignature.Status); signer: $($installerSignature.SignerCertificate.Subject)"
            }

            $installProcess = Start-Process -FilePath "$env:SystemRoot\System32\msiexec.exe" -ArgumentList @(
                '/i'
                $integrationRuntimeInstallerPath
                '/qn'
                '/norestart'
                '/L*v'
                $integrationRuntimeInstallLogPath
            ) -Wait -PassThru

            if ($installProcess.ExitCode -notin @(0, 1641, 3010)) {
                throw "Microsoft Integration Runtime installation failed with exit code $($installProcess.ExitCode). See $integrationRuntimeInstallLogPath."
            }

            $installedIntegrationRuntime = Get-ArcBoxInstalledIntegrationRuntime -MinimumVersion $integrationRuntimeVersion
            if ($null -eq $installedIntegrationRuntime) {
                throw "Microsoft Integration Runtime $integrationRuntimeVersion was not found in the installed-program registry after msiexec completed. See $integrationRuntimeInstallLogPath."
            }
        } else {
            Write-Host "Microsoft Integration Runtime $($installedIntegrationRuntime.DisplayVersion) is already installed."
        }

        Complete-DeploymentComponent -Name 'SQL Server Integration Runtime' -Message "Microsoft Integration Runtime $($installedIntegrationRuntime.DisplayVersion) is installed on the Hyper-V host."
        } catch {
            Write-Warning "Component 'SQL Server Integration Runtime' failed: $($_.Exception.Message)"
            Complete-DeploymentComponent -Name 'SQL Server Integration Runtime' -Status Failed -Message $_.Exception.Message
        }
    }

    Start-DeploymentComponent -Name 'Deployment report' -Message 'Collecting Azure deployment/resource status and writing the final HTML report.'

    $tags = Get-AzResourceGroup -Name $env:resourceGroup | Select-Object -ExpandProperty Tags
    if ($null -ne $tags) {
        $tags['DeploymentStatus'] = '100% complete - Completed'
        $tags['DeploymentProgress'] = '100% complete - Deployment report (Final HTML report generated and opened in Microsoft Edge.)'
    } else {
        $tags = @{
            'DeploymentStatus'   = '100% complete - Completed'
            'DeploymentProgress' = '100% complete - Deployment report (Final HTML report generated and opened in Microsoft Edge.)'
        }
    }

    $null = Set-AzResourceGroup -ResourceGroupName $env:resourceGroup -Tag $tags
    $vmResourceId = "/subscriptions/$env:subscriptionId/resourceGroups/$env:resourceGroup/providers/Microsoft.Compute/virtualMachines/$env:computername"
    $null = Update-AzTag -ResourceId $vmResourceId -Tag @{ DeploymentStatus = $tags['DeploymentStatus']; DeploymentProgress = $tags['DeploymentProgress'] } -Operation Merge -ErrorAction SilentlyContinue

    if (Test-Path $DeploymentStatusScript) {
        & $DeploymentStatusScript -Action Report -Open
    }

    # Removing the LogonScript Scheduled Task so it won't run on next reboot
    Write-Header 'Removing Logon Task'
    if ($null -ne (Get-ScheduledTask -TaskName 'ArcServersLogonScript' -ErrorAction SilentlyContinue)) {
        Unregister-ScheduledTask -TaskName 'ArcServersLogonScript' -Confirm:$false
    }

    Stop-Transcript
}