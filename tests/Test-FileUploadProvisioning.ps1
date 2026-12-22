<#
.SYNOPSIS
Drives the provision-e2e-resources action script and New-AzIotTestEnvironment with `az` stubbed, and
checks how file upload is configured with and without certificate management, and that a hub or
DPS create failing server-side (5xx) is retried after its leftover is reused or deleted, while a
client-side (4xx) failure is not retried, except a hub name still held (IH400004); a leftover still
being created is waited for, not deleted. Also checks that -DisableLocalAuth creates the hub without
local auth and moves its DPS link and device management to Entra ID.

.DESCRIPTION
Provisions nothing and needs no credentials. `az` is replaced by a stateful stub that records every
call and keeps the hub resource, so the final hub state can be asserted. The stub reproduces the
azure-iot extension's `az iot hub update`, which refuses a non-GEN2 hub whose GET carries
properties.deviceRegistry -- what an ADR link leaves on the hub.

Each scenario runs in a child process, because Stop-OnError exits the host.

.PARAMETER TranscriptDir
When set, each scenario's recorded `az` calls are kept there (<scenario>.jsonl).

.EXAMPLE
pwsh -NoProfile -File tests/Test-FileUploadProvisioning.ps1
#>
[CmdletBinding()]
param(
    [string]$TranscriptDir = $null,
    # Internal: runs one scenario in this process.
    [string]$RunScenario = $null,
    [string]$StateDir = $null
)

$ErrorActionPreference = 'Stop'

$RepoRoot = Split-Path -Parent $PSScriptRoot
$ModulePath = Join-Path $RepoRoot 'scripts/AzIotSdkTest/AzIotSdkTest.psd1'
$ActionPath = Join-Path $RepoRoot 'actions/provision-e2e-resources/action.yml'
$AdoTemplatePath = Join-Path $RepoRoot 'vsts/templates/steps-provision-e2e-resources.yaml'
$global:FakeStorageConnectionString = 'DefaultEndpointsProtocol=https;AccountName=stoaccstub;AccountKey=RkFLRQ==;EndpointSuffix=core.windows.net'

function Get-ActionInlineScript {
    param([string]$Path)

    $Lines = Get-Content -Path $Path
    $Start = -1
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i] -match '^(\s*)inlineScript:\s*\|\s*$') { $Start = $i; $Indent = $Matches[1].Length; break }
    }
    if ($Start -lt 0) { throw "No inlineScript in $Path." }

    $Body = New-Object System.Collections.Generic.List[string]
    for ($i = $Start + 1; $i -lt $Lines.Count; $i++) {
        $Line = $Lines[$i]
        if ($Line.Trim().Length -gt 0 -and ($Line.Length - $Line.TrimStart().Length) -le $Indent) { break }
        $Body.Add($Line)
    }
    $Strip = ($Body | ?{ $_.Trim().Length -gt 0 } | %{ $_.Length - $_.TrimStart().Length } | Measure-Object -Minimum).Minimum
    return (($Body | %{ if ($_.Length -ge $Strip) { $_.Substring($Strip) } else { '' } }) -join "`n")
}

