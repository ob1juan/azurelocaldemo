#Requires -Version 5.1

<#
.SYNOPSIS
Deploys the Azure Sessions migration demo from the command line.

.DESCRIPTION
Checks and activates PIM Owner access, creates or updates the resource group and policy exemptions,
then validates or deploys azurelocal/azure/ARM/azuredeploy.json. By default, the script deploys
the template from the repository's main branch.

.PARAMETER Subscription
Subscription name or ID. The active Azure CLI subscription is used when omitted.

.PARAMETER ResourceGroupName
Resource group to prepare and use for the deployment.

.PARAMETER Location
Azure region for the resource group and migration demo resources.

.PARAMETER ValidateOnly
Prepare the resource group, then validate the ARM template without deploying its resources.

.PARAMETER NoWait
Start the deployment without waiting for ARM to complete.

.PARAMETER TemplateUri
URI of the ARM template. Template parameters GitHubAccount, GitHubRepo, GitHubBranch, and
GitHubRepoPath separately control where VM bootstrap artifacts are downloaded from.

.PARAMETER SetPolicyExemptions
Create applicable policy exemptions while preparing the resource group.

.PARAMETER SetResourceGroupTags
Apply the resource group tags used by the migration demo.

.NOTES
Boolean options follow ARM defaults. Set a boolean to false with PowerShell's colon syntax, for
example: -DeployBastion:$false -UseAzureSqlFreeLimit:$false.

.EXAMPLE
./Deploy-MigrationDemo.ps1 -Subscription '<subscription-id>' -ResourceGroupName MigrationDemo

.EXAMPLE
./Deploy-MigrationDemo.ps1 -Subscription '<subscription-id>' `
    -NamingPrefix Demo01 -MigrateProjectName Migration-Demo01 `
    -BastionSku Standard -SqlServerEdition Developer -AutoShutdownTime 2000

.EXAMPLE
./Deploy-MigrationDemo.ps1 -Subscription '<subscription-id>' -ValidateOnly `
    -DeployBastion:$false -UseAzureSqlFreeLimit:$false
#>
[CmdletBinding()]
param(
    [string] $Subscription,

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string] $ResourceGroupName = 'MigrationDemo',

    [ValidateNotNullOrEmpty()]
    [string] $Location = 'centralus',

    [string] $DeploymentName,

    [ValidateNotNullOrEmpty()]
    [string] $TemplateUri = 'https://raw.githubusercontent.com/ob1juan/azurelocaldemo/main/azurelocal/azure/ARM/azuredeploy.json',

    [string] $PimJustification = 'Activate Owner to deploy the migration demo',

    [bool] $SetPolicyExemptions = $true,

    [bool] $SetResourceGroupTags = $true,

    [switch] $ValidateOnly,

    [switch] $NoWait,

    [string] $TenantId,

    [ValidateRange(12, 128)]
    [int] $PasswordLength = 16,

    [ValidateNotNullOrEmpty()]
    [string] $ManagedDatabaseAdminUsername = 'arcboxadmin',

    [bool] $UseAzureSqlFreeLimit = $true,

    [ValidateNotNullOrEmpty()]
    [string] $WindowsAdminUsername = 'AZAdmin',

    [bool] $VmAutologon = $true,

    [ValidateRange(1, 65535)]
    [int] $RdpPort = 3389,

    [ValidateSet('Developer', 'Standard', 'Enterprise')]
    [string] $SqlServerEdition = 'Developer',

    [ValidateNotNullOrEmpty()]
    [string] $GitHubAccount = 'ob1juan',

    [ValidateNotNullOrEmpty()]
    [string] $GitHubRepo = 'azurelocaldemo',

    [ValidateNotNullOrEmpty()]
    [string] $GitHubRepoPath = 'azurelocal/',

    [ValidateNotNullOrEmpty()]
    [string] $GitHubBranch = 'main',

    [bool] $DeployBastion = $true,

    [ValidateSet('Basic', 'Standard', 'Developer')]
    [string] $BastionSku = 'Basic',

    [string] $Guid,

    [bool] $DebugEnabled = $false,

    [string] $NatGatewayName,

    [ValidateLength(1, 7)]
    [string] $NamingPrefix = 'MigDem',

    [ValidateLength(3, 24)]
    [ValidatePattern('^[A-Za-z0-9-]+$')]
    [string] $MigrateProjectName = 'Migration-Test',

    [bool] $AutoShutdownEnabled = $true,

    [ValidatePattern('^([01][0-9]|2[0-3])[0-5][0-9]$')]
    [string] $AutoShutdownTime = '1800',

    [ValidateSet(
        'UTC',
        'Hawaiian Standard Time',
        'Alaskan Standard Time',
        'Pacific Standard Time',
        'Mountain Standard Time',
        'Central Standard Time',
        'Eastern Standard Time',
        'Atlantic Standard Time',
        'E. South America Standard Time',
        'Argentina Standard Time',
        'Greenwich Standard Time',
        'GMT Standard Time',
        'W. Europe Standard Time',
        'Central Europe Standard Time',
        'Romance Standard Time',
        'South Africa Standard Time',
        'E. Africa Standard Time',
        'Arabian Standard Time',
        'Russian Standard Time',
        'India Standard Time',
        'China Standard Time',
        'Singapore Standard Time',
        'Tokyo Standard Time',
        'AUS Eastern Standard Time',
        'New Zealand Standard Time'
    )]
    [string] $AutoShutdownTimezone = 'Central Standard Time',

    [string] $AutoShutdownEmailRecipient = '',

    [bool] $EnableAzureSpotPricing = $false,

    [ValidateSet('1', '2', '3')]
    [string] $Zones = '1',

    [ValidateNotNullOrEmpty()]
    [string] $VirtualHubAddressPrefix = '10.20.0.0/23'
)

$ErrorActionPreference = 'Stop'

function Get-AzCliExecutable {
    if ($env:OS -eq 'Windows_NT') {
        $azPowerShellCommand = Get-Command azps.ps1 -ErrorAction SilentlyContinue
        if ($azPowerShellCommand) {
            return $azPowerShellCommand.Source
        }
    }

    return (Get-Command az -ErrorAction Stop).Source
}

function Invoke-AzJson {
    param([Parameter(Mandatory = $true)] [string[]] $Arguments)

    $azCommand = Get-AzCliExecutable
    $output = @(& $azCommand @Arguments --only-show-errors --output json 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw "Azure CLI command failed: az $($Arguments -join ' ')`n$($output -join [Environment]::NewLine)"
    }
    if ([string]::IsNullOrWhiteSpace(($output -join ''))) {
        return $null
    }

    return $output | ConvertFrom-Json
}

