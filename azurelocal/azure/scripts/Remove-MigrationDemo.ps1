[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'DeleteResourceGroup')]
param(
    [string] $ResourceGroupName = 'MigrationDemo',

    [Parameter(Mandatory = $true, ParameterSetName = 'PurgeSubscription')]
    [switch] $PurgeOnly,

    # Subscription id or name to target. Defaults to the logged-in account's active subscription when empty.
    [string] $Subscription,

    [string] $PimJustification = 'Activate Owner to remove migration demo resources',

    [switch] $AllowActiveDeploymentRemoval,

    [switch] $Force,

    # Defaults to US regions for the active cloud when not specified
    [string[]] $Locations = @()
)

$ErrorActionPreference = 'Stop'

function Get-AzCliFailureMessage {
    param(
        [Parameter(Mandatory = $true)] [string[]] $Arguments,
        [object[]] $Output
    )

    $details = (@($Output) | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
    if ($details -match 'InteractionRequired|TokenCreatedWithOutdatedPolicies') {
        return @"
Azure CLI authentication must be refreshed because the tenant's Conditional Access policies changed.
Run 'az logout', then 'az login', select the original subscription with 'az account set --subscription <subscription-id>', and rerun this script.
Azure CLI details: $details
"@
    }

    if ([string]::IsNullOrWhiteSpace($details)) {
        return "Azure CLI command failed: az $($Arguments -join ' ')"
    }

    return "Azure CLI command failed: az $($Arguments -join ' ')$([Environment]::NewLine)$details"
}

function Invoke-AzJson {
    param([Parameter(Mandatory = $true)] [string[]] $Arguments)

    $azCommand = if ($env:OS -eq 'Windows_NT' -and (Get-Command azps.ps1 -ErrorAction SilentlyContinue)) {
        (Get-Command azps.ps1).Source
    }
    else {
        'az'
    }

    $output = @(& $azCommand @Arguments --only-show-errors --output json 2>&1)
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        throw (Get-AzCliFailureMessage -Arguments $Arguments -Output $output)
    }

    if ([string]::IsNullOrWhiteSpace(($output -join ''))) {
        return $null
    }

    return $output | ConvertFrom-Json
}

function Invoke-AzCommand {
    param([Parameter(Mandatory = $true)] [string[]] $Arguments)

    $azCommand = if ($env:OS -eq 'Windows_NT' -and (Get-Command azps.ps1 -ErrorAction SilentlyContinue)) {
        (Get-Command azps.ps1).Source
    }
    else {
        'az'
    }

    $output = @(& $azCommand @Arguments --only-show-errors --output none 2>&1)
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        throw (Get-AzCliFailureMessage -Arguments $Arguments -Output $output)
    }
}

Import-Module (Join-Path $PSScriptRoot 'PimOwnerPreflight.psm1') -ErrorAction Stop

function Get-MigrationDemoResources {
    @(Invoke-AzJson -Arguments @(
        'resource', 'list',
        '--resource-group', $ResourceGroupName,
        '--query', '[].{id:id,name:name,type:type,location:location}'
    ))
}

function Test-ResourceGroupExists {
    param([Parameter(Mandatory = $true)] [string] $ResourceGroup)

    for ($attempt = 1; $attempt -le 120; $attempt++) {
        try {
            return [bool](Invoke-AzJson -Arguments @(
                'group', 'exists',
                '--name', $ResourceGroup
            ))
        }
        catch {
            if ($_.Exception.Message -notmatch 'AuthorizationFailed|Forbidden|does not have authorization') {
                throw
            }
            if ($attempt -eq 1) {
                Write-Host 'PIM Owner is active; waiting for resource provider authorization to propagate.'
            }
            Start-Sleep -Seconds 5
        }
    }

    throw "Owner authorization did not become effective for resource group '$ResourceGroup' within 10 minutes."
}

function Get-ActiveResourceGroupDeployments {
    param([Parameter(Mandatory = $true)] [string] $ResourceGroup)

    @(Invoke-AzJson -Arguments @(
        'deployment', 'group', 'list',
        '--resource-group', $ResourceGroup,
        '--query', "[?properties.provisioningState=='Accepted' || properties.provisioningState=='Running' || properties.provisioningState=='Canceling'].{name:name,state:properties.provisioningState,timestamp:properties.timestamp}"
    ))
}

