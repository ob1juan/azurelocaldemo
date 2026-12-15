#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateSet('Node', 'Windows', 'SQL', 'SQL2', 'Linux', 'PostgreSQL')]
    [string]$Target,
    [Parameter(Position = 1)][string]$Command
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot AzureLocalLab.psm1) -Force
$settings = Get-Content C:\AzureLocal\Configuration.json -Raw | ConvertFrom-Json
$lab = Get-AzureLocalLabConfiguration -NamingPrefix $settings.NamingPrefix
if ($Target -in @('Linux', 'PostgreSQL')) {
    $arguments = @('-i', 'C:\AzureLocal\Keys\id_ed25519', '-o', 'IdentitiesOnly=yes', '-o', 'StrictHostKeyChecking=accept-new', "jumpstart@$($lab.LinuxAddress)")
    if ($Command) { $arguments += $Command }
    & ssh.exe @arguments
    if ($LASTEXITCODE -ne 0) { throw "SSH exited with code $LASTEXITCODE." }
    return
}
Import-Module Az.Accounts -RequiredVersion 5.5.5
Import-Module Az.KeyVault -RequiredVersion 6.4.1
Connect-AzAccount -Identity -Tenant $settings.TenantId -Subscription $settings.SubscriptionId | Out-Null
$password = (Get-AzKeyVaultSecret -VaultName $settings.KeyVaultName -Name windowsAdminPassword).SecretValue
$credential = [pscredential]::new('Administrator', $password)
$nodeCredential = New-AzureLocalNodeCredential -Configuration $lab -Password $password
if ($Target -eq 'Node') {
    if ($Command) {
        Invoke-Command -VMName $lab.Names.Node -Credential $nodeCredential -ScriptBlock ([scriptblock]::Create($Command))
    } else {
        Enter-PSSession -VMName $lab.Names.Node -Credential $nodeCredential
    }
    return
}
$name = if ($Target -eq 'SQL2') { $lab.Names.SecondarySql } else { $lab.Names.PrimarySql }
if ($Command) {
    Invoke-Command -VMName $lab.Names.Node -Credential $nodeCredential -ArgumentList $name, $credential, $Command -ScriptBlock {
        param($Name, $Credential, $Command)
        Invoke-Command -VMName $Name -Credential $Credential -ScriptBlock ([scriptblock]::Create($Command)) -ErrorAction Stop
    }
} else {
    Enter-PSSession -ComputerName $name -UseSSL -Credential $credential
}