function Invoke-AzCommand {
    param([Parameter(Mandatory = $true)] [string[]] $Arguments)

    $azCommand = Get-AzCliExecutable
    $output = @(& $azCommand @Arguments --only-show-errors --output none 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw "Azure CLI command failed: az $($Arguments -join ' ')`n$($output -join [Environment]::NewLine)"
    }
}

Import-Module (Join-Path $PSScriptRoot 'PimOwnerPreflight.psm1') -ErrorAction Stop

function Add-TemplateParameter {
    param(
        [Parameter(Mandatory = $true)] [System.Collections.IDictionary] $Parameters,
        [Parameter(Mandatory = $true)] [string] $Name,
        [AllowNull()] $Value
    )

    $Parameters[$Name] = @{ value = $Value }
}

function Get-ResourceGroupExistsForDeploymentError {
    param(
        [Parameter(Mandatory = $true)] [string] $ResourceGroup,
        [Parameter(Mandatory = $true)] [string] $SubscriptionId
    )

    try {
        return [bool](Invoke-AzJson -Arguments @(
            'group', 'exists',
            '--name', $ResourceGroup,
            '--subscription', $SubscriptionId
        ))
    }
    catch {
        throw "Deployment was canceled, and the script could not determine whether resource group '$ResourceGroup' still exists: $($_.Exception.Message)"
    }
}

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw 'Azure CLI is required but was not found in PATH.'
}

if ($GitHubRepoPath.StartsWith('/')) {
    throw 'GitHubRepoPath must not start with a slash.'
}
if (-not $GitHubRepoPath.EndsWith('/')) {
    $GitHubRepoPath = "$GitHubRepoPath/"
}

if ([string]::IsNullOrWhiteSpace($DeploymentName)) {
    $DeploymentName = "MigrationDemo-$([DateTimeOffset]::UtcNow.ToString('yyyyMMddHHmmss'))"
}
if ($DeploymentName.Length -gt 64) {
    throw 'DeploymentName cannot exceed 64 characters.'
}

