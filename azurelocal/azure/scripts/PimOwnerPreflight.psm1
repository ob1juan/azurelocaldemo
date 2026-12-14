#Requires -Version 5.1

$ErrorActionPreference = 'Stop'
$pimOwnerRoleDefinitionGuid = '8e3af657-a8ff-443c-a75c-2fe8c4bcb635'

function Invoke-AzJson {
    param([Parameter(Mandatory = $true)] [string[]] $Arguments)

    $azCommand = if ($env:OS -eq 'Windows_NT' -and (Get-Command azps.ps1 -ErrorAction SilentlyContinue)) {
        (Get-Command azps.ps1).Source
    }
    else {
        (Get-Command az -ErrorAction Stop).Source
    }
    $output = @(& $azCommand @Arguments --only-show-errors --output json 2>&1)
    if ($LASTEXITCODE -ne 0) {
        $details = $output -join [Environment]::NewLine
        if ($details -match 'InteractionRequired|TokenCreatedWithOutdatedPolicies') {
            throw "Azure CLI authentication must be refreshed. Run 'az logout', then 'az login', select the original subscription, and rerun this script.`n$details"
        }
        throw "Azure CLI command failed: az $($Arguments -join ' ')`n$details"
    }
    if (-not [string]::IsNullOrWhiteSpace(($output -join ''))) {
        return $output | ConvertFrom-Json
    }
}

function Invoke-AzCommand {
    param([Parameter(Mandatory = $true)] [string[]] $Arguments)

    Invoke-AzJson -Arguments $Arguments | Out-Null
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
            'rest', '--method', $Method, '--url', $Url,
            '--body', "@$bodyPath", '--headers', 'Content-Type=application/json'
        )
    }
    finally {
        Remove-Item -LiteralPath $bodyPath -Force -ErrorAction SilentlyContinue
    }
}

function Test-PimTransientAzureCliError {
    param([Parameter(Mandatory = $true)] [string] $Message)

    return $Message -match 'Connection aborted|ConnectionError|RemoteDisconnected|Remote end closed|timed out|timeout|TooManyRequests|ServiceUnavailable|InternalServerError|\b429\b|\b502\b|\b503\b|\b504\b'
}

function Invoke-PimWithRetry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)] [scriptblock] $ScriptBlock,
        [Parameter(Mandatory = $true)] [string] $Operation,
        [int] $MaxAttempts = 5,
        [int] $InitialDelaySeconds = 2
    )

    $delaySeconds = $InitialDelaySeconds
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            return & $ScriptBlock
        }
        catch {
            if ($attempt -eq $MaxAttempts -or
                -not (Test-PimTransientAzureCliError -Message $_.Exception.Message)) {
                throw
            }

            Write-Warning "$Operation failed with a transient Azure CLI error (attempt $attempt of $MaxAttempts): $($_.Exception.Message)"
            Start-Sleep -Seconds $delaySeconds
            $delaySeconds = [Math]::Min($delaySeconds * 2, 30)
        }
    }
}

function ConvertFrom-PimAccessToken {
    param([Parameter(Mandatory = $true)] [string] $AccessToken)

    $tokenParts = $AccessToken.Split('.')
    if ($tokenParts.Count -lt 2) {
        return $null
    }

    $payload = $tokenParts[1].Replace('-', '+').Replace('_', '/')
    $payload = $payload.PadRight(
        $payload.Length + ((4 - ($payload.Length % 4)) % 4),
        '='
    )

    try {
        return [System.Text.Encoding]::UTF8.GetString(
            [System.Convert]::FromBase64String($payload)
        ) | ConvertFrom-Json
    }
    catch {
        Write-Verbose "The Azure CLI access token was not a decodable JWT: $($_.Exception.Message)"
        return $null
    }
}

