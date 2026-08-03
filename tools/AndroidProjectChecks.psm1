$safetyModulePath = Join-Path $PSScriptRoot "ProjectCheckSafety.psm1"
Import-Module $safetyModulePath -Force -Scope Local -ErrorAction Stop
$coreModulePath = Join-Path $PSScriptRoot "ProjectCheckCore.psm1"
Import-Module $coreModulePath -Force -Scope Local -ErrorAction Stop

$script:CommandNames = @{
    "lint-check"       = "lint-check"
    "android-check"    = "android-check"
    "dependency-check" = "dependency-check"
    "secret-scan"      = "secret-scan"
    "deep-sec"         = "deep-sec"
    "mobsf-scan"       = "mobsf-scan"
    "osv-scan"         = "osv-scan"
    "codeql-check"     = "codeql-check"
    "dependabot-check" = "dependabot-check"
    "pmd-check"        = "pmd-check"
    "compose-stability" = "compose-stability"
    "compose-rules"    = "compose-rules"
    "google-android-security" = "google-android-security"
    "security-check"   = "security-check"
    "sentry"           = "sentry"
    "build-check"      = "build-check"
    "test-check"       = "test-check"
}

function Initialize-AndroidCheckEnvironment {
    [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new()
    $global:OutputEncoding = [Console]::OutputEncoding
    $env:PYTHONUTF8 = "1"
    $env:PYTHONIOENCODING = "utf-8"
}

function Get-GradleSettingsPath {
    param([Parameter(Mandatory)][string]$Root)

    foreach ($name in @("settings.gradle.kts", "settings.gradle")) {
        $path = Join-Path $Root $name
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            return $path
        }
    }
    return $null
}

function Get-GradleBuildFiles {
    param([Parameter(Mandatory)][string]$Root)

    $excludedDirectoryNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($name in @(".git", ".gradle", ".idea", ".vs", ".deepsec", ".worktrees", "build", "reports", "node_modules", "caches", "jdks")) {
        [void]$excludedDirectoryNames.Add($name)
    }

    $queue = [System.Collections.Generic.Queue[string]]::new()
    $queue.Enqueue($Root)
    $files = [System.Collections.Generic.List[System.IO.FileInfo]]::new()
    while ($queue.Count -gt 0) {
        $directory = $queue.Dequeue()
        foreach ($file in Get-ChildItem -LiteralPath $directory -File -Force -ErrorAction SilentlyContinue) {
            if ($file.Name -in @("build.gradle.kts", "build.gradle")) {
                $files.Add($file)
            }
        }
        foreach ($child in Get-ChildItem -LiteralPath $directory -Directory -Force -ErrorAction SilentlyContinue) {
            if (-not $excludedDirectoryNames.Contains($child.Name)) {
                $queue.Enqueue($child.FullName)
            }
        }
    }

    return @($files | Sort-Object FullName)
}

function Get-AndroidApplicationModules {
    param([Parameter(Mandatory)][string]$Root)

    $modules = @()
    $candidateModules = @()
    foreach ($buildFile in Get-GradleBuildFiles -Root $Root) {
        $moduleDirectory = Split-Path -Parent $buildFile.FullName
        $relativePath = $moduleDirectory.Substring($Root.Length).TrimStart([char[]]"\/")
        if ([string]::IsNullOrWhiteSpace($relativePath)) {
            continue
        }
        $gradlePath = ":" + ($relativePath -replace "[\\/]", ":")
        $module = [pscustomobject]@{
            RelativePath = $relativePath
            AbsolutePath = $moduleDirectory
            GradlePath = $gradlePath
            BuildFile = $buildFile.FullName
        }
        $candidateModules += $module

        $text = Get-Content -Raw -Encoding utf8 -LiteralPath $buildFile.FullName
        $isApplicationModule =
            $text -match "com[.]android[.]application" -or
            $text -match "libs[.]plugins[.]android[.]application"
        if ($isApplicationModule) {
            $modules += $module
        }
    }

    if ($modules.Count -eq 0) {
        $appCandidate = @($candidateModules | Where-Object { $_.RelativePath -eq "app" })
        if ($appCandidate.Count -eq 1) {
            $modules = $appCandidate
        } elseif ($candidateModules.Count -eq 1) {
            $modules = $candidateModules
        }
    }

    return @(
        $modules |
            Sort-Object @{ Expression = { if ($_.RelativePath -eq "app") { 0 } else { 1 } } }, RelativePath
    )
}

function Resolve-AndroidProjectRoot {
    param([Parameter(Mandatory)][string]$Start)

    $resolved = Resolve-Path -LiteralPath $Start -ErrorAction Stop
    $dir = $resolved.Path
    if (Test-Path -LiteralPath $dir -PathType Leaf) {
        $dir = Split-Path -Parent $dir
    }

    while (-not [string]::IsNullOrWhiteSpace($dir)) {
        $hasGradleWrapper =
            (Test-Path -LiteralPath (Join-Path $dir "gradlew.bat")) -or
            (Test-Path -LiteralPath (Join-Path $dir "gradlew"))
        $hasGradleSettings = $null -ne (Get-GradleSettingsPath -Root $dir)

        if ($hasGradleWrapper -and $hasGradleSettings) {
            return (Resolve-Path -LiteralPath $dir).Path
        }

        $parent = Split-Path -Parent $dir
        if ([string]::IsNullOrWhiteSpace($parent) -or $parent -eq $dir) {
            break
        }
        $dir = $parent
    }

    throw "Android-projektijuurta ei loytynyt polusta: $Start"
}

function Get-AndroidProjectConfig {
    param([Parameter(Mandatory)][string]$Root)

    $leaf = Split-Path -Leaf $Root
    $lowerLeaf = $leaf.ToLowerInvariant()
    $applicationModules = @(Get-AndroidApplicationModules -Root $Root)
    if ($applicationModules.Count -eq 0) {
        throw "Android application -moduulia ei loytynyt projektista: $Root"
    }
    $primaryModule = $applicationModules[0]
    $taskPrefix = $primaryModule.GradlePath
    $dependencyConfigurations = @("debugRuntimeClasspath", "releaseRuntimeClasspath")
    if (-not [string]::IsNullOrWhiteSpace($env:ANDROID_CHECK_DEPENDENCY_CONFIGURATIONS)) {
        $dependencyConfigurations = @(
            $env:ANDROID_CHECK_DEPENDENCY_CONFIGURATIONS -split "[,;]" |
                ForEach-Object { $_.Trim() } |
                Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
        )
    }

    return [pscustomobject]@{
        Name = $leaf
        SemgrepConfig = "config\semgrep\$lowerLeaf-security.yml"
        DeepSecProjectId = $lowerLeaf
        ApplicationModules = $applicationModules
        PrimaryModule = $primaryModule
        GradleDependencyConfigurations = $dependencyConfigurations
        KtlintTask = "${taskPrefix}:ktlintCheck"
        DetektTask = "${taskPrefix}:detekt"
        LintTask = "${taskPrefix}:lint"
        DependencyInsightTask = "${taskPrefix}:dependencyInsight"
        DependenciesTask = "${taskPrefix}:dependencies"
        DependencyCheckTask = "${taskPrefix}:dependencyCheckAnalyze"
        StabilityCheckTask = "${taskPrefix}:stabilityCheck"
    }
}

function New-AndroidCheckContext {
    param([Parameter(Mandatory)][string]$Root)

    $projectRoot = Resolve-AndroidProjectRoot -Start $Root
    $config = Get-AndroidProjectConfig -Root $projectRoot

    return [pscustomobject]@{
        Root = $projectRoot
        ReportsDir = Join-Path $projectRoot "reports"
        Config = $config
    }
}

function Ensure-ReportsDir {
    param([Parameter(Mandatory)]$Context)

    New-Item -ItemType Directory -Force -Path $Context.ReportsDir | Out-Null
}

function Get-GradleExecutable {
    param([Parameter(Mandatory)]$Context)

    $bat = Join-Path $Context.Root "gradlew.bat"
    if (Test-Path -LiteralPath $bat) {
        return $bat
    }

    $shell = Join-Path $Context.Root "gradlew"
    if (Test-Path -LiteralPath $shell) {
        return $shell
    }

    throw "Gradle wrapper puuttuu: $($Context.Root)"
}

function Join-CommandText {
    param(
        [Parameter(Mandatory)][string]$Executable,
        [string[]]$Arguments = @()
    )

    $parts = @($Executable)
    foreach ($arg in $Arguments) {
        if ($arg -match "\s") {
            $parts += '"' + $arg + '"'
        } else {
            $parts += $arg
        }
    }
    return ($parts -join " ")
}

function ConvertTo-ProcessArgument {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Argument)

    if ($Argument -notmatch '[\s"]') {
        return $Argument
    }

    return '"' + ($Argument -replace '"', '\"') + '"'
}

function Join-ProcessArguments {
    param([string[]]$Arguments = @())

    return (($Arguments | ForEach-Object { ConvertTo-ProcessArgument -Argument $_ }) -join " ")
}

function Write-ReportHeader {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string]$CommandText
    )

    Set-Content -LiteralPath $Path -Encoding utf8 -Value @(
        $Title
        "Project: $($Context.Config.Name)"
        "Root: $($Context.Root)"
        "Command: $CommandText"
        "Started: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
        ""
    )
}

function New-CheckResult {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Report,
        [Parameter(Mandatory)][int]$ExitCode,
        [string]$SkipReason = "",
        [int]$AdvisoryCount = 0
    )

    return [pscustomobject]@{
        Name = $Name
        Report = $Report
        ExitCode = $ExitCode
        Skipped = -not [string]::IsNullOrWhiteSpace($SkipReason)
        SkipReason = $SkipReason
        AdvisoryCount = $AdvisoryCount
    }
}

function New-SkipResult {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$ReportName,
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][string]$InstallCommand
    )

    Ensure-ReportsDir -Context $Context
    $reportPath = Join-Path $Context.ReportsDir $ReportName
    Write-ReportHeader -Path $reportPath -Title $Name -Context $Context -CommandText "SKIPPED"
    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
        "SKIPPED: $Reason"
        "Install: $InstallCommand"
    )
    Write-Host "${Name}: SKIPPED - $Reason"

    return New-CheckResult -Name $Name -Report $reportPath -ExitCode 0 -SkipReason $Reason
}

function Get-NativeProcessEnvironment {
    param([hashtable]$Environment = @{})

    $effectiveEnvironment = @{}
    foreach ($key in $Environment.Keys) {
        $effectiveEnvironment[$key] = $Environment[$key]
    }

    if (-not $effectiveEnvironment.ContainsKey("NVD_API_KEY")) {
        $effectiveEnvironment["NVD_API_KEY"] = ""
    }

    return $effectiveEnvironment
}

function Invoke-WithProcessEnvironment {
    param(
        [hashtable]$Environment = @{},
        [Parameter(Mandatory)][scriptblock]$Script
    )

    $oldEnv = @{}
    foreach ($key in $Environment.Keys) {
        $oldEnv[$key] = [Environment]::GetEnvironmentVariable($key, "Process")
        $value = $Environment[$key]
        if ($null -eq $value) {
            [Environment]::SetEnvironmentVariable($key, $null, "Process")
        } else {
            [Environment]::SetEnvironmentVariable($key, [string]$value, "Process")
        }
    }

    try {
        & $Script
    }
    finally {
        foreach ($key in $Environment.Keys) {
            [Environment]::SetEnvironmentVariable($key, $oldEnv[$key], "Process")
        }
    }
}

function Invoke-NativeReport {
    param(
        [Parameter(Mandatory)][string]$Executable,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory)][string]$WorkingDirectory,
        [Parameter(Mandatory)][string]$ReportPath,
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)]$Context,
        [hashtable]$Environment = @{}
    )

    Ensure-ReportsDir -Context $Context
    Write-ReportHeader -Path $ReportPath -Title $Title -Context $Context -CommandText (Join-CommandText -Executable $Executable -Arguments $Arguments)

    Push-Location -LiteralPath $WorkingDirectory
    try {
        $code =
            Invoke-WithProcessEnvironment -Environment (Get-NativeProcessEnvironment -Environment $Environment) -Script {
                & $Executable @Arguments *>&1 |
                    Tee-Object -FilePath $ReportPath -Append |
                    Out-Host
                if ($null -ne $global:LASTEXITCODE) { [int]$global:LASTEXITCODE } else { 0 }
            }
    }
    catch {
        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value $_.Exception.Message
        $code = 1
    }
    finally {
        Pop-Location
    }

    return $code
}