if ($RunScenario) {
    # ---- child process: one scenario ---------------------------------------------------------
    $global:StubState = @{
        Log = Join-Path $StateDir "$RunScenario.jsonl"
        Resources = @{}
        Linked = $false
        ClockOffsetSeconds = 0
    }

    function global:Get-StubKey([string]$Url) { ([uri]$Url).AbsolutePath.ToLowerInvariant() }

    function global:Get-StubHubKey {
        @($global:StubState.Resources.Keys | ?{ $_ -like '*/microsoft.devices/iothubs/*' })[0]
    }

    # Adds the hub 'az iot hub create' makes, and returns it.
    function global:New-StubHub([string]$Name, [string]$ResourceGroup) {
        $Key = "/subscriptions/00000000-0000-0000-0000-000000000000/resourcegroups/$($ResourceGroup.ToLowerInvariant())/providers/microsoft.devices/iothubs/$($Name.ToLowerInvariant())"
        $global:StubState.Resources[$Key] = [pscustomobject]@{
            id = $Key; name = $Name; sku = [pscustomobject]@{ name = 'S1' }
            properties = [pscustomobject]@{ hostName = "$Name.azure-devices.net"; eventHubEndpoints = [pscustomobject]@{ events = [pscustomobject]@{ path = 'hub'; partitionCount = 4 } } }
        }
        return $global:StubState.Resources[$Key]
    }

    function global:az {
        $Argv = @($args | %{ "$_" })
        $Joined = $Argv -join ' '
        $Body = $null
        $BodyIndex = [array]::IndexOf($Argv, '--body')
        if ($BodyIndex -ge 0 -and $Argv[$BodyIndex + 1].StartsWith('@')) {
            $Body = Get-Content -Raw -Path $Argv[$BodyIndex + 1].Substring(1)
        }
        Add-Content -Path $global:StubState.Log -Value (@{ argv = $Argv; body = $Body } | ConvertTo-Json -Compress -Depth 5)
        $global:LASTEXITCODE = 0

        function Opt([string]$Name) { $i = [array]::IndexOf($Argv, $Name); if ($i -ge 0) { $Argv[$i + 1] } }

        switch -Regex ($Joined) {
            '^iot (hub|dps) create' {
                # No return when no failure is queued: the create clauses below then answer.
                $Type = $Matches[1]
                # Real az warns on stderr here. Windows PowerShell 5.1 turns redirected stderr into a
                # thrown error under 'Stop', so a create without --only-show-errors would fail there.
                if ($Argv -notcontains '--only-show-errors') {
                    throw "WARNING: The behavior of this command has been altered by the following extension: azure-iot"
                }
                $Failures = $global:StubState.CreateFailures[$Type]
                if ($Failures.Count -gt 0) {
                    $Failure = $Failures[0]
                    $global:StubState.CreateFailures[$Type] = @($Failures | Select-Object -Skip 1)
                    if ($Failure.Leaves) {
                        if ($Type -eq 'hub') {
                            $Leftover = New-StubHub (Opt '--name') (Opt '--resource-group')
                            $Leftover.properties | Add-Member state $Failure.Leaves
                        } else {
                            $Leftover = [pscustomobject]@{
                                name = (Opt '--name')
                                properties = [pscustomobject]@{ state = $Failure.Leaves; idScope = '0ne00000000'
                                    deviceProvisioningHostName = 'global.azure-devices-provisioning.net'; serviceOperationsHostName = 'dps.azure-devices-provisioning.net' }
                            }
                        }
                        $global:StubState.Leftovers[$Type][(Opt '--name')] = $Leftover
                        $global:StubState.LeftoverStates[$Type] = @($Failure.Becomes | ?{ $_ })
                    }
                    $global:LASTEXITCODE = 1
                    # Thrown is how Windows PowerShell 5.1 under 'Stop' delivers redirected stderr.
                    if ($Failure.Thrown) { throw "ERROR: ($($Failure.Code)) Stub error. errorcode: IH$($Failure.Code)." }
                    Write-Error -ErrorAction Continue "($($Failure.Code)) Stub error. errorcode: IH$($Failure.Code)."
                    return
                }
            }
            '^iot (hub|dps) list' { return (ConvertTo-Json -Depth 20 -InputObject @($global:StubState.Leftovers[$Matches[1]].Values)) }
            '^iot (hub|dps) show' {
                # A leftover takes its next queued state on each read.
                $Type = $Matches[1]
                $Leftover = $global:StubState.Leftovers[$Type][(Opt '--name')]
                if ($null -eq $Leftover) { return '' }
                $States = $global:StubState.LeftoverStates[$Type]
                if ($States.Count -gt 0) {
                    $Leftover.properties.state = $States[0]
                    $global:StubState.LeftoverStates[$Type] = @($States | Select-Object -Skip 1)
                }
                return ($Leftover | ConvertTo-Json -Depth 20)
            }
            '^iot (hub|dps) delete' {
                $Leftover = $global:StubState.Leftovers[$Matches[1]][(Opt '--name')]
                if ($Leftover.id) { $global:StubState.Resources.Remove($Leftover.id) }
                $global:StubState.Leftovers[$Matches[1]].Remove((Opt '--name'))
                return ''
            }
            '^account show' { return '{"id":"00000000-0000-0000-0000-000000000000","user":{"name":"stub","type":"servicePrincipal"}}' }
            '^account get-access-token' { return "e30.$([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"oid":"caller-oid"}')).TrimEnd('=')).sig" }
            '^extension list' { if ($Joined -match 'table') { return 'azure-iot 0.30.0b2' } return '[{"name":"azure-iot","version":"0.30.0b2"}]' }
            '^group exists' { return 'false' }
            '^rest ' {
                $Url = Opt '--url'
                $Method = Opt '--method'
                if ($Url -notmatch 'management\.azure\.com') {
                    # DPS enrollment data plane.
                    return '{"attestation":{"symmetricKey":{"primaryKey":"a","secondaryKey":"b"}}}'
                }
                $Key = Get-StubKey $Url
                if ($Method -eq 'PUT' -and $global:StubState.DpsIdentityFailures -gt 0 -and $Key -like '*/provisioningservices/*') {
                    $global:StubState.DpsIdentityFailures--
                    Write-Error -ErrorAction Continue 'Bad Request({"code":400097,"message":"Unable to fetch credentials for <identity>. errorcode: IH400097."})'
                    $global:LASTEXITCODE = 1
                    return
                }
                if ($Method -eq 'PUT' -and $global:StubState.AdrNamespaceFailures -gt 0 -and $Key -like '*/microsoft.deviceregistry/namespaces/*') {
                    $global:StubState.AdrNamespaceFailures--
                    Write-Error -ErrorAction Continue 'Internal Server Error({"error":{"code":"PolicyEvaluationFailure"}})'
                    $global:LASTEXITCODE = 1
                    return
                }
                if ($Method -eq 'PUT') {
                    $Resource = $Body | ConvertFrom-Json
                    $Resource | Add-Member -Force id ([uri]$Url).AbsolutePath
                    if ($null -eq $Resource.properties) { $Resource | Add-Member -Force properties ([pscustomobject]@{}) }
                    $Resource.properties | Add-Member -Force provisioningState 'Succeeded'
                    if ($global:StubState.HubActivationSeconds -and $Key -like '*/microsoft.devices/iothubs/*') {
                        $Resource.properties.provisioningState = 'Activating'
                        $global:StubState.HubActiveAtSeconds = $global:StubState.ClockOffsetSeconds + $global:StubState.HubActivationSeconds
                    }
                    $Resource.properties | Add-Member -Force idScope '0ne00000000'
                    $Resource.properties | Add-Member -Force eventHubEndpoints ([pscustomobject]@{ events = [pscustomobject]@{ path = 'hub'; partitionCount = 4 } })
                    if ($Resource.identity) { $Resource.identity | Add-Member -Force principalId ([guid]::NewGuid().ToString()) }
                    $global:StubState.Resources[$Key] = $Resource
                    return ($Resource | ConvertTo-Json -Depth 20)
                }
                if ($global:StubState.Resources.ContainsKey($Key)) {
                    $Properties = $global:StubState.Resources[$Key].properties
                    if ($Properties.provisioningState -eq 'Activating' -and $global:StubState.ClockOffsetSeconds -ge $global:StubState.HubActiveAtSeconds) {
                        $Properties.provisioningState = 'Succeeded'
                    }
                    # The hub returns storage connection strings with the key masked.
                    return (($global:StubState.Resources[$Key] | ConvertTo-Json -Depth 20) -replace 'AccountKey=[^;"]*', 'AccountKey=****')
                }
                return '{"properties":{"provisioningState":"Succeeded"}}'
            }
            '^iot hub create' { return (New-StubHub (Opt '--name') (Opt '--resource-group') | ConvertTo-Json -Depth 20) }
            '^iot hub update' {
                if ((Opt '--fc') -and $global:StubState.HubUpdateFailures.Count -gt 0) {
                    $Failure = $global:StubState.HubUpdateFailures[0]
                    $global:StubState.HubUpdateFailures = @($global:StubState.HubUpdateFailures | Select-Object -Skip 1)
                    $global:LASTEXITCODE = 1
                    if ($Failure.Thrown) { throw $Failure.Message }
                    Write-Error -ErrorAction Continue $Failure.Message
                    return
                }
                # The azure-iot extension's update: GET, then refuse any non-GEN2 hub carrying ADR properties.
                $Hub = $global:StubState.Resources[(Get-StubHubKey)]
                if ($Hub.properties.deviceRegistry.namespaceResourceId -and $Hub.sku.name -ne 'GEN2') {
                    Write-Host 'ERROR: ADR properties are only supported for Generation2 IoT Hub SKUs.'
                    $global:LASTEXITCODE = 1
                    return
                }
                if (Opt '--fc') {
                    $Hub.properties | Add-Member -Force storageEndpoints ([pscustomobject]@{ '$default' = [pscustomobject]@{
                        connectionString = (Opt '--fcs'); containerName = (Opt '--fc'); sasTtlAsIso8601 = "PT$(Opt '--fileupload-sas-ttl')H" } })
                }
                if ((Opt '--fileupload-notifications') -eq 'true') {
                    $Hub.properties | Add-Member -Force enableFileUploadNotifications $true
                }
                return ''
            }
            '^iot hub connection-string show' { return 'HostName=stubhub.azure-devices.net;SharedAccessKeyName=iothubowner;SharedAccessKey=RkFLRQ==' }
            '^iot hub consumer-group list' { return '[{"name":"$Default"}]' }
            '^iot hub device-identity create' { return '{"authentication":{"symmetricKey":{"primaryKey":"a","secondaryKey":"b"}}}' }
            '^iot hub device-identity connection-string show' { return '{"connectionString":"HostName=hub.azure-devices.net;DeviceId=d;x509=true"}' }
            '^iot dps create' { return '{"id":"/dps","properties":{"idScope":"0ne00000000","deviceProvisioningHostName":"global.azure-devices-provisioning.net","serviceOperationsHostName":"dps.azure-devices-provisioning.net"}}' }
            '^iot dps connection-string show' { return 'HostName=dps.azure-devices-provisioning.net;SharedAccessKeyName=provisioningserviceowner;SharedAccessKey=RkFLRQ==' }
            '^iot dps certificate show' { return 'etag' }
            '^iot dps certificate generate-verification-code' { return '{"properties":{"verificationCode":"code"}}' }
            '^storage account create' {
                if ($global:StubState.StorageCreateFailures -gt 0) {
                    $global:StubState.StorageCreateFailures--
                    Write-Error -ErrorAction Continue '(StorageAccountOperationInProgress) An operation is currently performing on this storage account that requires exclusive access.'
                    $global:LASTEXITCODE = 1
                }
                return ''
            }
            '^storage (container create|account show-connection-string)' {
                if ($global:StubState.StorageKeyReadsThrottled -contains $Joined.Split(' ')[1]) {
                    $global:StubState.StorageKeyReadsThrottled = @($global:StubState.StorageKeyReadsThrottled | ?{ $_ -ne $Joined.Split(' ')[1] })
                    Write-Error -ErrorAction Continue "ERROR: Operation returned an invalid status 'Too Many Requests'"
                    $global:LASTEXITCODE = 1
                    return ''
                }
                if ($Joined -match '^storage account') { return $global:FakeStorageConnectionString }
                return ''
            }
            default { return '' }
        }
    }

    Import-Module $ModulePath -Force
    $Module = Get-Module AzIotSdkTest
    # ADR and RBAC plumbing is out of scope here; what matters is that the hub is linked, which is
    # what puts properties.deviceRegistry on it.
    & $Module {
        param([string]$Scenario)
        # A clock that Start-Sleep advances, so deadlines expire without waiting.
        function script:Start-Sleep { param([int]$Seconds) $global:StubState.ClockOffsetSeconds += $Seconds }
        function script:Get-Date {
            $Now = Microsoft.PowerShell.Utility\Get-Date @args
            if ($Now -is [datetime]) { $Now.AddSeconds($global:StubState.ClockOffsetSeconds) } else { $Now }
        }
        function script:Install-AzureIotCliExtension { }
        function script:Wait-AzRoleAssignment { }
        if ($Scenario -ne 'cert-mgmt-adr-namespace-transient') {
            function script:New-AdrNamespace { [pscustomobject]@{ id = '/adr'; identity = [pscustomobject]@{ principalId = 'adr-principal' } } }
        }
        function script:New-AdrCertificateAuthority { }
        function script:Sync-DpsAdrConfiguration { }
        function script:Connect-AdrNamespace {
            param($NamespaceId, $Location, $IotHubId, $DpsId, $ExpectedPrincipalId)
            Add-Content -Path $global:StubState.Log -Value '{"argv":["<Connect-AdrNamespace>"]}'
            $Hub = $global:StubState.Resources[(Get-StubHubKey)]
            $Hub.properties | Add-Member -Force deviceRegistry ([pscustomobject]@{ namespaceResourceId = $NamespaceId })
            $Default = $Hub.properties.storageEndpoints.'$default'
            switch ($global:StubState.LinkChange) {
                'drops-file-upload' { $Hub.properties.PSObject.Properties.Remove('storageEndpoints') }
                'changes-sas-ttl' { $Default.sasTtlAsIso8601 = 'PT2H' }
                'changes-storage-account' { $Default.connectionString = $Default.connectionString -replace 'AccountName=[^;]+', 'AccountName=other' }
            }
        }
    } $RunScenario

    $env:AZ_IOT_MODULE = $ModulePath
    $env:AZ_IOT_RG_NAME = 'StubRg'
    $env:AZ_IOT_RG_PREFIX = ''
    $env:AZ_IOT_LOCATION = 'eastus2euap'
    $env:AZ_IOT_ENABLE_ADU = 'None'
    $env:AZ_IOT_ENABLE_CERT_MGMT = if ($RunScenario -like 'cert-mgmt*') { 'true' } else { 'false' }
    $global:StubState.LinkChange = if ($RunScenario -like 'cert-mgmt-link-*') { $RunScenario -replace '^cert-mgmt-link-', '' } else { $null }
    $global:StubState.AdrNamespaceFailures = if ($RunScenario -eq 'cert-mgmt-adr-namespace-transient') { 1 } else { 0 }
    # Seconds of the fake clock a created hub stays Activating; 0: Succeeded at once.
    $global:StubState.HubActivationSeconds = if ($RunScenario -eq 'cert-mgmt-hub-slow-activation') { 1800 } else { 0 }
    $global:StubState.DpsIdentityFailures = if ($RunScenario -eq 'cert-mgmt-dps-identity-transient') { 1 } else { 0 }
    # Queued failures of the file upload 'az iot hub update'; Thrown as under Windows PowerShell 5.1.
    $global:StubState.HubUpdateFailures = @(switch ($RunScenario) {
        'no-cert-mgmt-hub-update-throttled' { @(@{ Message = "Operation returned an invalid status 'Too Many Requests'" }) }
        'no-cert-mgmt-hub-update-internal-error' { @(@{ Message = 'ERROR: (IotHubUpdateFailed) An internal error occurred while updating IotHub'; Thrown = $true }) }
    })
    $global:StubState.StorageCreateFailures = if ($RunScenario -eq 'no-cert-mgmt-storage-operation-in-progress') { 1 } else { 0 }
    # 'container' and/or 'account' (show-connection-string) are throttled once.
    $global:StubState.StorageKeyReadsThrottled = if ($RunScenario -eq 'no-cert-mgmt-storage-key-reads-throttled') { @('container', 'account') } else { @() }
    # Queued failures of 'az iot <hub|dps> create': Code is the IoT error code, Leaves the state of the
    # resource the failed create leaves behind (nothing when unset), and Becomes the states successive
    # 'az iot <hub|dps> show' calls then report.
    $global:StubState.Leftovers = @{ hub = @{}; dps = @{} }
    $global:StubState.LeftoverStates = @{ hub = @(); dps = @() }
    $global:StubState.CreateFailures = switch ($RunScenario) {
        'no-cert-mgmt-dps-server-error' { @{ hub = @(); dps = @(@{ Code = '500019'; Leaves = 'ActivationFailed' }, @{ Code = '500019'; Leaves = 'ActivationFailed' }) } }
        'no-cert-mgmt-dps-server-error-left-active' { @{ hub = @(); dps = @(@{ Code = '500019'; Leaves = 'Active' }) } }
        'no-cert-mgmt-dps-server-error-exhausted' { @{ hub = @(); dps = @(@{ Code = '500019' }, @{ Code = '500019' }, @{ Code = '500019' }) } }
        'no-cert-mgmt-dps-client-error' { @{ hub = @(); dps = @(@{ Code = '400016' }) } }
        'no-cert-mgmt-dps-client-error-thrown' { @{ hub = @(); dps = @(@{ Code = '400016'; Thrown = $true }) } }
        'no-cert-mgmt-hub-server-error' { @{ hub = @(@{ Code = '500001'; Leaves = 'ActivationFailed' }); dps = @() } }
        'no-cert-mgmt-hub-server-error-thrown' { @{ hub = @(@{ Code = '500001'; Thrown = $true }); dps = @() } }
        'no-cert-mgmt-hub-name-held' { @{ hub = @(@{ Code = '400004' }); dps = @() } }
        'no-cert-mgmt-hub-name-held-left-activating' { @{ hub = @(@{ Code = '400004'; Leaves = 'Activating'; Becomes = @('Transitioning', 'Active') }); dps = @() } }
        'no-cert-mgmt-hub-name-held-stuck-activating' { @{ hub = @(@{ Code = '400004'; Leaves = 'Activating' }); dps = @() } }
        default { @{ hub = @(); dps = @() } }
    }
    $env:AZ_IOT_ENABLE_FILE_UPLOAD = 'true'
    $env:AZ_IOT_DISABLE_LOCAL_AUTH = if ($RunScenario -like '*-disable-local-auth') { 'true' } else { 'false' }
    $env:AZ_IOT_ROUTE_TELEMETRY = 'false'
    $env:AZ_IOT_TELEMETRY_CONSUMER_GROUPS = ''
    $env:AZ_IOT_HUB_X509_DEVICES = '1'
    $env:AZ_IOT_DPS_INDIVIDUAL = '1'
    $env:AZ_IOT_DPS_GROUP_DEVICES = '0'
    $env:AZ_IOT_DPS_SK_GROUP_DEVICES = '0'
    $env:AZ_IOT_CONFIG_CMDLET = 'New-AzIotCSDKE2ETestConfig'
    $env:AZ_IOT_CONFIG_TARGET = 'bash'
    $env:AZ_IOT_OUT_FILE = Join-Path $StateDir "$RunScenario-config.sh"
    $env:GITHUB_OUTPUT = Join-Path $StateDir "$RunScenario-output.txt"

    # Fixed resource names keep transcripts comparable across module versions.
    # The wrapper keeps the original's parameters, so switches passed as -Name:$Value still bind.
    & $Module {
        $script:ProvisionTestEnvironment = (Get-Command New-AzIotTestEnvironment).ScriptBlock
        $ParamBlock = $script:ProvisionTestEnvironment.Ast.Body.ParamBlock.Extent.Text
        $Names = '$PSBoundParameters.IotHubName = "stubhub"; $PSBoundParameters.DpsName = "stubdps"; $PSBoundParameters.StorageAccountName = "stoaccstub"'
        Set-Item -Path function:script:New-AzIotTestEnvironment -Value ([scriptblock]::Create("$ParamBlock`n$Names`n& `$script:ProvisionTestEnvironment @PSBoundParameters"))
    }

    $ScriptPath = $ActionPath
    if ($RunScenario -eq 'ado-template') {
        # As Azure Pipelines renders the template's env: booleans as True/False, the consumer group
        # list joined with commas.
        $ScriptPath = $AdoTemplatePath
        $env:AZ_IOT_FRAMEWORK_ROOT = $RepoRoot
        $env:AZ_IOT_ENABLE_CERT_MGMT = 'False'
        $env:AZ_IOT_ENABLE_FILE_UPLOAD = 'True'
        $env:AZ_IOT_DISABLE_LOCAL_AUTH = 'True'
        $env:AZ_IOT_ROUTE_TELEMETRY = 'True'
        $env:AZ_IOT_TELEMETRY_CONSUMER_GROUPS = 'e2e-0,e2e-1'
        $env:AZ_IOT_HUB_X509_DEVICES = '2'
        $env:AZ_IOT_DPS_SK_GROUP_DEVICES = '1'
        $env:AZ_IOT_CONFIG_TARGET = 'powershell'
        $env:AZ_IOT_OUT_FILE = Join-Path $StateDir "$RunScenario-config.ps1"
        Remove-Item Env:GITHUB_OUTPUT
        # The route itself is covered by Test-TelemetryEventHubRoute.ps1.
        & $Module {
            function script:Add-AzIotEventHubTelemetryRoute {
                param($ResourceGroup, $IotHubName, $Location, $ConsumerGroups, [switch]$KeepBuiltInEndpointRoute)
                $Call = "<Add-AzIotEventHubTelemetryRoute $($ConsumerGroups -join ',') KeepBuiltInEndpointRoute=$KeepBuiltInEndpointRoute>"
                Add-Content -Path $global:StubState.Log -Value (@{ argv = @($Call) } | ConvertTo-Json -Compress)
                [TelemetryEventHubInfo]::FromHashtable(@{ FullyQualifiedNamespace = 'ns.servicebus.windows.net'; Name = 'telemetry'; PartitionCount = 4; ConsumerGroups = $ConsumerGroups; ReadableAfterUnixSeconds = 1 })
            }
        }
    }

    . ([scriptblock]::Create((Get-ActionInlineScript -Path $ScriptPath)))

    $Hub = $global:StubState.Resources[(Get-StubHubKey)]
    Set-Content -Path (Join-Path $StateDir "$RunScenario-hub.json") -Value ($Hub | ConvertTo-Json -Depth 20)
    exit 0
}

