$scriptPath = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'Initialize-ArcBoxSqlAvailabilityGroup.ps1'
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors) { throw ($parseErrors -join "`n") }
$healthFunction = $ast.Find({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Test-ArcBoxAgReplicaState'
}, $true)
. ([scriptblock]::Create($healthFunction.Extent.Text))
$waitFunction = $ast.Find({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Wait-ArcBoxAgSynchronization'
}, $true)
. ([scriptblock]::Create($waitFunction.Extent.Text))
function Invoke-ArcBoxAgSql { param($Session, $Query) throw 'Unexpected SQL call in unit test.' }

Describe 'SQL availability-group completion gate' {
    BeforeEach {
        $script:rows = @(
            foreach ($database in @('ArcBoxDemo', 'AdventureWorksLT2022')) {
                [pscustomobject]@{
                    database_name = $database
                    role_desc = 'SECONDARY'
                    operational_state_desc = 'ONLINE'
                    connected_state_desc = 'CONNECTED'
                    database_state_desc = 'ONLINE'
                    synchronization_state_desc = 'SYNCHRONIZED'
                    synchronization_health_desc = 'HEALTHY'
                    is_suspended = 0
                }

            }
        )
        $script:databases = @('ArcBoxDemo', 'AdventureWorksLT2022')
    }

    It 'accepts only a healthy, online, synchronized secondary for both databases' {
        Test-ArcBoxAgReplicaState -Rows $rows -Databases $databases -Role SECONDARY | Should Be $true
    }

    It 'rejects a database still seeding or catching up' {
        $rows[1].synchronization_state_desc = 'SYNCHRONIZING'
        Test-ArcBoxAgReplicaState -Rows $rows -Databases $databases -Role SECONDARY | Should Be $false
    }

    It 'rejects an unavailable or unhealthy replica even when a database says synchronized' {
        foreach ($property in @('operational_state_desc', 'connected_state_desc', 'database_state_desc', 'synchronization_health_desc')) {
            $saved = $rows[0].$property
            $rows[0].$property = 'UNHEALTHY'
            Test-ArcBoxAgReplicaState -Rows $rows -Databases $databases -Role SECONDARY | Should Be $false
            $rows[0].$property = $saved
        }
    }

    It 'rejects suspended data movement' {
        $rows[0].is_suspended = 1
        Test-ArcBoxAgReplicaState -Rows $rows -Databases $databases -Role SECONDARY | Should Be $false
    }

    It 'rejects missing databases and duplicate rows' {
        Test-ArcBoxAgReplicaState -Rows @($rows[0]) -Databases $databases -Role SECONDARY | Should Be $false
        Test-ArcBoxAgReplicaState -Rows @($rows[0], $rows[0]) -Databases $databases -Role SECONDARY | Should Be $false
    }

    It 'rejects unexpected replica roles rather than forcing failback' {
        Test-ArcBoxAgReplicaState -Rows $rows -Databases $databases -Role PRIMARY | Should Be $false
    }

    It 'does not declare success when synchronized databases contain an old probe transaction' {
        Mock Test-ArcBoxAgReplicaState { $true }
        Mock Invoke-ArcBoxAgSql { [pscustomobject]@{ Token = 'old-transaction' } }
        Mock Start-Sleep {}
        { Wait-ArcBoxAgSynchronization -Databases $databases -ProbeTokens @{ ArcBoxDemo = 'new-transaction'; AdventureWorksLT2022 = 'new-transaction' } -TimeoutSeconds 0 } |
            Should Throw 'matching probe transactions'
    }

    It 'completes only after both databases expose the expected probe transaction' {
        Mock Test-ArcBoxAgReplicaState { $true }
        Mock Invoke-ArcBoxAgSql { [pscustomobject]@{ Token = 'new-transaction' } }
        Mock Start-Sleep {}
        Wait-ArcBoxAgSynchronization -Databases $databases -ProbeTokens @{ ArcBoxDemo = 'new-transaction'; AdventureWorksLT2022 = 'new-transaction' } -TimeoutSeconds 0
        Assert-MockCalled Invoke-ArcBoxAgSql -Times 4 -Exactly -Scope It
        Assert-MockCalled Start-Sleep -Times 0 -Exactly -Scope It
    }
}

