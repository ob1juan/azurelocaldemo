$artifactPath = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
Import-Module (Join-Path $artifactPath AzureLocalLab.psm1) -Force

InModuleScope AzureLocalLab {
    function Mount-VHD { [CmdletBinding()] param([string]$Path, [switch]$Passthru) }

    Describe 'Azure Local offline servicing readiness' {
        BeforeEach {
            $script:mountCalls = 0
            Mock Start-Sleep {}
        }

        It 'retries a transient sharing violation from offline servicing' {
            Mock Mount-VHD {
                $script:mountCalls++
                if ($script:mountCalls -eq 1) { throw 'The file is in use (0x80070020).' }
                [pscustomobject]@{ Path = $Path; DiskNumber = 2 }
            }
            $mounted = Mount-AzureLocalVhd -Path 'C:\Test\OS.vhdx'
            $mounted.DiskNumber | Should Be 2
            $script:mountCalls | Should Be 2
        }

        It 'surfaces other mount errors without retrying' {
            Mock Mount-VHD { $script:mountCalls++; throw 'Access is denied (0x80070005).' }
            { Mount-AzureLocalVhd -Path 'C:\Test\OS.vhdx' } | Should Throw 'Access is denied'
            $script:mountCalls | Should Be 1
        }
    }

    Describe 'Azure Local image verification' {
        BeforeEach {
            $script:imagePath = Join-Path ([IO.Path]::GetTempPath()) "azurelocal-image-$([guid]::NewGuid()).vhdx"
            [IO.File]::WriteAllBytes($script:imagePath, [byte[]](1, 2, 3, 4, 5))
            $script:imageHash = (Get-FileHash -LiteralPath $script:imagePath -Algorithm SHA256).Hash
            Mock Invoke-WebRequest { [pscustomobject]@{ Content = $script:imageHash } }
        }
        AfterEach {
            if (Test-Path -LiteralPath $script:imagePath) { Remove-Item -LiteralPath $script:imagePath -Force }
        }

        It 'verifies the exact SHA256 and releases the image file' {
            Save-AzureLocalImage -Uri https://example.invalid/image -Path $script:imagePath -HashUri https://example.invalid/hash
            Remove-Item -LiteralPath $script:imagePath -Force
            Test-Path -LiteralPath $script:imagePath | Should Be $false
        }

        It 'rejects a damaged image and releases its file handle' {
            $script:imageHash = '0' * 64
            { Save-AzureLocalImage -Uri https://example.invalid/image -Path $script:imagePath -HashUri https://example.invalid/hash } | Should Throw 'SHA256 verification failed'
            Remove-Item -LiteralPath $script:imagePath -Force
            Test-Path -LiteralPath $script:imagePath | Should Be $false
        }
    }
}

Describe 'Azure Local server name constraints' {
    It 'keeps every Windows and Linux server below 15 characters at both prefix boundaries' {
        foreach ($prefix in @('A', 'AzureL7')) {
            $configuration = Get-AzureLocalLabConfiguration -NamingPrefix $prefix
            foreach ($name in $configuration.Names.PSObject.Properties.Value) {
                ($name.Length -lt 15) | Should Be $true
                ($name -match '^[A-Za-z][A-Za-z0-9-]+$') | Should Be $true
            }
        }
    }

    It 'rejects prefixes that produce invalid or overlong machine names' {
        foreach ($invalidNamingPrefix in @('AzureLoc', '1AzLocal', 'Az-Local', 'Az Local', 'Az&Lab')) {
            $rejected = $false
            try {
                Get-AzureLocalLabConfiguration -NamingPrefix $invalidNamingPrefix -ErrorAction Stop | Out-Null
            } catch [System.Management.Automation.ParameterBindingException] {
                $rejected = $true
            }
            $rejected | Should Be $true
        }
    }
}

Describe 'Azure Local initial VPN mappings' {
    It 'creates both mappings when the NAT has no existing static mappings' {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $artifactPath Initialize-AzureLocal.ps1), [ref]$tokens, [ref]$errors)
        $loop = $ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.ForEachStatementAst] -and
                $node.Variable.VariablePath.UserPath -eq 'port'
        }, $true)
        $created = New-Object 'System.Collections.Generic.List[object]'
        $lab = Get-AzureLocalLabConfiguration -NamingPrefix AzLocal
        function Get-NetNatStaticMapping {
            param([string]$NatName)
            if ($NatName) { throw 'No static mapping objects found with the specified NatName.' }
        }
        function Add-NetNatStaticMapping {
            param($NatName, $Protocol, $ExternalIPAddress, $ExternalPort, $InternalIPAddress, $InternalPort)
            $created.Add([pscustomobject]@{
                NatName = $NatName
                Protocol = $Protocol
                ExternalPort = $ExternalPort
                InternalIPAddress = $InternalIPAddress
                InternalPort = $InternalPort
            })
        }
        & ([scriptblock]::Create($loop.Extent.Text))
        $created.Count | Should Be 2
        foreach ($port in @(500, 4500)) {
            $mapping = @($created | Where-Object ExternalPort -eq $port)
            $mapping.Count | Should Be 1
            $mapping[0].Protocol | Should Be UDP
            $mapping[0].InternalIPAddress | Should Be $lab.LinuxAddress
            $mapping[0].InternalPort | Should Be $port
        }
    }
}

