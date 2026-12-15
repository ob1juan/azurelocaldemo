#Requires -Version 5.1
[CmdletBinding()]
param([string]$ConfigurationPath = 'C:\AzureLocal\Configuration.json')

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Import-Module (Join-Path $PSScriptRoot 'AzureLocalLab.psm1') -Force
Import-Module Posh-SSH -RequiredVersion 3.2.7
$settings = Get-Content -LiteralPath $ConfigurationPath -Raw | ConvertFrom-Json
$lab = Get-AzureLocalLabConfiguration -NamingPrefix $settings.NamingPrefix
if ($settings.SqlServerEdition -notin @('Developer', 'Enterprise')) {
    throw 'The two-database clusterless SQL availability group requires Developer or Enterprise edition.'
}
$password = (Get-AzKeyVaultSecret -VaultName $settings.KeyVaultName -Name windowsAdminPassword).SecretValue
$credential = [pscredential]::new('Administrator', $password)
$imageCredential = [pscredential]::new('Administrator', (ConvertTo-SecureString 'JS123!!' -AsPlainText -Force))
$nodeCredential = New-AzureLocalNodeCredential -Configuration $lab -Password $password
$nodeSession = New-PSSession -VMName $lab.Names.Node -Credential $nodeCredential
$ssh = $null

function Invoke-LinuxCommand {
    param([Parameter(Mandatory)][string]$Command, [int]$TimeoutSeconds = 3600)
    $result = Invoke-SSHCommand -SSHSession $ssh -Command $Command -TimeOut $TimeoutSeconds -ErrorAction Stop
    if ($result.ExitStatus -ne 0) {
        throw "Linux provisioning failed (exit $($result.ExitStatus)): $($result.Error -join ' ') $($result.Output -join ' ')"
    }
    return $result.Output
}

function Send-LinuxScript {
    param([Parameter(Mandatory)][string]$LocalPath, [Parameter(Mandatory)][string]$RemotePath)
    $content = (Get-Content -LiteralPath $LocalPath -Raw) -replace "`r`n", "`n"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($content))
    Invoke-LinuxCommand -Command "umask 077; printf %s '$encoded' | base64 -d > '$RemotePath'" | Out-Null
}