function Invoke-GradleTaskReport {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string]$Task,
        [Parameter(Mandatory)][string]$ReportName,
        [Parameter(Mandatory)][string]$Title,
        [string[]]$ExtraArguments = @(),
        [hashtable]$Environment = @{},
        [ValidateSet("None", "HighRisk", "GoogleSecurity")][string]$LintFindingPolicy = "None"
    )

    if ($LintFindingPolicy -ne "None") {
        return Invoke-ValidatedAndroidLintTask `
            -Context $Context `
            -Task $Task `
            -ReportName $ReportName `
            -Title $Title `
            -ExtraArguments $ExtraArguments `
            -Environment $Environment `
            -LintFindingPolicy $LintFindingPolicy
    }

    $gradle = Get-GradleExecutable -Context $Context
    $reportPath = Join-Path $Context.ReportsDir $ReportName
    $args = @("--no-daemon", $Task, "--console=plain") + $ExtraArguments
    $code = Invoke-NativeReport -Executable $gradle -Arguments $args -WorkingDirectory $Context.Root -ReportPath $reportPath -Title $Title -Context $Context -Environment $Environment
    return New-CheckResult -Name $Title -Report $reportPath -ExitCode $code
}

function Invoke-ValidatedAndroidLintTask {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string]$Task,
        [Parameter(Mandatory)][string]$ReportName,
        [Parameter(Mandatory)][string]$Title,
        [string[]]$ExtraArguments = @(),
        [hashtable]$Environment = @{},
        [Parameter(Mandatory)][ValidateSet("HighRisk", "GoogleSecurity")][string]$LintFindingPolicy
    )

    $runId = "lint-$([guid]::NewGuid().ToString('N'))"
    $stagingRoot = Join-Path $Context.ReportsDir ".staging\$runId"
    New-Item -ItemType Directory -Force -Path $stagingRoot | Out-Null
    $runStartedAt = [datetimeoffset]::UtcNow
    $gradle = Get-GradleExecutable -Context $Context
    $gradleReportPath = Join-Path $stagingRoot "gradle.txt"
    $args = @("--no-daemon", $Task, "--console=plain") + $ExtraArguments
    $gradleExitCode = Invoke-NativeReport `
        -Executable $gradle `
        -Arguments $args `
        -WorkingDirectory $Context.Root `
        -ReportPath $gradleReportPath `
        -Title $Title `
        -Context $Context `
        -Environment $Environment

    $artifacts = [Collections.Generic.List[object]]::new()
    $requiredScopes = [Collections.Generic.List[object]]::new()
    foreach ($module in $Context.Config.ApplicationModules) {
        $requiredScopes.Add([pscustomobject]@{ Module = $module.GradlePath; Variant = "debug" })
        $reportRoot = Join-Path $module.AbsolutePath "build\reports"
        if (-not (Test-Path -LiteralPath $reportRoot -PathType Container)) {
            continue
        }
        $candidate = Get-ChildItem -LiteralPath $reportRoot -Recurse -File -ErrorAction SilentlyContinue |
            Where-Object {
                $_.Extension -in @(".xml", ".sarif") -and
                $_.BaseName -match '^lint-results-(?<Variant>[^.]+)$' -and
                [datetimeoffset]$_.LastWriteTimeUtc -ge $runStartedAt
            } |
            Sort-Object LastWriteTimeUtc -Descending |
            Select-Object -First 1
        if ($null -eq $candidate) {
            continue
        }
        $variant = if ($candidate.BaseName -match '^lint-results-(?<Variant>[^.]+)$') {
            $Matches.Variant.ToLowerInvariant()
        } else {
            "unknown"
        }
        $safeModuleName = $module.GradlePath.TrimStart(":").Replace(":", "-")
        $stagedPath = Join-Path $stagingRoot "lint-results-$safeModuleName-$variant$($candidate.Extension.ToLowerInvariant())"
        Copy-Item -LiteralPath $candidate.FullName -Destination $stagedPath
        $artifacts.Add([pscustomobject]@{
            Path = $stagedPath
            Module = $module.GradlePath
            Variant = $variant
        })
    }

    $lintResult = Test-AndroidLintArtifacts `
        -ProjectRoot $Context.Root `
        -StagingRoot $stagingRoot `
        -RunId $runId `
        -RunStartedAt $runStartedAt `
        -GradleExitCode $gradleExitCode `
        -Artifacts @($artifacts) `
        -RequiredScopes @($requiredScopes)
    $blockingFindings = @(Get-AndroidLintBlockingFindings -Findings $lintResult.findings -Policy $LintFindingPolicy)
    $advisoryCount = [Math]::Max(0, $lintResult.findingCount - $blockingFindings.Count)
    $exitCode = if ($lintResult.state -eq "ERROR") {
        2
    } elseif ($blockingFindings.Count -gt 0) {
        1
    } else {
        0
    }

    $reportPath = Join-Path $Context.ReportsDir $ReportName
    $lines = @(
        "$Title"
        "Run: $runId"
        "State: $($lintResult.state)"
        "Reason: $($lintResult.reasonCode)"
        "Policy: $LintFindingPolicy"
        "Parsed findings: $($lintResult.findingCount)"
        "Blocking findings: $($blockingFindings.Count)"
    )
    foreach ($finding in $lintResult.findings | Sort-Object issueId, path, line) {
        $lines += "{0}: {1}:{2} {3}" -f $finding.issueId, $finding.path, $finding.line, $finding.message
    }
    Set-Content -LiteralPath $reportPath -Encoding utf8 -Value $lines
    return New-CheckResult -Name $Title -Report $reportPath -ExitCode $exitCode -AdvisoryCount $advisoryCount
}

function Get-HighRiskAndroidLintIssueIds {
    return @(
        "BatteryLife",
        "DataExtractionRules",
        "PrivateApi",
        "QueryPermissionsNeeded"
    )
}

function Get-GoogleAndroidSecurityLintIssueIds {
    return @(
        "DefaultCleartextTraffic",
        "DefaultTrustedUserCerts",
        "DisabledAllSafeBrowsing",
        "DotPathAttribute",
        "ExposedRootPath",
        "ExtendedBluetoothDiscoveryDuration",
        "HardcodedAbsolutePath",
        "InsecureDnsSdkLevel",
        "InsecureLegacyExternalStorage",
        "InsecurePermissionProtectionLevel",
        "InsecureStickyBroadcastsMethod",
        "InsecureStickyBroadcastsPermission",
        "LogInfoDisclosure",
        "MissingAutoVerifyAttribute",
        "SensitiveExternalPath",
        "SlashPathAttribute",
        "StrandhoggVulnerable",
        "TapjackingVulnerable",
        "UnintendedExposedUrl",
        "UnintendedPrivateIpAddress",
        "UnsafeCryptoAlgorithmUsage",
        "VulnerableCryptoAlgorithm",
        "WeakPrng",
        "ZeroBluetoothDiscoveryDuration"
    )
}

function Get-AndroidLintBlockingFindings {
    param(
        [object[]]$Findings = @(),
        [Parameter(Mandatory)][ValidateSet("HighRisk", "GoogleSecurity")][string]$Policy
    )

    $policyIssueIds = switch ($Policy) {
        "HighRisk" { Get-HighRiskAndroidLintIssueIds }
        "GoogleSecurity" { Get-GoogleAndroidSecurityLintIssueIds }
    }

    $policyIssueSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($issueId in $policyIssueIds) {
        [void]$policyIssueSet.Add($issueId)
    }

    return @(
        $Findings | Where-Object {
            $_.Severity -eq "Error" -or $policyIssueSet.Contains($_.IssueId)
        }
    )
}

function Get-ProjectText {
    param([Parameter(Mandatory)]$Context)

    $paths = @(
        "settings.gradle.kts",
        "settings.gradle",
        "build.gradle.kts",
        "build.gradle",
        "gradle\libs.versions.toml"
    )
    $absolutePaths = @(
        $paths |
            ForEach-Object { Join-Path $Context.Root $_ } |
            Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }
    )
    $absolutePaths += @($Context.Config.ApplicationModules | ForEach-Object { $_.BuildFile })
    $parts = @()
    foreach ($path in $absolutePaths | Sort-Object -Unique) {
        if (Test-Path -LiteralPath $path) {
            $parts += Get-Content -Raw -Encoding utf8 -LiteralPath $path
        }
    }
    return ($parts -join "`n")
}

function New-ConfigurationResult {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$ReportName,
        [Parameter(Mandatory)][string]$Message,
        [Parameter(Mandatory)][string[]]$Instructions
    )

    Ensure-ReportsDir -Context $Context
    $reportPath = Join-Path $Context.ReportsDir $ReportName
    Write-ReportHeader -Path $reportPath -Title $Name -Context $Context -CommandText "configuration check"
    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value (@($Message, "") + $Instructions)
    Write-Host "${Name}: $Message"
    return New-CheckResult -Name $Name -Report $reportPath -ExitCode 1
}

function New-JsonScanSummary {
    param(
        [Parameter(Mandatory)][bool]$Valid,
        [Parameter(Mandatory)][int]$FindingCount,
        [Parameter(Mandatory)][int]$ErrorCount,
        [int]$AllowedCount = 0,
        [object[]]$Findings = @()
    )

    return [pscustomobject]@{
        Valid = $Valid
        FindingCount = $FindingCount
        ErrorCount = $ErrorCount
        AllowedCount = $AllowedCount
        Findings = @($Findings)
    }
}

function Convert-SemgrepJsonToText {
    param(
        [Parameter(Mandatory)][string]$JsonPath,
        [Parameter(Mandatory)][string]$TextPath,
        [Parameter(Mandatory)][string]$Title,
        $Exceptions = ([pscustomobject]@{ schemaVersion = 1; exceptions = @() }),
        [switch]$SanitizeSecretResults
    )

    if (-not (Test-Path -LiteralPath $JsonPath)) {
        Add-Content -LiteralPath $TextPath -Encoding utf8 -Value "JSON-raportti puuttuu: $JsonPath"
        return New-JsonScanSummary -Valid $false -FindingCount 0 -ErrorCount 1
    }

    try {
        $data = Get-Content -Raw -Encoding utf8 -LiteralPath $JsonPath | ConvertFrom-Json
        $results = @($data.results)
        $errors = @($data.errors)
        $normalizedFindings = @(
            foreach ($item in $results) {
                $metadata = if ($null -ne $item.extra -and $null -ne $item.extra.PSObject.Properties["metadata"]) {
                    $item.extra.metadata
                } else {
                    $null
                }
                [pscustomobject][ordered]@{
                    tool = "secret-scan"
                    ruleId = [string]$item.check_id
                    path = ([string]$item.path).Replace("\", "/")
                    key = if ($null -ne $metadata -and $null -ne $metadata.PSObject.Properties["secretKey"]) {
                        [string]$metadata.secretKey
                    } else {
                        ""
                    }
                    kind = if ($null -ne $metadata -and $null -ne $metadata.PSObject.Properties["secretKind"]) {
                        [string]$metadata.secretKind
                    } else {
                        [string]$item.check_id
                    }
                    line = if ($null -ne $item.start -and $null -ne $item.start.PSObject.Properties["line"]) {
                        [int]$item.start.line
                    } else {
                        0
                    }
                }
            }
        )
        $filteredFindings = Select-ActiveSecretFindings -Findings $normalizedFindings -Exceptions $Exceptions
        $activeFindingKeys = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($finding in @($filteredFindings.active)) {
            [void]$activeFindingKeys.Add("$($finding.ruleId)`n$($finding.path)`n$($finding.line)")
        }
        $activeResults = @(
            $results | Where-Object {
                $line = if ($null -ne $_.start -and $null -ne $_.start.PSObject.Properties["line"]) {
                    [int]$_.start.line
                } else {
                    0
                }
                $activeFindingKeys.Contains("$([string]$_.check_id)`n$(([string]$_.path).Replace('\', '/'))`n$line")
            }
        )
        $lines = @("== $Title ==")
        $lines += "Active findings: $($activeResults.Count)"
        $lines += "Allowed findings: $($filteredFindings.allowedCount)"
        if ($activeResults.Count -eq 0) {
            $lines += "Ei loydoksia."
        } else {
            $lines += "Loydoksia: $($activeResults.Count)"
            foreach ($item in $activeResults) {
                $path = if ($item.path) { $item.path } else { "?" }
                $line = if ($item.start.line) { $item.start.line } else { "?" }
                $checkId = if ($item.check_id) { $item.check_id } else { "?" }
                $message = if ($SanitizeSecretResults) {
                    ""
                } elseif ($item.extra.message) {
                    $item.extra.message.Trim()
                } else {
                    ""
                }
                $lines += "- ${path}:${line} [$checkId] $message"
            }
        }
        if ($errors.Count -gt 0) {
            $lines += "Skannausvirheita: $($errors.Count)"
            foreach ($errorItem in $errors) {
                $errorText = ($errorItem | ConvertTo-Json -Compress -Depth 10)
                $lines += "- $errorText"
            }
        }
        $lines += "JSON: $JsonPath"
        Set-Content -LiteralPath $TextPath -Encoding utf8 -Value $lines
        if ($SanitizeSecretResults) {
            [pscustomobject][ordered]@{
                results = @($filteredFindings.active)
                errorCount = $errors.Count
            } | ConvertTo-Json -Depth 20 |
                Set-Content -LiteralPath $JsonPath -Encoding utf8
        }
        $lines | ForEach-Object { Write-Host $_ }
        return New-JsonScanSummary `
            -Valid $true `
            -FindingCount $activeResults.Count `
            -ErrorCount $errors.Count `
            -AllowedCount $filteredFindings.allowedCount `
            -Findings @($filteredFindings.active)
    }
    catch {
        Add-Content -LiteralPath $TextPath -Encoding utf8 -Value "Semgrep-raportin parsinta epaonnistui: $($_.Exception.Message)"
        return New-JsonScanSummary -Valid $false -FindingCount 0 -ErrorCount 1
    }
}

function Invoke-SemgrepScan {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string[]]$ConfigArgs,
        [Parameter(Mandatory)][string]$ReportName,
        [Parameter(Mandatory)][string]$JsonReportName,
        $Exceptions = ([pscustomobject]@{ schemaVersion = 1; exceptions = @() }),
        [switch]$SanitizeSecretResults
    )

    $semgrep = Get-Command semgrep -ErrorAction SilentlyContinue
    if ($null -eq $semgrep) {
        return New-SkipResult -Context $Context -Name $Name -ReportName $ReportName -Reason "semgrep ei ole PATHissa." -InstallCommand "pipx install semgrep"
    }

    $reportPath = Join-Path $Context.ReportsDir $ReportName
    $jsonPath = Join-Path $Context.ReportsDir $JsonReportName
    $args = @(
        "scan",
        "--metrics=off",
        "--quiet",
        "--json",
        "--error",
        "--strict"
    )
    foreach ($configArg in $ConfigArgs) {
        $args += @("--config", $configArg)
    }
    $args += @(
        "--exclude", ".gradle",
        "--exclude", ".idea",
        "--exclude", ".vs",
        "--exclude", "app/build",
        "--exclude", "baselineprofile/build",
        "--exclude", "build",
        "--exclude", "reports",
        "--disable-version-check",
        "--output", $jsonPath,
        "."
    )

    $code = Invoke-NativeReport -Executable $semgrep.Source -Arguments $args -WorkingDirectory $Context.Root -ReportPath $reportPath -Title $Name -Context $Context
    $semgrepSummary = Convert-SemgrepJsonToText `
        -JsonPath $jsonPath -TextPath $reportPath -Title $Name -Exceptions $Exceptions `
        -SanitizeSecretResults:$SanitizeSecretResults
    if (-not $semgrepSummary.Valid) {
        $code = 2
    } elseif ($semgrepSummary.ErrorCount -gt 0) {
        $code = 1
    } elseif ($code -in @(0, 1)) {
        $code = if ($semgrepSummary.FindingCount -gt 0) { 1 } else { 0 }
    }

    return New-CheckResult -Name $Name -Report $reportPath -ExitCode $code
}

function Invoke-ProjectSemgrep {
    param([Parameter(Mandatory)]$Context)

    $configPath = Join-Path $Context.Root $Context.Config.SemgrepConfig
    if (-not (Test-Path -LiteralPath $configPath)) {
        $reportPath = Join-Path $Context.ReportsDir "security-android-semgrep.txt"
        Ensure-ReportsDir -Context $Context
        Write-ReportHeader -Path $reportPath -Title "project semgrep" -Context $Context -CommandText "semgrep scan --config $($Context.Config.SemgrepConfig)"
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "Projektikohtainen Semgrep-konfig puuttuu: $configPath"
        return New-CheckResult -Name "project semgrep" -Report $reportPath -ExitCode 1
    }

    return Invoke-SemgrepScan -Context $Context -Name "project semgrep" -ConfigArgs @($configPath) -ReportName "security-android-semgrep.txt" -JsonReportName "security-android-semgrep.json"
}

function Invoke-LintCheckCommand {
    param([Parameter(Mandatory)]$Context)

    return @(
        Invoke-GradleTaskReport -Context $Context -Task $Context.Config.KtlintTask -ReportName "ktlint.txt" -Title "ktlint"
        Invoke-GradleTaskReport -Context $Context -Task $Context.Config.DetektTask -ReportName "detekt.txt" -Title "detekt"
        Invoke-GradleTaskReport -Context $Context -Task $Context.Config.LintTask -ReportName "lint.txt" -Title "android lint" -LintFindingPolicy "HighRisk"
    )
}

function Invoke-GradleDependencyVerification {
    param(
        [Parameter(Mandatory)]$Context,
        [switch]$InitVerification
    )

    $reportPath = Join-Path $Context.ReportsDir "dependency-verification.txt"
    $metadataPath = Join-Path $Context.Root "gradle\verification-metadata.xml"
    $gradle = Get-GradleExecutable -Context $Context

    if ($InitVerification) {
        $args = @("--no-daemon", "--write-verification-metadata", "sha256,pgp", "help", "--console=plain")
        $code = Invoke-NativeReport -Executable $gradle -Arguments $args -WorkingDirectory $Context.Root -ReportPath $reportPath -Title "gradle dependency verification init" -Context $Context
        return New-CheckResult -Name "gradle dependency verification" -Report $reportPath -ExitCode $code
    }

    if (-not (Test-Path -LiteralPath $metadataPath)) {
        Ensure-ReportsDir -Context $Context
        Write-ReportHeader -Path $reportPath -Title "gradle dependency verification" -Context $Context -CommandText "metadata check"
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            "SKIPPED: gradle/verification-metadata.xml puuttuu."
            "Luo metatiedot harkitusti komennolla: dc -InitVerification"
        )
        Write-Host "gradle dependency verification: SKIPPED - verification-metadata.xml puuttuu."
        return New-CheckResult -Name "gradle dependency verification" -Report $reportPath -ExitCode 0 -SkipReason "verification-metadata.xml puuttuu."
    }

    $exitCode = 0
    Ensure-ReportsDir -Context $Context
    Write-ReportHeader -Path $reportPath -Title "gradle dependency verification" -Context $Context -CommandText "gradlew $($Context.Config.DependenciesTask)"
    foreach ($configuration in $Context.Config.GradleDependencyConfigurations) {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "== $configuration =="
        Push-Location -LiteralPath $Context.Root
        try {
            $code =
                Invoke-WithProcessEnvironment -Environment (Get-NativeProcessEnvironment) -Script {
                    & $gradle "--no-daemon" $Context.Config.DependenciesTask "--configuration" $configuration "--console=plain" *>&1 |
                        Tee-Object -FilePath $reportPath -Append |
                        Out-Host
                    if ($null -ne $global:LASTEXITCODE) { [int]$global:LASTEXITCODE } else { 0 }
                }
            if ($code -ne 0 -and $exitCode -eq 0) {
                $exitCode = $code
            }
        }
        catch {
            Add-Content -LiteralPath $reportPath -Encoding utf8 -Value $_.Exception.Message
            if ($exitCode -eq 0) {
                $exitCode = 1
            }
        }
        finally {
            Pop-Location
        }
    }

    return New-CheckResult -Name "gradle dependency verification" -Report $reportPath -ExitCode $exitCode
}

function Resolve-OsvScannerExecutable {
    param([Parameter(Mandatory)]$Context)

    $tool = Get-Command osv-scanner -ErrorAction SilentlyContinue
    if ($null -ne $tool) {
        return $tool.Source
    }

    $toolDir = Join-Path $Context.Root ".gradle\android-check-tools\osv-scanner"
    $localTool = Join-Path $toolDir "osv-scanner.exe"
    if (Test-Path -LiteralPath $localTool) {
        return $localTool
    }

    New-Item -ItemType Directory -Force -Path $toolDir | Out-Null

    $arch = [System.Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString().ToLowerInvariant()
    $assetName = switch ($arch) {
        "arm64" { "osv-scanner_windows_arm64.exe" }
        default { "osv-scanner_windows_amd64.exe" }
    }

    $headers = @{ "User-Agent" = "AndroidProjectChecks" }
    $release = Invoke-RestMethod -Uri "https://api.github.com/repos/google/osv-scanner/releases/latest" -Headers $headers
    $asset = @($release.assets | Where-Object { $_.name -eq $assetName }) | Select-Object -First 1
    $checksums = @($release.assets | Where-Object { $_.name -eq "osv-scanner_SHA256SUMS" }) | Select-Object -First 1
    if ($null -eq $asset -or $null -eq $checksums) {
        throw "OSV-Scannerin release-assetia ei loytynyt: $assetName"
    }

    $downloadPath = Join-Path $toolDir $assetName
    $checksumPath = Join-Path $toolDir "osv-scanner_SHA256SUMS"
    Invoke-WebRequest -Uri $asset.browser_download_url -Headers $headers -OutFile $downloadPath
    Invoke-WebRequest -Uri $checksums.browser_download_url -Headers $headers -OutFile $checksumPath

    $expectedHash =
        Get-Content -LiteralPath $checksumPath |
        Where-Object { $_ -match "\s+$([regex]::Escape($assetName))$" } |
        ForEach-Object { ($_ -split "\s+")[0] } |
        Select-Object -First 1
    if ([string]::IsNullOrWhiteSpace($expectedHash)) {
        throw "OSV-Scannerin tarkistussumma puuttuu: $assetName"
    }

    $actualHash = (Get-FileHash -LiteralPath $downloadPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualHash -ne $expectedHash.ToLowerInvariant()) {
        Remove-Item -LiteralPath $downloadPath -Force -ErrorAction SilentlyContinue
        throw "OSV-Scannerin SHA256 ei tasmää: $assetName"
    }

    Move-Item -LiteralPath $downloadPath -Destination $localTool -Force
    return $localTool
}

function Test-OsvFilteredPackageLine {
    param([Parameter(Mandatory)]$Line)

    return ([string]$Line) -match "^Package .+ has been filtered out because:"
}

function Add-OsvNativeOutput {
    param(
        [Parameter(Mandatory)][string]$ReportPath,
        [AllowNull()][string]$Content
    )

    $filteredCount = 0
    if ([string]::IsNullOrEmpty($Content)) {
        return $filteredCount
    }

    $normalized = $Content -replace "`r`n", "`n" -replace "`r", "`n"
    foreach ($line in ($normalized -split "`n")) {
        if ([string]::IsNullOrEmpty($line)) {
            continue
        }

        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value $line
        if (Test-OsvFilteredPackageLine -Line $line) {
            $filteredCount++
        } else {
            Write-Host $line
        }
    }

    return $filteredCount
}

function Invoke-OsvNativeReport {
    param(
        [Parameter(Mandatory)][string]$Executable,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory)][string]$WorkingDirectory,
        [Parameter(Mandatory)][string]$ReportPath,
        [Parameter(Mandatory)]$Context
    )

    Ensure-ReportsDir -Context $Context
    Write-ReportHeader -Path $ReportPath -Title "osv-scanner" -Context $Context -CommandText (Join-CommandText -Executable $Executable -Arguments $Arguments)

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $Executable
    $startInfo.Arguments = Join-ProcessArguments -Arguments $Arguments
    $startInfo.WorkingDirectory = $WorkingDirectory
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.CreateNoWindow = $true

    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    try {
        [void]$process.Start()
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()

        $filteredCount = 0
        $filteredCount += Add-OsvNativeOutput -ReportPath $ReportPath -Content $stdoutTask.Result
        $filteredCount += Add-OsvNativeOutput -ReportPath $ReportPath -Content $stderrTask.Result

        return [pscustomobject]@{
            ExitCode = [int]$process.ExitCode
            FilteredCount = $filteredCount
        }
    }
    catch {
        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value $_.Exception.Message
        return [pscustomobject]@{
            ExitCode = 1
            FilteredCount = 0
        }
    }
    finally {
        $process.Dispose()
    }
}