# ---- parent: run scenarios and assert ----------------------------------------------------------
$Pwsh = (Get-Process -Id $PID).Path
$StateDir = Join-Path ([IO.Path]::GetTempPath()) "fu-test-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $StateDir | Out-Null
$Problems = New-Object System.Collections.Generic.List[string]

function Invoke-Scenario([string]$Name) {
    $Output = & $Pwsh -NoProfile -File $PSCommandPath -RunScenario $Name -StateDir $StateDir 2>&1 | Out-String
    $ExitCode = $LASTEXITCODE
    $LogPath = Join-Path $StateDir "$Name.jsonl"
    $Calls = @()
    if (Test-Path $LogPath) { $Calls = @(Get-Content $LogPath | %{ $_ | ConvertFrom-Json }) }
    $HubPath = Join-Path $StateDir "$Name-hub.json"
    $Hub = if (Test-Path $HubPath) { Get-Content -Raw $HubPath | ConvertFrom-Json } else { $null }
    if ($TranscriptDir) {
        New-Item -ItemType Directory -Force -Path $TranscriptDir | Out-Null
        Copy-Item $LogPath (Join-Path $TranscriptDir "$Name.jsonl") -ErrorAction SilentlyContinue
    }
    [pscustomobject]@{ Name = $Name; ExitCode = $ExitCode; Output = $Output; Calls = $Calls; Hub = $Hub }
}

