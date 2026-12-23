<#
.SYNOPSIS
Drives Remove-LeftoverAzureResourceGroups with `az` stubbed, and checks which resource groups it
deletes, stamps and keeps, permanent ones included; that -Wait waits for the deletions and fails on
a group whose deletion failed; and that updating an existing permanent group keeps its tag.

.DESCRIPTION
Deletes nothing and needs no credentials. `az` is replaced by a stub that lists fixed resource
groups and records every call.

.EXAMPLE
pwsh -NoProfile -File tests/Test-ResourceGroupCleanup.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$RepoRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $RepoRoot 'scripts/AzIotSdkTest/AzIotSdkTest.psd1') -Force

$Old = (Get-Date).ToUniversalTime().AddDays(-2).ToString('o')
$Recent = (Get-Date).ToUniversalTime().ToString('o')
$Groups = @(
    @{ name = 'ci-old'; id = '/rg/ci-old'; createdOn = $Old },
    @{ name = 'ci-recent'; id = '/rg/ci-recent'; createdOn = $Recent },
    @{ name = 'ci-untagged'; id = '/rg/ci-untagged' },
    @{ name = 'ci-permanent'; id = '/rg/ci-permanent'; createdOn = $Old; permanent = 'true' },
    @{ name = 'ci-permanent-untagged'; id = '/rg/ci-permanent-untagged'; permanent = 'True' },
    @{ name = 'ci-not-permanent'; id = '/rg/ci-not-permanent'; createdOn = $Old; permanent = 'false' },
    @{ name = 'other-old'; id = '/rg/other-old'; createdOn = $Old }
)

$global:Calls = New-Object System.Collections.Generic.List[string]
function global:az {
    $Joined = @($args | %{ "$_" }) -join ' '
    $global:Calls.Add($Joined)
    $global:LASTEXITCODE = 0
    if ($Joined -match '^group list') { return (ConvertTo-Json -Depth 3 -InputObject $Groups) }
    return ''
}

$Problems = New-Object System.Collections.Generic.List[string]
function Assert([bool]$Condition, [string]$Message) { if (-not $Condition) { $Problems.Add($Message) } }

Remove-LeftoverAzureResourceGroups -Prefix 'ci-' | Out-Null

$Deleted = @($Calls | ?{ $_ -match '^group delete --name (\S+)' } | %{ ($_ -split ' ')[3] } | Sort-Object)
$Stamped = @($Calls | ?{ $_ -match '^rest --method PATCH --url \S+/rg/(\S+)/providers/Microsoft.Resources/tags' } | %{ $Matches[1] })
Assert (($Deleted -join ',') -eq 'ci-not-permanent,ci-old') "deleted '$($Deleted -join ',')', expected 'ci-not-permanent,ci-old'."
Assert (($Stamped -join ',') -eq 'ci-untagged') "stamped '$($Stamped -join ',')', expected 'ci-untagged': a permanent group must not be stamped."
Assert ((@($Calls | ?{ $_ -match '^group list' }) -join '') -match 'permanent:tags\.AzIotSdkTestPermanent') "the group list must read the AzIotSdkTestPermanent tag."
Assert (@($Calls | ?{ $_ -match '^group list' }).Count -eq 1) "without -Wait, the cleanup must not wait for the deletions."

$global:Calls.Clear()
Remove-LeftoverAzureResourceGroups -Prefix 'ci-old', 'other-' | Out-Null
$Deleted = @($Calls | ?{ $_ -match '^group delete --name (\S+)' } | %{ ($_ -split ' ')[3] } | Sort-Object)
Assert (($Deleted -join ',') -eq 'ci-old,other-old') "with two prefixes, deleted '$($Deleted -join ',')', expected 'ci-old,other-old'."

