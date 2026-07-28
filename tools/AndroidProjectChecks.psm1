$runtimeModulePath = Join-Path $PSScriptRoot 'CheckRuntime.psm1'
Import-Module $runtimeModulePath -Force -ErrorAction Stop

$script:LastManagedProcessResult = $null

$script:CommandNames = @{
    "lint-check"       = "lint-check"
    "build-check"      = "build-check"
    "test-check"       = "test-check"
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
}

function Initialize-AndroidCheckEnvironment {
    [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new()
    $global:OutputEncoding = [Console]::OutputEncoding
    $env:PYTHONUTF8 = "1"
    $env:PYTHONIOENCODING = "utf-8"
}

function Get-RelativePathText {
    param(
        [Parameter(Mandatory)][string]$BasePath,
        [Parameter(Mandatory)][string]$Path
    )

    $relativePathMethod = [IO.Path].GetMethod('GetRelativePath', [type[]]@([string], [string]))
    if ($null -ne $relativePathMethod) {
        return $relativePathMethod.Invoke($null, @($BasePath, $Path))
    }

    $baseFullPath = [IO.Path]::GetFullPath($BasePath).TrimEnd([char[]]"\/") + [IO.Path]::DirectorySeparatorChar
    $targetFullPath = [IO.Path]::GetFullPath($Path)
    $baseUri = [Uri]::new($baseFullPath)
    $targetUri = [Uri]::new($targetFullPath)
    $relativeUri = $baseUri.MakeRelativeUri($targetUri)
    return [Uri]::UnescapeDataString($relativeUri.ToString()).Replace('/', [IO.Path]::DirectorySeparatorChar)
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

function Get-LegacyAndroidProjectConfig {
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

function Get-SettingsModulePaths {
    param([Parameter(Mandatory)][string]$Root)

    $settingsPath = Get-GradleSettingsPath -Root $Root
    if ($null -eq $settingsPath) {
        throw "CONFIG_INVALID: Gradle settings file is missing."
    }
    $text = Get-Content -Raw -LiteralPath $settingsPath -Encoding utf8
    return @(
        [regex]::Matches($text, '["''](?<Path>:[A-Za-z0-9_.:-]+)["'']') |
            ForEach-Object { $_.Groups['Path'].Value } |
            Sort-Object -Unique
    )
}

function Get-ManifestModule {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)]$Module
    )

    $gradlePath = [string]$Module.path
    $relativePath = if (-not [string]::IsNullOrWhiteSpace([string]$Module.relativePath)) {
        [string]$Module.relativePath
    }
    else {
        $gradlePath.TrimStart(':').Replace(':', [IO.Path]::DirectorySeparatorChar)
    }
    $absolutePath = Join-Path $Root $relativePath
    $buildFile = @(
        (Join-Path $absolutePath 'build.gradle.kts'),
        (Join-Path $absolutePath 'build.gradle')
    ) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    if ($null -eq $buildFile) {
        throw "CONFIG_INVALID: module '$gradlePath' has no build.gradle(.kts) at '$relativePath'."
    }

    return [pscustomobject]@{
        RelativePath = $relativePath
        AbsolutePath = $absolutePath
        GradlePath = $gradlePath
        BuildFile = $buildFile
        Kind = [string]$Module.kind
        Required = if ($null -eq $Module.required) { $true } else { [bool]$Module.required }
        Variants = @($Module.variants)
        SourceSets = @($Module.sourceSets)
    }
}

function Assert-CheckExceptionsConfig {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$RelativePath
    )

    if ([string]::IsNullOrWhiteSpace($RelativePath)) {
        throw "CONFIG_INVALID: exceptionsFile is required."
    }
    $registryPath = Join-Path $Root $RelativePath
    if (-not (Test-Path -LiteralPath $registryPath -PathType Leaf)) {
        throw "CONFIG_INVALID: exception registry '$RelativePath' is missing."
    }
    try {
        $registry = Get-Content -Raw -LiteralPath $registryPath -Encoding utf8 | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "CONFIG_INVALID: exception registry '$RelativePath' is not valid JSON: $($_.Exception.Message)"
    }
    if ([int]$registry.schemaVersion -ne 1) {
        throw "CONFIG_INVALID: unsupported exception registry schemaVersion '$($registry.schemaVersion)'."
    }

    $ids = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($exception in @($registry.exceptions)) {
        foreach ($requiredProperty in @("id", "tool", "rule", "scope", "reason", "owner", "added", "expires", "tracking", "sourcePath", "selector")) {
            $property = $exception.PSObject.Properties[$requiredProperty]
            if ($null -eq $property -or [string]::IsNullOrWhiteSpace([string]$property.Value)) {
                throw "CONFIG_INVALID: exception '$($exception.id)' is missing '$requiredProperty'."
            }
        }
        if (-not $ids.Add([string]$exception.id)) {
            throw "CONFIG_INVALID: duplicate exception id '$($exception.id)'."
        }
        if ([string]$exception.status -eq "blocked") {
            throw "CONFIG_INVALID: exception '$($exception.id)' is blocked pending an explicit project decision."
        }

        $added = [datetime]::MinValue
        $expires = [datetime]::MinValue
        if (-not [datetime]::TryParseExact([string]$exception.added, "yyyy-MM-dd", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$added)) {
            throw "CONFIG_INVALID: exception '$($exception.id)' has invalid added date."
        }
        if (-not [datetime]::TryParseExact([string]$exception.expires, "yyyy-MM-dd", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$expires)) {
            throw "CONFIG_INVALID: exception '$($exception.id)' has invalid expiry date."
        }
        if ($expires.Date -lt (Get-Date).Date) {
            throw "CONFIG_INVALID: exception '$($exception.id)' expired on $($exception.expires)."
        }

        $scope = [string]$exception.scope
        if ($scope -in @("*", "**", ".*", ".+") -or $scope.EndsWith("/") -or $scope.EndsWith("\")) {
            throw "CONFIG_INVALID: exception '$($exception.id)' has an overly broad scope '$scope'."
        }

        $sourcePath = Join-Path $Root ([string]$exception.sourcePath)
        if (-not (Test-Path -LiteralPath $sourcePath -PathType Leaf)) {
            throw "CONFIG_INVALID: exception '$($exception.id)' source '$($exception.sourcePath)' is missing."
        }
        $sourceText = Get-Content -Raw -LiteralPath $sourcePath -Encoding utf8
        if (-not $sourceText.Contains([string]$exception.selector)) {
            throw "CONFIG_INVALID: exception '$($exception.id)' selector is stale in '$($exception.sourcePath)'."
        }
        if ([string]$exception.selector -match '@\.\*') {
            throw "CONFIG_INVALID: exception '$($exception.id)' selects an unbounded package version."
        }
    }

    return [pscustomobject]@{
        Path = $registryPath
        Count = @($registry.exceptions).Count
    }
}

function Get-AndroidProjectConfig {
    param([Parameter(Mandatory)][string]$Root)

    $manifestPath = Join-Path $Root 'config\android-check.json'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        if ($env:ANDROID_CHECK_ALLOW_LEGACY_CONFIG -eq '1') {
            return Get-LegacyAndroidProjectConfig -Root $Root
        }
        throw "CONFIG_INVALID: config\android-check.json is required for Android checks."
    }

    try {
        $manifest = Get-Content -Raw -LiteralPath $manifestPath -Encoding utf8 | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "CONFIG_INVALID: android-check.json is not valid JSON: $($_.Exception.Message)"
    }
    if ([int]$manifest.schemaVersion -ne 1) {
        throw "CONFIG_INVALID: unsupported android-check.json schemaVersion '$($manifest.schemaVersion)'."
    }
    if ([string]::IsNullOrWhiteSpace([string]$manifest.projectId)) {
        throw "CONFIG_INVALID: projectId is required."
    }
    $exceptions = Assert-CheckExceptionsConfig -Root $Root -RelativePath ([string]$manifest.exceptionsFile)

    $settingsModules = @(Get-SettingsModulePaths -Root $Root)
    $manifestModules = @($manifest.modules | ForEach-Object { [string]$_.path } | Sort-Object -Unique)
    $missingModules = @($settingsModules | Where-Object { $_ -notin $manifestModules })
    $extraModules = @($manifestModules | Where-Object { $_ -notin $settingsModules })
    if ($missingModules.Count -gt 0 -or $extraModules.Count -gt 0) {
        throw "SCOPE_DRIFT: settings-only=[$($missingModules -join ', ')], manifest-only=[$($extraModules -join ', ')]."
    }

    $modules = @($manifest.modules | ForEach-Object { Get-ManifestModule -Root $Root -Module $_ })
    $applicationModules = @($modules | Where-Object { $_.Kind -eq 'android-application' })
    if ($applicationModules.Count -ne 1) {
        throw "CONFIG_INVALID: exactly one android-application module is required; found $($applicationModules.Count)."
    }
    $primaryModule = $applicationModules[0]
    $checks = $manifest.checks
    $dependencyConfigurations = @($checks.dependencyConfigurations)
    if ($dependencyConfigurations.Count -eq 0) {
        $dependencyConfigurations = @('debugRuntimeClasspath', 'releaseRuntimeClasspath')
    }

    return [pscustomobject]@{
        Name = [string]$manifest.projectId
        ManifestPath = $manifestPath
        ExceptionRegistryPath = $exceptions.Path
        ExceptionCount = $exceptions.Count
        SemgrepConfig = [string]$checks.semgrepConfig
        DeepSecProjectId = [string]$manifest.projectId
        Modules = $modules
        ApplicationModules = $applicationModules
        PrimaryModule = $primaryModule
        GradleDependencyConfigurations = $dependencyConfigurations
        BuildTasks = @($manifest.buildTasks)
        TestTasks = @($manifest.testTasks)
        IncludedBuilds = @($manifest.includedBuilds)
        KtlintTasks = @($checks.ktlintTasks)
        DetektTasks = @($checks.detektTasks)
        LintTasks = @($checks.lintTasks)
        StabilityCheckTasks = @($checks.stabilityTasks)
        KtlintTask = [string]@($checks.ktlintTasks)[0]
        DetektTask = [string]@($checks.detektTasks)[0]
        LintTask = [string]@($checks.lintTasks)[0]
        DependencyInsightTask = "$($primaryModule.GradlePath):dependencyInsight"
        DependenciesTask = "$($primaryModule.GradlePath):dependencies"
        DependencyCheckTask = "$($primaryModule.GradlePath):dependencyCheckAnalyze"
        StabilityCheckTask = [string]@($checks.stabilityTasks)[0]
    }
}

