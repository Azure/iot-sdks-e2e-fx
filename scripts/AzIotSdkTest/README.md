# AzIotSdkTest

Shared end-to-end test framework for the Azure IoT SDKs: provisions IoT Hub /
DPS test environments, emits per-SDK test configuration, and checks submodule
consistency.

## Layout

| Path | Contents |
| --- | --- |
| `AzIotSdkTest.psd1` | Manifest. `ModuleVersion` and the exported surface. |
| `AzIotSdkTest.psm1` | Root module. Dot-sources `Import-Parts.ps1`. |
| `Import-Parts.ps1` | Load order and `Export-ModuleMember` declarations. |
| `parts/*.ps1` | The implementation. |

`Import-Parts.ps1` is a separate `.ps1` because the deprecated
`../Azure.Iot.Sdk.Test.psm1` shim dot-sources the same loader, and PowerShell's
dot-source operator accepts only `.ps1`.

**The load order in `$ModuleParts` is significant.** PowerShell resolves a class
used as a parameter type when the file declaring the consumer is parsed, so
`Models.ps1` must load before anything that takes a `[TestEnvironmentInfo]`.
`tests/Validate-Module.ps1` fails the build if a file in `parts/` is missing from
the list -- it would otherwise load as nothing at all -- or if the list names a
file that is not there.

## Importing it

Import the **manifest**, not a `.psm1`:

```powershell
Import-Module <checkout>/scripts/AzIotSdkTest/AzIotSdkTest.psd1
```

Consumers should get the checkout from the ref they pinned, rather than
downloading the module:

