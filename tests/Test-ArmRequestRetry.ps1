<#
.SYNOPSIS
Checks that the ARM helpers retry throttling (429), that the api-version check probes ARM itself,
that a timed-out ADR link is re-submitted once, and that the az IoT extension wheel download retries
a 503 and fails fast on a 404, with `az` stubbed.

.DESCRIPTION
Provisions nothing and needs no credentials. `az` is replaced by a stub that answers each call with
the next scripted response.

.EXAMPLE
pwsh -NoProfile -File tests/Test-ArmRequestRetry.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$RepoRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $RepoRoot 'scripts/AzIotSdkTest/AzIotSdkTest.psd1') -Force
$Module = Get-Module AzIotSdkTest
& $Module {
    function script:Start-Sleep { param([int]$Seconds) $global:Stub.Sleeps.Add($Seconds) }
}

# A throttled ADR namespace create, as the resource provider reports it.
$ThrottledIdentityOperation = 'ERROR: {"error":{"code":"FailedIdentityOperation","message":"Identity operation for resource ''/subscriptions/s/resourceGroups/rg/providers/Microsoft.DeviceRegistry/namespaces/ns'' failed with error ''Failed to perform resource identity operation. Status: ''429''. Response: ''{\"error\":{\"code\":\"429\",\"message\":\"Request is temporarily throttled because tenant 00000000-0000-0000-0000-000000000000 has issued too many requests. Retry after 5 seconds.\"}}''.''."}}'

function global:Reset-Stub([object[]]$Responses) {
    # Each response is a string (stdout of a successful call) or @{ Error = '...' } (a failed call).
    $global:Stub = @{
        Calls = New-Object System.Collections.Generic.List[string]
        Responses = New-Object System.Collections.Generic.Queue[object]
        Sleeps = New-Object System.Collections.Generic.List[int]
    }
    foreach ($Response in $Responses) { $global:Stub.Responses.Enqueue($Response) }
}

function global:az {
    $Joined = @($args | %{ "$_" }) -join ' '
    $global:Stub.Calls.Add($Joined)
    $global:LASTEXITCODE = 0
    $Response = if ($global:Stub.Responses.Count -gt 0) { $global:Stub.Responses.Dequeue() } else { '{}' }
    if ($Response -is [hashtable]) {
        Write-Error -ErrorAction Continue $Response.Error
        $global:LASTEXITCODE = 1
        return
    }
    return $Response
}

$Problems = New-Object System.Collections.Generic.List[string]
function Assert([bool]$Condition, [string]$Message) { if (-not $Condition) { $Problems.Add($Message) } }
$Url = 'https://management.azure.com/subscriptions/s/resourceGroups/rg/providers/Microsoft.DeviceRegistry/namespaces/ns?api-version=2026-11-01-preview'

# The throttling pattern matches the wrapped 429 and the plain one, not a 429 inside an id.
$Pattern = & $Module { $script:ArmThrottlingPattern }
Assert ($ThrottledIdentityOperation -match $Pattern) "pattern: the throttled FailedIdentityOperation must match."
Assert ('ERROR: Too Many Requests({"error":{"code":"TooManyRequests"}})' -match $Pattern) "pattern: a plain 429 must match."
Assert (-not ('ERROR: (BadRequest) Invalid. Correlation id 4290-1429-0429' -match $Pattern)) "pattern: a 429 inside an id must not match."
Assert ($ThrottledIdentityOperation -match (& $Module { $script:ArmTransientPattern })) "pattern: the transient ARM pattern must include throttling."

# Invoke-AzRest retries a throttled call with backoff, and returns what the retry answered.
Reset-Stub @(@{ Error = $ThrottledIdentityOperation }, @{ Error = 'ERROR: Too Many Requests' }, '{"name":"ns"}')
$Result = & $Module { param($Url) Invoke-AzRest -Method PUT -Url $Url -Body @{ location = 'x' } } $Url
Assert ($Stub.Calls.Count -eq 3 -and $Result.name -eq 'ns') "rest-throttled: expected 3 calls and the third answer, got $($Stub.Calls.Count) call(s) and '$($Result | ConvertTo-Json -Compress)'."
Assert ((@($Stub.Sleeps) -join ',') -eq '10,20') "rest-throttled: expected backoff 10,20, got '$(@($Stub.Sleeps) -join ',')'."

