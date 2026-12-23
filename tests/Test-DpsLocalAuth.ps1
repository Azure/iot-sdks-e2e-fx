<#
.SYNOPSIS
Checks Disable-AzIotDpsLocalAuth and Enable-AzIotDpsLocalAuth on an existing DPS: the api-version
check on the DPS itself on its ARM host, the role grants and their probe before the write, the
write and its read-back, idempotence, -WhatIf (switch and inherited), a declined confirmation, and
rollback.

.DESCRIPTION
Provisions nothing and needs no credentials. `az` is replaced by a stub that records every call and
keeps the DPS as ARM would, so later reads see earlier writes.

.EXAMPLE
pwsh -NoProfile -File tests/Test-DpsLocalAuth.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$RepoRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $RepoRoot 'scripts/AzIotSdkTest/AzIotSdkTest.psd1') -Force
$Module = Get-Module AzIotSdkTest
& $Module {
    function script:Start-Sleep { }
    function script:Install-AzureIotCliExtension { }
    function script:Wait-AzRoleAssignment { }
}

$DpsId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/StubRg/providers/Microsoft.Devices/provisioningServices/stubdps'
$ArmHost = 'https://centraluseuap.management.azure.com'
$DpsDataContributor = 'dfce44e4-17b7-4bd1-a6d1-04996ec95633'

function global:Reset-Stub([bool]$LocalAuthDisabled = $false, [switch]$DropsDisableLocalAuth, [switch]$ApiVersionMissing) {
    $global:Stub = @{
        Calls = New-Object System.Collections.Generic.List[object]
        RoleAssignments = @()
        DropsDisableLocalAuth = [bool]$DropsDisableLocalAuth
        ApiVersionMissing = [bool]$ApiVersionMissing
        Dps = [ordered]@{
            id = $DpsId
            name = 'stubdps'
            location = 'centraluseuap'
            etag = 'etag-1'
            sku = @{ name = 'S1'; capacity = 1 }
            tags = @{ purpose = 'e2e' }
            properties = [ordered]@{
                provisioningState = 'Succeeded'
                serviceOperationsHostName = 'stubdps.azure-devices-provisioning.net'
                iotHubs = @(@{ connectionString = 'HostName=stubhub.azure-devices.net;SharedAccessKeyName=iothubowner;SharedAccessKey=****'; location = 'centraluseuap' })
                disableLocalAuth = $LocalAuthDisabled
            }
        }
    }
    & $Module { $script:DpsServiceEndpoints = @{} }
}

function global:az {
    $Argv = @($args | %{ $_ } | %{ "$_" })
    $Joined = $Argv -join ' '
    $Body = $null
    $BodyIndex = [array]::IndexOf($Argv, '--body')
    if ($BodyIndex -ge 0) { $Body = Get-Content -Raw -Path $Argv[$BodyIndex + 1].Substring(1) }
    $Headers = $null
    $HeadersIndex = [array]::IndexOf($Argv, '--headers')
    if ($HeadersIndex -ge 0) { $Headers = Get-Content -Raw -Path $Argv[$HeadersIndex + 1].Substring(1) }
    $global:Stub.Calls.Add([pscustomobject]@{ Line = $Joined; Body = $Body; Headers = $Headers })
    $global:LASTEXITCODE = 0
    function Opt([string]$Name) { $i = [array]::IndexOf($Argv, $Name); if ($i -ge 0) { $Argv[$i + 1] } }

    switch -Regex ($Joined) {
        '^account show' { return '{"id":"00000000-0000-0000-0000-000000000000","user":{"name":"stub","type":"user"}}' }
        '^account get-access-token' { return "e30.$([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"oid":"caller-oid"}')).TrimEnd('=')).sig" }
        '^iot dps show' { return (@{ id = $DpsId; location = 'centraluseuap'; properties = @{ serviceOperationsHostName = 'stubdps.azure-devices-provisioning.net' } } | ConvertTo-Json) }
        '^iot dps enrollment-group list' { return '[]' }
        '^role assignment list' { return '[]' }
        '^role assignment create' { $global:Stub.RoleAssignments += "$(Opt '--assignee-object-id')|$(Opt '--assignee-principal-type')|$(Opt '--role')|$(Opt '--scope')"; return '' }
        '^rest ' {
            $Url = Opt '--url'
            if ($Url -match '/subscriptions/[^/]+/providers/Microsoft\.Devices/provisioningServices\?') { throw "Subscription-wide DPS list: $Joined" }
            if ($global:Stub.ApiVersionMissing) {
                Write-Error -ErrorAction Continue "(NoRegisteredApiVersion) The api-version is not supported for the resource type."
                $global:LASTEXITCODE = 1
                return
            }
            if ((Opt '--method') -eq 'PUT') {
                $Written = $Body | ConvertFrom-Json
                $global:Stub.Dps.properties = ConvertTo-Json -Depth 20 $Written.properties | ConvertFrom-Json -AsHashtable
                if ($global:Stub.DropsDisableLocalAuth) { $global:Stub.Dps.properties.disableLocalAuth = $false }
                $global:Stub.Dps.properties.provisioningState = 'Succeeded'
                $global:Stub.Dps.etag = 'etag-2'
            }
            return (ConvertTo-Json -Depth 20 $global:Stub.Dps)
        }
        default { throw "Unexpected az call: $Joined" }
    }
}