function Get-OsvJsonSummary {
    param([Parameter(Mandatory)][string]$JsonPath)

    if (-not (Test-Path -LiteralPath $JsonPath)) {
        throw "OSV JSON -raportti puuttuu: $JsonPath"
    }

    $json = Get-Content -Raw -Encoding utf8 -LiteralPath $JsonPath | ConvertFrom-Json
    if ($null -eq $json.PSObject.Properties["results"]) {
        throw "OSV JSON -raportista puuttuu results-kentta: $JsonPath"
    }

    $resultCount = @($json.results).Count
    $packageCount = 0
    $findingCount = 0

    foreach ($result in @($json.results)) {
        foreach ($package in @($result.packages)) {
            $packageCount++
            $groups = @($package.groups)
            if ($groups.Count -gt 0) {
                $findingCount += $groups.Count
            } else {
                $findingCount += @($package.vulnerabilities).Count
            }
        }
    }

    return [pscustomobject]@{
        ResultCount = $resultCount
        PackageCount = $packageCount
        FindingCount = $findingCount
    }
}

function Test-OsvConfigHasBroadPackageIgnore {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $false
    }

    $currentBlock = @()
    $insidePackageOverride = $false

    function Test-OsvPackageOverrideBlock {
        param([string[]]$Lines)

        $hasFullIgnore = $false
        $hasPackageSelector = $false
        foreach ($line in $Lines) {
            $withoutComment = ($line -replace "\s+#.*$", "").Trim()
            if ($withoutComment -match '^ignore\s*=\s*true$') {
                $hasFullIgnore = $true
            }
            if ($withoutComment -match '^(name|group)\s*=') {
                $hasPackageSelector = $true
            }
        }

        return $hasFullIgnore -and -not $hasPackageSelector
    }

    foreach ($line in (Get-Content -LiteralPath $Path -Encoding utf8)) {
        $trimmed = $line.Trim()
        if ($trimmed -match '^\[\[PackageOverrides\]\]') {
            if ($insidePackageOverride -and (Test-OsvPackageOverrideBlock -Lines $currentBlock)) {
                return $true
            }
            $insidePackageOverride = $true
            $currentBlock = @()
            continue
        }

        if ($trimmed -match '^\[\[') {
            if ($insidePackageOverride -and (Test-OsvPackageOverrideBlock -Lines $currentBlock)) {
                return $true
            }
            $insidePackageOverride = $false
            $currentBlock = @()
            continue
        }

        if ($insidePackageOverride) {
            $currentBlock += $line
        }
    }

    return $insidePackageOverride -and (Test-OsvPackageOverrideBlock -Lines $currentBlock)
}

function Add-OsvScanSummary {
    param(
        [Parameter(Mandatory)][string]$ReportPath,
        [Parameter(Mandatory)][string]$JsonPath,
        [int]$FilteredCount = -1
    )

    if ($FilteredCount -lt 0) {
        $FilteredCount = 0
        if (Test-Path -LiteralPath $ReportPath) {
            $FilteredCount = @(Select-String -LiteralPath $ReportPath -Pattern "^Package .+ has been filtered out because:").Count
        }
    }

    try {
        $jsonSummary = Get-OsvJsonSummary -JsonPath $JsonPath
        $lines = @(
            ""
            "OSV-yhteenveto"
            "JSON: $JsonPath"
            "JSON-tuloskohteet: $($jsonSummary.ResultCount)"
            "JSON-paketit joissa loydoksia: $($jsonSummary.PackageCount)"
            "JSON-loydokset: $($jsonSummary.FindingCount)"
            "Suodatettuja paketteja raportissa: $FilteredCount"
            "Suodatetut Package-rivit tallennettiin raporttiin, mutta piilotettiin terminaalista."
        )
        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value $lines
        $lines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { Write-Host $_ }
        return $true
    }
    catch {
        $lines = @(
            ""
            "OSV-yhteenveto"
            "JSON: $JsonPath"
            "OSV JSON -raporttia ei voitu tulkita: $($_.Exception.Message)"
            "Suodatettuja paketteja raportissa: $FilteredCount"
        )
        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value $lines
        $lines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { Write-Host $_ }
        return $false
    }
}

function Invoke-OsvScanCommand {
    param([Parameter(Mandatory)]$Context)

    $reportPath = Join-Path $Context.ReportsDir "osv.txt"
    $jsonPath = Join-Path $Context.ReportsDir "osv.json"
    $configPath = Join-Path $Context.Root "gradle\osv-scanner.toml"

    if (Test-OsvConfigHasBroadPackageIgnore -Path $configPath) {
        Ensure-ReportsDir -Context $Context
        Write-ReportHeader -Path $reportPath -Title "osv-scanner" -Context $Context -CommandText "osv-scanner config validation"
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            "gradle\osv-scanner.toml sisältää liian laajan [[PackageOverrides]] ignore = true -säännön.",
            "Rajaa OSV-poikkeukset pakettikohtaisesti name/group-kentällä tai käytä IgnoredVulns-poikkeuksia perusteluineen.",
            "Laaja ecosystem- tai koko metadata -ignore tekee OSV-raportista väärän vihreän Android-projektien Maven-riippuvuuksille."
        )
        return New-CheckResult -Name "osv-scanner" -Report $reportPath -ExitCode 1
    }

    try {
        $tool = Resolve-OsvScannerExecutable -Context $Context
    }
    catch {
        return New-SkipResult -Context $Context -Name "osv-scanner" -ReportName "osv.txt" -Reason "osv-scanneria ei voitu asentaa: $($_.Exception.Message)" -InstallCommand "Lataa uusin osv-scanner_windows_*.exe osoitteesta https://github.com/google/osv-scanner/releases ja lisaa se PATHiin."
    }

    $args = @(
        "scan",
        "source",
        "--recursive",
        "--experimental-exclude", ".worktrees",
        "--experimental-exclude", ".deepsec",
        "--experimental-exclude", "caches",
        "--format", "json"
    )
    if (Test-Path -LiteralPath $configPath -PathType Leaf) {
        $args += @("--config", $configPath)
    }
    $args += @("--output-file", $jsonPath, ".")
    $scanResult = Invoke-OsvNativeReport -Executable $tool -Arguments $args -WorkingDirectory $Context.Root -ReportPath $reportPath -Context $Context
    $code = [int]$scanResult.ExitCode
    $jsonValid = Add-OsvScanSummary -ReportPath $reportPath -JsonPath $jsonPath -FilteredCount $scanResult.FilteredCount
    if (-not $jsonValid -and $code -eq 0) {
        $code = 1
    }
    return New-CheckResult -Name "osv-scanner" -Report $reportPath -ExitCode $code
}

