<#
.SYNOPSIS
Checks the variables New-AzIotNetSDKE2ETestConfig writes for MQTT v3 and MQTT v5 hubs, with local
authentication enabled and disabled.

.DESCRIPTION
Provisions nothing and needs no credentials: renders test environments built in memory.

.EXAMPLE
pwsh -NoProfile -File tests/Test-NetSdkE2ETestConfig.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$RepoRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $RepoRoot 'scripts/AzIotSdkTest/AzIotSdkTest.psd1') -Force
$Module = Get-Module AzIotSdkTest
$OutDir = Join-Path ([IO.Path]::GetTempPath()) "net-sdk-e2e-config-$([guid]::NewGuid().ToString('N'))"

$Problems = New-Object System.Collections.Generic.List[string]
function Assert([bool]$Condition, [string]$Message) { if (-not $Condition) { $Problems.Add($Message) } }

# Builds a test environment; X509 identities are optional because an MQTT v5 environment has none.
function New-TestEnvironment([string]$ConnectionProfile, [bool]$LocalAuthDisabled, [bool]$WithX509) {
    & $Module {
        param($ConnectionProfile, $LocalAuthDisabled, $WithX509)
        $Env = [TestEnvironmentInfo]::new()
        $Env.AzureResourceGroup = 'rg'
        $Env.IotHub.ConnectionProfile = $ConnectionProfile
        $Env.IotHub.LocalAuthDisabled = $LocalAuthDisabled
        $Env.IotHub.ServiceFqdn = 'hub.azure-devices.net'
        $Env.IotHub.ConnectionString = 'HostName=hub.azure-devices.net;SharedAccessKeyName=iothubowner;SharedAccessKey=S0VZ'
        $Env.Dps.DeviceFqdn = 'global.azure-devices-provisioning.net'
        $Env.Dps.ConnectionString = 'HostName=dps.azure-devices-provisioning.net;SharedAccessKeyName=provisioningserviceowner;SharedAccessKey=RA=='
        $Env.Dps.IdScope = '0ne00000001'
        $Env.Dps.Enrollments.GroupSymmetricKey += [DpsSymmetricKeyEnrollmentGroupInfo]::new('test-enrollment-sk-group', 'UFJJTUFSWQ==', 'U0VDT05EQVJZ')
        $Env.AdrPolicy = [AdrPolicyReference]::new('ns', 'ca', 'policy')
        if ($WithX509) {
            $Key = New-RsaPrivateKey
            $Cert = [X509CertificateInfo]::new($Key, (New-Certificate -Subject 'CN=device' -Key $Key))
            $Env.IotHub.Devices.X509Thumbprint += [IotHubX509IdentityInfo]::new('device', 'cs', $Cert, $Cert)
            $Env.Dps.Enrollments.IndividualX509 += [DpsX509IndividualEnrollmentInfo]::new('individual', $Cert)
            $RootKey = New-RsaPrivateKey
            $Root = New-Certificate -Subject 'CN=root' -Key $RootKey -IsCA $true
            $Env.Dps.RootCaCertificates += [X509CertificateInfo]::new($RootKey, $Root)
            $GroupKey = New-RsaPrivateKey
            $Group = [DpsX509EnrollmentGroupInfo]::new('group', [X509CertificateInfo]::new($GroupKey, (New-Certificate -Subject 'CN=group' -Key $GroupKey -IssuerCert $Root -IssuerKey $RootKey -IsCA $true)))
            $Group.AddIdentity('group-device-0', [timespan]::FromDays(1)) | Out-Null
            $Group.AddIdentity('group-device-1', [timespan]::FromDays(1)) | Out-Null
            $Env.Dps.Enrollments.GroupX509 += $Group
        }
        return $Env
    } $ConnectionProfile $LocalAuthDisabled $WithX509
}

