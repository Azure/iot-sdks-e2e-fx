<#
.SYNOPSIS
Checks -DisableDpsLocalAuth: New-AzIotTestEnvironment and New-AzIotMqttv5TestEnvironment create the
DPS with local authentication disabled, grant Device Provisioning Service Data Contributor, write
enrollments with Microsoft Entra ID and never read a DPS key; registration cleanup uses Entra ID; the
C, .NET and Python test configurations carry the DPS service host name instead of its connection
string. Also checks that keyed environments are unchanged.

.DESCRIPTION
Provisions nothing and needs no credentials. `az` is replaced by a stub that records every call and
keeps each ARM resource written through 'az rest', so later reads see earlier writes.

.EXAMPLE
pwsh -NoProfile -File tests/Test-KeylessDps.ps1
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
    function script:New-AdrNamespace { [pscustomobject]@{ id = '/adr'; identity = [pscustomobject]@{ principalId = 'adr-principal' } } }
    function script:New-AdrCertificateAuthority { }
    function script:Sync-DpsAdrConfiguration { }
    function script:Connect-AdrNamespace { }
    function script:Send-ServiceHttpRequest([string]$Method, [string]$Uri, [Hashtable]$Headers, [string]$Content) {
        $global:Stub.Calls.Add([pscustomobject]@{ Line = "$Method $Uri"; Body = $null; Authorization = $Headers.Authorization })
        return @{ Status = 204; Text = '' }
    }
}

function global:Get-StubKey([string]$Url) { ([uri]$Url).AbsolutePath.ToLowerInvariant().TrimEnd('/') }

function global:Reset-Stub([switch]$DpsDropsDisableLocalAuth, [switch]$DpsLocalAuthDisabled, [switch]$DpsReadFails) {
    $global:Stub = @{
        Calls = New-Object System.Collections.Generic.List[object]
        Resources = @{}
        RoleAssignments = @()
        DpsDropsDisableLocalAuth = [bool]$DpsDropsDisableLocalAuth
        # For a DPS this run did not create: what an ARM read reports, or that the read fails.
        DpsLocalAuthDisabled = [bool]$DpsLocalAuthDisabled
        DpsReadFails = [bool]$DpsReadFails
    }
    & $Module { $script:DpsServiceEndpoints = @{}; $script:EntraAccessTokens = @{} }
}