# A group older than -MinimumAgeHours is kept while the Azure DevOps run in its 'AzDevOpsRunUrl' tag
# is still queued or running (a run can wait for agents longer than that), unless it is older than
# -InFlightMaximumAgeHours. A finished or deleted run, or one that cannot be checked, does not keep it.
$Run = 'https://dev.azure.com/org/project/_build/results?buildId='
$FiveHoursAgo = (Get-Date).ToUniversalTime().AddHours(-5).ToString('o')
$global:RunGroups = @(
    @{ name = 'run-running'; id = '/rg/run-running'; createdOn = $FiveHoursAgo; runUrl = "${Run}1" },
    @{ name = 'run-queued'; id = '/rg/run-queued'; createdOn = $FiveHoursAgo; runUrl = "${Run}2" },
    @{ name = 'run-completed'; id = '/rg/run-completed'; createdOn = $FiveHoursAgo; runUrl = "${Run}3" },
    @{ name = 'run-deleted'; id = '/rg/run-deleted'; createdOn = $FiveHoursAgo; runUrl = "${Run}4" },
    @{ name = 'run-unreadable'; id = '/rg/run-unreadable'; createdOn = $FiveHoursAgo; runUrl = "${Run}5" },
    @{ name = 'run-running-too-old'; id = '/rg/run-running-too-old'; createdOn = $Old; runUrl = "${Run}6" },
    # The token is only sent to this job's collection, and a project name may contain a space.
    @{ name = 'run-space'; id = '/rg/run-space'; createdOn = $FiveHoursAgo; runUrl = 'https://dev.azure.com/org/SDK Tests/_build/results?buildId=7' },
    @{ name = 'run-other-host'; id = '/rg/run-other-host'; createdOn = $FiveHoursAgo; runUrl = 'https://collector.example/org/project/_build/results?buildId=1' },
    @{ name = 'run-other-org'; id = '/rg/run-other-org'; createdOn = $FiveHoursAgo; runUrl = 'https://dev.azure.com/orgx/project/_build/results?buildId=1' }
)
function global:az {
    $Joined = @($args | %{ "$_" }) -join ' '
    $global:Calls.Add($Joined)
    $global:LASTEXITCODE = 0
    if ($Joined -match '^group list') { return (ConvertTo-Json -Depth 3 -InputObject $global:RunGroups) }
    return ''
}
& (Get-Module AzIotSdkTest) {
    function script:Send-ServiceHttpRequest([string]$Method, [string]$Uri, [Hashtable]$Headers) {
        $global:Calls.Add("$Method $Uri $($Headers['Authorization'])")
        switch -Regex ($Uri) {
            '/builds/1\?' { return @{ Status = 200; Text = '{"status":"inProgress"}' } }
            '/builds/2\?' { return @{ Status = 200; Text = '{"status":"notStarted"}' } }
            '/builds/3\?' { return @{ Status = 200; Text = '{"status":"completed"}' } }
            '/builds/4\?' { return @{ Status = 404; Text = '' } }
            '/builds/6\?' { return @{ Status = 200; Text = '{"status":"inProgress"}' } }
            '/builds/7\?' { return @{ Status = 200; Text = '{"status":"inProgress"}' } }
        }
        return @{ Status = 403; Text = 'stub rejection' }
    }
}
$env:SYSTEM_ACCESSTOKEN = 'stub-token'
$env:SYSTEM_COLLECTIONURI = 'https://dev.azure.com/org/'
try {
    $global:Calls.Clear()
    Remove-LeftoverAzureResourceGroups -Prefix 'run-' -WarningVariable RunWarnings -WarningAction SilentlyContinue | Out-Null
    $Deleted = @($Calls | ?{ $_ -match '^group delete --name (\S+)' } | %{ ($_ -split ' ')[3] } | Sort-Object)
    $Queried = @($Calls | ?{ $_ -match '^GET ' })
    $ExpectedDeleted = 'run-completed,run-deleted,run-other-host,run-other-org,run-running-too-old,run-unreadable'
    Assert (($Deleted -join ',') -eq $ExpectedDeleted) "with run checks, deleted '$($Deleted -join ',')', expected '$ExpectedDeleted'."
    $ExpectedQueries = @(1..5 | %{ "GET https://dev.azure.com/org/project/_apis/build/builds/$($_)?api-version=7.1 Bearer stub-token" }) +
        'GET https://dev.azure.com/org/SDK%20Tests/_apis/build/builds/7?api-version=7.1 Bearer stub-token'
    Assert ((@($Queried | Sort-Object) -join "`n") -eq (@($ExpectedQueries | Sort-Object) -join "`n")) "expected only runs of the job's collection to be queried with SYSTEM_ACCESSTOKEN, the project escaped; got '$($Queried -join "', '")'."
    foreach ($Unchecked in 'run-unreadable', 'run-other-host', 'run-other-org') {
        Assert (@($RunWarnings | ?{ "$_" -match $Unchecked }).Count -eq 1) "a run that cannot be checked ($Unchecked) must be warned about."
    }

    # Without SYSTEM_ACCESSTOKEN no run is queried and groups are deleted by age alone, as before.
    $env:SYSTEM_ACCESSTOKEN = $null
    $global:Calls.Clear()
    Remove-LeftoverAzureResourceGroups -Prefix 'run-' -WarningVariable RunWarnings -WarningAction SilentlyContinue | Out-Null
    $Deleted = @($Calls | ?{ $_ -match '^group delete --name (\S+)' } | %{ ($_ -split ' ')[3] })
    Assert ($Deleted.Count -eq $global:RunGroups.Count -and @($Calls | ?{ $_ -match '^GET ' }).Count -eq 0) "without SYSTEM_ACCESSTOKEN, expected all $($global:RunGroups.Count) groups deleted and no run queried; deleted '$($Deleted -join ',')'."
    Assert (@($RunWarnings | ?{ "$_" -match 'SYSTEM_ACCESSTOKEN' }).Count -eq 1) "a missing SYSTEM_ACCESSTOKEN must be warned about once."
} finally {
    $env:SYSTEM_ACCESSTOKEN = $null
    $env:SYSTEM_COLLECTIONURI = $null
}