# Throttled on every attempt: gives up after the last one, and the error says why.
Reset-Stub @(1..10 | %{ @{ Error = $ThrottledIdentityOperation } })
$Thrown = $null
try { & $Module { param($Url) Invoke-AzRest -Url $Url } $Url | Out-Null } catch { $Thrown = $_.Exception.Message }
Assert ($Stub.Calls.Count -eq 4 -and "$Thrown" -match 'temporarily throttled' -and "$Thrown" -match '^ERROR: "GET https://management') "rest-exhausted: expected 4 calls and the throttling error, got $($Stub.Calls.Count) call(s) and '$Thrown'."

# Any other failure is not retried, and its text is in the error.
Reset-Stub @(@{ Error = 'ERROR: (ResourceNotFound) The resource was not found.' }, '{}')
$Thrown = $null
try { & $Module { param($Url) Invoke-AzRest -Url $Url } $Url | Out-Null } catch { $Thrown = $_.Exception.Message }
Assert ($Stub.Calls.Count -eq 1 -and "$Thrown" -match 'ResourceNotFound' -and $Stub.Sleeps.Count -eq 0) "rest-other: expected 1 call and the error text, got $($Stub.Calls.Count) call(s) and '$Thrown'."

# AllowFailure still answers $null on any failure, without retrying.
Reset-Stub @(@{ Error = 'ERROR: Too Many Requests' }, '{}')
$Result = & $Module { param($Url) Invoke-AzRest -Url $Url -AllowFailure } $Url
Assert ($null -eq $Result -and $Stub.Calls.Count -eq 1) "rest-allow-failure: expected `$null after 1 call, got $($Stub.Calls.Count) call(s)."

# Invoke-WithRetry retries throttling whatever -RetryOnPattern says.
Reset-Stub @(@{ Error = 'ERROR: Too Many Requests' }, '"done"')
$Result = & $Module { Invoke-WithRetry -Step 'throttled' -RetryOnPattern 'NeverMatches' -ThrowOnFailure -Command { az iot hub show --only-show-errors | ConvertFrom-Json } }
Assert ($Result -eq 'done' -and $Stub.Calls.Count -eq 2) "with-retry: expected the second answer after 2 calls, got '$Result' after $($Stub.Calls.Count)."

# New-AzArmResource: a create still throttled after Invoke-AzRest's own retries is retried again,
# then waited for and read back.
Reset-Stub (@(1..4 | %{ @{ Error = $ThrottledIdentityOperation } }) + @('{"name":"ns"}', '{"properties":{"provisioningState":"Succeeded"}}', '{"name":"ns","id":"/ns"}'))
$Result = & $Module { param($Url) New-AzArmResource -Url $Url -Step 'ADR namespace' -Body @{ location = 'x' } } $Url
Assert ($Result.id -eq '/ns' -and $Stub.Calls.Count -eq 7) "arm-resource: expected the resource after 7 calls, got '$($Result | ConvertTo-Json -Compress)' after $($Stub.Calls.Count)."

