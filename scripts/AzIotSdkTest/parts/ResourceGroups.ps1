
# <[Azure DPS Helper Functions]>
function Get-AzureResourceGroupNamePrefix {
    <#
    .SYNOPSIS
    Returns the resource group name prefix used by this repository's pipelines.

    .DESCRIPTION
    Every resource group created by this framework is named "<prefix><guid>", or "<prefix><build id>"
    by the pipeline templates (vsts/templates/steps-create-azure-resources.yaml). The prefix is
    intentionally unique to this repository so that the scheduled cleanup pipeline in
    vsts/cleanup-leftover-resources.yaml can safely identify and delete ONLY the resource groups
    created by these pipelines. The pipeline templates (steps-create-azure-resources.yaml and
    steps-destroy-azure-resources.yaml) repeat this prefix; change all three together.
    #>
    return "rg-iot-sdk-e2e-"
}

function New-AzureResourceGroupName {
    param([string]$Prefix = $(Get-AzureResourceGroupNamePrefix), [string]$OutFile = $null)

    # Azure resource group names may be at most 90 characters long.
    $MaxResourceGroupNameLength = 90

    $ResourceGroupName = $Prefix + $(New-GuidString -NoDashes)

    if ($ResourceGroupName.Length -gt $MaxResourceGroupNameLength) {
        $ResourceGroupName = $ResourceGroupName.Substring(0, $MaxResourceGroupNameLength)
    }

    if (-not [string]::IsNullOrWhiteSpace($OutFile)) {
        $OutFileDir = Split-Path -Path $OutFile -Parent
        if ($OutFileDir -ne "" -and $(Test-Path $OutFileDir) -eq $false) {
            New-Item -ItemType Directory -Force -Path $OutFileDir | Out-Null
        }

        Set-FileContent -Path $OutFile -Content $ResourceGroupName

    }

    return $ResourceGroupName
}

# Tag this cleanup writes on a prefixed resource group that has no usable 'CreatedOn'.
# It records the first time the cleanup saw the group, which is what lets an untagged group
# age out and eventually be deleted instead of being skipped on every run forever.
$script:FirstObservedTagName = "CleanupFirstObservedOn"

# Tag -Permanent puts on a resource group; the cleanup never deletes a group carrying it as 'true'.
$script:PermanentTagName = "AzIotSdkTestPermanent"

# Seconds between checks while Remove-LeftoverAzureResourceGroups -Wait waits for deletions.
$script:DeletionPollSeconds = 30

# Failed deletions whose cause Remove-LeftoverAzureResourceGroups -Wait reads from the activity log.
$script:MaxDeletionFailuresToExplain = 10

# Seconds between checks while Remove-ArmResourcesTogether waits for asynchronous deletes.
$script:ArmDeletePollSeconds = 20

function ConvertTo-UtcDateTime {
    <#
    .SYNOPSIS
    Normalizes an ISO-8601 tag value to a UTC [datetime], or $null when it cannot be parsed.

    .DESCRIPTION
    ConvertFrom-Json may hand back an ISO-8601 tag value already converted to [datetime] or
    [datetimeoffset] rather than as a string, so every shape is normalized to one UTC instant.
    Returns $null for a missing, empty or unparseable value so callers can decide what an
    unknown timestamp means rather than having an exception thrown at them.
    #>
    param($Value)

    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string]$Value)) {
        return $null
    }

    try {
        if ($Value -is [datetimeoffset]) {
            return $Value.UtcDateTime
        }

        if ($Value -is [datetime]) {
            return ([datetimeoffset]$Value).UtcDateTime
        }

        return [datetimeoffset]::Parse(
            [string]$Value,
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::AssumeUniversal).UtcDateTime
    } catch {
        return $null
    }
}

