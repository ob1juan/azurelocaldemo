$artifactPath = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
Import-Module (Join-Path $artifactPath AzureLocalLab.psm1) -Force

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
        $parameters.enableStorageAutoIp | Should Be $false
        $parameters.witnessType | Should Be 'No Witness'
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