function Get-ResourceDepth {
    param([Parameter(Mandatory = $true)] [object] $Resource)

    return ($Resource.type -split '/').Count
}

function Get-DeletePriority {
    param([Parameter(Mandatory = $true)] [object] $Resource)

    switch -Regex ($Resource.type.ToLowerInvariant()) {
        'protecteditems|replicationmigrationitems' { return 0 }
        'protectioncontainermappings|networkmappings|backupprotectionintent' { return 10 }
        'replicationextensions|fabricagents|runasaccounts' { return 20 }
        'protectioncontainers|replicationfabrics|hypervsites|serversites|vmwaresites|mastersites|importsites' { return 30 }
        'replicationpolicies|backuppolicies|backupstorageconfig|backupconfig' { return 40 }
        default { return 50 }
    }
}

function Remove-MigrationDemoLocks {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    Write-Host "Removing locks in resource group '$ResourceGroupName'"
    $locks = @(Invoke-AzJson -Arguments @('lock', 'list', '--resource-group', $ResourceGroupName))

    foreach ($lock in $locks) {
        Write-Host "Removing lock '$($lock.name)'"
        if ($PSCmdlet.ShouldProcess($lock.id, 'az lock delete')) {
            Invoke-AzCommand -Arguments @('lock', 'delete', '--ids', $lock.id)
        }
    }
}

function Get-KeyVaultPurgeTargets {
    param([switch] $DeletedOnly)

    $activeVaults = @()
    if (-not $DeletedOnly) {
        $activeVaults = @(Invoke-AzJson -Arguments @(
            'keyvault', 'list',
            '--resource-group', $ResourceGroupName,
            '--query', '[].{name:name,location:location}'
        ))
    }

    $deletedVaults = @(Invoke-AzJson -Arguments @(
        'keyvault', 'list-deleted',
        '--query', '[].{name:name,location:properties.location,vaultId:properties.vaultId,purgeProtectionEnabled:properties.purgeProtectionEnabled,scheduledPurgeDate:properties.scheduledPurgeDate}'
    ))

    @($activeVaults) | Where-Object { $_ } | ForEach-Object {
        [pscustomobject]@{
            Name     = $_.name
            Location = $_.location
            ResourceGroup = $ResourceGroupName
            State    = 'Active'
        }
    }
    @($deletedVaults) | Where-Object { $_ } | ForEach-Object {
        $originalResourceGroup = if ($_.vaultId -match '/resourceGroups/([^/]+)') {
            $Matches[1]
        } else {
            'Unknown'
        }

        [pscustomobject]@{
            Name                  = $_.name
            Location              = $_.location
            ResourceGroup         = $originalResourceGroup
            State                 = 'SoftDeleted'
            PurgeProtectionEnabled = [bool]$_.purgeProtectionEnabled
            ScheduledPurgeDate    = $_.scheduledPurgeDate
        }
    } | Where-Object {
        $_.ResourceGroup -eq $ResourceGroupName
    }
}

function Show-DestructiveResourceInventory {
    param(
        [object[]] $KeyVaults,
        [object[]] $StorageAccounts,
        [object[]] $RecoveryServicesVaults
    )

    $inventory = @(
        foreach ($vault in $KeyVaults) {
            [pscustomobject]@{
                ResourceType = 'Key Vault'
                Name         = $vault.Name
                ResourceGroup = $vault.ResourceGroup
                Location     = $vault.Location
                Action       = if ($vault.State -eq 'Active') {
                    'Delete and purge'
                } elseif ($vault.PurgeProtectionEnabled) {
                    "Cannot purge until $($vault.ScheduledPurgeDate)"
                } else {
                    'Purge'
                }
            }
        }
        foreach ($storageAccount in $StorageAccounts) {
            [pscustomobject]@{
                ResourceType = 'Storage Account'
                Name         = $storageAccount.name
                ResourceGroup = $ResourceGroupName
                Location     = $storageAccount.location
                Action       = 'Delete with resource group'
            }
        }
        foreach ($vault in $RecoveryServicesVaults) {
            [pscustomobject]@{
                ResourceType = 'Recovery Services Vault'
                Name         = $vault.Name
                ResourceGroup = $ResourceGroupName
                Location     = $vault.Location
                Action       = if ($vault.State -eq 'SoftDeleted') { 'Auto-purges after retention' } else { 'Permanently delete' }
            }
        }
    )

    if ($inventory.Count -eq 0) {
        Write-Host 'No Key Vaults, Recovery Services vaults, or Storage Accounts found for deletion or purge.'
        return
    }

    Write-Host 'Resources scheduled for deletion or purge:'
    $inventory | Sort-Object ResourceType, ResourceGroup, Name, Location -Unique | Format-Table -AutoSize | Out-Host
}