Describe 'Azure Local validation gateway reachability' {
    It 'allows gateway echo only from the lab interface and subnet without duplicate rules' {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $artifactPath Initialize-AzureLocal.ps1), [ref]$tokens, [ref]$errors)
        $statement = $ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.IfStatementAst] -and
                $node.Extent.Text -like "*-Name 'AzureLocalLab-Gateway-ICMPv4'*"
        }, $true)
        $rule = [scriptblock]::Create($statement.Extent.Text)
        $created = New-Object 'System.Collections.Generic.List[object]'
        $lab = Get-AzureLocalLabConfiguration -NamingPrefix AzLocal
        $adapter = [pscustomobject]@{ Name = 'vEthernet (AzureLocalLab)' }
        function Get-NetFirewallRule {
            [CmdletBinding()]
            param($Name)
            $created | Where-Object Name -eq $Name
        }
        function New-NetFirewallRule {
            param($Name, $DisplayName, $Direction, $Action, $Protocol, $IcmpType, $InterfaceAlias, $LocalAddress, $RemoteAddress)
            $created.Add([pscustomobject]@{
                Name = $Name; Direction = $Direction; Action = $Action; Protocol = $Protocol
                IcmpType = $IcmpType; InterfaceAlias = $InterfaceAlias
                LocalAddress = $LocalAddress; RemoteAddress = $RemoteAddress
            })
        }
        & $rule
        & $rule
        $created.Count | Should Be 1
        $created[0].Direction | Should Be Inbound
        $created[0].Action | Should Be Allow
        $created[0].Protocol | Should Be ICMPv4
        $created[0].IcmpType | Should Be 8
        $created[0].InterfaceAlias | Should Be $adapter.Name
        $created[0].LocalAddress | Should Be $lab.Gateway
        $created[0].RemoteAddress | Should Be $lab.Network
    }
}

Describe 'Azure Local first-boot readiness' {
    BeforeEach {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $artifactPath Initialize-AzureLocal.ps1), [ref]$tokens, [ref]$errors)
        $command = $ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.CommandAst] -and
                $node.GetCommandName() -eq 'Wait-AzureLocalCondition' -and
                $node.Extent.Text -like "*'Azure Local image bootstrap modules'*"
        }, $true)
        $condition = $command.CommandElements |
            Where-Object { $_ -is [System.Management.Automation.Language.ScriptBlockExpressionAst] }
        $script:bootstrapCondition = $condition.ScriptBlock.GetScriptBlock()
        $lab = Get-AzureLocalLabConfiguration -NamingPrefix AzLocal
        $nodeCredential = [pscredential]::new('Administrator', (ConvertTo-SecureString 'Test-only1!' -AsPlainText -Force))
    }

    It 'waits through the image first-boot restart' {
        Mock Invoke-Command {
            throw [System.Management.Automation.Remoting.PSRemotingTransportException]::new('The node restarted.')
        }
        (& $script:bootstrapCondition) | Should Be $false
    }

    It 'continues when the Arc initialization command is available' {
        Mock Invoke-Command { $true }
        (& $script:bootstrapCondition) | Should Be $true
    }

    It 'does not hide non-transport initialization failures' {
        Mock Invoke-Command { throw [UnauthorizedAccessException]::new('Access denied.') }
        { & $script:bootstrapCondition } | Should Throw 'Access denied'
    }
}

