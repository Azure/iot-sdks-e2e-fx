<#
.SYNOPSIS
Drives New-AzIotMqttv5TestEnvironment with `az` stubbed, and checks the MQTT v5 hub and DPS it
creates, that it checks the ARM api-versions first, that it never calls 'az iot hub', that a topic group
dropped by the ADR link is restored, that telemetry routing to an Event Hub goes through one ARM write,
the symmetric-key enrollment group linked to the ADR policy, and the environment it returns.

.DESCRIPTION
Provisions nothing and needs no credentials. `az` is replaced by a stub that records every call and
keeps each ARM resource written through 'az rest', so later reads see earlier writes, as a full-body
PUT would leave them.

.EXAMPLE
pwsh -NoProfile -File tests/Test-Mqttv5Provisioning.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$RepoRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $RepoRoot 'scripts/AzIotSdkTest/AzIotSdkTest.psd1') -Force
$Module = Get-Module AzIotSdkTest
# ADR and RBAC plumbing is out of scope here. The link is a full write of the hub, so the stub can
# drop the hub's topic groups the way that write can.
& $Module {
    function script:Start-Sleep { }
    function script:Install-AzureIotCliExtension { }
    function script:Wait-AzRoleAssignment { }
    function script:New-AdrNamespace { [pscustomobject]@{ id = '/adr'; identity = [pscustomobject]@{ principalId = 'adr-principal' } } }
    function script:New-AdrCertificateAuthority { }
    function script:Sync-DpsAdrConfiguration { }
    function script:Connect-AdrNamespace {
        param($NamespaceId, $Location, $IotHubId, $DpsId, $ExpectedPrincipalId)
        $global:Stub.Calls.Add([pscustomobject]@{ Line = '<Connect-AdrNamespace>'; Body = $null })
        if ($global:Stub.LinkDropsTopicGroups) {
            $Hub = $global:Stub.Resources[(Get-StubHubKey)]
            $Hub.properties.PSObject.Properties.Remove('mqttV5Settings')
        }
    }
}

function global:Get-StubKey([string]$Url) { ([uri]$Url).AbsolutePath.ToLowerInvariant().TrimEnd('/') }
function global:Get-StubHubKey { @($global:Stub.Resources.Keys | ?{ $_ -like '*/microsoft.devices/iothubs/*' -and $_ -notlike '*/consumergroups/*' })[0] }

function global:Reset-Stub([switch]$LinkDropsTopicGroups, [scriptblock]$ConcurrentHubChange, [switch]$AdrApiVersionUnavailable) {
    $global:Stub = @{
        Calls = New-Object System.Collections.Generic.List[object]
        Resources = @{}
        RoleAssignments = @()
        EventHubs = @()
        LinkDropsTopicGroups = [bool]$LinkDropsTopicGroups
        ConcurrentHubChange = $ConcurrentHubChange
        AdrApiVersionUnavailable = [bool]$AdrApiVersionUnavailable
        ETagCounter = 0
    }
}

