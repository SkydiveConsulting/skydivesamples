#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '6.0.0' }

BeforeAll {
    . (Join-Path $PSScriptRoot 'Remove-BadSynapseMpeConnections.ps1')

    # Function stubs (to be mocked):
    function Get-AzSynapseWorkspace {}
    function Get-AzSynapseManagedPrivateEndpoint { param($WorkspaceName) }
    function Remove-MPE { param($SourceResourceName, $MpeName) }

    function New-TestMpe {
        param(
            [string]$Name,
            [string]$ConnectionStatus = 'Approved',
            [string]$ProvisioningState = 'Succeeded'
        )
        [pscustomobject]@{
            Name       = $Name
            Properties = [pscustomobject]@{
                ProvisioningState = $ProvisioningState
                ConnectionState   = [pscustomobject]@{ Status = $ConnectionStatus }
            }
        }
    }
}

Describe 'Remove-BadSynapseMpeConnections' {

    BeforeEach {
        Mock Write-Host {}
        Mock Remove-MPE {}
        Mock Get-AzSynapseManagedPrivateEndpoint {}
        Mock Get-AzSynapseWorkspace {
            [pscustomobject]@{ Name = 'synw-myapp-core-dev'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-myapp-core-dev/providers/Microsoft.Synapse/workspaces/synw-myapp-core-dev' }
            [pscustomobject]@{ Name = 'synw-myapp-myworkspacename';   Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-myapp-workspace-dev/providers/Microsoft.Synapse/workspaces/synw-myapp-myworkspacename' }
        }
    }

    Context 'EnvType selection' {
        It 'throws on an invalid EnvType' {
            { Remove-BadSynapseMpeConnections -EnvType 'prod' } | Should -Throw '*EnvType = "prod" is invalid*'
            Should -Invoke Get-AzSynapseWorkspace -Times 0 -Exactly
        }

        It 'only queries workspaces in rg-myapp-core-* for EnvType core' {
            Remove-BadSynapseMpeConnections -EnvType 'core'

            Should -Invoke Get-AzSynapseManagedPrivateEndpoint -Times 1 -Exactly
            Should -Invoke Get-AzSynapseManagedPrivateEndpoint -Times 1 -Exactly -ParameterFilter { $WorkspaceName -eq 'synw-myapp-core-dev' }
        }

        It 'only queries workspaces in rg-myapp-workspace-* for EnvType workspaces' {
            Remove-BadSynapseMpeConnections -EnvType 'workspaces'

            Should -Invoke Get-AzSynapseManagedPrivateEndpoint -Times 1 -Exactly
            Should -Invoke Get-AzSynapseManagedPrivateEndpoint -Times 1 -Exactly -ParameterFilter { $WorkspaceName -eq 'synw-myapp-myworkspacename' }
        }
    }

    Context 'Filtering and removal with default states' {
        It 'removes an MPE with connection status <Status>' -ForEach @(
            @{ Status = 'Disconnected' }
            @{ Status = 'Rejected' }
        ) {
            Mock Get-AzSynapseManagedPrivateEndpoint { New-TestMpe -Name 'mpe-bad' -ConnectionStatus $Status }

            Remove-BadSynapseMpeConnections -EnvType 'core'

            Should -Invoke Remove-MPE -Times 1 -Exactly -ParameterFilter {
                $SourceResourceName -eq 'synw-myapp-core-dev' -and $MpeName -eq 'mpe-bad'
            }
        }

        It 'removes an MPE with provisioning state Failed' {
            Mock Get-AzSynapseManagedPrivateEndpoint { New-TestMpe -Name 'mpe-failed' -ProvisioningState 'Failed' }

            Remove-BadSynapseMpeConnections -EnvType 'core'

            Should -Invoke Remove-MPE -Times 1 -Exactly -ParameterFilter {
                $SourceResourceName -eq 'synw-myapp-core-dev' -and $MpeName -eq 'mpe-failed'
            }
        }

        It 'does not remove healthy MPEs' {
            Mock Get-AzSynapseManagedPrivateEndpoint {
                New-TestMpe -Name 'mpe-ok'
                New-TestMpe -Name 'mpe-pending' -ConnectionStatus 'Pending'
            }

            Remove-BadSynapseMpeConnections -EnvType 'core'

            Should -Invoke Remove-MPE -Times 0 -Exactly
            Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { $Object -eq "No MPEs found.`n" }
        }
    }
}