function New-AndroidCheckContext {
    param([Parameter(Mandatory)][string]$Root)

    $projectRoot = Resolve-AndroidProjectRoot -Start $Root
    $config = Get-AndroidProjectConfig -Root $projectRoot

    return [pscustomobject]@{
        Root = $projectRoot
        ReportsRoot = Join-Path $projectRoot "reports"
        ReportsDir = Join-Path $projectRoot "reports"
        RunId = ""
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
        "Scope root: ."
        "Run ID: $($Context.RunId)"
        "Command: $CommandText"
        "Started: $([DateTimeOffset]::Now.ToString('o'))"
        ""
    )
}

function New-CheckResult {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Report,
        [Parameter(Mandatory)][int]$ExitCode,
        [string]$SkipReason = "",
        [int]$AdvisoryCount = 0,
        [ValidateSet("CLEAN", "FINDINGS", "ERROR", "NOT_APPLICABLE", "UNKNOWN")]
        [string]$State,
        [string]$ReasonCode = "",
        [bool]$Required = $true
    )

    if ([string]::IsNullOrWhiteSpace($State)) {
        $State = if (-not [string]::IsNullOrWhiteSpace($SkipReason)) {
            "NOT_APPLICABLE"
        }
        elseif ($ExitCode -eq 0) {
            "CLEAN"
        }
        elseif ($ExitCode -eq 1) {
            "FINDINGS"
        }
        else {
            "ERROR"
        }
    }
    if ([string]::IsNullOrWhiteSpace($ReasonCode)) {
        $ReasonCode = switch ($State) {
            "CLEAN" { "CLEAN" }
            "FINDINGS" { "FINDINGS_PRESENT" }
            "ERROR" { "TOOL_ERROR" }
            "NOT_APPLICABLE" { if ([string]::IsNullOrWhiteSpace($SkipReason)) { "NOT_CONFIGURED" } else { $SkipReason } }
            "UNKNOWN" { "RESULT_UNKNOWN" }
        }
    }

    return New-SemanticCheckResult `
        -Name $Name `
        -State $State `
        -ReasonCode $ReasonCode `
        -Report $Report `
        -Required $Required `
        -AdvisoryCount $AdvisoryCount `
        -NativeExitCode $ExitCode
}

function New-SkipResult {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$ReportName,
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][string]$InstallCommand,
        [switch]$NotApplicable
    )

    Ensure-ReportsDir -Context $Context
    $reportPath = Join-Path $Context.ReportsDir $ReportName
    $state = if ($NotApplicable) { "NOT_APPLICABLE" } else { "ERROR" }
    $reasonCode = if ($NotApplicable) { "NOT_CONFIGURED" } else { "TOOL_MISSING" }
    Write-ReportHeader -Path $reportPath -Title $Name -Context $Context -CommandText $state
    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
        "${state}: $Reason"
        "Install: $InstallCommand"
    )
    Write-Host "${Name}: $state - $Reason"

    return New-CheckResult -Name $Name -Report $reportPath -ExitCode $(if ($NotApplicable) { 3 } else { 2 }) -SkipReason $(if ($NotApplicable) { $Reason } else { "" }) -State $state -ReasonCode $reasonCode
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
        [hashtable]$Environment = @{},
        [ValidateRange(1, 86400)][int]$TimeoutSeconds = 900
    )

    Ensure-ReportsDir -Context $Context
    Write-ReportHeader -Path $ReportPath -Title $Title -Context $Context -CommandText (Join-CommandText -Executable $Executable -Arguments $Arguments)

    try {
        $processResult = Invoke-ManagedProcess `
            -Executable $Executable `
            -Arguments $Arguments `
            -WorkingDirectory $WorkingDirectory `
            -Environment (Get-NativeProcessEnvironment -Environment $Environment) `
            -TimeoutSeconds $TimeoutSeconds
        $script:LastManagedProcessResult = $processResult
        if (-not [string]::IsNullOrWhiteSpace($processResult.StandardOutput)) {
            Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value $processResult.StandardOutput
            Write-Host $processResult.StandardOutput
        }
        if (-not [string]::IsNullOrWhiteSpace($processResult.StandardError)) {
            Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value $processResult.StandardError
            Write-Host $processResult.StandardError
        }
        if ($processResult.TimedOut) {
            Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value "ERROR: TIMEOUT after $TimeoutSeconds seconds."
        }
        $code = [int]$processResult.ExitCode
    }
    catch {
        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value $_.Exception.Message
        $code = 2
    }

    return $code
}

function Invoke-GradleTaskReport {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string[]]$Task,
        [Parameter(Mandatory)][string]$ReportName,
        [Parameter(Mandatory)][string]$Title,
        [string[]]$ExtraArguments = @(),
        [hashtable]$Environment = @{},
        [ValidateSet("None", "HighRisk", "GoogleSecurity")][string]$LintFindingPolicy = "None"
    )

    $gradle = Get-GradleExecutable -Context $Context
    $reportPath = Join-Path $Context.ReportsDir $ReportName
    $args = @("--no-daemon") + @($Task) + @("--console=plain") + $ExtraArguments
    $lintRunStartedAt = $null
    if ($LintFindingPolicy -ne "None") {
        Clear-AndroidLintTextReports -Context $Context
        $lintRunStartedAt = [DateTime]::UtcNow
    }
    $code = Invoke-NativeReport -Executable $gradle -Arguments $args -WorkingDirectory $Context.Root -ReportPath $reportPath -Title $Title -Context $Context -Environment $Environment
    $advisoryCount = 0
    $state = if ($code -eq 0) { "CLEAN" } else { "ERROR" }
    $reasonCode = if ($code -eq 0) {
        "CLEAN"
    }
    elseif ($null -ne $script:LastManagedProcessResult -and $script:LastManagedProcessResult.TimedOut) {
        "TIMEOUT"
    }
    else {
        "TOOL_ERROR"
    }
    if ($LintFindingPolicy -ne "None") {
        $lintReportPaths = @(Find-AndroidLintTextReports -Context $Context -StartedAfter $lintRunStartedAt.AddSeconds(-2))
        $lintFindings = @()
        $lintReportValid = $lintReportPaths.Count -gt 0
        foreach ($lintReportPath in $lintReportPaths) {
            if (-not (Test-AndroidLintTextReport -ReportPath $lintReportPath)) {
                $lintReportValid = $false
                continue
            }
            $lintFindings += @(Read-AndroidLintFindings -ReportPath $lintReportPath)
        }
        $expectedLintReports = if ($Context.Config.PSObject.Properties.Name -contains 'LintTasks') {
            [Math]::Max(1, @($Context.Config.LintTasks).Count)
        }
        else {
            1
        }
        if ($lintReportPaths.Count -lt $expectedLintReports) {
            $lintReportValid = $false
        }

        $blockingFindings = @(Get-AndroidLintBlockingFindings -Findings $lintFindings -Policy $LintFindingPolicy)
        Add-AndroidLintReportDetails -Context $Context -ReportPath $reportPath -LintReportPaths $lintReportPaths -Findings $lintFindings -BlockingFindings $blockingFindings -Policy $LintFindingPolicy
        $advisoryCount = [Math]::Max(0, $lintFindings.Count - $blockingFindings.Count)
        if ($code -eq 0 -and -not $lintReportValid) {
            $code = 2
            $state = "ERROR"
            $reasonCode = if ($lintReportPaths.Count -eq 0) { "REPORT_MISSING" } else { "REPORT_INVALID" }
        }
        elseif ($blockingFindings.Count -gt 0 -and $code -eq 0) {
            $code = 1
            $state = "FINDINGS"
            $reasonCode = "FINDINGS_PRESENT"
        }
    }

    return New-CheckResult -Name $Title -Report $reportPath -ExitCode $code -AdvisoryCount $advisoryCount -State $state -ReasonCode $reasonCode
}