function Confirm-DestructiveResourceAction {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)] [string] $Description)

    if ($WhatIfPreference) {
        return $true
    }
    if ($Force) {
        return $true
    }

    return $PSCmdlet.ShouldContinue(
        $Description,
        'Confirm permanent resource deletion'
    )
}

function Remove-MigrationDemoKeyVaults {
    [CmdletBinding(SupportsShouldProcess)]
    param([object[]] $KeyVaults)

    foreach ($vault in ($KeyVaults | Where-Object { $_.State -eq 'Active' })) {
        Write-Host "Deleting Key Vault '$($vault.Name)' before resource group removal"
        if ($PSCmdlet.ShouldProcess($vault.Name, 'az keyvault delete')) {
            try {
                Invoke-AzCommand -Arguments @(
                    'keyvault', 'delete',
                    '--name', $vault.Name,
                    '--resource-group', $ResourceGroupName
                )
            }
            catch {
                throw "Unable to delete Key Vault '$($vault.Name)': $($_.Exception.Message)"
            }
        }
    }
}

function Wait-KeyVaultPurgeTargets {
    param([object[]] $Vaults)

    if ($WhatIfPreference) {
        return
    }

    foreach ($vault in @($Vaults | Where-Object { $_.State -eq 'Active' })) {
        Write-Host "Waiting for Key Vault '$($vault.Name)' to enter soft-deleted state."
        $deletedVault = $null
        for ($attempt = 1; $attempt -le 60; $attempt++) {
            $matchingDeletedVaults = @(Get-KeyVaultPurgeTargets -DeletedOnly |
                Where-Object { $_.Name -eq $vault.Name -and $_.Location -eq $vault.Location })
            $deletedVault = if ($matchingDeletedVaults.Count -gt 0) {
                $matchingDeletedVaults[0]
            }
            if ($null -ne $deletedVault) {
                break
            }
            Start-Sleep -Seconds 5
        }

        if ($null -eq $deletedVault) {
            throw "Key Vault '$($vault.Name)' did not enter soft-deleted state within five minutes."
        }
    }
}

function Remove-DeletedKeyVaults {
    [CmdletBinding(SupportsShouldProcess)]
    param([object[]] $KeyVaults)

    foreach ($vault in $KeyVaults) {
        if ($vault.PurgeProtectionEnabled) {
            throw "Key Vault '$($vault.Name)' has purge protection enabled and cannot be purged until '$($vault.ScheduledPurgeDate)'."
        }

        Write-Host "Purging soft-deleted Key Vault '$($vault.Name)' in '$($vault.Location)'"
        if ($PSCmdlet.ShouldProcess($vault.Name, 'az keyvault purge')) {
            try {
                Invoke-AzCommand -Arguments @(
                    'keyvault', 'purge',
                    '--name', $vault.Name,
                    '--location', $vault.Location
                )
                for ($attempt = 1; $attempt -le 60; $attempt++) {
                    $stillDeleted = @(Get-KeyVaultPurgeTargets -DeletedOnly |
                        Where-Object { $_.Name -eq $vault.Name -and $_.Location -eq $vault.Location }).Count -gt 0
                    if (-not $stillDeleted) {
                        Write-Host "Soft-deleted Key Vault '$($vault.Name)' was purged."
                        break
                    }
                    Start-Sleep -Seconds 5
                }
                if ($attempt -gt 60) {
                    throw "Key Vault '$($vault.Name)' remained in deleted state after purge."
                }
            }
            catch {
                throw "Unable to purge Key Vault '$($vault.Name)': $($_.Exception.Message)"
            }
        }
    }
}

function Get-RecoveryServicesVaults {
    @(Get-MigrationDemoResources |
        Where-Object { $_.type -eq 'Microsoft.RecoveryServices/vaults' })
}