function Get-PimPrincipalFromAccessToken {
    # ARM access tokens contain the signed-in principal's object ID and UPN, avoiding Microsoft Graph.
    $tokenResponse = Invoke-PimWithRetry `
        -Operation 'Read the signed-in Azure Resource Manager token' `
        -ScriptBlock {
            Invoke-AzJson -Arguments @(
                'account', 'get-access-token',
                '--resource-type', 'arm',
                '--query', '{accessToken:accessToken}'
            )
        }
    if ([string]::IsNullOrWhiteSpace($tokenResponse.accessToken)) {
        return $null
    }
    $claims = ConvertFrom-PimAccessToken -AccessToken $tokenResponse.accessToken
    if (-not $claims.oid) {
        return $null
    }

    $userPrincipalName = @(
        $claims.upn
        $claims.preferred_username
        $claims.unique_name
        $claims.appid
    ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 1
    $displayName = if (-not [string]::IsNullOrWhiteSpace($claims.name)) {
        $claims.name
    } else {
        $userPrincipalName
    }

    return [pscustomobject]@{
        id                = $claims.oid
        displayName       = $displayName
        userPrincipalName = $userPrincipalName
    }
}

function Get-PimSignedInPrincipal {
    param([Parameter(Mandatory = $true)] [object] $Account)

    $arguments = @(
        'ad', 'signed-in-user', 'show',
        '--query', '{id:id,displayName:displayName,userPrincipalName:userPrincipalName}'
    )

    try {
        $tokenPrincipal = Get-PimPrincipalFromAccessToken
        if ($null -ne $tokenPrincipal) {
            return $tokenPrincipal
        }
    }
    catch {
        Write-Warning "Unable to resolve the signed-in principal from the Azure Resource Manager token; falling back to Microsoft Graph: $($_.Exception.Message)"
    }

    try {
        return Invoke-PimWithRetry `
            -Operation 'Microsoft Graph signed-in user lookup' `
            -ScriptBlock { Invoke-AzJson -Arguments $arguments }
    }
    catch {
        if ($_.Exception.Message -notmatch 'InteractionRequired|TokenCreatedWithOutdatedPolicies') {
            throw
        }
        Write-Host 'Azure CLI authentication is stale. Starting interactive sign-in to refresh Conditional Access claims.'
        Invoke-AzCommand -Arguments @(
            'login',
            '--tenant', $Account.tenantId,
            '--scope', 'https://graph.microsoft.com//.default'
        )
        Invoke-AzCommand -Arguments @('account', 'set', '--subscription', $Account.id)

        try {
            $tokenPrincipal = Get-PimPrincipalFromAccessToken
            if ($null -ne $tokenPrincipal) {
                return $tokenPrincipal
            }
        }
        catch {
            Write-Warning "Unable to resolve the signed-in principal from the refreshed token; retrying Microsoft Graph: $($_.Exception.Message)"
        }

        return Invoke-PimWithRetry `
            -Operation 'Microsoft Graph signed-in user lookup after authentication refresh' `
            -ScriptBlock { Invoke-AzJson -Arguments $arguments }
    }
}

function Test-PimSubscriptionOwner {
    param(
        [Parameter(Mandatory = $true)] [string] $SubscriptionId,
        [Parameter(Mandatory = $true)] [string] $PrincipalId
    )

    try {
        $assignments = @(Invoke-PimWithRetry `
            -Operation 'Read subscription Owner assignments' `
            -ScriptBlock {
                Invoke-AzJson -Arguments @(
                    'role', 'assignment', 'list',
                    '--assignee-object-id', $PrincipalId,
                    '--scope', "/subscriptions/$SubscriptionId",
                    '--include-groups',
                    '--include-inherited',
                    '--fill-principal-name', 'false'
                )
            })
    }
    catch {
        if ($_.Exception.Message -match 'AuthorizationFailed|Forbidden|does not have authorization') {
            return $false
        }
        throw
    }

    return @($assignments | Where-Object {
        $_.roleDefinitionName -eq 'Owner' -or
        ($_.roleDefinitionId -and $_.roleDefinitionId.EndsWith(
            "/$pimOwnerRoleDefinitionGuid",
            [System.StringComparison]::OrdinalIgnoreCase
        ))
    }).Count -gt 0
}

function Get-PimOwnerScheduleInstances {
    param(
        [Parameter(Mandatory = $true)] [string] $SubscriptionId,
        [Parameter(Mandatory = $true)] [string] $PrincipalId
    )

    $subscriptionScope = "/subscriptions/$SubscriptionId"
    $arguments = @(
        'rest', '--method', 'get',
        '--url', "https://management.azure.com$subscriptionScope/providers/Microsoft.Authorization/roleAssignmentScheduleInstances?api-version=2020-10-01",
        '--url-parameters', "`$filter=assignedTo('$PrincipalId')"
    )
    $now = [DateTimeOffset]::UtcNow
    do {
        $response = Invoke-PimWithRetry -Operation 'Read active PIM Owner expiration' -ScriptBlock {
            Invoke-AzJson -Arguments $arguments
        }
        $response.value | Where-Object {
            $_.properties.roleDefinitionId -and
            $_.properties.roleDefinitionId.EndsWith("/$pimOwnerRoleDefinitionGuid", [System.StringComparison]::OrdinalIgnoreCase) -and
            ($_.properties.scope -eq $subscriptionScope -or
                $_.properties.scope -like '/providers/Microsoft.Management/managementGroups/*') -and
            $_.properties.status -in @('Accepted', 'Granted', 'Provisioned') -and
            ([string]::IsNullOrWhiteSpace($_.properties.startDateTime) -or
                [DateTimeOffset] $_.properties.startDateTime -le $now) -and
            ([string]::IsNullOrWhiteSpace($_.properties.endDateTime) -or
                [DateTimeOffset] $_.properties.endDateTime -gt $now)
        }
        $arguments = @('rest', '--method', 'get', '--url', $response.nextLink)
    } while (-not [string]::IsNullOrWhiteSpace($response.nextLink))
}

function Extend-PimOwnerSchedule {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)] [object] $Schedule,
        [Parameter(Mandatory = $true)] [string] $SubscriptionId,
        [Parameter(Mandatory = $true)] [string] $PrincipalId,
        [Parameter(Mandatory = $true)] [string] $Justification,
        [Parameter(Mandatory = $true)] [DateTimeOffset] $EndDateTime
    )

    if (-not $PSCmdlet.ShouldProcess($Schedule.properties.scope, "Extend PIM Owner expiration to $($EndDateTime.ToString('o'))")) {
        if ($WhatIfPreference) {
            return
        }
        throw 'Owner extension was cancelled.'
    }
    if ($Schedule.properties.principalId -ne $PrincipalId) {
        throw 'The expiring Owner assignment belongs to a group. Its owner must extend it before this script can continue.'
    }
    if ([string]::IsNullOrWhiteSpace($Schedule.properties.roleAssignmentScheduleId)) {
        throw 'The expiring PIM Owner assignment has no roleAssignmentScheduleId to extend.'
    }

    $requestId = [guid]::NewGuid().ToString()
    $requestUrl = "https://management.azure.com$($Schedule.properties.scope)/providers/Microsoft.Authorization/roleAssignmentScheduleRequests/$requestId`?api-version=2020-10-01"
    $requestBody = @{
        properties = @{
            principalId                    = $PrincipalId
            roleDefinitionId               = $Schedule.properties.roleDefinitionId
            requestType                    = 'SelfExtend'
            targetRoleAssignmentScheduleId = $Schedule.properties.roleAssignmentScheduleId
            justification                  = $Justification
            scheduleInfo                   = @{
                expiration = @{
                    type        = 'AfterDateTime'
                    endDateTime = $EndDateTime.ToString('o')
                }
            }
        }
    } | ConvertTo-Json -Depth 10 -Compress

    $extension = Invoke-PimWithRetry -Operation 'Extend PIM Owner assignment' -ScriptBlock {
        Invoke-AzRestJson -Method 'put' -Url $requestUrl -Body $requestBody
    }
    for ($attempt = 1; $attempt -le 120; $attempt++) {
        $status = $extension.properties.status
        if ($status -in @('Denied', 'Failed', 'Canceled', 'Revoked', 'TimedOut', 'PendingApproval', 'PendingAdminDecision', 'AdminDenied', 'Invalid', 'FailedAsResourceIsLocked')) {
            throw "PIM Owner extension request '$requestId' cannot complete automatically. Status: '$status'."
        }
        if ($status -in @('Granted', 'Provisioned')) {
            $updatedSchedules = @(Get-PimOwnerScheduleInstances -SubscriptionId $SubscriptionId -PrincipalId $PrincipalId)
            $extended = @($updatedSchedules | Where-Object {
                $_.properties.roleAssignmentScheduleId -eq $Schedule.properties.roleAssignmentScheduleId -and
                ([string]::IsNullOrWhiteSpace($_.properties.endDateTime) -or
                    [DateTimeOffset] $_.properties.endDateTime -ge $EndDateTime)
            })
            if ($extended.Count -gt 0) {
                Write-Host "PIM Owner expiration extended to $($EndDateTime.ToString('o'))."
                return
            }
        }
        Start-Sleep -Seconds 5
        $extension = Invoke-PimWithRetry -Operation 'Read PIM Owner extension status' -ScriptBlock {
            Invoke-AzJson -Arguments @('rest', '--method', 'get', '--url', $requestUrl)
        }
    }
    throw "PIM Owner extension request '$requestId' did not become effective within 10 minutes. Last status: '$($extension.properties.status)'."
}