Describe 'SQL private-network gateway reservation' {
    It 'creates a persistent Azure route without the unsupported PersistentStore creation parameter' {
        $orchestratorPath = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'ArcServersLogonScript.ps1'
        $tokens = $null
        $errors = $null
        $orchestrator = [System.Management.Automation.Language.Parser]::ParseFile($orchestratorPath, [ref]$tokens, [ref]$errors)
        if ($errors) { throw ($errors -join "`n") }
        $routeCommand = $orchestrator.Find({
            param($node)
            $node -is [System.Management.Automation.Language.CommandAst] -and
                $node.GetCommandName() -eq 'Invoke-Command' -and
                $node.Extent.Text.Contains('No active network adapter was found for the Azure vWAN route.')
        }, $true)
        $routeBody = $routeCommand.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.ScriptBlockExpressionAst] } | Select-Object -First 1
        function Get-NetAdapter { [pscustomobject]@{ Status = 'Up'; ifIndex = 12 } }
        function Get-NetRoute { [CmdletBinding()]param($DestinationPrefix) }
        function Remove-NetRoute { [CmdletBinding(SupportsShouldProcess = $true)]param([Parameter(ValueFromPipeline = $true)]$InputObject) process {} }
        function New-NetRoute {
            [CmdletBinding()]param($DestinationPrefix, $InterfaceIndex, $NextHop, $RouteMetric, $PolicyStore)
            if ($PolicyStore -eq 'PersistentStore') { throw 'Invalid parameter PolicyStore PersistentStore' }
            $script:createdRoute = [pscustomobject]@{ DestinationPrefix = $DestinationPrefix; NextHop = $NextHop; InterfaceIndex = $InterfaceIndex; PolicyStore = $PolicyStore }
        }
        $script:createdRoute = $null
        & $routeBody.ScriptBlock.GetScriptBlock() -DestinationPrefix '10.16.0.0/16' -NextHop '10.10.1.102'
        $createdRoute.DestinationPrefix | Should Be '10.16.0.0/16'
        $createdRoute.NextHop | Should Be '10.10.1.102'
        $createdRoute.InterfaceIndex | Should Be 12
        ([string]::IsNullOrEmpty($createdRoute.PolicyStore)) | Should Be $true
    }

    It 'matches the Windows DHCP lease client ID for both Ubuntu provisioning and VPN recovery' {
        $orchestratorPath = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'ArcServersLogonScript.ps1'
        $tokens = $null
        $errors = $null
        $orchestrator = [System.Management.Automation.Language.Parser]::ParseFile($orchestratorPath, [ref]$tokens, [ref]$errors)
        if ($errors) { throw ($errors -join "`n") }
        $converter = $orchestrator.Find({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'ConvertTo-ArcBoxDhcpClientId'
        }, $true)
        . ([scriptblock]::Create($converter.Extent.Text))
        function Set-ArcBoxDhcpReservation {
            param($Name, $IPAddress, $MacAddress, $CurrentIPAddress, [switch]$IncludeHardwareTypePrefix)
            ConvertTo-ArcBoxDhcpClientId -MacAddress $MacAddress -IncludeHardwareTypePrefix:$IncludeHardwareTypePrefix
        }
        $ubuntuVmName = 'Test-pgsql'
        $ubuntuVpnGatewayIp = '10.10.1.102'
        $ubuntuVmMacAddressRaw = '00155D123456'
        $ubuntuVmIp = '10.10.1.104'
        $calls = $orchestrator.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.CommandAst] -and
                $node.GetCommandName() -eq 'Set-ArcBoxDhcpReservation' -and
                $node.Extent.Text.Contains('$ubuntuVmMacAddressRaw')
        }, $true)
        ($calls.Count -gt 0) | Should Be $true
        foreach ($call in $calls) {
            $clientId = . ([scriptblock]::Create($call.Extent.Text))
            $clientId | Should Be '00-15-5D-12-34-56'
        }
    }
}
