[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory = $true)]
    [string] $ResourceGroupName = 'MigrationDemo',

    [string] $Subscription,

    [string] $Location = 'CentralUS',

    [switch] $SetPolicyExemptions,

    [switch] $SetTags,

    [string] $PimJustification = 'Activate Owner to create an Azure resource group'
)

$ErrorActionPreference = 'Stop'
$setPolicyExemptionsEnabled = -not $PSBoundParameters.ContainsKey('SetPolicyExemptions') -or $SetPolicyExemptions.IsPresent
$setTagsEnabled = -not $PSBoundParameters.ContainsKey('SetTags') -or $SetTags.IsPresent
$policyExclusions = @(
    @{
        PolicyAssignmentName          = 'MCAPSGovDenyPolicies'
        PolicyDefinitionReferenceIds = @()
    }
    @{
        PolicyAssignmentName          = 'Enforce-ALZ-Sandbox'
        PolicyDefinitionReferenceIds = @('SandboxNotAllowed')
    }
)
$tagsToSet = @(
    'SecurityControl=Ignore'
)

function Get-AzCliFailureMessage {
    param(
        [Parameter(Mandatory = $true)] [string[]] $Arguments,
        [object[]] $Output
    )

    $details = (@($Output) | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
    if ($details -match 'InteractionRequired|TokenCreatedWithOutdatedPolicies') {
        return @"
Azure CLI authentication must be refreshed because the tenant's Conditional Access policies changed.
Run 'az logout', then 'az login', and rerun this script.
Azure CLI details: $details
"@
    }

    if ([string]::IsNullOrWhiteSpace($details)) {
        return "Azure CLI command failed: az $($Arguments -join ' ')"
    }

    return "Azure CLI command failed: az $($Arguments -join ' ')$([Environment]::NewLine)$details"
}

function Get-AzCliExecutable {
    # The MSI-installed az.cmd expands %* through cmd.exe, which treats &, parentheses, and other
    # characters in REST URLs/OData filters as shell syntax. The signed azps.ps1 launcher invokes
    # Azure CLI's Python entry point directly and preserves each PowerShell argument verbatim.
    if ($env:OS -eq 'Windows_NT') {
        $azPowerShellCommand = Get-Command azps.ps1 -ErrorAction SilentlyContinue
        if ($azPowerShellCommand) {
            return $azPowerShellCommand.Source
        }
    }

    $azCommand = Get-Command az -ErrorAction Stop
    return $azCommand.Source
}

function Invoke-AzJson {
    param([Parameter(Mandatory = $true)] [string[]] $Arguments)

    $azCommand = Get-AzCliExecutable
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

    $azCommand = Get-AzCliExecutable
    $output = @(& $azCommand @Arguments --only-show-errors --output none 2>&1)
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        throw (Get-AzCliFailureMessage -Arguments $Arguments -Output $output)
    }
}

function Invoke-AzRestJson {
    param(
        [Parameter(Mandatory = $true)] [string] $Method,
        [Parameter(Mandatory = $true)] [string] $Url,
        [Parameter(Mandatory = $true)] [string] $Body
    )

    $bodyPath = Join-Path ([System.IO.Path]::GetTempPath()) "az-rest-$([guid]::NewGuid()).json"
    try {
        [System.IO.File]::WriteAllText($bodyPath, $Body, [System.Text.UTF8Encoding]::new($false))
        return Invoke-AzJson -Arguments @(
            'rest',
            '--method', $Method,
            '--url', $Url,
            '--body', "@$bodyPath",
            '--headers', 'Content-Type=application/json'
        )
    }
    finally {
        Remove-Item -LiteralPath $bodyPath -Force -ErrorAction SilentlyContinue
    }
}

Import-Module (Join-Path $PSScriptRoot 'PimOwnerPreflight.psm1') -ErrorAction Stop

