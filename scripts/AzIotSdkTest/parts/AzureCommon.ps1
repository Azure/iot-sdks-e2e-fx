
function Install-AzureIotCliExtension {
    $Extension = $(az extension list --output json --only-show-errors | ConvertFrom-Json | ?{$_.name -eq "azure-iot"})

    if ($null -ne $Extension -and $Extension.version -ne $script:AzureIotCliExtensionVersion) {
        Write-Host "Azure IoT extension $($Extension.version) found; removing (pinned to $($script:AzureIotCliExtensionVersion))."
        az extension remove --name azure-iot --only-show-errors | Out-Null
        Stop-OnError -Step "Remove Azure IoT extension"
        $Extension = $null
    }

    if ($null -eq $Extension) {
        Write-Host "Installing Azure IoT extension $($script:AzureIotCliExtensionVersion)."
        # Downloaded here rather than by az, whose downloader neither retries nor times out, so a
        # github.com outage of up to ~15 minutes is ridden out.
        $Download = Invoke-ServiceRestRequest -Method GET -Uri $script:AzureIotCliExtensionSource -MaxAttempts 30 -Deadline (Get-Date).AddMinutes(15)
        if ($Download.Status -ne 200) {
            Write-Host "Download of $($script:AzureIotCliExtensionSource) failed: HTTP $($Download.Status) $($Download.Text)"
            $global:LASTEXITCODE = 1
            Stop-OnError -Step "Download Azure IoT extension"
        }
        $WheelDirectory = Join-Path ([IO.Path]::GetTempPath()) ("azure-iot-wheel-" + [Guid]::NewGuid().ToString('N'))
        try {
            New-Item -ItemType Directory -Path $WheelDirectory -Force | Out-Null
            # az reads the extension name and version from the wheel's file name.
            $WheelPath = Join-Path $WheelDirectory ([uri]$script:AzureIotCliExtensionSource).Segments[-1]
            [IO.File]::WriteAllBytes($WheelPath, $Download.Bytes)
            # pip still fetches the dependencies from PyPI; az reports its failures only as this.
            Invoke-WithRetry -Step "Install Azure IoT extension" -RetryOnPattern 'Pip failed with status code' -MaxAttempts 3 -Command {
                az extension add --source $WheelPath --yes --only-show-errors | Out-Null
            }
        } finally {
            Remove-Item -Path $WheelDirectory -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # What actually ended up installed. When a provisioning command goes missing,
    # this is the first thing worth seeing in the log.
    #
    # Capture the table and re-emit it with Write-Host rather than letting the
    # native command write straight to the pipeline. A bare `az` call puts its
    # stdout on the SUCCESS stream, which flows out of this function and into
    # the caller's return value -- New-AzIotTestEnvironment then returns
    # Object[] (table lines + the TestEnvironmentInfo) instead of a single
    # object, and any caller with a typed [TestEnvironmentInfo] parameter fails
    # with "Cannot convert the System.Object[] value ... to TestEnvironmentInfo".
    # Write-Host is also the only form that reliably reaches the log from inside
    # the AzureCLI@2 task, which swallows bare native stdout.
    Write-Host "Azure CLI IoT extension version details:"
    Write-Host (az extension list --output table --only-show-errors | Out-String)
}

function Invoke-WithRetry {
    <#
    .SYNOPSIS
    Runs a script block, retrying with backoff while its stderr matches a
    pattern known to be transient.

    .DESCRIPTION
    Takes the command as a script block so call sites keep ordinary `az` syntax
    -- named arguments, line continuations, and `| ConvertFrom-Json` all stay
    exactly where they were. Whatever the block returns is returned unchanged.

    The motivating case is Azure RBAC propagation. `az role assignment create`
    returns as soon as the assignment reaches the RBAC store, but the resource
    providers that ENFORCE it cache permissions and can take minutes to observe
    the change. Handing a freshly-granted identity to another provider therefore
    fails with an access-denied error that would have succeeded moments later.

    -RetryOnPattern keeps that narrow: retrying every failure would turn genuine
    errors (bad name, quota exhausted, invalid SKU) into slow failures instead
    of fast ones.

    stderr is redirected to a temp file rather than merged with `2>&1`, for two
    reasons: merged native stderr raises NativeCommandError under
    `$ErrorActionPreference = 'Stop'` (which the azure/powershell task sets),
    and merging would concatenate CLI preview/extension notices into the JSON
    the block is piping to ConvertFrom-Json. Windows PowerShell 5.1 still throws
    on ANY redirected native stderr under 'Stop', so `az` calls in the block
    must pass --only-show-errors, or a warning fails an attempt that succeeded.

    .PARAMETER Step
    Human-readable step name, used in the error message.

    .PARAMETER Command
    Script block to run. Runs in its defining scope, so it can use the caller's
    variables normally. Receives the attempt number (1-based) as its first
    argument, so it can clean up what a failed attempt left behind.

    .PARAMETER StopOnPattern
    Regular expression matched against the same captured output. When it matches, the failure is
    treated as permanent even if -RetryOnPattern also matches, and no further attempt is made. Use
    it where one error code covers both a transient and a permanent condition.

    .PARAMETER RetryOnPattern
    Regex matched against stderr. Only matching failures are retried, plus throttling
    ($script:ArmThrottlingPattern), which is retried whatever the pattern.

    .PARAMETER MaxAttempts
    Total attempts, including the first.

    .PARAMETER InitialDelaySeconds
    Delay before the second attempt; doubles thereafter.

    .EXAMPLE
    PS> $Hub = Invoke-WithRetry -Step "Create Azure IoT Hub" -RetryOnPattern '400913' -Command {
    PS>     az iot hub create --name "$IotHubName" --resource-group "$ResourceGroup" | ConvertFrom-Json
    PS> }
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Step,
        [Parameter(Mandatory = $true)][scriptblock]$Command,
        [Parameter(Mandatory = $true)][string]$RetryOnPattern,
        [string]$StopOnPattern,
        [int]$MaxAttempts = 4,
        [int]$InitialDelaySeconds = 30,
        # Throw on final failure instead of ending the run. Needed by callers that recover from the
        # failure themselves; without it Stop-OnError exits the host and their catch never runs.
        [switch]$ThrowOnFailure
    )

    $Delay = $InitialDelaySeconds

    for ($Attempt = 1; $Attempt -le $MaxAttempts; $Attempt++) {
        $StdErrFile = New-TempFile
        try {
            $Result = $null
            $Caught = $null
            $global:LASTEXITCODE = 0

            try {
                $Result = & $Command $Attempt 2>$StdErrFile
            } catch {
                # e.g. ConvertFrom-Json choking on the empty stdout of a failed
                # command. The real diagnosis is the exit code plus stderr below.
                $Caught = $_
            }

            $ExitCode = $LASTEXITCODE

            $StdErr = $null
            if (Test-Path -Path $StdErrFile) {
                $StdErr = Get-Content -Path $StdErrFile -Raw
            }

            if (-not [string]::IsNullOrWhiteSpace($StdErr)) {
                # Printed on success too: az writes preview/extension notices to
                # stderr, and those are worth having in the log.
                Write-Host "Output for `"$Step`" (attempt $Attempt of $MaxAttempts):"
                Write-Host $StdErr.Trim()
            }

            if ($ExitCode -eq 0 -and $null -eq $Caught) {
                return $Result
            }

            $IsLastAttempt = ($Attempt -ge $MaxAttempts)
            # Windows PowerShell 5.1 under 'Stop' throws the first native stderr line instead of
            # writing it to $StdErrFile, so the error text can be in $Caught alone.
            $FailureText = (@($StdErr, $Caught) | ?{ $_ }) -join "`n"
            $IsRetryable = ($FailureText -match $RetryOnPattern) -or ($FailureText -match $script:ArmThrottlingPattern)
            # A service can reuse one error code for both a transient condition and a permanent one.
            # Where it does, -StopOnPattern tells the permanent case apart and wins over the retry
            # pattern, so a failure that cannot succeed is reported at once instead of after the
            # whole backoff ladder.
            if ($IsRetryable -and -not [string]::IsNullOrEmpty($StopOnPattern) -and ($FailureText -match $StopOnPattern)) {
                $IsRetryable = $false
            }

            if ($IsLastAttempt -or -not $IsRetryable) {
                if ($null -ne $Caught) {
                    Write-Host $Caught.ToString()
                }
                # Hand the command's own exit code to Stop-OnError so the failure
                # is reported exactly like a non-retrying call site.
                $global:LASTEXITCODE = if ($ExitCode -ne 0) { $ExitCode } else { 1 }
                if ($ThrowOnFailure) {
                    # The error text goes in the exception, not just the log. A caller that recovers
                    # from a failure has to recognise WHICH failure it was, and the step name and an
                    # exit code do not say; the reason is only in what the command wrote to stderr.
                    throw "ERROR: `"$Step`" failed (exit code $LASTEXITCODE): $(($StdErr, $Caught | ?{ $_ }) -join ' ')".Trim()
                }
                Stop-OnError -Step $Step
                return $null
            }

            # A failure thrown rather than written to stderr (Invoke-AzRest) is otherwise only
            # shown on the last attempt.
            if ($null -ne $Caught -and [string]::IsNullOrWhiteSpace($StdErr)) {
                Write-Host $Caught.ToString()
            }
            Write-Host "`"$Step`" hit a transient error; retrying in $Delay seconds."
            Start-Sleep -Seconds $Delay
            $Delay = $Delay * 2
        }
        finally {
            Remove-Item -Path $StdErrFile -ErrorAction SilentlyContinue
        }
    }
}

function Get-AzSignedInPrincipal {
    <#
    .SYNOPSIS
    Returns the object id (Id) and the role-assignment principal type (Type: User or
    ServicePrincipal) of the signed-in Azure CLI principal.

    .DESCRIPTION
    The object id is read from the principal's ARM access token, so no Microsoft Graph permission
    is needed.

    .PARAMETER AzureAccount
    Output of 'az account show', when the caller already has it.
    #>
    param($AzureAccount = $null)

    if ($null -eq $AzureAccount) {
        $AzureAccount = az account show --only-show-errors | ConvertFrom-Json
        Stop-OnError -Step "Get the signed-in Azure account"
    }
    $AccessToken = az account get-access-token --query accessToken -o tsv --only-show-errors
    Stop-OnError -Step "Get the signed-in principal's access token"
    $Payload = $AccessToken.Split('.')[1].Replace('-', '+').Replace('_', '/')
    $Payload = $Payload.PadRight($Payload.Length + (4 - $Payload.Length % 4) % 4, '=')
    return [pscustomobject]@{
        Id = ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Payload)) | ConvertFrom-Json).oid
        Type = if ($AzureAccount.user.type -eq 'user') { 'User' } else { 'ServicePrincipal' }
    }
}

function Add-AzRoleAssignmentIfMissing {
    <#
    .SYNOPSIS
    Assigns a role to a principal at a scope unless it already holds it there, and returns when
    the assignment was created.

    .PARAMETER PrincipalType
    User or ServicePrincipal. Given explicitly, so no Microsoft Graph lookup is needed.

    .OUTPUTS
    [DateTimeOffset] The existing assignment's creation time; now when this call created it or that
    time is unknown.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$PrincipalId,
        [Parameter(Mandatory = $true)][ValidateSet('User', 'ServicePrincipal')][string]$PrincipalType,
        [Parameter(Mandatory = $true)][string]$RoleDefinitionId,
        [Parameter(Mandatory = $true)][string]$Scope
    )

    # Parenthesized so Windows PowerShell 5.1, whose ConvertFrom-Json emits an array as one object, enumerates it.
    $Existing = (az role assignment list --scope "$Scope" --role "$RoleDefinitionId" --query "[?principalId=='$PrincipalId'].{createdOn: createdOn}" `
        --only-show-errors | ConvertFrom-Json) | Select-Object -First 1
    Stop-OnError -Step "List role $RoleDefinitionId assignments at $Scope"
    if ($null -ne $Existing) {
        if ($Existing.createdOn) {
            return [DateTimeOffset]$Existing.createdOn
        }
        return [DateTimeOffset]::UtcNow
    }

    Write-Host "Assigning role $RoleDefinitionId at $Scope to $PrincipalType $PrincipalId"
    Invoke-WithRetry -Step "Assign role $RoleDefinitionId to $PrincipalId" -RetryOnPattern "$($script:ArmTransientPattern)|PrincipalNotFound" -Command {
        az role assignment create --assignee-object-id "$PrincipalId" --assignee-principal-type $PrincipalType --role "$RoleDefinitionId" --scope "$Scope" --only-show-errors | Out-Null
    } | Out-Null
    return [DateTimeOffset]::UtcNow
}

function Wait-AzRoleAssignment {
    <#
    .SYNOPSIS
    Blocks until the given role assignments can be read back at their scope.

    .DESCRIPTION
    `az role assignment create` exiting 0 only means the assignment reached the
    RBAC store. Reading it back confirms that much, which is the earliest point
    at which propagation to enforcing resource providers can even begin.

    This is NOT sufficient on its own -- providers cache permissions
    independently -- so callers must still tolerate an access-denied answer
    afterwards (see Invoke-WithRetry). Doing both keeps the common case
    fast while still converging in the slow case.

    Never fails provisioning: on timeout it warns and returns, because the
    operation that actually matters is retried by its caller.

    .PARAMETER PrincipalId
    Object id of the principal the roles were granted to.

    .PARAMETER Scope
    Resource id the assignments were created against.

    .PARAMETER RoleDefinitionIds
    Role definition GUIDs expected to be present.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$PrincipalId,
        [Parameter(Mandatory = $true)][string]$Scope,
        [Parameter(Mandatory = $true)][string[]]$RoleDefinitionIds,
        [int]$TimeoutSeconds = 120,
        [int]$PollIntervalSeconds = 10
    )

    $Deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $LastQueryError = $null

    while ($true) {
        # The query itself must never abort provisioning. `az` can fail (throttling,
        # transient ARM error) and ConvertFrom-Json then throws on empty/non-JSON
        # stdout -- which under $ErrorActionPreference = 'Stop' would propagate and
        # kill the run. Treat any failure here as "not visible yet" and keep polling.
        $Assignments = $null
        $LastQueryError = $null
        try {
            $global:LASTEXITCODE = 0
            $Assignments = az role assignment list --assignee "$PrincipalId" --scope "$Scope" --only-show-errors | ConvertFrom-Json
            if ($LASTEXITCODE -ne 0) {
                # az failed but wrote nothing to stdout, so ConvertFrom-Json had
                # nothing to choke on and did not throw. Record it explicitly.
                $LastQueryError = "az exited with code $LASTEXITCODE"
            }
        } catch {
            $LastQueryError = $_.Exception.Message
        }

        $Observed = @()
        if ($null -ne $Assignments) {
            $Observed = @($Assignments | ForEach-Object { $_.roleDefinitionId })
        }

        $Missing = @($RoleDefinitionIds | Where-Object {
            $RoleId = $_
            -not ($Observed | Where-Object { $_ -like "*$RoleId" })
        })

        if ($Missing.Count -eq 0) {
            Write-Host "All $($RoleDefinitionIds.Count) role assignment(s) are visible at $Scope."
            return
        }

        if ((Get-Date) -ge $Deadline) {
            Write-Host "WARNING: $($Missing.Count) role assignment(s) still not visible after $TimeoutSeconds seconds: $($Missing -join ', '). Continuing; the dependent step retries on access-denied."
            if ($null -ne $LastQueryError) {
                # Surface it: repeated query failures mean the wait told us nothing,
                # which is worth knowing when diagnosing a later access-denied error.
                Write-Host "WARNING: the last role assignment query also failed: $LastQueryError"
            }
            return
        }

        Write-Host "Waiting for $($Missing.Count) role assignment(s) to become visible; polling again in $PollIntervalSeconds seconds."
        Start-Sleep -Seconds $PollIntervalSeconds
    }
}

function Invoke-AzRest {
    <#
    .SYNOPSIS
    Calls an ARM endpoint with `az rest`, passing the body as a file, and returns parsed JSON.

    .DESCRIPTION
    `az rest --body` only reliably carries JSON when it is handed a file: under the AzureCLI@2
    task an inline body is re-quoted by the shell and arrives malformed. Every ARM call in this
    module therefore writes a temp file first, and this collapses that boilerplate into one place.

    A throttled call (429) is retried with backoff, up to $script:ArmThrottlingMaxAttempts attempts.

    .PARAMETER Method
    HTTP method. Defaults to GET, which takes no body.

    .PARAMETER Url
    Fully-qualified ARM URL, including the api-version query parameter.

    .PARAMETER Body
    Request payload as a hashtable. Serialized to JSON; omit for GET.

    .PARAMETER Headers
    Extra request headers. Passed as a file for the same quoting reason as the body.

    .PARAMETER AllowFailure
    Return $null instead of stopping when the call fails. Used for existence and state probes, where
    a failure is an answer rather than an error. Without it, a failure throws with the error az wrote,
    so that callers wrapping this in Invoke-WithRetry can still see -- and match on -- a real error.
    #>
    param(
        [string]$Method = "GET",
        [Parameter(Mandatory = $true)][string]$Url,
        [Hashtable]$Body = $null,
        [Hashtable]$Headers = $null,
        [switch]$AllowFailure
    )

    if ($Url -notmatch 'api-version=[^&\s]+') {
        throw "URL is missing an api-version: $Url"
    }

    $BodyFile = $null
    $HeadersFile = $null
    try {
        # The token audience is stated rather than left to be derived from the URL: the CLI only
        # infers it for the hosts in `az cloud show`, so a regional ARM host gets no Authorization
        # header at all and the call comes back as an authentication failure.
        $Arguments = @("rest", "--method", $Method, "--url", $Url,
                       "--resource", "https://management.azure.com/", "--only-show-errors")

        if ($null -ne $Body) {
            $BodyFile = New-TempFile
            Set-FileContent -Path $BodyFile -Content ($Body | ConvertTo-Json -Compress -Depth 10)
            $Arguments += @("--body", "@$BodyFile")
        }

        if ($null -ne $Headers -and $Headers.Count -gt 0) {
            $HeadersFile = New-TempFile
            Set-FileContent -Path $HeadersFile -Content ($Headers | ConvertTo-Json -Compress)
            $Arguments += @("--headers", "@$HeadersFile")
        }

        if ($AllowFailure) {
            # As below: under 'Stop', Windows PowerShell 5.1 would throw on the redirected stderr.
            $CallerErrorActionPreference = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                $Response = az @Arguments 2>$null
            }
            finally {
                $ErrorActionPreference = $CallerErrorActionPreference
            }
            if ($LASTEXITCODE -ne 0) {
                $global:LASTEXITCODE = 0
                return $null
            }
        } else {
            # Throttling is retried here, not just by callers that wrap this in Invoke-WithRetry:
            # most calls are not wrapped, and a throttled read fails a run as surely as a write.
            # Every call this module makes is idempotent (GET, PUT, PATCH, DELETE, POST listkeys).
            $Delay = $script:ArmThrottlingInitialDelaySeconds
            for ($Attempt = 1; ; $Attempt++) {
                $StdErrFile = New-TempFile
                # Windows PowerShell 5.1 turns redirected native stderr into a terminating error
                # under 'Stop', which would end the call before its exit code is seen.
                $CallerErrorActionPreference = $ErrorActionPreference
                $ErrorActionPreference = 'Continue'
                try {
                    $Response = az @Arguments 2>$StdErrFile
                    $ExitCode = $LASTEXITCODE
                    $StdErr = "$(Get-Content -Path $StdErrFile -Raw -ErrorAction SilentlyContinue)".Trim()
                }
                finally {
                    $ErrorActionPreference = $CallerErrorActionPreference
                    Remove-Item -Path $StdErrFile -ErrorAction SilentlyContinue
                }
                if ($ExitCode -eq 0) {
                    if ($StdErr) { Write-Host $StdErr }
                    break
                }
                if ($Attempt -lt $script:ArmThrottlingMaxAttempts -and $StdErr -match $script:ArmThrottlingPattern) {
                    Write-Host "`"$Method $Url`" was throttled; retrying in $Delay seconds. $StdErr"
                    Start-Sleep -Seconds $Delay
                    $Delay = $Delay * 2
                    continue
                }
                # Throws rather than exits, so a call wrapped in Invoke-WithRetry can be retried;
                # an unhandled throw still fails the run for every other caller. The error text is
                # in the exception, where Invoke-WithRetry and the callers that recover from a
                # failure match it.
                $global:LASTEXITCODE = $ExitCode
                throw "ERROR: `"$Method $Url`" failed (exit code $ExitCode): $StdErr".Trim()
            }
        }

        if ([string]::IsNullOrWhiteSpace($Response)) {
            return $null
        }

        return $Response | ConvertFrom-Json
    }
    finally {
        foreach ($File in $BodyFile, $HeadersFile) {
            if ($null -ne $File) {
                Remove-Item -Path $File -ErrorAction SilentlyContinue
            }
        }
    }
}

function Assert-AzArmApiVersionAvailable {
    <#
    .SYNOPSIS
    Fails unless ARM serves each resource type at the api-version this module calls it with.

    .DESCRIPTION
    Probed with a GET of the type's subscription-wide list (of ResourceId, when given), not read from 'az provider show': the
    provider manifest omits preview api-versions ARM still serves (Microsoft.DeviceRegistry/namespaces
    lists 2026-04-01 and 2025-10-01, and ARM serves 2026-11-02-preview too). Run before anything is
    created, so an unavailable version -- a preview the subscription is not enabled for, an
    unregistered provider, a mistyped override -- fails the run by name, leaving nothing behind.

    .PARAMETER SubscriptionId
    Subscription to probe.
    .PARAMETER ResourceTypes
    One hashtable per type: Type (e.g. 'Microsoft.Devices/IotHubs'), ApiVersion, and ArmHost, the host
    the module calls the type through (default https://management.azure.com); optionally ResourceId, an
    existing resource of the type to probe instead, for callers allowed on that resource only.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$SubscriptionId,
        [Parameter(Mandatory = $true)][Hashtable[]]$ResourceTypes
    )

    foreach ($ResourceType in $ResourceTypes) {
        $ArmHost = if ($ResourceType.ArmHost) { $ResourceType.ArmHost } else { "https://management.azure.com" }
        $Path = if ($ResourceType.ResourceId) { $ResourceType.ResourceId } else { "/subscriptions/$SubscriptionId/providers/$($ResourceType.Type)" }
        $Url = "$ArmHost$($Path)?api-version=$($ResourceType.ApiVersion)"
        Write-Host "Checking that ARM serves $($ResourceType.Type) at api-version $($ResourceType.ApiVersion)."
        try {
            Invoke-WithRetry -Step "Get $Path" -ThrowOnFailure -RetryOnPattern $script:ArmTransientPattern `
                -MaxAttempts 3 -InitialDelaySeconds 10 -Command {
                Invoke-AzRest -Url $Url
            } | Out-Null
        }
        catch {
            throw "$($ResourceType.Type) api-version $($ResourceType.ApiVersion) is not available on $ArmHost for subscription $SubscriptionId; check the provider registration, the subscription's preview access and any api-version override: $($_.Exception.Message)"
        }
    }
}

