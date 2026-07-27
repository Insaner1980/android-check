#Requires -Version 7.0

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot "ProjectCheckCore.psm1") -Force -Scope Local -ErrorAction Stop

function Test-PathWithinRoot {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Root
    )

    $fullPath = [IO.Path]::GetFullPath($Path)
    $fullRoot = [IO.Path]::GetFullPath($Root).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    return $fullPath.StartsWith(
        "$fullRoot$([IO.Path]::DirectorySeparatorChar)",
        [StringComparison]::OrdinalIgnoreCase
    )
}

function New-SafetyResult {
    param(
        [Parameter(Mandatory)][ValidateSet("CLEAN", "FINDINGS", "ERROR")][string]$State,
        [Parameter(Mandatory)][string]$ReasonCode,
        [Parameter(Mandatory)][string]$Project,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][datetimeoffset]$StartedAt,
        [Parameter(Mandatory)][string]$Tool,
        [Parameter(Mandatory)][string]$ToolVersion,
        [Parameter(Mandatory)][string]$Summary,
        [object[]]$Findings = @(),
        [string[]]$ReportArtifacts = @(),
        [string]$Module = "project",
        [string]$Variant = "all",
        [string]$SourceSet = "all",
        [string]$DisplayCommand = "validation"
    )

    $exitCode = switch ($State) {
        "CLEAN" { 0 }
        "FINDINGS" { 1 }
        "ERROR" { 2 }
    }
    $result = New-ProjectCheckResult `
        -State $State `
        -ExitCode $exitCode `
        -ReasonCode $ReasonCode `
        -Required $true `
        -Tool $Tool `
        -ToolVersion $ToolVersion `
        -Project $Project `
        -Module $Module `
        -Variant $Variant `
        -SourceSet $SourceSet `
        -DisplayCommand $DisplayCommand `
        -RunId $RunId `
        -StartedAt $StartedAt `
        -CompletedAt ([datetimeoffset]::UtcNow) `
        -ReportArtifacts $ReportArtifacts `
        -Summary $Summary `
        -FindingCount $Findings.Count
    $result | Add-Member -NotePropertyName findings -NotePropertyValue @($Findings)
    return $result
}

function Read-AndroidLintXml {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ProjectRoot
    )

    [xml]$document = Get-Content -Raw -LiteralPath $Path -Encoding utf8 -ErrorAction Stop
    if ($null -eq $document.issues) {
        throw "Lint XML root is not 'issues'."
    }

    $findings = [Collections.Generic.List[object]]::new()
    foreach ($issue in @($document.issues.issue)) {
        if ($null -eq $issue) {
            continue
        }
        $location = @($issue.location)[0]
        $locationPath = if ($null -eq $location) { "" } else { [string]$location.file }
        if ([IO.Path]::IsPathRooted($locationPath)) {
            $locationPath = [IO.Path]::GetRelativePath($ProjectRoot, $locationPath)
        }
        $findings.Add([pscustomobject][ordered]@{
            issueId = [string]$issue.id
            severity = [string]$issue.severity
            message = [string]$issue.message
            path = $locationPath.Replace("\", "/")
            line = if ($null -ne $location -and -not [string]::IsNullOrWhiteSpace([string]$location.line)) {
                [int]$location.line
            } else {
                0
            }
        })
    }
    return @($findings)
}

function Read-AndroidLintSarif {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ProjectRoot
    )

    $document = Get-Content -Raw -LiteralPath $Path -Encoding utf8 -ErrorAction Stop |
        ConvertFrom-Json -Depth 100 -ErrorAction Stop
    if ([string]$document.version -ne "2.1.0" -or $null -eq $document.runs) {
        throw "Lint SARIF has an unsupported structure."
    }

    $findings = [Collections.Generic.List[object]]::new()
    foreach ($run in @($document.runs)) {
        foreach ($item in @($run.results)) {
            if ($null -eq $item) {
                continue
            }
            $location = @($item.locations)[0].physicalLocation
            $locationPath = if ($null -eq $location) { "" } else { [uri]::UnescapeDataString([string]$location.artifactLocation.uri) }
            if ([IO.Path]::IsPathRooted($locationPath)) {
                $locationPath = [IO.Path]::GetRelativePath($ProjectRoot, $locationPath)
            }
            $findings.Add([pscustomobject][ordered]@{
                issueId = [string]$item.ruleId
                severity = [string]$item.level
                message = [string]$item.message.text
                path = $locationPath.Replace("\", "/")
                line = if ($null -ne $location -and $null -ne $location.region.startLine) {
                    [int]$location.region.startLine
                } else {
                    0
                }
            })
        }
    }
    return @($findings)
}

function Test-AndroidLintArtifacts {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [Parameter(Mandatory)][string]$StagingRoot,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][datetimeoffset]$RunStartedAt,
        [Parameter(Mandatory)][int]$GradleExitCode,
        [object[]]$Artifacts = @(),
        [Parameter(Mandatory)][object[]]$RequiredScopes,
        [string]$ToolVersion = "manifest"
    )

    $project = Split-Path -Leaf ([IO.Path]::GetFullPath($ProjectRoot).TrimEnd("\", "/"))
    if ($GradleExitCode -ne 0) {
        return New-SafetyResult -State ERROR -ReasonCode PROCESS_FAILED -Project $project -RunId $RunId `
            -StartedAt $RunStartedAt -Tool "Android Lint" -ToolVersion $ToolVersion `
            -Summary "Android Lint Gradle task failed."
    }

    if ($Artifacts.Count -eq 0) {
        return New-SafetyResult -State ERROR -ReasonCode REPORT_MISSING -Project $project -RunId $RunId `
            -StartedAt $RunStartedAt -Tool "Android Lint" -ToolVersion $ToolVersion `
            -Summary "Required Android Lint artifact is missing."
    }

    $coveredScopes = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $findings = [Collections.Generic.List[object]]::new()
    $reportArtifacts = [Collections.Generic.List[string]]::new()
    foreach ($artifact in $Artifacts) {
        $path = [string]$artifact.Path
        if (
            -not (Test-Path -LiteralPath $path -PathType Leaf) -or
            -not (Test-PathWithinRoot -Path $path -Root $StagingRoot)
        ) {
            return New-SafetyResult -State ERROR -ReasonCode REPORT_INVALID -Project $project -RunId $RunId `
                -StartedAt $RunStartedAt -Tool "Android Lint" -ToolVersion $ToolVersion `
                -Summary "Android Lint artifact is outside the current staging run."
        }
        if ([datetimeoffset](Get-Item -LiteralPath $path).LastWriteTimeUtc -lt $RunStartedAt) {
            return New-SafetyResult -State ERROR -ReasonCode REPORT_STALE -Project $project -RunId $RunId `
                -StartedAt $RunStartedAt -Tool "Android Lint" -ToolVersion $ToolVersion `
                -Summary "Android Lint artifact predates the current run."
        }

        try {
            $parsed = switch ([IO.Path]::GetExtension($path).ToLowerInvariant()) {
                ".xml" { @(Read-AndroidLintXml -Path $path -ProjectRoot $ProjectRoot) }
                ".sarif" { @(Read-AndroidLintSarif -Path $path -ProjectRoot $ProjectRoot) }
                default { throw "Only XML and SARIF lint artifacts are accepted." }
            }
        }
        catch {
            return New-SafetyResult -State ERROR -ReasonCode REPORT_INVALID -Project $project -RunId $RunId `
                -StartedAt $RunStartedAt -Tool "Android Lint" -ToolVersion $ToolVersion `
                -Summary "Android Lint artifact could not be parsed."
        }
        foreach ($finding in $parsed) {
            $findings.Add($finding)
        }
        [void]$coveredScopes.Add("$([string]$artifact.Module)|$([string]$artifact.Variant)")
        $reportArtifacts.Add([IO.Path]::GetRelativePath($ProjectRoot, $path).Replace("\", "/"))
    }

    foreach ($scope in $RequiredScopes) {
        if (-not $coveredScopes.Contains("$([string]$scope.Module)|$([string]$scope.Variant)")) {
            return New-SafetyResult -State ERROR -ReasonCode SCOPE_DRIFT -Project $project -RunId $RunId `
                -StartedAt $RunStartedAt -Tool "Android Lint" -ToolVersion $ToolVersion `
                -Summary "Android Lint artifacts do not cover the required module and variant scope."
        }
    }

    $state = if ($findings.Count -gt 0) { "FINDINGS" } else { "CLEAN" }
    $reasonCode = if ($state -eq "FINDINGS") { "FINDINGS_PRESENT" } else { "CLEAN" }
    return New-SafetyResult -State $state -ReasonCode $reasonCode -Project $project -RunId $RunId `
        -StartedAt $RunStartedAt -Tool "Android Lint" -ToolVersion $ToolVersion `
        -Summary "Android Lint artifacts are current, parseable, and scope-complete." `
        -Findings @($findings) -ReportArtifacts @($reportArtifacts)
}

Export-ModuleMember -Function @(
    "Test-AndroidLintArtifacts"
)