function Assert-PimSubscriptionOwner {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)] [object] $Account,
        [Parameter(Mandatory = $true)] [string] $Justification
    )

    $principal = Get-PimSignedInPrincipal -Account $Account
    if (-not $principal.id) {
        throw 'Unable to determine the signed-in user object ID. PIM Owner activation requires an interactive user identity.'
    }

    if (Test-PimSubscriptionOwner -SubscriptionId $Account.id -PrincipalId $principal.id) {
        $schedules = @(Get-PimOwnerScheduleInstances -SubscriptionId $Account.id -PrincipalId $principal.id)
        $permanentSchedules = @($schedules | Where-Object { [string]::IsNullOrWhiteSpace($_.properties.endDateTime) })
        if ($schedules.Count -gt 0 -and $permanentSchedules.Count -eq 0) {
            $schedule = $schedules | Sort-Object { [DateTimeOffset] $_.properties.endDateTime } -Descending | Select-Object -First 1
            $minimumExpiration = [DateTimeOffset]::UtcNow.AddHours(2)
            if ([DateTimeOffset] $schedule.properties.endDateTime -lt $minimumExpiration) {
                Extend-PimOwnerSchedule -Schedule $schedule -SubscriptionId $Account.id `
                    -PrincipalId $principal.id -Justification $Justification -EndDateTime $minimumExpiration
            }
        }
        Write-Host "Subscription Owner access confirmed for '$($principal.userPrincipalName)'."
        return
    }

    Write-Host "Subscription Owner access is not active for '$($principal.userPrincipalName)'. Searching eligible PIM assignments."
    $subscriptionScope = "/subscriptions/$($Account.id)"
    $eligibilityResponse = Invoke-PimWithRetry `
        -Operation 'Read eligible PIM Owner assignments' `
        -ScriptBlock {
            Invoke-AzJson -Arguments @(
                'rest',
                '--method', 'get',
                '--url', "https://management.azure.com$subscriptionScope/providers/Microsoft.Authorization/roleEligibilityScheduleInstances?api-version=2020-10-01",
                '--url-parameters', '$filter=asTarget()'
            )
        }
    $ownerEligibility = @($eligibilityResponse.value | Where-Object {
        $_.properties.expandedProperties.roleDefinition.displayName -eq 'Owner' -or
        ($_.properties.roleDefinitionId -and
            $_.properties.roleDefinitionId.EndsWith(
                "/$pimOwnerRoleDefinitionGuid",
                [System.StringComparison]::OrdinalIgnoreCase
            ))
    })

    if ($ownerEligibility.Count -eq 0) {
        throw "The signed-in user is not an Owner and has no eligible PIM Owner assignment for subscription '$($Account.name)' ($($Account.id))."
    }

    $eligibility = @($ownerEligibility | Sort-Object @{
        Expression = {
            if ($_.properties.expandedProperties.principal.id -eq $principal.id -and
                $_.properties.memberType -ne 'Inherited') {
                0
            }
            else {
                1
            }
        }
    })[0]
    $activationScope = $eligibility.properties.scope
    $eligiblePrincipal = $eligibility.properties.expandedProperties.principal
    Write-Host "Eligible PIM Owner assignment found at '$activationScope' through '$($eligiblePrincipal.displayName)' ($($eligiblePrincipal.type))."
    $ownerRoleDefinitionId = if ($activationScope -like '/providers/Microsoft.Management/managementGroups/*') {
        "/providers/Microsoft.Authorization/roleDefinitions/$pimOwnerRoleDefinitionGuid"
    }
    else {
        "$activationScope/providers/Microsoft.Authorization/roleDefinitions/$pimOwnerRoleDefinitionGuid"
    }

    if (-not $PSCmdlet.ShouldProcess($activationScope, 'Activate eligible PIM Owner role for eight hours')) {
        if ($WhatIfPreference) {
            Write-Host 'Owner activation skipped because WhatIf is enabled.'
            return
        }
        throw 'Owner activation was cancelled.'
    }

    $requestId = [guid]::NewGuid().ToString()
    $requestUrl = "https://management.azure.com$activationScope/providers/Microsoft.Authorization/roleAssignmentScheduleRequests/$requestId`?api-version=2020-10-01"
    $requestBody = @{
        properties = @{
            principalId                       = $principal.id
            roleDefinitionId                 = $ownerRoleDefinitionId
            requestType                      = 'SelfActivate'
            linkedRoleEligibilityScheduleId  = $eligibility.properties.roleEligibilityScheduleId
            justification                    = $Justification
            scheduleInfo                     = @{
                startDateTime = [DateTimeOffset]::UtcNow.ToString('o')
                expiration    = @{
                    type     = 'AfterDuration'
                    duration = 'PT8H'
                }
            }
        }
    } | ConvertTo-Json -Depth 10 -Compress

    Write-Host "Activating PIM Owner for '$($principal.userPrincipalName)' on subscription '$($Account.name)'."
    try {
        $activation = Invoke-PimWithRetry `
            -Operation 'Activate the eligible PIM Owner assignment' `
            -ScriptBlock { Invoke-AzRestJson -Method 'put' -Url $requestUrl -Body $requestBody }
    }
    catch {
        if ($_.Exception.Message -notmatch 'RoleAssignmentExists|already exists') {
            throw
        }

        Write-Host 'PIM Owner activation already exists; waiting for it to become effective.'
        $activation = [pscustomobject]@{
            properties = [pscustomobject]@{
                status = 'Granted'
            }
        }
    }

    for ($attempt = 1; $attempt -le 120; $attempt++) {
        $status = $activation.properties.status
        if ($status -in @('Denied', 'Failed', 'Canceled', 'Revoked', 'TimedOut', 'PendingApproval')) {
            throw "PIM Owner activation request '$requestId' cannot complete automatically. Status: '$status'."
        }
        if ($status -in @('Granted', 'Provisioned') -and
            (Test-PimSubscriptionOwner -SubscriptionId $Account.id -PrincipalId $principal.id)) {
            Write-Host 'PIM Owner activation is effective.'
            return
        }

        Start-Sleep -Seconds 5
        try {
            $activation = Invoke-PimWithRetry `
                -Operation 'Read PIM Owner activation status' `
                -ScriptBlock {
                    Invoke-AzJson -Arguments @(
                        'rest',
                        '--method', 'get',
                        '--url', $requestUrl
                    )
                }
        }
        catch {
            if ($_.Exception.Message -notmatch 'NotFound|Not Found|RoleAssignmentScheduleRequestNotFound') {
                throw
            }
        }
    }

    throw "PIM Owner activation request '$requestId' did not become effective within 10 minutes. Last status: '$($activation.properties.status)'."
}

Export-ModuleMember -Function Assert-PimSubscriptionOwner