function Invoke-OwaspDependencyCheck {
    param([Parameter(Mandatory)]$Context)

    $reportPath = Join-Path $Context.ReportsDir "security-deps.txt"
    $rawReportPath = Join-Path $Context.ReportsDir "security-deps-raw.txt"
    $jsonReportPath = Join-Path $Context.ReportsDir "dependency-check-report.json"
    $htmlReportPath = Join-Path $Context.ReportsDir "dependency-check-report.html"
    $dataDir = Join-Path $Context.Root ".gradle\dependency-check-data"
    $gradleHome = Join-Path $Context.Root ".gradle\security-check-home"
    $task = if ($env:DEPENDENCY_CHECK_TASK) { $env:DEPENDENCY_CHECK_TASK } else { $Context.Config.DependencyCheckTask }
    $envMap = @{
        GRADLE_USER_HOME = $gradleHome
        DEPENDENCY_CHECK_DATA_DIRECTORY = $dataDir
    }
    if (-not [string]::IsNullOrWhiteSpace($env:DEPENDENCY_CHECK_AUTO_UPDATE)) {
        $autoUpdate = $env:DEPENDENCY_CHECK_AUTO_UPDATE -in @("1", "true", "yes", "on")
        $envMap["DEPENDENCY_CHECK_AUTO_UPDATE"] = if ($autoUpdate) { "true" } else { "false" }
    }
    $nvdApiKey = [Environment]::GetEnvironmentVariable("NVD_API_KEY", "Process")
    if ([string]::IsNullOrWhiteSpace($nvdApiKey)) {
        $nvdApiKey = [Environment]::GetEnvironmentVariable("NVD_API_KEY", "User")
    }
    if (-not [string]::IsNullOrWhiteSpace($nvdApiKey)) {
        $envMap["NVD_API_KEY"] = $nvdApiKey
    }

    Ensure-ReportsDir -Context $Context
    Set-Content -LiteralPath $rawReportPath -Encoding utf8 -Value @()
    Remove-Item -LiteralPath $jsonReportPath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $htmlReportPath -Force -ErrorAction SilentlyContinue
    $gradle = Get-GradleExecutable -Context $Context
    $args = @("--no-daemon", $task, "--no-configuration-cache", "--console=plain")
    $code = Invoke-NativeReport -Executable $gradle -Arguments $args -WorkingDirectory $Context.Root -ReportPath $rawReportPath -Title "owasp dependency-check raw" -Context $Context -Environment $envMap

    Write-ReportHeader -Path $reportPath -Title "owasp dependency-check" -Context $Context -CommandText (Join-CommandText -Executable $gradle -Arguments $args)
    if ($code -ne 0) {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "Dependency-check palautti virhekoodin $code. Raakaloki: $rawReportPath"
    }

    if (-not (Test-Path -LiteralPath $jsonReportPath)) {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            "Yhteenvetoa ei voitu muodostaa: dependency-check-report.json puuttuu."
            "Raakaloki: $rawReportPath"
        )
        $missingReportCode = if ($code -eq 0) { 1 } else { $code }
        return New-CheckResult -Name "owasp dependency-check" -Report $reportPath -ExitCode $missingReportCode
    }

    try {
        $data = Get-Content -Raw -Encoding utf8 -LiteralPath $jsonReportPath | ConvertFrom-Json
        $packageVulns = [ordered]@{}
        foreach ($dependency in @($data.dependencies)) {
            $vulnerabilityProperty = $dependency.PSObject.Properties["vulnerabilities"]
            $vulns = if ($vulnerabilityProperty) { @($vulnerabilityProperty.Value) } else { @() }
            if ($vulns.Count -eq 0) {
                continue
            }

            $vulnIds = @($vulns | ForEach-Object { if ($_.name) { $_.name } else { "?" } } | Sort-Object -Unique)
            $packages = @($dependency.packages | ForEach-Object { $_.id } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            if ($packages.Count -eq 0) {
                $packages = @($(if ($dependency.fileName) { $dependency.fileName } else { "?" }))
            }

            foreach ($packageId in $packages) {
                if (-not $packageVulns.Contains($packageId)) {
                    $packageVulns[$packageId] = [System.Collections.Generic.HashSet[string]]::new()
                }
                foreach ($vulnId in $vulnIds) {
                    [void]$packageVulns[$packageId].Add($vulnId)
                }
            }
        }

        $lines = @()
        if ($packageVulns.Count -eq 0) {
            $lines += "Ei loydoksia."
        } else {
            $totalVulns = 0
            foreach ($set in $packageVulns.Values) {
                $totalVulns += $set.Count
            }
            $lines += "Loydoksia: $($packageVulns.Count) pakettia, $totalVulns yksilollista CVE-viittausta"
            foreach ($packageId in ($packageVulns.Keys | Sort-Object)) {
                $cves = @($packageVulns[$packageId] | Sort-Object) -join ", "
                $lines += "- ${packageId}: $cves"
            }
        }
        $lines += "JSON: $jsonReportPath"
        $lines += "Raakaloki: $rawReportPath"
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value $lines
        $lines | ForEach-Object { Write-Host $_ }
    }
    catch {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "Raportin parsinta epaonnistui: $($_.Exception.Message)"
        if ($code -eq 0) {
            $code = 1
        }
    }

    return New-CheckResult -Name "owasp dependency-check" -Report $reportPath -ExitCode $code
}

function Invoke-DependencyCheckCommand {
    param(
        [Parameter(Mandatory)]$Context,
        [switch]$InitVerification
    )

    return @(
        Invoke-GradleDependencyVerification -Context $Context -InitVerification:$InitVerification
        Invoke-OsvScanCommand -Context $Context
        Invoke-OwaspDependencyCheck -Context $Context
    )
}

function Get-AndroidCheckToolDirectory {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string]$ToolName
    )

    return Join-Path $Context.Root ".gradle\android-check-tools\$ToolName"
}

function Remove-AndroidCheckToolTempDirectory {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Parent
    )

    $fullParent = [System.IO.Path]::GetFullPath($Parent).TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar) + [System.IO.Path]::DirectorySeparatorChar
    $fullPath = [System.IO.Path]::GetFullPath($Path)
    if (-not $fullPath.StartsWith($fullParent, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Valiaikaista tyokaluhakemistoa ei poisteta, koska polku ei ole cache-hakemiston alla: $fullPath"
    }

    Remove-Item -LiteralPath $fullPath -Recurse -Force -ErrorAction SilentlyContinue
}

function Get-ReleaseAssetOrThrow {
    param(
        [Parameter(Mandatory)]$Release,
        [Parameter(Mandatory)][string]$AssetName,
        [Parameter(Mandatory)][string]$ToolName
    )

    $asset = @($Release.assets | Where-Object { $_.name -eq $AssetName }) | Select-Object -First 1
    if ($null -eq $asset) {
        throw "$ToolName release-assetia ei loytynyt: $AssetName"
    }
    return $asset
}

function Confirm-ReleaseAssetChecksum {
    param(
        [Parameter(Mandatory)][string]$DownloadPath,
        [Parameter(Mandatory)][string]$ChecksumPath,
        [Parameter(Mandatory)][string]$AssetName,
        [Parameter(Mandatory)][string]$ToolName
    )

    $expectedHash =
        Get-Content -LiteralPath $ChecksumPath |
        Where-Object { $_ -match "\s+$([regex]::Escape($AssetName))$" } |
        ForEach-Object { ($_ -split "\s+")[0] } |
        Select-Object -First 1
    if ([string]::IsNullOrWhiteSpace($expectedHash)) {
        throw "$ToolName tarkistussumma puuttuu: $AssetName"
    }

    $actualHash = (Get-FileHash -LiteralPath $DownloadPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualHash -ne $expectedHash.ToLowerInvariant()) {
        Remove-Item -LiteralPath $DownloadPath -Force -ErrorAction SilentlyContinue
        throw "$ToolName SHA256 ei tasmaa: $AssetName"
    }
}

function Confirm-GitHubReleaseAssetDigest {
    param(
        [Parameter(Mandatory)][string]$DownloadPath,
        [Parameter(Mandatory)]$Asset,
        [Parameter(Mandatory)][string]$AssetName,
        [Parameter(Mandatory)][string]$ToolName
    )

    $digest = [string]$Asset.digest
    if ([string]::IsNullOrWhiteSpace($digest) -or -not $digest.StartsWith("sha256:", [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "$ToolName GitHub-release ei sisalla SHA256-digestia: $AssetName"
    }

    $expectedHash = $digest.Substring("sha256:".Length).ToLowerInvariant()
    $actualHash = (Get-FileHash -LiteralPath $DownloadPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualHash -ne $expectedHash) {
        Remove-Item -LiteralPath $DownloadPath -Force -ErrorAction SilentlyContinue
        throw "$ToolName SHA256 ei tasmaa: $AssetName"
    }
}

function Resolve-GitHubReleaseArchiveTool {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string]$ToolName,
        [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)][string]$ArchiveExtension,
        [Parameter(Mandatory)][string]$WindowsX64Suffix,
        [Parameter(Mandatory)][string]$WindowsArm64Suffix,
        [Parameter(Mandatory)][string]$ExecutableName
    )

    $command = Get-Command $ToolName -ErrorAction SilentlyContinue
    if ($null -ne $command) {
        return $command.Source
    }

    $toolDir = Get-AndroidCheckToolDirectory -Context $Context -ToolName $ToolName
    $localTool = Join-Path $toolDir $ExecutableName
    if (Test-Path -LiteralPath $localTool) {
        return $localTool
    }

    New-Item -ItemType Directory -Force -Path $toolDir | Out-Null

    $headers = @{ "User-Agent" = "AndroidProjectChecks" }
    $release = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repository/releases/latest" -Headers $headers
    $version = [string]$release.tag_name
    if ($version.StartsWith("v")) {
        $version = $version.Substring(1)
    }

    $arch = [System.Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString().ToLowerInvariant()
    $suffix = switch ($arch) {
        "arm64" { $WindowsArm64Suffix }
        default { $WindowsX64Suffix }
    }
    $archiveName = "${ToolName}_${version}_${suffix}${ArchiveExtension}"
    $checksumName = "${ToolName}_${version}_checksums.txt"

    $archiveAsset = Get-ReleaseAssetOrThrow -Release $release -AssetName $archiveName -ToolName $ToolName
    $checksumAsset = Get-ReleaseAssetOrThrow -Release $release -AssetName $checksumName -ToolName $ToolName

    $downloadPath = Join-Path $toolDir $archiveName
    $checksumPath = Join-Path $toolDir $checksumName
    Invoke-WebRequest -Uri $archiveAsset.browser_download_url -Headers $headers -OutFile $downloadPath
    Invoke-WebRequest -Uri $checksumAsset.browser_download_url -Headers $headers -OutFile $checksumPath
    Confirm-ReleaseAssetChecksum -DownloadPath $downloadPath -ChecksumPath $checksumPath -AssetName $archiveName -ToolName $ToolName

    $extractDir = Join-Path $toolDir "extract-$PID"
    Remove-AndroidCheckToolTempDirectory -Path $extractDir -Parent $toolDir
    New-Item -ItemType Directory -Force -Path $extractDir | Out-Null
    try {
        if ($ArchiveExtension -eq ".zip") {
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            [System.IO.Compression.ZipFile]::ExtractToDirectory($downloadPath, $extractDir)
        } elseif ($ArchiveExtension -eq ".tar.gz") {
            $tar = Get-Command tar -ErrorAction SilentlyContinue
            if ($null -eq $tar) {
                throw "tar ei ole PATHissa arkiston purkua varten."
            }
            & $tar.Source "-xzf" $downloadPath "-C" $extractDir
            if ($LASTEXITCODE -ne 0) {
                throw "tar palautti virhekoodin $LASTEXITCODE."
            }
        } else {
            throw "Tuntematon arkistotyyppi: $ArchiveExtension"
        }

        $extractedTool = Get-ChildItem -LiteralPath $extractDir -Recurse -File -Filter $ExecutableName |
            Select-Object -First 1
        if ($null -eq $extractedTool) {
            throw "$ExecutableName puuttuu puretusta arkistosta."
        }

        Move-Item -LiteralPath $extractedTool.FullName -Destination $localTool -Force
    }
    finally {
        Remove-AndroidCheckToolTempDirectory -Path $extractDir -Parent $toolDir
    }

    return $localTool
}

function Resolve-GitleaksExecutable {
    param([Parameter(Mandatory)]$Context)

    return Resolve-GitHubReleaseArchiveTool `
        -Context $Context `
        -ToolName "gitleaks" `
        -Repository "gitleaks/gitleaks" `
        -ArchiveExtension ".zip" `
        -WindowsX64Suffix "windows_x64" `
        -WindowsArm64Suffix "windows_arm64" `
        -ExecutableName "gitleaks.exe"
}

function Resolve-TruffleHogExecutable {
    param([Parameter(Mandatory)]$Context)

    if (-not [string]::IsNullOrWhiteSpace($env:ANDROID_CHECK_TRUFFLEHOG_EXECUTABLE)) {
        if (-not (Test-Path -LiteralPath $env:ANDROID_CHECK_TRUFFLEHOG_EXECUTABLE -PathType Leaf)) {
            throw "ANDROID_CHECK_TRUFFLEHOG_EXECUTABLE ei osoita tiedostoon."
        }
        return (Resolve-Path -LiteralPath $env:ANDROID_CHECK_TRUFFLEHOG_EXECUTABLE).Path
    }
    $pathTool = Get-Command trufflehog -ErrorAction SilentlyContinue
    if ($null -ne $pathTool) {
        return $pathTool.Source
    }
    $cachedTool = Join-Path (Get-AndroidCheckToolDirectory -Context $Context -ToolName "trufflehog") "trufflehog.exe"
    if (Test-Path -LiteralPath $cachedTool -PathType Leaf) {
        return $cachedTool
    }
    throw "Lukittua TruffleHog 3.96.0 -asennusta ei löytynyt."
}

function Resolve-PmdExecutable {
    param([Parameter(Mandatory)]$Context)

    $command = Get-Command pmd -ErrorAction SilentlyContinue
    if ($null -ne $command) {
        return $command.Source
    }

    $command = Get-Command pmd.bat -ErrorAction SilentlyContinue
    if ($null -ne $command) {
        return $command.Source
    }

    $toolDir = Get-AndroidCheckToolDirectory -Context $Context -ToolName "pmd"
    $installDir = Join-Path $toolDir "pmd-dist"
    $localTool = Join-Path $installDir "bin\pmd.bat"
    if (Test-Path -LiteralPath $localTool) {
        return $localTool
    }

    New-Item -ItemType Directory -Force -Path $toolDir | Out-Null

    $headers = @{ "User-Agent" = "AndroidProjectChecks" }
    $release = Invoke-RestMethod -Uri "https://api.github.com/repos/pmd/pmd/releases/latest" -Headers $headers
    $version = [string]$release.tag_name
    if ($version -match "/") {
        $version = ($version -split "/")[-1]
    }
    if ($version.StartsWith("v")) {
        $version = $version.Substring(1)
    }

    $archiveName = "pmd-dist-$version-bin.zip"
    $archiveAsset = Get-ReleaseAssetOrThrow -Release $release -AssetName $archiveName -ToolName "PMD"
    $downloadPath = Join-Path $toolDir $archiveName
    Invoke-WebRequest -Uri $archiveAsset.browser_download_url -Headers $headers -OutFile $downloadPath
    Confirm-GitHubReleaseAssetDigest -DownloadPath $downloadPath -Asset $archiveAsset -AssetName $archiveName -ToolName "PMD"

    $extractDir = Join-Path $toolDir "extract-$PID"
    Remove-AndroidCheckToolTempDirectory -Path $extractDir -Parent $toolDir
    New-Item -ItemType Directory -Force -Path $extractDir | Out-Null
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [System.IO.Compression.ZipFile]::ExtractToDirectory($downloadPath, $extractDir)

        $extractedTool = Get-ChildItem -LiteralPath $extractDir -Recurse -File -Filter "pmd.bat" |
            Where-Object { $_.FullName -match "[\\/]bin[\\/]pmd\.bat$" } |
            Select-Object -First 1
        if ($null -eq $extractedTool) {
            throw "pmd.bat puuttuu puretusta arkistosta."
        }

        $distRoot = Split-Path -Parent (Split-Path -Parent $extractedTool.FullName)
        Remove-AndroidCheckToolTempDirectory -Path $installDir -Parent $toolDir
        Move-Item -LiteralPath $distRoot -Destination $installDir -Force
    }
    finally {
        Remove-AndroidCheckToolTempDirectory -Path $extractDir -Parent $toolDir
    }

    if (-not (Test-Path -LiteralPath $localTool)) {
        throw "PMD-asennus ei tuottanut odotettua komentoa: $localTool"
    }

    return $localTool
}

function Get-SecretScanExcludePatterns {
    return @(Get-SafeSecretScanExcludePatterns)
}

function New-SecretScanSupportFiles {
    param([Parameter(Mandatory)]$Context)

    $toolDir = Get-AndroidCheckToolDirectory -Context $Context -ToolName "secret-scan"
    New-Item -ItemType Directory -Force -Path $toolDir | Out-Null

    $patterns = Get-SecretScanExcludePatterns
    $gitleaksConfigPath = Join-Path $toolDir "gitleaks.toml"
    $truffleHogExcludePath = Join-Path $toolDir "trufflehog-exclude-paths.txt"

    $tomlLines = @(
        'title = "AndroidProjectChecks generated secret scan config"',
        "",
        "[extend]",
        "useDefault = true",
        "",
        "[[allowlists]]",
        'description = "Generated build, report, dependency, and tool cache directories"',
        "paths = ["
    )
    foreach ($pattern in $patterns) {
        $tomlLines += "  '''$pattern''',"
    }
    $tomlLines += ")"
    $tomlLines[-1] = "]"
    $tomlLines += @(
        "",
        "[[allowlists]]",
        'description = "Sonar project identifiers are not credentials"',
        'condition = "AND"',
        'regexTarget = "line"',
        "paths = [",
        "  '''(^|[\\/])sonar-project\.properties$''',",
        "]",
        "regexes = [",
        "  '''^sonar\.projectKey\s*=''',",
        "]"
    )

    Set-Content -LiteralPath $gitleaksConfigPath -Encoding utf8 -Value $tomlLines
    Set-Content -LiteralPath $truffleHogExcludePath -Encoding utf8 -Value $patterns

    return [pscustomobject]@{
        GitleaksConfig = $gitleaksConfigPath
        TruffleHogExcludePaths = $truffleHogExcludePath
    }
}

function Get-SecretScanExceptions {
    param([Parameter(Mandatory)]$Context)

    $exceptionPath = Join-Path $Context.Root "config\check-exceptions.json"
    if (-not (Test-Path -LiteralPath $exceptionPath -PathType Leaf)) {
        return [pscustomobject][ordered]@{
            schemaVersion = 1
            exceptions = @()
        }
    }
    return Import-ProjectCheckExceptions -Path $exceptionPath
}

function Get-GitleaksSecretSummary {
    param(
        [Parameter(Mandatory)][string]$JsonPath,
        [Parameter(Mandatory)]$Exceptions
    )

    if (-not (Test-Path -LiteralPath $JsonPath -PathType Leaf)) {
        return New-JsonScanSummary -Valid $false -FindingCount 0 -ErrorCount 1
    }
    try {
        $records = @(Get-Content -Raw -Encoding utf8 -LiteralPath $JsonPath | ConvertFrom-Json)
        $normalizedFindings = @(
            foreach ($record in $records) {
                [pscustomobject][ordered]@{
                    tool = "secret-scan"
                    ruleId = [string]$record.RuleID
                    path = ([string]$record.File).Replace("\", "/")
                    key = if ($null -ne $record.PSObject.Properties["Key"]) { [string]$record.Key } else { "" }
                    kind = if ($null -ne $record.PSObject.Properties["Kind"]) { [string]$record.Kind } else { [string]$record.RuleID }
                    line = if ($null -ne $record.PSObject.Properties["StartLine"]) { [int]$record.StartLine } else { 0 }
                }
            }
        )
        $filteredFindings = Select-ActiveSecretFindings -Findings $normalizedFindings -Exceptions $Exceptions
        return New-JsonScanSummary `
            -Valid $true `
            -FindingCount $filteredFindings.activeCount `
            -ErrorCount 0 `
            -AllowedCount $filteredFindings.allowedCount `
            -Findings @($filteredFindings.active)
    }
    catch {
        return New-JsonScanSummary -Valid $false -FindingCount 0 -ErrorCount 1
    }
}

