#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '6.0.0' }

BeforeAll {
    . (Join-Path $PSScriptRoot 'Remove-PendingMpeConnections.ps1')

    # Function stubs (to be mocked):
    function Get-AzResourceGroup { param($Name) }
    function Get-MPEByStatus { param($Status, $ResourceGroupName) }
    function Remove-MpeConnection { param($ResourceGroupName, $MPEConnection, [switch]$SkipMpeRemoval) }

    function New-TestConnection {
        param([string]$Name, [string]$Status = 'Pending')
        [pscustomobject]@{
            Id                                = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-myapp-core-dev/providers/Microsoft.Storage/storageAccounts/stmyapp/privateEndpointConnections/$Name"
            PrivateLinkServiceConnectionState = [pscustomobject]@{ Status = $Status }
        }
    }
}

Describe 'Remove-PendingMpeConnections' {

    BeforeEach {
        Mock Write-Host {}
        Mock Remove-MpeConnection {}
        Mock Get-MPEByStatus {}
        Mock Get-AzResourceGroup {
            [pscustomobject]@{ ResourceGroupName = 'rg-myapp-core-dev' }
            [pscustomobject]@{ ResourceGroupName = 'rg-myapp-myworkspacename' }
        }
    }

    Context 'EnvType selection' {
        It 'throws on an invalid EnvType' {
            { Remove-PendingMpeConnections -EnvType 'MyInvalidEnvType' } | Should -Throw
            Should -Invoke Get-AzResourceGroup -Times 0 -Exactly
        }

        It 'only queries core resource groups for EnvType core' {
            Remove-PendingMpeConnections -EnvType 'core'

            Should -Invoke Get-MPEByStatus -Times 1 -Exactly
            Should -Invoke Get-MPEByStatus -Times 1 -Exactly -ParameterFilter {
                $Status -eq 'Pending' -and $ResourceGroupName -eq 'rg-myapp-core-dev'
            }
        }

        It 'only queries workspace resource groups for EnvType workspaces' {
            Remove-PendingMpeConnections -EnvType 'workspaces'

            Should -Invoke Get-MPEByStatus -Times 1 -Exactly
            Should -Invoke Get-MPEByStatus -Times 1 -Exactly -ParameterFilter {
                $Status -eq 'Pending' -and $ResourceGroupName -eq 'rg-myapp-myworkspacename'
            }
        }
    }

    Context 'Removal' {
        It 'removes a pending connection without removing the MPE' {
            Mock Get-MPEByStatus { New-TestConnection -Name 'conn-1' }

            Remove-PendingMpeConnections -EnvType 'core'

            Should -Invoke Remove-MpeConnection -Times 1 -Exactly -ParameterFilter {
                $ResourceGroupName -eq 'rg-myapp-core-dev' -and
                $MPEConnection.Id -like '*/conn-1' -and
                $SkipMpeRemoval.IsPresent
            }
        }

        It 'removes every pending connection and skips any that are not pending' {
            Mock Get-MPEByStatus {
                New-TestConnection -Name 'conn-1'
                New-TestConnection -Name 'conn-2'
                New-TestConnection -Name 'conn-3' -Status 'Approved'
            }

            Remove-PendingMpeConnections -EnvType 'core'

            Should -Invoke Remove-MpeConnection -Times 2 -Exactly
            Should -Invoke Remove-MpeConnection -Times 0 -Exactly -ParameterFilter { $MPEConnection.Id -like '*/conn-3' }
        }
    }
}