# -Wait: ci-old is still deleting at the first check and gone at the second; ci-not-permanent's
# deletion failed, so it is listed again as 'Succeeded'.
& (Get-Module AzIotSdkTest) { $script:DeletionPollSeconds = 0 }
$global:Polls = @(
    @(@{ name = 'ci-old'; state = 'Deleting' }, @{ name = 'ci-not-permanent'; state = 'Succeeded' }),
    @(@{ name = 'ci-not-permanent'; state = 'Succeeded' })
)
function global:az {
    $Joined = @($args | %{ "$_" }) -join ' '
    $global:Calls.Add($Joined)
    $global:LASTEXITCODE = 0
    if ($Joined -match '^group list .*provisioningState') {
        $Poll = $global:Polls[[math]::Min($global:PollCount, $global:Polls.Count - 1)]
        $global:PollCount++
        return (ConvertTo-Json -Depth 3 -InputObject @($Poll))
    }
    if ($Joined -match '^group list') { return (ConvertTo-Json -Depth 3 -InputObject $Groups) }
    if ($Joined -match '^monitor activity-log list') { return "2026-01-01T00:00:00Z`tMicrosoft.Resources/subscriptions/resourceGroups/delete`t/rg/ci-not-permanent`tConflict" }
    return ''
}
$global:Calls.Clear(); $global:PollCount = 0
$Thrown = $null
try { Remove-LeftoverAzureResourceGroups -Prefix 'ci-' -Wait | Out-Null } catch { $Thrown = "$_" }
$Explained = @($Calls | ?{ $_ -match '^monitor activity-log list --resource-group (\S+)' } | %{ ($_ -split ' ')[4] })
Assert ($Thrown -match 'ci-not-permanent' -and $Thrown -notmatch 'ci-old') "-Wait must throw naming only the group whose deletion failed; threw '$Thrown'."
Assert ($global:PollCount -eq 2) "-Wait must check until no group is still being deleted; checked $($global:PollCount) time(s), expected 2."
Assert (($Explained -join ',') -eq 'ci-not-permanent') "-Wait must read the activity log of the failed group only; read '$($Explained -join ',')'."

