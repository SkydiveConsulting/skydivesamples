#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '6.0.0' }

BeforeAll {
    . (Join-Path $PSScriptRoot 'Remove-Mpe.ps1')

    # Function stubs (to be mocked):
    function Remove-AzSynapseManagedPrivateEndpoint { param($WorkspaceName, $Name, [switch]$Force) }
    function Get-AzResource { param($Name) }
    function Remove-AzResource { param($ResourceId, [switch]$Force) }

    $script:AdfId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-myapp-core-dev/providers/Microsoft.DataFactory/factories/adf-myapp-core-dev'
}

Describe 'Remove-MPE' {

    BeforeEach {
        Mock Write-Host {}
        Mock Remove-AzSynapseManagedPrivateEndpoint {}
        Mock Remove-AzResource {}
        Mock Get-AzResource {
            [pscustomobject]@{ Id = $script:AdfId; ResourceType = 'Microsoft.DataFactory/factories' }
        }
    }

    Context 'Parameter validation' {
        It 'throws when SourceResourceName is empty' {
            { Remove-MPE -SourceResourceName '' -MpeName 'mpe-testmpe' } | Should -Throw
        }

        It 'throws when MpeName is empty' {
            { Remove-MPE -SourceResourceName 'synw-myapp-core-dev' -MpeName '' } | Should -Throw
        }
    }

    Context 'Synapse workspace (synw- prefix)' {
        It 'removes the Synapse MPE' {
            Remove-MPE -SourceResourceName 'synw-myapp-core-dev' -MpeName 'mpe-testmpe'

            Should -Invoke Remove-AzSynapseManagedPrivateEndpoint -Times 1 -Exactly -ParameterFilter {
                $WorkspaceName -eq 'synw-myapp-core-dev' -and $Name -eq 'mpe-testmpe' -and $Force
            }
        }

        It 'does not touch the ADF code path' {
            Remove-MPE -SourceResourceName 'synw-myapp-core-dev' -MpeName 'mpe-testmpe'

            Should -Invoke Get-AzResource -Times 0 -Exactly
            Should -Invoke Remove-AzResource -Times 0 -Exactly
        }
    }

    Context 'Data Factory (adf-myapp- prefix)' {
        It 'removes the MPE under the Data Factory''s default managed VNet' {
            Remove-MPE -SourceResourceName 'adf-myapp-core-dev' -MpeName 'mpe-testmpe'

            Should -Invoke Get-AzResource -Times 1 -Exactly -ParameterFilter { $Name -eq 'adf-myapp-core-dev' }
            Should -Invoke Remove-AzResource -Times 1 -Exactly -ParameterFilter {
                $ResourceId -eq "$($script:AdfId)/managedVirtualNetworks/default/managedPrivateEndpoints/mpe-testmpe" -and $Force
            }
        }

        It 'does not touch the Synapse code path' {
            Remove-MPE -SourceResourceName 'adf-myapp-core-dev' -MpeName 'mpe-testmpe'

            Should -Invoke Remove-AzSynapseManagedPrivateEndpoint -Times 0 -Exactly
        }

        It 'throws and removes nothing when the resource is not a Data Factory resource' {
            Mock Get-AzResource {
                [pscustomobject]@{ Id = $script:AdfId; ResourceType = 'Microsoft.Storage/storageAccounts' }
            }

            { Remove-MPE -SourceResourceName 'adf-myapp-core-dev' -MpeName 'mpe-testmpe' } |
                Should -Throw '*Microsoft.DataFactory/factories*'
            Should -Invoke Remove-AzResource -Times 0 -Exactly
        }
    }

    Context 'Resource prefix not one of ADF or Synapse' {
        It 'removes nothing' {
            Remove-MPE -SourceResourceName 'kv-myapp-core-dev' -MpeName 'mpe-testmpe'

            Should -Invoke Remove-AzSynapseManagedPrivateEndpoint -Times 0 -Exactly
            Should -Invoke Get-AzResource -Times 0 -Exactly
            Should -Invoke Remove-AzResource -Times 0 -Exactly
        }
    }
}
