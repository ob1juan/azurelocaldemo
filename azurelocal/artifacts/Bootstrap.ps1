param (
    [string]$adminUsername,
    [string]$windowsAdminPasswordBase64,
    [string]$managedDatabaseAdminUsername,
    [string]$managedDatabaseAdminPasswordBase64,
    [string]$azureSqlServerFqdn,
    [string]$azureSqlDatabaseName,
    [string]$azurePostgresqlServerFqdn,
    [string]$azurePostgresqlDatabaseName,
    [string]$vpnSharedKeyBase64,
    [string]$vpnSitePublicIp,
    [string]$vpnGatewayPublicIp,
    [string]$azureVnetAddressPrefix,
    [string]$hyperVNetworkAddressPrefix,
    [string]$ubuntuVpnGatewayIp,
    [string]$tenantId,
    [string]$subscriptionId,
    [string]$resourceGroup,
    [string]$azureLocation,
    [string]$templateBaseUrl,
    [string]$flavor,
    [string]$rdpPort,
    [string]$vmAutologon,
    [string]$namingPrefix,
    [string]$debugEnabled,
    [string]$sqlServerEdition,
    [string]$autoShutdownEnabled,
    [string]$autoShutdownTimezone
)

[System.Environment]::SetEnvironmentVariable('adminUsername', $adminUsername, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('tenantId', $tenantId, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('resourceGroup', $resourceGroup, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('subscriptionId', $subscriptionId, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('azureLocation', $azureLocation, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('templateBaseUrl', $templateBaseUrl, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('flavor', $flavor, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('namingPrefix', $namingPrefix, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('ArcBoxDir', "C:\ArcBox", [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('sqlServerEdition', $sqlServerEdition, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('autoShutdownEnabled', $autoShutdownEnabled, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('autoShutdownTimezone', $autoShutdownTimezone, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('azureSqlServerFqdn', $azureSqlServerFqdn, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('azureSqlDatabaseName', $azureSqlDatabaseName, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('azurePostgresqlServerFqdn', $azurePostgresqlServerFqdn, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('azurePostgresqlDatabaseName', $azurePostgresqlDatabaseName, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('virtualWanEnabled', 'true', [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('vpnSitePublicIp', $vpnSitePublicIp, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('vpnGatewayPublicIp', $vpnGatewayPublicIp, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('azureVnetAddressPrefix', $azureVnetAddressPrefix, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('hyperVNetworkAddressPrefix', $hyperVNetworkAddressPrefix, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('ubuntuVpnGatewayIp', $ubuntuVpnGatewayIp, [System.EnvironmentVariableTarget]::Machine)

# Set the Hyper-V host time zone to match the time zone supplied by the ARM/Bicep template
# (the same Windows time zone ID used for the Azure auto-shutdown schedule). The nested VMs are
# aligned to this same time zone later by ArcServersLogonScript.ps1.
if (-not [string]::IsNullOrWhiteSpace($autoShutdownTimezone)) {
    try {
        Write-Output "Setting Hyper-V host time zone to '$autoShutdownTimezone'"
        Set-TimeZone -Id $autoShutdownTimezone
    } catch {
        Write-Warning "Failed to set host time zone to '$autoShutdownTimezone': $($_.Exception.Message)"
    }
}

if ($debugEnabled -eq "true") {
    [System.Environment]::SetEnvironmentVariable('ErrorActionPreference', "Break", [System.EnvironmentVariableTarget]::Machine)
} else {
    [System.Environment]::SetEnvironmentVariable('ErrorActionPreference', "Continue", [System.EnvironmentVariableTarget]::Machine)
}

# Formatting VMs disk
$disk = Get-Disk | Where-Object partitionstyle -eq 'raw' | Select-Object -First 1
if ($null -ne $disk) {
    $driveLetter = "F"
    $label = "VMsDisk"
    $disk | Initialize-Disk -PartitionStyle MBR -PassThru | `
        New-Partition -UseMaximumSize -DriveLetter $driveLetter | `
        Format-Volume -FileSystem NTFS -NewFileSystemLabel $label -Confirm:$false -Force
} else {
    Write-Output "No raw disk found; the VMs disk is already formatted."
}

# Creating ArcBox path
Write-Output "Creating ArcBox path"
$Env:ArcBoxDir = "C:\ArcBox"
$Env:ArcBoxDscDir = "$Env:ArcBoxDir\DSC"
$Env:ArcBoxLogsDir = "$Env:ArcBoxDir\Logs"
$Env:ArcBoxVMDir = "F:\Virtual Machines"
$Env:ArcBoxKVDir = "$Env:ArcBoxDir\KeyVault"
$Env:ArcBoxGitOpsDir = "$Env:ArcBoxDir\GitOps"
$Env:ArcBoxIconDir = "$Env:ArcBoxDir\Icons"
$Env:agentScript = "$Env:ArcBoxDir\agentScript"
$Env:ArcBoxTestsDir = "$Env:ArcBoxDir\Tests"
$Env:ToolsDir = "C:\Tools"
$Env:tempDir = "C:\Temp"

New-Item -Path $Env:ArcBoxDir -ItemType directory -Force
New-Item -Path $Env:ArcBoxDscDir -ItemType directory -Force
New-Item -Path $Env:ArcBoxLogsDir -ItemType directory -Force
New-Item -Path $Env:ArcBoxVMDir -ItemType directory -Force
New-Item -Path $Env:ArcBoxKVDir -ItemType directory -Force
New-Item -Path $Env:ArcBoxGitOpsDir -ItemType directory -Force
New-Item -Path $Env:ArcBoxIconDir -ItemType directory -Force
New-Item -Path $Env:ToolsDir -ItemType Directory -Force
New-Item -Path $Env:tempDir -ItemType directory -Force
New-Item -Path $Env:agentScript -ItemType directory -Force
New-Item -Path $Env:ArcBoxTestsDir -ItemType directory -Force

Start-Transcript -Path $Env:ArcBoxLogsDir\Bootstrap.log

$DeploymentStatusScript = Join-Path -Path $Env:ArcBoxDir -ChildPath 'DeploymentStatus.ps1'
$CurrentDeploymentComponent = 'Client bootstrap'
trap {
    if (-not [string]::IsNullOrWhiteSpace($DeploymentStatusScript) -and (Test-Path $DeploymentStatusScript)) {
        & $DeploymentStatusScript -Action Complete -Component $CurrentDeploymentComponent -Status Failed -Message $_.Exception.Message
        & $DeploymentStatusScript -Action Report -Open
    }
    try { Stop-Transcript } catch { }
    throw $_
}

Invoke-WebRequest ($templateBaseUrl + "artifacts/DeploymentStatus.ps1") -OutFile $DeploymentStatusScript
& $DeploymentStatusScript -Action Init
& $DeploymentStatusScript -Action Start -Component $CurrentDeploymentComponent -Message 'Bootstrap extension started.'

# Set SyncForegroundPolicy to 1 to ensure that the scheduled task runs after the client VM joins the domain
Set-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" "SyncForegroundPolicy" 1

# Copy PowerShell Profile and Reload
Invoke-WebRequest ($templateBaseUrl + "artifacts/PSProfile.ps1") -OutFile $PsHome\Profile.ps1
.$PsHome\Profile.ps1

# Extending C:\ partition to the maximum size
Write-Host "Extending C:\ partition to the maximum size"
$partitionSize = Get-PartitionSupportedSize -DriveLetter C
if ($partitionSize.SizeMax -gt (Get-Partition -DriveLetter C).Size) {
    Resize-Partition -DriveLetter C -Size $partitionSize.SizeMax
} else {
    Write-Output "The C:\ partition is already at the maximum supported size."
}

# Installing PowerShell Modules
Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force

Install-Module -Name Microsoft.PowerShell.PSResourceGet -Force

# Install dependent Az modules before Az.Accounts. Installing Az modules can resolve the
# latest compatible Az.Accounts version, so force the matching account bundle last.
# See: https://github.com/microsoft/azure_arc/issues/3359
Install-PSResource -Name Az.KeyVault -Version 6.4.1 -Scope AllUsers -Quiet -AcceptLicense -TrustRepository -Reinstall
Install-PSResource -Name Az.Compute -Version 11.1.0 -Scope AllUsers -Quiet -AcceptLicense -TrustRepository -Reinstall
Install-PSResource -Name Az.Resources -Version 9.0.0 -Scope AllUsers -Quiet -AcceptLicense -TrustRepository -Reinstall
Install-PSResource -Name Az.Accounts -Version 5.5.5 -Scope AllUsers -Quiet -AcceptLicense -TrustRepository -Reinstall
Install-PSResource -Name Microsoft.PowerShell.SecretManagement -Version 1.1.2 -Scope AllUsers -Quiet -AcceptLicense -TrustRepository -Reinstall

# Import the module to ensure the correct version is loaded
Import-Module Az.Accounts -RequiredVersion 5.5.5 -Force -ErrorAction Stop
Import-Module Az.KeyVault -RequiredVersion 6.4.1 -Force -ErrorAction Stop
Import-Module Az.Resources -RequiredVersion 9.0.0 -Force -ErrorAction Stop

Connect-AzAccount -Identity -Tenant $tenantId -Subscription $subscriptionId -ErrorAction Stop | Out-Null
Set-AzContext -Tenant $tenantId -SubscriptionId $subscriptionId -ErrorAction Stop | Out-Null

if (Test-Path $DeploymentStatusScript) {
    & $DeploymentStatusScript -Action Start -Component $CurrentDeploymentComponent -Message 'Started bootstrap-script...' -ResourceGroup $resourceGroup -SubscriptionId $subscriptionId -TenantId $tenantId
}

$KeyVault = Get-AzKeyVault -ResourceGroupName $resourceGroup

# Set Key Vault Name as an environment variable
[System.Environment]::SetEnvironmentVariable('keyVaultName', $KeyVault.VaultName, [System.EnvironmentVariableTarget]::Machine)

# Import required module
Import-Module Microsoft.PowerShell.SecretManagement

# Register the Azure Key Vault as a secret vault if not already registered
# Ensure you have installed the SecretManagement and SecretStore modules along with the Key Vault extension

if (-not (Get-SecretVault -Name $KeyVault.VaultName -ErrorAction Ignore)) {
    Register-SecretVault -Name $KeyVault.VaultName -ModuleName Az.KeyVault -VaultParameters @{ AZKVaultName = $KeyVault.VaultName } -DefaultVault
}

# Decode the password (passed as base64 to survive command-line quoting) and store it in Key
# Vault from this VM, which reaches KV over the private endpoint now that public access is disabled.
$windowsAdminPassword = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($windowsAdminPasswordBase64))
Set-Secret -Name windowsAdminPassword -Secret (ConvertTo-SecureString $windowsAdminPassword -AsPlainText -Force)

$managedDatabaseAdminPassword = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($managedDatabaseAdminPasswordBase64))
Set-Secret -Name managedDatabaseAdminUsername -Secret $managedDatabaseAdminUsername
Set-Secret -Name managedDatabaseAdminPassword -Secret (ConvertTo-SecureString $managedDatabaseAdminPassword -AsPlainText -Force)

$vpnSharedKey = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($vpnSharedKeyBase64))
Set-Secret -Name vwanVpnSharedKey -Secret (ConvertTo-SecureString $vpnSharedKey -AsPlainText -Force) -ErrorAction Stop
$vpnSharedKeyDesktopPath = Join-Path -Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::CommonDesktopDirectory)) -ChildPath 'Virtual WAN VPN Shared Key.txt'
Set-Content -Path $vpnSharedKeyDesktopPath -Value $vpnSharedKey -NoNewline -Encoding ASCII -Force
Write-Output "Saved the Virtual WAN VPN shared key to '$vpnSharedKeyDesktopPath'."
$vpnSharedKey = $null

$adminPassword = Get-Secret -Name windowsAdminPassword -AsPlainText

if ($vmAutologon -eq "true") {

    Write-Host "Configuring VM Autologon"

    Set-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" "AutoAdminLogon" "1"
    Set-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" "DefaultUserName" $adminUsername
    Set-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" "DefaultDomainName" $env:COMPUTERNAME
    Set-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" "DefaultPassword" $adminPassword
    Set-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" "ForceAutoLogon" "1"
} else {

    Write-Host "Not configuring VM Autologon"

}

# Installing tools and module

Write-Header "Installing PowerShell 7"

if (Get-Command pwsh.exe -ErrorAction SilentlyContinue) {
    Write-Output "PowerShell 7 is already installed."
} else {
    $ProgressPreference = 'SilentlyContinue'
    $powerShell7Version = '7.6.10'
    $powerShell7Installer = Join-Path $env:TEMP "PowerShell-$powerShell7Version-win-x64.msi"
    $downloadUrl = "https://github.com/PowerShell/PowerShell/releases/download/v$powerShell7Version/PowerShell-$powerShell7Version-win-x64.msi"
    $downloadError = $null
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            Invoke-WebRequest -UseBasicParsing -Uri $downloadUrl -OutFile $powerShell7Installer -ErrorAction Stop
            $downloadError = $null
            break
        } catch {
            $downloadError = $_
            Remove-Item $powerShell7Installer -Force -ErrorAction SilentlyContinue
            if ($attempt -lt 5) {
                Write-Warning "PowerShell 7 download failed (attempt $attempt of 5); retrying."
                Start-Sleep -Seconds 15
            }
        }
    }
    if ($null -ne $downloadError) {
        throw $downloadError
    }

    $installer = Start-Process msiexec.exe -Wait -PassThru -ArgumentList "/I `"$powerShell7Installer`" /quiet ADD_EXPLORER_CONTEXT_MENU_OPENPOWERSHELL=1 ADD_FILE_CONTEXT_MENU_RUNPOWERSHELL=1 ENABLE_PSREMOTING=1 REGISTER_MANIFEST=1 USE_MU=1 ENABLE_MU=1 ADD_PATH=1"
    if ($installer.ExitCode -ne 0) {
        throw "PowerShell 7 installation failed with exit code $($installer.ExitCode)."
    }
    Remove-Item $powerShell7Installer -Force -ErrorAction SilentlyContinue
}

Copy-Item $PsHome\Profile.ps1 -Destination "C:\Program Files\PowerShell\7\" -Force

$modules = @("Azure.Arc.Jumpstart.Common")

foreach ($module in $modules) {
    Install-PSResource -Name $module -Scope AllUsers -Quiet -AcceptLicense -TrustRepository
}

Write-Header "Fetching GitHub Artifacts"

# All flavors
Write-Host "Fetching Artifacts for All Flavors"
Invoke-WebRequest ($templateBaseUrl + "artifacts/LogInstructions.txt") -OutFile $Env:ArcBoxLogsDir\LogInstructions.txt
Invoke-WebRequest ($templateBaseUrl + "artifacts/dsc/common.dsc.yml") -OutFile $Env:ArcBoxDscDir\common.dsc.yml
Invoke-WebRequest ($templateBaseUrl + "artifacts/dsc/virtual_machines_sql.dsc.yml") -OutFile $Env:ArcBoxDscDir\virtual_machines_sql.dsc.yml
Invoke-WebRequest ($templateBaseUrl + "artifacts/WinGet.ps1") -OutFile $Env:ArcBoxDir\WinGet.ps1
Invoke-WebRequest ($templateBaseUrl + "artifacts/DeploymentStatus.ps1") -OutFile $DeploymentStatusScript

# ITPro
Write-Host "Fetching Artifacts for ITPro Flavor"
Invoke-WebRequest ($templateBaseUrl + "artifacts/ArcServersLogonScript.ps1") -OutFile $Env:ArcBoxDir\ArcServersLogonScript.ps1
Invoke-WebRequest ($templateBaseUrl + "artifacts/Connect-ArcBoxVm.ps1") -OutFile $Env:ArcBoxDir\Connect-ArcBoxVm.ps1
$requiredHostScripts = @(
    (Join-Path -Path $Env:ArcBoxDir -ChildPath 'ArcServersLogonScript.ps1')
    (Join-Path -Path $Env:ArcBoxDir -ChildPath 'Connect-ArcBoxVm.ps1')
)
foreach ($requiredHostScript in $requiredHostScripts) {
    $hostScriptFile = Get-Item -Path $requiredHostScript -ErrorAction SilentlyContinue
    if ($null -eq $hostScriptFile -or $hostScriptFile.Length -eq 0) {
        throw "Required Hyper-V host script was not copied to C:\ArcBox: $requiredHostScript"
    }
    Write-Host "Verified Hyper-V host script: $requiredHostScript"
}
Invoke-WebRequest ($templateBaseUrl + "artifacts/installArcAgent.ps1") -OutFile $Env:ArcBoxDir\agentScript\installArcAgent.ps1
Invoke-WebRequest ($templateBaseUrl + "artifacts/installArcAgentUbuntu.sh") -OutFile $Env:ArcBoxDir\agentScript\installArcAgentUbuntu.sh
Invoke-WebRequest ($templateBaseUrl + "artifacts/dsc/itpro.dsc.yml") -OutFile $Env:ArcBoxDscDir\itpro.dsc.yml
Invoke-WebRequest ($templateBaseUrl + "artifacts/dsc/virtual_machines_itpro.dsc.yml") -OutFile $Env:ArcBoxDscDir\virtual_machines_itpro.dsc.yml

# SQL + PostgreSQL demo artifacts
Invoke-WebRequest ($templateBaseUrl + "artifacts/iis/Configure-IIS.ps1") -OutFile $Env:ArcBoxDir\Configure-IIS.ps1
Invoke-WebRequest ($templateBaseUrl + "artifacts/iis/Initialize-ArcBoxSqlDemo.ps1") -OutFile $Env:ArcBoxDir\Initialize-ArcBoxSqlDemo.ps1
Invoke-WebRequest ($templateBaseUrl + "artifacts/Initialize-ArcBoxSqlAvailabilityGroup.ps1") -OutFile $Env:ArcBoxDir\Initialize-ArcBoxSqlAvailabilityGroup.ps1 -ErrorAction Stop
Invoke-WebRequest ($templateBaseUrl + "artifacts/postgres/Configure-Postgres.sh") -OutFile $Env:ArcBoxDir\Configure-Postgres.sh
Invoke-WebRequest ($templateBaseUrl + "artifacts/Configure-UbuntuDns.sh") -OutFile $Env:ArcBoxDir\Configure-UbuntuDns.sh
Invoke-WebRequest ($templateBaseUrl + "artifacts/Configure-VwanVpn.sh") -OutFile $Env:ArcBoxDir\Configure-VwanVpn.sh

New-Item -path alias:azdata -value 'C:\Program Files (x86)\Microsoft SDKs\Azdata\CLI\wbin\azdata.cmd'

# Disable Microsoft Edge sidebar
$RegistryPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Edge'
$Name = 'HubsSidebarEnabled'
$Value = '00000000'
# Create the key if it does not exist
If (-NOT (Test-Path $RegistryPath)) {
    New-Item -Path $RegistryPath -Force | Out-Null
}
New-ItemProperty -Path $RegistryPath -Name $Name -Value $Value -PropertyType DWORD -Force

# Disable Microsoft Edge first-run Welcome screen
$RegistryPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Edge'
$Name = 'HideFirstRunExperience'
$Value = '00000001'
# Create the key if it does not exist
If (-NOT (Test-Path $RegistryPath)) {
    New-Item -Path $RegistryPath -Force | Out-Null
}
New-ItemProperty -Path $RegistryPath -Name $Name -Value $Value -PropertyType DWORD -Force

# Set Diagnostic Data settings

$telemetryPath = "HKLM:\Software\Policies\Microsoft\Windows\DataCollection"
$telemetryProperty = "AllowTelemetry"
$telemetryValue = 3

$oobePath = "HKLM:\Software\Policies\Microsoft\Windows\OOBE"
$oobeProperty = "DisablePrivacyExperience"
$oobeValue = 1

# Create the registry key and set the value for AllowTelemetry
if (-not (Test-Path $telemetryPath)) {
    New-Item -Path $telemetryPath -Force | Out-Null
}
Set-ItemProperty -Path $telemetryPath -Name $telemetryProperty -Value $telemetryValue

# Create the registry key and set the value for DisablePrivacyExperience
if (-not (Test-Path $oobePath)) {
    New-Item -Path $oobePath -Force | Out-Null
}
Set-ItemProperty -Path $oobePath -Name $oobeProperty -Value $oobeValue

Write-Host "Registry keys and values for Diagnostic Data settings have been set successfully."

# Change RDP Port
Write-Host "RDP port number from configuration is $rdpPort"
$TSPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
$RDPTCPpath = $TSPath + '\Winstations\RDP-Tcp'
Set-ItemProperty -Path $TSPath -Name 'fDenyTSConnections' -Value 0

if (($null -ne $rdpPort) -and ($rdpPort -ne "") -and ($rdpPort -ne "3389")) {
    Write-Host "Configuring RDP port number to $rdpPort"

    # RDP port
    $portNumber = (Get-ItemProperty -Path $RDPTCPpath -Name 'PortNumber').PortNumber
    Write-Host "Current RDP PortNumber: $portNumber"
    if (!($portNumber -eq $rdpPort)) {
        Write-Host Setting RDP PortNumber to $rdpPort
        Set-ItemProperty -Path $RDPTCPpath -name 'PortNumber' -Value $rdpPort
        Restart-Service TermService -force
    }

    $systemroot = Get-Content env:systemroot
    netsh advfirewall firewall add rule name="Remote Desktop - Custom Port" dir=in program=$systemroot\system32\svchost.exe service=termservice action=allow protocol=TCP localport=$rdpPort enable=yes

    Write-Host "RDP port configuration complete."
} else {
    netsh advfirewall firewall set rule group="remote desktop" new Enable=Yes
}

# Workaround for https://github.com/microsoft/azure_arc/issues/3035

# Define firewall rule name
$ruleName = "Block RDP UDP 3389"

# Check if the rule already exists
$existingRule = Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue

if ($existingRule) {
    Write-Host "Firewall rule '$ruleName' already exists. No changes made."
} else {
    # Create a new firewall rule to block UDP traffic on port 3389
    New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Protocol UDP -LocalPort 3389 -Action Block -Enabled True
    Write-Host "Firewall rule '$ruleName' created successfully. RDP UDP is now blocked."
}

# Define the registry path
$registryPath = "HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services"

# Define the registry key name
$registryName = "fClientDisableUDP"

# Define the value (1 = Disable Connect Time Detect and Continuous Network Detect)
$registryValue = 1

# Check if the registry path exists, if not, create it
if (-not (Test-Path $registryPath)) {
    New-Item -Path $registryPath -Force | Out-Null
}

# Set the registry key
Set-ItemProperty -Path $registryPath -Name $registryName -Value $registryValue -Type DWord

# Confirm the change
Write-Host "Registry setting applied successfully. fClientDisableUDP set to $registryValue"

Write-Header "Configuring Logon Scripts"

$ScheduledTaskExecutable = "pwsh.exe"

if (Test-Path $DeploymentStatusScript) {
    & $DeploymentStatusScript -Action Start -Component $CurrentDeploymentComponent -Message 'Restarting and installing WinGet packages...' -ResourceGroup $resourceGroup -SubscriptionId $subscriptionId -TenantId $tenantId
}

# Creating scheduled task for WinGet.ps1
$LogonTrigger = New-ScheduledTaskTrigger -AtLogOn
$StartupTrigger = New-ScheduledTaskTrigger -AtStartup
$StartupTrigger.Delay = 'PT2M'
$Action = New-ScheduledTaskAction -Execute $ScheduledTaskExecutable -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$Env:ArcBoxDir\WinGet.ps1`""

function Register-ArcBoxScheduledTask {
    param(
        [string]$TaskName,
        [Microsoft.Management.Infrastructure.CimInstance]$TaskAction,
        [Microsoft.Management.Infrastructure.CimInstance[]]$Trigger
    )

    # Interactive logon needs no password; LSA can reject the correct one shortly after provisioning.
    $principal = New-ScheduledTaskPrincipal -UserId "$env:COMPUTERNAME\$adminUsername" -LogonType Interactive -RunLevel Highest
    Register-ScheduledTask -TaskName $TaskName -Trigger $Trigger -Principal $principal -Action $TaskAction -Force -ErrorAction Stop | Out-Null
}

Register-ArcBoxScheduledTask -TaskName 'WinGetLogonScript' -Trigger @($LogonTrigger, $StartupTrigger) -TaskAction $Action

# Creating scheduled task for ArcServersLogonScript.ps1
$Action = New-ScheduledTaskAction -Execute $ScheduledTaskExecutable -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$Env:ArcBoxDir\ArcServersLogonScript.ps1`""
Register-ArcBoxScheduledTask -TaskName 'ArcServersLogonScript' -Trigger $LogonTrigger -TaskAction $Action

# Disabling Windows Server Manager Scheduled Task
Get-ScheduledTask -TaskName ServerManager | Disable-ScheduledTask

& $DeploymentStatusScript -Action Complete -Component 'Client bootstrap' -Status Completed -Message 'Artifacts downloaded and startup scheduled tasks registered.'

Write-Header "Installing Hyper-V"
Write-Host "Installing Hyper-V and restart"
$CurrentDeploymentComponent = 'Hyper-V feature installation'
& $DeploymentStatusScript -Action Start -Component $CurrentDeploymentComponent -Message 'Installing Windows features required for nested virtualization.'
Enable-WindowsOptionalFeature -Online -FeatureName Containers -All -NoRestart
Enable-WindowsOptionalFeature -Online -FeatureName VirtualMachinePlatform -NoRestart
Install-WindowsFeature -Name Hyper-V -IncludeAllSubFeature -IncludeManagementTools
& $DeploymentStatusScript -Action Complete -Component $CurrentDeploymentComponent -Status Completed -Message 'Hyper-V features installed; restarting the client VM.'

# Clean up Bootstrap.log
Write-Host "Clean up Bootstrap.log"
Stop-Transcript
$logSuppress = Get-Content $Env:ArcBoxLogsDir\Bootstrap.log | Where-Object { $_ -notmatch "Host Application: $ScheduledTaskExecutable" }
$logSuppress | Set-Content $Env:ArcBoxLogsDir\Bootstrap.log -Force

if ($vmAutologon -eq "true") {
    $winlogonPath = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
    $systemPolicyPath = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'

    Set-ItemProperty -Path $systemPolicyPath -Name 'legalnoticecaption' -Value ''
    Set-ItemProperty -Path $systemPolicyPath -Name 'legalnoticetext' -Value ''
    Set-ItemProperty -Path $winlogonPath -Name 'AutoAdminLogon' -Value '1'
    Set-ItemProperty -Path $winlogonPath -Name 'DefaultUserName' -Value $adminUsername
    Set-ItemProperty -Path $winlogonPath -Name 'DefaultDomainName' -Value $env:COMPUTERNAME
    Set-ItemProperty -Path $winlogonPath -Name 'DefaultPassword' -Value $adminPassword
    Set-ItemProperty -Path $winlogonPath -Name 'ForceAutoLogon' -Value '1'
}

# Restart computer
Restart-Computer