function Remove-LeftoverAzureResourceGroups {
    <#
    .SYNOPSIS
    Deletes resource groups created by this repository's pipelines that are older than a threshold.

    .DESCRIPTION
    Finds every resource group whose name starts with a -Prefix (which defaults to the value returned
    by Get-AzureResourceGroupNamePrefix, i.e. only the resource groups created by this framework's
    pipelines) and deletes those whose 'CreatedOn' tag shows they were created more than
    -MinimumAgeHours hours ago. Resource groups created within the last -MinimumAgeHours hours are
    left untouched. An older group is also kept while the Azure DevOps run in its 'AzDevOpsRunUrl'
    tag is still queued or running, up to -InFlightMaximumAgeHours: a run can wait for agents longer
    than -MinimumAgeHours. This needs SYSTEM_ACCESSTOKEN and SYSTEM_COLLECTIONURI, and only checks runs
    of that collection; when the run cannot be checked, the group is deleted by age alone.

    A resource group whose 'CreatedOn' tag is missing or unparseable has no knowable age. Such a
    group used to be skipped on every run, which meant nothing ever deleted it and it leaked
    forever. It is now aged from the first time this cleanup observed it: the run stamps it with a
    'CleanupFirstObservedOn' tag, and a later run deletes it once that stamp is older than
    -UntaggedMinimumAgeHours. A group belonging to a run that is still in flight is therefore never
    deleted on sight; it gets a full grace period first.

    A resource group tagged 'AzIotSdkTestPermanent=true' (see New-AzIotTestEnvironment -Permanent)
    is never deleted or stamped, whatever its name and age.

    An ADR namespace that still has certificate authorities refuses deletion, and so blocks the
    deletion of its resource group. Before queuing the deletions, the cleanup therefore deletes
    the registry devices, certificate policies and certificate authorities of the ADR namespaces
    in those groups (see Clear-AdrNamespaceChildren), for at most -AdrNamespaceTimeoutMinutes.

    Deletions are issued with '--no-wait'. Without -Wait, this function returns after queuing them,
    so a deletion that fails later goes unnoticed. With -Wait, it waits for them to finish, prints
    the activity log error of each group whose deletion failed, and throws if any group remains.

    .PARAMETER Prefix
    Resource group name prefixes to match. Defaults to Get-AzureResourceGroupNamePrefix (this
    repository's prefix). Another repository that reuses this function should pass the prefix its
    own pipelines use, so that only its resource groups are considered for deletion.

    .PARAMETER MinimumAgeHours
    Minimum age, in hours, a resource group must have before it is eligible for deletion. Resource
    groups created this many hours ago or less are kept. Default is 3.

    .PARAMETER InFlightMaximumAgeHours
    Age, in hours, after which a group is deleted even though its run is still in flight. Default is 24.

    .PARAMETER UntaggedMinimumAgeHours
    How long, in hours, a resource group with no usable 'CreatedOn' tag is left alone after this
    cleanup first observes it. Deliberately longer than -MinimumAgeHours, because the age of such a
    group is unknown and the grace period is the only thing protecting an in-flight run. Default
    is 24.

    .PARAMETER Wait
    Waits for the queued deletions to finish and throws if any resource group remains. Meant for
    scheduled cleanups; a pipeline deleting its own group should not wait.

    .PARAMETER WaitTimeoutMinutes
    With -Wait, how long to wait for the deletions before reporting the groups still being deleted
    as failures. Default is 60.

    .PARAMETER AdrNamespaceTimeoutMinutes
    How long to wait for the children of the ADR namespaces in the groups to be deleted. A group
    whose namespace is not emptied by then is still queued for deletion; that deletion may fail,
    and the next run tries again. Default is 15.

    .EXAMPLE
    PS> Remove-LeftoverAzureResourceGroups -MinimumAgeHours 3

    Deletes matching resource groups older than 3 hours.

    .EXAMPLE
    PS> Remove-LeftoverAzureResourceGroups -Prefix 'CSDKE2E', 'DotnetE2E' -MinimumAgeHours 8 -Wait

    Deletes resource groups matching either prefix and older than 8 hours, and fails if any of them
    is not deleted.

    .EXAMPLE
    PS> Remove-LeftoverAzureResourceGroups -WhatIf

    Lists the resource groups that would be deleted without deleting them, and without stamping
    any untagged group.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [string[]]$Prefix = @(Get-AzureResourceGroupNamePrefix),
        [int]$MinimumAgeHours = 3,
        [int]$UntaggedMinimumAgeHours = 24,
        [int]$InFlightMaximumAgeHours = 24,
        [switch]$Wait,
        [int]$WaitTimeoutMinutes = 60,
        [int]$AdrNamespaceTimeoutMinutes = 15
    )

    $Now = (Get-Date).ToUniversalTime()
    $Cutoff = $Now.AddHours(-$MinimumAgeHours)
    $UntaggedCutoff = $Now.AddHours(-$UntaggedMinimumAgeHours)
    $InFlightCutoff = $Now.AddHours(-$InFlightMaximumAgeHours)
    $CanCheckRuns = -not [string]::IsNullOrWhiteSpace($env:SYSTEM_ACCESSTOKEN) -and -not [string]::IsNullOrWhiteSpace($env:SYSTEM_COLLECTIONURI)

    Write-Host "Cleanup run (UTC)     : $($Now.ToString('o'))"
    Write-Host "Resource group prefix : '$($Prefix -join "', '")'"
    Write-Host "Minimum age to delete : $MinimumAgeHours hour(s) (delete when created at or before $($Cutoff.ToString('o')))"
    Write-Host "Untagged grace period : $UntaggedMinimumAgeHours hour(s) after this cleanup first observes the group"
    if (-not $CanCheckRuns) {
        Write-Warning "SYSTEM_ACCESSTOKEN or SYSTEM_COLLECTIONURI is not set: runs still in flight cannot be detected, so groups are deleted by age alone."
    }

    $RawJson = az group list --query "[].{name:name, id:id, createdOn:tags.CreatedOn, firstObservedOn:tags.$($script:FirstObservedTagName), permanent:tags.$($script:PermanentTagName), runUrl:tags.AzDevOpsRunUrl}" -o json --only-show-errors
    Stop-OnError -Step "List Azure resource groups" -Throw

    $Groups = @($RawJson | ConvertFrom-Json | Where-Object {
        $GroupName = $_.name
        $GroupName -and @($Prefix | Where-Object { $GroupName.StartsWith($_, [System.StringComparison]::OrdinalIgnoreCase) }).Count -gt 0
    })

    Write-Host "Found $($Groups.Count) resource group(s) matching the prefix(es)."

    $ToDelete = [System.Collections.Generic.List[string]]::new()
    $Deleted = [System.Collections.Generic.List[string]]::new()
    $Skipped = [System.Collections.Generic.List[string]]::new()
    $Stamped = [System.Collections.Generic.List[string]]::new()
    $Failed  = [System.Collections.Generic.List[string]]::new()

    foreach ($Group in $Groups) {
        $Name = $Group.name
        $CreatedOnValue = $Group.createdOn

        if ("$($Group.permanent)" -eq 'true') {
            Write-Host "KEEP   $Name : tagged '$($script:PermanentTagName)=true'."
            $Skipped.Add($Name)
            continue
        }

        $CreatedOn = ConvertTo-UtcDateTime -Value $CreatedOnValue

        if ($null -eq $CreatedOn) {
            # No usable 'CreatedOn'. Such a group used to be skipped on every run forever, so
            # nothing ever deleted it. Instead, age it from the first time this cleanup saw it:
            # stamp it now, and delete it once that stamp is $UntaggedMinimumAgeHours old. A
            # group belonging to a run in flight is therefore never deleted on sight -- it gets
            # a full grace period first.
            if ([string]::IsNullOrWhiteSpace([string]$CreatedOnValue)) {
                $Reason = "no 'CreatedOn' tag"
            } else {
                $Reason = "unparseable 'CreatedOn' tag value '$CreatedOnValue'"
            }

            $FirstObserved = ConvertTo-UtcDateTime -Value $Group.firstObservedOn

            if ($null -eq $FirstObserved) {
                if ($PSCmdlet.ShouldProcess($Name, "Stamp '$($script:FirstObservedTagName)' ($Reason)")) {
                    Write-Host "STAMP  $Name : $Reason; recording first-observed time, eligible for deletion after $UntaggedMinimumAgeHours h."
                    Merge-ResourceGroupTags -ResourceGroupId $Group.id -Tags @{ $script:FirstObservedTagName = $Now.ToString('o') }
                    if ($LASTEXITCODE -ne 0) {
                        Write-Warning "Failed to stamp $Name (az exit code $LASTEXITCODE); it will be retried on the next run."
                        $global:LASTEXITCODE = 0
                        $Skipped.Add($Name)
                    } else {
                        $Stamped.Add($Name)
                    }
                } else {
                    $Skipped.Add($Name)
                }
                continue
            }

            $ObservedAgeHours = [math]::Round(($Now - $FirstObserved).TotalHours, 2)

            if ($FirstObserved -ge $UntaggedCutoff) {
                Write-Host "SKIP   $Name : $Reason; first observed $ObservedAgeHours h ago, within the $UntaggedMinimumAgeHours h untagged grace period."
                $Skipped.Add($Name)
                continue
            }

            $RunUrl = if ([string]::IsNullOrWhiteSpace($Group.runUrl)) { "(unknown run)" } else { $Group.runUrl }

            if (-not $PSCmdlet.ShouldProcess($Name, "Delete resource group (untagged; first observed $ObservedAgeHours h ago; $RunUrl)")) {
                $Skipped.Add($Name)
                continue
            }

            Write-Host "DELETE $Name : $Reason; first observed $ObservedAgeHours h ago, exceeding the $UntaggedMinimumAgeHours h untagged grace period ($RunUrl)."
            $ToDelete.Add($Name)
            continue
        }

        $CreatedOnDisplay = $CreatedOn.ToString('o')
        $AgeHours = [math]::Round(($Now - $CreatedOn).TotalHours, 2)

        if ($CreatedOn -ge $Cutoff) {
            Write-Host "SKIP   $Name : age $AgeHours h is within the $MinimumAgeHours h threshold (created $CreatedOnDisplay)."
            $Skipped.Add($Name)
            continue
        }

        $RunUrl = if ([string]::IsNullOrWhiteSpace($Group.runUrl)) { "(unknown run)" } else { $Group.runUrl }

        if ($CanCheckRuns -and -not [string]::IsNullOrWhiteSpace($Group.runUrl) -and $CreatedOn -ge $InFlightCutoff) {
            $RunState = Get-AzureDevOpsRunState -RunUrl $Group.runUrl
            if ($RunState -eq 'InFlight') {
                Write-Host "SKIP   $Name : age $AgeHours h, but its run is still in flight ($RunUrl)."
                $Skipped.Add($Name)
                continue
            }
            if ($null -eq $RunState) {
                Write-Warning "Could not tell whether the run of $Name is still in flight ($RunUrl); deleting it by age."
            }
        }

        if (-not $PSCmdlet.ShouldProcess($Name, "Delete resource group (age $AgeHours h; $RunUrl)")) {
            $Skipped.Add($Name)
            continue
        }

        Write-Host "DELETE $Name : age $AgeHours h exceeds $MinimumAgeHours h (created $CreatedOnDisplay; $RunUrl)."
        $ToDelete.Add($Name)
    }

    if ($ToDelete.Count -gt 0) {
        Clear-AdrNamespaceChildren -ResourceGroupNames $ToDelete -Deadline (Get-Date).AddMinutes($AdrNamespaceTimeoutMinutes)
    }
    foreach ($Name in $ToDelete) {
        az group delete --name $Name --yes --no-wait --only-show-errors | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "Failed to queue deletion of $Name (az exit code $LASTEXITCODE)."
            $global:LASTEXITCODE = 0
            $Failed.Add($Name)
        } else {
            $Deleted.Add($Name)
        }
    }

    Write-Host ""
    Write-Host "==== Cleanup summary ===="
    Write-Host "Queued for deletion        : $($Deleted.Count)"
    Write-Host "Skipped / not processed    : $($Skipped.Count)"
    Write-Host "Stamped (untagged, ageing) : $($Stamped.Count)"
    Write-Host "Failed to queue            : $($Failed.Count)"
    if ($Deleted.Count -gt 0) { Write-Host "Deleted: $($Deleted -join ', ')" }
    if ($Stamped.Count -gt 0) { Write-Host "Stamped: $($Stamped -join ', ')" }
    if ($Failed.Count -gt 0)  { Write-Host "Failed : $($Failed -join ', ')" }

    $Remaining = @()
    if ($Wait -and $Deleted.Count -gt 0) {
        $Remaining = @(Wait-ResourceGroupDeletion -Names $Deleted -TimeoutMinutes $WaitTimeoutMinutes)
    }

    if ($Failed.Count -gt 0) {
        throw "$($Failed.Count) resource group deletion(s) could not be queued."
    }
    if ($Remaining.Count -gt 0) {
        throw "$($Remaining.Count) resource group(s) were not deleted: $($Remaining -join ', ')."
    }
}