$Problems = New-Object System.Collections.Generic.List[string]
function Assert([bool]$Condition, [string]$Message) { if (-not $Condition) { $Problems.Add($Message) } }
function Find-Calls([string]$Pattern) { @($Stub.Calls | ?{ $_.Line -match $Pattern }) }
function Get-CallIndex([string]$Pattern) { $Call = @(Find-Calls $Pattern)[0]; if ($Call) { $Stub.Calls.IndexOf($Call) } else { -1 } }
$PutPattern = "^rest --method PUT --url $([regex]::Escape("$ArmHost$DpsId"))\?api-version=2026-11-01 "
$ApiCheckPattern = "^rest --method GET --url $([regex]::Escape("$ArmHost$DpsId"))\?api-version=2026-11-01 "
$ProbePattern = '^iot dps enrollment-group list --dps-name stubdps --resource-group StubRg --auth-type login '

# Keys on: grants and probes, then one write at 2026-11-01 on the regional host that keeps the rest of the DPS.
Reset-Stub
$Result = Disable-AzIotDpsLocalAuth -ResourceGroup StubRg -DpsName stubdps -DataPlaneServicePrincipalIds pipeline-principal, pipeline-principal
$Puts = @(Find-Calls $PutPattern)
Assert ($Puts.Count -eq 1) "disable: expected one DPS write at api-version 2026-11-01 on $ArmHost, got: $((Find-Calls '^rest --method PUT').Line -join ' | ')"
if ($Puts.Count -eq 1) {
    $Written = $Puts[0].Body | ConvertFrom-Json
    Assert ($Written.properties.disableLocalAuth -eq $true -and $Written.sku.name -eq 'S1' -and $Written.tags.purpose -eq 'e2e' -and $Written.location -eq 'centraluseuap' -and $Written.properties.iotHubs.Count -eq 1) "disable: the write must set disableLocalAuth and keep the rest of the DPS: $($Puts[0].Body)"
    Assert ($Puts[0].Headers -match '"If-Match":\s*"etag-1"') "disable: the write must be conditional on the ETag read: $($Puts[0].Headers)"
}
Assert ((Get-CallIndex $ApiCheckPattern) -ge 0 -and (Get-CallIndex $ApiCheckPattern) -lt (Get-CallIndex '^role assignment create')) "disable: api-version 2026-11-01 must be checked on $ArmHost before anything is written."
Assert ($Stub.RoleAssignments.Count -eq 2 -and $Stub.RoleAssignments -contains "caller-oid|User|$DpsDataContributor|$DpsId" -and $Stub.RoleAssignments -contains "pipeline-principal|ServicePrincipal|$DpsDataContributor|$DpsId") "disable: Data Contributor must be granted once to the caller and once to each principal: $($Stub.RoleAssignments -join ', ')"
Assert ((Get-CallIndex $ProbePattern) -ge 0 -and (Get-CallIndex $ProbePattern) -lt (Get-CallIndex $PutPattern)) "disable: the grant must be probed with Entra ID before keys are turned off."
Assert (@(Find-Calls 'connection-string|listkeys|--auth-type key').Count -eq 0) "disable: no DPS key may be read."
Assert ($Result.LocalAuthDisabled -eq $true -and $Result.Changed -eq $true -and $Result.ServiceHostName -eq 'stubdps.azure-devices-provisioning.net' -and $Result.DpsId -eq $DpsId) "disable: unexpected result $($Result | ConvertTo-Json -Compress)"
$Endpoint = & $Module { Get-DpsServiceEndpoint -ResourceGroup StubRg -DpsName stubdps }
Assert ($Endpoint.LocalAuthDisabled -eq $true) "disable: later calls in the session must use Entra ID for the DPS."

# Run again: grants checked, nothing written.
$Stub.Calls.Clear()
$Result = Disable-AzIotDpsLocalAuth -ResourceGroup StubRg -DpsName stubdps
Assert (@(Find-Calls '^rest --method PUT').Count -eq 0 -and $Result.Changed -eq $false -and $Result.LocalAuthDisabled -eq $true) "rerun: a DPS without local authentication must not be written."
Assert (@(Find-Calls $ProbePattern).Count -eq 1) "rerun: grants must still be checked and probed."