function Invoke-GitleaksScan {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)]$Exceptions
    )

    try {
        $tool = Resolve-GitleaksExecutable -Context $Context
    }
    catch {
        return New-SkipResult -Context $Context -Name "gitleaks" -ReportName "gitleaks.txt" -Reason "gitleaksia ei voitu asentaa: $($_.Exception.Message)" -InstallCommand "Lataa uusin gitleaks_windows_*.zip osoitteesta https://github.com/gitleaks/gitleaks/releases ja lisaa se PATHiin."
    }

    $reportPath = Join-Path $Context.ReportsDir "gitleaks.txt"
    $jsonPath = Join-Path $Context.ReportsDir "gitleaks.json"
    $supportFiles = New-SecretScanSupportFiles -Context $Context
    $args = @(
        "dir",
        ".",
        "--redact",
        "--no-banner",
        "--no-color",
        "--config", $supportFiles.GitleaksConfig,
        "--report-format", "json",
        "--report-path", $jsonPath
    )
    $code = Invoke-NativeReport -Executable $tool -Arguments $args -WorkingDirectory $Context.Root -ReportPath $reportPath -Title "gitleaks" -Context $Context
    $summary = Get-GitleaksSecretSummary -JsonPath $jsonPath -Exceptions $Exceptions
    if (-not $summary.Valid) {
        $code = 2
    } elseif ($code -in @(0, 1)) {
        $code = if ($summary.FindingCount -gt 0) { 1 } else { 0 }
    }
    if ($summary.Valid) {
        ConvertTo-Json -InputObject @($summary.Findings) -Depth 20 |
            Set-Content -LiteralPath $jsonPath -Encoding utf8
    }
    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
        "Active findings: $($summary.FindingCount)"
        "Allowed findings: $($summary.AllowedCount)"
        "JSON: $jsonPath"
    )
    return New-CheckResult -Name "gitleaks" -Report $reportPath -ExitCode $code
}

function Resolve-GitCommitRange {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$CommitRange
    )

    $rangeParts = @($CommitRange -split '\.\.')
    if (
        $rangeParts.Count -ne 2 -or
        $CommitRange.Contains("...") -or
        [string]::IsNullOrWhiteSpace($rangeParts[0]) -or
        [string]::IsNullOrWhiteSpace($rangeParts[1])
    ) {
        throw "COMMIT_RANGE_INVALID"
    }

    $gitCommand = Get-Command git.exe -CommandType Application -ErrorAction SilentlyContinue
    if ($null -eq $gitCommand) {
        throw "GIT_MISSING"
    }

    $resolvedCommits = [Collections.Generic.List[string]]::new()
    foreach ($reference in $rangeParts) {
        $result = Invoke-ControlledProcess `
            -FilePath $gitCommand.Source `
            -Arguments @(
                "-C"
                $Root
                "rev-parse"
                "--verify"
                "--end-of-options"
                "$($reference.Trim())^{commit}"
            ) `
            -WorkingDirectory $Root `
            -Timeout (Get-ProjectCheckTimeout -CheckType Resolver)
        if ($result.exitCode -ne 0 -or $result.timedOut -or $result.cancelled) {
            throw "COMMIT_RANGE_REF_INVALID"
        }

        $commit = $result.stdout.Trim()
        if ($commit -notmatch '\A[0-9a-fA-F]{40,64}\z') {
            throw "COMMIT_RANGE_REF_INVALID"
        }
        $resolvedCommits.Add($commit.ToLowerInvariant())
    }

    return [pscustomobject][ordered]@{
        start = $resolvedCommits[0]
        end = $resolvedCommits[1]
    }
}

function Invoke-TruffleHogScan {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)]$Exceptions,
        [switch]$History,
        [AllowNull()][AllowEmptyString()][string]$CommitRange
    )

    try {
        $tool = Resolve-TruffleHogExecutable -Context $Context
    }
    catch {
        $reportPath = Join-Path $Context.ReportsDir "trufflehog.txt"
        Ensure-ReportsDir -Context $Context
        Set-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            "TruffleHog"
            "State: ERROR"
            "Reason: TOOL_MISSING"
            "Summary: Lukittua TruffleHog-asennusta ei löytynyt."
        )
        Write-Host "trufflehog: ERROR/2 TOOL_MISSING - lukittua asennusta ei löytynyt."
        return New-CheckResult -Name "trufflehog" -Report $reportPath -ExitCode 2
    }

    $lockPath = Join-Path $PSScriptRoot "..\config\tools.lock.json"
    try {
        $toolLock = Import-ProjectCheckToolLock -Path $lockPath
        $lockedTool = @($toolLock.artifacts | Where-Object id -eq "trufflehog")
        if ($lockedTool.Count -ne 1) {
            throw "TruffleHog lock entry is missing."
        }
        $isCommandScript = [IO.Path]::GetExtension($tool) -in @(".cmd", ".bat")
        $isPowerShellScript = [IO.Path]::GetExtension($tool) -eq ".ps1"
        $versionCommand = if ($isPowerShellScript) {
            @((Join-Path $PSHOME "pwsh.exe"), "-NoProfile", "-File", $tool, "--version")
        } elseif ($isCommandScript) {
            @($env:ComSpec, "/d", "/s", "/c", ('"{0}" --version' -f $tool))
        } else {
            @($tool, "--version")
        }
        $versionArtifact = [pscustomobject][ordered]@{
            id = [string]$lockedTool[0].id
            version = [string]$lockedTool[0].version
            sourceUrl = [string]$lockedTool[0].sourceUrl
            artifactName = [string]$lockedTool[0].artifactName
            sha256 = [string]$lockedTool[0].sha256
            os = @($lockedTool[0].os)
            architectures = @($lockedTool[0].architectures)
            versionCommand = $versionCommand
        }
        $versionResult = Test-LockedPathToolVersion -Artifact $versionArtifact
    }
    catch {
        $reasonCode = if ($_.Exception.Data["reasonCode"]) {
            [string]$_.Exception.Data["reasonCode"]
        } elseif ($_.Exception.Message -match "TOOL_VERSION_MISMATCH") {
            "TOOL_VERSION_MISMATCH"
        } else {
            "TOOL_MISSING"
        }
        $reportPath = Join-Path $Context.ReportsDir "trufflehog.txt"
        Ensure-ReportsDir -Context $Context
        Set-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            "TruffleHog"
            "State: ERROR"
            "Reason: $reasonCode"
            "Summary: TruffleHog-version validointi epäonnistui."
        )
        $safeErrorPrefix = ($_.Exception.Message -split ":", 2)[0]
        Write-Host "trufflehog: ERROR/2 $reasonCode - version validointi epäonnistui ($($_.Exception.GetType().Name)/$safeErrorPrefix)."
        return New-CheckResult -Name "trufflehog" -Report $reportPath -ExitCode 2
    }

    $resolvedCommitRange = $null
    if ($History) {
        try {
            $resolvedCommitRange = Resolve-GitCommitRange -Root $Context.Root -CommitRange $CommitRange
        }
        catch {
            $reportPath = Join-Path $Context.ReportsDir "trufflehog.txt"
            Ensure-ReportsDir -Context $Context
            Set-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
                "TruffleHog $($versionResult.toolVersion)"
                "State: ERROR"
                "Reason: COMMIT_RANGE_INVALID"
                "Summary: Commit-alueen molempia viitteitä ei voitu validoida commit-objekteiksi."
            )
            Write-Host "trufflehog: ERROR/2 COMMIT_RANGE_INVALID - commit-alueen validointi epäonnistui."
            return New-CheckResult -Name "trufflehog" -Report $reportPath -ExitCode 2
        }
    }

    $supportFiles = New-SecretScanSupportFiles -Context $Context
    $args = if ($History) {
        @(
            "git"
            "file://$($Context.Root.Replace('\', '/'))"
            "--since-commit"
            $resolvedCommitRange.start
            "--branch"
            $resolvedCommitRange.end
        )
    } else {
        @("filesystem", ".")
    }
    $args += @(
        "--json"
        "--no-update"
        "--no-color"
        "--force-skip-binaries"
        "--force-skip-archives"
        "--exclude-paths", $supportFiles.TruffleHogExcludePaths
        "--fail"
    )
    $runId = "trufflehog-$([guid]::NewGuid().ToString('N'))"
    $stagingRoot = Join-Path $Context.ReportsDir ".staging\$runId"
    $scanExecutable = if ($isPowerShellScript) {
        Join-Path $PSHOME "pwsh.exe"
    } elseif ($isCommandScript) {
        $env:ComSpec
    } else {
        $tool
    }
    $scanArguments = if ($isPowerShellScript) {
        @("-NoProfile", "-File", $tool) + $args
    } elseif ($isCommandScript) {
        @("/d", "/s", "/c", (Join-CommandText -Executable $tool -Arguments $args))
    } else {
        $args
    }
    $result = Invoke-SafeTruffleHogScan `
        -ProjectRoot $Context.Root `
        -StagingRoot $stagingRoot `
        -RunId $runId `
        -Executable $scanExecutable `
        -Arguments $scanArguments `
        -Exceptions $Exceptions `
        -ToolVersion $versionResult.toolVersion
    Ensure-ReportsDir -Context $Context
    $reportPath = Join-Path $Context.ReportsDir "trufflehog.txt"
    $jsonPath = Join-Path $Context.ReportsDir "trufflehog.jsonl"
    if (Test-Path -LiteralPath (Join-Path $stagingRoot "trufflehog.txt")) {
        Copy-Item -LiteralPath (Join-Path $stagingRoot "trufflehog.txt") -Destination $reportPath -Force
        Copy-Item -LiteralPath (Join-Path $stagingRoot "trufflehog.jsonl") -Destination $jsonPath -Force
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value (
            if ($History) {
                @(
                    "Scope: git-history"
                    "Commit range: $($resolvedCommitRange.start)..$($resolvedCommitRange.end)"
                )
            } else {
                "Scope: worktree"
            }
        )
    } else {
        Set-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            "TruffleHog $($versionResult.toolVersion)"
            "State: $($result.state)"
            "Reason: $($result.reasonCode)"
            "Summary: $($result.summary)"
        )
    }
    return New-CheckResult -Name "trufflehog" -Report $reportPath -ExitCode $result.exitCode
}

function Invoke-SecretScanCommand {
    param(
        [Parameter(Mandatory)]$Context,
        [switch]$History,
        [AllowNull()][AllowEmptyString()][string]$CommitRange
    )

    try {
        $exceptions = Get-SecretScanExceptions -Context $Context
    }
    catch {
        Ensure-ReportsDir -Context $Context
        $reportPath = Join-Path $Context.ReportsDir "secret-scan-exceptions.txt"
        Set-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            "Secret scan exceptions"
            "State: ERROR"
            "Reason: CONFIG_INVALID"
            "Summary: Salaisuustarkastuksen poikkeusrekisteri ei ole validi."
        )
        return @(
            New-CheckResult -Name "secret-scan exceptions" -Report $reportPath -ExitCode 2
        )
    }

    if ($History) {
        return @(
            Invoke-TruffleHogScan -Context $Context -Exceptions $exceptions -History -CommitRange $CommitRange
        )
    }
    return @(
        Invoke-GitleaksScan -Context $Context -Exceptions $exceptions
        Invoke-TruffleHogScan -Context $Context -Exceptions $exceptions
        Invoke-SemgrepScan -Context $Context -Name "semgrep secrets" -ConfigArgs @("p/secrets") `
            -ReportName "semgrep-secrets.txt" -JsonReportName "semgrep-secrets.json" `
            -Exceptions $exceptions -SanitizeSecretResults
    )
}

function Get-MobSfScanPaths {
    param([Parameter(Mandatory)]$Context)

    $paths = New-Object System.Collections.Generic.List[string]
    $rootMain = Join-Path $Context.Root "src\main"
    if (Test-Path -LiteralPath $rootMain -PathType Container) {
        $paths.Add("src/main")
    }

    Get-ChildItem -LiteralPath $Context.Root -Directory -Force -ErrorAction SilentlyContinue |
        ForEach-Object {
            $moduleMain = Join-Path $_.FullName "src\main"
            if (Test-Path -LiteralPath $moduleMain -PathType Container) {
                $paths.Add(("{0}/src/main" -f $_.Name))
            }
        }

    if ($paths.Count -eq 0) {
        return @(".")
    }
    return @($paths | Sort-Object -Unique)
}

function Get-MobSfJsonSummary {
    param([Parameter(Mandatory)][string]$JsonPath)

    if (-not (Test-Path -LiteralPath $JsonPath -PathType Leaf)) {
        return New-JsonScanSummary -Valid $false -FindingCount 0 -ErrorCount 1
    }

    try {
        $data = Get-Content -Raw -Encoding utf8 -LiteralPath $JsonPath | ConvertFrom-Json
        $errors = @($data.errors)
        $findingCount = 0
        if ($null -ne $data.results) {
            $findingCount = @($data.results.PSObject.Properties).Count
        }
        return New-JsonScanSummary -Valid $true -FindingCount $findingCount -ErrorCount $errors.Count
    }
    catch {
        return New-JsonScanSummary -Valid $false -FindingCount 0 -ErrorCount 1
    }
}

function Invoke-MobSfScanCommand {
    param([Parameter(Mandatory)]$Context)

    $tool = Get-Command mobsfscan -ErrorAction SilentlyContinue
    if ($null -eq $tool) {
        return New-SkipResult -Context $Context -Name "mobsfscan" -ReportName "mobsfscan.txt" -Reason "mobsfscan ei ole PATHissa." -InstallCommand "pipx install mobsfscan"
    }

    $reportPath = Join-Path $Context.ReportsDir "mobsfscan.txt"
    $jsonPath = Join-Path $Context.ReportsDir "mobsfscan.json"
    $scanPaths = Get-MobSfScanPaths -Context $Context
    $args = @("--json", "--type", "android", "--exit-warning")
    $configPath = Join-Path $Context.Root ".mobsf"
    if (Test-Path -LiteralPath $configPath -PathType Leaf) {
        $args += @("--config", $configPath)
    }
    $args += @("--output", $jsonPath)
    $args += $scanPaths
    $code = Invoke-NativeReport -Executable $tool.Source -Arguments $args -WorkingDirectory $Context.Root -ReportPath $reportPath -Title "mobsfscan" -Context $Context
    $mobSfSummary = Get-MobSfJsonSummary -JsonPath $jsonPath
    if (
        (-not $mobSfSummary.Valid -or $mobSfSummary.FindingCount -gt 0 -or $mobSfSummary.ErrorCount -gt 0) -and
        $code -eq 0
    ) {
        $code = 1
    }
    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
        "Findings: $($mobSfSummary.FindingCount)"
        "Errors: $($mobSfSummary.ErrorCount)"
    )
    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "Scan paths: $($scanPaths -join ', ')"
    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "JSON: $jsonPath"
    return New-CheckResult -Name "mobsfscan" -Report $reportPath -ExitCode $code
}

function Invoke-DeepSecCommand {
    param(
        [Parameter(Mandatory)]$Context,
        [switch]$AllowExternalAI,
        [AllowNull()][AllowEmptyString()][string]$Provider
    )

    $hasExecutableOverride = -not [string]::IsNullOrWhiteSpace($env:ANDROID_CHECK_DEEPSEC_EXECUTABLE)
    $executable = if ($hasExecutableOverride) {
        $env:ANDROID_CHECK_DEEPSEC_EXECUTABLE
    } else {
        $pnpm = Get-Command pnpm -ErrorAction SilentlyContinue
        if ($null -eq $pnpm) { "pnpm" } else { $pnpm.Source }
    }
    $arguments = if ($hasExecutableOverride) {
        @()
    } else {
        @("--dir", (Join-Path $Context.Root ".deepsec"), "deepsec:scan", "--")
    }
    if ([IO.Path]::GetExtension($executable) -eq ".ps1") {
        $arguments = @("-NoProfile", "-File", $executable) + $arguments
        $executable = Join-Path $PSHOME "pwsh.exe"
    }
    $runId = "deepsec-$([guid]::NewGuid().ToString('N'))"
    $stagingRoot = Join-Path $Context.ReportsDir ".staging\$runId"
    $result = Invoke-SafeDeepSecCheck `
        -ProjectRoot $Context.Root `
        -StagingRoot $stagingRoot `
        -RunId $runId `
        -Manifest (Get-DeepSecManifestPolicy -Context $Context) `
        -AllowExternalAI:$AllowExternalAI `
        -Provider $Provider `
        -Executable $executable `
        -Arguments $arguments `
        -ToolVersion "2.2.9"
    Ensure-ReportsDir -Context $Context
    $reportPath = Join-Path $Context.ReportsDir "deepsec.txt"
    $lines = @(
        "DeepSec 2.2.9"
        "State: $($result.state)"
        "Reason: $($result.reasonCode)"
        "Summary: $($result.summary)"
        "Provider: $(Get-SafeDeepSecProviderLabel -Provider $Provider)"
        "Cost warning: External AI usage may incur provider cost."
    )
    Set-Content -LiteralPath $reportPath -Encoding utf8 -Value $lines
    Write-Host ("deepsec: {0}/{1} {2} - {3}" -f $result.state, $result.exitCode, $result.reasonCode, $result.summary)
    if (Test-Path -LiteralPath (Join-Path $stagingRoot "deepsec.json")) {
        Copy-Item -LiteralPath (Join-Path $stagingRoot "deepsec.json") -Destination (Join-Path $Context.ReportsDir "deepsec.json") -Force
    }
    return New-CheckResult -Name "deepsec" -Report $reportPath -ExitCode $result.exitCode
}