function Wait-AzProvisioningState {
    <#
    .SYNOPSIS
    Polls an ARM resource until its provisioningState is terminal, and throws unless it succeeded.

    .DESCRIPTION
    The ADR resources created here (namespace, certificate authorities, certificate policy) are
    provisioned asynchronously: the PUT returns immediately and the outcome only shows up in
    provisioningState. Creating a child before its parent is Succeeded fails, so each create waits.

    .PARAMETER Url
    ARM URL of the resource, including api-version.

    .PARAMETER Step
    Human-readable name of the resource, used in progress and error messages.

    .PARAMETER TimeoutSeconds
    How long to wait for a terminal state before giving up.

    .PARAMETER Condition
    Script block that receives the resource and returns $true once it is ready. Checked only after
    provisioningState is Succeeded, which some resources reach before they are usable (e.g. an IoT
    Hub whose properties.state is still Activating) or while still reporting the previous update.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$Step,
        [int]$TimeoutSeconds = 600,
        [scriptblock]$Condition = $null
    )

    $Deadline = (Get-Date).AddSeconds($TimeoutSeconds)

    while ($true) {
        # A failed read is deliberately not fatal: these resources are polled for minutes, and a
        # transient ARM or CLI failure along the way says nothing about the provisioning itself.
        # The state is simply unknown for this attempt, and the deadline still applies.
        $Resource = Invoke-AzRest -Url $Url -AllowFailure
        $State = if ($null -ne $Resource) { $Resource.properties.provisioningState } else { $null }

        if ($State -eq "Succeeded" -and ($null -eq $Condition -or (& $Condition $Resource))) {
            return
        }

        if ($State -eq "Failed" -or $State -eq "Canceled") {
            # The resource is included because provisioningState alone does not say why: an
            # asynchronous failure records its reason on the resource, and without it the only
            # thing to go on is the word 'Failed'.
            throw "$Step reached provisioningState '$State'. Resource: $($Resource | ConvertTo-Json -Depth 10 -Compress)"
        }

        if ((Get-Date) -ge $Deadline) {
            throw "$Step did not reach a terminal provisioningState within $TimeoutSeconds seconds (last state: '$State')."
        }

        Write-Host "Waiting for $Step (provisioningState=$State)."
        Start-Sleep -Seconds 10
    }
}