function Wait-ResourceGroupDeletion {
    <#
    .SYNOPSIS
    Waits for queued resource group deletions to finish, and returns the groups that remain.

    .DESCRIPTION
    A group is deleted once it is no longer listed. A group still listed in a state other than
    'Deleting' has failed its deletion; one still 'Deleting' at the timeout has not finished. For
    the first few failed groups, prints the error of their latest failed deletion from the activity
    log.
    #>
    param(
        [string[]]$Names,
        [int]$TimeoutMinutes
    )

    Write-Host ""
    Write-Host "Waiting up to $TimeoutMinutes minute(s) for $($Names.Count) deletion(s) to finish."
    $Deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    while ($true) {
        # Sleeps first, so that a listing taken right after queuing cannot miss the 'Deleting' state.
        Start-Sleep -Seconds $script:DeletionPollSeconds
        $RawJson = az group list --query "[].{name:name, state:properties.provisioningState}" -o json --only-show-errors
        if ($LASTEXITCODE -ne 0) {
            # Polling is itself the retry: a failed listing only ends the wait at the deadline.
            $global:LASTEXITCODE = 0
            if ((Get-Date) -ge $Deadline) { throw "Could not list Azure resource groups to check the deletions." }
            Write-Warning "Could not list Azure resource groups; retrying."
            continue
        }
        $States = @{}
        foreach ($Group in @($RawJson | ConvertFrom-Json)) { $States[$Group.name] = $Group.state }

        $Deleting = @($Names | Where-Object { $States[$_] -eq 'Deleting' })
        $NotDeleting = @($Names | Where-Object { $States.ContainsKey($_) -and $States[$_] -ne 'Deleting' })
        if ($Deleting.Count -eq 0 -or (Get-Date) -ge $Deadline) { break }
        Write-Host "$($Deleting.Count) group(s) still being deleted."
    }

    Write-Host "Deleted after waiting: $($Names.Count - $Deleting.Count - $NotDeleting.Count) of $($Names.Count)."
    foreach ($Name in $Deleting) {
        Write-Host "TIMEOUT $Name : still being deleted after $TimeoutMinutes minute(s)."
    }
    $Explained = 0
    foreach ($Name in $NotDeleting) {
        Write-Host "FAILED $Name : deletion failed; the group is '$($States[$Name])'."
        if ($Explained -ge $script:MaxDeletionFailuresToExplain) { continue }
        $Explained++
        $Errors = az monitor activity-log list --resource-group $Name --offset 1d --max-events 200 `
            --query "[?status.value=='Failed' && ends_with(operationName.value, '/delete')].[eventTimestamp, operationName.value, resourceId, properties.statusMessage] | [:3]" `
            -o tsv --only-show-errors
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "Could not read the activity log of $Name (az exit code $LASTEXITCODE)."
            $global:LASTEXITCODE = 0
            continue
        }
        foreach ($Line in @($Errors | Where-Object { $_ })) { Write-Host "       $Line" }
    }
    return @($NotDeleting) + @($Deleting)
}