$resourceGroupScript = Join-Path $PSScriptRoot 'create-resourcegroup.ps1'
if (-not (Test-Path -LiteralPath $resourceGroupScript)) {
    throw "Required script not found: $resourceGroupScript"
}

if (-not [string]::IsNullOrWhiteSpace($Subscription)) {
    Write-Host "Setting active subscription to '$Subscription'."
    Invoke-AzCommand -Arguments @('account', 'set', '--subscription', $Subscription)
}

$account = Invoke-AzJson -Arguments @(
    'account', 'show',
    '--query', '{id:id,name:name,tenantId:tenantId,user:user}'
)
Write-Host "Checking PIM Owner access for subscription '$($account.name)' before deployment."
Assert-PimSubscriptionOwner -Account $account -Justification $PimJustification

Write-Host "PIM Owner access is ready. Preparing resource group '$ResourceGroupName' before deployment."
& $resourceGroupScript `
    -ResourceGroupName $ResourceGroupName `
    -Subscription $Subscription `
    -Location $Location `
    -PimJustification $PimJustification `
    -SetPolicyExemptions:$SetPolicyExemptions `
    -SetTags:$SetResourceGroupTags

if ([string]::IsNullOrWhiteSpace($TenantId)) {
    $TenantId = $account.tenantId
}

$templateParameters = [ordered]@{}
Add-TemplateParameter -Parameters $templateParameters -Name 'tenantId' -Value $TenantId
Add-TemplateParameter -Parameters $templateParameters -Name 'passwordLength' -Value $PasswordLength
Add-TemplateParameter -Parameters $templateParameters -Name 'managedDatabaseAdminUsername' -Value $ManagedDatabaseAdminUsername
Add-TemplateParameter -Parameters $templateParameters -Name 'useAzureSqlFreeLimit' -Value $UseAzureSqlFreeLimit
Add-TemplateParameter -Parameters $templateParameters -Name 'windowsAdminUsername' -Value $WindowsAdminUsername
Add-TemplateParameter -Parameters $templateParameters -Name 'vmAutologon' -Value $VmAutologon
Add-TemplateParameter -Parameters $templateParameters -Name 'rdpPort' -Value $RdpPort.ToString()
Add-TemplateParameter -Parameters $templateParameters -Name 'sqlServerEdition' -Value $SqlServerEdition
Add-TemplateParameter -Parameters $templateParameters -Name 'githubAccount' -Value $GitHubAccount
Add-TemplateParameter -Parameters $templateParameters -Name 'githubRepo' -Value $GitHubRepo
Add-TemplateParameter -Parameters $templateParameters -Name 'githubRepoPath' -Value $GitHubRepoPath
Add-TemplateParameter -Parameters $templateParameters -Name 'githubBranch' -Value $GitHubBranch
Add-TemplateParameter -Parameters $templateParameters -Name 'deployBastion' -Value $DeployBastion
Add-TemplateParameter -Parameters $templateParameters -Name 'bastionSku' -Value $BastionSku
Add-TemplateParameter -Parameters $templateParameters -Name 'location' -Value $Location
Add-TemplateParameter -Parameters $templateParameters -Name 'debugEnabled' -Value $DebugEnabled
Add-TemplateParameter -Parameters $templateParameters -Name 'namingPrefix' -Value $NamingPrefix
Add-TemplateParameter -Parameters $templateParameters -Name 'migrateProjectName' -Value $MigrateProjectName
Add-TemplateParameter -Parameters $templateParameters -Name 'autoShutdownEnabled' -Value $AutoShutdownEnabled
Add-TemplateParameter -Parameters $templateParameters -Name 'autoShutdownTime' -Value $AutoShutdownTime
Add-TemplateParameter -Parameters $templateParameters -Name 'autoShutdownTimezone' -Value $AutoShutdownTimezone
Add-TemplateParameter -Parameters $templateParameters -Name 'autoShutdownEmailRecipient' -Value $AutoShutdownEmailRecipient
Add-TemplateParameter -Parameters $templateParameters -Name 'enableAzureSpotPricing' -Value $EnableAzureSpotPricing
Add-TemplateParameter -Parameters $templateParameters -Name 'zones' -Value $Zones
Add-TemplateParameter -Parameters $templateParameters -Name 'virtualHubAddressPrefix' -Value $VirtualHubAddressPrefix