function New-AzArmResource {
    <#
    .SYNOPSIS
    Creates (or brings back to the given body) an ARM resource, waits until it is ready, and
    returns it as read afterwards.

    .DESCRIPTION
    A create PUT is idempotent, so a transient failure is retried rather than ending the run. The
    resource is re-read at the end because what callers need (identity principalId, host names, id
    scope) is only populated as it provisions.

    .PARAMETER Url
    ARM URL of the resource, including api-version.
    .PARAMETER Body
    Resource body.
    .PARAMETER Step
    Human-readable name of the resource, used in progress and error messages.
    .PARAMETER RetryOnPattern
    Failures to retry besides transient ARM errors and a system-assigned identity still being issued.
    .PARAMETER Condition
    See Wait-AzProvisioningState.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][Hashtable]$Body,
        [Parameter(Mandatory = $true)][string]$Step,
        [string]$RetryOnPattern = $null,
        [scriptblock]$Condition = $null,
        [int]$TimeoutSeconds = 1200
    )

    # A PUT whose answer was lost (a 504 from the gateway, a dropped connection) can still be
    # provisioning, and ARM rejects the retry with 409 ResourceProvisioningInProgress until it settles.
    $Pattern = "$($script:ArmTransientPattern)|$($script:IdentityTransientPattern)|ResourceProvisioningInProgress"
    if ($RetryOnPattern) { $Pattern = "$Pattern|$RetryOnPattern" }

    Invoke-WithRetry -Step "Create $Step" -RetryOnPattern $Pattern -Command {
        Invoke-AzRest -Method PUT -Url $Url -Body $Body
    } | Out-Null
    Wait-AzProvisioningState -Url $Url -Step $Step -TimeoutSeconds $TimeoutSeconds -Condition $Condition
    return Invoke-AzRest -Url $Url
}