* GitHub Actions: `uses: Azure/iot-sdks-e2e-fx/actions/<action>@<tag>`
* Azure Pipelines: a `repositories` resource plus `- template: ...@e2e_fx`
  (see [actions/README.md](../../actions/README.md#azure-pipelines))

Both give the runner this repository at a pinned ref, so the module cannot drift
away from the pipeline that calls it. Both end in `New-AzIotE2ETestEnvironmentAndConfig`, which
provisions an environment and writes its test configuration.

`../Azure.Iot.Sdk.Test.psm1` still works, and is deprecated. It exists for
pipelines that download that one file from `raw.githubusercontent.com`; when
imported from a checkout it dot-sources this module, and when imported standalone
it downloads the repository (defaulting to `master`, which is what those
pipelines already get today). Move those callers to a pinned checkout; the shim
will be removed afterwards.

## Permanent test environments

Pipelines create an environment per run and delete it afterwards. A
long-lived environment that pull request runs share is created once, by a
person, with `-Permanent`:

```powershell
New-AzIotTestEnvironment -ResourceGroup <name> -Permanent -DisableLocalAuth `
    -IotHubUnits 2 -DataPlaneServicePrincipalIds <ci-principal-object-id>
```

`New-AzIotMqttv5TestEnvironment` takes the same three parameters.

* The resource group is tagged `AzIotSdkTestPermanent=true`, and
  `Remove-LeftoverAzureResourceGroups` never deletes or stamps a tagged group,
  whatever `-Prefix` it runs with.
* The name must not start with the default cleanup prefix
  (`rg-iot-sdk-e2e-`), so an untagged copy is not deleted either.
* `-DataPlaneServicePrincipalIds` grants the CI identities IoT Hub Data
  Contributor on the hub and, with `-RouteTelemetryToEventHub`, Azure Event Hubs
  Data Receiver on the telemetry Event Hub, and, with `-DisableDpsLocalAuth`, Device
  Provisioning Service Data Contributor on the DPS.
* The functions create resources; they do not update existing ones. To rebuild
  an environment, delete the resource group or use a new name.

### Shared enrollment groups

Test runs on a permanent environment provision devices through enrollment
groups that already exist on its DPS. `Add-AzIotSharedEnrollmentGroups` creates
them, or brings existing ones up to date:

```powershell
# MQTT v3 hub: X.509 and symmetric-key groups, both assigned to the hub.
$Groups = Add-AzIotSharedEnrollmentGroups -ResourceGroup <rg> -DpsName <dps> `
    -X509EnrollmentGroupId e2e-shared-x509 -SymmetricKeyEnrollmentGroupId e2e-shared-sas `
    -IotHubHostName <hub>.azure-devices.net [-GroupCaPem <pem>]

# MQTT v5 hub: X.509 only, default allocation.
$Groups = Add-AzIotSharedEnrollmentGroups -ResourceGroup <rg> -DpsName <dps> `
    -X509EnrollmentGroupId e2e-x509 [-GroupCaPem <pem>]
```

* The X.509 group references a group CA uploaded to the DPS and verified there.
  Without `-GroupCaPem` a new CA is created and the group moves to it.
* The DPS does not keep the CA's private key. The function returns the CA with
  its key and the symmetric keys, and stores them nowhere: publishing them is a
  separate step. Pass the CA back with `-GroupCaPem` to keep it.
* An existing symmetric-key group keeps its keys.
* `-AdrPolicy` adds an ADR certificate policy to both groups, so their devices
  get certificates issued.
* `-InitialTwinTags` tags the twins of both groups' devices, so their stale
  devices can be found (below). A rerun without it keeps the tags.

### Stale test devices

Runs that fail or are canceled leave their devices on the environment.
`Remove-AzIotStaleTestDevices` deletes them from the hub, with their DPS
registrations and their devices in the ADR namespaces linked to the hub or the
DPS. Run it on a schedule:
[`steps-remove-stale-test-devices.yaml`](../../vsts/templates/steps-remove-stale-test-devices.yaml)
in Azure Pipelines,
[`remove-stale-test-devices`](../../actions/remove-stale-test-devices) in
GitHub Actions.

```powershell
Remove-AzIotStaleTestDevices -ResourceGroup <rg> -IotHubName <hub> -DpsName <dps> `
    -TwinTags @{ e2eSuite = 'horton' } [-DeviceIdPattern '^horton-'] `
    [-ExcludeDeviceIds <pinned device ids>] [-MinimumAgeHours 6] [-WhatIf]
```

* Devices are selected by id (`-DeviceIdPattern`), by twin tags (`-TwinTags`),
  or both. Each repository passes its own, so several can share an environment.
* A selected device is kept when it is excluded, connected, active within
  `-MinimumAgeHours`, or has no activity time.
* With `-DeviceIdPattern`, ADR devices matching it whose hub device is gone
  (a test deleted only that) are deleted too, aged by their ADR change time,
  unless their namespace is also linked to another hub or DPS.
* The hub and ADR are called with Microsoft Entra ID, so this works with local
  authentication disabled. The DPS is called with its key, or with Microsoft
  Entra ID when its local authentication is disabled (see
  [Keyless DPS](#keyless-dps)). Roles: IoT Hub Data Contributor on the hub, a
  role that reads the hub and lists the DPS keys (e.g. Contributor), or Device
  Provisioning Service Data Contributor on a keyless DPS, and, on linked ADR
  namespaces,
  `Microsoft.DeviceRegistry/namespaces/read` and
  `namespaces/registryDevices/read` and `/delete` (e.g. Azure Device Registry
  Administrator; Azure Device Registry Contributor does not cover registry
  devices).
* ADR namespaces are found in the hub's subscription, through their hub or DPS
  endpoints. ADR is skipped only when `Microsoft.DeviceRegistry` is not
  registered there; any other failure to list them stops the run before any
  delete.
* The DPS registration is deleted first, then the ADR devices, then the hub
  device. A device whose registration or ADR device could not be deleted stays
  on the hub, for the next run to find, and the cmdlet fails.

### Leftover resource groups

`Remove-LeftoverAzureResourceGroups` deletes the resource groups starting with
any of the `-Prefix` values that are older than `-MinimumAgeHours`, as the scheduled
[`steps-cleanup-leftover-resources.yaml`](../../vsts/templates/steps-cleanup-leftover-resources.yaml)
does.
A group is kept while the Azure DevOps run that created it is still queued or running,
up to `-InFlightMaximumAgeHours`; checking the run needs `SYSTEM_ACCESSTOKEN` and `SYSTEM_COLLECTIONURI`, and only runs of that collection are checked.

```powershell
Remove-LeftoverAzureResourceGroups -Prefix <prefix>[, <prefix>...] [-MinimumAgeHours 3] [-InFlightMaximumAgeHours 24] `
    [-Wait [-WaitTimeoutMinutes 60]] [-AdrNamespaceTimeoutMinutes 15] [-WhatIf]
```

* Before queuing the deletions, it deletes the registry devices, certificate
  policies and certificate authorities of the ADR namespaces in those groups,
  waiting up to `-AdrNamespaceTimeoutMinutes`: a namespace with a certificate
  authority refuses deletion, and so does its group.

* Deletions are queued. With `-Wait`, it waits for them, prints the activity
  log error of each group that failed to delete, and throws if any group
  remains. Use `-Wait` in scheduled cleanups, not in a pipeline deleting its own
  group.
* A group tagged `AzIotSdkTestPermanent=true` is kept (see above). A group with
  no `CreatedOn` tag is deleted 24 h after the cleanup first sees it.

## .NET SDK e2e test configuration

`New-AzIotNetSDKE2ETestConfig` writes one environment per call. For an MQTT v3
hub with local authentication enabled it writes the variables it always has.
For a hub with local authentication disabled, or an MQTT v5 hub, it writes:

* `IOTHUB_HOSTNAME`, and `IOTHUB_CONNECTION_STRING` only while local
  authentication is enabled: tests sign in to the hub with Microsoft Entra ID;
* `IOT_DPS_GLOBAL_ENDPOINT`, `IOT_DPS_CONNECTION_STRING`, `IOT_DPS_ID_SCOPE`;
* `IOT_DPS_SYMM_KEY_GROUP_ENROLLMENT_ID` and `_PRIMARY_KEY`, from the first
  symmetric-key enrollment group;
* the X.509 device and individual enrollment, as before, when there are any;
* `IOT_DPS_GROUP_X509_REGISTRATION_ID`, `_CERTIFICATE` (the device, group and
  root certificates) and `_KEY` (PKCS#1) for the first device of the first X.509
  group, and the same names suffixed `_<i>` for each of its devices;
* `PROVISIONING_ROOT_CERT[_KEY]`, `ADR_CERT_MGMT_*` and `AZURE_RESOURCE_GROUP`.

For an MQTT v5 hub every name ends in `_MQTTV5` (e.g.
`IOT_DPS_GROUP_X509_KEY_0_MQTTV5`), so the two environments can be loaded
together:

```powershell
$Mqttv3 = New-AzIotTestEnvironment -DisableLocalAuth -EnableCertificateManagement -EnableFileUpload -DpsSymmKeyGroupEnrollmentDevices 1 `
    -DpsX509GroupEnrollmentDevices 1 -DpsX509IndividualEnrollments 1 -IotHubX509ThumbprintDevices 1
$Mqttv5 = New-AzIotMqttv5TestEnvironment -DisableLocalAuth -RouteTelemetryToEventHub -DpsSymmKeyGroupEnrollmentDevices 1
New-AzIotNetSDKE2ETestConfig -TestEnvInfo $Mqttv3 -Target bash -OutFile e2e-mqttv3.sh
New-AzIotNetSDKE2ETestConfig -TestEnvInfo $Mqttv5 -Target bash -OutFile e2e-mqttv5.sh
```

`-DpsSymmKeyGroupEnrollmentDevices` links the group to the ADR certificate
policy, so its devices can register with a certificate signing request.

## Keyless DPS

`-DisableDpsLocalAuth` on `New-AzIotTestEnvironment`,
`New-AzIotMqttv5TestEnvironment` and `New-AzIotE2ETestEnvironmentAndConfig` (MQTT v3)
creates the Device Provisioning Service with local (shared access policy)
authentication disabled: its service API (enrollments, enrollment groups,
registration states) then accepts only Microsoft Entra ID. It is off by
default, and independent of `-DisableLocalAuth`, which disables the hub's keys
only; pass both for an environment without any service key.

```powershell
Import-Module ./scripts/AzIotSdkTest
az login   # or an AzureCLI@2 step with a workload identity service connection

$TestEnvInfo = New-AzIotTestEnvironment -DisableDpsLocalAuth -DisableLocalAuth `
    -DpsSymmKeyIndividualEnrollments 1 -DpsX509IndividualEnrollments 1 `
    -DpsSymmKeyGroupEnrollmentDevices 1 -DpsX509GroupEnrollmentDevices 1 `
    -IotHubX509ThumbprintDevices 1 `
    -DataPlaneServicePrincipalIds <pipeline-identity-object-id>
$TestEnvInfo.Dps.LocalAuthDisabled   # True; $TestEnvInfo.Dps.ConnectionString is empty
New-AzIotNetSDKE2ETestConfig -TestEnvInfo $TestEnvInfo -Target bash -OutFile e2e.sh

# MQTT v5 hub:
$Mqttv5 = New-AzIotMqttv5TestEnvironment -DisableDpsLocalAuth -DisableLocalAuth -DpsSymmKeyGroupEnrollmentDevices 1
```

What it does:

* The DPS is created through ARM with `properties.disableLocalAuth = true`, at
  api-version `2026-11-01` (`DPS_LOCAL_AUTH_API_VERSION` overrides it; older
  versions do not know the property). ARM is checked to serve that version
  before the resource group is created, and the DPS is read back after its
  last write: the run fails if local authentication is still enabled.
* The DPS gets a system-assigned identity and links to the hub with it (IoT
  Hub Data Contributor on the hub), as it does for a hub without local
  authentication. `az iot dps linked-hub create` is not used: it writes the
  DPS back at an api-version without `disableLocalAuth`.
* The signed-in principal, and each `-DataPlaneServicePrincipalIds`, is granted
  **Device Provisioning Service Data Contributor** on the DPS. The run waits
  until the DPS accepts the signed-in principal's token.
* Enrollments are written with `az iot dps ... --auth-type login`, or over REST
  with a token for `https://azure-devices-provisioning.net`. No DPS key is read.
* Functions given an existing DPS (`Add-AzIotSharedEnrollmentGroups`,
  `Remove-AzIotStaleTestDevices`, `Get-AzIotTestEnvironment`) read
  `properties.disableLocalAuth` from ARM and use Microsoft Entra ID when it is
  true. If ARM cannot be read at `DPS_LOCAL_AUTH_API_VERSION` they warn and use
  the DPS key, as before.

Roles:

* The caller (a person, or the pipeline's service connection) needs to create
  the resources and to assign roles on them: e.g. Owner, or Contributor plus
  User Access Administrator or Role Based Access Control Administrator, on the
  subscription or resource group. The module grants it Device Provisioning
  Service Data Contributor on the DPS itself.
* Pipeline identities that use an existing keyless DPS (enrollment writes,
  registration cleanup) need Device Provisioning Service Data Contributor on
  it, which `-DataPlaneServicePrincipalIds` grants.

Limits:

* Devices are unchanged: symmetric-key and X.509 attestation keep their
  enrollment keys and certificates, and those are still written to the test
  configuration. Only the service side of the DPS goes keyless.
* The test configurations carry the DPS service host name instead of its
  connection string, so tests that manage enrollments must authenticate with
  Microsoft Entra ID:

  | Renderer | Keyed | Keyless |
  | --- | --- | --- |
  | `New-AzIotCSDKE2ETestConfig` | `IOT_DPS_CONNECTION_STRING` | `IOT_DPS_SERVICE_HOSTNAME` |
  | `New-AzIotNetSDKE2ETestConfig` | `IOT_DPS_CONNECTION_STRING[_MQTTV5]` | `IOT_DPS_SERVICE_HOSTNAME[_MQTTV5]` |
  | `New-AzIotPythonSDKE2ETestConfig` | `PROVISIONING_SERVICE_CONNECTION_STRING` | `PROVISIONING_SERVICE_HOSTNAME` |

  Every other variable, and the whole keyed output, is unchanged.
* Pipelines in this repository keep a keyed DPS; none passes
  `-DisableDpsLocalAuth` by default. `vsts/validate-keyless-dps.yaml`, run on
  demand, creates a keyless DPS, checks that shared access keys are refused,
  and registers symmetric-key and X.509 devices (individual and group) on it;
  it also creates a keyless MQTT v5 environment unless `includeMqttv5` is false.

### An existing DPS

`Disable-AzIotDpsLocalAuth` disables local authentication on a DPS that already
exists, such as the DPS of a permanent environment. `Enable-AzIotDpsLocalAuth`
reverts it.

```powershell
Disable-AzIotDpsLocalAuth -ResourceGroup <rg> -DpsName <dps> `
    -DataPlaneServicePrincipalIds <pipeline-identity-object-id>[, ...] [-WhatIf]

# Rollback: keys accepted again; role assignments are kept.
Enable-AzIotDpsLocalAuth -ResourceGroup <rg> -DpsName <dps>
```

* Move every consumer of the DPS keys (enrollment writes, registration-state
  reads, cleanup) to Microsoft Entra ID first: a key is refused once this
  returns. Device attestation is not affected.
* It checks that ARM serves `2026-11-01` (or `DPS_LOCAL_AUTH_API_VERSION`) on
  the DPS's ARM host, grants Device Provisioning Service Data Contributor to the
  signed-in principal and each `-DataPlaneServicePrincipalIds`, and waits until
  the DPS accepts the signed-in principal's token. Then it writes the DPS back,
  as read at that api-version, with `properties.disableLocalAuth = true`
  (conditional on its ETag), and reads it back.
* Idempotent: a rerun adds missing grants and does not write a DPS that is
  already keyless. A write at an older api-version (`az iot dps update`,
  `az iot dps linked-hub create`) can turn local authentication back on; run it
  again after any such write.
* The caller needs to write the DPS and assign roles on it (e.g. Owner, or
  Contributor plus Role Based Access Control Administrator).
* It returns `DpsName`, `DpsId`, `ServiceHostName`, `LocalAuthDisabled` and
  `Changed`.

## ARM requests

* The preview api-versions an environment is created with are checked before
  its resource group is created, by listing each resource type at its
  api-version. `az provider show` is not used: it omits preview api-versions
  ARM still serves.
* `Invoke-AzRest` and `Invoke-WithRetry` retry ARM throttling (429, also when a
  resource provider wraps it, e.g. in `FailedIdentityOperation`) with backoff,
  so every ARM write made through them does.

## Windows PowerShell 5.1

The module must stay 5.1-compatible: `vsts/templates/steps-create-azure-resources.yaml`
runs `AzureCLI@2` with `scriptType: ps`, which is Windows PowerShell, not pwsh.
In practice that rules out things like three-argument `Join-Path`, ternaries and
`??`.

## Checks

```bash
pwsh -NoProfile -File tests/Validate-Module.ps1
```

Parses every part, verifies the load order covers `parts/` exactly, imports the
module and asserts the exported command set matches the declared contract and the
manifest, and confirms the deprecated shim still yields the same commands. It
provisions nothing and needs no credentials.

## Versioning

Bump `ModuleVersion` on any change a consumer can observe, and tag the
repository; consumers pin that tag. A pipeline log should be able to name the
version that provisioned a run.