function Invoke-AndroidCheckCommand {
    param([Parameter(Mandatory)]$Context)

    return @(
        Invoke-ProjectSemgrep -Context $Context
        Invoke-MobSfScanCommand -Context $Context
    )
}

function Get-PmdLanguageSourceDirectories {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][ValidateSet("kotlin", "java")][string]$Language
    )

    $extension = if ($Language -eq "kotlin") { "*.kt" } else { "*.java" }
    $directories = @()
    foreach ($module in $Context.Config.ApplicationModules) {
        $sourceRoot = Join-Path $module.AbsolutePath "src"
        if (-not (Test-Path -LiteralPath $sourceRoot -PathType Container)) {
            continue
        }
        foreach ($sourceSet in Get-ChildItem -LiteralPath $sourceRoot -Directory -Force -ErrorAction SilentlyContinue) {
            foreach ($languageDirectoryName in @("java", "kotlin")) {
                $languageDirectory = Join-Path $sourceSet.FullName $languageDirectoryName
                if (-not (Test-Path -LiteralPath $languageDirectory -PathType Container)) {
                    continue
                }
                $hasFiles = $null -ne (
                    Get-ChildItem -LiteralPath $languageDirectory -Recurse -File -Filter $extension -ErrorAction SilentlyContinue |
                        Select-Object -First 1
                )
                if ($hasFiles) {
                    $directories += $languageDirectory.Substring($Context.Root.Length).TrimStart([char[]]"\/")
                }
            }
        }
    }
    return @($directories | Sort-Object -Unique)
}

function Invoke-PmdCheckCommand {
    param([Parameter(Mandatory)]$Context)

    try {
        $pmd = Resolve-PmdExecutable -Context $Context
    }
    catch {
        return New-SkipResult -Context $Context -Name "PMD CPD" -ReportName "pmd-cpd.txt" -Reason "PMD:tä ei voitu asentaa: $($_.Exception.Message)" -InstallCommand "Asenna PMD: https://pmd.github.io/ tai lisaa pmd.bat PATHiin."
    }

    $languageDirectories = [ordered]@{
        kotlin = @(Get-PmdLanguageSourceDirectories -Context $Context -Language "kotlin")
        java = @(Get-PmdLanguageSourceDirectories -Context $Context -Language "java")
    }
    if ($languageDirectories.kotlin.Count -eq 0 -and $languageDirectories.java.Count -eq 0) {
        return New-SkipResult -Context $Context -Name "PMD CPD" -ReportName "pmd-cpd.txt" -Reason "Kotlin/Java-lahdetiedostoja ei loytynyt sovellusmoduuleista." -InstallCommand "Tarkista sovellusmoduulien src/*/java- ja src/*/kotlin-polut."
    }

    $minimumTokens = if ($env:PMD_CPD_MINIMUM_TOKENS) { $env:PMD_CPD_MINIMUM_TOKENS } else { "50" }
    $reportPath = Join-Path $Context.ReportsDir "pmd-cpd.txt"
    Ensure-ReportsDir -Context $Context
    Write-ReportHeader -Path $reportPath -Title "PMD CPD" -Context $Context -CommandText "pmd cpd --minimum-tokens $minimumTokens --language kotlin/java"

    $overallCode = 0
    foreach ($language in @("kotlin", "java")) {
        $sourceDirs = @($languageDirectories[$language])
        if ($sourceDirs.Count -eq 0) {
            Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @("== $language ==", "SKIPPED: lahdetiedostoja ei loytynyt.", "")
            continue
        }

        $args = @(
            "cpd",
            "--minimum-tokens", $minimumTokens,
            "--language", $language,
            "--format", "text",
            "--encoding", "utf-8",
            "--skip-duplicate-files"
        )
        foreach ($dir in $sourceDirs) {
            $args += @("--dir", $dir)
        }

        $languageReportPath = Join-Path $Context.ReportsDir "pmd-cpd-$language.txt"
        $code = Invoke-NativeReport -Executable $pmd -Arguments $args -WorkingDirectory $Context.Root -ReportPath $languageReportPath -Title "PMD CPD $language" -Context $Context
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "== $language =="
        Get-Content -LiteralPath $languageReportPath -Encoding utf8 | Add-Content -LiteralPath $reportPath -Encoding utf8
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value ""
        if ($code -ne 0 -and ($overallCode -eq 0 -or $code -ne 4)) {
            $overallCode = $code
        }
    }

    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "Minimum tokens: $minimumTokens"
    return New-CheckResult -Name "PMD CPD" -Report $reportPath -ExitCode $overallCode
}

function Invoke-ComposeStabilityCommand {
    param([Parameter(Mandatory)]$Context)

    $projectText = Get-ProjectText -Context $Context
    if ($projectText -notmatch "com\.github\.skydoves\.compose\.stability\.analyzer" -and $projectText -notmatch "stability[.-]analyzer") {
        return New-ConfigurationResult -Context $Context -Name "compose stability analyzer" -ReportName "compose-stability.txt" -Message "Compose Stability Analyzer Gradle -pluginia ei ole konfiguroitu." -Instructions @(
            "Lisaa libs.versions.toml [plugins] -osioon: stability-analyzer = { id = `"com.github.skydoves.compose.stability.analyzer`", version = `"0.11.0`" }",
            "Lisaa root build.gradle.kts: alias(libs.plugins.stability.analyzer) apply false",
            "Lisaa sovellusmoduulin build.gradle.kts plugins-osioon: alias(libs.plugins.stability.analyzer)",
            "Varmista aina pluginin release notes -sivulta yhteensopivuus projektin Kotlin-version kanssa."
        )
    }

    return Invoke-GradleTaskReport -Context $Context -Task $Context.Config.StabilityCheckTask -ReportName "compose-stability.txt" -Title "compose stability analyzer"
}

function Invoke-ComposeRulesCommand {
    param([Parameter(Mandatory)]$Context)

    $projectText = Get-ProjectText -Context $Context
    if ($projectText -notmatch "io\.nlopez\.compose\.rules") {
        return New-ConfigurationResult -Context $Context -Name "compose-rules" -ReportName "compose-rules.txt" -Message "mrmans0n/compose-rules ei ole konfiguroitu detekt- tai ktlint-saeaentoihin." -Instructions @(
            "Lisaa version catalogiin io.nlopez.compose.rules:detekt:0.6.3 ja tarvittaessa io.nlopez.compose.rules:ktlint:0.6.3.",
            "Lisaa sovellusmoduulin build.gradle.kts dependencies-osioon detektPlugins(...) ja ktlintia kayttavissa projekteissa ktlintRuleset(...)."
        )
    }

    return @(
        Invoke-GradleTaskReport -Context $Context -Task $Context.Config.KtlintTask -ReportName "compose-rules-ktlint.txt" -Title "compose-rules ktlint"
        Invoke-GradleTaskReport -Context $Context -Task $Context.Config.DetektTask -ReportName "compose-rules-detekt.txt" -Title "compose-rules detekt"
    )
}

function Invoke-GoogleAndroidSecurityCommand {
    param([Parameter(Mandatory)]$Context)

    $projectText = Get-ProjectText -Context $Context
    if ($projectText -notmatch "com\.android\.security\.lint:lint") {
        return New-ConfigurationResult -Context $Context -Name "google android security lints" -ReportName "google-android-security.txt" -Message "google/android-security-lints lintChecks -riippuvuutta ei ole konfiguroitu." -Instructions @(
            "Lisaa version catalogiin: android-security-lints = { module = `"com.android.security.lint:lint`", version = `"1.0.4`" }",
            "Lisaa app build.gradle.kts dependencies-osioon: lintChecks(libs.android.security.lints)",
            "Aja sen jalkeen ga tai ./gradlew $($Context.Config.LintTask)."
        )
    }

    return Invoke-GradleTaskReport -Context $Context -Task $Context.Config.LintTask -ReportName "google-android-security.txt" -Title "google android security lints" -LintFindingPolicy "GoogleSecurity"
}

function Test-SentryDsnConfigured {
    param([Parameter(Mandatory)]$Context)

    $envNames = @(
        "$($Context.Config.Name.ToUpperInvariant())_SENTRY_DSN",
        "SENTRY_DSN"
    )
    foreach ($envName in $envNames) {
        if (-not [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($envName, "Process")) -or
            -not [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($envName, "User"))) {
            return $true
        }
    }

    $debugCredentialsPath = Join-Path $Context.Root "debug.credentials.properties"
    if (-not (Test-Path -LiteralPath $debugCredentialsPath)) {
        return $false
    }

    $properties = @{}
    foreach ($line in Get-Content -LiteralPath $debugCredentialsPath -Encoding utf8) {
        $trimmed = $line.Trim()
        if ([string]::IsNullOrWhiteSpace($trimmed) -or $trimmed.StartsWith("#")) {
            continue
        }
        $separator = $trimmed.IndexOf("=")
        if ($separator -lt 1) {
            continue
        }
        $properties[$trimmed.Substring(0, $separator).Trim()] = $trimmed.Substring($separator + 1).Trim()
    }

    return -not [string]::IsNullOrWhiteSpace($properties["sentry.dsn"])
}