function global:New-StubETag { $global:Stub.ETagCounter++; "`"stub-$($global:Stub.ETagCounter)`"" }

function global:az {
    $Argv = @($args | %{ "$_" })
    $Joined = $Argv -join ' '
    $Body = $null
    $BodyIndex = [array]::IndexOf($Argv, '--body')
    if ($BodyIndex -ge 0 -and $Argv[$BodyIndex + 1].StartsWith('@')) {
        $Body = Get-Content -Raw -Path $Argv[$BodyIndex + 1].Substring(1)
    }
    $IfMatch = $null
    $HeadersIndex = [array]::IndexOf($Argv, '--headers')
    if ($HeadersIndex -ge 0 -and $Argv[$HeadersIndex + 1].StartsWith('@')) {
        $IfMatch = (Get-Content -Raw -Path $Argv[$HeadersIndex + 1].Substring(1) | ConvertFrom-Json).'If-Match'
    }
    $global:Stub.Calls.Add([pscustomobject]@{ Line = $Joined; Body = $Body; IfMatch = $IfMatch })
    $global:LASTEXITCODE = 0
    function Opt([string]$Name) { $i = [array]::IndexOf($Argv, $Name); if ($i -ge 0) { $Argv[$i + 1] } }

    switch -Regex ($Joined) {
        '^account show --query id -o tsv' { return '00000000-0000-0000-0000-000000000000' }
        '^account show' { return '{"id":"00000000-0000-0000-0000-000000000000","user":{"name":"stub","type":"servicePrincipal"}}' }
        '^account get-access-token' { return "e30.$([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"oid":"caller-oid"}')).TrimEnd('=')).sig" }
        '^group exists' { return 'false' }
        '^rest ' {
            $Url = Opt '--url'
            $Method = Opt '--method'
            $Key = Get-StubKey $Url
            if ($global:Stub.AdrApiVersionUnavailable -and $Key -like '*/providers/microsoft.deviceregistry/namespaces') {
                Write-Error -ErrorAction Continue "(NoRegisteredProviderFound) No registered resource provider found for location 'eastus2euap' and API version '$(([uri]$Url).Query)'."
                $global:LASTEXITCODE = 1
                return
            }
            if ($Method -eq 'POST' -and $Key -like '*/listkeys') {
                return '{"value":[{"keyName":"service","primaryKey":"U0VSVklDRQ=="},{"keyName":"iothubowner","primaryKey":"T1dORVI="}]}'
            }
            if ($Method -eq 'PUT') {
                $Stored = $global:Stub.Resources[$Key]
                if ($IfMatch -and $Stored -and $global:Stub.ConcurrentHubChange) {
                    # Someone else writes the hub between this caller's read and write, once.
                    $Change = $global:Stub.ConcurrentHubChange
                    $global:Stub.ConcurrentHubChange = $null
                    & $Change $Stored
                    $Stored | Add-Member -Force etag (New-StubETag)
                }
                if ($IfMatch -and $Stored -and $Stored.etag -ne $IfMatch) {
                    Write-Error -ErrorAction Continue "(PreconditionFailed) The ETag '$IfMatch' does not match '$($Stored.etag)'."
                    $global:LASTEXITCODE = 1
                    return
                }
                $Resource = $Body | ConvertFrom-Json
                $Resource | Add-Member -Force id ([uri]$Url).AbsolutePath
                if ($null -eq $Resource.properties) { $Resource | Add-Member -Force properties ([pscustomobject]@{}) }
                $Resource.properties | Add-Member -Force provisioningState 'Succeeded'
                if ($Key -like '/enrollmentgroups/*') {
                    $Resource.attestation | Add-Member -Force symmetricKey ([pscustomobject]@{ primaryKey = 'R1JPVVBQUklNQVJZ'; secondaryKey = 'R1JPVVBTRUNPTkRBUlk=' })
                }
                if ($Key -like '*/provisioningservices/*') {
                    $Resource.properties | Add-Member -Force idScope '0ne00000000'
                    $Resource.properties | Add-Member -Force deviceProvisioningHostName 'global.azure-devices-provisioning.net'
                    $Resource.properties | Add-Member -Force serviceOperationsHostName 'stubdps.azure-devices-provisioning.net'
                }
                if ($Key -like '*/iothubs/*' -and $Key -notlike '*/consumergroups/*') {
                    # An MQTT v5 hub reports no hostName, and separate service and device host names.
                    $Resource | Add-Member -Force etag (New-StubETag)
                    $Resource.properties | Add-Member -Force state 'Active'
                    $Resource.properties | Add-Member -Force hostName ''
                    $Resource.properties | Add-Member -Force serviceHostName 'stubhub.service.azure-devices.net'
                    $Resource.properties | Add-Member -Force deviceHostName 'stubhub.device.azure-devices.net'
                    $Resource.properties | Add-Member -Force eventHubEndpoints ([pscustomobject]@{ events = [pscustomobject]@{
                        endpoint = 'sb://ihsuprodstub.servicebus.windows.net/'; path = 'stubhub'; partitionCount = 4 } })
                }
                if ($Resource.identity) {
                    # The principal id is the identity's, not the request's: it survives a full write.
                    $Previous = $global:Stub.Resources[$Key]
                    $PrincipalId = if ($Previous -and $Previous.identity.principalId) { $Previous.identity.principalId } else { "principal-$($Key.Split('/')[-1])" }
                    $Resource.identity | Add-Member -Force principalId $PrincipalId
                }
                $global:Stub.Resources[$Key] = $Resource
                return ($Resource | ConvertTo-Json -Depth 20)
            }
            if ($Key -like '*/consumergroups') {
                $Names = @('$Default') + @($global:Stub.Resources.Keys | ?{ $_ -like "$Key/*" } | %{ $global:Stub.Resources[$_].properties.name })
                return (@{ value = @($Names | %{ @{ name = $_ } }) } | ConvertTo-Json -Depth 5)
            }
            if ($global:Stub.Resources.ContainsKey($Key)) { return ($global:Stub.Resources[$Key] | ConvertTo-Json -Depth 20) }
            return '{"id":"/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/StubRg","properties":{"provisioningState":"Succeeded"}}'
        }
        '^eventhubs namespace create' { return "{`"name`":`"$(Opt '--name')`",`"serviceBusEndpoint`":`"https://$(Opt '--name').servicebus.windows.net:443/`"}" }
        '^eventhubs eventhub list' { return (ConvertTo-Json -Depth 5 -InputObject @($global:Stub.EventHubs)) }
        '^eventhubs eventhub create' {
            $EventHub = [pscustomobject]@{ name = (Opt '--name'); partitionCount = [int](Opt '--partition-count'); id = "/eh/$(Opt '--namespace-name')/$(Opt '--name')" }
            $global:Stub.EventHubs += $EventHub
            return ($EventHub | ConvertTo-Json)
        }
        '^eventhubs eventhub consumer-group list' { return '$Default' }
        '^role assignment list' { return '[]' }
        '^role assignment create' { $global:Stub.RoleAssignments += "$(Opt '--assignee-object-id')|$(Opt '--role')|$(Opt '--scope')"; return '' }
        '^iot dps connection-string show' { return 'HostName=stubdps.azure-devices-provisioning.net;SharedAccessKeyName=provisioningserviceowner;SharedAccessKey=RkFLRQ==' }
        default { return '' }
    }
}

