#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '6.0.0' }

BeforeAll {
    . (Join-Path $PSScriptRoot 'Remove-MpeConnection.ps1')

    # Function stubs (to be mocked):
    function Get-AzResourceGroup { param($Name) }
    function Remove-AzPrivateEndpointConnection { param($ResourceId, [switch]$Force) }
    function Remove-MPE { param($SourceResourceName, $MpeName) }

    function New-TestConnection {
        param([string]$PrivateEndpointName = 'synw-myapp-core-dev.mpe-sa-blob')
        [pscustomobject]@{
            Id              = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-myapp-core-dev/providers/Microsoft.Storage/storageAccounts/stmyappcoredev/privateEndpointConnections/conn-1'
            PrivateEndpoint = [pscustomobject]@{
                Id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-managed/providers/Microsoft.Network/privateEndpoints/$PrivateEndpointName"
            }
        }
    }
}

Describe 'Remove-MpeConnection' {

    BeforeEach {
        Mock Write-Host {}
        Mock Remove-AzPrivateEndpointConnection {}
        Mock Remove-MPE {}
        Mock Get-AzResourceGroup { [pscustomobject]@{ ResourceGroupName = 'rg-myapp-core-dev' } }
    }

    Context 'Resource group check' {
        It 'throws and removes nothing when the resource group is not available' {
            Mock Get-AzResourceGroup {}

            { Remove-MpeConnection -ResourceGroupName 'rg-missing' -MPEConnection (New-TestConnection) } | Should -Throw
            Should -Invoke Remove-AzPrivateEndpointConnection -Times 0 -Exactly
            Should -Invoke Remove-MPE -Times 0 -Exactly
        }
    }

    Context 'Private endpoint name parsing' {
        It 'throws and removes nothing when the private endpoint name has no "." separator' {
            $conn = New-TestConnection -PrivateEndpointName 'synw-myapp-core-dev'

            { Remove-MpeConnection -ResourceGroupName 'rg-myapp-core-dev' -MPEConnection $conn } | Should -Throw
            Should -Invoke Remove-AzPrivateEndpointConnection -Times 0 -Exactly
        }

        It 'throws and removes nothing when the private endpoint is missing' {
            $conn = New-TestConnection
            $conn.PrivateEndpoint = $null

            { Remove-MpeConnection -ResourceGroupName 'rg-myapp-core-dev' -MPEConnection $conn } | Should -Throw
            Should -Invoke Remove-AzPrivateEndpointConnection -Times 0 -Exactly
        }
    }

    Context 'Removal' {
        It 'removes the private endpoint connection by its resource ID' {
            $conn = New-TestConnection

            Remove-MpeConnection -ResourceGroupName 'rg-myapp-core-dev' -MPEConnection $conn -SkipMpeRemoval

            Should -Invoke Remove-AzPrivateEndpointConnection -Times 1 -Exactly -ParameterFilter {
                $ResourceId -eq $conn.Id -and $Force
            }
        }

        It 'does not remove the MPE when -SkipMpeRemoval is set' {
            Remove-MpeConnection -ResourceGroupName 'rg-myapp-core-dev' -MPEConnection (New-TestConnection) -SkipMpeRemoval

            Should -Invoke Remove-MPE -Times 0 -Exactly
        }

        It 'removes the MPE on the source resource when -SkipMpeRemoval is not set' {
            Remove-MpeConnection -ResourceGroupName 'rg-myapp-core-dev' -MPEConnection (New-TestConnection)

            Should -Invoke Remove-MPE -Times 1 -Exactly -ParameterFilter {
                $SourceResourceName -eq 'synw-myapp-core-dev' -and $MpeName -eq 'mpe-mympe'
            }
        }
    }
}