function Invoke-SentryClasspathCheck {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string]$Configuration,
        [Parameter(Mandatory)][string]$ReportPath
    )

    $gradle = Get-GradleExecutable -Context $Context
    Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value "== $Configuration =="
    Push-Location -LiteralPath $Context.Root
    try {
        $output = & $gradle "--no-daemon" "--no-configuration-cache" $Context.Config.DependencyInsightTask "--configuration" $Configuration "--dependency" "io.sentry" "--console=plain" 2>&1
        $code = if ($null -ne $global:LASTEXITCODE) { [int]$global:LASTEXITCODE } else { 0 }
        $output | Tee-Object -FilePath $ReportPath -Append | Out-Host
        $containsSentry = (($output | Out-String) -match "io[.]sentry")
        return [pscustomobject]@{
            ExitCode = $code
            ContainsSentry = $containsSentry
            ContainsForbiddenSentry = (($output | Out-String) -match "sentry-android-replay|sentry-android-ndk|sentry-native-ndk")
        }
    }
    catch {
        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value $_.Exception.Message
        return [pscustomobject]@{
            ExitCode = 1
            ContainsSentry = $false
            ContainsForbiddenSentry = $false
        }
    }
    finally {
        Pop-Location
    }
}

function Invoke-SentryCommand {
    param([Parameter(Mandatory)]$Context)

    $reportPath = Join-Path $Context.ReportsDir "sentry.txt"
    Ensure-ReportsDir -Context $Context
    Write-ReportHeader -Path $reportPath -Title "sentry" -Context $Context -CommandText "gradlew $($Context.Config.DependencyInsightTask) --dependency io.sentry debugRuntimeClasspath/releaseRuntimeClasspath"

    $projectText = Get-ProjectText -Context $Context
    $hasSentryDependency = $projectText -match "io[.]sentry" -or $projectText -match "sentry[.-]android[.-]core"
    if (-not $hasSentryDependency) {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            "Sentry-debugriippuvuutta ei ole konfiguroitu.",
            "Lisää debug-only riippuvuus io.sentry:sentry-android-core ja aja komento uudelleen.",
            ""
        )
        Write-Host "sentry: FAILED - debug-only Sentry ei ole konfiguroitu."
        return New-CheckResult -Name "sentry" -Report $reportPath -ExitCode 1
    }

    $debug = Invoke-SentryClasspathCheck -Context $Context -Configuration "debugRuntimeClasspath" -ReportPath $reportPath
    $release = Invoke-SentryClasspathCheck -Context $Context -Configuration "releaseRuntimeClasspath" -ReportPath $reportPath
    $dsnConfigured = Test-SentryDsnConfigured -Context $Context

    $exitCode = 0
    $summary = @("", "== sentry policy ==")
    if ($debug.ExitCode -ne 0) {
        $summary += "debugRuntimeClasspath: FAILED ($($debug.ExitCode))"
        $exitCode = $debug.ExitCode
    } elseif ($debug.ContainsSentry) {
        $summary += "debugRuntimeClasspath: OK - io.sentry löytyy debugistä"
        if ($debug.ContainsForbiddenSentry) {
            $summary += "debugRuntimeClasspath: FAILED - debugissä on Sentry replay/NDK -riippuvuus"
            $exitCode = 1
        } else {
            $summary += "debugRuntimeClasspath: OK - Sentry replay/NDK -riippuvuuksia ei ole"
        }
    } else {
        $summary += "debugRuntimeClasspath: FAILED - io.sentry puuttuu debugistä"
        $exitCode = 1
    }

    if ($release.ExitCode -ne 0) {
        $summary += "releaseRuntimeClasspath: FAILED ($($release.ExitCode))"
        if ($exitCode -eq 0) {
            $exitCode = $release.ExitCode
        }
    } elseif ($release.ContainsSentry) {
        $summary += "releaseRuntimeClasspath: FAILED - io.sentry löytyy releasesta"
        if ($exitCode -eq 0) {
            $exitCode = 1
        }
    } else {
        $summary += "releaseRuntimeClasspath: OK - io.sentry ei ole release-luokkapolussa"
    }

    if ($dsnConfigured) {
        $summary += "debug DSN: OK - paikallinen sentry.dsn, projektikohtainen *_SENTRY_DSN tai SENTRY_DSN löytyy"
    } else {
        $summary += "debug DSN: INFO - lisää debug.credentials.properties-tiedostoon rivi sentry.dsn=..., jos haluat lähettää debug-virheitä"
    }

    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value $summary
    $summary | ForEach-Object { Write-Host $_ }

    return New-CheckResult -Name "sentry" -Report $reportPath -ExitCode $exitCode
}

function Invoke-CodeQlCheckCommand {
    param([Parameter(Mandatory)]$Context)

    $reportPath = Join-Path $Context.ReportsDir "codeql.txt"
    $workflowPath = @(
        (Join-Path $Context.Root ".github\workflows\codeql.yml"),
        (Join-Path $Context.Root ".github\workflows\codeql.yaml")
    ) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    if ([string]::IsNullOrWhiteSpace($workflowPath)) {
        Ensure-ReportsDir -Context $Context
        Write-ReportHeader -Path $reportPath -Title "codeql-check" -Context $Context -CommandText "gh run list --workflow codeql.yml/codeql.yaml"
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "SKIPPED: .github/workflows/codeql.yml tai codeql.yaml puuttuu. Paikallista CodeQL CLI -ajoa ei ole konfiguroitu."
        return New-CheckResult -Name "codeql-check" -Report $reportPath -ExitCode 0 -SkipReason "CodeQL-workflow puuttuu."
    }
    $workflowName = Split-Path -Leaf $workflowPath

    $gh = Get-Command gh -ErrorAction SilentlyContinue
    if ($null -eq $gh) {
        return New-SkipResult -Context $Context -Name "codeql-check" -ReportName "codeql.txt" -Reason "GitHub CLI gh ei ole PATHissa." -InstallCommand "winget install GitHub.cli"
    }

    $git = Get-Command git -ErrorAction SilentlyContinue
    if ($null -eq $git) {
        return New-SkipResult -Context $Context -Name "codeql-check" -ReportName "codeql.txt" -Reason "git ei ole PATHissa." -InstallCommand "winget install Git.Git"
    }

    Push-Location -LiteralPath $Context.Root
    try {
        $headShaOutput = & $git.Source "rev-parse" "HEAD" 2>&1
        $gitCode = if ($null -ne $global:LASTEXITCODE) { [int]$global:LASTEXITCODE } else { 0 }
        $headSha = ($headShaOutput | Out-String).Trim()
        if ($gitCode -ne 0 -or [string]::IsNullOrWhiteSpace($headSha)) {
            throw "Nykyista Git commit-SHA:ta ei voitu ratkaista: $headSha"
        }

        $workingTreeStatus = @(& $git.Source "status" "--porcelain" 2>&1)
        $gitCode = if ($null -ne $global:LASTEXITCODE) { [int]$global:LASTEXITCODE } else { 0 }
        if ($gitCode -ne 0) {
            throw "Git-tyopuun tilaa ei voitu lukea."
        }
        $workingTreeDirty = $workingTreeStatus.Count -gt 0
    }
    catch {
        Ensure-ReportsDir -Context $Context
        Write-ReportHeader -Path $reportPath -Title "codeql-check" -Context $Context -CommandText "git rev-parse HEAD"
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "FAILED: $($_.Exception.Message)"
        return New-CheckResult -Name "codeql-check" -Report $reportPath -ExitCode 1
    }
    finally {
        Pop-Location
    }

    Ensure-ReportsDir -Context $Context
    $fields = "status,conclusion,displayTitle,workflowName,headBranch,headSha,event,databaseId,createdAt,url"
    $args = @("run", "list", "--workflow", $workflowName, "--commit", $headSha, "--limit", "1", "--json", $fields)
    Write-ReportHeader -Path $reportPath -Title "codeql-check" -Context $Context -CommandText (Join-CommandText -Executable $gh.Source -Arguments $args)

    Push-Location -LiteralPath $Context.Root
    try {
        $output = & $gh.Source @args 2>&1
        $code = if ($null -ne $global:LASTEXITCODE) { [int]$global:LASTEXITCODE } else { 0 }
    }
    catch {
        $output = @($_.Exception.Message)
        $code = 1
    }
    finally {
        Pop-Location
    }

    $outputText = ($output | Out-String).Trim()
    if ($code -ne 0) {
        if (-not [string]::IsNullOrWhiteSpace($outputText)) {
            Add-Content -LiteralPath $reportPath -Encoding utf8 -Value $outputText
            Write-Host $outputText
        }
        return New-CheckResult -Name "codeql-check" -Report $reportPath -ExitCode $code
    }

    try {
        $runs = if ([string]::IsNullOrWhiteSpace($outputText)) {
            @()
        } else {
            @($outputText | ConvertFrom-Json)
        }
    }
    catch {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            "FAILED: gh run list JSON -tulkinta epaonnistui: $($_.Exception.Message)"
            $outputText
        )
        Write-Host "codeql-check: FAILED - gh run list JSON -tulkinta epaonnistui."
        return New-CheckResult -Name "codeql-check" -Report $reportPath -ExitCode 1
    }

    if ($runs.Count -eq 0) {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "FAILED: CodeQL-workflowlle ei loytynyt GitHub Actions -ajoja."
        Write-Host "codeql-check: FAILED - CodeQL-workflowlle ei loytynyt ajoja."
        return New-CheckResult -Name "codeql-check" -Report $reportPath -ExitCode 1
    }

    $exitCode = 0
    foreach ($run in $runs) {
        $conclusion = if ([string]::IsNullOrWhiteSpace($run.conclusion)) { "-" } else { $run.conclusion }
        $line = "{0}`t{1}`t{2}`t{3}`t{4}`t{5}`t{6}`t{7}" -f $run.status, $conclusion, $run.displayTitle, $run.workflowName, $run.headBranch, $run.event, $run.databaseId, $run.createdAt
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value $line
        Write-Host $line
    }

    $latest = $runs[0]
    if ($latest.headSha -ne $headSha) {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "FAILED: CodeQL-ajon SHA ei vastaa paikallista HEAD-committia: $($latest.headSha) != $headSha"
        $exitCode = 1
    } elseif ($latest.status -ne "completed") {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "FAILED: uusin CodeQL-ajo ei ole valmis: $($latest.status)"
        $exitCode = 1
    } elseif ($latest.conclusion -ne "success") {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "FAILED: uusin CodeQL-ajo paattyi tilaan $($latest.conclusion): $($latest.url)"
        $exitCode = 1
    } else {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "OK: uusin CodeQL-ajo onnistui: $($latest.url)"
    }
    if ($workingTreeDirty) {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "FAILED: paikallinen tyopuu sisaltaa commitoimattomia muutoksia, joita CodeQL-ajo ei ole analysoinut."
        $exitCode = 1
    }

    return New-CheckResult -Name "codeql-check" -Report $reportPath -ExitCode $exitCode
}

function Invoke-DependabotCheckCommand {
    param(
        [Parameter(Mandatory)]$Context,
        [switch]$EnsureConfig
    )

    Ensure-ReportsDir -Context $Context
    $reportPath = Join-Path $Context.ReportsDir "dependabot.txt"
    $configPath = Join-Path $Context.Root ".github\dependabot.yml"
    Write-ReportHeader -Path $reportPath -Title "dependabot-check" -Context $Context -CommandText "dependabot config + gh api alerts"
    $exitCode = 0

    if (-not (Test-Path -LiteralPath $configPath)) {
        if ($EnsureConfig) {
            $githubDir = Join-Path $Context.Root ".github"
            New-Item -ItemType Directory -Force -Path $githubDir | Out-Null
            Set-Content -LiteralPath $configPath -Encoding utf8 -Value @(
                "version: 2"
                "updates:"
                "  - package-ecosystem: `"gradle`""
                "    directory: `"/`""
                "    schedule:"
                "      interval: `"weekly`""
                "  - package-ecosystem: `"github-actions`""
                "    directory: `"/`""
                "    schedule:"
                "      interval: `"weekly`""
            )
            Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "Dependabot-konfig lisattiin: $configPath"
        } else {
            Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "Dependabot-konfig puuttuu. Lisaa se komennolla: db -EnsureConfig"
            $exitCode = 1
        }
    } else {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "Dependabot-konfig loytyi: $configPath"
    }

    $gh = Get-Command gh -ErrorAction SilentlyContinue
    if ($null -eq $gh) {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "SKIPPED: GitHub CLI gh ei ole PATHissa. Install: winget install GitHub.cli"
        if ($exitCode -ne 0) {
            return New-CheckResult -Name "dependabot-check" -Report $reportPath -ExitCode $exitCode
        }
        return New-CheckResult -Name "dependabot-check" -Report $reportPath -ExitCode 0 -SkipReason "gh puuttuu."
    }

    Push-Location -LiteralPath $Context.Root
    try {
        $repo = (& $gh.Source "repo" "view" "--json" "nameWithOwner" "-q" ".nameWithOwner" 2>$null)
        if ([string]::IsNullOrWhiteSpace($repo)) {
            Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "SKIPPED: GitHub-repoa ei voitu paatella."
            if ($exitCode -ne 0) {
                return New-CheckResult -Name "dependabot-check" -Report $reportPath -ExitCode $exitCode
            }
            return New-CheckResult -Name "dependabot-check" -Report $reportPath -ExitCode 0 -SkipReason "GitHub-repo puuttuu."
        }

        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "Repo: $repo"
        $alertOutput = & $gh.Source "api" "--paginate" "--slurp" "repos/$repo/dependabot/alerts?state=open&per_page=100" 2>&1
        $code = if ($null -ne $global:LASTEXITCODE) { [int]$global:LASTEXITCODE } else { 0 }
        $alertText = ($alertOutput | Out-String).Trim()
        if ($code -ne 0) {
            if (-not [string]::IsNullOrWhiteSpace($alertText)) {
                Add-Content -LiteralPath $reportPath -Encoding utf8 -Value $alertText
            }
            $exitCode = $code
        } else {
            try {
                $openAlerts = @()
                if (-not [string]::IsNullOrWhiteSpace($alertText)) {
                    $pages = @($alertText | ConvertFrom-Json)
                    foreach ($page in $pages) {
                        $openAlerts += @($page)
                    }
                }
                Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "Avoimet Dependabot-alertit: $($openAlerts.Count)"
                foreach ($alert in $openAlerts) {
                    $package = if ($alert.dependency.package.name) { $alert.dependency.package.name } else { "?" }
                    $ecosystem = if ($alert.dependency.package.ecosystem) { $alert.dependency.package.ecosystem } else { "?" }
                    $manifest = if ($alert.dependency.manifest_path) { $alert.dependency.manifest_path } else { "?" }
                    $severity = if ($alert.security_advisory.severity) { $alert.security_advisory.severity } else { "?" }
                    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value ("OPEN #{0}: {1}/{2} {3} {4} {5}" -f $alert.number, $ecosystem, $package, $severity, $manifest, $alert.html_url)
                }
                if ($openAlerts.Count -gt 0 -and $exitCode -eq 0) {
                    $exitCode = 1
                }
            }
            catch {
                Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "Dependabot-alerttien JSON-tulkinta epaonnistui: $($_.Exception.Message)"
                if (-not [string]::IsNullOrWhiteSpace($alertText)) {
                    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value $alertText
                }
                $exitCode = 1
            }
        }
    }
    catch {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value $_.Exception.Message
        $exitCode = 1
    }
    finally {
        Pop-Location
    }

    return New-CheckResult -Name "dependabot-check" -Report $reportPath -ExitCode $exitCode
}

