# <[Local authentication of an existing DPS]>

function Disable-AzIotDpsLocalAuth {
    <#
    .SYNOPSIS
    Disables local authentication (shared access keys) on an existing DPS, after granting its
    service API to Microsoft Entra principals.

    .DESCRIPTION
    For a DPS that outlives test runs, whose service-side consumers (enrollment writes,
    registration-state reads, cleanup) move from its keys to Microsoft Entra ID. Move them first:
    a consumer still using a key fails once this returns. Device attestation (symmetric key, X.509,
    TPM) is not affected.

    In order:

      * checks that ARM serves Microsoft.Devices/provisioningServices at the api-version that knows
        properties.disableLocalAuth (2026-11-01, or DPS_LOCAL_AUTH_API_VERSION), on the DPS's ARM
        host;
      * grants Device Provisioning Service Data Contributor on the DPS to the signed-in principal
        and to -DataPlaneServicePrincipalIds, and waits until the signed-in principal's grant works
        on the DPS service API;
      * sets properties.disableLocalAuth to true, writing the DPS back as read at that api-version,
        and reads it back.

    Idempotent: missing grants are added and a DPS already without local authentication is not
    written. Writing the DPS at an older api-version ('az iot dps update', 'az iot dps linked-hub
    create', ...) can turn local authentication back on; run this again after any such write.
    Enable-AzIotDpsLocalAuth reverts it. -WhatIf and -Confirm cover the grants and the write as one
    operation: without it, only reads are made.

    .PARAMETER ResourceGroup
    Resource group of the DPS.
    .PARAMETER DpsName
    Name of the DPS.
    .PARAMETER DataPlaneServicePrincipalIds
    Object ids of the service principals (pipeline service connections, managed identities) that
    call the DPS service API, besides the signed-in principal.

    .OUTPUTS
    An object with DpsName, DpsId, ServiceHostName, LocalAuthDisabled (as read at the end) and
    Changed (whether the DPS was written).

    .EXAMPLE
    Disable-AzIotDpsLocalAuth -ResourceGroup <rg> -DpsName <dps> -DataPlaneServicePrincipalIds <object id> -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)][string]$ResourceGroup,
        [Parameter(Mandatory = $true)][string]$DpsName,
        [string[]]$DataPlaneServicePrincipalIds = @()
    )

    # One decision for the grants and the write: a write without the grants would lock out the consumers.
    $Apply = $PSCmdlet.ShouldProcess($DpsName, "Grant Device Provisioning Service Data Contributor to the signed-in principal and $(@($DataPlaneServicePrincipalIds).Count) service principal(s), then set properties.disableLocalAuth to true")
    return Set-DpsLocalAuthDisabled -ResourceGroup $ResourceGroup -DpsName $DpsName -LocalAuthDisabled $true `
        -DataPlaneServicePrincipalIds $DataPlaneServicePrincipalIds -Apply $Apply
}

function Enable-AzIotDpsLocalAuth {
    <#
    .SYNOPSIS
    Enables local authentication (shared access keys) on an existing DPS again; reverts
    Disable-AzIotDpsLocalAuth.

    .DESCRIPTION
    Checks the api-version as Disable-AzIotDpsLocalAuth does, sets properties.disableLocalAuth to
    false and reads it back. A DPS with local authentication enabled is not written. Role
    assignments are kept: Microsoft Entra ID keeps working alongside the keys.

    .PARAMETER ResourceGroup
    Resource group of the DPS.
    .PARAMETER DpsName
    Name of the DPS.

    .OUTPUTS
    As Disable-AzIotDpsLocalAuth.

    .EXAMPLE
    Enable-AzIotDpsLocalAuth -ResourceGroup <rg> -DpsName <dps>
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)][string]$ResourceGroup,
        [Parameter(Mandatory = $true)][string]$DpsName
    )

    $Apply = $PSCmdlet.ShouldProcess($DpsName, 'Set properties.disableLocalAuth to false')
    return Set-DpsLocalAuthDisabled -ResourceGroup $ResourceGroup -DpsName $DpsName -LocalAuthDisabled $false -Apply $Apply
}

function Set-DpsLocalAuthDisabled {
    <#
    .SYNOPSIS
    Brings properties.disableLocalAuth of an existing DPS to -LocalAuthDisabled; see
    Disable-AzIotDpsLocalAuth.

    .PARAMETER Apply
    Whether to grant and write, as the caller's ShouldProcess decided; reads only otherwise.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ResourceGroup,
        [Parameter(Mandatory = $true)][string]$DpsName,
        [Parameter(Mandatory = $true)][bool]$LocalAuthDisabled,
        [string[]]$DataPlaneServicePrincipalIds = @(),
        [Parameter(Mandatory = $true)][bool]$Apply
    )

    # The caller's -WhatIf and -Confirm are in $Apply; they must not reach the temp files every read uses.
    $WhatIfPreference = $false
    $ConfirmPreference = 'None'

    $Dps = az iot dps show --name $DpsName --resource-group $ResourceGroup --only-show-errors | ConvertFrom-Json
    Stop-OnError -Step "Get Device Provisioning Service ($DpsName)"
    $ArmHost = Get-DpsArmHost -Location $Dps.location
    Assert-AzArmApiVersionAvailable -SubscriptionId $Dps.id.Split('/')[2] -ResourceTypes @(
        @{ Type = 'Microsoft.Devices/provisioningServices'; ApiVersion = $script:DpsLocalAuthApiVersion; ArmHost = $ArmHost; ResourceId = $Dps.id })
    $DpsUrl = "$ArmHost$($Dps.id)?api-version=$($script:DpsLocalAuthApiVersion)"

    if ($LocalAuthDisabled -and $Apply) {
        Grant-DpsDataContributor -DpsId $Dps.id -DpsName $DpsName -ResourceGroup $ResourceGroup -ServicePrincipalIds $DataPlaneServicePrincipalIds
    }

    $Current = (Invoke-AzRest -Url $DpsUrl).properties.disableLocalAuth -eq $true
    $Changed = $false
    if ($Current -eq $LocalAuthDisabled) {
        Write-Host "Device Provisioning Service $DpsName already has properties.disableLocalAuth $($LocalAuthDisabled.ToString().ToLowerInvariant())."
    } elseif ($Apply) {
        Update-AzArmResource -Url $DpsUrl -Step "Set properties.disableLocalAuth of $DpsName to $LocalAuthDisabled" `
            -Update { param($Resource) $Resource.properties.disableLocalAuth = $LocalAuthDisabled }.GetNewClosure() `
            -Condition { param($Resource) ($Resource.properties.disableLocalAuth -eq $true) -eq $LocalAuthDisabled }.GetNewClosure() | Out-Null
        $Changed = $true
        $Current = (Invoke-AzRest -Url $DpsUrl).properties.disableLocalAuth -eq $true
        if ($Current -ne $LocalAuthDisabled) {
            throw "Device Provisioning Service $DpsName still has properties.disableLocalAuth $($Current.ToString().ToLowerInvariant()) at api-version $($script:DpsLocalAuthApiVersion)."
        }
        Write-Host "Device Provisioning Service $DpsName now has properties.disableLocalAuth $($LocalAuthDisabled.ToString().ToLowerInvariant())."
    }

    Set-DpsServiceEndpoint -ResourceGroup $ResourceGroup -DpsName $DpsName -HostName $Dps.properties.serviceOperationsHostName -LocalAuthDisabled $Current
    return [pscustomobject]@{
        DpsName = $DpsName
        DpsId = $Dps.id
        ServiceHostName = $Dps.properties.serviceOperationsHostName
        LocalAuthDisabled = $Current
        Changed = $Changed
    }
}