function Get-DeletedRecoveryServicesVaults {
    foreach ($location in $Locations) {
        try {
            $deletedVaults = @(Invoke-AzJson -Arguments @(
                'backup', 'deleted-vault', 'list',
                '--location', $location
            ))
        }
        catch {
            if (($_.Exception.Message -match 'NoRegisteredProviderFound' -and
                    $_.Exception.Message -match 'locations/deletedVaults') -or
                $_.Exception.Message -match "invalid status 'Bad Request'") {
                Write-Verbose "Skipping location '$location' because Recovery Services deleted vaults are not supported there."
                continue
            }

            throw
        }

        foreach ($vault in $deletedVaults) {
            $vaultId = @(
                $vault.properties.vaultId
                $vault.properties.originalResourceId
                $vault.properties.resourceId
            ) | Where-Object { $_ } | Select-Object -First 1
            $originalResourceGroup = $vault.properties.resourceGroupName
            if (-not $originalResourceGroup -and $vaultId -match '/resourceGroups/([^/]+)') {
                $originalResourceGroup = $Matches[1]
            }

            if ($originalResourceGroup -eq $ResourceGroupName) {
                [pscustomobject]@{
                    Name     = if ($vault.properties.vaultName) { $vault.properties.vaultName } else { $vault.name }
                    Location = if ($vault.location) { $vault.location } else { $location }
                    Id       = $vault.id
                    PurgeAt  = $vault.properties.purgeAt
                    State    = 'SoftDeleted'
                }
            }
        }
    }
}

function Disable-RecoveryServicesSoftDelete {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory = $true)] [object] $Vault)

    Write-Host "Disabling soft delete for Recovery Services vault '$($Vault.name)'"
    if (-not $PSCmdlet.ShouldProcess($Vault.name, 'az backup vault backup-properties set')) {
        return
    }

    try {
        Invoke-AzCommand -Arguments @(
            'backup', 'vault', 'backup-properties', 'set',
            '--name', $Vault.name,
            '--resource-group', $ResourceGroupName,
            '--soft-delete-feature-state', 'Disable',
            '--hybrid-backup-security-features', 'Disable'
        )
    }
    catch {
        Write-Warning "Azure CLI could not disable soft delete for '$($Vault.name)'; trying the REST API"
        $payload = @{
            properties = @{
                securitySettings = @{
                    softDeleteSettings = @{
                        softDeleteState      = 'Disabled'
                        enhancedSecurityState = 'Disabled'
                    }
                }
            }
        } | ConvertTo-Json -Depth 10 -Compress

        Invoke-AzCommand -Arguments @(
            'rest',
            '--method', 'patch',
            '--url', "$($Vault.id)?api-version=2024-10-01",
            '--body', $payload,
            '--headers', 'Content-Type=application/json'
        )
    }
}

function Disable-RecoveryServicesBackupItems {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory = $true)] [object] $Vault)

    try {
        $items = @(Invoke-AzJson -Arguments @(
            'backup', 'item', 'list',
            '--resource-group', $ResourceGroupName,
            '--vault-name', $Vault.name
        ))
    }
    catch {
        Write-Warning "Unable to enumerate backup items in '$($Vault.name)': $($_.Exception.Message)"
        return
    }

    foreach ($item in $items) {
        $itemName = if ($item.properties.friendlyName) { $item.properties.friendlyName } else { $item.name }
        Write-Host "Disabling backup protection for '$itemName' and deleting recovery points"

        if ($PSCmdlet.ShouldProcess($item.id, 'az backup protection disable')) {
            try {
                Invoke-AzCommand -Arguments @(
                    'backup', 'protection', 'disable',
                    '--ids', $item.id,
                    '--delete-backup-data', 'true',
                    '--yes'
                )
            }
            catch {
                Write-Warning "Unable to disable backup protection for '$itemName': $($_.Exception.Message)"
            }
        }
    }
}