function Get-AndroidLintTextReportCandidates {
    param([Parameter(Mandatory)]$Context)

    $candidates = @()
    $modules = if ($Context.Config.PSObject.Properties.Name -contains 'Modules') {
        @($Context.Config.Modules | Where-Object { $_.Kind -in @('android-application', 'android-library') })
    }
    else {
        @($Context.Config.ApplicationModules)
    }
    foreach ($module in $modules) {
        foreach ($searchRoot in @(
            (Join-Path $module.AbsolutePath "build\reports"),
            (Join-Path $module.AbsolutePath "build\intermediates\lint_intermediate_text_report")
        )) {
            if (Test-Path -LiteralPath $searchRoot -PathType Container) {
                $candidates += Get-ChildItem -LiteralPath $searchRoot -Recurse -File -Filter "lint-results-*.txt" -ErrorAction SilentlyContinue
            }
        }
    }
    return @($candidates | Sort-Object FullName -Unique)
}

function Clear-AndroidLintTextReports {
    param([Parameter(Mandatory)]$Context)

    foreach ($candidate in Get-AndroidLintTextReportCandidates -Context $Context) {
        $relative = Get-RelativePathText -BasePath $Context.Root -Path $candidate.FullName
        if ($relative -notmatch '(^|[\\/])build[\\/]') {
            throw "REPORT_PATH_INVALID: refusing to remove non-build lint report '$relative'."
        }
        Remove-Item -LiteralPath $candidate.FullName -Force
    }
}

function Find-AndroidLintTextReports {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][DateTime]$StartedAfter
    )

    foreach ($attempt in 1..5) {
        $candidates = @(
            Get-AndroidLintTextReportCandidates -Context $Context |
                Where-Object { $_.LastWriteTimeUtc -ge $StartedAfter }
        )

        if ($candidates.Count -gt 0) {
            return @($candidates | Sort-Object FullName | Select-Object -ExpandProperty FullName)
        }

        if ($attempt -lt 5) {
            Start-Sleep -Milliseconds 100
        }
    }

    return @()
}

function Test-AndroidLintTextReport {
    param([Parameter(Mandatory)][string]$ReportPath)

    if (-not (Test-Path -LiteralPath $ReportPath -PathType Leaf)) {
        return $false
    }
    $text = Get-Content -Raw -LiteralPath $ReportPath -Encoding utf8
    if ([string]::IsNullOrWhiteSpace($text)) {
        return $false
    }
    return $text -match '(?m)\[(?<IssueId>[A-Za-z0-9_]+)\]' -or
        $text -match '(?im)\b\d+\s+errors?,\s+\d+\s+warnings?\b' -or
        $text -match '(?im)\bno issues found\b'
}

function Read-AndroidLintFindings {
    param([Parameter(Mandatory)][string]$ReportPath)

    $findings = @()
    foreach ($line in Get-Content -LiteralPath $ReportPath -Encoding utf8) {
        $matched = $line -match '^(?<Path>.+):(?<Line>\d+): (?<Severity>Warning|Error): (?<Message>.+) \[(?<IssueId>[^\]]+)\]$'
        if (-not $matched) {
            $matched = $line -match '^(?<Path>.+): (?<Severity>Warning|Error): (?<Message>.+) \[(?<IssueId>[^\]]+)\]$'
        }
        if ($matched) {
            $issueId = $Matches.IssueId
            if ($issueId -match '^([A-Za-z0-9_]+)') {
                $issueId = $Matches[1]
            }

            $findings += [pscustomobject]@{
                Path = $Matches.Path
                Line = if ($Matches.ContainsKey("Line")) { [int]$Matches.Line } else { 0 }
                Severity = $Matches.Severity
                Message = $Matches.Message
                IssueId = $issueId
            }
        }
    }

    return $findings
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

function Add-AndroidLintReportDetails {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string]$ReportPath,
        [string[]]$LintReportPaths = @(),
        [object[]]$Findings = @(),
        [object[]]$BlockingFindings = @(),
        [Parameter(Mandatory)][string]$Policy
    )

    Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value @("", "== Android lint text report ==")
    if ($LintReportPaths.Count -eq 0) {
        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value "ERROR: current-run Android lint text report was not found under declared application module build reports."
    } else {
        foreach ($lintReportPath in $LintReportPaths) {
            Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value "Source: $(Get-RelativePathText -BasePath $Context.Root -Path $lintReportPath)"
            Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value ""
            Get-Content -LiteralPath $lintReportPath -Encoding utf8 | Add-Content -LiteralPath $ReportPath -Encoding utf8
        }
    }

    Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value @("", "== Android lint policy ==")
    Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value "Policy: $Policy"
    Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value "Parsed findings: $($Findings.Count)"

    if ($BlockingFindings.Count -eq 0) {
        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value "Blocking findings: 0"
        return
    }

    Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value "Blocking findings: $($BlockingFindings.Count)"
    foreach ($finding in $BlockingFindings | Sort-Object IssueId, Path, Line) {
        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value ("{0}: {1}:{2} {3}" -f $finding.IssueId, $finding.Path, $finding.Line, $finding.Message)
    }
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
        [Parameter(Mandatory)][int]$ErrorCount
    )

    return [pscustomobject]@{
        Valid = $Valid
        FindingCount = $FindingCount
        ErrorCount = $ErrorCount
    }
}

