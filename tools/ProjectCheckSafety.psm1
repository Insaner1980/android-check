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
    if (
        $null -eq $document.issues -or
        [string]$document.issues.format -notmatch '^\d+$' -or
        [string]$document.issues.by -notmatch '(?i)^lint(?:\s|$)'
    ) {
        throw "Lint XML does not contain a complete Android Lint producer header."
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
    if ([string]$document.version -ne "2.1.0" -or @($document.runs).Count -eq 0) {
        throw "Lint SARIF has an unsupported structure."
    }

    $findings = [Collections.Generic.List[object]]::new()
    foreach ($run in @($document.runs)) {
        if (
            $null -eq $run.PSObject.Properties["tool"] -or
            $null -eq $run.tool.PSObject.Properties["driver"] -or
            [string]$run.tool.driver.name -notmatch '(?i)^Android Lint(?:\s|$)' -or
            $null -eq $run.PSObject.Properties["invocations"] -or
            @($run.invocations).Count -eq 0 -or
            @($run.invocations | Where-Object { $_.executionSuccessful -eq $true }).Count -eq 0 -or
            $null -eq $run.PSObject.Properties["results"]
        ) {
            throw "Lint SARIF run is not a complete successful Android Lint run."
        }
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

function ConvertFrom-TruffleHogJsonLine {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Line,
        [Parameter(Mandatory)][string]$ProjectRoot
    )

    if ([string]::IsNullOrWhiteSpace($Line)) {
        return $null
    }
    try {
        $record = $Line | ConvertFrom-Json -Depth 100 -ErrorAction Stop
    }
    catch {
        throw "TRUFFLEHOG_JSON_INVALID"
    }

    $data = $record.SourceMetadata.Data
    $gitSource = if ($null -ne $data.PSObject.Properties["Git"]) { $data.Git } else { $null }
    $filesystemSource = if ($null -ne $data.PSObject.Properties["Filesystem"]) { $data.Filesystem } else { $null }
    $source = if ($null -ne $gitSource) { $gitSource } elseif ($null -ne $filesystemSource) { $filesystemSource } else { $null }
    if ($null -eq $source) {
        throw "TRUFFLEHOG_JSON_INVALID"
    }
    $sourcePath = [string]$source.file
    if ([string]::IsNullOrWhiteSpace($sourcePath)) {
        throw "TRUFFLEHOG_JSON_INVALID"
    }
    $detector = [string]$record.DetectorName
    $commit = if ($null -eq $gitSource) { "" } else { [string]$gitSource.commit }
    $kind = if ($null -ne $source.PSObject.Properties["kind"]) {
        [string]$source.kind
    } else {
        $detector
    }
    $key = if ($null -ne $source.PSObject.Properties["key"]) {
        [string]$source.key
    } else {
        ""
    }
    $sensitiveValues = @(
        [string]$record.Raw
        [string]$record.RawV2
        [string]$record.Redacted
    ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    foreach ($candidate in @($detector, $sourcePath, $commit, $kind, $key)) {
        foreach ($sensitiveValue in $sensitiveValues) {
            if (
                $candidate.Equals($sensitiveValue, [StringComparison]::Ordinal) -or
                ($sensitiveValue.Length -ge 4 -and $candidate.Contains($sensitiveValue, [StringComparison]::Ordinal))
            ) {
                throw "TRUFFLEHOG_JSON_INVALID"
            }
        }
    }
    $path = if ([IO.Path]::IsPathRooted($sourcePath)) {
        [IO.Path]::GetRelativePath($ProjectRoot, $sourcePath)
    } else {
        $sourcePath
    }
    $path = $path.Replace("\", "/")
    if (
        $detector -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$' -or
        $path -match '(^|/)[.]?\.(/|$)' -or
        $path -match '[\x00-\x1F]' -or
        -not (Test-PathWithinRoot -Path (Join-Path $ProjectRoot $path) -Root $ProjectRoot) -or
        (-not [string]::IsNullOrWhiteSpace($commit) -and $commit -notmatch '^[A-Fa-f0-9]{7,64}$') -or
        (-not [string]::IsNullOrWhiteSpace($kind) -and $kind -notmatch '^[A-Za-z][A-Za-z0-9._-]{0,127}$') -or
        (-not [string]::IsNullOrWhiteSpace($key) -and $key -notmatch '^[A-Za-z0-9_.\[\]-]{1,256}$')
    ) {
        throw "TRUFFLEHOG_JSON_INVALID"
    }

    return [pscustomobject][ordered]@{
        tool = "secret-scan"
        ruleId = if ($kind -eq "PublicFirebaseIdentifier") { "firebase.public-identifier" } else { $detector }
        detector = $detector
        findingId = [guid]::NewGuid().ToString("N")
        path = $path
        key = $key
        kind = $kind
        line = if ($null -eq $source.PSObject.Properties["line"]) { 0 } else { [int]$source.line }
        verified = [bool]$record.Verified
        commit = $commit
    }
}

function Invoke-SafeTruffleHogScan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [Parameter(Mandatory)][string]$StagingRoot,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][string]$Executable,
        [string[]]$Arguments = @(),
        [hashtable]$Environment = @{},
        $Exceptions = ([pscustomobject]@{ schemaVersion = 1; exceptions = @() }),
        [Parameter(Mandatory)][string]$ToolVersion,
        [timespan]$Timeout = (Get-ProjectCheckTimeout -CheckType StaticAnalysis)
    )

    if (-not (Test-PathWithinRoot -Path $StagingRoot -Root (Join-Path $ProjectRoot "reports\.staging"))) {
        throw "TruffleHog staging root is outside reports/.staging."
    }
    New-Item -ItemType Directory -Force -Path $StagingRoot | Out-Null
    $startedAt = [datetimeoffset]::UtcNow
    $project = Split-Path -Leaf ([IO.Path]::GetFullPath($ProjectRoot).TrimEnd("\", "/"))
    $findings = [Collections.Generic.List[object]]::new()
    $convertLine = ${function:ConvertFrom-TruffleHogJsonLine}
    $internalSanitizer = {
        param(
            [string[]]$StdoutLines,
            [string[]]$StderrLines
        )

        $safeStdout = [Collections.Generic.List[string]]::new()
        $safeStderr = [Collections.Generic.List[string]]::new()
        foreach ($stream in @(
            [pscustomobject]@{ source = @($StdoutLines); target = $safeStdout }
            [pscustomobject]@{ source = @($StderrLines); target = $safeStderr }
        )) {
            foreach ($line in $stream.source) {
                $finding = & $convertLine -Line $line -ProjectRoot $ProjectRoot
                if ($null -ne $finding) {
                    $findings.Add($finding)
                    $stream.target.Add(($finding | ConvertTo-Json -Compress -Depth 10))
                }
            }
        }
        return [pscustomobject]@{
            stdout = @($safeStdout)
            stderr = @($safeStderr)
        }
    }.GetNewClosure()

    try {
        $processResult = Invoke-ControlledProcess `
            -FilePath $Executable `
            -Arguments $Arguments `
            -Environment $Environment `
            -WorkingDirectory $ProjectRoot `
            -Timeout $Timeout `
            -InternalOutputSanitizer $internalSanitizer
    }
    catch {
        return New-SafetyResult -State ERROR -ReasonCode REPORT_INVALID -Project $project -RunId $RunId `
            -StartedAt $startedAt -Tool "TruffleHog" -ToolVersion $ToolVersion `
            -Summary "TruffleHog output could not be parsed safely: $($_.Exception.Message)" `
            -DisplayCommand "trufflehog filesystem --json --no-update --fail"
    }

    if ($processResult.timedOut) {
        return New-SafetyResult -State ERROR -ReasonCode TIMEOUT -Project $project -RunId $RunId `
            -StartedAt $startedAt -Tool "TruffleHog" -ToolVersion $ToolVersion `
            -Summary "TruffleHog timed out." -DisplayCommand $processResult.displayCommand
    }
    if ($processResult.exitCode -notin @(0, 183)) {
        return New-SafetyResult -State ERROR -ReasonCode PROCESS_FAILED -Project $project -RunId $RunId `
            -StartedAt $startedAt -Tool "TruffleHog" -ToolVersion $ToolVersion `
            -Summary "TruffleHog process failed." -DisplayCommand $processResult.displayCommand
    }

    $filteredFindings = Select-ActiveSecretFindings -Findings @($findings) -Exceptions $Exceptions
    $activeFindings = @($filteredFindings.active)
    $jsonPath = Join-Path $StagingRoot "trufflehog.jsonl"
    $textPath = Join-Path $StagingRoot "trufflehog.txt"
    $safeJsonLines = @($activeFindings | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 10 })
    Set-Content -LiteralPath $jsonPath -Encoding utf8 -Value $safeJsonLines
    $textLines = @(
        "TruffleHog $ToolVersion"
        "Run: $RunId"
        "Active findings: $($activeFindings.Count)"
        "Allowed findings: $($filteredFindings.allowedCount)"
    )
    foreach ($finding in $activeFindings) {
        $textLines += "{0} {1}:{2} verified={3} commit={4} id={5}" -f `
            $finding.detector, $finding.path, $finding.line, $finding.verified, $finding.commit, $finding.findingId
    }
    Set-Content -LiteralPath $textPath -Encoding utf8 -Value $textLines

    $state = if ($activeFindings.Count -gt 0) { "FINDINGS" } else { "CLEAN" }
    $reasonCode = if ($state -eq "FINDINGS") { "FINDINGS_PRESENT" } else { "CLEAN" }
    return New-SafetyResult -State $state -ReasonCode $reasonCode -Project $project -RunId $RunId `
        -StartedAt $startedAt -Tool "TruffleHog" -ToolVersion $ToolVersion `
        -Summary "TruffleHog output was sanitized in memory before publication." `
        -Findings @($activeFindings) `
        -ReportArtifacts @(
            [IO.Path]::GetRelativePath($ProjectRoot, $jsonPath).Replace("\", "/"),
            [IO.Path]::GetRelativePath($ProjectRoot, $textPath).Replace("\", "/")
        ) `
        -DisplayCommand $processResult.displayCommand
}

$script:SupportedDeepSecProviders = @("anthropic", "google", "openai")

function Get-SafeDeepSecProviderLabel {
    param([AllowNull()][AllowEmptyString()][string]$Provider)

    if ([string]::IsNullOrWhiteSpace($Provider)) {
        return "<required>"
    }

    $normalizedProvider = $Provider.ToLowerInvariant()
    if ($normalizedProvider -notin $script:SupportedDeepSecProviders) {
        return "<rejected>"
    }
    return $normalizedProvider
}

function Resolve-DeepSecPolicy {
    param(
        [Parameter(Mandatory)]$Manifest,
        [AllowNull()][AllowEmptyString()][string]$Provider,
        [switch]$AllowExternalAI
    )

    $sourceScopes = @($Manifest.sourceScopes)
    $fileTypes = @($Manifest.fileTypes)
    $excludes = @($Manifest.excludes)
    if ($sourceScopes.Count -eq 0 -or $fileTypes.Count -eq 0) {
        throw "DeepSec manifest source scope and file types are required."
    }
    foreach ($scope in $sourceScopes) {
        if (
            [string]::IsNullOrWhiteSpace([string]$scope) -or
            [IO.Path]::IsPathRooted([string]$scope) -or
            [string]$scope -match '(^|[\\/])[.][.]([\\/]|$)'
        ) {
            throw "DeepSec source scopes must be project-relative."
        }
    }

    $normalizedProvider = Get-SafeDeepSecProviderLabel -Provider $Provider
    return [pscustomobject][ordered]@{
        allowExternalAI = [bool]$AllowExternalAI
        provider = $normalizedProvider
        sourceScopes = @($sourceScopes)
        fileTypes = @($fileTypes)
        excludes = @($excludes)
        externalConnection = "Uploads manifest-scoped source files to an external AI provider."
        costWarning = "External AI usage may incur provider cost."
    }
}

function Invoke-SafeDeepSecCheck {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [string]$StagingRoot,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)]$Manifest,
        [switch]$AllowExternalAI,
        [AllowNull()][AllowEmptyString()][string]$Provider,
        [switch]$PlanOnly,
        [Parameter(Mandatory)][string]$Executable,
        [string[]]$Arguments = @(),
        [hashtable]$Environment = @{},
        [Parameter(Mandatory)][string]$ToolVersion,
        [timespan]$Timeout = (Get-ProjectCheckTimeout -CheckType DeepSec)
    )

    $startedAt = [datetimeoffset]::UtcNow
    $project = Split-Path -Leaf ([IO.Path]::GetFullPath($ProjectRoot).TrimEnd("\", "/"))
    try {
        $policy = Resolve-DeepSecPolicy -Manifest $Manifest -Provider $Provider -AllowExternalAI:$AllowExternalAI
    }
    catch {
        return New-SafetyResult -State ERROR -ReasonCode CONFIG_INVALID -Project $project -RunId $RunId `
            -StartedAt $startedAt -Tool DeepSec -ToolVersion $ToolVersion `
            -Summary "DeepSec manifest policy is invalid."
    }

    if ($PlanOnly) {
        return $policy
    }
    if (-not $AllowExternalAI) {
        return New-SafetyResult -State ERROR -ReasonCode APPROVAL_REQUIRED -Project $project -RunId $RunId `
            -StartedAt $startedAt -Tool DeepSec -ToolVersion $ToolVersion `
            -Summary "DeepSec requires explicit -AllowExternalAI approval." `
            -DisplayCommand "ds -AllowExternalAI -Provider <name>"
    }
    if ([string]::IsNullOrWhiteSpace($Provider)) {
        return New-SafetyResult -State ERROR -ReasonCode PROVIDER_REQUIRED -Project $project -RunId $RunId `
            -StartedAt $startedAt -Tool DeepSec -ToolVersion $ToolVersion `
            -Summary "DeepSec requires an explicit provider." `
            -DisplayCommand "ds -AllowExternalAI -Provider <name>"
    }
    if ($policy.provider -notin $script:SupportedDeepSecProviders) {
        return New-SafetyResult -State ERROR -ReasonCode CONFIG_INVALID -Project $project -RunId $RunId `
            -StartedAt $startedAt -Tool DeepSec -ToolVersion $ToolVersion `
            -Summary "DeepSec provider is not supported." `
            -DisplayCommand "ds -AllowExternalAI -Provider <supported>"
    }
    if (
        [string]::IsNullOrWhiteSpace($StagingRoot) -or
        -not (Test-PathWithinRoot -Path $StagingRoot -Root (Join-Path $ProjectRoot "reports\.staging"))
    ) {
        return New-SafetyResult -State ERROR -ReasonCode CONFIG_INVALID -Project $project -RunId $RunId `
            -StartedAt $startedAt -Tool DeepSec -ToolVersion $ToolVersion `
            -Summary "DeepSec staging root is invalid."
    }
    New-Item -ItemType Directory -Force -Path $StagingRoot | Out-Null

    $safeArguments = @($Arguments)
    $safeArguments += @("--provider", $policy.provider)
    foreach ($scope in $policy.sourceScopes) {
        $safeArguments += @("--source", [string]$scope)
    }
    foreach ($fileType in $policy.fileTypes) {
        $safeArguments += @("--file-type", [string]$fileType)
    }
    foreach ($exclude in $policy.excludes) {
        $safeArguments += @("--exclude", [string]$exclude)
    }

    try {
        $processResult = Invoke-ControlledProcess `
            -FilePath $Executable `
            -Arguments $safeArguments `
            -Environment $Environment `
            -WorkingDirectory $ProjectRoot `
            -Timeout $Timeout
    }
    catch {
        return New-SafetyResult -State ERROR -ReasonCode PROCESS_FAILED -Project $project -RunId $RunId `
            -StartedAt $startedAt -Tool DeepSec -ToolVersion $ToolVersion `
            -Summary "DeepSec process could not be started."
    }
    if ($processResult.timedOut) {
        return New-SafetyResult -State ERROR -ReasonCode TIMEOUT -Project $project -RunId $RunId `
            -StartedAt $startedAt -Tool DeepSec -ToolVersion $ToolVersion `
            -Summary "DeepSec timed out." -DisplayCommand $processResult.displayCommand
    }
    if ($processResult.exitCode -ne 0) {
        return New-SafetyResult -State ERROR -ReasonCode PROCESS_FAILED -Project $project -RunId $RunId `
            -StartedAt $startedAt -Tool DeepSec -ToolVersion $ToolVersion `
            -Summary "DeepSec process failed." -DisplayCommand $processResult.displayCommand
    }

    $reportPath = Join-Path $StagingRoot "deepsec.json"
    [pscustomobject][ordered]@{
        provider = $policy.provider
        toolVersion = $ToolVersion
        sourceScopes = @($policy.sourceScopes)
        fileTypes = @($policy.fileTypes)
        excludes = @($policy.excludes)
        externalConnection = $policy.externalConnection
        costWarning = $policy.costWarning
    } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $reportPath -Encoding utf8

    return New-SafetyResult -State CLEAN -ReasonCode CLEAN -Project $project -RunId $RunId `
        -StartedAt $startedAt -Tool DeepSec -ToolVersion $ToolVersion `
        -Summary "DeepSec completed for the approved manifest scope." `
        -ReportArtifacts @([IO.Path]::GetRelativePath($ProjectRoot, $reportPath).Replace("\", "/")) `
        -DisplayCommand $processResult.displayCommand
}

function Get-AndroidSafetyCommandPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet("android-check", "security-check", "security-check-full", "ci", "deep-sec")]
        [string]$Command
    )

    switch ($Command) {
        "android-check" { return @("project semgrep", "mobsfscan") }
        "security-check" { return @("dependency check", "secret scan", "semgrep kotlin") }
        "security-check-full" { return @("dependency check", "secret scan", "semgrep kotlin", "project semgrep", "mobsfscan") }
        "ci" { return @("lint", "build", "test", "semgrep", "osv") }
        "deep-sec" { return @("DeepSec requires -AllowExternalAI and -Provider <supported>.") }
    }
}

function Get-SafeSecretScanExcludePatterns {
    return @(
        "(^|[\\/])\.git([\\/]|$)"
        "(^|[\\/])\.gradle([\\/]|$)"
        "(^|[\\/])\.idea([\\/]|$)"
        "(^|[\\/])\.scannerwork([\\/]|$)"
        "(^|[\\/])\.sonar([\\/]|$)"
        "(^|[\\/])\.vs([\\/]|$)"
        "(^|[\\/])\.deepsec[\\/]node_modules([\\/]|$)"
        "(^|[\\/])caches([\\/]|$)"
        "(^|[\\/])jdks([\\/]|$)"
        "(^|[\\/])build([\\/]|$)"
        "(^|[\\/])app[\\/]build([\\/]|$)"
        "(^|[\\/])baselineprofile[\\/]build([\\/]|$)"
        "(^|[\\/])reports([\\/]|$)"
        "(^|[\\/])captures([\\/]|$)"
        "(^|[\\/])\.externalNativeBuild([\\/]|$)"
        "(^|[\\/])\.cxx([\\/]|$)"
        "(^|[\\/])node_modules([\\/]|$)"
        "(^|[\\/])androidx([\\/]|$)"
    )
}

function Test-SecretFindingAllowed {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Finding,
        [Parameter(Mandatory)]$Exceptions,
        [dateonly]$AsOf = [dateonly]::FromDateTime([datetime]::UtcNow)
    )

    if (
        [string]$Finding.kind -ne "PublicFirebaseIdentifier" -or
        [string]$Finding.path -notin @("app/google-services.json", "google-services.json")
    ) {
        return $false
    }
    foreach ($entry in @($Exceptions.exceptions)) {
        if (
            [string]$entry.tool -ne "secret-scan" -or
            [string]$entry.ruleId -ne "firebase.public-identifier" -or
            [string]$entry.selector.type -ne "key" -or
            [string]$entry.selector.value -cne [string]$Finding.key
        ) {
            continue
        }
        try {
            $addedDate = [dateonly]::ParseExact([string]$entry.addedDate, "yyyy-MM-dd", [Globalization.CultureInfo]::InvariantCulture)
            $expiryDate = [dateonly]::ParseExact([string]$entry.expiryDate, "yyyy-MM-dd", [Globalization.CultureInfo]::InvariantCulture)
            $trackingUri = [uri][string]$entry.trackingUrl
        }
        catch {
            return $false
        }
        if (
            $addedDate -gt $AsOf -or
            $expiryDate -lt $AsOf -or
            [string]::IsNullOrWhiteSpace([string]$entry.justification) -or
            [string]::IsNullOrWhiteSpace([string]$entry.owner) -or
            -not $trackingUri.IsAbsoluteUri -or
            $trackingUri.Scheme -cne "https"
        ) {
            return $false
        }
        return $true
    }
    return $false
}

function Select-ActiveSecretFindings {
    [CmdletBinding()]
    param(
        [object[]]$Findings = @(),
        [Parameter(Mandatory)]$Exceptions,
        [dateonly]$AsOf = [dateonly]::FromDateTime([datetime]::UtcNow)
    )

    $activeFindings = [Collections.Generic.List[object]]::new()
    $allowedCount = 0
    foreach ($finding in @($Findings)) {
        if (Test-SecretFindingAllowed -Finding $finding -Exceptions $Exceptions -AsOf $AsOf) {
            $allowedCount++
        } else {
            $activeFindings.Add($finding)
        }
    }
    return [pscustomobject][ordered]@{
        active = @($activeFindings)
        activeCount = $activeFindings.Count
        allowedCount = $allowedCount
    }
}

function Get-SecretScanPlan {
    [CmdletBinding()]
    param(
        [switch]$History,
        [AllowNull()][AllowEmptyString()][string]$CommitRange
    )

    if ($History -and [string]::IsNullOrWhiteSpace($CommitRange)) {
        throw "ss -History requires an explicit commit range."
    }
    return [pscustomobject][ordered]@{
        scope = if ($History) { "git-history" } else { "worktree" }
        history = [bool]$History
        commitRange = if ($History) { $CommitRange } else { "" }
    }
}

Export-ModuleMember -Function @(
    "Test-AndroidLintArtifacts"
    "Invoke-SafeTruffleHogScan"
    "Invoke-SafeDeepSecCheck"
    "Get-AndroidSafetyCommandPlan"
    "Get-SafeSecretScanExcludePatterns"
    "Test-SecretFindingAllowed"
    "Select-ActiveSecretFindings"
    "Get-SecretScanPlan"
    "Get-SafeDeepSecProviderLabel"
)