# A write that loses disableLocalAuth fails the call.
Reset-Stub -DropsDisableLocalAuth
# The real wait polls for 30 minutes; this one checks once.
$OriginalWait = & $Module { ${function:Wait-AzProvisioningState} }
& $Module { function script:Wait-AzProvisioningState { param($Url, $Step, $TimeoutSeconds, $Condition) if (-not (& $Condition (Invoke-AzRest -Url $Url))) { throw "$Step did not show." } } }
$Thrown = $null
try { Disable-AzIotDpsLocalAuth -ResourceGroup StubRg -DpsName stubdps | Out-Null } catch { $Thrown = $_.Exception.Message }
& $Module { param($Original) ${function:script:Wait-AzProvisioningState} = $Original } $OriginalWait
Assert ("$Thrown" -match 'did not show' -and @(Find-Calls '^rest --method PUT').Count -ge 1) "dropped: expected a failure after the write, got '$Thrown'."

# ARM does not serve the api-version: nothing is granted or written.
Reset-Stub -ApiVersionMissing
$Thrown = $null
try { Disable-AzIotDpsLocalAuth -ResourceGroup StubRg -DpsName stubdps -DataPlaneServicePrincipalIds pipeline-principal | Out-Null } catch { $Thrown = $_.Exception.Message }
Assert ("$Thrown" -match 'api-version 2026-11-01 is not available' -and $Stub.RoleAssignments.Count -eq 0 -and @(Find-Calls '^rest --method PUT').Count -eq 0) "api-version: expected a refusal before any write, got '$Thrown'."

# -WhatIf: reads only.
Reset-Stub
$Result = Disable-AzIotDpsLocalAuth -ResourceGroup StubRg -DpsName stubdps -DataPlaneServicePrincipalIds pipeline-principal -WhatIf
Assert ($Stub.RoleAssignments.Count -eq 0 -and @(Find-Calls '^rest --method PUT|^iot dps enrollment-group').Count -eq 0 -and $Result.LocalAuthDisabled -eq $false -and $Result.Changed -eq $false) "whatif: nothing may be granted or written."

# WhatIf inherited from the session, without the switch: reads only. Module functions see the global
# preference, not the calling script's.
Reset-Stub
$global:WhatIfPreference = $true
try { $Result = Disable-AzIotDpsLocalAuth -ResourceGroup StubRg -DpsName stubdps -DataPlaneServicePrincipalIds pipeline-principal }
finally { $global:WhatIfPreference = $false }
Assert ($Stub.RoleAssignments.Count -eq 0 -and @(Find-Calls '^rest --method PUT|^iot dps enrollment-group').Count -eq 0 -and $Result.Changed -eq $false) "inherited whatif: nothing may be granted or written."

# Declined (-Confirm answered no): one decision covers grants and write, so neither happens.
Reset-Stub
$Result = & $Module { Set-DpsLocalAuthDisabled -ResourceGroup StubRg -DpsName stubdps -LocalAuthDisabled $true -DataPlaneServicePrincipalIds pipeline-principal -Apply $false }
Assert ($Stub.RoleAssignments.Count -eq 0 -and @(Find-Calls '^rest --method PUT|^iot dps enrollment-group').Count -eq 0 -and $Result.LocalAuthDisabled -eq $false) "declined: nothing may be granted or written."

# Rollback: keys back on, no grants.
Reset-Stub -LocalAuthDisabled $true
$Result = Enable-AzIotDpsLocalAuth -ResourceGroup StubRg -DpsName stubdps
$Puts = @(Find-Calls $PutPattern)
Assert ($Puts.Count -eq 1 -and ($Puts[0].Body | ConvertFrom-Json).properties.disableLocalAuth -eq $false) "enable: expected one write with disableLocalAuth false."
Assert ($Stub.RoleAssignments.Count -eq 0 -and @(Find-Calls $ProbePattern).Count -eq 0) "enable: nothing may be granted."
Assert ($Result.LocalAuthDisabled -eq $false -and $Result.Changed -eq $true) "enable: unexpected result $($Result | ConvertTo-Json -Compress)"
$Stub.Calls.Clear()
$Result = Enable-AzIotDpsLocalAuth -ResourceGroup StubRg -DpsName stubdps
Assert (@(Find-Calls '^rest --method PUT').Count -eq 0 -and $Result.Changed -eq $false) "enable-rerun: a DPS with local authentication must not be written."

if ($Problems.Count -gt 0) {
    $Problems | %{ Write-Host "FAIL: $_" }
    exit 1
}
Write-Host "OK: DPS local authentication switch."
# The stubbed az leaves LASTEXITCODE at 1 after its scripted failures; GitHub's pwsh step exits with it.
exit 0