# New-AzArmResource: a create whose answer was lost to a 504 is rejected with 409
# ResourceProvisioningInProgress while it still provisions; that is retried, then waited for.
$GatewayTimeout = 'ERROR: Gateway Timeout({"error":{"code":"GatewayTimeout","message":"The gateway did not receive a response from ''Microsoft.DeviceRegistry'' within the specified time period."}})'
$InProgress = 'ERROR: Conflict({"error":{"code":"ResourceProvisioningInProgress","message":"Resource Namespace ''ns'' is in provisioning state ''Accepted''."}})'
Reset-Stub @(@{ Error = $GatewayTimeout }, @{ Error = $InProgress }, '{"name":"ns"}', '{"properties":{"provisioningState":"Succeeded"}}', '{"name":"ns","id":"/ns"}')
$Result = & $Module { param($Url) New-AzArmResource -Url $Url -Step 'ADR namespace' -Body @{ location = 'x' } } $Url
Assert ($Result.id -eq '/ns' -and $Stub.Calls.Count -eq 5 -and @($Stub.Calls | ?{ $_ -match '--method PUT' }).Count -eq 3) "arm-resource-in-progress: expected 3 PUTs and the resource after 5 calls, got '$($Result | ConvertTo-Json -Compress)' after $($Stub.Calls.Count): $($Stub.Calls -join ' | ')"
# Connect-AdrNamespace: a link that times out with no endpoint is re-submitted once; a second
# timeout is raised. A zero timeout makes the first poll without a complete link time out.
$NoEndpoints = '{"properties":{"provisioningState":"Succeeded"}}'
$Linked = '{"properties":{"provisioningState":"Succeeded","messaging":{"endpoints":{"hub-1":{"linkingState":"Succeeded"}}},"provisioning":{"endpoints":{"dps-1":{"linkingState":"Succeeded"}}}}}'
$Connect = { & $Module { Connect-AdrNamespace -NamespaceId '/subscriptions/s/resourceGroups/rg/providers/Microsoft.DeviceRegistry/namespaces/ns' -Location 'x' -IotHubId '/hub' -DpsId '/dps' -LinkTimeoutSeconds 0 } }
Reset-Stub @('{}', $NoEndpoints, $NoEndpoints, '{}', $Linked)
$Thrown = $null
try { & $Connect *> $null } catch { $Thrown = $_.Exception.Message }
$Puts = @($Stub.Calls | ?{ $_ -match '--method PUT' }).Count
Assert ($null -eq $Thrown -and $Puts -eq 2) "adr-link-timeout-resubmit: expected the link re-submitted once and completed, got $Puts PUT(s) and '$Thrown'."
Reset-Stub @('{}', $NoEndpoints, $NoEndpoints, '{}', $NoEndpoints)
$Thrown = $null
try { & $Connect *> $null } catch { $Thrown = $_.Exception.Message }
$Puts = @($Stub.Calls | ?{ $_ -match '--method PUT' }).Count
Assert ($Puts -eq 2 -and "$Thrown" -match '^ADR namespace link did not complete within 0 seconds') "adr-link-timeout-twice: expected 2 PUTs and the timeout raised, got $Puts PUT(s) and '$Thrown'."
# A timed-out link that completed before the re-submit, leaving the namespace Failed, is reconciled
# rather than PUT again, which ADR would reject as immutable.
$LinkedNamespaceFailed = $Linked -replace '"provisioningState":"Succeeded"', '"provisioningState":"Failed"'
Reset-Stub @('{}', $NoEndpoints, $LinkedNamespaceFailed, $LinkedNamespaceFailed, '{}', $Linked)
$Thrown = $null
try { & $Connect *> $null } catch { $Thrown = $_.Exception.Message }
$Puts = @($Stub.Calls | ?{ $_ -match '--method PUT' }).Count
$Patches = @($Stub.Calls | ?{ $_ -match '--method PATCH' }).Count
Assert ($null -eq $Thrown -and $Puts -eq 1 -and $Patches -eq 1) "adr-link-timeout-settled: expected 1 PUT, 1 reconcile PATCH and no error, got $Puts PUT(s), $Patches PATCH(es) and '$Thrown'."

# The api-version check lists each type at its api-version, on the host the module uses for it.
Reset-Stub @('{"value":[]}', '{"value":[]}')
& $Module { Assert-AzArmApiVersionAvailable -SubscriptionId 's' -ResourceTypes @(
    @{ Type = 'Microsoft.Devices/provisioningServices'; ApiVersion = '2026-03-01-preview'; ArmHost = 'https://eastus2euap.management.azure.com' }
    @{ Type = 'Microsoft.DeviceRegistry/namespaces'; ApiVersion = '2026-11-02-preview' }
) }
Assert ($Stub.Calls.Count -eq 2 -and
    $Stub.Calls[0] -match '^rest --method GET --url https://eastus2euap\.management\.azure\.com/subscriptions/s/providers/Microsoft\.Devices/provisioningServices\?api-version=2026-03-01-preview ' -and
    $Stub.Calls[1] -match '^rest --method GET --url https://management\.azure\.com/subscriptions/s/providers/Microsoft\.DeviceRegistry/namespaces\?api-version=2026-11-02-preview ') "api-version: unexpected calls: $($Stub.Calls -join ' | ')"
Assert (@($Stub.Calls | ?{ $_ -match '^provider ' }).Count -eq 0) "api-version: 'az provider' must not be used."

# An api-version ARM does not serve fails at once, naming the type and version.
Reset-Stub @(@{ Error = "ERROR: (InvalidResourceType) The resource type 'namespaces' could not be found for api version '2099-01-01-preview'." }, '{}')
$Thrown = $null
try { & $Module { Assert-AzArmApiVersionAvailable -SubscriptionId 's' -ResourceTypes @(@{ Type = 'Microsoft.DeviceRegistry/namespaces'; ApiVersion = '2099-01-01-preview' }) } } catch { $Thrown = $_.Exception.Message }
Assert ($Stub.Calls.Count -eq 1 -and "$Thrown" -match '^Microsoft\.DeviceRegistry/namespaces api-version 2099-01-01-preview is not available' -and "$Thrown" -match 'InvalidResourceType') "api-version-missing: expected one call and a named error, got $($Stub.Calls.Count) call(s) and '$Thrown'."