function global:az {
    $Argv = @($args | %{ $_ } | %{ "$_" })
    $Joined = $Argv -join ' '
    $Body = $null
    $BodyIndex = [array]::IndexOf($Argv, '--body')
    if ($BodyIndex -ge 0 -and $Argv[$BodyIndex + 1].StartsWith('@')) {
        $Body = Get-Content -Raw -Path $Argv[$BodyIndex + 1].Substring(1)
    }
    $global:Stub.Calls.Add([pscustomobject]@{ Line = $Joined; Body = $Body })
    $global:LASTEXITCODE = 0
    function Opt([string]$Name) { $i = [array]::IndexOf($Argv, $Name); if ($i -ge 0) { $Argv[$i + 1] } }

    switch -Regex ($Joined) {
        '^account show --query id -o tsv' { return '00000000-0000-0000-0000-000000000000' }
        '^account show' { return '{"id":"00000000-0000-0000-0000-000000000000","user":{"name":"stub","type":"servicePrincipal"}}' }
        '^account get-access-token --resource https://azure-devices-provisioning\.net ' { return (ConvertTo-Json @{ accessToken = 'dps-token'; expiresOn = [DateTimeOffset]::UtcNow.AddHours(1).ToUnixTimeSeconds() }) }
        '^account get-access-token' { return "e30.$([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"oid":"caller-oid"}')).TrimEnd('=')).sig" }
        '^group exists' { return 'false' }
        '^rest ' {
            $Url = Opt '--url'
            $Method = Opt '--method'
            $Key = Get-StubKey $Url
            if ($Url -like 'https://stubdps.azure-devices-provisioning.net/*') {
                $Resource = $Body | ConvertFrom-Json
                if ($Resource.attestation.type -eq 'symmetricKey') {
                    $Resource.attestation | Add-Member -Force symmetricKey ([pscustomobject]@{ primaryKey = 'R1JPVVBQUklNQVJZ'; secondaryKey = 'R1JPVVBTRUNPTkRBUlk=' })
                }
                return ($Resource | ConvertTo-Json -Depth 20)
            }
            if ($Method -eq 'POST' -and $Key -like '*/listkeys') {
                return '{"value":[{"keyName":"service","primaryKey":"U0VSVklDRQ=="},{"keyName":"iothubowner","primaryKey":"T1dORVI="}]}'
            }
            if ($Method -eq 'PUT') {
                $Resource = $Body | ConvertFrom-Json
                $Resource | Add-Member -Force id ([uri]$Url).AbsolutePath
                if ($null -eq $Resource.properties) { $Resource | Add-Member -Force properties ([pscustomobject]@{}) }
                $Resource.properties | Add-Member -Force provisioningState 'Succeeded'
                if ($Key -like '*/provisioningservices/*') {
                    if ($global:Stub.DpsDropsDisableLocalAuth) { $Resource.properties.PSObject.Properties.Remove('disableLocalAuth') }
                    $Resource.properties | Add-Member -Force idScope '0ne00000000'
                    $Resource.properties | Add-Member -Force deviceProvisioningHostName 'global.azure-devices-provisioning.net'
                    $Resource.properties | Add-Member -Force serviceOperationsHostName 'stubdps.azure-devices-provisioning.net'
                }
                if ($Key -like '*/iothubs/*' -and $Key -notlike '*/consumergroups/*') {
                    $Resource.properties | Add-Member -Force state 'Active'
                    $Resource.properties | Add-Member -Force hostName ''
                    $Resource.properties | Add-Member -Force serviceHostName 'stubhub.service.azure-devices.net'
                    $Resource.properties | Add-Member -Force deviceHostName 'stubhub.device.azure-devices.net'
                    $Resource.properties | Add-Member -Force eventHubEndpoints ([pscustomobject]@{ events = [pscustomobject]@{
                        endpoint = 'sb://ihsuprodstub.servicebus.windows.net/'; path = 'stubhub'; partitionCount = 4 } })
                }
                if ($Resource.identity) { $Resource.identity | Add-Member -Force principalId "principal-$($Key.Split('/')[-1])" }
                $global:Stub.Resources[$Key] = $Resource
                return ($Resource | ConvertTo-Json -Depth 20)
            }
            if ($Key -like '*/consumergroups') { return '{"value":[{"name":"$Default"}]}' }
            if ($global:Stub.Resources.ContainsKey($Key)) { return ($global:Stub.Resources[$Key] | ConvertTo-Json -Depth 20) }
            if ($Key -like '*/provisioningservices/stubdps') {
                if ($global:Stub.DpsReadFails) {
                    Write-Error -ErrorAction Continue "(NoRegisteredProviderFound) No registered resource provider found for API version '$(([uri]$Url).Query)'."
                    $global:LASTEXITCODE = 1
                    return
                }
                return (@{ properties = @{ disableLocalAuth = $global:Stub.DpsLocalAuthDisabled } } | ConvertTo-Json)
            }
            return '{"id":"/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/StubRg","properties":{"provisioningState":"Succeeded"}}'
        }
        '^role assignment list' { return '[]' }
        '^role assignment create' { $global:Stub.RoleAssignments += "$(Opt '--assignee-object-id')|$(Opt '--role')|$(Opt '--scope')"; return '' }
        '^iot hub create' { return '{"id":"/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/StubRg/providers/Microsoft.Devices/IotHubs/stubhub","properties":{"hostName":"stubhub.azure-devices.net","eventHubEndpoints":{"events":{"path":"stubhub","partitionCount":4}}}}' }
        '^iot hub connection-string show' { return 'HostName=stubhub.azure-devices.net;SharedAccessKeyName=iothubowner;SharedAccessKey=RkFLRQ==' }
        '^iot hub consumer-group list' { return '[{"name":"$Default"}]' }
        '^iot dps create' { return '{"id":"/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/StubRg/providers/Microsoft.Devices/provisioningServices/stubdps","properties":{"idScope":"0ne00000000","deviceProvisioningHostName":"global.azure-devices-provisioning.net","serviceOperationsHostName":"stubdps.azure-devices-provisioning.net"}}' }
        '^iot dps show' { return '{"id":"/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/StubRg/providers/Microsoft.Devices/provisioningServices/stubdps","location":"westus2","properties":{"serviceOperationsHostName":"stubdps.azure-devices-provisioning.net"}}' }
        '^iot dps connection-string show' { return 'HostName=stubdps.azure-devices-provisioning.net;SharedAccessKeyName=provisioningserviceowner;SharedAccessKey=RkFLRQ==' }
        '^iot dps certificate list' { return '[]' }
        '^iot dps certificate show' { return 'etag' }
        '^iot dps certificate generate-verification-code' { return '{"properties":{"verificationCode":"code"}}' }
        '^iot dps enrollment create .*--at symmetricKey' { return '{"attestation":{"symmetricKey":{"primaryKey":"UFJJTUFSWQ==","secondaryKey":"U0VDT05EQVJZ"}}}' }
        '^iot dps enrollment-group create --dps-name \S+ --resource-group \S+ --enrollment-id \S+( --auth-type login)?$' { return '{"attestation":{"symmetricKey":{"primaryKey":"R1JPVVBQUklNQVJZ","secondaryKey":"R1JPVVBTRUNPTkRBUlk="}}}' }
        default { return '' }
    }
}