function Convert-SemgrepJsonToText {
    param(
        [Parameter(Mandatory)][string]$JsonPath,
        [Parameter(Mandatory)][string]$TextPath,
        [Parameter(Mandatory)][string]$Title
    )

    if (-not (Test-Path -LiteralPath $JsonPath)) {
        Add-Content -LiteralPath $TextPath -Encoding utf8 -Value "JSON-raportti puuttuu: $JsonPath"
        return New-JsonScanSummary -Valid $false -FindingCount 0 -ErrorCount 1
    }

    try {
        $data = Get-Content -Raw -Encoding utf8 -LiteralPath $JsonPath | ConvertFrom-Json
        $results = @($data.results)
        $errors = @($data.errors)
        $lines = @("== $Title ==")
        if ($results.Count -eq 0) {
            $lines += "Ei loydoksia."
        } else {
            $lines += "Loydoksia: $($results.Count)"
            foreach ($item in $results) {
                $path = if ($item.path) { $item.path } else { "?" }
                $line = if ($item.start.line) { $item.start.line } else { "?" }
                $checkId = if ($item.check_id) { $item.check_id } else { "?" }
                $message = if ($item.extra.message) { $item.extra.message.Trim() } else { "" }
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
        $lines | ForEach-Object { Write-Host $_ }
        return New-JsonScanSummary -Valid $true -FindingCount $results.Count -ErrorCount $errors.Count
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
        [Parameter(Mandatory)][string]$JsonReportName
    )

    try {
        $semgrepExecutable = Resolve-LockedToolExecutable -Id 'semgrep'
    }
    catch {
        return New-SkipResult -Context $Context -Name $Name -ReportName $ReportName -Reason $_.Exception.Message -InstallCommand "tools\Install-AndroidCheckTools.ps1 -PlanOnly"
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

    $code = Invoke-NativeReport -Executable $semgrepExecutable -Arguments $args -WorkingDirectory $Context.Root -ReportPath $reportPath -Title $Name -Context $Context
    $semgrepSummary = Convert-SemgrepJsonToText -JsonPath $jsonPath -TextPath $reportPath -Title $Name
    if (-not $semgrepSummary.Valid) {
        return New-CheckResult -Name $Name -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "REPORT_INVALID"
    }
    if ($semgrepSummary.ErrorCount -gt 0) {
        return New-CheckResult -Name $Name -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "TOOL_ERROR"
    }
    if ($semgrepSummary.FindingCount -gt 0) {
        return New-CheckResult -Name $Name -Report $reportPath -ExitCode 1 -State "FINDINGS" -ReasonCode "FINDINGS_PRESENT"
    }
    if ($code -ne 0) {
        return New-CheckResult -Name $Name -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "TOOL_ERROR"
    }
    return New-CheckResult -Name $Name -Report $reportPath -ExitCode 0 -State "CLEAN" -ReasonCode "CLEAN"
}

function Invoke-ProjectSemgrep {
    param([Parameter(Mandatory)]$Context)

    $configPath = Join-Path $Context.Root $Context.Config.SemgrepConfig
    if (-not (Test-Path -LiteralPath $configPath)) {
        $reportPath = Join-Path $Context.ReportsDir "security-android-semgrep.txt"
        Ensure-ReportsDir -Context $Context
        Write-ReportHeader -Path $reportPath -Title "project semgrep" -Context $Context -CommandText "semgrep scan --config $($Context.Config.SemgrepConfig)"
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "Projektikohtainen Semgrep-konfig puuttuu: $configPath"
        return New-CheckResult -Name "project semgrep" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "CONFIG_INVALID"
    }

    return Invoke-SemgrepScan -Context $Context -Name "project semgrep" -ConfigArgs @($configPath) -ReportName "security-android-semgrep.txt" -JsonReportName "security-android-semgrep.json"
}

function Invoke-LintCheckCommand {
    param([Parameter(Mandatory)]$Context)

    $ktlintTasks = if ($Context.Config.PSObject.Properties.Name -contains 'KtlintTasks') { @($Context.Config.KtlintTasks) } else { @($Context.Config.KtlintTask) }
    $detektTasks = if ($Context.Config.PSObject.Properties.Name -contains 'DetektTasks') { @($Context.Config.DetektTasks) } else { @($Context.Config.DetektTask) }
    $lintTasks = if ($Context.Config.PSObject.Properties.Name -contains 'LintTasks') { @($Context.Config.LintTasks) } else { @($Context.Config.LintTask) }
    $results = @()
    if ($ktlintTasks.Count -gt 0) {
        $results += Invoke-GradleTaskReport -Context $Context -Task $ktlintTasks -ReportName "ktlint.txt" -Title "ktlint"
    }
    else {
        $results += New-SkipResult -Context $Context -Name "ktlint" -ReportName "ktlint.txt" -Reason "ktlint tasks are not configured for this project." -InstallCommand "Configure checks.ktlintTasks in config/android-check.json." -NotApplicable
    }
    if ($detektTasks.Count -gt 0) {
        $results += Invoke-GradleTaskReport -Context $Context -Task $detektTasks -ReportName "detekt.txt" -Title "detekt"
    }
    else {
        $results += New-SkipResult -Context $Context -Name "detekt" -ReportName "detekt.txt" -Reason "detekt tasks are not configured for this project." -InstallCommand "Configure checks.detektTasks in config/android-check.json." -NotApplicable
    }
    if ($lintTasks.Count -eq 0) {
        $results += New-CheckResult -Name "android lint" -Report "" -ExitCode 2 -State "ERROR" -ReasonCode "CONFIG_INVALID"
    }
    else {
        $results += Invoke-GradleTaskReport -Context $Context -Task $lintTasks -ReportName "lint.txt" -Title "android lint" -LintFindingPolicy "HighRisk"
    }
    return $results
}

function Invoke-ConfiguredGradleTaskGroup {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string[]]$Tasks,
        [Parameter(Mandatory)][ValidateSet('buildTasks', 'testTasks')][string]$IncludedBuildTaskProperty,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$ReportName
    )

    Ensure-ReportsDir -Context $Context
    $reportPath = Join-Path $Context.ReportsDir $ReportName
    Write-ReportHeader -Path $reportPath -Title $Name -Context $Context -CommandText "manifest task group"
    if ($Tasks.Count -eq 0) {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "ERROR: CONFIG_INVALID: no $IncludedBuildTaskProperty were declared."
        return New-CheckResult -Name $Name -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "CONFIG_INVALID"
    }

    $failed = $false
    $gradle = Get-GradleExecutable -Context $Context
    $mainArgs = @("--no-daemon") + @($Tasks) + @("--console=plain")
    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "== Main build =="
    try {
        $mainResult = Invoke-ManagedProcess -Executable $gradle -Arguments $mainArgs -WorkingDirectory $Context.Root -Environment (Get-NativeProcessEnvironment) -TimeoutSeconds 1200
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @($mainResult.StandardOutput, $mainResult.StandardError)
        if ($mainResult.ExitCode -ne 0 -or $mainResult.TimedOut) {
            $failed = $true
        }
    }
    catch {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value $_.Exception.Message
        $failed = $true
    }

    foreach ($includedBuild in $Context.Config.IncludedBuilds) {
        $includedTasks = @($includedBuild.$IncludedBuildTaskProperty)
        if ($includedTasks.Count -eq 0) {
            continue
        }
        $includedRoot = Join-Path $Context.Root ([string]$includedBuild.path)
        $includedGradle = if (Test-Path -LiteralPath (Join-Path $includedRoot 'gradlew.bat')) {
            Join-Path $includedRoot 'gradlew.bat'
        }
        else {
            $gradle
        }
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "== Included build: $($includedBuild.path) =="
        try {
            $includedResult = Invoke-ManagedProcess `
                -Executable $includedGradle `
                -Arguments (@("--no-daemon") + $includedTasks + @("--console=plain")) `
                -WorkingDirectory $includedRoot `
                -Environment (Get-NativeProcessEnvironment) `
                -TimeoutSeconds 1200
            Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @($includedResult.StandardOutput, $includedResult.StandardError)
            if ($includedResult.ExitCode -ne 0 -or $includedResult.TimedOut) {
                $failed = $true
            }
        }
        catch {
            Add-Content -LiteralPath $reportPath -Encoding utf8 -Value $_.Exception.Message
            $failed = $true
        }
    }

    if ($failed) {
        return New-CheckResult -Name $Name -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "TOOL_ERROR"
    }
    return New-CheckResult -Name $Name -Report $reportPath -ExitCode 0 -State "CLEAN" -ReasonCode "CLEAN"
}

function Invoke-BuildCheckCommand {
    param([Parameter(Mandatory)]$Context)

    return Invoke-ConfiguredGradleTaskGroup -Context $Context -Tasks $Context.Config.BuildTasks -IncludedBuildTaskProperty buildTasks -Name "build-check" -ReportName "build.txt"
}

function Invoke-TestCheckCommand {
    param([Parameter(Mandatory)]$Context)

    return Invoke-ConfiguredGradleTaskGroup -Context $Context -Tasks $Context.Config.TestTasks -IncludedBuildTaskProperty testTasks -Name "test-check" -ReportName "test.txt"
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
        return New-SkipResult -Context $Context -Name "gradle dependency verification" -ReportName "dependency-verification.txt" -Reason "gradle/verification-metadata.xml puuttuu." -InstallCommand "Luo metatiedot harkitusti komennolla: dc -InitVerification"
    }

    $exitCode = 0
    Ensure-ReportsDir -Context $Context
    Write-ReportHeader -Path $reportPath -Title "gradle dependency verification" -Context $Context -CommandText "gradlew $($Context.Config.DependenciesTask)"
    foreach ($configuration in $Context.Config.GradleDependencyConfigurations) {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "== $configuration =="
        try {
            $processResult = Invoke-ManagedProcess `
                -Executable $gradle `
                -Arguments @("--no-daemon", $Context.Config.DependenciesTask, "--configuration", $configuration, "--console=plain") `
                -WorkingDirectory $Context.Root `
                -Environment (Get-NativeProcessEnvironment) `
                -TimeoutSeconds 1200
            if (-not [string]::IsNullOrWhiteSpace($processResult.StandardOutput)) {
                Add-Content -LiteralPath $reportPath -Encoding utf8 -Value $processResult.StandardOutput
                Write-Host $processResult.StandardOutput
            }
            if (-not [string]::IsNullOrWhiteSpace($processResult.StandardError)) {
                Add-Content -LiteralPath $reportPath -Encoding utf8 -Value $processResult.StandardError
                Write-Host $processResult.StandardError
            }
            $code = [int]$processResult.ExitCode
            if ($code -ne 0 -and $exitCode -eq 0) {
                $exitCode = 2
            }
        }
        catch {
            Add-Content -LiteralPath $reportPath -Encoding utf8 -Value $_.Exception.Message
            if ($exitCode -eq 0) {
                $exitCode = 2
            }
        }
    }

    return New-CheckResult -Name "gradle dependency verification" -Report $reportPath -ExitCode $exitCode -State $(if ($exitCode -eq 0) { "CLEAN" } else { "ERROR" }) -ReasonCode $(if ($exitCode -eq 0) { "CLEAN" } else { "TOOL_ERROR" })
}

function Get-LockedToolDefinition {
    param([Parameter(Mandatory)][string]$Id)

    $lockPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'config\tools.lock.json'
    if (-not (Test-Path -LiteralPath $lockPath -PathType Leaf)) {
        throw "TOOL_LOCK_MISSING: '$lockPath'."
    }
    try {
        $lock = Get-Content -Raw -LiteralPath $lockPath -Encoding utf8 | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "TOOL_LOCK_INVALID: $($_.Exception.Message)"
    }
    if ([int]$lock.schemaVersion -ne 1) {
        throw "TOOL_LOCK_INVALID: unsupported schemaVersion '$($lock.schemaVersion)'."
    }
    $definition = @($lock.tools | Where-Object { $_.id -eq $Id }) | Select-Object -First 1
    if ($null -eq $definition) {
        throw "TOOL_LOCK_INVALID: '$Id' is not declared."
    }
    return $definition
}

function Resolve-LockedToolExecutable {
    param([Parameter(Mandatory)][string]$Id)

    $definition = Get-LockedToolDefinition -Id $Id
    $candidates = [System.Collections.Generic.List[string]]::new()
    foreach ($commandName in @($definition.commands)) {
        $command = Get-Command $commandName -CommandType Application -ErrorAction SilentlyContinue
        if ($null -ne $command) {
            $candidates.Add($command.Source)
        }
    }
    $sharedRoot = Split-Path -Parent $PSScriptRoot
    $localExecutable = Join-Path (Join-Path (Join-Path $sharedRoot '.tools') "$Id\$($definition.version)") ([string]$definition.localExecutable)
    if (Test-Path -LiteralPath $localExecutable -PathType Leaf) {
        $candidates.Add($localExecutable)
    }

    foreach ($candidate in $candidates | Select-Object -Unique) {
        try {
            $versionResult = Invoke-ManagedProcess `
                -Executable $candidate `
                -Arguments @($definition.versionArguments) `
                -WorkingDirectory $sharedRoot `
                -TimeoutSeconds 30
            $versionText = "$($versionResult.StandardOutput)`n$($versionResult.StandardError)"
            if ($versionResult.ExitCode -eq 0 -and $versionText -match [regex]::Escape([string]$definition.version)) {
                return $candidate
            }
        }
        catch {
            continue
        }
    }

    if ($candidates.Count -gt 0) {
        throw "TOOL_VERSION_MISMATCH: '$Id' must be version $($definition.version). Run Install-AndroidCheckTools.ps1 -PlanOnly."
    }
    throw "TOOL_MISSING: '$Id' version $($definition.version) is not installed. Run Install-AndroidCheckTools.ps1 -PlanOnly."
}

function Resolve-OsvScannerExecutable {
    param([Parameter(Mandatory)]$Context)

    return Resolve-LockedToolExecutable -Id 'osv-scanner'
}

function Test-OsvFilteredPackageLine {
    param([Parameter(Mandatory)]$Line)

    return ([string]$Line) -match "^.+ ha(?:s|ve) been filtered out because:"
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

function Get-OsvIgnoredVulnConfigError {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $null
    }

    $blocks = [System.Collections.Generic.List[object]]::new()
    $currentBlock = $null
    foreach ($line in (Get-Content -LiteralPath $Path -Encoding utf8)) {
        $trimmed = $line.Trim()
        if ($trimmed -match '^\[\[IgnoredVulns\]\]') {
            if ($null -ne $currentBlock) {
                $blocks.Add(@($currentBlock))
            }
            $currentBlock = [System.Collections.Generic.List[string]]::new()
            continue
        }
        if ($trimmed -match '^\[\[') {
            if ($null -ne $currentBlock) {
                $blocks.Add(@($currentBlock))
                $currentBlock = $null
            }
            continue
        }
        if ($null -ne $currentBlock) {
            $currentBlock.Add($line)
        }
    }
    if ($null -ne $currentBlock) {
        $blocks.Add(@($currentBlock))
    }

    $ids = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($block in $blocks) {
        $values = @{}
        foreach ($line in $block) {
            $withoutComment = ($line -replace "\s+#.*$", "").Trim()
            if ($withoutComment -notmatch '^(id|reason|ignoreUntil)\s*=\s*(.+)$') {
                continue
            }
            $name = $Matches[1]
            $value = $Matches[2].Trim()
            if ($value.Length -ge 2 -and $value.StartsWith('"') -and $value.EndsWith('"')) {
                $value = $value.Substring(1, $value.Length - 2)
            }
            $values[$name] = $value
        }

        foreach ($requiredName in @("id", "reason", "ignoreUntil")) {
            if (-not $values.ContainsKey($requiredName) -or [string]::IsNullOrWhiteSpace([string]$values[$requiredName])) {
                $label = if ($values.ContainsKey("id")) { [string]$values["id"] } else { "<missing-id>" }
                return "OSV IgnoredVulns -poikkeus '$label' puuttuu pakollinen $requiredName-kenttä."
            }
        }
        if (-not $ids.Add([string]$values["id"])) {
            return "OSV IgnoredVulns -poikkeus '$($values["id"])' on määritelty useammin kuin kerran."
        }

        $ignoreUntil = [datetime]::MinValue
        if (-not [datetime]::TryParseExact([string]$values["ignoreUntil"], "yyyy-MM-dd", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$ignoreUntil)) {
            return "OSV IgnoredVulns -poikkeuksen '$($values["id"])' ignoreUntil ei ole muodossa yyyy-MM-dd."
        }
        if ($ignoreUntil.Date -lt (Get-Date).Date) {
            return "OSV IgnoredVulns -poikkeus '$($values["id"])' vanheni $($values["ignoreUntil"])."
        }
    }

    return $null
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
            $FilteredCount = @(
                Get-Content -LiteralPath $ReportPath -Encoding utf8 |
                    Where-Object { Test-OsvFilteredPackageLine -Line $_ }
            ).Count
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
            "Suodatettuja löydöksiä raportissa: $FilteredCount"
            "Suodatettujen löydösten perustelut tallennettiin raporttiin, mutta piilotettiin terminaalista."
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
            "Suodatettuja löydöksiä raportissa: $FilteredCount"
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
        return New-CheckResult -Name "osv-scanner" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "CONFIG_INVALID"
    }

    $ignoredVulnConfigError = Get-OsvIgnoredVulnConfigError -Path $configPath
    if (-not [string]::IsNullOrWhiteSpace([string]$ignoredVulnConfigError)) {
        Ensure-ReportsDir -Context $Context
        Write-ReportHeader -Path $reportPath -Title "osv-scanner" -Context $Context -CommandText "osv-scanner config validation"
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            $ignoredVulnConfigError,
            "Jokainen [[IgnoredVulns]] tarvitsee yksilöllisen id:n, perustelun ja määräajan kentässä ignoreUntil = yyyy-MM-dd."
        )
        return New-CheckResult -Name "osv-scanner" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "CONFIG_INVALID"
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
        $code = 2
        return New-CheckResult -Name "osv-scanner" -Report $reportPath -ExitCode $code -State "ERROR" -ReasonCode "REPORT_INVALID"
    }
    return New-CheckResult -Name "osv-scanner" -Report $reportPath -ExitCode $code
}