function New-PolicyExemption {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)] [string] $ResourceGroupId,
        [Parameter(Mandatory = $true)] [string] $PolicyAssignmentId,
        [string[]] $PolicyDefinitionReferenceIds = @()
    )

    $policyAssignmentName = $PolicyAssignmentId.Split('/')[-1]
    $exemptionName = "$policyAssignmentName-exemption"
    $exemptionUrl = "https://management.azure.com$ResourceGroupId/providers/Microsoft.Authorization/policyExemptions/$exemptionName`?api-version=2022-07-01-preview"
    $exemptionProperties = @{
        displayName        = "Exclude $policyAssignmentName for $ResourceGroupName"
        description        = "Resource group exemption created by create-resourcegroup.ps1"
        exemptionCategory  = 'Waiver'
        policyAssignmentId = $PolicyAssignmentId
    }
    if ($PolicyDefinitionReferenceIds.Count -gt 0) {
        $exemptionProperties.policyDefinitionReferenceIds = $PolicyDefinitionReferenceIds
    }
    $exemptionBody = @{ properties = $exemptionProperties } | ConvertTo-Json -Depth 10 -Compress

    if ($PSCmdlet.ShouldProcess($PolicyAssignmentId, "Create policy exemption '$exemptionName'")) {
        Invoke-AzRestJson -Method 'put' -Url $exemptionUrl -Body $exemptionBody | Out-Null
        Write-Host "Policy exemption '$exemptionName' created."
    }
}

function Get-EffectivePolicyAssignments {
    param(
        [Parameter(Mandatory = $true)] [string] $ResourceGroupId
    )

    $assignments = [System.Collections.Generic.List[object]]::new()
    $nextUrl = "https://management.azure.com$ResourceGroupId/providers/Microsoft.Authorization/policyAssignments?api-version=2022-06-01"
    while (-not [string]::IsNullOrWhiteSpace($nextUrl)) {
        $response = Invoke-AzJson -Arguments @('rest', '--method', 'get', '--url', $nextUrl)
        foreach ($assignment in @($response.value)) {
            $assignments.Add($assignment)
        }
        $nextUrl = $response.nextLink
    }

    return @($assignments)
}

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw 'Azure CLI is required but was not found in PATH.'
}

if (-not [string]::IsNullOrWhiteSpace($Subscription)) {
    Invoke-AzCommand -Arguments @('account', 'set', '--subscription', $Subscription)
}

$account = Invoke-AzJson -Arguments @(
    'account', 'show',
    '--query', '{id:id,name:name,tenantId:tenantId,user:user}'
)
Write-Host "Checking PIM Owner access for subscription '$($account.name)' before resource group access."
Assert-PimSubscriptionOwner -Account $account -Justification $PimJustification

if (-not $PSCmdlet.ShouldProcess("$ResourceGroupName in $($account.name)", "Create or update resource group in $Location")) {
    return
}

$resourceGroupExists = Invoke-AzJson -Arguments @(
    'group', 'exists',
    '--name', $ResourceGroupName,
    '--subscription', $account.id
)

if ($resourceGroupExists -and -not $setTagsEnabled) {
    $resourceGroup = Invoke-AzJson -Arguments @(
        'group', 'show',
        '--name', $ResourceGroupName,
        '--subscription', $account.id,
        '--query', '{id:id,name:name,location:location,tags:tags}'
    )
}
else {
    $groupArguments = @(
        'group', 'create',
        '--name', $ResourceGroupName,
        '--location', $Location,
        '--subscription', $account.id,
        '--query', '{id:id,name:name,location:location,tags:tags}'
    )
    if ($setTagsEnabled) {
        $groupArguments += @('--tags') + $tagsToSet
    }

    $resourceGroup = Invoke-AzJson -Arguments $groupArguments
}

Write-Host "Resource group '$($resourceGroup.name)' is ready in '$($resourceGroup.location)'."

if ($setPolicyExemptionsEnabled) {
    $effectivePolicyAssignments = @(Get-EffectivePolicyAssignments -ResourceGroupId $resourceGroup.id)
    foreach ($policyExclusion in $policyExclusions) {
        $matchingAssignments = @($effectivePolicyAssignments | Where-Object {
            $_.name -eq $policyExclusion.PolicyAssignmentName
        })
        if ($matchingAssignments.Count -eq 0) {
            Write-Host "Policy assignment '$($policyExclusion.PolicyAssignmentName)' is not applicable to '$($resourceGroup.id)'; skipping its exemption."
            continue
        }

        foreach ($policyAssignment in $matchingAssignments) {
            $exemptionParameters = @{
                ResourceGroupId              = $resourceGroup.id
                PolicyAssignmentId           = $policyAssignment.id
                PolicyDefinitionReferenceIds = @($policyExclusion.PolicyDefinitionReferenceIds)
            }
            New-PolicyExemption @exemptionParameters
        }
    }
}

Write-Host "Resource group '$ResourceGroupName' configuration completed."