function Invoke-SecurityCheckCommand {
    param(
        [Parameter(Mandatory)]$Context,
        [switch]$Full,
        [switch]$WithoutDeps,
        [switch]$InitVerification
    )

    $results = @()
    if (-not $WithoutDeps) {
        $results += Invoke-DependencyCheckCommand -Context $Context -InitVerification:$InitVerification
    }
    $results += Invoke-SecretScanCommand -Context $Context
    $results += Invoke-SemgrepScan -Context $Context -Name "semgrep kotlin light" -ConfigArgs @("p/kotlin") -ReportName "semgrep-kotlin.txt" -JsonReportName "semgrep-kotlin.json"
    if ($Full) {
        $results += Invoke-AndroidCheckCommand -Context $Context
    }
    return $results
}

function Get-CheckPlan {
    param(
        [Parameter(Mandatory)][string]$Command,
        [switch]$Full,
        [switch]$WithoutDeps,
        [switch]$InitVerification,
        [switch]$EnsureConfig,
        [switch]$AllowExternalAI,
        [AllowNull()][AllowEmptyString()][string]$Provider,
        [switch]$History,
        [AllowNull()][AllowEmptyString()][string]$CommitRange,
        $Context
    )

    switch ($Command) {
        "lint-check" {
            return @("lint-check", "  - ktlint: reports/ktlint.txt", "  - detekt: reports/detekt.txt", "  - android lint: reports/lint.txt")
        }
        "android-check" {
            return @("android-check", "  - project semgrep: reports/security-android-semgrep.txt", "  - mobsfscan: reports/mobsfscan.txt")
        }
        "dependency-check" {
            $verification = if ($InitVerification) { "gradle verification init" } else { "gradle dependency verification" }
            return @("dependency-check", "  - ${verification}: reports/dependency-verification.txt", "  - osv-scanner: reports/osv.txt (uses gradle/osv-scanner.toml when present)", "  - owasp dependency-check: reports/security-deps.txt")
        }
        "secret-scan" {
            $scopePlan = Get-SecretScanPlan -History:$History -CommitRange $CommitRange
            $lines = @(
                "secret-scan"
                "  - scope: $($scopePlan.scope)"
                "  - gitleaks: reports/gitleaks.txt"
                "  - trufflehog: reports/trufflehog.txt"
                "  - semgrep secrets: reports/semgrep-secrets.txt"
            )
            if ($scopePlan.history) {
                $lines += "  - commit range: $($scopePlan.commitRange)"
            }
            return $lines
        }
        "deep-sec" {
            $manifest = Get-DeepSecManifestPolicy -Context $Context
            $plan = Invoke-SafeDeepSecCheck `
                -ProjectRoot $Context.Root `
                -RunId "plan-only" `
                -Manifest $manifest `
                -AllowExternalAI:$AllowExternalAI `
                -Provider $Provider `
                -PlanOnly `
                -Executable (Get-Command pwsh.exe).Source `
                -ToolVersion "2.2.9"
            return @(
                "deep-sec"
                "  - AllowExternalAI: $($plan.allowExternalAI)"
                "  - Provider: $($plan.provider)"
                "  - source scopes: $($plan.sourceScopes -join ', ')"
                "  - file types: $($plan.fileTypes -join ', ')"
                "  - excludes: $($plan.excludes -join ', ')"
                "  - external connection: $($plan.externalConnection)"
                "  - cost warning: $($plan.costWarning)"
            )
        }
        "mobsf-scan" {
            return @("mobsf-scan", "  - mobsfscan --json --type android: reports/mobsfscan.txt")
        }
        "osv-scan" {
            return @("osv-scan", "  - osv-scanner scan source --recursive --experimental-exclude .worktrees --experimental-exclude .deepsec --experimental-exclude caches: reports/osv.txt", "  - uses gradle/osv-scanner.toml when present")
        }
        "codeql-check" {
            return @("codeql-check", "  - gh run list --workflow codeql.yml: reports/codeql.txt")
        }
        "dependabot-check" {
            $mode = if ($EnsureConfig) { "check and create config when missing" } else { "check config only" }
            return @("dependabot-check", "  - $mode", "  - gh api dependabot alerts: reports/dependabot.txt")
        }
        "pmd-check" {
            return @("pmd-check", "  - PMD CPD duplicate scan: reports/pmd-cpd.txt")
        }
        "compose-stability" {
            return @("compose-stability", "  - Gradle application-module stabilityCheck: reports/compose-stability.txt")
        }
        "compose-rules" {
            return @("compose-rules", "  - ktlint compose rules: reports/compose-rules-ktlint.txt", "  - detekt compose rules: reports/compose-rules-detekt.txt")
        }
        "google-android-security" {
            return @("google-android-security", "  - Android Lint with google/android-security-lints: reports/google-android-security.txt")
        }
        "sentry" {
            return @("sentry", "  - debugRuntimeClasspath must contain io.sentry: reports/sentry.txt", "  - debugRuntimeClasspath must not contain Sentry replay/NDK artifacts: reports/sentry.txt", "  - releaseRuntimeClasspath must not contain io.sentry: reports/sentry.txt", "  - debug DSN is read from debug.credentials.properties sentry.dsn, <PROJECT>_SENTRY_DSN, or SENTRY_DSN")
        }
        "security-check" {
            $lines = @("security-check")
            if (-not $WithoutDeps) {
                $lines += "  - dependency-check: dc"
            }
            $lines += "  - secret-scan: ss"
            $lines += "  - semgrep kotlin light: reports/semgrep-kotlin.txt"
            if ($Full) {
                $lines += "  - project semgrep"
                $lines += "  - mobsfscan"
            }
            return $lines
        }
    }
}

function Get-DeepSecManifestPolicy {
    param([Parameter(Mandatory)]$Context)

    return [pscustomobject][ordered]@{
        sourceScopes = @(
            $Context.Config.ApplicationModules |
                ForEach-Object { "$($_.RelativePath.Replace('\', '/'))/src/main" } |
                Sort-Object -Unique
        )
        fileTypes = @(".kt", ".kts", ".java", ".xml")
        excludes = @("**/build/**", "**/generated/**", "**/.gradle/**", "**/reports/**")
    }
}

function Write-CheckSummary {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string]$Command,
        [object[]]$Results = @(),
        [switch]$WriteSecuritySummary
    )

    $lines = @(
        "$Command summary"
        "Root: $($Context.Root)"
    )
    $exitCode = 0
    foreach ($result in $Results) {
        if ($null -eq $result) {
            continue
        }
        $status = if ($result.Skipped) {
            "SKIPPED"
        } elseif ($result.ExitCode -eq 0 -and $result.AdvisoryCount -gt 0) {
            "WARNINGS ($($result.AdvisoryCount))"
        } elseif ($result.ExitCode -eq 0) {
            "OK"
        } else {
            "FAILED ($($result.ExitCode))"
        }
        if ($result.Skipped -and $exitCode -eq 0) {
            $exitCode = 1
        } elseif ($result.ExitCode -ne 0 -and $exitCode -eq 0) {
            $exitCode = [int]$result.ExitCode
        }
        $lines += ("{0}: {1} -> {2}" -f $result.Name, $status, $result.Report)
    }

    Write-Host ""
    $lines | ForEach-Object { Write-Host $_ }

    if ($WriteSecuritySummary) {
        Ensure-ReportsDir -Context $Context
        Set-Content -LiteralPath (Join-Path $Context.ReportsDir "security-summary.txt") -Encoding utf8 -Value $lines
    }

    $global:AndroidProjectCheckLastExitCode = $exitCode
}

function Write-AndroidManifestPlan {
    param([Parameter(Mandatory)]$Plan)

    if ([string]$Plan.state -eq "ERROR") {
        Write-Output "State: ERROR"
        Write-Output "Reason: $($Plan.reasonCode)"
        Write-Output "Summary: $($Plan.summary)"
        return
    }

    Write-Output "Project: $($Plan.projectId)"
    Write-Output "Root: $($Plan.projectRoot)"
    Write-Output "Phase: $($Plan.phase)"
    Write-Output "Modules: $(@($Plan.modulePaths) -join ', ')"
    Write-Output "Included builds: $(@($Plan.includedBuilds) -join ', ')"
    Write-Output "Tasks:"
    foreach ($task in @($Plan.tasks)) {
        $projectPrefix = if ([string]$task.gradleProjectPath -eq ".") { "" } else { "-p $($task.gradleProjectPath) " }
        Write-Output "  $projectPrefix$($task.path) [$($task.availability)]"
    }
    $capabilities = @($Plan.capabilityDiscoveryRequired)
    Write-Output "Capability discovery: $(if ($capabilities.Count -eq 0) { 'not required' } else { $capabilities -join ', ' })"
    Write-Output "Tools: $(@($Plan.tools) -join ', ')"
    Write-Output "External connections: $(@($Plan.externalServices) -join ', ')"
    Write-Output "Reports: $(@($Plan.reportPaths) -join ', ')"
    Write-Output "Timeout: $($Plan.timeout)"
}

function Invoke-ManifestBackedAndroidCommand {
    param(
        [Parameter(Mandatory)][ValidateSet("build", "test")][string]$Phase,
        [Parameter(Mandatory)][string]$Root,
        [string]$ProjectId,
        [switch]$ResolveOnly,
        [switch]$PlanOnly,
        [switch]$ListOnly
    )

    $executionContext = New-AndroidCheckExecutionContext
    if ($ResolveOnly) {
        $project = Resolve-AndroidCheckProject -ProjectRoot $Root -ExpectedProjectId $ProjectId
        $global:AndroidProjectCheckLastExitCode = [int]$project.exitCode
        if ([string]$project.state -eq "ERROR") {
            Write-Output "ERROR/2: CONFIG_INVALID"
        } else {
            Write-Output $project.root
        }
        return
    }

    if ($PlanOnly -or $ListOnly) {
        $plan = Get-AndroidManifestPhasePlan `
            -ProjectRoot $Root `
            -Phase $Phase `
            -ExecutionContext $executionContext `
            -ExpectedProjectId $ProjectId
        $global:AndroidProjectCheckLastExitCode = [int]$plan.exitCode
        Write-AndroidManifestPlan -Plan $plan
        return
    }

    $result = Invoke-AndroidManifestPhase `
        -ProjectRoot $Root `
        -Phase $Phase `
        -ExecutionContext $executionContext `
        -ExpectedProjectId $ProjectId
    $global:AndroidProjectCheckLastExitCode = [int]$result.exitCode
    Write-Output $result
}

function Invoke-AndroidProjectCheck {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet("lint-check", "android-check", "dependency-check", "secret-scan", "deep-sec", "mobsf-scan", "osv-scan", "codeql-check", "dependabot-check", "pmd-check", "compose-stability", "compose-rules", "google-android-security", "security-check", "sentry", "build-check", "test-check")]
        [string]$Command,

        [string]$Root = (Get-Location).Path,
        [AllowNull()][AllowEmptyString()][string]$ProjectId,
        [switch]$ResolveOnly,
        [switch]$PlanOnly,
        [Alias("List")]
        [switch]$ListOnly,
        [switch]$Full,
        [switch]$WithoutDeps,
        [switch]$InitVerification,
        [switch]$EnsureConfig,
        [switch]$Scan,
        [switch]$Report,
        [switch]$ReportCustom,
        [switch]$Revalidate,
        [switch]$AllowExternalAI,
        [AllowNull()][AllowEmptyString()][string]$Provider,
        [switch]$History,
        [AllowNull()][AllowEmptyString()][string]$CommitRange
    )

    Initialize-AndroidCheckEnvironment
    $global:AndroidProjectCheckLastExitCode = 0

    if ($Command -in @("build-check", "test-check")) {
        Invoke-ManifestBackedAndroidCommand `
            -Phase $(if ($Command -eq "build-check") { "build" } else { "test" }) `
            -Root $Root `
            -ProjectId $ProjectId `
            -ResolveOnly:$ResolveOnly `
            -PlanOnly:$PlanOnly `
            -ListOnly:$ListOnly
        return
    }

    $context = New-AndroidCheckContext -Root $Root

    if ($ResolveOnly) {
        Write-Output $context.Root
        return
    }

    if ($PlanOnly -or $ListOnly) {
        Get-CheckPlan -Command $Command -Full:$Full -WithoutDeps:$WithoutDeps -InitVerification:$InitVerification `
            -EnsureConfig:$EnsureConfig -AllowExternalAI:$AllowExternalAI -Provider $Provider `
            -History:$History -CommitRange $CommitRange -Context $context |
            ForEach-Object { Write-Output $_ }
        return
    }

    $results = @()
    switch ($Command) {
        "lint-check" {
            $results += Invoke-LintCheckCommand -Context $context
        }
        "android-check" {
            $results += Invoke-AndroidCheckCommand -Context $context
        }
        "dependency-check" {
            $results += Invoke-DependencyCheckCommand -Context $context -InitVerification:$InitVerification
        }
        "secret-scan" {
            $results += Invoke-SecretScanCommand -Context $context -History:$History -CommitRange $CommitRange
        }
        "deep-sec" {
            $results += Invoke-DeepSecCommand -Context $context -AllowExternalAI:$AllowExternalAI -Provider $Provider
        }
        "mobsf-scan" {
            $results += Invoke-MobSfScanCommand -Context $context
        }
        "osv-scan" {
            $results += Invoke-OsvScanCommand -Context $context
        }
        "codeql-check" {
            $results += Invoke-CodeQlCheckCommand -Context $context
        }
        "dependabot-check" {
            $results += Invoke-DependabotCheckCommand -Context $context -EnsureConfig:$EnsureConfig
        }
        "pmd-check" {
            $results += Invoke-PmdCheckCommand -Context $context
        }
        "compose-stability" {
            $results += Invoke-ComposeStabilityCommand -Context $context
        }
        "compose-rules" {
            $results += Invoke-ComposeRulesCommand -Context $context
        }
        "google-android-security" {
            $results += Invoke-GoogleAndroidSecurityCommand -Context $context
        }
        "sentry" {
            $results += Invoke-SentryCommand -Context $context
        }
        "security-check" {
            $results += Invoke-SecurityCheckCommand -Context $context -Full:$Full -WithoutDeps:$WithoutDeps -InitVerification:$InitVerification
        }
    }

    Write-CheckSummary -Context $context -Command $Command -Results $results -WriteSecuritySummary:($Command -eq "security-check")
}

Export-ModuleMember -Function Invoke-AndroidProjectCheck