try {
    $images = Join-Path $lab.DataPath Images
    $sqlImageName = switch ($settings.SqlServerEdition) {
        Enterprise { 'ArcBox-SQL-ENT.vhdx' }
        Developer { 'ArcBox-SQL-DEV.vhdx' }
    }
    foreach ($image in @($sqlImageName, 'ArcBox-Ubuntu-01.vhdx')) {
        Save-AzureLocalImage -Uri "https://jumpstartprodsg.blob.core.windows.net/arcbox/prod/$image" -Path (Join-Path $images $image)
    }
    $shareName = 'AzureLocalImages'
    $shareAccount = "$env:COMPUTERNAME\$($settings.AdminUsername)"
    if (-not (Get-SmbShare -Name $shareName -ErrorAction SilentlyContinue)) {
        New-SmbShare -Name $shareName -Path $images -ReadAccess $shareAccount -CachingMode None | Out-Null
    }
    if (-not (Get-NetFirewallRule -DisplayName 'Azure Local image transfer' -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName 'Azure Local image transfer' -Direction Inbound -Protocol TCP -LocalPort 445 -RemoteAddress $lab.NodeAddress -Action Allow | Out-Null
    }
    $shareCredential = [pscredential]::new($shareAccount, $password)
    $vmRecords = Invoke-Command -Session $nodeSession -ArgumentList $lab, $sqlImageName, $shareCredential -ScriptBlock {
        param($Lab, $SqlImageName, $ShareCredential)
        $ErrorActionPreference = 'Stop'
        Import-Module Hyper-V
        Import-Module FailoverClusters
        $volumes = @(Get-ClusterSharedVolume | Where-Object State -eq Online | Sort-Object { $_.SharedVolumeInfo.Partition.SizeRemaining } -Descending)
        if ($volumes.Count -eq 0) { throw 'Azure Local has no online cluster shared volume for workloads.' }
        $root = Join-Path $volumes[0].SharedVolumeInfo.FriendlyVolumeName AzureLocal
        $imagePath = Join-Path $root Images
        New-Item -ItemType Directory -Path $imagePath -Force | Out-Null
        New-PSDrive -Name ImageSource -PSProvider FileSystem -Root "\\$($Lab.Gateway)\AzureLocalImages" -Credential $ShareCredential | Out-Null
        try {
            foreach ($image in @($SqlImageName, 'ArcBox-Ubuntu-01.vhdx')) {
                if (-not (Test-Path (Join-Path $imagePath $image))) {
                    Copy-Item -LiteralPath "ImageSource:\$image" -Destination $imagePath
                }
            }
        } finally {
            Remove-PSDrive -Name ImageSource
        }
        $switches = @(Get-VMSwitch | Where-Object SwitchType -eq External)
        if ($switches.Count -ne 1) { throw "Expected one Azure Local management/compute switch; found $($switches.Count)." }
        foreach ($vm in @(
            @{ Name = $Lab.Names.PrimarySql; Image = $SqlImageName; Memory = 6GB; Address = $Lab.PrimarySqlAddress; Linux = $false },
            @{ Name = $Lab.Names.SecondarySql; Image = $SqlImageName; Memory = 6GB; Address = $Lab.SecondarySqlAddress; Linux = $false },
            @{ Name = $Lab.Names.Linux; Image = 'ArcBox-Ubuntu-01.vhdx'; Memory = 4GB; Address = $Lab.LinuxAddress; Linux = $true }
        )) {
            if (-not (Get-VM -Name $vm.Name -ErrorAction SilentlyContinue)) {
                $path = Join-Path $root $vm.Name
                New-Item -ItemType Directory -Path $path -Force | Out-Null
                $disk = Join-Path $path OS.vhdx
                New-VHD -Path $disk -ParentPath (Join-Path $imagePath $vm.Image) -Differencing | Out-Null
                New-VM -Name $vm.Name -Generation 2 -MemoryStartupBytes $vm.Memory -VHDPath $disk -Path $path -SwitchName $switches[0].Name | Out-Null
                Set-VMProcessor -VMName $vm.Name -Count 2
                Set-VMMemory -VMName $vm.Name -DynamicMemoryEnabled $false
                $mac = '00155D' + ([guid]::NewGuid().ToString('N').Substring(0, 6))
                Set-VMNetworkAdapter -VMName $vm.Name -StaticMacAddress $mac
                Set-VM -Name $vm.Name -AutomaticStartAction Start -AutomaticStopAction ShutDown -CheckpointType Disabled
                if ($vm.Linux) { Set-VMFirmware -VMName $vm.Name -EnableSecureBoot Off }
                Add-ClusterVirtualMachineRole -VMName $vm.Name | Out-Null
            }
            [pscustomobject]@{
                Name = $vm.Name
                Address = $vm.Address
                MacAddress = (Get-VMNetworkAdapter -VMName $vm.Name).MacAddress
            }
        }
    }
    Remove-SmbShare -Name $shareName -Force
    foreach ($vm in $vmRecords) {
        $reservation = Get-DhcpServerv4Reservation -ScopeId 10.10.1.0 | Where-Object IPAddress -eq $vm.Address
        if (-not $reservation) {
            Add-DhcpServerv4Reservation -ScopeId 10.10.1.0 -IPAddress $vm.Address -ClientId $vm.MacAddress -Name $vm.Name
        } elseif (($reservation.ClientId -replace '-', '') -ne $vm.MacAddress) {
            throw "DHCP address '$($vm.Address)' is reserved for a different client."
        }
    }
    Invoke-Command -Session $nodeSession -ScriptBlock { New-Item -ItemType Directory -Path C:\AzureLocal\Scripts -Force | Out-Null }
    foreach ($file in @('AzureLocalLab.psm1', 'Initialize-ArcBoxSqlAvailabilityGroup.ps1', 'Initialize-ArcBoxSqlDemo.ps1', 'Configure-IIS.ps1')) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $file) -ToSession $nodeSession -Destination C:\AzureLocal\Scripts
    }
    Invoke-Command -Session $nodeSession -ArgumentList $lab, $credential, $imageCredential, $settings -ScriptBlock {
        param($Lab, $Credential, $ImageCredential, $Settings)
        $ErrorActionPreference = 'Stop'
        Import-Module C:\AzureLocal\Scripts\AzureLocalLab.psm1 -Force
        foreach ($vm in @(
            @{ Name = $Lab.Names.PrimarySql; Address = $Lab.PrimarySqlAddress },
            @{ Name = $Lab.Names.SecondarySql; Address = $Lab.SecondarySqlAddress }
        )) {
            if ((Get-VM -Name $vm.Name).State -ne 'Running') { Start-VM -Name $vm.Name | Out-Null }
            # The public evaluation image password is used only until its first, mandatory rotation.
            $initialCredential = Wait-AzureLocalPowerShellDirect -VMName $vm.Name -Credential $Credential -FallbackCredential $ImageCredential -PassThru
            $rotatePassword = $initialCredential.GetNetworkCredential().Password -ceq $ImageCredential.GetNetworkCredential().Password
            $restart = Invoke-Command -VMName $vm.Name -Credential $initialCredential -ArgumentList $vm, $Lab, $Credential.Password, $Settings, $rotatePassword -ScriptBlock {
                    param($VM, $Lab, $Password, $Settings, $RotatePassword)
                    $ErrorActionPreference = 'Stop'
                    if ($RotatePassword) { Set-LocalUser -Name Administrator -Password $Password -PasswordNeverExpires $true }
                    $restartNeeded = $env:COMPUTERNAME -ne $VM.Name
                    if ($restartNeeded) { Rename-Computer -NewName $VM.Name -Force | Out-Null }
                    $adapter = Get-NetAdapter | Where-Object Status -eq Up | Select-Object -First 1
                    Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ServerAddresses $Lab.DomainControllerAddress
                    if (-not (Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 | Where-Object IPAddress -eq $VM.Address)) {
                        Set-NetIPInterface -InterfaceIndex $adapter.ifIndex -Dhcp Disabled
                        Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 | Remove-NetIPAddress -Confirm:$false
                        Get-NetRoute -InterfaceIndex $adapter.ifIndex -DestinationPrefix 0.0.0.0/0 -ErrorAction SilentlyContinue | Remove-NetRoute -Confirm:$false
                        New-NetIPAddress -InterfaceIndex $adapter.ifIndex -IPAddress $VM.Address -PrefixLength 24 -DefaultGateway $Lab.Gateway | Out-Null
                    }
                    if (-not (Get-NetRoute -DestinationPrefix $Settings.AzureVnetAddressPrefix -ErrorAction SilentlyContinue | Where-Object NextHop -eq $Lab.LinuxAddress)) {
                        New-NetRoute -DestinationPrefix $Settings.AzureVnetAddressPrefix -InterfaceIndex $adapter.ifIndex -NextHop $Lab.LinuxAddress | Out-Null
                    }
                    if (-not (Get-NetFirewallRule -DisplayName 'Block Azure host IMDS' -ErrorAction SilentlyContinue)) {
                        New-NetFirewallRule -DisplayName 'Block Azure host IMDS' -Direction Outbound -RemoteAddress 169.254.169.254 -Action Block | Out-Null
                    }
                    Set-TimeZone -Id $Settings.TimeZone
                    if ($restartNeeded) {
                        & shutdown.exe /r /t 5
                        if ($LASTEXITCODE -ne 0) { throw 'The SQL guest restart could not be scheduled.' }
                    }
                    return $restartNeeded
            }
            if ($restart) { Start-Sleep -Seconds 60 }
            Wait-AzureLocalPowerShellDirect -VMName $vm.Name -Credential $Credential
        }
        if ((Get-VM -Name $Lab.Names.Linux).State -ne 'Running') { Start-VM -Name $Lab.Names.Linux | Out-Null }
    }

    $linuxAddress = $null
    Wait-AzureLocalCondition -Description 'Linux guest address reported by Azure Local' -Condition {
        $script:linuxAddress = Invoke-Command -Session $nodeSession -ArgumentList $lab.Names.Linux -ScriptBlock {
            param($Name)
            Get-VMNetworkAdapter -VMName $Name | Select-Object -ExpandProperty IPAddresses |
                Where-Object { $_ -match '^10\.10\.1\.\d+$' } | Select-Object -First 1
        }
        -not [string]::IsNullOrWhiteSpace($script:linuxAddress)
    }
    $linuxCredential = [pscredential]::new('jumpstart', $password)
    $factoryLinuxCredential = [pscredential]::new('jumpstart', (ConvertTo-SecureString 'JS123!!' -AsPlainText -Force))
    $ssh = New-AzureLocalSshSession -Address $linuxAddress -Credential $linuxCredential -FallbackCredential $factoryLinuxCredential
    $encodedPassword = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("jumpstart:$([pscredential]::new('u', $password).GetNetworkCredential().Password)"))
    Invoke-LinuxCommand -Command "printf %s '$encodedPassword' | base64 -d | sudo chpasswd" | Out-Null
    $linuxCredential = [pscredential]::new('jumpstart', $password)
    Invoke-LinuxCommand -Command "sudo hostnamectl set-hostname '$($lab.Names.Linux)'; grep -q '^127.0.1.1 ' /etc/hosts && sudo sed -i 's/^127.0.1.1 .*/127.0.1.1 $($lab.Names.Linux)/' /etc/hosts || echo '127.0.1.1 $($lab.Names.Linux)' | sudo tee -a /etc/hosts >/dev/null" | Out-Null
    Send-LinuxScript -LocalPath (Join-Path $PSScriptRoot Configure-UbuntuDns.sh) -RemotePath /home/jumpstart/Configure-UbuntuDns.sh
    Invoke-LinuxCommand -Command "DNS_SERVERS='$($lab.DomainControllerAddress)' DNS_SEARCH='$($lab.Domain)' bash /home/jumpstart/Configure-UbuntuDns.sh" | Out-Null
    Remove-SSHSession -SSHSession $ssh | Out-Null
    $ssh = $null
    Start-Sleep -Seconds 30
    $ssh = New-AzureLocalSshSession -Address $lab.LinuxAddress -Credential $linuxCredential
    $linuxTimeZone = Get-AzureLocalLinuxTimeZone -WindowsTimeZone $settings.TimeZone
    Invoke-LinuxCommand -Command "sudo timedatectl set-timezone '$linuxTimeZone'; sudo iptables -C OUTPUT -d 169.254.169.254 -j REJECT 2>/dev/null || sudo iptables -A OUTPUT -d 169.254.169.254 -j REJECT" | Out-Null

    $keyPath = 'C:\AzureLocal\Keys\id_ed25519'
    if (-not (Test-Path $keyPath)) {
        New-Item -ItemType Directory -Path (Split-Path $keyPath) -Force | Out-Null
        & ssh-keygen.exe -q -t ed25519 -N '""' -f $keyPath
        if ($LASTEXITCODE -ne 0) { throw "SSH key generation failed (exit $LASTEXITCODE)." }
        $acl = Get-Acl -LiteralPath $keyPath
        $acl.SetAccessRuleProtection($true, $false)
        foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
            $rule = New-Object Security.AccessControl.FileSystemAccessRule ([Security.Principal.SecurityIdentifier]::new($sid), 'FullControl', 'Allow')
            $acl.AddAccessRule($rule)
        }
        Set-Acl -LiteralPath $keyPath -AclObject $acl
    }
    $publicKey = (Get-Content "$keyPath.pub" -Raw).Trim()
    Invoke-LinuxCommand -Command "mkdir -p ~/.ssh; chmod 700 ~/.ssh; grep -qxF '$publicKey' ~/.ssh/authorized_keys 2>/dev/null || echo '$publicKey' >> ~/.ssh/authorized_keys; chmod 600 ~/.ssh/authorized_keys" | Out-Null
    $webPassword = [pscredential]::new('web', $password).GetNetworkCredential().Password
    Send-LinuxScript -LocalPath (Join-Path $PSScriptRoot Configure-Postgres.sh) -RemotePath /home/jumpstart/Configure-Postgres.sh
    $encodedWebPassword = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($webPassword))
    Invoke-LinuxCommand -Command "WEB_USER=arcboxweb WEB_DB=arcboxdemo WEB_PASSWORD=`"`$(printf %s '$encodedWebPassword' | base64 -d)`" ALLOW_CIDR='$($lab.Network)' bash /home/jumpstart/Configure-Postgres.sh" | Out-Null
    $vpnSecret = Get-AzKeyVaultSecret -VaultName $settings.KeyVaultName -Name vwanVpnSharedKey -AsPlainText
    $encodedVpnSecret = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($vpnSecret))
    Send-LinuxScript -LocalPath (Join-Path $PSScriptRoot Configure-VwanVpn.sh) -RemotePath /home/jumpstart/Configure-VwanVpn.sh
    Invoke-LinuxCommand -Command "umask 077; printf %s '$encodedVpnSecret' | base64 -d > /home/jumpstart/.azurelocal-vwan.psk; VPN_SHARED_KEY_FILE=/home/jumpstart/.azurelocal-vwan.psk VPN_SITE_PUBLIC_IP='$($settings.VpnSitePublicIp)' VPN_GATEWAY_PUBLIC_IP='$($settings.VpnGatewayPublicIp)' HYPERV_NETWORK_PREFIX='$($lab.Network)' AZURE_NETWORK_PREFIX='$($settings.AzureVnetAddressPrefix)' bash /home/jumpstart/Configure-VwanVpn.sh" | Out-Null

    $token = Get-AzureLocalArmToken
    Invoke-Command -Session $nodeSession -ArgumentList $lab, $credential, $settings, $token -ScriptBlock {
        param($Lab, $Credential, $Settings, $Token)
        $ErrorActionPreference = 'Stop'
        foreach ($name in @($Lab.Names.PrimarySql, $Lab.Names.SecondarySql)) {
            $session = New-PSSession -VMName $name -Credential $Credential
            try {
                foreach ($file in @('Initialize-ArcBoxSqlDemo.ps1', 'Configure-IIS.ps1')) {
                    Invoke-Command -Session $session -ScriptBlock { New-Item -ItemType Directory -Path C:\AzureLocal\Scripts -Force | Out-Null }
                    Copy-Item -LiteralPath "C:\AzureLocal\Scripts\$file" -ToSession $session -Destination C:\AzureLocal\Scripts
                }
                Invoke-Command -Session $session -ArgumentList $name, $Settings, $Token -ScriptBlock {
                    param($Name, $Settings, $Token)
                    $ErrorActionPreference = 'Stop'
                    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
                    $agent = 'C:\Program Files\AzureConnectedMachineAgent\azcmagent.exe'
                    if (-not (Test-Path $agent)) {
                        Invoke-WebRequest -UseBasicParsing -Uri https://aka.ms/AzureConnectedMachineAgent -OutFile C:\Windows\Temp\AzureConnectedMachineAgent.msi
                        $process = Start-Process msiexec.exe -ArgumentList '/i C:\Windows\Temp\AzureConnectedMachineAgent.msi /qn /norestart' -Wait -PassThru
                        if ($process.ExitCode -notin @(0, 3010)) { throw "Azure Arc agent installation failed: $($process.ExitCode)." }
                    }
                    $state = & $agent show --json | ConvertFrom-Json
                    if ($LASTEXITCODE -ne 0) { throw 'Cannot query the Windows Arc agent.' }
                    if ($state.status -ne 'Connected') {
                        & $agent connect --access-token $Token --tenant-id $Settings.TenantId --subscription-id $Settings.SubscriptionId --resource-group $Settings.ResourceGroup --location $Settings.AzureLocation --resource-name $Name
                        if ($LASTEXITCODE -ne 0) { throw "Windows Arc registration failed (exit $LASTEXITCODE)." }
                    }
                }
                if ($name -eq $Lab.Names.PrimarySql) {
                    Invoke-Command -Session $session -ArgumentList $Credential.Password, $Settings.TemplateBaseUrl -ScriptBlock {
                        param($Password, $ArtifactBaseUrl)
                        $ErrorActionPreference = 'Stop'
                        $webCredential = [pscredential]::new('arcboxweb', $Password)
                        & C:\AzureLocal\Scripts\Initialize-ArcBoxSqlDemo.ps1 -WebSqlCredential $webCredential
                        & C:\AzureLocal\Scripts\Configure-IIS.ps1 -SqlServerAddress localhost -SqlDatabase ArcBoxDemo -SqlUser arcboxweb -SqlPassword $webCredential.GetNetworkCredential().Password -ArtifactBaseUrl $ArtifactBaseUrl
                    }
                }
            } finally {
                Remove-PSSession $session
            }
        }
        & C:\AzureLocal\Scripts\Initialize-ArcBoxSqlAvailabilityGroup.ps1 -PrimaryVmName $Lab.Names.PrimarySql -SecondaryVmName $Lab.Names.SecondarySql -PrimaryIPAddress $Lab.PrimarySqlAddress -SecondaryIPAddress $Lab.SecondarySqlAddress -Credential $Credential
    }
    $linuxArcCommand = @"