Describe 'Azure Local node access after domain join' {
    It 'continues with the domain deployment user when local node logon is no longer accepted' {
        $lab = Get-AzureLocalLabConfiguration -NamingPrefix AzLocal
        $password = ConvertTo-SecureString 'Test-only1!' -AsPlainText -Force
        $local = [pscredential]::new('Administrator', $password)
        $domain = New-AzureLocalNodeCredential -Configuration $lab -Password $password
        Mock Invoke-Command -ModuleName AzureLocalLab {
            if ($Credential.UserName -eq 'AZURELOCAL\azl-lcm') { return 'AZLOCAL-NODE' }
            throw 'The credential is invalid.'
        }
        $connected = Wait-AzureLocalPowerShellDirect -VMName $lab.Names.Node -Credential $local -FallbackCredential $domain -TimeoutSeconds 1 -PassThru
        $connected.UserName | Should Be 'AZURELOCAL\azl-lcm'
        Assert-MockCalled Invoke-Command -ModuleName AzureLocalLab -Times 2 -Exactly
    }
}

Describe 'Azure Local Arc node discovery' {
    BeforeEach {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $artifactPath Initialize-AzureLocal.ps1), [ref]$tokens, [ref]$errors)
        $assignment = $ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                $node.Left.Extent.Text -eq '$nodeResources'
        }, $true)
        $script:arcNodeDiscovery = [scriptblock]::Create($assignment.Extent.Text)
        $settings = [pscustomobject]@{ ResourceGroup = 'AzureLocal' }
        $lab = Get-AzureLocalLabConfiguration -NamingPrefix AzLocal
    }

    It 'allows registration when the node does not exist yet' {
        function Get-AzResource {
            param($ResourceGroupName, $ResourceType, $Name)
            if ($Name) { throw 'ResourceNotFound' }
        }
        . $script:arcNodeDiscovery
        $nodeResources.Count | Should Be 0
    }

    It 'does not mistake another Arc machine for the cluster node' {
        function Get-AzResource {
            param($ResourceGroupName, $ResourceType, $Name)
            [pscustomobject]@{ Name = 'AnotherServer' }
            [pscustomobject]@{ Name = 'AzLocal-node' }
        }
        . $script:arcNodeDiscovery
        $nodeResources.Count | Should Be 1
        $nodeResources[0].Name | Should Be 'AzLocal-node'
    }
}

Describe 'Single-node Azure Local deployment contract' {
    It 'generates one node, one teamed management-compute intent, and no storage network or witness' {
        $configuration = Get-AzureLocalLabConfiguration -NamingPrefix AzureL7
        $password = ConvertTo-SecureString 'Test-only-not-a-real-password1!' -AsPlainText -Force
        $parameters = Get-AzureLocalClusterParameters -Configuration $configuration -SubscriptionId test-subscription -ResourceGroup AzureLocal -Region eastus -TenantId test-tenant -HciResourceProviderObjectId test-provider -Password $password -UniqueSuffix abc123
        $parameters.physicalNodesSettings.Count | Should Be 1
        $parameters.physicalNodesSettings[0].name | Should Be $configuration.Names.Node
        $parameters.arcNodeResourceIds.Count | Should Be 1
        $parameters.arcNodeResourceIds[0] | Should Match "/Microsoft.HybridCompute/machines/$($configuration.Names.Node)$"
        $parameters.networkingType | Should Be singleServerDeployment
        $parameters.intentList.Count | Should Be 1
        ($parameters.intentList[0].trafficType -join ',') | Should Be 'Management,Compute'
        ($parameters.intentList[0].adapter -join ',') | Should Be 'Port1,Port2'
        $parameters.storageNetworkList.Count | Should Be 0
        $parameters.enableStorageAutoIp | Should Be $true
        $parameters.witnessType | Should Be 'No Witness'
        $parameters.clusterWitnessStorageAccountName | Should Match '^[a-z0-9]{3,24}$'
        ($parameters.namingPrefix.Length -le 8) | Should Be $true
        ($parameters.localAdminPassword -is [securestring]) | Should Be $true
        ($parameters.AzureStackLCMAdminPasssword -is [securestring]) | Should Be $true
    }
}