function Update-AzArmResource {
    <#
    .SYNOPSIS
    Changes an ARM resource by reading it, editing it and writing all of it back, then waits until
    the change shows, and returns the resource as read afterwards.

    .DESCRIPTION
    For resources whose properties an older api-version would drop on write (an MQTT v5 IoT Hub's
    connectionProfile and mqttV5Settings, for example, which the az CLI's own update commands do not
    know): the read and the write both use the api-version in -Url. The write is conditional on the
    ETag read (If-Match), so a concurrent change fails it with 412 instead of being overwritten; each
    attempt reads afresh, so the retry applies the edit to what that change left. The identity is sent
    by type, with the user-assigned identities it lists; principal ids are read-only.

    .PARAMETER Url
    ARM URL of the resource, including api-version.
    .PARAMETER Step
    Human-readable description of the change, used in progress and error messages.
    .PARAMETER Update
    Script block that receives the resource as a hashtable and edits it in place. It may throw to
    refuse the resource as read; the failure is not retried unless it matches -RetryOnPattern.
    .PARAMETER Condition
    Script block that receives the resource read back and returns $true once it shows the change.
    .PARAMETER RetryOnPattern
    Failures to retry besides transient ARM errors.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$Step,
        [Parameter(Mandatory = $true)][scriptblock]$Update,
        [Parameter(Mandatory = $true)][scriptblock]$Condition,
        [string]$RetryOnPattern = $null,
        [int]$MaxAttempts = 4,
        [int]$InitialDelaySeconds = 30,
        [int]$TimeoutSeconds = 1800
    )

    $Pattern = $script:ArmTransientPattern
    if ($RetryOnPattern) { $Pattern = "$Pattern|$RetryOnPattern" }
    $Pattern = "$Pattern|PreconditionFailed|Precondition Failed"

    Write-Host "Updating: $Step."
    Invoke-WithRetry -Step $Step -RetryOnPattern $Pattern -MaxAttempts $MaxAttempts -InitialDelaySeconds $InitialDelaySeconds -ThrowOnFailure -Command {
        $Resource = ConvertFrom-PSObject (Invoke-AzRest -Url $Url)
        & $Update $Resource
        $Body = @{ location = $Resource.location; properties = $Resource.properties }
        foreach ($Name in 'sku', 'tags', 'etag') {
            if ($null -ne $Resource[$Name]) { $Body[$Name] = $Resource[$Name] }
        }
        if ($null -ne $Resource.identity) {
            $Body.identity = @{ type = $Resource.identity.type }
            if ($null -ne $Resource.identity.userAssignedIdentities) {
                $UserAssigned = @{}
                $Resource.identity.userAssignedIdentities.Keys | %{ $UserAssigned[$_] = @{} }
                $Body.identity.userAssignedIdentities = $UserAssigned
            }
        }
        $Headers = $null
        if ($Resource.etag) { $Headers = @{ 'If-Match' = $Resource.etag } }
        Invoke-AzRest -Method PUT -Url $Url -Body $Body -Headers $Headers
    } | Out-Null
    Wait-AzProvisioningState -Url $Url -Step $Step -TimeoutSeconds $TimeoutSeconds -Condition $Condition
    return Invoke-AzRest -Url $Url
}

