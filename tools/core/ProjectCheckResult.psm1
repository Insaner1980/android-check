#Requires -Version 7.0

Set-StrictMode -Version Latest

$script:ExitCodesByState = @{
    CLEAN = 0
    FINDINGS = 1
    ERROR = 2
    NOT_APPLICABLE = 3
    UNKNOWN = 4
}

$script:ReasonCodesByState = @{
    CLEAN = @("CLEAN")
    FINDINGS = @("FINDINGS_PRESENT")
    ERROR = @(
        "TOOL_MISSING"
        "TOOL_VERSION_MISMATCH"
        "CONFIG_INVALID"
        "SCOPE_DRIFT"
        "TIMEOUT"
        "CANCELLED"
        "AUTH_MISSING"
        "PERMISSION_DENIED"
        "NETWORK_ERROR"
        "PROCESS_FAILED"
        "REPORT_MISSING"
        "REPORT_STALE"
        "REPORT_INVALID"
        "APPROVAL_REQUIRED"
        "PROVIDER_REQUIRED"
        "TASK_UNAVAILABLE"
    )
    NOT_APPLICABLE = @("FEATURE_DISABLED", "NO_APPLICABLE_SOURCE")
    UNKNOWN = @("REPORT_MISSING", "REPORT_STALE", "REPORT_INVALID")
}

function Assert-ProjectCheckResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, ValueFromPipeline)]$InputObject
    )

    process {
        $requiredProperties = @(
            "state"
            "exitCode"
            "reasonCode"
            "required"
            "tool"
            "toolVersion"
            "project"
            "module"
            "variant"
            "sourceSet"
            "displayCommand"
            "runId"
            "startedAt"
            "completedAt"
            "reportArtifacts"
            "summary"
            "findingCount"
        )
        foreach ($propertyName in $requiredProperties) {
            if ($null -eq $InputObject.PSObject.Properties[$propertyName]) {
                throw "Project check result is missing property '$propertyName'."
            }
        }

        $state = [string]$InputObject.state
        if (-not $script:ExitCodesByState.ContainsKey($state)) {
            throw "Unsupported state '$state'."
        }
        if ([int]$InputObject.exitCode -ne $script:ExitCodesByState[$state]) {
            throw "The state '$state' and exitCode '$($InputObject.exitCode)' are inconsistent."
        }

        $reasonCode = [string]$InputObject.reasonCode
        if ($reasonCode -notin $script:ReasonCodesByState[$state]) {
            throw "The reasonCode '$reasonCode' is inconsistent with state '$state'."
        }
        if ($state -eq "NOT_APPLICABLE" -and [bool]$InputObject.required) {
            throw "A required phase cannot be NOT_APPLICABLE."
        }
        if ([int]$InputObject.findingCount -lt 0) {
            throw "findingCount cannot be negative."
        }

        foreach ($propertyName in @("tool", "toolVersion", "project", "module", "variant", "sourceSet", "displayCommand", "runId", "summary")) {
            if ([string]::IsNullOrWhiteSpace([string]$InputObject.$propertyName)) {
                throw "Project check result property '$propertyName' cannot be empty."
            }
        }

        $startedAt = [datetimeoffset]$InputObject.startedAt
        $completedAt = [datetimeoffset]$InputObject.completedAt
        if ($completedAt -lt $startedAt) {
            throw "completedAt cannot precede startedAt."
        }

        foreach ($artifact in @($InputObject.reportArtifacts)) {
            $artifactPath = [string]$artifact
            if ([string]::IsNullOrWhiteSpace($artifactPath) -or [System.IO.Path]::IsPathRooted($artifactPath) -or $artifactPath -match '(^|[\\/])[.][.]([\\/]|$)') {
                throw "Report artifact paths must be non-empty project-relative paths."
            }
        }

        return $true
    }
}

function New-ProjectCheckResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$State,
        [Parameter(Mandatory)][int]$ExitCode,
        [Parameter(Mandatory)][string]$ReasonCode,
        [Parameter(Mandatory)][bool]$Required,
        [Parameter(Mandatory)][string]$Tool,
        [Parameter(Mandatory)][string]$ToolVersion,
        [Parameter(Mandatory)][string]$Project,
        [Parameter(Mandatory)][string]$Module,
        [Parameter(Mandatory)][string]$Variant,
        [Parameter(Mandatory)][string]$SourceSet,
        [Parameter(Mandatory)][string]$DisplayCommand,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][datetimeoffset]$StartedAt,
        [Parameter(Mandatory)][datetimeoffset]$CompletedAt,
        [string[]]$ReportArtifacts = @(),
        [Parameter(Mandatory)][string]$Summary,
        [Parameter(Mandatory)][ValidateRange(0, [int]::MaxValue)][int]$FindingCount
    )

    $result = [pscustomobject][ordered]@{
        state = $State
        exitCode = $ExitCode
        reasonCode = $ReasonCode
        required = $Required
        tool = $Tool
        toolVersion = $ToolVersion
        project = $Project
        module = $Module
        variant = $Variant
        sourceSet = $SourceSet
        displayCommand = $DisplayCommand
        runId = $RunId
        startedAt = $StartedAt
        completedAt = $CompletedAt
        reportArtifacts = @($ReportArtifacts)
        summary = $Summary
        findingCount = $FindingCount
    }

    [void](Assert-ProjectCheckResult -InputObject $result)
    return $result
}

function Get-ProjectCheckAggregate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Results
    )

    if ($Results.Count -eq 0) {
        throw "At least one phase result is required for aggregation."
    }
    foreach ($result in $Results) {
        [void](Assert-ProjectCheckResult -InputObject $result)
    }

    $selectedState = if (@($Results | Where-Object state -eq "ERROR").Count -gt 0) {
        "ERROR"
    } elseif (@($Results | Where-Object state -eq "UNKNOWN").Count -gt 0) {
        "UNKNOWN"
    } elseif (@($Results | Where-Object state -eq "FINDINGS").Count -gt 0) {
        "FINDINGS"
    } elseif (@($Results | Where-Object state -eq "CLEAN").Count -gt 0) {
        "CLEAN"
    } else {
        "NOT_APPLICABLE"
    }

    $selectedResult = @($Results | Where-Object state -eq $selectedState)[0]
    return [pscustomobject][ordered]@{
        state = $selectedState
        exitCode = $script:ExitCodesByState[$selectedState]
        reasonCode = [string]$selectedResult.reasonCode
        findingCount = [int](($Results | Measure-Object -Property findingCount -Sum).Sum)
        phaseCount = $Results.Count
        results = @($Results)
    }
}

Export-ModuleMember -Function @(
    "Assert-ProjectCheckResult"
    "New-ProjectCheckResult"
    "Get-ProjectCheckAggregate"
)