function Clear-AdrNamespaceChildren {
    <#
    .SYNOPSIS
    Deletes the registry devices, certificate policies and certificate authorities of the ADR
    namespaces in resource groups about to be deleted.

    .DESCRIPTION
    An ADR namespace with a certificate authority refuses deletion (NamespaceDeleteNotReady), and
    the deletion of its resource group fails with it. Children are deleted in the order ADR
    accepts: registry devices and certificate policies, then issuing CAs, then root CAs. Each step
    deletes the children of every namespace before waiting for all of them, because ADR deletes
    are asynchronous and waiting on each in turn would take hours. No request runs past -Deadline.
    Nothing here throws or exits: a child left behind only means its group's deletion may fail,
    and the next cleanup tries again.
    #>
    param(
        [string[]]$ResourceGroupNames,
        [datetime]$Deadline
    )

    $NamespaceIds = @(az resource list --resource-type Microsoft.DeviceRegistry/namespaces --query "[].id" -o json --only-show-errors | ConvertFrom-Json)
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "Could not list ADR namespaces (az exit code $LASTEXITCODE); their groups' deletion may fail."
        $global:LASTEXITCODE = 0
        return
    }
    $NamespaceIds = @($NamespaceIds | ?{ $_ -and ($_ -split '/')[4] -in $ResourceGroupNames })
    if ($NamespaceIds.Count -eq 0) { return }
    Write-Host "Deleting the children of $($NamespaceIds.Count) ADR namespace(s) in the groups to delete."
    try {
        Get-EntraAccessToken -Resource $script:ArmEndpoint -Throw | Out-Null
    }
    catch {
        Write-Warning "Could not get an ARM token; ADR namespaces not emptied: $_"
        $global:LASTEXITCODE = 0
        return
    }

    $Version = "api-version=$($script:AdrApiVersion)"
    $DevicesAndPolicies = [System.Collections.Generic.List[string]]::new()
    $IssuingAuthorities = [System.Collections.Generic.List[string]]::new()
    $RootAuthorities = [System.Collections.Generic.List[string]]::new()
    foreach ($NamespaceId in $NamespaceIds) {
        if ((Get-Date) -ge $Deadline) {
            Write-Warning "Deadline reached while listing ADR namespace children; namespaces from $NamespaceId on not emptied."
            break
        }
        try {
            Get-AdrRegistryDevices -AdrNamespaceIds $NamespaceId -Deadline $Deadline |
                %{ $DevicesAndPolicies.Add("$($script:ArmEndpoint)$($_.ResourceId)?api-version=$($script:AdrRegistryDeviceApiVersion)") }
        }
        catch {
            Write-Warning "Could not list the devices of ADR namespace ${NamespaceId}: $_"
        }
        try {
            foreach ($Authority in @(Get-ArmResourceList -Uri "$($script:ArmEndpoint)$NamespaceId/certificateAuthorities?$Version" -Description "the certificate authorities of $NamespaceId" -Deadline $Deadline)) {
                Get-ArmResourceList -Uri "$($script:ArmEndpoint)$($Authority.id)/certificatePolicies?$Version" -Description "the certificate policies of $($Authority.id)" -Deadline $Deadline |
                    %{ $DevicesAndPolicies.Add("$($script:ArmEndpoint)$($_.id)?$Version") }
                $Url = "$($script:ArmEndpoint)$($Authority.id)?$Version"
                if ($Authority.properties.certificateAuthorityType -eq 'Root') { $RootAuthorities.Add($Url) } else { $IssuingAuthorities.Add($Url) }
            }
        }
        catch {
            Write-Warning "Could not list the certificate authorities of ADR namespace ${NamespaceId}: $_"
        }
    }

    try {
        $Remaining = @(
            Remove-ArmResourcesTogether -Urls $DevicesAndPolicies -Deadline $Deadline
            Remove-ArmResourcesTogether -Urls $IssuingAuthorities -Deadline $Deadline
            Remove-ArmResourcesTogether -Urls $RootAuthorities -Deadline $Deadline
        )
    }
    catch {
        Write-Warning "Emptying ADR namespaces stopped: $_"
        $global:LASTEXITCODE = 0
        return
    }
    foreach ($Url in $Remaining) { Write-Warning "ADR resource not deleted: $($Url -replace '^https://[^/]+|\?.*$')" }
}