function Invoke-OwaspDependencyCheck {
    param([Parameter(Mandatory)]$Context)

    $reportPath = Join-Path $Context.ReportsDir "security-deps.txt"
    $rawReportPath = Join-Path $Context.ReportsDir "security-deps-raw.txt"
    $jsonReportPath = Join-Path $Context.ReportsDir "dependency-check-report.json"
    $htmlReportPath = Join-Path $Context.ReportsDir "dependency-check-report.html"
    $generatedJsonReportPath = Join-Path $Context.ReportsRoot "dependency-check-report.json"
    $generatedHtmlReportPath = Join-Path $Context.ReportsRoot "dependency-check-report.html"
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
    Remove-Item -LiteralPath $generatedJsonReportPath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $generatedHtmlReportPath -Force -ErrorAction SilentlyContinue
    $gradle = Get-GradleExecutable -Context $Context
    $args = @("--no-daemon", $task, "--no-configuration-cache", "--console=plain")
    $code = Invoke-NativeReport -Executable $gradle -Arguments $args -WorkingDirectory $Context.Root -ReportPath $rawReportPath -Title "owasp dependency-check raw" -Context $Context -Environment $envMap
    $nativeCode = $code
    if (Test-Path -LiteralPath $generatedJsonReportPath -PathType Leaf) {
        Copy-Item -LiteralPath $generatedJsonReportPath -Destination $jsonReportPath -Force
    }
    if (Test-Path -LiteralPath $generatedHtmlReportPath -PathType Leaf) {
        Copy-Item -LiteralPath $generatedHtmlReportPath -Destination $htmlReportPath -Force
    }

    Write-ReportHeader -Path $reportPath -Title "owasp dependency-check" -Context $Context -CommandText (Join-CommandText -Executable $gradle -Arguments $args)
    if ($code -ne 0) {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "Dependency-check palautti virhekoodin $code. Raakaloki: $rawReportPath"
    }

    if (-not (Test-Path -LiteralPath $jsonReportPath)) {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            "Yhteenvetoa ei voitu muodostaa: dependency-check-report.json puuttuu."
            "Raakaloki: $rawReportPath"
        )
        return New-CheckResult -Name "owasp dependency-check" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "REPORT_MISSING"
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
            if ($code -eq 0) {
                $code = 1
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
            $code = 2
        }
        return New-CheckResult -Name "owasp dependency-check" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "REPORT_INVALID"
    }

    if ($nativeCode -ne 0) {
        return New-CheckResult -Name "owasp dependency-check" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "TOOL_ERROR"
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

function Resolve-GitleaksExecutable {
    param([Parameter(Mandatory)]$Context)

    return Resolve-LockedToolExecutable -Id 'gitleaks'
}

function Resolve-TruffleHogExecutable {
    param([Parameter(Mandatory)]$Context)

    return Resolve-LockedToolExecutable -Id 'trufflehog'
}

function Resolve-PmdExecutable {
    param([Parameter(Mandatory)]$Context)

    return Resolve-LockedToolExecutable -Id 'pmd'
}

function Get-SecretScanExcludePatterns {
    return @(
        "(^|[\\/])\.git([\\/]|$)",
        "(^|[\\/])\.gradle([\\/]|$)",
        "(^|[\\/])\.idea([\\/]|$)",
        "(^|[\\/])\.scannerwork([\\/]|$)",
        "(^|[\\/])\.sonar([\\/]|$)",
        "(^|[\\/])\.vs([\\/]|$)",
        "(^|[\\/])\.deepsec[\\/]node_modules([\\/]|$)",
        "(^|[\\/])caches([\\/]|$)",
        "(^|[\\/])jdks([\\/]|$)",
        "(^|[\\/])build([\\/]|$)",
        "(^|[\\/])app[\\/]build([\\/]|$)",
        "(^|[\\/])baselineprofile[\\/]build([\\/]|$)",
        "(^|[\\/])reports([\\/]|$)",
        "(^|[\\/])captures([\\/]|$)",
        "(^|[\\/])\.externalNativeBuild([\\/]|$)",
        "(^|[\\/])\.cxx([\\/]|$)",
        "(^|[\\/])node_modules([\\/]|$)",
        "(^|[\\/])androidx([\\/]|$)"
    )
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

function Invoke-GitleaksScan {
    param([Parameter(Mandatory)]$Context)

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
    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "JSON: $jsonPath"
    return New-CheckResult -Name "gitleaks" -Report $reportPath -ExitCode $code
}

function Invoke-TruffleHogScan {
    param([Parameter(Mandatory)]$Context)

    try {
        $tool = Resolve-TruffleHogExecutable -Context $Context
    }
    catch {
        return New-SkipResult -Context $Context -Name "trufflehog" -ReportName "trufflehog.txt" -Reason "trufflehogia ei voitu asentaa: $($_.Exception.Message)" -InstallCommand "Lataa uusin trufflehog_windows_*.tar.gz osoitteesta https://github.com/trufflesecurity/trufflehog/releases ja lisaa se PATHiin."
    }

    $reportPath = Join-Path $Context.ReportsDir "trufflehog.txt"
    $jsonPath = Join-Path $Context.ReportsDir "trufflehog.jsonl"
    $supportFiles = New-SecretScanSupportFiles -Context $Context
    $args = @(
        "filesystem",
        "--json",
        "--no-update",
        "--no-color",
        "--force-skip-binaries",
        "--force-skip-archives",
        "--exclude-paths", $supportFiles.TruffleHogExcludePaths,
        "."
    )
    Ensure-ReportsDir -Context $Context
    Write-ReportHeader -Path $reportPath -Title "trufflehog" -Context $Context -CommandText (Join-CommandText -Executable $tool -Arguments $args)

    $safeFindings = @()
    try {
        $processResult = Invoke-ManagedProcess -Executable $tool -Arguments $args -WorkingDirectory $Context.Root -Environment (Get-NativeProcessEnvironment) -TimeoutSeconds 900
        $safeFindings = @(ConvertTo-SafeTruffleHogResults -JsonLines $processResult.StandardOutput -Root $Context.Root)
        $safeJsonLines = @($safeFindings | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 5 })
        Set-Content -LiteralPath $jsonPath -Encoding utf8 -Value $safeJsonLines

        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            "State source: sanitized TruffleHog JSONL"
            "Findings: $($safeFindings.Count)"
        )
        foreach ($finding in $safeFindings) {
            Add-Content -LiteralPath $reportPath -Encoding utf8 -Value (
                "{0}: {1}:{2} verified={3} id={4}" -f
                    $finding.detector,
                    $finding.path,
                    $finding.line,
                    $finding.verified,
                    $finding.id
            )
        }

        if ($processResult.TimedOut) {
            $code = 2
            $state = "ERROR"
            $reasonCode = "TIMEOUT"
        }
        elseif ($processResult.ExitCode -ne 0) {
            $code = 2
            $state = "ERROR"
            $reasonCode = "TOOL_ERROR"
        }
        elseif ($safeFindings.Count -gt 0) {
            $code = 1
            $state = "FINDINGS"
            $reasonCode = "FINDINGS_PRESENT"
        }
        else {
            $code = 0
            $state = "CLEAN"
            $reasonCode = "CLEAN"
        }
    }
    catch {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "ERROR: TruffleHog output could not be processed safely."
        $code = 2
        $state = "ERROR"
        $reasonCode = "REPORT_INVALID"
    }

    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "JSONL: trufflehog.jsonl"
    Write-Host "trufflehog: $state ($($safeFindings.Count))"
    return New-CheckResult -Name "trufflehog" -Report $reportPath -ExitCode $code -State $state -ReasonCode $reasonCode
}