function Test-AzureMigrateChildResource {
    param([Parameter(Mandatory = $true)] [object] $Resource)

    $isMigrationResource = $Resource.type -like 'Microsoft.Migrate/*' -or
        $Resource.type -like 'Microsoft.OffAzure/*' -or
        $Resource.type -like 'Microsoft.DataReplication/*' -or
        $Resource.type -like 'Microsoft.RecoveryServices/vaults/*'

    if (-not $isMigrationResource -or (Get-ResourceDepth -Resource $Resource) -le 2) {
        return $false
    }

    $readOnlySuffixes = @('/operationResults', '/jobs', '/events', '/recoveryPoints', '/privateLinkResources')
    foreach ($suffix in $readOnlySuffixes) {
        if ($Resource.type.EndsWith($suffix, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $false
        }
    }

    return $true
}

function Remove-AzureMigrateChildResources {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    $resources = Get-MigrationDemoResources |
        Where-Object { Test-AzureMigrateChildResource -Resource $_ } |
        Sort-Object @{ Expression = { Get-DeletePriority -Resource $_ }; Ascending = $true },
                    @{ Expression = { Get-ResourceDepth -Resource $_ }; Descending = $true }

    foreach ($resource in $resources) {
        Write-Host "Removing Azure Migrate child resource '$($resource.id)'"
        if ($PSCmdlet.ShouldProcess($resource.id, 'az resource delete')) {
            try {
                Invoke-AzCommand -Arguments @('resource', 'delete', '--ids', $resource.id)
            }
            catch {
                Write-Warning "Unable to remove '$($resource.id)': $($_.Exception.Message)"
            }
        }
    }
}

function Remove-RecoveryServicesVaults {
    [CmdletBinding(SupportsShouldProcess)]
    param([object[]] $Vaults)

    foreach ($vault in @($Vaults | Where-Object { $null -ne $_ })) {
        Write-Host "Deleting Recovery Services vault '$($vault.name)'"
        if ($PSCmdlet.ShouldProcess($vault.id, 'az resource delete')) {
            try {
                Invoke-AzCommand -Arguments @('resource', 'delete', '--ids', $vault.id)
                Invoke-AzCommand -Arguments @('resource', 'wait', '--deleted', '--ids', $vault.id)
            }
            catch {
                if ($_.Exception.Message -match '\(ResourceNotFound\)') {
                    Write-Host "Recovery Services vault '$($vault.name)' is already deleted."
                    continue
                }

                throw "Unable to permanently delete Recovery Services vault '$($vault.name)': $($_.Exception.Message)"
            }
        }
    }
}

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw 'Azure CLI is required but was not found in PATH.'
}

if (-not [string]::IsNullOrWhiteSpace($Subscription)) {
    Write-Host "Setting active subscription to '$Subscription'"
    Invoke-AzCommand -Arguments @('account', 'set', '--subscription', $Subscription)
}

if ($Locations.Count -eq 0) {
    $cloudName = & az cloud show --query name --output tsv --only-show-errors 2>&1
    $Locations = if ($cloudName -eq 'AzureUSGovernment') {
        @('usgovvirginia', 'usgovarizona', 'usgovtexas', 'usdodeast', 'usdodcentral')
    } else {
        @('eastus', 'eastus2', 'westus', 'westus2', 'westus3', 'centralus', 'northcentralus', 'southcentralus', 'westcentralus')
    }
}

$account = Invoke-AzJson -Arguments @(
    'account', 'show',
    '--query', '{id:id,name:name,tenantId:tenantId,user:user}'
)
Write-Host "Checking PIM Owner access for subscription '$($account.name)' before deleting resources."
Assert-PimSubscriptionOwner -Account $account -Justification $PimJustification

$resourceGroupExists = Test-ResourceGroupExists -ResourceGroup $ResourceGroupName
$activeDeployments = @()
if ($resourceGroupExists) {
    $activeDeployments = @(Get-ActiveResourceGroupDeployments -ResourceGroup $ResourceGroupName)
    if ($activeDeployments.Count -gt 0 -and -not $AllowActiveDeploymentRemoval) {
        $deploymentSummary = $activeDeployments | ForEach-Object { "$($_.name) [$($_.state)]" }
        throw @"
Resource group '$ResourceGroupName' has active ARM deployment(s): $($deploymentSummary -join ', ').
Refusing to purge or delete resources while deployment is running because cleanup can cancel or conflict with active operations.
Wait for deployment completion, or rerun with -AllowActiveDeploymentRemoval if cleanup during deployment is intentional.
"@
    }
    if ($activeDeployments.Count -gt 0) {
        Write-Warning "Active deployment removal explicitly allowed: $($activeDeployments.name -join ', ')"
    }
}