$Problems = New-Object System.Collections.Generic.List[string]
function Assert([bool]$Condition, [string]$Message) { if (-not $Condition) { $Problems.Add($Message) } }
function Find-Calls([string]$Pattern) { @($Stub.Calls | ?{ $_.Line -match $Pattern }) }

$DpsId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/StubRg/providers/Microsoft.Devices/provisioningServices/stubdps'
$DpsDataContributor = 'dfce44e4-17b7-4bd1-a6d1-04996ec95633'
$DpsPutPattern = '^rest --method PUT --url https://\S+/provisioningServices/stubdps\?api-version=(\S+) '
$DpsServicePattern = '^iot dps (enrollment|enrollment-group|registration) '
$EnvArgs = @{ ResourceGroup = 'StubRg'; IotHubName = 'stubhub'; DpsName = 'stubdps' }

function Assert-KeylessDps([string]$Name, $Info) {
    $Puts = @(Find-Calls $DpsPutPattern)
    Assert ($Puts.Count -ge 1) "${Name}: expected the DPS to be written through ARM."
    foreach ($Put in $Puts) {
        $null = $Put.Line -match $DpsPutPattern
        Assert ($Matches[1] -eq '2026-11-01' -and ($Put.Body | ConvertFrom-Json).properties.disableLocalAuth -eq $true) "${Name}: every DPS write must set disableLocalAuth at api-version 2026-11-01: $($Put.Line) $($Put.Body)"
    }
    Assert (@(Find-Calls '^rest --method GET --url https://\S+/subscriptions/[^/]+/providers/Microsoft\.Devices/provisioningServices\?api-version=2026-11-01 ').Count -eq 1) "${Name}: api-version 2026-11-01 of the DPS must be checked."
    Assert (@(Find-Calls 'iot dps connection-string show|iot dps linked-hub create|provisioningserviceowner|--skip-authorization-header').Count -eq 0) "${Name}: no DPS key may be read or used: $((Find-Calls 'connection-string|linked-hub|skip-authorization').Line -join ' | ')"
    Assert ($Stub.RoleAssignments -contains "caller-oid|$DpsDataContributor|$DpsId") "${Name}: the caller must be granted Device Provisioning Service Data Contributor on the DPS: $($Stub.RoleAssignments -join ', ')"
    Assert ($Stub.RoleAssignments -contains "ci-principal|$DpsDataContributor|$DpsId") "${Name}: the CI principal must be granted Device Provisioning Service Data Contributor on the DPS."
    $Probe = @(Find-Calls '^iot dps enrollment-group list --dps-name stubdps --resource-group StubRg --auth-type login ')
    $FirstEnrollment = [Array]::FindIndex([object[]]$Stub.Calls.ToArray(), [Predicate[object]]{ param($c) $c.Line -match '^iot dps enrollment(-group)? create|/enrollment(Group)?s/' })
    Assert ($Probe.Count -eq 1 -and $Stub.Calls.IndexOf($Probe[0]) -lt $FirstEnrollment) "${Name}: the role must be probed with '--auth-type login' before the first enrollment is written."
    Assert (@(Find-Calls $DpsServicePattern | ?{ $_.Line -notmatch ' --auth-type login( |$)' }).Count -eq 0) "${Name}: every 'az iot dps' service call must use --auth-type login: $((Find-Calls $DpsServicePattern).Line -join ' | ')"
    Assert ($Info.Dps.LocalAuthDisabled -and -not $Info.Dps.ConnectionString -and $Info.Dps.ServiceFqdn -eq 'stubdps.azure-devices-provisioning.net') "${Name}: DPS info: $($Info.Dps.ToHashtable() | ConvertTo-Json -Compress -Depth 10)"
    Assert ((ConvertTo-Json -Depth 20 -InputObject $Info.ToHashtable()) -notmatch 'provisioningserviceowner') "${Name}: the environment must not carry a DPS key."
}