if (-not [string]::IsNullOrWhiteSpace($Guid)) {
    Add-TemplateParameter -Parameters $templateParameters -Name 'guid' -Value $Guid
}
if (-not [string]::IsNullOrWhiteSpace($NatGatewayName)) {
    Add-TemplateParameter -Parameters $templateParameters -Name 'natGatewayName' -Value $NatGatewayName
}

$parameterPath = Join-Path ([System.IO.Path]::GetTempPath()) "migration-demo-parameters-$([guid]::NewGuid()).json"
try {
    $parameterDocument = [ordered]@{
        '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters = $templateParameters
    }
    [System.IO.File]::WriteAllText(
        $parameterPath,
        ($parameterDocument | ConvertTo-Json -Depth 10),
        [System.Text.UTF8Encoding]::new($false)
    )

    $deploymentArguments = @(
        'deployment', 'group'
    )
    if ($ValidateOnly) {
        $deploymentArguments += 'validate'
    }
    else {
        $deploymentArguments += 'create'
    }
    $deploymentArguments += @(
        '--name', $DeploymentName,
        '--subscription', $account.id,
        '--resource-group', $ResourceGroupName,
        '--template-uri', $TemplateUri,
        '--parameters', "@$parameterPath"
    )
    if ($NoWait -and -not $ValidateOnly) {
        $deploymentArguments += '--no-wait'
    }

    if ($ValidateOnly) {
        Write-Host "Validating deployment '$DeploymentName' in '$ResourceGroupName'."
    }
    else {
        Write-Host "Deploying '$DeploymentName' to '$ResourceGroupName' in subscription '$($account.name)' ($($account.id))."
    }

    try {
        $result = Invoke-AzJson -Arguments $deploymentArguments
    }
    catch {
        if ($_.Exception.Message -match 'A vault with the same name already exists in deleted state') {
            throw @"
Deployment '$DeploymentName' is blocked by a soft-deleted Key Vault created by an earlier '$ResourceGroupName' deployment.
Purge the matching deleted vault before redeploying:
  pwsh ./azurelocal/azure/scripts/Remove-MigrationDemo.ps1 -PurgeOnly -ResourceGroupName '$ResourceGroupName' -Subscription '$($account.id)'
Review the purge inventory when prompted. This is destructive and cannot be undone.
"@
        }
        if ($_.Exception.Message -notmatch 'DeploymentCanceled|status"?\s*:\s*"Canceled"|\"code\"\s*:\s*\"Canceled\"') {
            throw
        }

        $resourceGroupStillExists = Get-ResourceGroupExistsForDeploymentError `
            -ResourceGroup $ResourceGroupName `
            -SubscriptionId $account.id
        if (-not $resourceGroupStillExists) {
            throw @"
Deployment '$DeploymentName' was canceled because resource group '$ResourceGroupName' was deleted concurrently.
Deploy-MigrationDemo.ps1 does not cancel or delete the resource group itself; another process or user removed the deployment scope.
Do not run Remove-MigrationDemo.ps1 or another group-delete operation while this deployment is active. Rerun this script after the deletion completes; it will recreate the resource group.
"@
        }

        throw @"
Deployment '$DeploymentName' was canceled externally while resource group '$ResourceGroupName' still exists.
The deployment is not restarted automatically because cancellation may have been intentional.
Confirm no cleanup job is running, then rerun Deploy-MigrationDemo.ps1 with a new deployment name.
"@
    }
    if ($ValidateOnly) {
        Write-Host "ARM template validation succeeded for subscription '$($account.name)'."
    }
    elseif ($NoWait) {
        Write-Host "Deployment '$DeploymentName' started. Monitor it with:"
        Write-Host "  az deployment group show --subscription '$($account.id)' --resource-group '$ResourceGroupName' --name '$DeploymentName'"
        Write-Host 'Do not run resource-group cleanup until this deployment reaches a terminal state.'
    }
    else {
        Write-Host "Deployment '$DeploymentName' completed with state '$($result.properties.provisioningState)'."
    }

    return $result
}
finally {
    Remove-Item -LiteralPath $parameterPath -Force -ErrorAction SilentlyContinue
}