Describe 'Azure Local end-to-end completion gate' {
    BeforeEach {
        $script:checks = @(
            'ClusterDeploymentSucceeded', 'ClusterConnected', 'NodeUp', 'StorageHealthy',
            'ResourceBridgeRunning', 'WorkloadsOnAzureLocal', 'ServerNamesValid',
            'SqlAvailabilityGroupHealthy', 'WindowsApplicationHealthy', 'LinuxApplicationHealthy',
            'WindowsArcConnected', 'LinuxArcConnected', 'SqlArcExtensionHealthy', 'VpnConnected', 'ManagementToolsReady'
        )
        $script:health = [pscustomobject]@{}
        foreach ($check in $checks) { $health | Add-Member -NotePropertyName $check -NotePropertyValue $true }
    }

    It 'accepts a fully verified deployment' {
        Test-AzureLocalCompletion -Health $health | Should Be $true
    }

    It 'rejects any failed, missing, or textual success check' {
        foreach ($check in $checks) {
            $health.$check = $false
            Test-AzureLocalCompletion -Health $health | Should Be $false
            $health.$check = 'true'
            Test-AzureLocalCompletion -Health $health | Should Be $false
            $health.PSObject.Properties.Remove($check)
            Test-AzureLocalCompletion -Health $health | Should Be $false
            $health | Add-Member -NotePropertyName $check -NotePropertyValue $true
        }
    }

    It 'does not treat an ARM-only deployment as a completed lab' {
        $partial = [pscustomobject]@{ ClusterDeploymentSucceeded = $true; ClusterConnected = $true }
        Test-AzureLocalCompletion -Health $partial | Should Be $false
    }
}

InModuleScope AzureLocalLab {
    function Invoke-AzRestMethod { [CmdletBinding()] param([string]$Path, [string]$Method) }

    Describe 'Azure Local control plane readiness' {
        BeforeEach {
            $script:resourceGroup = '/subscriptions/test-subscription/resourceGroups/AzureLocal'
            $script:bridgeId = "$script:resourceGroup/providers/Microsoft.ResourceConnector/appliances/AzLocal-cl-arcbridge"
            $script:cluster = @{ provisioningState = 'Succeeded'; status = 'ConnectedRecently'; connectivityStatus = 'Connected' }
            $script:location = @{ provisioningState = 'Succeeded'; hostResourceId = $script:bridgeId }
            $script:bridge = @{ provisioningState = 'Succeeded'; status = 'Running' }
            $lab = Get-AzureLocalLabConfiguration -NamingPrefix AzLocal
            Mock Invoke-AzRestMethod {
                $resource = switch -Wildcard ($Path) {
                    '*/clusters/AzLocal-cl?api-version=*' { $script:cluster }
                    '*/customLocations/azlocal-cl-location?api-version=*' { $script:location }
                    '*/appliances/AzLocal-cl-arcbridge?api-version=*' { $script:bridge }
                    default { throw "Unexpected resource query: $Path" }
                }
                if ($null -eq $resource) { return [pscustomobject]@{ StatusCode = 404 } }
                [pscustomobject]@{ StatusCode = 200; Content = @{ properties = $resource } | ConvertTo-Json }
            }
        }

        It 'accepts the connected cluster and its custom location bridge independently of agent status' {
            $health = Get-AzureLocalControlPlaneHealth -ResourceGroupId $script:resourceGroup -Configuration $lab
            $health.ClusterConnected | Should Be $true
            $health.ResourceBridgeRunning | Should Be $true
        }

        It 'rejects partial connectivity or an offline bridge' {
            $script:cluster.connectivityStatus = 'PartiallyConnected'
            $script:bridge.status = 'Offline'
            $health = Get-AzureLocalControlPlaneHealth -ResourceGroupId $script:resourceGroup -Configuration $lab
            $health.ClusterConnected | Should Be $false
            $health.ResourceBridgeRunning | Should Be $false
        }

        It 'does not confuse an absent or unrelated custom location with a ready bridge' {
            $script:location.hostResourceId = '/subscriptions/other/resourceGroups/Other/providers/Microsoft.ResourceConnector/appliances/wrong'
            (Get-AzureLocalControlPlaneHealth -ResourceGroupId $script:resourceGroup -Configuration $lab).ResourceBridgeRunning | Should Be $false
            $script:location = $null
            (Get-AzureLocalControlPlaneHealth -ResourceGroupId $script:resourceGroup -Configuration $lab).ResourceBridgeRunning | Should Be $false
        }

        It 'surfaces authorization failures rather than waiting for readiness' {
            Mock Invoke-AzRestMethod { [pscustomobject]@{ StatusCode = 403 } }
            { Get-AzureLocalControlPlaneHealth -ResourceGroupId $script:resourceGroup -Configuration $lab } | Should Throw 'HTTP 403'
        }
    }
}