# Renders an environment and answers its variables, in order, for each target.
function Get-RenderedVariables($Env, [string]$Name) {
    $Rendered = @{}
    foreach ($Target in 'bash', 'powershell') {
        $OutFile = Join-Path $OutDir "$Name.$Target"
        New-AzIotNetSDKE2ETestConfig -TestEnvInfo $Env -Target $Target -OutFile $OutFile | Out-Null
        $Text = [IO.File]::ReadAllText($OutFile)
        $Pattern = if ($Target -eq 'bash') { '^export ([A-Z0-9_]+)="(.*)"$' } else { '^\$env:([A-Z0-9_]+) = "(.*)"$' }
        $Variables = [ordered]@{}
        foreach ($Line in ($Text.TrimEnd("`n") -split "`n")) {
            if ($Line -eq '#!/bin/bash') { continue }
            if ($Line -match $Pattern) { $Variables[$Matches[1]] = $Matches[2] } else { $Problems.Add("$Name/${Target}: unexpected line '$Line'.") }
        }
        $Rendered[$Target] = $Variables
    }
    Assert ((@($Rendered.bash.Keys) -join ',') -eq (@($Rendered.powershell.Keys) -join ',')) "${Name}: bash and powershell must set the same variables."
    return $Rendered.bash
}

function ConvertFrom-Base64Text([string]$Value) { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Value)) }