$Problems = New-Object System.Collections.Generic.List[string]
function Assert([bool]$Condition, [string]$Message) { if (-not $Condition) { $Problems.Add($Message) } }
function Find-Calls([string]$Pattern) { @(for ($i = 0; $i -lt $Stub.Calls.Count; $i++) { if ($Stub.Calls[$i].Line -match $Pattern) { $i } }) }

$HubPutPattern = '^rest --method PUT --url https://management\.azure\.com/subscriptions/[^/]+/resourceGroups/StubRg/providers/Microsoft\.Devices/IotHubs/stubhub\?'
$DpsPutPattern = '^rest --method PUT --url https://eastus2euap\.management\.azure\.com/.*/provisioningServices/stubdps\?'
$EnvArgs = @{ ResourceGroup = 'StubRg'; IotHubName = 'stubhub'; DpsName = 'stubdps' }
$IotHubDataContributor = '4fc6c259-987e-4a07-842e-c321cc9d413f'
$EventHubsDataReceiver = 'a638d3c7-ab3a-418d-83e6-5f17a39d4fde'
$ResourceGroupPutPattern = '^rest --method PUT --url \S+/resourcegroups/StubRg\?'

# Everything on: a permanent environment with 2 hub units and a CI principal, local auth disabled,
# telemetry to an Event Hub, and a link that drops the topic groups.
Reset-Stub -LinkDropsTopicGroups
$Info = New-AzIotMqttv5TestEnvironment @EnvArgs -DisableLocalAuth -EventHubConsumerGroups e2e-0 -RouteTelemetryToEventHub -TelemetryEventHubConsumerGroups t-0 `
    -IotHubUnits 2 -DataPlaneServicePrincipalIds ci-principal -Permanent -DpsSymmKeyGroupEnrollmentDevices 2
$ResourceGroupPut = @(Find-Calls $ResourceGroupPutPattern)
Assert ($ResourceGroupPut.Count -eq 1 -and ($Stub.Calls[$ResourceGroupPut[0]].Body | ConvertFrom-Json).tags.AzIotSdkTestPermanent -eq 'true') "full: the resource group must be created tagged AzIotSdkTestPermanent=true."
Assert ($Stub.RoleAssignments -contains "ci-principal|$IotHubDataContributor|/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/StubRg/providers/Microsoft.Devices/IotHubs/stubhub") "full: the CI principal must be granted IoT Hub Data Contributor on the hub."
Assert (@($Stub.RoleAssignments | ?{ $_ -like "ci-principal|$EventHubsDataReceiver|/eh/*/telemetry" }).Count -eq 1) "full: the CI principal must be granted Azure Event Hubs Data Receiver on the telemetry Event Hub."
$Probes = @(Find-Calls '^rest --method GET --url \S+/subscriptions/[^/]+/providers/')
$ProbeUrls = @($Probes | %{ ($Stub.Calls[$_].Line -split ' ')[4] })
Assert ((@($ProbeUrls) -join ' ') -eq 'https://eastus2euap.management.azure.com/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Devices/provisioningServices?api-version=2026-03-01-preview https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Devices/IotHubs?api-version=2026-10-01-preview https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.DeviceRegistry/namespaces?api-version=2026-11-01-preview') "full: unexpected api-version checks: $($ProbeUrls -join ' | ')"
Assert ($Probes.Count -eq 3 -and $Probes[-1] -lt $ResourceGroupPut[0]) "full: the api-versions must be checked before the resource group is created."
Assert (@($Stub.RoleAssignments | ?{ $_ -like "caller-oid|$EventHubsDataReceiver|/eh/*/telemetry" }).Count -eq 1) "full: the caller must be granted Azure Event Hubs Data Receiver on the telemetry Event Hub."
$GroupPut = @(Find-Calls '^rest --method PUT --url https://stubdps\.azure-devices-provisioning\.net/enrollmentGroups/test-enrollment-sk-group\?api-version=2026-11-01 ')
$GroupBody = if ($GroupPut.Count -eq 1) { $Stub.Calls[$GroupPut[0]].Body | ConvertFrom-Json }
Assert ($GroupPut.Count -eq 1 -and $GroupBody.attestation.type -eq 'symmetricKey' -and $GroupBody.provisioningStatus -eq 'enabled') "full: expected one symmetric-key enrollment group PUT, got $($GroupPut.Count): $($GroupBody | ConvertTo-Json -Compress -Depth 5)"
Assert ($GroupBody.namespaceName -eq $Info.AdrPolicy.NamespaceName -and $GroupBody.certificateAuthorityName -eq $Info.AdrPolicy.CertificateAuthorityName -and $GroupBody.certificatePolicyName -eq $Info.AdrPolicy.CertificatePolicyName -and $Info.AdrPolicy.IsComplete()) "full: the symmetric-key enrollment group must reference the ADR certificate policy: $($GroupBody | ConvertTo-Json -Compress -Depth 5)"
$SkGroup = @($Info.Dps.Enrollments.GroupSymmetricKey)
Assert ($SkGroup.Count -eq 1 -and $SkGroup[0].Id -eq 'test-enrollment-sk-group' -and $SkGroup[0].PrimaryKey -eq 'R1JPVVBQUklNQVJZ' -and (@($SkGroup[0].Identities | %{ $_.Id }) -join ',') -eq 'group-prov-sk-0,group-prov-sk-1') "full: symmetric-key enrollment group info: $(@($SkGroup | %{ $_.ToHashtable() }) | ConvertTo-Json -Compress -Depth 4)"
$HubPuts = Find-Calls $HubPutPattern
$DpsPut = @(Find-Calls $DpsPutPattern)
$Link = @(Find-Calls '^<Connect-AdrNamespace>')
Assert ($DpsPut.Count -eq 1 -and $HubPuts.Count -ge 1 -and $DpsPut[0] -lt $HubPuts[0]) "full: the DPS PUT ($DpsPut) must precede the first hub PUT ($($HubPuts -join ','))."
Assert (@(Find-Calls '^iot hub ').Count -eq 0) "full: 'az iot hub' must not be called: $((Find-Calls '^iot hub ' | %{ $Stub.Calls[$_].Line }) -join ' | ')"
Assert (@(Find-Calls '^rest .*/IotHubs/stubhub[/?]' | ?{ $Stub.Calls[$_].Line -notmatch 'api-version=2026-10-01-preview' }).Count -eq 0) "full: every hub call must use api-version 2026-10-01-preview."
if ($HubPuts.Count -ge 1) {
    $Create = $Stub.Calls[$HubPuts[0]].Body | ConvertFrom-Json
    $Route = @($Create.properties.routing.routes)
    $Group = @($Create.properties.mqttV5Settings.topicGroups)
    Assert ($Create.sku.capacity -eq 2) "full: hub create body has $($Create.sku.capacity) unit(s), expected 2."
    Assert ($Create.sku.name -eq 'S1' -and $Create.identity.type -eq 'SystemAssigned' -and $Create.location -eq 'eastus2euap') "full: hub create body has sku '$($Create.sku.name)', identity '$($Create.identity.type)', location '$($Create.location)'."
    Assert ($Create.properties.connectionProfile -eq 'MqttV5' -and $Create.properties.disableLocalAuth -eq $true -and $Create.properties.minTlsVersion -eq '1.2') "full: hub create body: $($Stub.Calls[$HubPuts[0]].Body)"
    Assert ($Route.Count -eq 1 -and $Route[0].name -eq 'builtin-events' -and (@($Route[0].endpointNames) -join ',') -eq 'events' -and $Route[0].isEnabled -eq $true -and $Route[0].condition -eq 'true') "full: hub create body must route device messages to the built-in endpoint."
    Assert ($Group.Count -eq 1 -and $Group[0].topicGroupId -eq 'e2e' -and (@($Group[0].topicTemplates) -join ',') -eq 'e2e/{deviceId}/#,e2e/shared/#') "full: hub create body topic groups: $($Create.properties.mqttV5Settings | ConvertTo-Json -Compress -Depth 5)"
}
Assert ($Stub.RoleAssignments -contains "caller-oid|$IotHubDataContributor|/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/StubRg/providers/Microsoft.Devices/IotHubs/stubhub") "full: the caller must be granted IoT Hub Data Contributor on the hub."
Assert ($Link.Count -eq 1 -and $Link[0] -gt $HubPuts[0]) "full: the ADR link must follow the hub create."
Assert (@(Find-Calls '^rest --method PUT .*/eventHubEndpoints/events/ConsumerGroups/e2e-0\?api-version=2026-10-01-preview').Count -eq 1) "full: consumer group e2e-0 must be created through ARM."

# After the link: one write adds the telemetry endpoint and route, and one restores the topic groups.
$AfterLink = @($HubPuts | ?{ $_ -gt $Link[0] })
Assert ($AfterLink.Count -eq 2) "full: expected 2 hub PUTs after the link (telemetry, topic groups), got $($AfterLink.Count)."
if ($AfterLink.Count -eq 2) {
    $Telemetry = $Stub.Calls[$AfterLink[0]].Body
    $Restore = $Stub.Calls[$AfterLink[1]].Body
    # Raw JSON: a one-item list must still be a list when the hub read back is written again.
    Assert ($Telemetry -match '"eventHubs":\[\{' -and $Telemetry -match '"routes":\[\{' -and $Telemetry -match '"endpointNames":\["events"\]') "full: telemetry PUT body lost a list: $Telemetry"
    Assert ($Restore -match '"topicGroups":\[\{' -and $Restore -match '"topicTemplates":\["e2e/\{deviceId\}/#","e2e/shared/#"\]') "full: topic group PUT body: $Restore"
    $TelemetryHub = $Telemetry | ConvertFrom-Json
    $Endpoint = @($TelemetryHub.properties.routing.endpoints.eventHubs)
    Assert ($Endpoint.Count -eq 1 -and $Endpoint[0].name -eq 'telemetry' -and $Endpoint[0].authenticationType -eq 'identityBased' -and $Endpoint[0].endpointUri -match '^sb://ehns-.*\.servicebus\.windows\.net$' -and $Endpoint[0].entityPath -eq 'telemetry') "full: telemetry endpoint: $($Endpoint | ConvertTo-Json -Compress)"
    Assert ((@($TelemetryHub.properties.routing.routes | %{ $_.name }) -join ',') -eq 'builtin-events,telemetry') "full: routes after the telemetry PUT are '$(@($TelemetryHub.properties.routing.routes | %{ $_.name }) -join ',')'."
    Assert ($TelemetryHub.properties.connectionProfile -eq 'MqttV5' -and $null -eq $TelemetryHub.identity.principalId -and $TelemetryHub.identity.type -eq 'SystemAssigned') "full: telemetry PUT must keep the hub's settings and send the identity by type only."
}
Assert (@($AfterLink | ?{ $Stub.Calls[$_].IfMatch -notlike '"stub-*"' }).Count -eq 0) "full: every hub update must send If-Match with the ETag it read."
Assert ($null -eq $Stub.Calls[$HubPuts[0]].IfMatch) "full: the hub create must not send If-Match."
$Hub = $Stub.Resources[(Get-StubHubKey)]
Assert ((@($Hub.properties.mqttV5Settings.topicGroups | %{ $_.topicGroupId }) -join ',') -eq 'e2e' -and (@($Hub.properties.routing.routes | %{ $_.name }) -join ',') -eq 'builtin-events,telemetry') "full: final hub lost its topic group or routes."

Assert ($Info.IotHub.ConnectionProfile -eq 'MqttV5' -and $Info.IotHub.ServiceFqdn -eq 'stubhub.service.azure-devices.net' -and $Info.IotHub.DeviceFqdn -eq 'stubhub.device.azure-devices.net' -and $Info.IotHub.LocalAuthDisabled) "full: hub info: $($Info.IotHub.ToHashtable() | ConvertTo-Json -Compress -Depth 3)"
Assert ($Info.IotHub.ConnectionString -eq 'HostName=stubhub.service.azure-devices.net;SharedAccessKeyName=iothubowner;SharedAccessKey=T1dORVI=') "full: hub connection string is '$($Info.IotHub.ConnectionString)'."
Assert ($Info.IotHub.EventHub.ConnectionString -eq 'Endpoint=sb://ihsuprodstub.servicebus.windows.net/;SharedAccessKeyName=iothubowner;SharedAccessKey=T1dORVI=;EntityPath=stubhub') "full: built-in endpoint connection string is '$($Info.IotHub.EventHub.ConnectionString)'."
Assert ((@($Info.IotHub.EventHub.ConsumerGroups) -join ',') -eq '$Default,e2e-0' -and $Info.IotHub.EventHub.CompatibleName -eq 'stubhub' -and $Info.IotHub.EventHub.PartitionCount -eq 4) "full: built-in endpoint info: $($Info.IotHub.EventHub.ToHashtable() | ConvertTo-Json -Compress)"
Assert ($null -ne $Info.IotHub.TelemetryEventHub -and (@($Info.IotHub.TelemetryEventHub.ConsumerGroups) -join ',') -eq '$Default,t-0') "full: telemetry Event Hub info missing or wrong."
Assert ($Info.Dps.IdScope -eq '0ne00000000' -and $Info.Dps.ServiceFqdn -eq 'stubdps.azure-devices-provisioning.net' -and (@($Info.Dps.LinkedIotHubs) -join ',') -eq 'stubhub.service.azure-devices.net' -and $Info.Dps.ConnectionString -like 'HostName=stubdps.*') "full: DPS info: $($Info.Dps.ToHashtable() | ConvertTo-Json -Compress -Depth 3)"
Assert ($Info.AdrPolicy.NamespaceName -eq 'azure-adr-ns' -and $Info.AzureResourceGroup -eq 'StubRg') "full: ADR policy or resource group not returned."
$RoundTrip = & $Module { param($Json) [TestEnvironmentInfo]::FromJson($Json) } $Info.ToJson()
Assert ($RoundTrip.IotHub.ConnectionProfile -eq 'MqttV5' -and $RoundTrip.IotHub.ServiceFqdn -eq $Info.IotHub.ServiceFqdn -and $RoundTrip.IotHub.DeviceFqdn -eq $Info.IotHub.DeviceFqdn) "full: the MQTT v5 hub fields do not survive a JSON round trip."

# A concurrent hub change between read and write fails the write with 412; the retry reads it and keeps it.
Reset-Stub -LinkDropsTopicGroups -ConcurrentHubChange { param($Hub) $Hub | Add-Member -Force tags ([pscustomobject]@{ concurrent = 'kept' }) }
$Info = New-AzIotMqttv5TestEnvironment @EnvArgs
$Link = @(Find-Calls '^<Connect-AdrNamespace>')
$AfterLink = @(Find-Calls $HubPutPattern | ?{ $_ -gt $Link[0] })
$Hub = $Stub.Resources[(Get-StubHubKey)]
Assert ($AfterLink.Count -eq 2 -and $Stub.Calls[$AfterLink[0]].IfMatch -ne $Stub.Calls[$AfterLink[1]].IfMatch) "concurrent: expected a rejected write and a retry with the new ETag, got $($AfterLink.Count) PUTs."
Assert ($Hub.tags.concurrent -eq 'kept' -and (@($Hub.properties.mqttV5Settings.topicGroups | %{ $_.topicGroupId }) -join ',') -eq 'e2e') "concurrent: the retry must keep the concurrent change and restore the topic group."

# A conflicting route written between read and write is found on the fresh read and fails the update.
Reset-Stub -ConcurrentHubChange {
    param($Hub)
    $Hub.properties.routing.routes = @($Hub.properties.routing.routes) + @([pscustomobject]@{
        name = 'telemetry'; source = 'DeviceMessages'; condition = 'true'; endpointNames = @('elsewhere'); isEnabled = $true })
}
$Thrown = $null
try { New-AzIotMqttv5TestEnvironment @EnvArgs -RouteTelemetryToEventHub | Out-Null } catch { $Thrown = $_.Exception.Message }
$Hub = $Stub.Resources[(Get-StubHubKey)]
Assert ("$Thrown" -match "already has a route 'telemetry'") "conflict: expected the update to fail on the conflicting route, got '$Thrown'."
Assert ((@($Hub.properties.routing.routes | ?{ $_.name -eq 'telemetry' } | %{ @($_.endpointNames) -join ',' }) -join ';') -eq 'elsewhere' -and
    @($Hub.properties.routing.endpoints.eventHubs | ?{ $_ }).Count -eq 0) "conflict: the other writer's route must be left as it was, and nothing written."

# Topic templates are MQTT topics, so they compare case-sensitively.
$CaseCheck = & $Module {
    $Hub = [pscustomobject]@{ properties = [pscustomobject]@{ mqttV5Settings = [pscustomobject]@{ topicGroups = @(
        [pscustomobject]@{ topicGroupId = 'e2e'; topicTemplates = @('E2E/shared/#') }) } } }
    Test-IotHubTopicGroups -IotHub $Hub -TopicGroups @(@{ topicGroupId = 'e2e'; topicTemplates = @('e2e/shared/#') })
}
Assert ($CaseCheck -eq $false) "topic groups: 'E2E/shared/#' must not match 'e2e/shared/#'."

# Defaults: local auth on, no telemetry Event Hub, and a link that keeps the topic groups needs no extra write.
Reset-Stub
$Info = New-AzIotMqttv5TestEnvironment @EnvArgs
$HubPuts = Find-Calls $HubPutPattern
Assert ($HubPuts.Count -eq 1) "defaults: expected only the hub create PUT, got $($HubPuts.Count)."
Assert (($Stub.Calls[$HubPuts[0]].Body | ConvertFrom-Json).properties.disableLocalAuth -eq $false) "defaults: local auth must stay enabled."
Assert (($Stub.Calls[$HubPuts[0]].Body | ConvertFrom-Json).sku.capacity -eq 1) "defaults: the hub must have 1 unit."
Assert ($null -eq ($Stub.Calls[@(Find-Calls $ResourceGroupPutPattern)[0]].Body | ConvertFrom-Json).tags.AzIotSdkTestPermanent) "defaults: the resource group must not be tagged permanent."
Assert (@($Stub.RoleAssignments | ?{ $_ -like 'caller-oid|*' }).Count -eq 0) "defaults: the caller must not be granted a data-plane role."
Assert (@(Find-Calls '^eventhubs ').Count -eq 0 -and $null -eq $Info.IotHub.TelemetryEventHub) "defaults: no telemetry Event Hub expected."
Assert (@(Find-Calls '^iot hub ').Count -eq 0) "defaults: 'az iot hub' must not be called."
Assert (-not $Info.IotHub.LocalAuthDisabled -and (@($Info.IotHub.EventHub.ConsumerGroups) -join ',') -eq '$Default') "defaults: hub info: $($Info.IotHub.ToHashtable() | ConvertTo-Json -Compress -Depth 3)"
Assert (@(Find-Calls '/enrollmentGroups/').Count -eq 0 -and @($Info.Dps.Enrollments.GroupSymmetricKey).Count -eq 0) "defaults: no enrollment group expected."

# An api-version ARM does not serve fails before the resource group is created.
Reset-Stub -AdrApiVersionUnavailable
$Thrown = $null
try { New-AzIotMqttv5TestEnvironment @EnvArgs | Out-Null } catch { $Thrown = $_.Exception.Message }
Assert ("$Thrown" -match '^Microsoft\.DeviceRegistry/namespaces api-version 2026-11-01-preview is not available' -and "$Thrown" -match 'NoRegisteredProviderFound') "api-version: expected the ADR api-version check to fail, got '$Thrown'."
Assert (@(Find-Calls '^rest --method PUT ').Count -eq 0 -and @(Find-Calls '^(group|extension) ').Count -eq 0) "api-version: nothing may be created after a failed api-version check: $(@(Find-Calls '^rest --method PUT ' | %{ $Stub.Calls[$_].Line }) -join ' | ')"

# Invalid arguments fail before anything is called.
foreach ($Case in @(
    @{ Name = 'template-variable'; Args = @{ TopicTemplates = @('e2e/{moduleId}/#') }; Error = 'not allowed' },
    @{ Name = 'template-variable-case'; Args = @{ TopicTemplates = @('e2e/{DeviceId}/#') }; Error = 'not allowed' },
    @{ Name = 'template-reserved'; Args = @{ TopicTemplates = @('ih/x') }; Error = 'not allowed' },
    @{ Name = 'template-wildcard'; Args = @{ TopicTemplates = @('#') }; Error = 'not allowed' },
    @{ Name = 'telemetry-groups'; Args = @{ TelemetryEventHubConsumerGroups = @('t-0') }; Error = 'requires -RouteTelemetryToEventHub' },
    @{ Name = 'permanent-prefix'; Args = @{ Permanent = $true; ResourceGroup = 'RG-IOT-SDK-E2E-stub' }; Error = 'does not start with' }
)) {
    Reset-Stub
    $Thrown = $null
    $CaseArgs = $EnvArgs.Clone()
    foreach ($Key in $Case.Args.Keys) { $CaseArgs[$Key] = $Case.Args[$Key] }
    try { New-AzIotMqttv5TestEnvironment @CaseArgs | Out-Null } catch { $Thrown = $_.Exception.Message }
    Assert ("$Thrown" -match $Case.Error -and $Stub.Calls.Count -eq 0) "$($Case.Name): expected '$($Case.Error)' before any call; got '$Thrown' after $($Stub.Calls.Count) call(s)."
}

if ($Problems.Count -gt 0) {
    $Problems | %{ Write-Host "FAIL: $_" }
    exit 1
}
Write-Host "OK: MQTT v5 test environment."
# The stubbed az leaves LASTEXITCODE at 1 after its scripted failures; GitHub's pwsh step exits with it.
exit 0