function Merge-ResourceGroupTags {
    <#
    .SYNOPSIS
    Adds tags to a resource group without disturbing the tags it already carries.

    .DESCRIPTION
    Set-ResourceGroupTags PATCHes the resource group itself, which replaces the whole tags
    collection with whatever is supplied. That is correct where the caller knows the complete
    desired set, but wrong for adding a single tag to a group whose other tags -- for example
    'AzDevOpsRunUrl' -- must survive. This uses the dedicated tags endpoint with an explicit
    Merge operation instead, so existing tags are left alone.
    #>
    param(
        [string]$ResourceGroupId,
        [Hashtable]$Tags
    )

    $BodyFile = New-TempFile
    try {
        $Payload = @{ operation = "Merge"; properties = @{ tags = $Tags } } | ConvertTo-Json -Compress -Depth 5
        Set-FileContent -Path $BodyFile -Content $Payload
        az rest `
            --method PATCH `
            --url "https://management.azure.com${ResourceGroupId}/providers/Microsoft.Resources/tags/default?api-version=2021-04-01" `
            --body "@$BodyFile" `
            --only-show-errors | Out-Null
    }
    finally {
        Remove-Item -Path $BodyFile -ErrorAction SilentlyContinue
    }
}

function Set-ResourceGroupTags {
    param(
        [string]$ResourceGroupId,
        [Hashtable]$Tags
    )

    $bodyFile = New-TempFile
    try {
        $payload = @{ tags = $Tags } | ConvertTo-Json -Compress
        Set-FileContent -Path $bodyFile -Content $payload
        az rest --method PATCH --url "https://management.azure.com${ResourceGroupId}?api-version=2024-03-01" --body "@$bodyFile" --only-show-errors | Out-Null
    }
    finally {
        Remove-Item -Path $bodyFile -ErrorAction SilentlyContinue
    }
}