function Assert([bool]$Condition, [string]$Message) { if (-not $Condition) { $Problems.Add($Message) } }

function Find-Call($Run, [scriptblock]$Predicate) {
    for ($i = 0; $i -lt $Run.Calls.Count; $i++) { if (& $Predicate ($Run.Calls[$i].argv -join ' ') $Run.Calls[$i]) { return $i } }
    return -1
}

# The resource types whose api-versions were checked before the resource group was created.
function Get-CheckedArmApiVersions($Run) {
    $Group = Find-Call $Run { param($j) $j -match '^rest --method PUT --url \S+/resourcegroups/[^/]+\?' }
    if ($Group -lt 0) { return @('no resource group create found') }
    @(for ($i = 0; $i -lt $Run.Calls.Count; $i++) {
        if (($Run.Calls[$i].argv -join ' ') -match '^rest --method GET --url https://([^/]+)/subscriptions/[^/]+/providers/([^?]+)\?api-version=(\S+) ') {
            if ($i -gt $Group) { "late:$($Matches[2])" } else { "$($Matches[1])/$($Matches[2])@$($Matches[3])" }
        }
    })
}

function Assert-FileUploadState($Run) {
    $Default = $Run.Hub.properties.storageEndpoints.'$default'
    Assert ($Default.containerName -eq 'iothubuploads') "$($Run.Name): hub storageEndpoints.`$default.containerName is '$($Default.containerName)'."
    Assert ($Default.connectionString -eq $FakeStorageConnectionString) "$($Run.Name): hub storage connection string not set."
    Assert ($Default.sasTtlAsIso8601 -eq 'PT1H') "$($Run.Name): hub sasTtlAsIso8601 is '$($Default.sasTtlAsIso8601)'."
    Assert ($Run.Hub.properties.enableFileUploadNotifications -eq $true) "$($Run.Name): hub enableFileUploadNotifications is not true."
    $Storage = Find-Call $Run { param($j) $j -match '^storage account create .*--allow-blob-public-access false' }
    Assert ($Storage -ge 0) "$($Run.Name): 'az storage account create' must pass --allow-blob-public-access false."
}