function Get-SafeFindingId {
    param([Parameter(Mandatory)][string]$Value)

    $bytes = [Text.Encoding]::UTF8.GetBytes($Value)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash($bytes)
        return ([BitConverter]::ToString($hash).Replace('-', '').Substring(0, 16).ToLowerInvariant())
    }
    finally {
        $sha.Dispose()
    }
}

function ConvertTo-SafeTruffleHogResults {
    param(
        [AllowEmptyString()][string]$JsonLines,
        [Parameter(Mandatory)][string]$Root
    )

    $safe = [System.Collections.Generic.List[object]]::new()
    foreach ($lineText in @($JsonLines -split "`r?`n")) {
        if ([string]::IsNullOrWhiteSpace($lineText)) {
            continue
        }
        try {
            $record = $lineText | ConvertFrom-Json -ErrorAction Stop
        }
        catch {
            continue
        }
        if ($record.PSObject.Properties.Name -notcontains 'DetectorName') {
            continue
        }

        $file = ''
        $line = 0
        if ($null -ne $record.SourceMetadata -and
            $null -ne $record.SourceMetadata.Data -and
            $null -ne $record.SourceMetadata.Data.Filesystem) {
            $file = [string]$record.SourceMetadata.Data.Filesystem.file
            if ($null -ne $record.SourceMetadata.Data.Filesystem.line) {
                $line = [int]$record.SourceMetadata.Data.Filesystem.line
            }
        }
        if (-not [string]::IsNullOrWhiteSpace($file) -and [IO.Path]::IsPathRooted($file)) {
            $relative = Get-RelativePathText -BasePath $Root -Path $file
            $file = if ($relative -match '^\.\.([\\/]|$)') { '<outside-project>' } else { $relative }
        }
        $detector = [string]$record.DetectorName
        $sourceType = [string]$record.SourceType
        $id = Get-SafeFindingId -Value "$detector|$sourceType|$file|$line"
        $safe.Add([pscustomobject][ordered]@{
            schemaVersion = 1
            id = $id
            detector = $detector
            detectorType = [string]$record.DetectorType
            sourceType = $sourceType
            path = $file
            line = $line
            verified = [bool]$record.Verified
        })
    }
    return @($safe)
}