function New-AzureResourceGroup {
    <#
    .SYNOPSIS
    Creates an Azure resource group that already carries its tags the moment it exists.

    .DESCRIPTION
    Creating the group and tagging it must be a single operation. When they are two
    operations ('az group create' followed by a tag update), a run that dies in between --
    an agent that is cancelled, times out, or loses its network -- leaves an untagged
    resource group behind. Remove-LeftoverAzureResourceGroups cannot determine the age of an
    untagged group, so it skips it on every run and the group survives forever.

    The tags are sent as JSON in a request body file rather than as '--tags key=value'
    arguments, for the same reason Set-ResourceGroupTags does it: under the AzureCLI@2 task
    the array-argument form collapses every pair into a single tag value.

    .PARAMETER SubscriptionId
    Subscription the resource group is created in.

    .PARAMETER ResourceGroup
    Name of the resource group to create.

    .PARAMETER Location
    Azure location for the resource group.

    .PARAMETER Tags
    Tags to apply as part of the creation itself.
    #>
    param(
        [string]$SubscriptionId,
        [string]$ResourceGroup,
        [string]$Location,
        [Hashtable]$Tags
    )

    if ($null -eq $Tags) {
        $Tags = @{}
    }

    $BodyFile = New-TempFile
    try {
        $Payload = @{ location = $Location; tags = $Tags } | ConvertTo-Json -Compress
        Set-FileContent -Path $BodyFile -Content $Payload

        return az rest `
            --method PUT `
            --url "https://management.azure.com/subscriptions/$SubscriptionId/resourcegroups/$($ResourceGroup)?api-version=2024-03-01" `
            --body "@$BodyFile" `
            --only-show-errors | ConvertFrom-Json
    }
    finally {
        Remove-Item -Path $BodyFile -ErrorAction SilentlyContinue
    }
}