if ($PurgeOnly) {
    Write-Host "Searching the current subscription for soft-deleted Key Vaults from resource group '$ResourceGroupName'"
    $keyVaultPurgeTargets = @(Get-KeyVaultPurgeTargets -DeletedOnly)
    Show-DestructiveResourceInventory -KeyVaults $keyVaultPurgeTargets -StorageAccounts @() -RecoveryServicesVaults @()
    if ($keyVaultPurgeTargets.Count -eq 0) {
        Write-Host "No soft-deleted Key Vaults from resource group '$ResourceGroupName' were found."
        return
    }

    if (-not (Confirm-DestructiveResourceAction -Description "Permanently purge all $($keyVaultPurgeTargets.Count) listed soft-deleted Key Vaults from resource group '$ResourceGroupName'?")) {
        Write-Host 'Purge cancelled.'
        return
    }

    Remove-DeletedKeyVaults -KeyVaults $keyVaultPurgeTargets
    return
}

if (-not $resourceGroupExists) {
    $keyVaultPurgeTargets = @(Get-KeyVaultPurgeTargets -DeletedOnly)
    if ($keyVaultPurgeTargets.Count -eq 0) {
        Write-Host "Resource group '$ResourceGroupName' does not exist, and no matching soft-deleted Key Vaults were found. Nothing to delete or purge."
        return
    }

    Show-DestructiveResourceInventory -KeyVaults $keyVaultPurgeTargets -StorageAccounts @() -RecoveryServicesVaults @()
    if (-not (Confirm-DestructiveResourceAction -Description "Resource group '$ResourceGroupName' is absent. Permanently purge its $($keyVaultPurgeTargets.Count) listed soft-deleted Key Vault(s)?")) {
        Write-Host 'Purge cancelled.'
        return
    }

    Remove-DeletedKeyVaults -KeyVaults $keyVaultPurgeTargets
    return
}

Write-Host "Preparing to delete resource group '$ResourceGroupName'"
$keyVaultPurgeTargets = Get-KeyVaultPurgeTargets
$storageAccounts = @(Get-MigrationDemoResources | Where-Object { $_.type -eq 'Microsoft.Storage/storageAccounts' })
$recoveryServicesVaults = Get-RecoveryServicesVaults
$deletedRecoveryServicesVaults = @(Get-DeletedRecoveryServicesVaults)
$allRecoveryServicesVaults = @($recoveryServicesVaults) + @($deletedRecoveryServicesVaults)
Show-DestructiveResourceInventory -KeyVaults $keyVaultPurgeTargets -StorageAccounts $storageAccounts -RecoveryServicesVaults $allRecoveryServicesVaults

if (-not (Confirm-DestructiveResourceAction -Description "Permanently remove every listed Key Vault and Recovery Services vault before deleting resource group '$ResourceGroupName'?")) {
    Write-Host 'Deletion cancelled.'
    return
}

Remove-MigrationDemoLocks

foreach ($vault in $recoveryServicesVaults) {
    Disable-RecoveryServicesSoftDelete -Vault $vault
    Disable-RecoveryServicesBackupItems -Vault $vault
}

Remove-AzureMigrateChildResources
Remove-RecoveryServicesVaults -Vaults $recoveryServicesVaults

# Soft-deleted Recovery Services vaults cannot be purged on demand and do not block group deletion.
foreach ($vault in $deletedRecoveryServicesVaults) {
    Write-Host "Leaving soft-deleted Recovery Services vault '$($vault.Name)' to auto-purge at $($vault.PurgeAt)"
}

Remove-MigrationDemoKeyVaults -KeyVaults $keyVaultPurgeTargets
Wait-KeyVaultPurgeTargets -Vaults $keyVaultPurgeTargets
$keyVaultPurgeTargets = @(Get-KeyVaultPurgeTargets -DeletedOnly)
Remove-DeletedKeyVaults -KeyVaults $keyVaultPurgeTargets
Remove-MigrationDemoLocks

if ($PSCmdlet.ShouldProcess($ResourceGroupName, 'az group delete')) {
    Write-Host "Deleting resource group '$ResourceGroupName'"
    Invoke-AzCommand -Arguments @(
        'group', 'delete',
        '--name', $ResourceGroupName,
        '--yes'
    )
}