# -Wait stops at the deadline: a group still deleting is reported without reading its activity log.
$global:Polls = @(, @(@{ name = 'ci-old'; state = 'Deleting' }))
$global:Calls.Clear(); $global:PollCount = 0
$Thrown = $null
try { Remove-LeftoverAzureResourceGroups -Prefix 'ci-' -Wait -WaitTimeoutMinutes 0 | Out-Null } catch { $Thrown = "$_" }
Assert ($Thrown -match 'ci-old') "-Wait must throw naming a group still being deleted at the deadline; threw '$Thrown'."
Assert ($global:PollCount -eq 1) "-Wait must stop checking at the deadline; checked $($global:PollCount) time(s), expected 1."
Assert (@($Calls | ?{ $_ -match '^monitor activity-log' }).Count -eq 0) "-Wait must not read the activity log of a group still being deleted."

# -Wait returns once every queued deletion is done.
$global:Polls = @(, @())
$global:PollCount = 0
$Thrown = $null
try { Remove-LeftoverAzureResourceGroups -Prefix 'ci-' -Wait | Out-Null } catch { $Thrown = "$_" }
Assert ($null -eq $Thrown) "-Wait must not throw when every group is deleted; threw '$Thrown'."

# ADR namespaces in groups to delete are emptied first: devices and policies, then issuing CAs, then
# roots, each deleted before any is awaited, and only then are the groups queued. A namespace in a
# group that is kept is left alone; a rejected delete does not stop the cleanup.
$Arm = 'https://management.azure.com'
$Namespace = '/subscriptions/s/resourceGroups/ci-old/providers/Microsoft.DeviceRegistry/namespaces/ns'
$KeptNamespace = '/subscriptions/s/resourceGroups/ci-recent/providers/Microsoft.DeviceRegistry/namespaces/ns'
function global:az {
    $Joined = @($args | %{ "$_" }) -join ' '
    $global:Calls.Add($Joined)
    $global:LASTEXITCODE = 0
    if ($Joined -match '^resource list --resource-type Microsoft.DeviceRegistry/namespaces') { return (ConvertTo-Json -InputObject @($Namespace, $KeptNamespace)) }
    if ($Joined -match '^group list') { return (ConvertTo-Json -Depth 3 -InputObject $Groups) }
    return ''
}
& (Get-Module AzIotSdkTest) {
    $script:ArmDeletePollSeconds = 0
    function script:Get-EntraAccessToken { 'Bearer stub' }
    function script:Send-ServiceHttpRequest([string]$Method, [string]$Uri) {
        $Path = $Uri -replace '^https://management\.azure\.com|\?.*$'
        $global:Calls.Add("$Method $Path")
        $Ns = '/subscriptions/s/resourceGroups/ci-old/providers/Microsoft.DeviceRegistry/namespaces/ns'
        $List = { param($Items) @{ Status = 200; Text = (ConvertTo-Json -Depth 5 -InputObject @{ value = @($Items) }) } }
        if ($Method -eq 'GET') {
            switch ($Path) {
                "$Ns/registryDevices" { return & $List @(@{ id = "$Ns/registryDevices/d1"; name = 'd1' }) }
                "$Ns/certificateAuthorities" {
                    return & $List @(@{ id = "$Ns/certificateAuthorities/e2e-root"; properties = @{ certificateAuthorityType = 'Root' } },
                        @{ id = "$Ns/certificateAuthorities/e2e"; properties = @{ certificateAuthorityType = 'ICA' } })
                }
                "$Ns/certificateAuthorities/e2e/certificatePolicies" { return & $List @(@{ id = "$Ns/certificateAuthorities/e2e/certificatePolicies/p1" }) }
                "$Ns/certificateAuthorities/e2e-root/certificatePolicies" { return & $List @() }
            }
            return @{ Status = 404; Text = '' }
        }
        if ($Path -eq "$Ns/registryDevices/d1") { return @{ Status = 400; Text = 'stub rejection' } }
        return @{ Status = 202; Text = '' }
    }
}
$global:Calls.Clear()
Remove-LeftoverAzureResourceGroups -Prefix "ci-" -WarningAction SilentlyContinue | Out-Null
$Order = @($Calls | ?{ $_ -match '^DELETE |^group delete --name ci-old' } | %{ ($_ -replace '^DELETE .*/', 'DELETE ') -replace ' --yes.*' })
$Expected = 'DELETE d1,DELETE p1,DELETE e2e,DELETE e2e-root,group delete --name ci-old'
Assert (($Order -join ',') -eq $Expected) "ADR namespace children and group deleted in order '$($Order -join ',')', expected '$Expected'."
Assert (@($Calls | ?{ $_ -match 'resourceGroups/ci-recent/' }).Count -eq 0) "the ADR namespace of a group that is kept must not be touched."