function Remove-ArmResourcesTogether {
    <#
    .SYNOPSIS
    Deletes ARM resources, then waits for all of them until -Deadline; returns the URLs of those
    whose delete was rejected, not sent before -Deadline, or that still exist. Throws when no ARM
    token can be had.
    #>
    param(
        [string[]]$Urls,
        [datetime]$Deadline
    )

    $Authorization = { Get-EntraAccessToken -Resource $script:ArmEndpoint -Throw }
    $Pending = [System.Collections.Generic.List[string]]::new()
    foreach ($Url in $Urls) {
        if ((Get-Date) -ge $Deadline) {
            $Url
            continue
        }
        $Response = Invoke-ServiceRestRequest -Method DELETE -Uri $Url -Authorization $Authorization -Deadline $Deadline
        if ($Response.Status -eq 404) { continue }
        if ($Response.Status -notin 200, 202, 204) {
            Write-Warning "DELETE $($Url -replace '^https://[^/]+|\?.*$'): HTTP $($Response.Status) $($Response.Text)"
            $Url
            continue
        }
        $Pending.Add($Url)
    }

    while ($Pending.Count -gt 0 -and (Get-Date) -lt $Deadline) {
        Start-Sleep -Seconds ([Math]::Max(0, [Math]::Min($script:ArmDeletePollSeconds, ($Deadline - (Get-Date)).TotalSeconds)))
        foreach ($Url in @($Pending)) {
            if ((Get-Date) -ge $Deadline) { break }
            if ((Invoke-ServiceRestRequest -Method GET -Uri $Url -Authorization $Authorization -Deadline $Deadline).Status -eq 404) {
                [void]$Pending.Remove($Url)
            }
        }
    }
    $Pending
}