# MQTT v3 hub with keys, DPS without: every enrollment kind, written by the CLI with --auth-type login.
Reset-Stub
$Info = New-AzIotTestEnvironment @EnvArgs -DisableDpsLocalAuth -DataPlaneServicePrincipalIds ci-principal `
    -DpsSymmKeyIndividualEnrollments 1 -DpsX509IndividualEnrollments 1 -DpsSymmKeyGroupEnrollmentDevices 1 -DpsX509GroupEnrollmentDevices 1
Assert-KeylessDps 'mqttv3' $Info
Assert (@(Find-Calls '^iot dps create').Count -eq 0) "mqttv3: the DPS must be created through ARM, not 'az iot dps create'."
$Link = @(Find-Calls $DpsPutPattern)[-1].Body | ConvertFrom-Json
Assert ($Link.properties.iotHubs[0].authenticationType -eq 'SystemAssigned' -and $Link.properties.iotHubs[0].hostName -eq 'stubhub.azure-devices.net') "mqttv3: the DPS must link the hub with its identity: $($Link | ConvertTo-Json -Compress -Depth 5)"
Assert ($Stub.RoleAssignments -contains "principal-stubdps|4fc6c259-987e-4a07-842e-c321cc9d413f|/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/StubRg/providers/Microsoft.Devices/IotHubs/stubhub") "mqttv3: the DPS identity must be granted IoT Hub Data Contributor on the hub."
Assert (@(Find-Calls '^iot dps (enrollment|enrollment-group) create').Count -eq 4) "mqttv3: expected 4 enrollment creates."
Assert ($Info.IotHub.ConnectionString -match 'iothubowner' -and -not $Info.IotHub.LocalAuthDisabled) "mqttv3: the hub must keep its keys without -DisableLocalAuth."
Assert (@($Info.Dps.Enrollments.IndividualSymmetricKey)[0].PrimaryKey -eq 'UFJJTUFSWQ==' -and @($Info.Dps.Enrollments.GroupSymmetricKey)[0].PrimaryKey -eq 'R1JPVVBQUklNQVJZ') "mqttv3: device attestation keys must be kept."

# A DPS write that drops disableLocalAuth fails the run before any enrollment.
Reset-Stub -DpsDropsDisableLocalAuth
$Thrown = $null
try { New-AzIotTestEnvironment @EnvArgs -DisableDpsLocalAuth -DpsSymmKeyIndividualEnrollments 1 | Out-Null } catch { $Thrown = $_.Exception.Message }
Assert ("$Thrown" -match 'has local authentication enabled' -and @(Find-Calls '^iot dps enrollment create').Count -eq 0) "dropped: expected a failure before any enrollment, got '$Thrown'."

# Without the switch: the DPS keeps its keys and the CLI create, as before.
Reset-Stub
$Info = New-AzIotTestEnvironment @EnvArgs -DpsSymmKeyIndividualEnrollments 1
Assert (@(Find-Calls '^iot dps create').Count -eq 1 -and @(Find-Calls '^iot dps linked-hub create').Count -eq 1 -and @(Find-Calls $DpsPutPattern).Count -eq 0) "mqttv3-keyed: expected 'az iot dps create' and 'linked-hub create'."
Assert (@(Find-Calls '--auth-type').Count -eq 0 -and @(Find-Calls 'provisioningServices\?api-version=2026-11-01').Count -eq 0) "mqttv3-keyed: no --auth-type and no 2026-11-01 check expected."
Assert (-not $Info.Dps.LocalAuthDisabled -and $Info.Dps.ConnectionString -match 'provisioningserviceowner' -and @($Stub.RoleAssignments | ?{ $_ -like "*|$DpsDataContributor|*" }).Count -eq 0) "mqttv3-keyed: expected the DPS connection string and no DPS role."

# MQTT v5: the enrollment group goes over REST with an Entra token for the DPS audience.
Reset-Stub
$Info = New-AzIotMqttv5TestEnvironment @EnvArgs -DisableDpsLocalAuth -DataPlaneServicePrincipalIds ci-principal -DpsSymmKeyGroupEnrollmentDevices 1
Assert-KeylessDps 'mqttv5' $Info
$GroupPut = @(Find-Calls '^rest --method PUT --url https://stubdps\.azure-devices-provisioning\.net/enrollmentGroups/test-enrollment-sk-group\?api-version=2026-11-01 ')
Assert ($GroupPut.Count -eq 1 -and $GroupPut[0].Line -match ' --resource https://azure-devices-provisioning\.net ' -and $GroupPut[0].Line -notmatch 'Authorization=') "mqttv5: the enrollment group PUT must carry a DPS Entra token and no SAS: $($GroupPut.Line)"
Assert (@($Info.Dps.Enrollments.GroupSymmetricKey)[0].PrimaryKey -eq 'R1JPVVBQUklNQVJZ') "mqttv5: the group key must be kept."

# The DPS of an existing environment: its mode is read from ARM once.
Reset-Stub -DpsLocalAuthDisabled
& $Module { Remove-DpsDeviceRegistrations -ResourceGroup StubRg -DpsName stubdps -Devices @([pscustomobject]@{ DeviceId = 'd1'; Result = $null }, [pscustomobject]@{ DeviceId = 'd2'; Result = $null }) }
$Deletes = @(Find-Calls '^DELETE https://stubdps\.azure-devices-provisioning\.net/registrations/')
Assert ($Deletes.Count -eq 2 -and @($Deletes | ?{ $_.Authorization -ne 'Bearer dps-token' }).Count -eq 0) "cleanup-keyless: registrations must be deleted with a DPS Entra token: $($Deletes | ConvertTo-Json -Compress)"
Assert (@(Find-Calls '^rest --method GET --url https://management\.azure\.com/\S+/provisioningServices/stubdps\?api-version=2026-11-01').Count -eq 1 -and @(Find-Calls 'connection-string show').Count -eq 0) "cleanup-keyless: expected one ARM read at 2026-11-01 and no key."
$Request = & $Module { Get-DpsEnrollmentRequest -ResourceGroup StubRg -DpsName stubdps -Collection enrollments -EnrollmentId e1 }
Assert ($Request.Url -eq 'https://stubdps.azure-devices-provisioning.net/enrollments/e1?api-version=2026-11-01' -and @($Request.Headers).Count -eq 0 -and ($Request.AuthorizationArguments -join ' ') -eq '--resource https://azure-devices-provisioning.net') "cleanup-keyless: unexpected enrollment request: $($Request | ConvertTo-Json -Compress)"
Assert (@(Find-Calls '^iot dps show').Count -eq 1) "cleanup-keyless: the DPS must be looked up once."

Reset-Stub -DpsReadFails
$Request = & $Module { Get-DpsEnrollmentRequest -ResourceGroup StubRg -DpsName stubdps -Collection enrollments -EnrollmentId e1 3>$null }
Assert ($Request.Headers[0] -match '^Authorization=SharedAccessSignature ' -and ($Request.AuthorizationArguments -join ' ') -eq '--skip-authorization-header') "read-fails: expected the DPS key to be used: $($Request | ConvertTo-Json -Compress)"

# Test configurations: keyless writes the DPS service host name where keyed writes the connection
# string, and nothing else changes.
function New-TestEnvironment([bool]$DpsLocalAuthDisabled) {
    & $Module {
        param($DpsLocalAuthDisabled)
        $Env = [TestEnvironmentInfo]::new()
        $Env.AzureResourceGroup = 'rg'
        $Env.IotHub.ServiceFqdn = 'hub.azure-devices.net'
        $Env.IotHub.ConnectionString = 'HostName=hub.azure-devices.net;SharedAccessKeyName=iothubowner;SharedAccessKey=S0VZ'
        $Env.IotHub.EventHub.ConnectionString = 'Endpoint=sb://eh/;SharedAccessKeyName=iothubowner;SharedAccessKey=S0VZ;EntityPath=hub'
        $Env.Dps.DeviceFqdn = 'global.azure-devices-provisioning.net'
        $Env.Dps.ServiceFqdn = 'dps.azure-devices-provisioning.net'
        $Env.Dps.LocalAuthDisabled = $DpsLocalAuthDisabled
        if (-not $DpsLocalAuthDisabled) { $Env.Dps.ConnectionString = 'HostName=dps.azure-devices-provisioning.net;SharedAccessKeyName=provisioningserviceowner;SharedAccessKey=RA==' }
        $Env.Dps.IdScope = '0ne00000001'
        $Env.Dps.Enrollments.GroupSymmetricKey += [DpsSymmetricKeyEnrollmentGroupInfo]::new('test-enrollment-sk-group', 'UFJJTUFSWQ==', 'U0VDT05EQVJZ')
        $Key = New-RsaPrivateKey
        $Cert = [X509CertificateInfo]::new($Key, (New-Certificate -Subject 'CN=device' -Key $Key))
        $Env.IotHub.Devices.X509Thumbprint += [IotHubX509IdentityInfo]::new('device', 'cs', $Cert, $Cert)
        $Env.Dps.Enrollments.IndividualX509 += [DpsX509IndividualEnrollmentInfo]::new('individual', $Cert)
        $Env.Dps.RootCaCertificates += [X509CertificateInfo]::new($Key, (New-Certificate -Subject 'CN=root' -Key $Key -IsCA $true))
        return $Env
    } $DpsLocalAuthDisabled
}

$OutDir = Join-Path ([IO.Path]::GetTempPath()) "keyless-dps-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $OutDir | Out-Null
try {
    $Keyed = New-TestEnvironment $false
    $Keyless = New-TestEnvironment $true
    # Same certificates, so that the two renderings can be compared line by line.
    $Keyless.IotHub.Devices = $Keyed.IotHub.Devices
    $Keyless.Dps.Enrollments = $Keyed.Dps.Enrollments
    $Keyless.Dps.RootCaCertificates = $Keyed.Dps.RootCaCertificates
    foreach ($Case in @(
        @{ Cmdlet = 'New-AzIotCSDKE2ETestConfig'; Keyed = 'IOT_DPS_CONNECTION_STRING'; Keyless = 'IOT_DPS_SERVICE_HOSTNAME' },
        @{ Cmdlet = 'New-AzIotNetSDKE2ETestConfig'; Keyed = 'IOT_DPS_CONNECTION_STRING'; Keyless = 'IOT_DPS_SERVICE_HOSTNAME' },
        @{ Cmdlet = 'New-AzIotPythonSDKE2ETestConfig'; Keyed = 'PROVISIONING_SERVICE_CONNECTION_STRING'; Keyless = 'PROVISIONING_SERVICE_HOSTNAME' }
    )) {
        foreach ($Target in 'bash', 'powershell') {
            $Name = "$($Case.Cmdlet)/$Target"
            $Lines = @{}
            foreach ($Mode in 'Keyed', 'Keyless') {
                $OutFile = Join-Path $OutDir "$($Case.Cmdlet).$Target.$Mode"
                & $Case.Cmdlet -TestEnvInfo (Get-Variable $Mode).Value -Target $Target -OutFile $OutFile | Out-Null
                $Lines[$Mode] = @([IO.File]::ReadAllText($OutFile) -split "`n")
            }
            $Different = @(for ($i = 0; $i -lt [Math]::Max($Lines.Keyed.Count, $Lines.Keyless.Count); $i++) { if ($Lines.Keyed[$i] -cne $Lines.Keyless[$i]) { $i } })
            Assert ($Lines.Keyed.Count -eq $Lines.Keyless.Count -and $Different.Count -eq 1) "${Name}: keyed and keyless must differ in one line, not $($Different.Count) of $($Lines.Keyed.Count)/$($Lines.Keyless.Count)."
            if ($Different.Count -eq 1) {
                $KeyedLine = $Lines.Keyed[$Different[0]]
                $KeylessLine = $Lines.Keyless[$Different[0]]
                Assert ($KeyedLine -match "\b$($Case.Keyed)\b.*provisioningserviceowner") "${Name}: keyed line is '$KeyedLine'."
                Assert ($KeylessLine -match "\b$($Case.Keyless)\b\s*=\s*`"dps\.azure-devices-provisioning\.net`"$") "${Name}: keyless line is '$KeylessLine'."
            }
            # The C SDK's *_INVALIDCERT values are fixed, for an unreachable DPS.
            Assert ((($Lines.Keyless | ?{ $_ -notmatch '_INVALIDCERT\b' }) -join "`n") -notmatch 'provisioningserviceowner|DPS_CONNECTION_STRING|PROVISIONING_SERVICE_CONNECTION_STRING') "${Name}: keyless must not write a DPS connection string."
        }
    }

    # .NET, MQTT v5 layout: suffixed like every other name.
    $Keyless.IotHub.ConnectionProfile = 'MqttV5'
    $Keyless.IotHub.LocalAuthDisabled = $true
    $OutFile = Join-Path $OutDir 'net-mqttv5.bash'
    New-AzIotNetSDKE2ETestConfig -TestEnvInfo $Keyless -Target bash -OutFile $OutFile | Out-Null
    $Text = [IO.File]::ReadAllText($OutFile)
    Assert ($Text -match '(?m)^export IOT_DPS_SERVICE_HOSTNAME_MQTTV5="dps\.azure-devices-provisioning\.net"$' -and $Text -notmatch 'IOT_DPS_CONNECTION_STRING') "net-mqttv5: expected IOT_DPS_SERVICE_HOSTNAME_MQTTV5 and no connection string."
} finally {
    Remove-Item -Recurse -Force $OutDir -ErrorAction SilentlyContinue
}

# Argument check before anything is called.
Reset-Stub
$Thrown = $null
try { New-AzIotTestEnvironment @EnvArgs -DisableDpsLocalAuth -NoDps | Out-Null } catch { $Thrown = $_.Exception.Message }
Assert ("$Thrown" -match 'requires a Device Provisioning Service' -and $Stub.Calls.Count -eq 0) "no-dps: expected a refusal before any call; got '$Thrown'."

if ($Problems.Count -gt 0) {
    $Problems | %{ Write-Host "FAIL: $_" }
    exit 1
}
Write-Host "OK: keyless DPS."
# The stubbed az leaves LASTEXITCODE at 1 after its scripted failures; GitHub's pwsh step exits with it.
exit 0