# The ADR step is bounded and best-effort: with no time left it sends no ADR request, and an ARM
# token failure (which would otherwise exit) stops it with a warning; the group is queued either way.
$global:Calls.Clear()
Remove-LeftoverAzureResourceGroups -Prefix "ci-" -AdrNamespaceTimeoutMinutes 0 -WarningAction SilentlyContinue | Out-Null
$Order = @($Calls | ?{ $_ -match '^(GET|DELETE) |^group delete --name ci-old' } | %{ $_ -replace ' --yes.*' })
Assert (($Order -join ',') -eq 'group delete --name ci-old') "with no time left, expected only the group delete, got '$($Order -join ',')'."
& (Get-Module AzIotSdkTest) {
    function script:Get-EntraAccessToken([string]$Resource, [switch]$Throw) {
        if (@($global:Calls | ?{ $_ -match '^DELETE ' }).Count -eq 0) { return 'Bearer stub' }
        if ($Throw) { throw 'stub token failure' }
        exit 1
    }
}
$global:Calls.Clear()
Remove-LeftoverAzureResourceGroups -Prefix "ci-" -WarningAction SilentlyContinue | Out-Null
$Order = @($Calls | ?{ $_ -match '^DELETE |^group delete --name ci-old' } | %{ ($_ -replace '^DELETE .*/', 'DELETE ') -replace ' --yes.*' })
Assert (($Order -join ',') -eq 'DELETE d1,group delete --name ci-old') "after an ARM token failure, expected 'DELETE d1,group delete --name ci-old', got '$($Order -join ',')'."

# Updating an existing permanent group without -Permanent must keep the tag: the update replaces every tag.
$global:ExistingGroupTags = @{ AzIotSdkTestPermanent = 'true'; CreatedOn = $Old }
$global:PatchedTags = $null
function global:az {
    $Joined = @($args | %{ "$_" }) -join ' '
    $global:LASTEXITCODE = 0
    switch -Regex ($Joined) {
        '^account show' { return '{"id":"00000000-0000-0000-0000-000000000000","user":{"name":"stub@contoso.com"}}' }
        '^extension list' { return '[{"name":"azure-iot","version":"0.30.0"}]' }
        '^group exists' { return 'true' }
        '^group show' { return (ConvertTo-Json -Depth 3 -InputObject @{ id = '/rg/pinned'; tags = $global:ExistingGroupTags }) }
        '^rest --method PATCH' {
            $Body = $args[[array]::IndexOf($args, '--body') + 1].Substring(1)
            $global:PatchedTags = (Get-Content -Raw -Path $Body | ConvertFrom-Json).tags
            return '{}'
        }
    }
    return ''
}
$Module = Get-Module AzIotSdkTest
foreach ($Case in @(
    @{ Name = 'existing permanent'; Tags = @{ AzIotSdkTestPermanent = 'true' }; Expected = 'true' },
    @{ Name = 'existing not permanent'; Tags = @{ CreatedOn = $Old }; Expected = $null }
)) {
    $global:ExistingGroupTags = $Case.Tags
    $global:PatchedTags = $null
    & $Module { Initialize-AzIotTestResourceGroup -AzureLocation eastus2euap -ResourceGroup pinned } | Out-Null
    Assert ($null -ne $global:PatchedTags -and $global:PatchedTags.AzIotSdkTestPermanent -eq $Case.Expected) "$($Case.Name): a rerun without -Permanent patched AzIotSdkTestPermanent='$($global:PatchedTags.AzIotSdkTestPermanent)', expected '$($Case.Expected)'."
}

if ($Problems.Count -gt 0) {
    $Problems | %{ Write-Host "FAIL: $_" }
    exit 1
}
Write-Host "OK: leftover resource group cleanup."