function Invoke-SecretScanCommand {
    param([Parameter(Mandatory)]$Context)

    return @(
        Invoke-GitleaksScan -Context $Context
        Invoke-TruffleHogScan -Context $Context
        Invoke-SemgrepScan -Context $Context -Name "semgrep secrets" -ConfigArgs @("p/secrets") -ReportName "semgrep-secrets.txt" -JsonReportName "semgrep-secrets.json"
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

    try {
        $toolExecutable = Resolve-LockedToolExecutable -Id 'mobsfscan'
    }
    catch {
        return New-SkipResult -Context $Context -Name "mobsfscan" -ReportName "mobsfscan.txt" -Reason $_.Exception.Message -InstallCommand "tools\Install-AndroidCheckTools.ps1 -PlanOnly"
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
    $code = Invoke-NativeReport -Executable $toolExecutable -Arguments $args -WorkingDirectory $Context.Root -ReportPath $reportPath -Title "mobsfscan" -Context $Context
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
        [switch]$Full,
        [switch]$Scan,
        [switch]$Report,
        [switch]$ReportCustom,
        [switch]$Revalidate,
        [switch]$AllowExternalAI,
        [string]$Provider
    )

    if (-not $AllowExternalAI) {
        Ensure-ReportsDir -Context $Context
        $blockedReport = Join-Path $Context.ReportsDir "deepsec.txt"
        Write-ReportHeader -Path $blockedReport -Title "deepsec" -Context $Context -CommandText "BLOCKED"
        Add-Content -LiteralPath $blockedReport -Encoding utf8 -Value @(
            "ERROR: EXTERNAL_AI_APPROVAL_REQUIRED"
            "DeepSec can send source context to an external provider and may incur cost."
            "Run ds -AllowExternalAI -Provider <provider> only after reviewing the planned scope."
        )
        return New-CheckResult -Name "deepsec" -Report $blockedReport -ExitCode 2 -State "ERROR" -ReasonCode "EXTERNAL_AI_APPROVAL_REQUIRED"
    }
    if ([string]::IsNullOrWhiteSpace($Provider)) {
        Ensure-ReportsDir -Context $Context
        $providerReport = Join-Path $Context.ReportsDir "deepsec.txt"
        Write-ReportHeader -Path $providerReport -Title "deepsec" -Context $Context -CommandText "BLOCKED"
        Add-Content -LiteralPath $providerReport -Encoding utf8 -Value "ERROR: EXTERNAL_AI_PROVIDER_REQUIRED"
        return New-CheckResult -Name "deepsec" -Report $providerReport -ExitCode 2 -State "ERROR" -ReasonCode "EXTERNAL_AI_PROVIDER_REQUIRED"
    }

    $pnpm = Get-Command pnpm -ErrorAction SilentlyContinue
    if ($null -eq $pnpm) {
        return New-SkipResult -Context $Context -Name "deepsec" -ReportName "deepsec.txt" -Reason "pnpm ei ole PATHissa." -InstallCommand "corepack enable pnpm"
    }

    $deepSecRoot = Join-Path $Context.Root ".deepsec"
    $deepSecPackage = Join-Path $deepSecRoot "package.json"
    if (-not (Test-Path -LiteralPath $deepSecPackage)) {
        return New-SkipResult -Context $Context -Name "deepsec" -ReportName "deepsec.txt" -Reason ".deepsec/package.json puuttuu." -InstallCommand "pnpm install --dir .deepsec"
    }
    try {
        $deepSecDefinition = Get-LockedToolDefinition -Id 'deepsec'
        $deepSecManifest = Get-Content -Raw -LiteralPath $deepSecPackage -Encoding utf8 | ConvertFrom-Json -ErrorAction Stop
        $declaredDeepSecVersion = [string]$deepSecManifest.dependencies.deepsec
        if ($declaredDeepSecVersion -ne [string]$deepSecDefinition.version) {
            throw "TOOL_VERSION_MISMATCH: 'deepsec' must be version $($deepSecDefinition.version), package.json declares '$declaredDeepSecVersion'."
        }
    }
    catch {
        return New-SkipResult -Context $Context -Name "deepsec" -ReportName "deepsec.txt" -Reason $_.Exception.Message -InstallCommand "paivita .deepsec\package.json ja lukitustiedosto erikseen"
    }

    $scriptName = if ($Revalidate) {
        "deepsec:revalidate"
    } elseif ($Scan) {
        "deepsec:scan"
    } elseif ($Report -or $Full) {
        "deepsec:report"
    } elseif ($ReportCustom) {
        "deepsec:report:custom"
    } else {
        "deepsec:report:custom"
    }

    $reportPath = Join-Path $Context.ReportsDir "deepsec.txt"
    $args = @($scriptName)
    Write-Host "DeepSec external provider: $Provider"
    Write-Host "DeepSec source scope: project-specific .deepsec configuration under $($Context.Config.Name)"
    $code = Invoke-NativeReport -Executable $pnpm.Source -Arguments $args -WorkingDirectory $deepSecRoot -ReportPath $reportPath -Title "deepsec" -Context $Context
    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
        "External provider: $Provider"
        "Scope: project-specific .deepsec configuration"
    )
    if ($code -eq 0 -and (Get-Content -Raw -LiteralPath $reportPath) -match "No files to process") {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            ""
            "INFO: DeepSec reused existing analyses; zero new analyses does not mean that the scan produced zero candidates."
            "Use ds -Revalidate when existing verdicts must be checked against the current source."
        )
    }
    return New-CheckResult -Name "deepsec" -Report $reportPath -ExitCode $code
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
    param(
        [Parameter(Mandatory)]$Context,
        [switch]$CurrentCommit
    )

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

    try {
        $gh = [pscustomobject]@{ Source = Resolve-LockedToolExecutable -Id 'github-cli' }
    }
    catch {
        return New-SkipResult -Context $Context -Name "codeql-check" -ReportName "codeql.txt" -Reason $_.Exception.Message -InstallCommand "tools\Install-AndroidCheckTools.ps1 -PlanOnly"
    }

    Ensure-ReportsDir -Context $Context
    $expectedSha = $null
    $branchName = $null
    $workingTreeDirty = $false
    $scopeDescription = $null

    Push-Location -LiteralPath $Context.Root
    try {
        if ($CurrentCommit) {
            $git = Get-Command git -ErrorAction SilentlyContinue
            if ($null -eq $git) {
                throw "git ei ole PATHissa."
            }

            $headShaOutput = & $git.Source "rev-parse" "HEAD" 2>&1
            $gitCode = if ($null -ne $global:LASTEXITCODE) { [int]$global:LASTEXITCODE } else { 0 }
            $expectedSha = ($headShaOutput | Out-String).Trim()
            if ($gitCode -ne 0 -or [string]::IsNullOrWhiteSpace($expectedSha)) {
                throw "Nykyista Git commit-SHA:ta ei voitu ratkaista: $expectedSha"
            }

            $workingTreeStatus = @(& $git.Source "status" "--porcelain" 2>&1)
            $gitCode = if ($null -ne $global:LASTEXITCODE) { [int]$global:LASTEXITCODE } else { 0 }
            if ($gitCode -ne 0) {
                throw "Git-tyopuun tilaa ei voitu lukea."
            }
            $workingTreeDirty = $workingTreeStatus.Count -gt 0
            $scopeDescription = "nykyinen paikallinen commit $expectedSha"
        }
        else {
            $repoJsonOutput = & $gh.Source "repo" "view" "--json" "nameWithOwner,defaultBranchRef" 2>&1
            $ghCode = if ($null -ne $global:LASTEXITCODE) { [int]$global:LASTEXITCODE } else { 0 }
            $repoJson = ($repoJsonOutput | Out-String).Trim()
            if ($ghCode -ne 0 -or [string]::IsNullOrWhiteSpace($repoJson)) {
                throw "GitHub-repositorion oletushaaraa ei voitu ratkaista: $repoJson"
            }
            $repo = $repoJson | ConvertFrom-Json
            $branchName = [string]$repo.defaultBranchRef.name
            $nameWithOwner = [string]$repo.nameWithOwner
            if ([string]::IsNullOrWhiteSpace($branchName) -or [string]::IsNullOrWhiteSpace($nameWithOwner)) {
                throw "GitHub-repositorion nimi tai oletushaara puuttuu vastauksesta."
            }

            $commitOutput = & $gh.Source "api" "repos/$nameWithOwner/commits/$branchName" "--jq" ".sha" 2>&1
            $ghCode = if ($null -ne $global:LASTEXITCODE) { [int]$global:LASTEXITCODE } else { 0 }
            $expectedSha = ($commitOutput | Out-String).Trim()
            if ($ghCode -ne 0 -or [string]::IsNullOrWhiteSpace($expectedSha)) {
                throw "Oletushaaran uusinta commit-SHA:ta ei voitu ratkaista: $expectedSha"
            }
            $scopeDescription = "GitHubin oletushaara $branchName commitissa $expectedSha"
        }
    }
    catch {
        Write-ReportHeader -Path $reportPath -Title "codeql-check" -Context $Context -CommandText "gh repo view / git rev-parse"
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "ERROR: $($_.Exception.Message)"
        return New-CheckResult -Name "codeql-check" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "REMOTE_STATE_UNAVAILABLE"
    }
    finally {
        Pop-Location
    }

    $fields = "status,conclusion,displayTitle,workflowName,headBranch,headSha,event,databaseId,createdAt,url"
    $args = @("run", "list", "--workflow", $workflowName)
    if ($CurrentCommit) {
        $args += @("--commit", $expectedSha)
    }
    else {
        $args += @("--branch", $branchName)
    }
    $args += @("--limit", "1", "--json", $fields)
    Write-ReportHeader -Path $reportPath -Title "codeql-check" -Context $Context -CommandText (Join-CommandText -Executable $gh.Source -Arguments $args)
    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "Scope: $scopeDescription"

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
        return New-CheckResult -Name "codeql-check" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "REMOTE_STATE_UNAVAILABLE"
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
        return New-CheckResult -Name "codeql-check" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "REPORT_PARSE_ERROR"
    }

    if ($runs.Count -eq 0) {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "FAILED: CodeQL-workflowlle ei loytynyt GitHub Actions -ajoja."
        Write-Host "codeql-check: FAILED - CodeQL-workflowlle ei loytynyt ajoja."
        return New-CheckResult -Name "codeql-check" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "NO_REMOTE_RUN"
    }

    foreach ($run in $runs) {
        $conclusion = if ([string]::IsNullOrWhiteSpace($run.conclusion)) { "-" } else { $run.conclusion }
        $line = "{0}`t{1}`t{2}`t{3}`t{4}`t{5}`t{6}`t{7}" -f $run.status, $conclusion, $run.displayTitle, $run.workflowName, $run.headBranch, $run.event, $run.databaseId, $run.createdAt
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value $line
        Write-Host $line
    }

    $latest = $runs[0]
    if ($latest.headSha -ne $expectedSha) {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "ERROR: CodeQL-ajon SHA ei vastaa tarkistettua commit-SHA:ta: $($latest.headSha) != $expectedSha"
        return New-CheckResult -Name "codeql-check" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "STALE_REMOTE_RUN"
    } elseif ($latest.status -ne "completed") {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "ERROR: uusin CodeQL-ajo ei ole valmis: $($latest.status)"
        return New-CheckResult -Name "codeql-check" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "REMOTE_RUN_INCOMPLETE"
    } elseif ($latest.conclusion -ne "success") {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "ERROR: uusin CodeQL-ajo paattyi tilaan $($latest.conclusion): $($latest.url)"
        return New-CheckResult -Name "codeql-check" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "REMOTE_RUN_FAILED"
    } else {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "OK: uusin CodeQL-ajo onnistui: $($latest.url)"
    }
    if ($CurrentCommit -and $workingTreeDirty) {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "ERROR: paikallinen tyopuu sisaltaa commitoimattomia muutoksia, joita CodeQL-ajo ei ole analysoinut."
        return New-CheckResult -Name "codeql-check" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "DIRTY_WORKTREE_NOT_ANALYZED"
    }

    return New-CheckResult -Name "codeql-check" -Report $reportPath -ExitCode 0 -State "CLEAN"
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

    try {
        $gh = [pscustomobject]@{ Source = Resolve-LockedToolExecutable -Id 'github-cli' }
    }
    catch {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "ERROR: $($_.Exception.Message)"
        return New-CheckResult -Name "dependabot-check" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "TOOL_ERROR"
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
        [Parameter(Mandatory)]$Context,
        [switch]$Full,
        [switch]$WithoutDeps,
        [switch]$InitVerification,
        [switch]$EnsureConfig,
        [switch]$CurrentCommit,
        [switch]$AllowExternalAI,
        [string]$Provider
    )

    switch ($Command) {
        "lint-check" {
            return @("lint-check", "  - ktlint: reports/ktlint.txt", "  - detekt: reports/detekt.txt", "  - android lint: reports/lint.txt")
        }
        "build-check" {
            return @("build-check", "  - tasks: $($Context.Config.BuildTasks -join ', ')", "  - report: reports/build.txt")
        }
        "test-check" {
            return @("test-check", "  - tasks: $($Context.Config.TestTasks -join ', ')", "  - report: reports/test.txt", "  - connected/device tests are not run implicitly")
        }
        "android-check" {
            return @("android-check", "  - project semgrep: reports/security-android-semgrep.txt", "  - mobsfscan: reports/mobsfscan.txt", "  - DeepSec is not included; run ds with explicit approval")
        }
        "dependency-check" {
            $verification = if ($InitVerification) { "gradle verification init" } else { "gradle dependency verification" }
            return @("dependency-check", "  - ${verification}: reports/dependency-verification.txt", "  - osv-scanner: reports/osv.txt (uses gradle/osv-scanner.toml when present)", "  - owasp dependency-check: reports/security-deps.txt")
        }
        "secret-scan" {
            return @("secret-scan", "  - gitleaks: reports/gitleaks.txt", "  - trufflehog: reports/trufflehog.txt", "  - semgrep secrets: reports/semgrep-secrets.txt")
        }
        "deep-sec" {
            $approval = if ($AllowExternalAI -and -not [string]::IsNullOrWhiteSpace($Provider)) {
                "  - external AI approved for provider: $Provider"
            }
            else {
                "  - BLOCKED: requires -AllowExternalAI and -Provider"
            }
            return @("deep-sec", $approval, "  - pnpm deepsec:report:custom by default", "  - -Full uses deepsec:report", "  - -Scan uses deepsec:scan", "  - -Revalidate uses deepsec:revalidate")
        }
        "mobsf-scan" {
            return @("mobsf-scan", "  - mobsfscan --json --type android: reports/mobsfscan.txt")
        }
        "osv-scan" {
            return @("osv-scan", "  - osv-scanner scan source --recursive --experimental-exclude .worktrees --experimental-exclude .deepsec --experimental-exclude caches: reports/osv.txt", "  - uses gradle/osv-scanner.toml when present")
        }
        "codeql-check" {
            $scope = if ($CurrentCommit) { "current local commit (dirty worktree fails closed)" } else { "latest commit on GitHub default branch" }
            return @("codeql-check", "  - scope: $scope", "  - gh run list --workflow codeql.yml/codeql.yaml: reports/codeql.txt")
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
                $lines += "  - android-check: ac"
            }
            return $lines
        }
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
    foreach ($result in $Results) {
        if ($null -eq $result) {
            continue
        }
        $status = if ($result.State -eq "CLEAN" -and $result.AdvisoryCount -gt 0) {
            "WARNINGS ($($result.AdvisoryCount))"
        }
        else {
            $result.State
        }
        $lines += ("{0}: {1} -> {2}" -f $result.Name, $status, $result.Report)
    }

    Write-Host ""
    $lines | ForEach-Object { Write-Host $_ }

    if ($WriteSecuritySummary) {
        Ensure-ReportsDir -Context $Context
        Set-Content -LiteralPath (Join-Path $Context.ReportsDir "security-summary.txt") -Encoding utf8 -Value $lines
    }

    $aggregateState = Get-AggregateCheckState -Results $Results
    $global:AndroidProjectCheckLastState = $aggregateState
    $global:AndroidProjectCheckLastExitCode = Get-CheckStateExitCode -State $aggregateState
}

