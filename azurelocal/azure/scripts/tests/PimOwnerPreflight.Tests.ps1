$modulePath = Join-Path (Split-Path $PSScriptRoot -Parent) 'PimOwnerPreflight.psm1'
Import-Module $modulePath -Force -ErrorAction Stop

InModuleScope PimOwnerPreflight {
    function New-TestOwnerSchedule {
        param(
            [AllowNull()] [object] $EndDateTime = [DateTimeOffset]::UtcNow.AddMinutes(30).ToString('o'),
            [string] $Scope = '/subscriptions/test-subscription'
        )

        [pscustomobject]@{
            properties = [pscustomobject]@{
                principalId              = 'test-user'
                roleDefinitionId         = "$Scope/providers/Microsoft.Authorization/roleDefinitions/$pimOwnerRoleDefinitionGuid"
                roleAssignmentScheduleId = "$Scope/providers/Microsoft.Authorization/roleAssignmentSchedules/test-schedule"
                scope                    = $Scope
                status                   = 'Provisioned'
                startDateTime            = [DateTimeOffset]::UtcNow.AddHours(-1).ToString('o')
                endDateTime              = $EndDateTime
            }
        }
    }

    Describe 'Shared PIM Owner preflight' {
        BeforeEach {
            $script:account = [pscustomobject]@{ id = 'test-subscription'; name = 'Test subscription' }
            $script:schedule = New-TestOwnerSchedule
            $script:request = $null
            $script:requestUrl = $null
            $script:requestStatus = 'Provisioned'
            $script:scheduleReads = 0
            $script:applyExtension = $true
            Mock Get-PimSignedInPrincipal {
                [pscustomobject]@{ id = 'test-user'; userPrincipalName = 'user@example.test' }
            }
            Mock Test-PimSubscriptionOwner { $true }
            Mock Start-Sleep {}
            Mock Invoke-AzJson {
                param($Arguments)
                if ($Arguments -contains '--url' -and ($Arguments -join ' ') -match 'roleAssignmentScheduleInstances') {
                    $script:scheduleReads++
                    return [pscustomobject]@{ value = @($script:schedule); nextLink = $null }
                }
                if ($Arguments -contains '--url' -and ($Arguments -join ' ') -match 'roleAssignmentScheduleRequests') {
                    if ($script:applyExtension -and $script:request.requestType -eq 'SelfExtend') {
                        $script:schedule.properties.endDateTime = $script:request.scheduleInfo.expiration.endDateTime
                    }
                    return [pscustomobject]@{ properties = [pscustomobject]@{ status = 'Provisioned' } }
                }
                throw "Unexpected Azure CLI call: $($Arguments -join ' ')"
            }
            Mock Invoke-AzRestJson {
                param($Method, $Url, $Body)
                $script:request = ($Body | ConvertFrom-Json).properties
                $script:requestUrl = $Url
                [pscustomobject]@{ properties = [pscustomobject]@{ status = $script:requestStatus } }
            }
        }

        It 'extends an expiring assignment to two hours from now and verifies the updated expiration' {
            $script:schedule = New-TestOwnerSchedule -EndDateTime ([DateTimeOffset]::UtcNow.AddMinutes(119).ToString('o'))
            $before = [DateTimeOffset]::UtcNow.AddHours(2)
            Assert-PimSubscriptionOwner -Account $account -Justification 'Test extension'
            $after = [DateTimeOffset]::UtcNow.AddHours(2)

            $request.requestType | Should Be 'SelfExtend'
            $request.targetRoleAssignmentScheduleId | Should Be $schedule.properties.roleAssignmentScheduleId
            $request.principalId | Should Be 'test-user'
            $request.justification | Should Be 'Test extension'
            $request.scheduleInfo.expiration.type | Should Be 'AfterDateTime'
            $end = [DateTimeOffset] $request.scheduleInfo.expiration.endDateTime
            ($end -ge $before -and $end -le $after) | Should Be $true
            ($script:scheduleReads -ge 3) | Should Be $true
            Assert-MockCalled Start-Sleep -Times 1 -Exactly -Scope It
        }

        It 'does not extend an assignment with more than two hours remaining' {
            $script:schedule = New-TestOwnerSchedule -EndDateTime ([DateTimeOffset]::UtcNow.AddMinutes(121).ToString('o'))
            Assert-PimSubscriptionOwner -Account $account -Justification 'Test'
            Assert-MockCalled Invoke-AzRestJson -Times 0 -Exactly -Scope It
        }

        It 'does not extend permanent Owner access' {
            $script:schedule = New-TestOwnerSchedule -EndDateTime $null
            Assert-PimSubscriptionOwner -Account $account -Justification 'Test'
            Assert-MockCalled Invoke-AzRestJson -Times 0 -Exactly -Scope It
        }

        It 'preserves ordinary RBAC Owner access with no PIM schedule' {
            $script:schedule = $null
            Assert-PimSubscriptionOwner -Account $account -Justification 'Test'
            Assert-MockCalled Invoke-AzRestJson -Times 0 -Exactly -Scope It
        }

        It 'honors WhatIf without submitting an extension' {
            Assert-PimSubscriptionOwner -Account $account -Justification 'Test' -WhatIf
            Assert-MockCalled Invoke-AzRestJson -Times 0 -Exactly -Scope It
        }

        It 'extends inherited management-group access at its original scope' {
            $scope = '/providers/Microsoft.Management/managementGroups/test-management-group'
            $script:schedule = New-TestOwnerSchedule -Scope $scope
            Assert-PimSubscriptionOwner -Account $account -Justification 'Test'
            $requestUrl.StartsWith("https://management.azure.com$scope/providers/Microsoft.Authorization/roleAssignmentScheduleRequests/") | Should Be $true
            $request.targetRoleAssignmentScheduleId | Should Be $schedule.properties.roleAssignmentScheduleId
        }

        It 'surfaces approval requirements instead of continuing with expiring access' {
            $script:requestStatus = 'PendingApproval'
            { Assert-PimSubscriptionOwner -Account $account -Justification 'Test' } | Should Throw 'PendingApproval'
        }

        It 'surfaces policy rejection' {
            Mock Invoke-AzRestJson { throw 'RoleAssignmentRequestPolicyValidationFailed' }
            { Assert-PimSubscriptionOwner -Account $account -Justification 'Test' } | Should Throw 'RoleAssignmentRequestPolicyValidationFailed'
        }

        It 'does not silently ignore failures to read the expiration' {
            Mock Invoke-AzJson { throw 'AuthorizationFailed reading PIM schedules' }
            { Assert-PimSubscriptionOwner -Account $account -Justification 'Test' } | Should Throw 'AuthorizationFailed'
            Assert-MockCalled Invoke-AzRestJson -Times 0 -Exactly -Scope It
        }

        It 'does not try to self-extend another principal or group assignment' {
            $script:schedule.properties.principalId = 'test-group'
            { Assert-PimSubscriptionOwner -Account $account -Justification 'Test' } | Should Throw 'belongs to a group'
            Assert-MockCalled Invoke-AzRestJson -Times 0 -Exactly -Scope It
        }

        It 'does not mistake existing Owner access for a successful extension' {
            $script:applyExtension = $false
            { Assert-PimSubscriptionOwner -Account $account -Justification 'Test' } | Should Throw 'did not become effective'
        }

        It 'preserves eight-hour activation when Owner is inactive' {
            Mock Test-PimSubscriptionOwner { $null -ne $script:request }
            Mock Invoke-AzJson {
                [pscustomobject]@{
                    value = @([pscustomobject]@{
                        properties = [pscustomobject]@{
                            scope = '/subscriptions/test-subscription'
                            roleDefinitionId = "/subscriptions/test-subscription/providers/Microsoft.Authorization/roleDefinitions/$pimOwnerRoleDefinitionGuid"
                            roleEligibilityScheduleId = 'test-eligibility'
                            memberType = 'Direct'
                            expandedProperties = [pscustomobject]@{
                                principal = [pscustomobject]@{ id = 'test-user'; displayName = 'Test user'; type = 'User' }
                            }
                        }
                    })
                }
            }
            Assert-PimSubscriptionOwner -Account $account -Justification 'Test activation'
            $request.requestType | Should Be 'SelfActivate'
            $request.linkedRoleEligibilityScheduleId | Should Be 'test-eligibility'
            $request.scheduleInfo.expiration.duration | Should Be 'PT8H'
        }
    }

    Describe 'PIM Owner schedule discovery' {
        It 'follows pagination and ignores expired, future, non-Owner and child-scope assignments' {
            $script:page = 0
            $script:validSchedule = New-TestOwnerSchedule
            $script:expiredSchedule = New-TestOwnerSchedule -EndDateTime ([DateTimeOffset]::UtcNow.AddMinutes(-1).ToString('o'))
            $script:futureSchedule = New-TestOwnerSchedule
            $script:futureSchedule.properties.startDateTime = [DateTimeOffset]::UtcNow.AddHours(1).ToString('o')
            $script:childSchedule = New-TestOwnerSchedule -Scope '/subscriptions/test-subscription/resourceGroups/child'
            $script:otherRole = New-TestOwnerSchedule
            $script:otherRole.properties.roleDefinitionId = '/providers/Microsoft.Authorization/roleDefinitions/other-role'
            Mock Invoke-AzJson {
                $script:page++
                if ($script:page -eq 1) {
                    return [pscustomobject]@{
                        value = @($script:expiredSchedule, $script:futureSchedule, $script:childSchedule, $script:otherRole)
                        nextLink = 'https://management.azure.com/next-page'
                    }
                }
                [pscustomobject]@{ value = @($script:validSchedule); nextLink = $null }
            }

            $schedules = @(Get-PimOwnerScheduleInstances -SubscriptionId 'test-subscription' -PrincipalId 'test-user')
            $schedules.Count | Should Be 1
            $script:page | Should Be 2
        }
    }
}