# <[Azure DevOps]>

function Get-AzureDevOpsRunState {
    <#
    .SYNOPSIS
    Returns 'InFlight' or 'Finished' for the Azure DevOps run at -RunUrl (as returned by
    Get-AzureDevOpsRunUrl), or $null when it cannot be told. A run that no longer exists is 'Finished'.
    Only runs of this job's collection (SYSTEM_COLLECTIONURI) are checked, so SYSTEM_ACCESSTOKEN is never
    sent to a host taken from the tag.
    #>
    param([Parameter(Mandatory = $true)][string]$RunUrl)

    $Collection = "$($env:SYSTEM_COLLECTIONURI)".TrimEnd('/') + '/'
    if ($Collection -eq '/' -or -not $RunUrl.StartsWith($Collection, [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    # The project is written unescaped by Get-AzureDevOpsRunUrl, so it may contain spaces.
    if ($RunUrl.Substring($Collection.Length) -notmatch '^(?<Project>[^/?#]+)/_build/results\?buildId=(?<BuildId>\d+)$') { return $null }
    $Project = [uri]::EscapeDataString([uri]::UnescapeDataString($Matches.Project))
    $Uri = "$Collection$Project/_apis/build/builds/$($Matches.BuildId)?api-version=7.1"
    $Response = Invoke-ServiceRestRequest -Method GET -Uri $Uri -Authorization { "Bearer $env:SYSTEM_ACCESSTOKEN" } -MaxAttempts 3 -Deadline (Get-Date).AddMinutes(2)

    if ($Response.Status -eq 404) { return 'Finished' }
    if ($Response.Status -ne 200 -or $null -eq $Response.Json) { return $null }
    if ($Response.Json.status -eq 'completed') { return 'Finished' }
    return 'InFlight'
}

function Get-AzureDevOpsRunUrl {
    if ($env:SYSTEM_COLLECTIONURI -and $env:SYSTEM_TEAMPROJECT -and $env:BUILD_BUILDID) {
        return "$($env:SYSTEM_COLLECTIONURI)$($env:SYSTEM_TEAMPROJECT)/_build/results?buildId=$($env:BUILD_BUILDID)"
    } else {
        return $null
    }
}