# A service request stops retrying when the next attempt would start past -Deadline, and no
# attempt's timeout runs past it.
Reset-Stub @()
$Sent = & $Module {
    $Timeouts = New-Object System.Collections.Generic.List[int]
    function script:Send-ServiceHttpRequest([string]$Method, [string]$Uri, [Hashtable]$Headers, [string]$Content, [int]$TimeoutSec) {
        $Timeouts.Add($TimeoutSec)
        @{ Status = 503; Text = 'stub' }
    }
    $Response = Invoke-ServiceRestRequest -Method GET -Uri 'https://management.azure.com/x' -Authorization { 'Bearer stub' } -Deadline (Get-Date).AddSeconds(10)
    @{ Status = $Response.Status; Timeouts = @($Timeouts) }
}
Assert ($Sent.Status -eq 503 -and $Sent.Timeouts.Count -eq 4 -and @($Sent.Timeouts | ?{ $_ -gt 10 }).Count -eq 0 -and ($Stub.Sleeps -join ',') -eq '2,4,8') "deadline: expected 4 attempts with timeouts <= 10 s and sleeps 2,4,8; got status $($Sent.Status), timeouts $($Sent.Timeouts -join ','), sleeps $($Stub.Sleeps -join ',')."

# The extension wheel is downloaded by the module, which retries a 503 and hands az the local file;
# a 404 fails at once; az reports a pip failure only as "Pip failed", which is retried.
function Install-ExtensionWithDownloads([object[]]$Downloads) {
    & $Module {
        param($Downloads)
        $Queue = New-Object System.Collections.Generic.Queue[object]
        foreach ($Download in $Downloads) { $Queue.Enqueue($Download) }
        $Sends = New-Object System.Collections.Generic.List[string]
        function Send-ServiceHttpRequest([string]$Method, [string]$Uri) { $Sends.Add($Uri); $Queue.Dequeue() }
        function Stop-OnError([string]$Step) { if ($LASTEXITCODE -ne 0) { throw "stopped: $Step" } }
        $Thrown = $null
        try { Install-AzureIotCliExtension *> $null } catch { $Thrown = "$_" }
        @{ Sends = $Sends.Count; Thrown = $Thrown }
    } $Downloads
}
$Wheel = @{ Status = 200; Text = ''; Bytes = [byte[]](80, 75); Continuation = $null }
Reset-Stub @('[]', '', '')
$Run = Install-ExtensionWithDownloads @(@{ Status = 503; Text = 'Service Unavailable' }, $Wheel)
$Adds = @($Stub.Calls | ?{ $_ -match '^extension add ' })
Assert ($null -eq $Run.Thrown -and $Run.Sends -eq 2 -and $Adds.Count -eq 1 -and $Adds[0] -match '--source \S*[\\/]azure_iot-[^\\/ ]+-py3-none-any\.whl ' -and ($Stub.Sleeps -join ',') -eq '2') "extension-download-503: expected 2 downloads and 1 local install, got $($Run.Sends) download(s), '$($Run.Thrown)', $($Stub.Calls -join ' | '), sleeps $($Stub.Sleeps -join ',')."
Reset-Stub @('[]', '', '')
$Run = Install-ExtensionWithDownloads @(@{ Status = 404; Text = 'Not Found' }, $Wheel)
Assert ("$($Run.Thrown)" -eq 'stopped: Download Azure IoT extension' -and $Run.Sends -eq 1 -and @($Stub.Calls | ?{ $_ -match '^extension add ' }).Count -eq 0 -and $Stub.Sleeps.Count -eq 0) "extension-download-404: expected one download and a stop, got $($Run.Sends) download(s), '$($Run.Thrown)', $($Stub.Calls -join ' | ')."
Reset-Stub @('[]', @{ Error = 'ERROR: An error occurred. Pip failed with status code 1. Use --debug for more information.' }, '', '')
$Run = Install-ExtensionWithDownloads @($Wheel)
Assert ($null -eq $Run.Thrown -and @($Stub.Calls | ?{ $_ -match '^extension add ' }).Count -eq 2 -and ($Stub.Sleeps -join ',') -eq '30') "extension-pip-retry: expected 2 installs after one 30 s wait, got '$($Run.Thrown)', $($Stub.Calls -join ' | '), sleeps $($Stub.Sleeps -join ',')."

if ($Problems.Count -gt 0) {
    $Problems | %{ Write-Host "FAIL: $_" }
    exit 1
}
Write-Host "OK: ARM request retry and api-version check."
# The stubbed az leaves LASTEXITCODE at 1 after its scripted failures; GitHub's pwsh step exits with it.
exit 0