set -e
if ! command -v azcmagent >/dev/null 2>&1; then
    curl --fail --silent --show-error --location https://gbl.his.arc.azure.com/azcmagent-linux -o /tmp/install-azure-arc.sh
    sudo bash /tmp/install-azure-arc.sh
fi
if ! sudo azcmagent show --json | grep -Eq '"status"[[:space:]]*:[[:space:]]*"Connected"'; then
    sudo azcmagent connect --access-token '$token' --tenant-id '$($settings.TenantId)' --subscription-id '$($settings.SubscriptionId)' --resource-group '$($settings.ResourceGroup)' --location '$($settings.AzureLocation)' --resource-name '$($lab.Names.Linux)'
fi
"@
    Invoke-LinuxCommand -Command ($linuxArcCommand -replace "`r`n", "`n") | Out-Null
    foreach ($name in @($lab.Names.PrimarySql, $lab.Names.SecondarySql)) {
        $path = "/subscriptions/$($settings.SubscriptionId)/resourceGroups/$($settings.ResourceGroup)/providers/Microsoft.HybridCompute/machines/$name/extensions/WindowsAgent.SqlServer?api-version=2024-07-10"
        $payload = @{
            location = $settings.AzureLocation
            properties = @{
                publisher = 'Microsoft.AzureData'; type = 'WindowsAgent.SqlServer'; typeHandlerVersion = '1.1'
                autoUpgradeMinorVersion = $true; enableAutomaticUpgrade = $true
                settings = @{ SqlManagement = @{ IsEnabled = $true } }
            }
        } | ConvertTo-Json -Depth 8
        $response = Invoke-AzRestMethod -Path $path -Method PUT -Payload $payload
        if ($response.StatusCode -notin @(200, 201, 202)) { throw "SQL Arc extension request failed: HTTP $($response.StatusCode)." }
        Wait-AzureLocalCondition -Description "SQL Arc extension on $name" -TimeoutSeconds 1800 -Condition {
            $extension = Invoke-AzRestMethod -Path $path -Method GET
            if ($extension.StatusCode -ne 200) { throw "SQL extension query failed: HTTP $($extension.StatusCode)." }
            $state = ($extension.Content | ConvertFrom-Json).properties.provisioningState
            if ($state -in @('Failed', 'Canceled')) { throw "SQL Arc extension failed on '$name'." }
            $state -eq 'Succeeded'
        }
    }

    $rootCert = Get-ChildItem Cert:\LocalMachine\My | Where-Object FriendlyName -eq AzureLocalLabRoot | Select-Object -First 1
    if (-not $rootCert) {
        $rootCert = New-SelfSignedCertificate -Subject 'CN=Azure Local Lab Root' -Type Custom -KeyUsage CertSign, CRLSign, DigitalSignature -TextExtension '2.5.29.19={critical}{text}ca=1&pathlength=1' -KeyLength 3072 -HashAlgorithm SHA256 -CertStoreLocation Cert:\LocalMachine\My -FriendlyName AzureLocalLabRoot -NotAfter (Get-Date).AddYears(5)
    }
    $rootPath = 'C:\AzureLocal\azurelocal-root.cer'
    Export-Certificate -Cert $rootCert -FilePath $rootPath -Force | Out-Null
    Import-Certificate -FilePath $rootPath -CertStoreLocation Cert:\LocalMachine\Root | Out-Null
    Copy-Item -LiteralPath $rootPath -ToSession $nodeSession -Destination C:\AzureLocal
    foreach ($name in @($lab.Names.PrimarySql, $lab.Names.SecondarySql, $lab.Names.Linux)) {
        $certificate = Get-ChildItem Cert:\LocalMachine\My | Where-Object FriendlyName -eq "Azure Local $name" | Select-Object -First 1
        if (-not $certificate) {
            $certificate = New-SelfSignedCertificate -DnsName $name, "$name.$($lab.Domain)" -Signer $rootCert -KeyExportPolicy Exportable -CertStoreLocation Cert:\LocalMachine\My -FriendlyName "Azure Local $name" -NotAfter (Get-Date).AddYears(1)
        }
        $pfxPath = "C:\AzureLocal\Keys\$name.pfx"
        Export-PfxCertificate -Cert $certificate -FilePath $pfxPath -Password $password -Force | Out-Null
        if ($name -ne $lab.Names.Linux) {
            Copy-Item -LiteralPath $pfxPath -ToSession $nodeSession -Destination C:\AzureLocal
            Invoke-Command -Session $nodeSession -ArgumentList $name, $credential, $lab -ScriptBlock {
                param($Name, $Credential, $Lab)
                $ErrorActionPreference = 'Stop'
                $session = New-PSSession -VMName $Name -Credential $Credential
                try {
                    Copy-Item -LiteralPath C:\AzureLocal\azurelocal-root.cer, "C:\AzureLocal\$Name.pfx" -ToSession $session -Destination C:\AzureLocal
                    Invoke-Command -Session $session -ArgumentList $Name, $Credential.Password, ($Name -eq $Lab.Names.PrimarySql), $Lab -ScriptBlock {
                        param($Name, $Password, $Primary, $Lab)
                        $ErrorActionPreference = 'Stop'
                        Import-Certificate -FilePath C:\AzureLocal\azurelocal-root.cer -CertStoreLocation Cert:\LocalMachine\Root | Out-Null
                        $certificate = Import-PfxCertificate -FilePath "C:\AzureLocal\$Name.pfx" -Password $Password -CertStoreLocation Cert:\LocalMachine\My
                        Enable-PSRemoting -SkipNetworkProfileCheck -Force
                        Get-ChildItem WSMan:\Localhost\Listener | Where-Object { $_.Keys -contains 'Transport=HTTPS' } | Remove-Item -Recurse -Force
                        New-Item WSMan:\Localhost\Listener -Transport HTTPS -Address '*' -CertificateThumbprint $certificate.Thumbprint -Force | Out-Null
                        if (-not (Get-NetFirewallRule -DisplayName 'Azure Local WinRM HTTPS' -ErrorAction SilentlyContinue)) {
                            New-NetFirewallRule -DisplayName 'Azure Local WinRM HTTPS' -Direction Inbound -Protocol TCP -LocalPort 5986 -RemoteAddress $Lab.Gateway -Action Allow | Out-Null
                        }
                        if ($Primary) {
                            Import-Module WebAdministration
                            if (-not (Get-WebBinding -Name ArcBoxApp -Protocol https)) { New-WebBinding -Name ArcBoxApp -Protocol https -Port 443 }
                            (Get-WebBinding -Name ArcBoxApp -Protocol https).AddSslCertificate($certificate.Thumbprint, 'My')
                            if (-not (Get-NetFirewallRule -DisplayName 'Azure Local application HTTPS' -ErrorAction SilentlyContinue)) {
                                New-NetFirewallRule -DisplayName 'Azure Local application HTTPS' -Direction Inbound -Protocol TCP -LocalPort 443 -RemoteAddress $Lab.Network -Action Allow | Out-Null
                            }
                        }
                        Remove-Item -LiteralPath "C:\AzureLocal\$Name.pfx" -Force
                    }
                } finally {
                    Remove-PSSession $session
                }
                Remove-Item -LiteralPath "C:\AzureLocal\$Name.pfx" -Force
            }
        } else {
            $pfx = [Convert]::ToBase64String([IO.File]::ReadAllBytes($pfxPath))
            $root = [Convert]::ToBase64String([IO.File]::ReadAllBytes($rootPath))
            $linuxTls = @"
set -e
umask 077
printf %s '$pfx' | base64 -d > /home/jumpstart/azurelocal.pfx
printf %s '$root' | base64 -d > /home/jumpstart/azurelocal-root.cer
LEGACY=''
if openssl version | grep -q 'OpenSSL 3'; then LEGACY=-legacy; fi
printf %s '$encodedWebPassword' | base64 -d | sudo openssl pkcs12 `$LEGACY -in /home/jumpstart/azurelocal.pfx -passin stdin -clcerts -nokeys -out /etc/ssl/certs/azurelocal.crt
printf %s '$encodedWebPassword' | base64 -d | sudo openssl pkcs12 `$LEGACY -in /home/jumpstart/azurelocal.pfx -passin stdin -nocerts -nodes -out /etc/ssl/private/azurelocal.key
sudo chmod 600 /etc/ssl/private/azurelocal.key
sudo openssl x509 -inform DER -in /home/jumpstart/azurelocal-root.cer -out /usr/local/share/ca-certificates/azurelocal-root.crt
sudo update-ca-certificates
sudo a2enmod ssl
sudo tee /etc/apache2/sites-available/azurelocal-tls.conf >/dev/null <<'APACHE'
<VirtualHost *:443>
    ServerName $($lab.Names.Linux)
    SSLEngine on
    SSLCertificateFile /etc/ssl/certs/azurelocal.crt
    SSLCertificateKeyFile /etc/ssl/private/azurelocal.key
    ProxyPreserveHost On
    RequestHeader set X-Forwarded-Proto "https"
    ProxyPass / http://127.0.0.1:8080/arcbox/
    ProxyPassReverse / http://127.0.0.1:8080/arcbox/
</VirtualHost>
APACHE
sudo a2ensite azurelocal-tls
sudo apache2ctl configtest
sudo systemctl restart apache2
rm /home/jumpstart/azurelocal.pfx /home/jumpstart/azurelocal-root.cer
"@
            Invoke-LinuxCommand -Command ($linuxTls -replace "`r`n", "`n") | Out-Null
        }
        Remove-Item -LiteralPath $pfxPath -Force
    }

    $applianceVhd = Join-Path $images AzureMigrateAppliance.vhd
    if (-not (Test-Path $applianceVhd)) {
        $zip = Join-Path $images AzureMigrateAppliance.zip
        Save-AzureLocalImage -Uri 'https://go.microsoft.com/fwlink/?linkid=2191848' -Path $zip
        $extractPath = Join-Path $images AzureMigrateAppliance
        Expand-Archive -LiteralPath $zip -DestinationPath $extractPath -Force
        $vhds = @(Get-ChildItem -LiteralPath $extractPath -Filter '*.vhd' -Recurse -File)
        if ($vhds.Count -ne 1) { throw "Expected one Azure Migrate appliance VHD; found $($vhds.Count)." }
        Move-Item -LiteralPath $vhds[0].FullName -Destination $applianceVhd
        Remove-Item -LiteralPath $zip -Force
    }
    New-AzureLocalWindowsVM -Name $lab.Names.Appliance -ParentVhd $applianceVhd -Path $lab.DataPath -SwitchName $lab.Switch -Password $password -Address $lab.ApplianceAddress -DnsAddress $lab.DomainControllerAddress -Gateway $lab.Gateway -MemoryBytes 16GB -ProcessorCount 8 -Generation 1 -TimeZone $settings.TimeZone
    if ((Get-VM -Name $lab.Names.Appliance).State -ne 'Running') { Start-VM -Name $lab.Names.Appliance | Out-Null }
    Wait-AzureLocalPowerShellDirect -VMName $lab.Names.Appliance -Credential $credential
    Wait-AzureLocalCondition -Description 'Azure Migrate appliance web service' -TimeoutSeconds 900 -Condition {
        Test-NetConnection -ComputerName $lab.ApplianceAddress -Port 44368 -InformationLevel Quiet -WarningAction SilentlyContinue
    }
    $desktop = [Environment]::GetFolderPath('CommonDesktopDirectory')
    if (-not (Get-Service DIAHostService -ErrorAction SilentlyContinue)) {
        $installer = Join-Path $desktop IntegrationRuntime_5.62.9520.4.msi
        Invoke-WebRequest -UseBasicParsing -Uri 'https://download.microsoft.com/download/e/4/7/e4771905-1079-445b-8bf9-8a1a075d8a10/IntegrationRuntime_5.62.9520.4.msi' -OutFile $installer
        $signature = Get-AuthenticodeSignature -FilePath $installer
        if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'Microsoft') {
            throw 'Microsoft Integration Runtime installer signature validation failed.'
        }
        $process = Start-Process msiexec.exe -ArgumentList "/i `"$installer`" /qn /norestart /L*v C:\AzureLocal\Logs\IntegrationRuntime-install.log" -Wait -PassThru
        if ($process.ExitCode -notin @(0, 3010)) { throw "Microsoft Integration Runtime installation failed (exit $($process.ExitCode))." }
        if (-not (Get-Service DIAHostService -ErrorAction SilentlyContinue)) { throw 'Microsoft Integration Runtime was not found after installation.' }
    }
    Invoke-WebRequest -UseBasicParsing -Uri 'https://aka.ms/downloaddra_cus' -OutFile (Join-Path $desktop MicrosoftAzureSiteRecoveryProvider.exe)
} finally {
    $password = $null
    $webPassword = $null
    $token = $null
    $vpnSecret = $null
    if ($ssh) { Remove-SSHSession -SSHSession $ssh | Out-Null }
    Remove-PSSession $nodeSession
}