try {
    # Keyed MQTT v3: the layout the SDK repos already read, unchanged.
    $Keyed = Get-RenderedVariables (New-TestEnvironment 'Default' $false $true) 'mqttv3-keyed'
    $Expected = 'IOTHUB_CONNECTION_STRING,IOT_DPS_GLOBAL_ENDPOINT,IOT_DPS_CONNECTION_STRING,IOT_DPS_ID_SCOPE,IOTHUB_E2E_X509_CERT_BASE64,IOTHUB_E2E_X509_PRIVATE_KEY_BASE64,IOTHUB_E2E_X509_THUMBPRINT,IOT_DPS_INDIVIDUAL_X509_CERTIFICATE,IOT_DPS_INDIVIDUAL_X509_KEY,IOT_DPS_INDIVIDUAL_REGISTRATION_ID,PROVISIONING_ROOT_CERT,PROVISIONING_ROOT_CERT_KEY,ADR_CERT_MGMT_NAMESPACE_NAME,ADR_CERT_MGMT_CERTIFICATE_AUTHORITY_NAME,ADR_CERT_MGMT_POLICY_NAME,IOT_DPS_SYMM_KEY_GROUP_ENROLLMENT_ID,IOT_DPS_SYMM_KEY_GROUP_PRIMARY_KEY,AZURE_RESOURCE_GROUP'
    Assert ((@($Keyed.Keys) -join ',') -eq $Expected) "mqttv3-keyed: unexpected variables: $(@($Keyed.Keys) -join ',')"

    # Keyless MQTT v3: the host name instead of the connection string, plus the X509 group devices.
    $Keyless = Get-RenderedVariables (New-TestEnvironment 'Default' $true $true) 'mqttv3-keyless'
    Assert ($Keyless['IOTHUB_HOSTNAME'] -eq 'hub.azure-devices.net') "mqttv3-keyless: IOTHUB_HOSTNAME is '$($Keyless['IOTHUB_HOSTNAME'])'."
    Assert (-not $Keyless.Contains('IOTHUB_CONNECTION_STRING')) "mqttv3-keyless: IOTHUB_CONNECTION_STRING must not be written."
    Assert (@($Keyless.Keys | ?{ $_ -match 'SharedAccessKey' -or $Keyless[$_] -match 'iothubowner' }).Count -eq 0) "mqttv3-keyless: no hub key may be written."
    foreach ($Name in 'IOT_DPS_GLOBAL_ENDPOINT', 'IOT_DPS_CONNECTION_STRING', 'IOT_DPS_ID_SCOPE', 'IOT_DPS_SYMM_KEY_GROUP_PRIMARY_KEY', 'IOTHUB_E2E_X509_THUMBPRINT', 'IOT_DPS_INDIVIDUAL_REGISTRATION_ID', 'PROVISIONING_ROOT_CERT', 'ADR_CERT_MGMT_POLICY_NAME', 'AZURE_RESOURCE_GROUP') {
        Assert ([bool]$Keyless[$Name]) "mqttv3-keyless: $Name must be written."
    }
    Assert ($Keyless['IOT_DPS_SYMM_KEY_GROUP_PRIMARY_KEY'] -eq 'UFJJTUFSWQ==') "mqttv3-keyless: wrong symmetric key group primary key."
    Assert ($Keyless['IOT_DPS_GROUP_X509_REGISTRATION_ID'] -eq 'group-device-0' -and $Keyless['IOT_DPS_GROUP_X509_REGISTRATION_ID_0'] -eq 'group-device-0' -and $Keyless['IOT_DPS_GROUP_X509_REGISTRATION_ID_1'] -eq 'group-device-1') "mqttv3-keyless: X509 group registration ids are wrong."
    Assert ($Keyless['IOT_DPS_GROUP_X509_CERTIFICATE'] -eq $Keyless['IOT_DPS_GROUP_X509_CERTIFICATE_0'] -and $Keyless['IOT_DPS_GROUP_X509_CERTIFICATE_0'] -ne $Keyless['IOT_DPS_GROUP_X509_CERTIFICATE_1']) "mqttv3-keyless: X509 group certificates are wrong."
    $Chain = ConvertFrom-Base64Text $Keyless['IOT_DPS_GROUP_X509_CERTIFICATE_1']
    Assert (([regex]::Matches($Chain, '-----BEGIN CERTIFICATE-----')).Count -eq 3) "mqttv3-keyless: the X509 group certificate must carry device, group and root certificates."
    Assert ((ConvertFrom-Base64Text $Keyless['IOT_DPS_GROUP_X509_KEY_1']) -match '^-----BEGIN RSA PRIVATE KEY-----') "mqttv3-keyless: the X509 group key must be PKCS#1 PEM."

    # MQTT v5, local authentication disabled: same layout, every name suffixed, no X509 identities needed.
    $Mqttv5Keyless = Get-RenderedVariables (New-TestEnvironment 'MqttV5' $true $false) 'mqttv5-keyless'
    Assert (@($Mqttv5Keyless.Keys | ?{ $_ -notmatch '_MQTTV5$' }).Count -eq 0) "mqttv5-keyless: every name must end with _MQTTV5: $(@($Mqttv5Keyless.Keys) -join ',')"
    $ExpectedMqttv5 = 'IOTHUB_HOSTNAME_MQTTV5,IOT_DPS_GLOBAL_ENDPOINT_MQTTV5,IOT_DPS_CONNECTION_STRING_MQTTV5,IOT_DPS_ID_SCOPE_MQTTV5,IOT_DPS_SYMM_KEY_GROUP_ENROLLMENT_ID_MQTTV5,IOT_DPS_SYMM_KEY_GROUP_PRIMARY_KEY_MQTTV5,ADR_CERT_MGMT_NAMESPACE_NAME_MQTTV5,ADR_CERT_MGMT_CERTIFICATE_AUTHORITY_NAME_MQTTV5,ADR_CERT_MGMT_POLICY_NAME_MQTTV5,AZURE_RESOURCE_GROUP_MQTTV5'
    Assert ((@($Mqttv5Keyless.Keys) -join ',') -eq $ExpectedMqttv5) "mqttv5-keyless: unexpected variables: $(@($Mqttv5Keyless.Keys) -join ',')"

    # MQTT v5, local authentication enabled: the connection string as well.
    $Mqttv5Keyed = Get-RenderedVariables (New-TestEnvironment 'MqttV5' $false $false) 'mqttv5-keyed'
    Assert ($Mqttv5Keyed['IOTHUB_CONNECTION_STRING_MQTTV5'] -match '^HostName=hub\.azure-devices\.net;' -and $Mqttv5Keyed['IOTHUB_HOSTNAME_MQTTV5'] -eq 'hub.azure-devices.net') "mqttv5-keyed: expected both the connection string and the host name."
} finally {
    Remove-Item -Recurse -Force $OutDir -ErrorAction SilentlyContinue
}

if ($Problems.Count -gt 0) {
    $Problems | %{ Write-Host "FAIL: $_" }
    exit 1
}
Write-Host "OK: .NET SDK e2e test configuration."
# The stubbed az leaves LASTEXITCODE at 1 after its scripted failures; GitHub's pwsh step exits with it.
exit 0