try {
    # Certificate management + file upload: no `az iot hub update` may run once the hub is linked.
    $Run = Invoke-Scenario 'cert-mgmt'
    Assert ($Run.ExitCode -eq 0) "cert-mgmt: provisioning exited $($Run.ExitCode): $(($Run.Output -split "`n" | Select-String 'ERROR|Exception|\| [A-Z]' | Select-Object -First 4) -join ' | ')"
    $HubPut = Find-Call $Run { param($j, $c) $j -match '^rest --method PUT .*/IotHubs/stubhub\?' }
    $Link = Find-Call $Run { param($j) $j -eq '<Connect-AdrNamespace>' }
    $Storage = Find-Call $Run { param($j) $j -match '^storage account create' }
    $Container = Find-Call $Run { param($j) $j -match '^storage container create' }
    Assert ($HubPut -ge 0 -and $Link -gt $HubPut) "cert-mgmt: hub PUT ($HubPut) must precede the ADR link ($Link)."
    Assert ($Storage -ge 0 -and $Storage -lt $HubPut -and $Container -lt $HubPut) "cert-mgmt: storage account ($Storage) and container ($Container) must be created before the hub PUT ($HubPut)."
    Assert ((Find-Call $Run { param($j) $j -match '^iot hub update' }) -lt 0) "cert-mgmt: 'az iot hub update' must not be called."
    $Checked = (Get-CheckedArmApiVersions $Run) -join ' '
    Assert ($Checked -eq 'management.azure.com/Microsoft.Devices/IotHubs@2026-06-01-preview management.azure.com/Microsoft.DeviceRegistry/namespaces@2026-11-01-preview eastus2euap.management.azure.com/Microsoft.Devices/provisioningServices@2026-03-01-preview') "cert-mgmt: api-versions checked before the resource group: '$Checked'."
    if ($HubPut -ge 0) {
        $Body = $Run.Calls[$HubPut].body | ConvertFrom-Json
        $Default = $Body.properties.storageEndpoints.'$default'
        Assert ($Default.containerName -eq 'iothubuploads' -and $Default.connectionString -eq $FakeStorageConnectionString -and $Default.sasTtlAsIso8601 -eq 'PT1H') "cert-mgmt: hub PUT body lacks storageEndpoints.`$default: $($Run.Calls[$HubPut].body)"
        Assert ($Body.properties.enableFileUploadNotifications -eq $true) "cert-mgmt: hub PUT body lacks enableFileUploadNotifications=true."
        Assert ($Body.sku.name -eq 'S1' -and $Body.identity.type -eq 'SystemAssigned' -and $Body.properties.disableLocalAuth -eq $false -and $Body.properties.minTlsVersion -eq '1.2') "cert-mgmt: hub PUT body lost its existing settings."
        Assert (($Run.Calls[$HubPut].argv -join ' ') -match 'api-version=2026-06-01-preview') "cert-mgmt: hub PUT not at the module's IoT Hub api-version."
    }
    $LastReadBack = -1
    for ($i = 0; $i -lt $Run.Calls.Count; $i++) { if (($Run.Calls[$i].argv -join ' ') -match '^rest --method GET .*/IotHubs/stubhub\?') { $LastReadBack = $i } }
    Assert ($LastReadBack -gt $Link) "cert-mgmt: the hub's file upload settings must be read back after the ADR link."
    Assert-FileUploadState $Run

    # A link that drops or changes the settings must fail provisioning rather than pass it silently.
    foreach ($Change in 'drops-file-upload', 'changes-sas-ttl', 'changes-storage-account') {
        $Run = Invoke-Scenario "cert-mgmt-link-$Change"
        Assert ($Run.ExitCode -ne 0 -and $Run.Output -match 'lost its file upload settings') "cert-mgmt-link-$($Change): provisioning should fail on the read-back (exit $($Run.ExitCode))."
    }

    # A hub that stays Activating past 20 minutes is waited for, not abandoned.
    $Run = Invoke-Scenario 'cert-mgmt-hub-slow-activation'
    $HubReads = @($Run.Calls | ?{ ($_.argv -join ' ') -match '^rest --method GET .*/IotHubs/stubhub\?' }).Count
    Assert ($Run.ExitCode -eq 0 -and $HubReads -gt 180) "cert-mgmt-hub-slow-activation: expected success after the hub was Activating for 1800 s (exit $($Run.ExitCode), $HubReads hub reads)."

    # A DPS create rejected while its identity is being issued is retried.
    $Run = Invoke-Scenario 'cert-mgmt-dps-identity-transient'
    $DpsPuts = @($Run.Calls | ?{ ($_.argv -join ' ') -match '^rest --method PUT .*/provisioningServices/stubdps\?' }).Count
    Assert ($Run.ExitCode -eq 0 -and $DpsPuts -eq 2) "cert-mgmt-dps-identity-transient: expected success after 2 DPS PUTs (exit $($Run.ExitCode), $DpsPuts PUTs)."

    # An ADR namespace create failing with a transient ARM error is retried.
    $Run = Invoke-Scenario 'cert-mgmt-adr-namespace-transient'
    $NamespacePuts = @($Run.Calls | ?{ ($_.argv -join ' ') -match '^rest --method PUT .*/Microsoft\.DeviceRegistry/namespaces/[^/?]+\?' }).Count
    Assert ($Run.ExitCode -eq 0 -and $NamespacePuts -eq 2) "cert-mgmt-adr-namespace-transient: expected success after 2 namespace PUTs (exit $($Run.ExitCode), $NamespacePuts PUTs)."

    # No certificate management: the CLI calls stay exactly as they were.
    $Run = Invoke-Scenario 'no-cert-mgmt'
    Assert ($Run.ExitCode -eq 0) "no-cert-mgmt: provisioning exited $($Run.ExitCode)."
    $Updates = @($Run.Calls | ?{ ($_.argv -join ' ') -match '^iot hub update' } | %{ $_.argv -join ' ' })
    $Expected = @(
        "iot hub update --name stubhub --resource-group StubRg --fcs $FakeStorageConnectionString --fc iothubuploads --fileupload-sas-ttl 1 --fileupload-notifications true --only-show-errors"
    )
    Assert (($Updates -join "`n") -ceq ($Expected -join "`n")) "no-cert-mgmt: 'az iot hub update' calls differ:`n  got:      $($Updates -join "`n            ")`n  expected: $($Expected -join "`n            ")"
    Assert ((Find-Call $Run { param($j) $j -match '^rest .*/IotHubs/' }) -lt 0) "no-cert-mgmt: the hub must not be written through ARM."
    Assert (@(Get-CheckedArmApiVersions $Run).Count -eq 0) "no-cert-mgmt: no preview api-version is used, so none may be checked: $((Get-CheckedArmApiVersions $Run) -join ' ')"
    Assert ((Find-Call $Run { param($j) $j -match '^iot hub create' }) -lt (Find-Call $Run { param($j) $j -match '^storage account create' })) "no-cert-mgmt: storage must still be created after the hub."
    Assert-FileUploadState $Run
    Assert ((Find-Call $Run { param($j) $j -match '--disable-local-auth|--auth-type|--authentication-type|^role assignment' }) -lt 0) "no-cert-mgmt: local auth must stay on by default."

    # Local auth disabled: the hub takes Entra ID only, so the DPS links with its own identity and
    # device management signs in as the caller, after the caller is granted the data-plane role.
    $Run = Invoke-Scenario 'no-cert-mgmt-disable-local-auth'
    Assert ($Run.ExitCode -eq 0) "no-cert-mgmt-disable-local-auth: provisioning exited $($Run.ExitCode): $(($Run.Output -split "`n" | Select-String 'ERROR|Exception' | Select-Object -First 4) -join ' | ')"
    Assert ((Find-Call $Run { param($j) $j -match '^iot hub create .*--disable-local-auth true' }) -ge 0) "no-cert-mgmt-disable-local-auth: 'az iot hub create' must pass --disable-local-auth true."
    $Checked = (Get-CheckedArmApiVersions $Run) -join ' '
    Assert ($Checked -eq 'eastus2euap.management.azure.com/Microsoft.Devices/provisioningServices@2026-03-01-preview') "no-cert-mgmt-disable-local-auth: api-versions checked before the resource group: '$Checked'."
    $DpsPut = Find-Call $Run { param($j) $j -match '^rest --method PUT .*/provisioningServices/stubdps\?' }
    Assert ($DpsPut -ge 0 -and ($Run.Calls[$DpsPut].body | ConvertFrom-Json).identity.type -eq 'SystemAssigned') "no-cert-mgmt-disable-local-auth: the DPS must be created with a system-assigned identity."
    $CallerGrant = Find-Call $Run { param($j) $j -match "^role assignment create --assignee-object-id caller-oid --assignee-principal-type ServicePrincipal --role 4fc6c259-987e-4a07-842e-c321cc9d413f --scope /subscriptions/.*/iothubs/stubhub " }
    $DpsGrant = Find-Call $Run { param($j) $j -match '^role assignment create .*--role 4fc6c259-987e-4a07-842e-c321cc9d413f --scope /subscriptions/.*/iothubs/stubhub ' -and $j -notmatch 'caller-oid' }
    $Link = Find-Call $Run { param($j, $c) $j -match '^rest --method PUT .*/provisioningServices/stubdps\?' -and @(($c.body | ConvertFrom-Json).properties.iotHubs | Where-Object { $_.authenticationType -eq 'SystemAssigned' -and $_.hostName -eq 'stubhub.azure-devices.net' -and -not $_.connectionString }).Count -gt 0 }
    $FirstDevice = Find-Call $Run { param($j) $j -match '^iot hub device-identity create' }
    Assert ($CallerGrant -ge 0 -and $FirstDevice -gt $CallerGrant) "no-cert-mgmt-disable-local-auth: the caller's IoT Hub Data Contributor grant ($CallerGrant) must precede device creation ($FirstDevice)."
    Assert ($DpsGrant -ge 0 -and $Link -gt $DpsGrant) "no-cert-mgmt-disable-local-auth: the DPS identity's grant ($DpsGrant) must precede an identity-based link ($Link)."
    Assert ((Find-Call $Run { param($j) $j -match '^iot dps linked-hub' }) -lt 0) "no-cert-mgmt-disable-local-auth: the link must go through ARM (the pinned azure-iot extension has no --authentication-type)."
    Assert ((Find-Call $Run { param($j) $j -match '^iot hub device-identity' -and $j -notmatch '--auth-type login' }) -lt 0) "no-cert-mgmt-disable-local-auth: every 'az iot hub device-identity' call must pass --auth-type login."
    Assert-FileUploadState $Run

    $Run = Invoke-Scenario 'cert-mgmt-disable-local-auth'
    Assert ($Run.ExitCode -eq 0) "cert-mgmt-disable-local-auth: provisioning exited $($Run.ExitCode)."
    $HubPut = Find-Call $Run { param($j) $j -match '^rest --method PUT .*/IotHubs/stubhub\?' }
    Assert ($HubPut -ge 0 -and ($Run.Calls[$HubPut].body | ConvertFrom-Json).properties.disableLocalAuth -eq $true) "cert-mgmt-disable-local-auth: the hub PUT must set disableLocalAuth true."
    Assert ((Find-Call $Run { param($j) $j -match '^iot hub device-identity' -and $j -notmatch '--auth-type login' }) -lt 0) "cert-mgmt-disable-local-auth: every 'az iot hub device-identity' call must pass --auth-type login."
    Assert ((Find-Call $Run { param($j) $j -match '^iot dps linked-hub' }) -lt 0) "cert-mgmt-disable-local-auth: ADR links the hub, not the DPS."
    Assert-FileUploadState $Run

    # The Azure Pipelines template passes the same arguments as the action.
    $Run = Invoke-Scenario 'ado-template'
    Assert ($Run.ExitCode -eq 0) "ado-template: provisioning exited $($Run.ExitCode): $(($Run.Output -split "`n" | Select-String 'ERROR|Exception|\| [A-Z]' | Select-Object -First 4) -join ' | ')"
    Assert ((Find-Call $Run { param($j) $j -match '^iot hub create .*--disable-local-auth true' }) -ge 0) "ado-template: disableLocalAuth was not passed."
    Assert ((Find-Call $Run { param($j) $j -ceq '<Add-AzIotEventHubTelemetryRoute e2e-0,e2e-1 KeepBuiltInEndpointRoute=False>' }) -ge 0) "ado-template: the telemetry route was not added with consumer groups e2e-0 and e2e-1."
    $X509Devices = @($Run.Calls | ?{ ($_.argv -join ' ') -match '^iot hub device-identity create .*--am x509_thumbprint' }).Count
    Assert ($X509Devices -eq 2) "ado-template: created $X509Devices X.509 thumbprint devices, expected 2."
    $ConfigPath = Join-Path $StateDir 'ado-template-config.ps1'
    $Config = if (Test-Path $ConfigPath) { Get-Content -Raw $ConfigPath } else { '' }
    Assert ($Config -match '(?m)^\$env:IOTHUB_EVENTHUB_READABLE_AFTER_UNIX_SECONDS = "1"' -and $Config -match '(?m)^\$env:IOT_DPS_SYMM_KEY_GROUP_ENROLLMENT_ID = ') "ado-template: the PowerShell test configuration lacks the Event Hub or symmetric key group values."
    Assert-FileUploadState $Run

    # A throttled (429) or internal-error file upload update, a storage account create that finds
    # the account busy, and throttled storage key reads are retried.
    foreach ($Case in @(
        @{ Name = 'no-cert-mgmt-hub-update-throttled'; Calls = @('^iot hub update .*--fc ') },
        @{ Name = 'no-cert-mgmt-hub-update-internal-error'; Calls = @('^iot hub update .*--fc ') },
        @{ Name = 'no-cert-mgmt-storage-operation-in-progress'; Calls = @('^storage account create ') },
        @{ Name = 'no-cert-mgmt-storage-key-reads-throttled'; Calls = @('^storage container create ', '^storage account show-connection-string ') }
    )) {
        $Run = Invoke-Scenario $Case.Name
        foreach ($Call in $Case.Calls) {
            $Attempts = @($Run.Calls | ?{ ($_.argv -join ' ') -match $Call }).Count
            Assert ($Run.ExitCode -eq 0 -and $Attempts -eq 2) "$($Case.Name): expected '$Call' to succeed after 2 attempts (exit $($Run.ExitCode), $Attempts attempts)."
        }
        Assert-FileUploadState $Run
    }

    # A server-side (5xx) create failure is retried, first reusing an Active leftover or deleting any
    # other; a client-side (4xx) one fails at once, except a hub name still held (IH400004), likely by
    # the failed request itself. A leftover still being created is waited for, up to 15 minutes, and
    # never deleted. Calls are listed in order, e.g. 'create list delete'.
    $RetryCases = @(
        @{ Name = 'no-cert-mgmt-dps-server-error';             Type = 'dps'; Succeeds = $true;  Calls = 'create list delete create list delete create' }
        @{ Name = 'no-cert-mgmt-dps-server-error-left-active'; Type = 'dps'; Succeeds = $true;  Calls = 'create list' }
        @{ Name = 'no-cert-mgmt-dps-server-error-exhausted';   Type = 'dps'; Succeeds = $false; Calls = 'create list create list create' }
        @{ Name = 'no-cert-mgmt-dps-client-error';             Type = 'dps'; Succeeds = $false; Calls = 'create' }
        @{ Name = 'no-cert-mgmt-dps-client-error-thrown';      Type = 'dps'; Succeeds = $false; Calls = 'create' }
        @{ Name = 'no-cert-mgmt-hub-server-error';             Type = 'hub'; Succeeds = $true;  Calls = 'create list delete create' }
        @{ Name = 'no-cert-mgmt-hub-server-error-thrown';      Type = 'hub'; Succeeds = $true;  Calls = 'create list create' }
        @{ Name = 'no-cert-mgmt-hub-name-held';                Type = 'hub'; Succeeds = $true;  Calls = 'create list create' }
        @{ Name = 'no-cert-mgmt-hub-name-held-left-activating'; Type = 'hub'; Succeeds = $true; Calls = 'create list show show' }
        # 30 reads, 30 seconds apart, then the wait gives up.
        @{ Name = 'no-cert-mgmt-hub-name-held-stuck-activating'; Type = 'hub'; Succeeds = $false; Calls = "create list $(@('show') * 30 -join ' ')"; Output = "still in state 'Activating' after 15 minutes" }
    )
    foreach ($Case in $RetryCases) {
        $Run = Invoke-Scenario $Case.Name
        $Calls = @($Run.Calls | %{ $_.argv -join ' ' } | ?{ $_ -match "^iot $($Case.Type) (create|list|delete|show) " -and $_ -notmatch '--query' } | %{ $_.Split(' ')[2] }) -join ' '
        Assert ($Calls -eq $Case.Calls) "$($Case.Name): 'az iot $($Case.Type)' calls are '$Calls', expected '$($Case.Calls)'."
        Assert (($Run.ExitCode -eq 0) -eq $Case.Succeeds) "$($Case.Name): provisioning exited $($Run.ExitCode)."
        if ($Case.Output) { Assert ($Run.Output -match [regex]::Escape($Case.Output)) "$($Case.Name): output lacks `"$($Case.Output)`"." }
        if ($Case.Succeeds) { Assert-FileUploadState $Run }
    }
}
finally {
    Remove-Item -Recurse -Force -Path $StateDir -ErrorAction SilentlyContinue
}

if ($Problems.Count -gt 0) {
    $Problems | %{ Write-Host "FAIL: $_" }
    exit 1
}
Write-Host "OK: file upload with and without certificate management or local auth."
# Run dot-sourced (GitHub's pwsh shell), the host would otherwise exit with the last scenario's code.
exit 0