function Invoke-AndroidProjectCheck {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet("lint-check", "build-check", "test-check", "android-check", "dependency-check", "secret-scan", "deep-sec", "mobsf-scan", "osv-scan", "codeql-check", "dependabot-check", "pmd-check", "compose-stability", "compose-rules", "google-android-security", "security-check", "sentry")]
        [string]$Command,

        [string]$Root = (Get-Location).Path,
        [switch]$ResolveOnly,
        [switch]$PlanOnly,
        [Alias("List")]
        [switch]$ListOnly,
        [switch]$Full,
        [switch]$WithoutDeps,
        [switch]$InitVerification,
        [switch]$EnsureConfig,
        [switch]$CurrentCommit,
        [switch]$Scan,
        [switch]$Report,
        [switch]$ReportCustom,
        [switch]$Revalidate,
        [switch]$AllowExternalAI,
        [string]$Provider
    )

    Initialize-AndroidCheckEnvironment
    $global:AndroidProjectCheckLastExitCode = 0

    if ($ResolveOnly) {
        try {
            Write-Output (Resolve-AndroidProjectRoot -Start $Root)
        }
        catch {
            $global:AndroidProjectCheckLastState = "ERROR"
            $global:AndroidProjectCheckLastExitCode = 2
            Write-Output "ERROR/2 CONFIG_INVALID: $($_.Exception.Message)"
        }
        return
    }

    try {
        $context = New-AndroidCheckContext -Root $Root
    }
    catch {
        $global:AndroidProjectCheckLastState = "ERROR"
        $global:AndroidProjectCheckLastExitCode = 2
        Write-Output "ERROR/2 CONFIG_INVALID: $($_.Exception.Message)"
        return
    }

    if ($PlanOnly -or $ListOnly) {
        Get-CheckPlan -Command $Command -Context $context -Full:$Full -WithoutDeps:$WithoutDeps -InitVerification:$InitVerification -EnsureConfig:$EnsureConfig -CurrentCommit:$CurrentCommit -AllowExternalAI:$AllowExternalAI -Provider $Provider |
            ForEach-Object { Write-Output $_ }
        return
    }

    $run = Enter-CheckRun -ReportsRoot $context.ReportsRoot -ProjectId $context.Config.Name -Command $Command
    $context.ReportsDir = $run.StagingRoot
    $context.RunId = $run.RunId
    $results = @()
    try {
        switch ($Command) {
        "lint-check" {
            $results += Invoke-LintCheckCommand -Context $context
        }
        "build-check" {
            $results += Invoke-BuildCheckCommand -Context $context
        }
        "test-check" {
            $results += Invoke-TestCheckCommand -Context $context
        }
        "android-check" {
            $results += Invoke-AndroidCheckCommand -Context $context
        }
        "dependency-check" {
            $results += Invoke-DependencyCheckCommand -Context $context -InitVerification:$InitVerification
        }
        "secret-scan" {
            $results += Invoke-SecretScanCommand -Context $context
        }
        "deep-sec" {
            $results += Invoke-DeepSecCommand -Context $context -Full:$Full -Scan:$Scan -Report:$Report -ReportCustom:$ReportCustom -Revalidate:$Revalidate -AllowExternalAI:$AllowExternalAI -Provider $Provider
        }
        "mobsf-scan" {
            $results += Invoke-MobSfScanCommand -Context $context
        }
        "osv-scan" {
            $results += Invoke-OsvScanCommand -Context $context
        }
        "codeql-check" {
            $results += Invoke-CodeQlCheckCommand -Context $context -CurrentCommit:$CurrentCommit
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

        foreach ($result in $results) {
            if ($null -ne $result) {
                $result.RunId = $run.RunId
            }
        }
        Write-CheckSummary -Context $context -Command $Command -Results $results -WriteSecuritySummary:($Command -eq "security-check")
        Complete-CheckRun -Run $run -Results $results
    }
    catch {
        Ensure-ReportsDir -Context $context
        $errorReport = Join-Path $context.ReportsDir "runtime-error.txt"
        Write-ReportHeader -Path $errorReport -Title "runtime error" -Context $context -CommandText $Command
        Add-Content -LiteralPath $errorReport -Encoding utf8 -Value $_.Exception.Message
        $results = @(
            New-CheckResult -Name "runtime" -Report $errorReport -ExitCode 2 -State "ERROR" -ReasonCode "RUNTIME_ERROR"
        )
        Write-CheckSummary -Context $context -Command $Command -Results $results -WriteSecuritySummary:($Command -eq "security-check")
        Complete-CheckRun -Run $run -Results $results
    }
    finally {
        Exit-CheckRun -Run $run
    }
}

Export-ModuleMember -Function Invoke-AndroidProjectCheck
