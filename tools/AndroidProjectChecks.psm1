$runtimeModulePath = Join-Path $PSScriptRoot 'CheckRuntime.psm1'
Import-Module $runtimeModulePath -Force -ErrorAction Stop
if ($PSVersionTable.PSVersion.Major -ge 7) {
    $coreModulePath = Join-Path $PSScriptRoot "ProjectCheckCore.psm1"
    Import-Module $coreModulePath -Force -Scope Local -ErrorAction Stop
}

$script:LastManagedProcessResult = $null
$script:ActiveContext = $null
$script:ActiveCommand = ""
$script:DeepSecExternalAiDataScope = "entire-project-working-tree"
$script:OwaspTimeoutSeconds = 2700
$script:DeepSecTimeoutSeconds = 7200
$script:MobSfRelevantSourceExtensions = @(".java", ".kt", ".xml")
$script:CodeQlQuerySuite = "codeql/java-queries:codeql-suites/java-code-scanning.qls"
$script:CodeQlKotlinCompilerStrategy = "out-of-process"
$script:CodeQlCreateTimeoutSeconds = 7200
$script:CodeQlAnalyzeTimeoutSeconds = 3600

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

function Get-ContainedFullPath {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Description
    )

    $rootFullPath = [IO.Path]::GetFullPath($Root).TrimEnd([char[]]"\/")
    $candidatePath = if ([IO.Path]::IsPathRooted($Path)) { $Path } else { Join-Path $rootFullPath $Path }
    $candidateFullPath = [IO.Path]::GetFullPath($candidatePath).TrimEnd([char[]]"\/")
    $rootPrefix = $rootFullPath + [IO.Path]::DirectorySeparatorChar
    if (
        $candidateFullPath -ne $rootFullPath -and
        -not $candidateFullPath.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)
    ) {
        throw "CONFIG_INVALID: $Description resolves outside the project root."
    }
    return $candidateFullPath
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

function Get-DetektBaselineConfigError {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Root
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $null
    }

    try {
        $document = [xml](Get-Content -Raw -LiteralPath $Path -Encoding utf8)
    }
    catch {
        return "Detekt-baseline '$Path' ei ole validia XML:ää."
    }

    $sourceFileNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $excludedDirectories = [System.Collections.Generic.HashSet[string]]::new(
        [string[]]@(".git", ".gradle", ".worktrees", "build", "caches", "jdks", "node_modules", "reports"),
        [System.StringComparer]::OrdinalIgnoreCase
    )
    $pendingDirectories = [System.Collections.Generic.Stack[string]]::new()
    $pendingDirectories.Push($Root)
    while ($pendingDirectories.Count -gt 0) {
        $directory = $pendingDirectories.Pop()
        foreach ($file in @(Get-ChildItem -LiteralPath $directory -File -ErrorAction SilentlyContinue)) {
            if ($file.Extension -in @(".kt", ".kts")) {
                [void]$sourceFileNames.Add($file.Name)
            }
        }
        foreach ($child in @(Get-ChildItem -LiteralPath $directory -Directory -Force -ErrorAction SilentlyContinue)) {
            if (-not $excludedDirectories.Contains($child.Name)) {
                $pendingDirectories.Push($child.FullName)
            }
        }
    }

    $ids = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($node in @($document.SelectNodes("//*[local-name()='ID']"))) {
        $id = [string]$node.InnerText
        if ([string]::IsNullOrWhiteSpace($id)) {
            return "Detekt-baseline '$Path' sisältää tyhjän ID:n."
        }
        if (-not $ids.Add($id)) {
            return "Detekt-baseline '$Path' sisältää ID:n '$id' useammin kuin kerran."
        }
        if ($id -notmatch '^[^:]+:(?<FileName>[^:$\\/]+\.kts?)(?:[:$]|$)') {
            return "Detekt-baselinen ID '$id' ei sisällä yksilöitävää Kotlin-lähdetiedostoa."
        }
        $fileName = [string]$Matches["FileName"]
        if (-not $sourceFileNames.Contains($fileName)) {
            return "Detekt-baselinen ID '$id' viittaa puuttuvaan lähdetiedostoon '$fileName'."
        }
    }

    return $null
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
    $withoutComments = Remove-GradleComments -Text $text
    $includeBodies = @()
    $includeBodies += @(
        [regex]::Matches(
            $withoutComments,
            '(?ms)^\s*include\s*\((?<Body>.*?)\)'
        ) |
            ForEach-Object { $_.Groups["Body"].Value }
    )
    $includeBodies += @(
        [regex]::Matches(
            $withoutComments,
            '(?m)^\s*include\s+(?<Body>[^\r\n]+)$'
        ) |
            ForEach-Object { $_.Groups["Body"].Value }
    )

    return @(
        $includeBodies |
            ForEach-Object {
                [regex]::Matches($_, '["''](?<Path>:[A-Za-z0-9_.:-]+)["'']') |
                    ForEach-Object { $_.Groups["Path"].Value }
            } |
            Sort-Object -Unique
    )
}

function Get-SettingsIncludedBuildPaths {
    param([Parameter(Mandatory)][string]$Root)

    $settingsPath = Get-GradleSettingsPath -Root $Root
    if ($null -eq $settingsPath) {
        throw "CONFIG_INVALID: Gradle settings file is missing."
    }
    $text = Get-Content -Raw -LiteralPath $settingsPath -Encoding utf8
    $withoutComments = Remove-GradleComments -Text $text
    return @(
        [regex]::Matches(
            $withoutComments,
            '(?m)^\s*includeBuild\s*(?:\(\s*)?["''](?<Path>[^"'']+)["'']'
        ) |
            ForEach-Object { $_.Groups["Path"].Value.Replace('\', '/').TrimEnd('/') } |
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
    if ([string]::IsNullOrWhiteSpace($relativePath)) {
        throw "CONFIG_INVALID: module '$gradlePath' has an empty relativePath."
    }
    $absolutePath = Get-ContainedFullPath -Root $Root -Path $relativePath -Description "module '$gradlePath'"
    $relativePath = Get-RelativePathText -BasePath $Root -Path $absolutePath
    $buildFile = @(
        (Join-Path $absolutePath 'build.gradle.kts'),
        (Join-Path $absolutePath 'build.gradle')
    ) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    if ($null -eq $buildFile) {
        throw "CONFIG_INVALID: module '$gradlePath' has no build.gradle(.kts) at '$relativePath'."
    }
    $sourceRoot = Get-ContainedFullPath -Root $absolutePath -Path "src" -Description "module '$gradlePath' source root"
    if (-not (Test-Path -LiteralPath $sourceRoot -PathType Container)) {
        throw "CONFIG_INVALID: declared module '$gradlePath' source root is missing."
    }
    $sourceSets = @($Module.sourceSets)
    if ($sourceSets.Count -eq 0) {
        throw "CONFIG_INVALID: module '$gradlePath' must declare at least one source set."
    }
    foreach ($sourceSet in $sourceSets | Sort-Object -Unique) {
        $sourceSetName = [string]$sourceSet
        if ([string]::IsNullOrWhiteSpace($sourceSetName) -or [IO.Path]::IsPathRooted($sourceSetName)) {
            throw "CONFIG_INVALID: module '$gradlePath' has an invalid source set."
        }
        $sourceSetPath = Get-ContainedFullPath -Root $sourceRoot -Path $sourceSetName -Description "module '$gradlePath' source set '$sourceSetName'"
        if (-not (Test-Path -LiteralPath $sourceSetPath -PathType Container)) {
            throw "CONFIG_INVALID: declared source set '$sourceSetName' is missing for module '$gradlePath'."
        }
    }

    return [pscustomobject]@{
        RelativePath = $relativePath
        AbsolutePath = $absolutePath
        GradlePath = $gradlePath
        BuildFile = $buildFile
        Kind = [string]$Module.kind
        Required = if ($null -eq $Module.required) { $true } else { [bool]$Module.required }
        Variants = @($Module.variants)
        SourceSets = $sourceSets
    }
}

function Get-ManifestIncludedBuild {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)]$IncludedBuild
    )

    $relativePath = ([string]$IncludedBuild.path).Replace('\', '/').TrimEnd('/')
    if ([string]::IsNullOrWhiteSpace($relativePath)) {
        throw "CONFIG_INVALID: included build path is required."
    }
    $absolutePath = Get-ContainedFullPath -Root $Root -Path $relativePath -Description "included build '$relativePath'"
    if (-not (Test-Path -LiteralPath $absolutePath -PathType Container)) {
        throw "CONFIG_INVALID: included build '$relativePath' is missing."
    }
    $settingsPath = Get-GradleSettingsPath -Root $absolutePath
    $buildFile = @(
        (Join-Path $absolutePath 'build.gradle.kts'),
        (Join-Path $absolutePath 'build.gradle')
    ) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    if ($null -eq $settingsPath -or $null -eq $buildFile) {
        throw "CONFIG_INVALID: included build '$relativePath' has no settings/build Gradle files."
    }

    $sourceSetsProperty = $IncludedBuild.PSObject.Properties["sourceSets"]
    $sourceSets = if ($null -eq $sourceSetsProperty) { @() } else { @($sourceSetsProperty.Value) }
    $sourceExclusionProperty = $IncludedBuild.PSObject.Properties["sourceExclusionReason"]
    $sourceExclusionReason = if ($null -eq $sourceExclusionProperty) { "" } else { [string]$sourceExclusionProperty.Value }
    if ($sourceSets.Count -eq 0 -and [string]::IsNullOrWhiteSpace($sourceExclusionReason)) {
        throw "CONFIG_INVALID: included build '$relativePath' needs sourceSets or sourceExclusionReason."
    }
    $dependencyTasksProperty = $IncludedBuild.PSObject.Properties["dependencyTasks"]
    $dependencyTasks = if ($null -eq $dependencyTasksProperty) { @() } else { @($dependencyTasksProperty.Value) }
    $dependencyExclusionProperty = $IncludedBuild.PSObject.Properties["dependencyExclusionReason"]
    $dependencyExclusionReason = if ($null -eq $dependencyExclusionProperty) { "" } else { [string]$dependencyExclusionProperty.Value }
    if ($dependencyTasks.Count -eq 0 -and [string]::IsNullOrWhiteSpace($dependencyExclusionReason)) {
        throw "CONFIG_INVALID: included build '$relativePath' needs dependencyTasks or dependencyExclusionReason."
    }

    return [pscustomobject]@{
        RelativePath = Get-RelativePathText -BasePath $Root -Path $absolutePath
        AbsolutePath = $absolutePath
        GradlePath = ":included:$relativePath"
        BuildFile = $buildFile
        Kind = "included-build"
        Required = if ($null -eq $IncludedBuild.PSObject.Properties["required"]) { $true } else { [bool]$IncludedBuild.required }
        Variants = @()
        SourceSets = $sourceSets
        SourceExclusionReason = $sourceExclusionReason
        DependencyTasks = $dependencyTasks
        DependencyExclusionReason = $dependencyExclusionReason
        buildTasks = @($IncludedBuild.buildTasks)
        testTasks = @($IncludedBuild.testTasks)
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
        if ([string]$exception.tool -eq "mobsfscan") {
            $findingPathProperty = $exception.PSObject.Properties["findingPath"]
            $findingPath = if ($null -ne $findingPathProperty) { [string]$findingPathProperty.Value } else { "" }
            if ([string]::IsNullOrWhiteSpace($findingPath)) {
                throw "CONFIG_INVALID: MobSF exception '$($exception.id)' is missing an exact findingPath."
            }
            if ([IO.Path]::IsPathRooted($findingPath) -or $findingPath -match '[*?]' -or $findingPath.EndsWith("/") -or $findingPath.EndsWith("\")) {
                throw "CONFIG_INVALID: MobSF exception '$($exception.id)' has an invalid findingPath '$findingPath'."
            }
            if ([string]$exception.rule -match ',') {
                throw "CONFIG_INVALID: MobSF exception '$($exception.id)' must name exactly one rule."
            }
            $findingAbsolutePath = Join-Path $Root $findingPath
            if (-not (Test-Path -LiteralPath $findingAbsolutePath -PathType Leaf)) {
                throw "CONFIG_INVALID: MobSF exception '$($exception.id)' findingPath '$findingPath' is missing."
            }
        }
        if ([string]$exception.tool -eq "detekt" -and [string]$exception.rule -eq "baseline") {
            $baselineError = Get-DetektBaselineConfigError -Path $sourcePath -Root $Root
            if (-not [string]::IsNullOrWhiteSpace([string]$baselineError)) {
                throw "CONFIG_INVALID: $baselineError"
            }
        }
    }

    return [pscustomobject]@{
        Path = $registryPath
        Count = @($registry.exceptions).Count
        DetektBaselines = @(
            $registry.exceptions |
                Where-Object { [string]$_.tool -eq "detekt" -and [string]$_.rule -eq "baseline" }
        )
    }
}

function Get-RequiredLintCheckTasks {
    param(
        [Parameter(Mandatory)]$Checks,
        [Parameter(Mandatory)][ValidateSet("ktlintTasks", "detektTasks", "lintTasks", "fullLintTasks", "dependencyCheckTasks")][string]$PropertyName,
        [switch]$Optional
    )

    $property = $Checks.PSObject.Properties[$PropertyName]
    $tasks = if ($null -eq $property) {
        @()
    }
    else {
        @(
            $property.Value |
                ForEach-Object { ([string]$_).Trim() } |
                Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
        )
    }
    if ($tasks.Count -eq 0) {
        if ($Optional) {
            return @()
        }
        throw "CONFIG_INVALID: checks.$PropertyName must declare at least one Gradle task."
    }

    $duplicates = @(
        $tasks |
            Group-Object |
            Where-Object { $_.Count -gt 1 } |
            ForEach-Object { $_.Name }
    )
    if ($duplicates.Count -gt 0) {
        throw "CONFIG_INVALID: checks.$PropertyName contains duplicate tasks: [$($duplicates -join ', ')]."
    }

    $expectedTaskToken = switch ($PropertyName) {
        "ktlintTasks" { "ktlint" }
        "detektTasks" { "detekt" }
        "lintTasks" { "lint" }
        "fullLintTasks" { "lint" }
        "dependencyCheckTasks" { "dependencyCheck" }
    }
    foreach ($task in $tasks) {
        if ($task -notmatch '^[^:\s]+$' -and $task -notmatch '^(:[^:\s]+)+$') {
            throw "CONFIG_INVALID: checks.$PropertyName contains an invalid Gradle task '$task'."
        }
        if ($task -notmatch "(?i)(^|:)$expectedTaskToken") {
            throw "CONFIG_INVALID: checks.$PropertyName contains a task for the wrong analyzer: '$task'."
        }
    }

    return $tasks
}

function Assert-DependencyCheckTaskScope {
    param(
        [Parameter(Mandatory)][object[]]$Modules,
        [Parameter(Mandatory)][string[]]$Tasks
    )

    $declaredModulePaths = @($Modules | ForEach-Object { [string]$_.GradlePath })
    $unknownTaskModules = @(
        $Tasks |
            Where-Object { ([string]$_).StartsWith(":") } |
            ForEach-Object {
                $task = [string]$_
                $lastSeparator = $task.LastIndexOf(":")
                $modulePath = $task.Substring(0, $lastSeparator)
                if ($modulePath -notin $declaredModulePaths) {
                    $modulePath
                }
            } |
            Sort-Object -Unique
    )
    if ($unknownTaskModules.Count -gt 0) {
        throw "SCOPE_DRIFT: checks.dependencyCheckTasks references undeclared modules: [$($unknownTaskModules -join ', ')]."
    }
}

function Assert-LintCheckTaskCoverage {
    param(
        [Parameter(Mandatory)][object[]]$Modules,
        [Parameter(Mandatory)][string[]]$KtlintTasks,
        [Parameter(Mandatory)][string[]]$DetektTasks,
        [Parameter(Mandatory)][string[]]$LintTasks
    )

    $requiredAndroidModules = @(
        $Modules |
            Where-Object {
                $_.Kind -in @("android-application", "android-library") -and
                ($_.PSObject.Properties.Name -notcontains "Required" -or [bool]$_.Required)
            }
    )
    foreach ($taskGroup in @(
        [pscustomobject]@{ PropertyName = "ktlintTasks"; Tasks = @($KtlintTasks) },
        [pscustomobject]@{ PropertyName = "detektTasks"; Tasks = @($DetektTasks) },
        [pscustomobject]@{ PropertyName = "lintTasks"; Tasks = @($LintTasks) }
    )) {
        $hasRootAggregate = @($taskGroup.Tasks | Where-Object { -not ([string]$_).StartsWith(":") }).Count -gt 0
        if ($hasRootAggregate) {
            continue
        }

        $missingModules = @(
            $requiredAndroidModules |
                Where-Object {
                    $taskPrefix = "$($_.GradlePath):"
                    @(
                        $taskGroup.Tasks |
                            Where-Object { ([string]$_).StartsWith($taskPrefix, [StringComparison]::OrdinalIgnoreCase) }
                    ).Count -eq 0
                } |
                ForEach-Object { $_.GradlePath }
        )
        if ($missingModules.Count -gt 0) {
            throw "SCOPE_DRIFT: checks.$($taskGroup.PropertyName) does not cover required Android modules: [$($missingModules -join ', ')]."
        }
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
    $checks = $manifest.checks
    $ktlintReportFormatProperty = $checks.PSObject.Properties["ktlintReportFormat"]
    $ktlintReportFormat = if ($null -eq $ktlintReportFormatProperty) {
        "plain"
    }
    else {
        [string]$ktlintReportFormatProperty.Value
    }
    if ([string]::IsNullOrWhiteSpace($ktlintReportFormat)) {
        $ktlintReportFormat = "plain"
    }
    if ($ktlintReportFormat -notin @("plain", "detekt-checkstyle")) {
        throw "CONFIG_INVALID: checks.ktlintReportFormat must be 'plain' or 'detekt-checkstyle'."
    }
    $dependabotEnabled = $true
    $dependabotProperty = $checks.PSObject.Properties["dependabotEnabled"]
    if ($null -ne $dependabotProperty) {
        if ($dependabotProperty.Value -isnot [bool]) {
            throw "CONFIG_INVALID: checks.dependabotEnabled must be a boolean."
        }
        $dependabotEnabled = [bool]$dependabotProperty.Value
    }
    $semgrepConfig = [string]$checks.semgrepConfig
    if ([string]::IsNullOrWhiteSpace($semgrepConfig)) {
        throw "CONFIG_INVALID: checks.semgrepConfig is required."
    }
    $semgrepConfigPath = Get-ContainedFullPath -Root $Root -Path $semgrepConfig -Description "checks.semgrepConfig"
    if (-not (Test-Path -LiteralPath $semgrepConfigPath -PathType Leaf)) {
        throw "CONFIG_INVALID: Semgrep config '$semgrepConfig' is missing."
    }
    $semgrepConfig = Get-RelativePathText -BasePath $Root -Path $semgrepConfigPath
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
    $settingsIncludedBuilds = @(Get-SettingsIncludedBuildPaths -Root $Root)
    $manifestIncludedBuildPaths = @(
        $manifest.includedBuilds |
            ForEach-Object { ([string]$_.path).Replace('\', '/').TrimEnd('/') } |
            Sort-Object -Unique
    )
    $missingIncludedBuilds = @($settingsIncludedBuilds | Where-Object { $_ -notin $manifestIncludedBuildPaths })
    $extraIncludedBuilds = @($manifestIncludedBuildPaths | Where-Object { $_ -notin $settingsIncludedBuilds })
    if ($missingIncludedBuilds.Count -gt 0 -or $extraIncludedBuilds.Count -gt 0) {
        throw "SCOPE_DRIFT: included-build settings-only=[$($missingIncludedBuilds -join ', ')], manifest-only=[$($extraIncludedBuilds -join ', ')]."
    }
    $includedBuilds = @($manifest.includedBuilds | ForEach-Object { Get-ManifestIncludedBuild -Root $Root -IncludedBuild $_ })
    $dependencyConfigurations = @($checks.dependencyConfigurations)
    if ($dependencyConfigurations.Count -eq 0) {
        $dependencyConfigurations = @('debugRuntimeClasspath', 'releaseRuntimeClasspath')
    }
    $ktlintTasks = @(Get-RequiredLintCheckTasks -Checks $checks -PropertyName "ktlintTasks")
    $detektTasks = @(Get-RequiredLintCheckTasks -Checks $checks -PropertyName "detektTasks")
    $lintTasks = @(Get-RequiredLintCheckTasks -Checks $checks -PropertyName "lintTasks")
    $fullLintTasks = @(Get-RequiredLintCheckTasks -Checks $checks -PropertyName "fullLintTasks" -Optional)
    $dependencyCheckTasks = @(Get-RequiredLintCheckTasks -Checks $checks -PropertyName "dependencyCheckTasks")
    Assert-LintCheckTaskCoverage `
        -Modules $modules `
        -KtlintTasks $ktlintTasks `
        -DetektTasks $detektTasks `
        -LintTasks $lintTasks
    if ($fullLintTasks.Count -gt 0) {
        Assert-LintCheckTaskCoverage `
            -Modules $modules `
            -KtlintTasks $ktlintTasks `
            -DetektTasks $detektTasks `
            -LintTasks $fullLintTasks
    }
    Assert-DependencyCheckTaskScope -Modules $modules -Tasks $dependencyCheckTasks

    return [pscustomobject]@{
        Name = [string]$manifest.projectId
        ManifestPath = $manifestPath
        ExceptionRegistryPath = $exceptions.Path
        ExceptionCount = $exceptions.Count
        DetektBaselineExceptions = @($exceptions.DetektBaselines)
        SemgrepConfig = $semgrepConfig
        DeepSecProjectId = [string]$manifest.projectId
        Modules = $modules
        ApplicationModules = $applicationModules
        PrimaryModule = $primaryModule
        GradleDependencyConfigurations = $dependencyConfigurations
        BuildTasks = @($manifest.buildTasks)
        TestTasks = @($manifest.testTasks)
        IncludedBuilds = $includedBuilds
        KtlintTasks = $ktlintTasks
        KtlintReportFormat = $ktlintReportFormat
        DetektTasks = $detektTasks
        LintTasks = $lintTasks
        FullLintTasks = $fullLintTasks
        StabilityCheckTasks = @($checks.stabilityTasks)
        KtlintTask = [string]$ktlintTasks[0]
        DetektTask = [string]$detektTasks[0]
        LintTask = [string]$lintTasks[0]
        DependencyInsightTask = "$($primaryModule.GradlePath):dependencyInsight"
        DependenciesTask = "$($primaryModule.GradlePath):dependencies"
        DependencyCheckTasks = $dependencyCheckTasks
        DependencyCheckTask = [string]$dependencyCheckTasks[0]
        DependabotEnabled = $dependabotEnabled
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

function Get-ComposeStabilityTasks {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)]$LegacyConfig
    )

    $manifestPath = Join-Path $Root 'config\android-check.json'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        return @($LegacyConfig.StabilityCheckTask)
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

    $tasks = @()
    $checksProperty = $manifest.PSObject.Properties["checks"]
    $stabilityTasksProperty = if ($null -eq $checksProperty -or $null -eq $checksProperty.Value) {
        $null
    }
    else {
        $checksProperty.Value.PSObject.Properties["stabilityTasks"]
    }
    if ($null -ne $stabilityTasksProperty) {
        $tasks = @(
            $stabilityTasksProperty.Value |
                ForEach-Object { ([string]$_).Trim() } |
                Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
        )
    }
    else {
        $maintenanceModules = @(
            $manifest.modules |
                Where-Object {
                    $null -ne $_.PSObject.Properties["gradlePath"] -and
                    $null -ne $_.PSObject.Properties["tasks"] -and
                    $null -ne $_.tasks -and
                    $null -ne $_.tasks.PSObject.Properties["stability"] -and
                    @($_.tasks.stability).Count -gt 0
                }
        )
        $tasks = @(
            $maintenanceModules |
                ForEach-Object {
                    $gradlePath = ([string]$_.gradlePath).Trim().TrimEnd(":")
                    $aggregateTask = if ($gradlePath -eq ":") {
                        "stabilityCheck"
                    }
                    else {
                        "${gradlePath}:stabilityCheck"
                    }
                    foreach ($entry in @($_.tasks.stability)) {
                        $declaredTask = ([string]$entry.path).Trim()
                        if ($declaredTask -match '(?i)(^|:)(?:[A-Za-z0-9_-]+)?stabilityCheck$') {
                            $declaredTask
                        }
                        elseif ($declaredTask -match '(?i)(^|:)stabilityCheck[A-Za-z0-9_-]+$') {
                            $aggregateTask
                        }
                        else {
                            $declaredTask
                        }
                    }
                }
        )
        if ($tasks.Count -eq 0) {
            $tasks = @($LegacyConfig.StabilityCheckTask)
        }
    }

    $tasks = @($tasks | Sort-Object -Unique)
    foreach ($task in $tasks) {
        if ($task -notmatch '^[^:\s]+$' -and $task -notmatch '^(:[^:\s]+)+$') {
            throw "CONFIG_INVALID: Compose Stability Analyzer contains an invalid Gradle task '$task'."
        }
        if ($task -notmatch '(?i)(^|:)(?:[A-Za-z0-9_-]+)?stabilityCheck$') {
            throw "CONFIG_INVALID: Compose Stability Analyzer contains a task for the wrong analyzer: '$task'."
        }
    }
    return $tasks
}

function New-ComposeStabilityContext {
    param([Parameter(Mandatory)][string]$Root)

    $projectRoot = Resolve-AndroidProjectRoot -Start $Root
    $config = Get-LegacyAndroidProjectConfig -Root $projectRoot
    $manifestPath = Join-Path $projectRoot 'config\android-check.json'
    if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
        try {
            $manifest = Get-Content -Raw -LiteralPath $manifestPath -Encoding utf8 | ConvertFrom-Json -ErrorAction Stop
        }
        catch {
            throw "CONFIG_INVALID: android-check.json is not valid JSON: $($_.Exception.Message)"
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$manifest.projectId)) {
            $config.Name = [string]$manifest.projectId
        }
    }
    $stabilityTasks = @(Get-ComposeStabilityTasks -Root $projectRoot -LegacyConfig $config)
    $config | Add-Member -NotePropertyName StabilityCheckTasks -NotePropertyValue $stabilityTasks -Force
    $config.StabilityCheckTask = [string]$stabilityTasks[0]

    return [pscustomobject]@{
        Root = $projectRoot
        ReportsRoot = Join-Path $projectRoot "reports"
        ReportsDir = Join-Path $projectRoot "reports"
        RunId = ""
        Config = $config
    }
}

function New-StandaloneCheckContext {
    param(
        [Parameter(Mandatory)][string]$Root,
        [switch]$UseDeepSecProjectId
    )

    $projectRoot = Resolve-AndroidProjectRoot -Start $Root
    $projectName = (Split-Path -Leaf $projectRoot).ToLowerInvariant()
    $androidCheckManifest = Join-Path $projectRoot "config\android-check.json"
    if (Test-Path -LiteralPath $androidCheckManifest -PathType Leaf) {
        try {
            $manifest = Get-Content -Raw -LiteralPath $androidCheckManifest -Encoding utf8 | ConvertFrom-Json -ErrorAction Stop
            if (-not [string]::IsNullOrWhiteSpace([string]$manifest.projectId)) {
                $projectName = [string]$manifest.projectId
            }
        }
        catch {
            # Itsenäinen tarkistus raportoi oman virheensä ilman muiden tarkistinten konfiguraatiota.
        }
    }

    if ($UseDeepSecProjectId) {
        $deepSecPackage = Join-Path $projectRoot ".deepsec\package.json"
        if (Test-Path -LiteralPath $deepSecPackage -PathType Leaf) {
            try {
                $deepSecManifest = Get-Content -Raw -LiteralPath $deepSecPackage -Encoding utf8 | ConvertFrom-Json -ErrorAction Stop
                $scanCommand = [string]$deepSecManifest.scripts.'deepsec:scan'
                $projectIdMatch = [regex]::Match($scanCommand, '--project-id\s+([^\s]+)')
                if ($projectIdMatch.Success) {
                    $projectName = $projectIdMatch.Groups[1].Value
                }
            }
            catch {
                # Invoke-DeepSecCommand raportoi virheellisen paketin rajattuna DeepSec-virheenä.
            }
        }
    }

    return [pscustomobject]@{
        Root = $projectRoot
        ReportsRoot = Join-Path $projectRoot "reports"
        ReportsDir = Join-Path $projectRoot "reports"
        RunId = ""
        Config = [pscustomobject]@{
            Name = $projectName
            DeepSecProjectId = $projectName
        }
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

    $publicCommandText = ConvertTo-PublicReportText -Text $CommandText -ProjectRoot $Context.Root
    Set-Content -LiteralPath $Path -Encoding utf8 -Value @(
        $Title
        "Project: $($Context.Config.Name)"
        "Scope root: ."
        "Run ID: $($Context.RunId)"
        "Command: $publicCommandText"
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
        [int]$FindingCount = 0,
        [int]$SuppressionCount = 0,
        [int]$DiagnosticCount = 0,
        [string]$Detail = "",
        [ValidateSet("CLEAN", "FINDINGS", "ERROR", "NOT_APPLICABLE", "UNKNOWN")]
        [string]$State,
        [string]$ReasonCode = "",
        [bool]$Required = $true,
        [string]$Tool = "",
        [string]$ToolVersion = "",
        [string]$Command = "",
        [string[]]$Scope = @(),
        [AllowNull()][Nullable[int]]$NativeExitCode = $null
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
    $provenance = Get-CheckResultProvenance -Name $Name -Report $Report
    if ([string]::IsNullOrWhiteSpace($Tool)) {
        $Tool = $provenance.Tool
    }
    if ([string]::IsNullOrWhiteSpace($ToolVersion)) {
        $ToolVersion = $provenance.ToolVersion
    }
    if ([string]::IsNullOrWhiteSpace($Command)) {
        $Command = $provenance.Command
    }
    if ($Scope.Count -eq 0) {
        $Scope = @($provenance.Scope)
    }

    return New-SemanticCheckResult `
        -Name $Name `
        -State $State `
        -ReasonCode $ReasonCode `
        -Report $Report `
        -Required $Required `
        -AdvisoryCount $AdvisoryCount `
        -FindingCount $FindingCount `
        -SuppressionCount $SuppressionCount `
        -DiagnosticCount $DiagnosticCount `
        -Detail $Detail `
        -NativeExitCode $(if ($null -eq $NativeExitCode) { $ExitCode } else { $NativeExitCode }) `
        -Tool $Tool `
        -ToolVersion $ToolVersion `
        -Command $Command `
        -Scope $Scope `
        -RunId $(if ($null -ne $script:ActiveContext) { [string]$script:ActiveContext.RunId } else { "" })
}

function Get-VersionCatalogToolVersion {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string[]]$Keys
    )

    $catalogPath = Join-Path $Root "gradle\libs.versions.toml"
    if (-not (Test-Path -LiteralPath $catalogPath -PathType Leaf)) {
        return ""
    }
    $inVersions = $false
    $values = [System.Collections.Generic.List[string]]::new()
    foreach ($line in Get-Content -LiteralPath $catalogPath -Encoding utf8) {
        if ($line -match '^\s*\[(?<Section>[^\]]+)\]\s*$') {
            $inVersions = [string]$Matches["Section"] -eq "versions"
            continue
        }
        if (-not $inVersions) {
            continue
        }
        foreach ($key in $Keys) {
            if ($line -match ('^\s*' + [regex]::Escape($key) + '\s*=\s*["''](?<Version>[^"'']+)["'']\s*(?:#.*)?$')) {
                $value = [string]$Matches["Version"]
                if (-not [string]::IsNullOrWhiteSpace($value) -and $value -notin $values) {
                    $values.Add($value)
                }
            }
        }
    }
    return (@($values) -join ",")
}

function Get-CheckResultProvenance {
    param(
        [Parameter(Mandatory)][string]$Name,
        [AllowEmptyString()][string]$Report = ""
    )

    $toolId = switch -Regex ($Name) {
        'semgrep' { 'semgrep'; break }
        'mobsf' { 'mobsfscan'; break }
        'osv' { 'osv-scanner'; break }
        'gitleaks' { 'gitleaks'; break }
        'trufflehog' { 'trufflehog'; break }
        '^PMD' { 'pmd'; break }
        'deepsec' { 'deepsec'; break }
        'codeql|dependabot' { 'github-cli'; break }
        'runtime|lint-check inputs' { 'android-check-runtime'; break }
        'compose[- ]rules' { 'compose-rules'; break }
        'compose stability' { 'stability-analyzer'; break }
        'owasp dependency-check' { 'dependency-check-gradle'; break }
        'android lint|google android security' { 'android-lint'; break }
        'ktlint' {
            if (
                $null -ne $script:ActiveContext -and
                $script:ActiveContext.Config.PSObject.Properties.Name -contains "KtlintReportFormat" -and
                [string]$script:ActiveContext.Config.KtlintReportFormat -eq "detekt-checkstyle"
            ) {
                'detekt-ktlint-wrapper'
            }
            else {
                'ktlint-gradle'
            }
            break
        }
        'detekt' { 'detekt'; break }
        default { 'gradle-wrapper' }
    }

    $toolVersion = ""
    if ($toolId -eq "android-check-runtime") {
        $moduleHash = (Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $toolVersion = "sha256:$($moduleHash.Substring(0, 16))"
    }
    elseif ($toolId -in @("detekt", "detekt-ktlint-wrapper", "ktlint-gradle", "android-lint", "dependency-check-gradle", "stability-analyzer", "compose-rules")) {
        if ($null -ne $script:ActiveContext) {
            $versionKeys = switch ($toolId) {
                "detekt" { @("detekt") }
                "detekt-ktlint-wrapper" { @("detekt") }
                "ktlint-gradle" { @("ktlintGradle", "ktlint-plugin") }
                "android-lint" { @("agp", "androidGradlePlugin") }
                "dependency-check-gradle" { @("owaspDependencyCheck", "dependencyCheck") }
                "stability-analyzer" { @("composeStabilityAnalyzer", "stabilityAnalyzer") }
                "compose-rules" { @("detektComposeRules", "composeRules", "composeRulesDetekt", "composeRulesKtlint") }
            }
            $toolVersion = Get-VersionCatalogToolVersion -Root $script:ActiveContext.Root -Keys $versionKeys
        }
        if ([string]::IsNullOrWhiteSpace($toolVersion)) {
            $toolVersion = "unresolved"
        }
    }
    elseif ($toolId -eq "gradle-wrapper") {
        if ($null -ne $script:ActiveContext) {
            $wrapperProperties = Join-Path $script:ActiveContext.Root "gradle\wrapper\gradle-wrapper.properties"
            if (Test-Path -LiteralPath $wrapperProperties -PathType Leaf) {
                $wrapperText = Get-Content -Raw -LiteralPath $wrapperProperties -Encoding utf8
                if ($wrapperText -match 'gradle-(?<Version>[0-9][A-Za-z0-9_.-]*)-(?:bin|all)[.]zip') {
                    $toolVersion = [string]$Matches["Version"]
                }
            }
        }
        if ([string]::IsNullOrWhiteSpace($toolVersion)) {
            $toolVersion = "unresolved"
        }
    }
    else {
        try {
            $toolVersion = [string](Get-LockedToolDefinition -Id $toolId).version
        }
        catch {
            $toolVersion = "unresolved"
        }
    }

    $commandText = ""
    $scopeText = "."
    if (-not [string]::IsNullOrWhiteSpace($Report) -and (Test-Path -LiteralPath $Report -PathType Leaf)) {
        foreach ($line in Get-Content -LiteralPath $Report -Encoding utf8 -ErrorAction SilentlyContinue) {
            if ([string]::IsNullOrWhiteSpace($commandText) -and $line -match '^Command:\s*(?<Value>.+)$') {
                $commandText = [string]$Matches["Value"]
            }
            if ($line -match '^Scope root:\s*(?<Value>.+)$') {
                $scopeText = [string]$Matches["Value"]
            }
            if (-not [string]::IsNullOrWhiteSpace($commandText) -and -not [string]::IsNullOrWhiteSpace($scopeText)) {
                break
            }
        }
    }
    if ([string]::IsNullOrWhiteSpace($commandText)) {
        $commandText = if ([string]::IsNullOrWhiteSpace($script:ActiveCommand)) { $Name } else { $script:ActiveCommand }
    }

    return [pscustomobject]@{
        Tool = $toolId
        ToolVersion = $toolVersion
        Command = $commandText
        Scope = @($scopeText)
    }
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

function Get-StaticAnalysisReportCandidates {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][ValidateSet("Ktlint", "Detekt")][string]$Kind
    )

    $modules = if ($Context.Config.PSObject.Properties.Name -contains "Modules") {
        @($Context.Config.Modules | Where-Object { $_.Kind -in @("android-application", "android-library") })
    }
    else {
        @($Context.Config.ApplicationModules)
    }
    $candidates = foreach ($module in $modules) {
        $reportRoot = Join-Path $module.AbsolutePath "build\reports\$($Kind.ToLowerInvariant())"
        if (-not (Test-Path -LiteralPath $reportRoot -PathType Container)) {
            continue
        }
        if ($Kind -eq "Ktlint") {
            $ktlintReportFormat = if ($Context.Config.PSObject.Properties.Name -contains "KtlintReportFormat") {
                [string]$Context.Config.KtlintReportFormat
            }
            else {
                "plain"
            }
            if ($ktlintReportFormat -eq "detekt-checkstyle") {
                Get-ChildItem -LiteralPath $reportRoot -Recurse -File -Filter "*.xml" -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -match '(?i)Check[.]xml$' }
            }
            else {
                Get-ChildItem -LiteralPath $reportRoot -Recurse -File -Filter "*.txt" -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -match '(?i)Check[.]txt$' }
            }
        }
        else {
            Get-ChildItem -LiteralPath $reportRoot -Recurse -File -Filter "*.xml" -ErrorAction SilentlyContinue
        }
    }
    return @($candidates | Sort-Object FullName -Unique)
}

function Clear-StaticAnalysisReports {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][ValidateSet("Ktlint", "Detekt")][string]$Kind
    )

    foreach ($candidate in Get-StaticAnalysisReportCandidates -Context $Context -Kind $Kind) {
        $relative = Get-RelativePathText -BasePath $Context.Root -Path $candidate.FullName
        if ($relative -notmatch '(^|[\\/])build[\\/]reports[\\/]') {
            throw "REPORT_PATH_INVALID: refusing to remove non-build $Kind report '$relative'."
        }
        Remove-Item -LiteralPath $candidate.FullName -Force
    }
}

function Find-StaticAnalysisReports {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][ValidateSet("Ktlint", "Detekt")][string]$Kind,
        [Parameter(Mandatory)][DateTime]$StartedAfter
    )

    foreach ($attempt in 1..5) {
        $reports = @(
            Get-StaticAnalysisReportCandidates -Context $Context -Kind $Kind |
                Where-Object { $_.LastWriteTimeUtc -ge $StartedAfter }
        )
        if ($reports.Count -gt 0) {
            return @($reports | Sort-Object FullName | Select-Object -ExpandProperty FullName)
        }
        if ($attempt -lt 5) {
            Start-Sleep -Milliseconds 100
        }
    }
    return @()
}

function Read-KtlintPlainFindings {
    param([Parameter(Mandatory)][string]$ReportPath)

    $findings = @()
    $invalidLines = @()
    foreach ($line in Get-Content -LiteralPath $ReportPath -Encoding utf8) {
        if ([string]::IsNullOrWhiteSpace($line)) {
            continue
        }
        if ($line -match '^(?<Path>.+[.]kts?):(?<Line>\d+):(?<Column>\d+):\s+(?<Message>.+?)(?:\s+\((?<Rule>[^()]+)\))?$') {
            $findings += [pscustomobject]@{
                Path = [string]$Matches["Path"]
                Line = [int]$Matches["Line"]
                Column = [int]$Matches["Column"]
                RuleId = [string]$Matches["Rule"]
                Message = [string]$Matches["Message"]
            }
            continue
        }
        if ($line -match '^Summary error count \(descending\) by rule:$' -or $line -match '^\s+\S.*:\s+\d+\s*$') {
            continue
        }
        $invalidLines += $line
    }
    return [pscustomobject]@{
        Valid = $invalidLines.Count -eq 0
        Findings = @($findings)
        InvalidLines = @($invalidLines)
    }
}

function Read-DetektCheckstyleFindings {
    param([Parameter(Mandatory)][string]$ReportPath)

    try {
        $document = [xml](Get-Content -Raw -LiteralPath $ReportPath -Encoding utf8)
    }
    catch {
        return [pscustomobject]@{ Valid = $false; Findings = @(); Error = "XML_INVALID" }
    }
    if ($null -eq $document.DocumentElement -or $document.DocumentElement.LocalName -ne "checkstyle") {
        return [pscustomobject]@{ Valid = $false; Findings = @(); Error = "SCHEMA_INVALID" }
    }

    $findings = @()
    foreach ($file in @($document.SelectNodes("/*[local-name()='checkstyle']/*[local-name()='file']"))) {
        $path = [string]$file.GetAttribute("name")
        foreach ($error in @($file.SelectNodes("./*[local-name()='error']"))) {
            $line = 0
            $column = 0
            if (
                [string]::IsNullOrWhiteSpace($path) -or
                -not [int]::TryParse([string]$error.GetAttribute("line"), [ref]$line) -or
                (-not [string]::IsNullOrWhiteSpace([string]$error.GetAttribute("column")) -and
                    -not [int]::TryParse([string]$error.GetAttribute("column"), [ref]$column)) -or
                [string]::IsNullOrWhiteSpace([string]$error.GetAttribute("message")) -or
                [string]::IsNullOrWhiteSpace([string]$error.GetAttribute("source"))
            ) {
                return [pscustomobject]@{ Valid = $false; Findings = @(); Error = "FINDING_SCHEMA_INVALID" }
            }
            $findings += [pscustomobject]@{
                Path = $path
                Line = $line
                Column = $column
                RuleId = [string]$error.GetAttribute("source")
                Message = [string]$error.GetAttribute("message")
            }
        }
    }
    return [pscustomobject]@{ Valid = $true; Findings = @($findings); Error = "" }
}

function Select-UniqueStaticAnalysisFindings {
    param([object[]]$Findings = @())

    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    return @(
        foreach ($finding in $Findings) {
            $key = [string]::Join(
                [char]0x1F,
                @($finding.Path, $finding.Line, $finding.Column, $finding.RuleId, $finding.Message)
            )
            if ($seen.Add($key)) {
                $finding
            }
        }
    )
}

function Get-DetektBaselineSummary {
    param([Parameter(Mandatory)]$Context)

    $exceptions = if ($Context.Config.PSObject.Properties.Name -contains "DetektBaselineExceptions") {
        @($Context.Config.DetektBaselineExceptions)
    }
    else {
        @()
    }
    $entryCount = 0
    foreach ($exception in $exceptions) {
        $baselinePath = Join-Path $Context.Root ([string]$exception.sourcePath)
        [xml]$document = Get-Content -Raw -LiteralPath $baselinePath -Encoding utf8
        $entryCount += @($document.SelectNodes("//*[local-name()='ID']")).Count
    }
    return [pscustomobject]@{
        EntryCount = $entryCount
        ExceptionIds = @($exceptions | ForEach-Object { [string]$_.id })
        Expiries = @($exceptions | ForEach-Object { [string]$_.expires } | Sort-Object -Unique)
    }
}

function Get-GradleReportDiagnostics {
    param([Parameter(Mandatory)][string]$ReportPath)

    return @(
        Get-Content -LiteralPath $ReportPath -Encoding utf8 |
            Where-Object { $_ -match '^(?i:warning|warn):\s+' } |
            ForEach-Object { $_.Trim() } |
            Sort-Object -Unique
    )
}

function Get-AnalyzerFindingPathText {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string]$Path
    )

    try {
        $fullPath = [IO.Path]::GetFullPath($Path)
        $rootPath = [IO.Path]::GetFullPath($Context.Root).TrimEnd('\', '/')
        if ($fullPath.StartsWith($rootPath + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
            return Get-RelativePathText -BasePath $Context.Root -Path $fullPath
        }
    }
    catch {
        # Raportin polku voi olla jo valmiiksi suhteellinen.
    }
    return $Path
}

function Write-StaticAnalysisResultReport {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string]$ReportPath,
        [Parameter(Mandatory)][ValidateSet("Ktlint", "Detekt")][string]$Kind,
        [Parameter(Mandatory)][string]$CommandText,
        [Parameter(Mandatory)][string]$SnapshotReportName,
        [string[]]$SourceReports = @(),
        [object[]]$Findings = @(),
        [string[]]$InvalidDetails = @(),
        [int]$NativeExitCode = 0,
        $BaselineSummary = $null
    )

    $title = $Kind.ToLowerInvariant()
    Write-ReportHeader -Path $ReportPath -Title $title -Context $Context -CommandText $CommandText
    Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value @(
        "Raw Gradle log: $SnapshotReportName"
        "Native Gradle exit code: $NativeExitCode"
        ""
        "== authoritative $Kind reports =="
    )
    if ($SourceReports.Count -eq 0) {
        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value "ERROR: no current-run $Kind machine report was found."
    }
    else {
        foreach ($sourceReport in $SourceReports) {
            Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value "Source: $(Get-RelativePathText -BasePath $Context.Root -Path $sourceReport)"
        }
    }
    Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value @(
        ""
        "== $Kind result =="
        "Parsed findings: $($Findings.Count)"
    )
    if ($Kind -eq "Detekt" -and $null -ne $BaselineSummary) {
        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value @(
            "Configured baseline entries: $($BaselineSummary.EntryCount)"
            "Baseline exception IDs: $(@($BaselineSummary.ExceptionIds) -join ', ')"
            "Baseline expiries: $(@($BaselineSummary.Expiries) -join ', ')"
        )
    }
    foreach ($finding in $Findings) {
        $findingPath = Get-AnalyzerFindingPathText -Context $Context -Path ([string]$finding.Path)
        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value (
            "{0}:{1}:{2}: {3}: {4}" -f $findingPath, $finding.Line, $finding.Column, $finding.RuleId, $finding.Message
        )
    }
    foreach ($invalidDetail in $InvalidDetails) {
        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value "ERROR: REPORT_INVALID: $invalidDetail"
    }
}

function Invoke-SharedGradleTaskReports {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string[]]$Task,
        [Parameter(Mandatory)][object[]]$Views,
        [Parameter(Mandatory)][string]$SnapshotReportName,
        [Parameter(Mandatory)][string]$SnapshotTitle,
        [string[]]$ExtraArguments = @(),
        [hashtable]$Environment = @{}
    )

    $tasks = @(
        $Task |
            Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } |
            Select-Object -Unique
    )
    if ($tasks.Count -eq 0) {
        throw "CONFIG_INVALID: shared Gradle report requires at least one task."
    }
    if ($Views.Count -eq 0) {
        throw "CONFIG_INVALID: shared Gradle report requires at least one view."
    }
    foreach ($view in $Views) {
        if (
            [string]::IsNullOrWhiteSpace([string]$view.ReportName) -or
            [string]::IsNullOrWhiteSpace([string]$view.Title) -or
            [string]$view.Kind -notin @("Ktlint", "Detekt")
        ) {
            throw "CONFIG_INVALID: shared Gradle report view requires ReportName, Title, and Kind."
        }
        Clear-StaticAnalysisReports -Context $Context -Kind ([string]$view.Kind)
    }

    $gradle = Get-GradleExecutable -Context $Context
    $snapshotPath = Join-Path $Context.ReportsDir $SnapshotReportName
    $args = @("--no-daemon") + $tasks + @("--continue", "--console=plain") + $ExtraArguments
    $commandText = Join-CommandText -Executable $gradle -Arguments $args
    $runStartedAt = [DateTime]::UtcNow
    $code = Invoke-NativeReport `
        -Executable $gradle `
        -Arguments $args `
        -WorkingDirectory $Context.Root `
        -ReportPath $snapshotPath `
        -Title $SnapshotTitle `
        -Context $Context `
        -Environment $Environment
    if (-not (Test-Path -LiteralPath $snapshotPath -PathType Leaf)) {
        throw "REPORT_MISSING: shared Gradle snapshot '$SnapshotReportName' was not created."
    }

    $results = @()
    $hasAnalyzerFindings = $false
    foreach ($view in $Views) {
        $kind = [string]$view.Kind
        $sourceReports = @(Find-StaticAnalysisReports -Context $Context -Kind $kind -StartedAfter $runStartedAt.AddSeconds(-2))
        $findings = @()
        $invalidDetails = @()
        foreach ($sourceReport in $sourceReports) {
            $parsed = if ($kind -eq "Ktlint") {
                if (
                    $Context.Config.PSObject.Properties.Name -contains "KtlintReportFormat" -and
                    [string]$Context.Config.KtlintReportFormat -eq "detekt-checkstyle"
                ) {
                    Read-DetektCheckstyleFindings -ReportPath $sourceReport
                }
                else {
                    Read-KtlintPlainFindings -ReportPath $sourceReport
                }
            }
            else {
                Read-DetektCheckstyleFindings -ReportPath $sourceReport
            }
            if (-not $parsed.Valid) {
                $invalidDetails += "$sourceReport is not a valid $kind report."
                if ($parsed.PSObject.Properties.Name -contains "InvalidLines") {
                    $invalidDetails += @($parsed.InvalidLines | ForEach-Object { "unrecognized line: $_" })
                }
                continue
            }
            $findings += @($parsed.Findings)
        }
        $findings = @(Select-UniqueStaticAnalysisFindings -Findings $findings)
        $baselineSummary = if ($kind -eq "Detekt") { Get-DetektBaselineSummary -Context $Context } else { $null }
        $viewPath = Join-Path $Context.ReportsDir ([string]$view.ReportName)
        Write-StaticAnalysisResultReport `
            -Context $Context `
            -ReportPath $viewPath `
            -Kind $kind `
            -CommandText $commandText `
            -SnapshotReportName $SnapshotReportName `
            -SourceReports $sourceReports `
            -Findings $findings `
            -InvalidDetails $invalidDetails `
            -NativeExitCode $code `
            -BaselineSummary $baselineSummary

        $reportValid = $sourceReports.Count -gt 0 -and $invalidDetails.Count -eq 0
        $state = if (-not $reportValid) { "ERROR" } elseif ($findings.Count -gt 0) { "FINDINGS" } else { "CLEAN" }
        $reasonCode = if (-not $reportValid) {
            if ($sourceReports.Count -eq 0) { "REPORT_MISSING" } else { "REPORT_INVALID" }
        }
        elseif ($findings.Count -gt 0) {
            "FINDINGS_PRESENT"
        }
        else {
            "CLEAN"
        }
        if ($findings.Count -gt 0) {
            $hasAnalyzerFindings = $true
        }
        $suppressionCount = if ($null -ne $baselineSummary) { [int]$baselineSummary.EntryCount } else { 0 }
        $detail = "reports $($sourceReports.Count); findings $($findings.Count)"
        if ($suppressionCount -gt 0) {
            $detail += "; baseline entries $suppressionCount"
        }
        $viewTasks = if ($view.PSObject.Properties.Name -contains "Tasks") { @($view.Tasks) } else { @($tasks) }
        $results += New-CheckResult `
            -Name ([string]$view.Title) `
            -Report $viewPath `
            -ExitCode $code `
            -State $state `
            -ReasonCode $reasonCode `
            -FindingCount $findings.Count `
            -SuppressionCount $suppressionCount `
            -Detail $detail `
            -Scope $viewTasks
    }

    $diagnostics = @(Get-GradleReportDiagnostics -ReportPath $snapshotPath)
    $timedOut = $null -ne $script:LastManagedProcessResult -and $script:LastManagedProcessResult.TimedOut
    $technicalFailure = $code -ne 0 -and (Test-GradleReportHasTechnicalFailure -ReportPath $snapshotPath)
    $inconsistentExit = $code -ne 0 -and -not $hasAnalyzerFindings -and -not $technicalFailure -and -not $timedOut
    if ($diagnostics.Count -gt 0 -or $technicalFailure -or $inconsistentExit -or $timedOut) {
        $executionState = if ($technicalFailure -or $inconsistentExit -or $timedOut) { "ERROR" } else { "CLEAN" }
        $executionReason = if ($timedOut) {
            "TIMEOUT"
        }
        elseif ($technicalFailure) {
            "TOOL_ERROR"
        }
        elseif ($inconsistentExit) {
            "REPORT_INCONSISTENT"
        }
        else {
            "TOOL_DIAGNOSTICS"
        }
        if ($diagnostics.Count -gt 0) {
            Add-Content -LiteralPath $snapshotPath -Encoding utf8 -Value @("", "== toolchain diagnostics ==", @($diagnostics))
        }
        $results += New-CheckResult `
            -Name "code quality gradle" `
            -Report $snapshotPath `
            -ExitCode $code `
            -State $executionState `
            -ReasonCode $executionReason `
            -Required ($executionState -eq "ERROR") `
            -DiagnosticCount $diagnostics.Count `
            -Detail "toolchain diagnostics $($diagnostics.Count)" `
            -Tool "gradle-wrapper" `
            -Scope $tasks
    }
    return $results
}

function Invoke-GradleTaskReport {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string[]]$Task,
        [Parameter(Mandatory)][string]$ReportName,
        [Parameter(Mandatory)][string]$Title,
        [string[]]$ExtraArguments = @(),
        [hashtable]$Environment = @{},
        [ValidateSet("None", "HighRisk", "GoogleSecurity")][string]$LintFindingPolicy = "None",
        [ValidateSet("None", "Ktlint", "Detekt")][string]$StaticAnalysisFindingPolicy = "None"
    )

    $gradle = Get-GradleExecutable -Context $Context
    $reportPath = Join-Path $Context.ReportsDir $ReportName
    $args = @("--no-daemon") + @($Task) + @("--console=plain") + $ExtraArguments
    $lintRunStartedAt = $null
    if ($LintFindingPolicy -ne "None") {
        Clear-AndroidLintTextReports -Context $Context
        Clear-AndroidLintXmlReports -Context $Context
        $lintRunStartedAt = [DateTime]::UtcNow
    }
    $code = Invoke-NativeReport -Executable $gradle -Arguments $args -WorkingDirectory $Context.Root -ReportPath $reportPath -Title $Title -Context $Context -Environment $Environment
    $nativeCode = $code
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
    if (
        $StaticAnalysisFindingPolicy -ne "None" -and
        $code -ne 0 -and
        -not ($null -ne $script:LastManagedProcessResult -and $script:LastManagedProcessResult.TimedOut)
    ) {
        $reportText = Get-Content -Raw -LiteralPath $reportPath
        $hasTechnicalFailure = Test-GradleReportHasTechnicalFailure -ReportPath $reportPath
        $hasFindings = switch ($StaticAnalysisFindingPolicy) {
            "Ktlint" {
                $reportText -match '(?i)KtLint found code style violations|Lint errors found in the listed files above'
                break
            }
            "Detekt" {
                $reportText -match '(?i)Analysis failed with \d+ (?:weighted )?issues?'
                break
            }
            default { $false }
        }
        if ($hasFindings -and -not $hasTechnicalFailure) {
            $code = 1
            $state = "FINDINGS"
            $reasonCode = "FINDINGS_PRESENT"
        }
    }
    if ($LintFindingPolicy -ne "None") {
        $lintTextReportPaths = @(Find-AndroidLintTextReports -Context $Context -StartedAfter $lintRunStartedAt.AddSeconds(-2))
        $lintXmlReportPaths = @(Find-AndroidLintXmlReports -Context $Context -StartedAfter $lintRunStartedAt.AddSeconds(-2))
        $lintFindings = @()
        $lintReportValid = $lintXmlReportPaths.Count -gt 0
        foreach ($lintReportPath in $lintXmlReportPaths) {
            try {
                $lintFindings += @(Read-AndroidLintXmlFindings -ReportPath $lintReportPath)
            }
            catch {
                $lintReportValid = $false
            }
        }
        $lintFindings = @(Select-UniqueAndroidLintFindings -Findings $lintFindings)
        $expectedLintReports = [Math]::Max(1, @($Task).Count)
        if ($lintXmlReportPaths.Count -lt $expectedLintReports) {
            $lintReportValid = $false
        }

        $blockingFindings = @(Get-AndroidLintBlockingFindings -Findings $lintFindings -Policy $LintFindingPolicy)
        if ($code -ne 0 -and $lintReportValid) {
            $reportText = Get-Content -Raw -LiteralPath $reportPath
            $lintCompletedWithFindings =
                $reportText -match '(?i)Lint found \d+ errors?(?: and \d+ warnings?)?'
            if ($lintCompletedWithFindings -and -not (Test-GradleReportHasTechnicalFailure -ReportPath $reportPath)) {
                $code = 0
                $state = "CLEAN"
                $reasonCode = "CLEAN"
            }
        }
        Add-AndroidLintReportDetails `
            -Context $Context `
            -ReportPath $reportPath `
            -LintXmlReportPaths $lintXmlReportPaths `
            -LintReportPaths $lintTextReportPaths `
            -Findings $lintFindings `
            -BlockingFindings $blockingFindings `
            -Policy $LintFindingPolicy
        $diagnostics = @(Get-GradleReportDiagnostics -ReportPath $reportPath)
        if ($diagnostics.Count -gt 0) {
            Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @("", "== toolchain diagnostics ==", @($diagnostics))
        }
        $advisoryCount = [Math]::Max(0, $lintFindings.Count - $blockingFindings.Count)
        if ($code -eq 0 -and -not $lintReportValid) {
            $code = 2
            $state = "ERROR"
            $reasonCode = if ($lintXmlReportPaths.Count -eq 0) { "REPORT_MISSING" } else { "REPORT_INVALID" }
        }
        elseif ($blockingFindings.Count -gt 0 -and $code -eq 0) {
            $code = 1
            $state = "FINDINGS"
            $reasonCode = "FINDINGS_PRESENT"
        }
    }

    $findingCount = if ($LintFindingPolicy -ne "None") { @($lintFindings).Count } else { 0 }
    $diagnosticCount = if ($LintFindingPolicy -ne "None") { @($diagnostics).Count } else { 0 }
    $detail = if ($LintFindingPolicy -ne "None") {
        "tasks $(@($Task) -join ', '); findings $findingCount; toolchain diagnostics $diagnosticCount"
    }
    else {
        ""
    }
    return New-CheckResult `
        -Name $Title `
        -Report $reportPath `
        -ExitCode $code `
        -NativeExitCode $nativeCode `
        -AdvisoryCount $advisoryCount `
        -FindingCount $findingCount `
        -DiagnosticCount $diagnosticCount `
        -Detail $detail `
        -State $state `
        -ReasonCode $reasonCode `
        -Scope @($Task)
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

function Get-AndroidLintXmlReportCandidates {
    param([Parameter(Mandatory)]$Context)

    $candidates = @()
    $modules = if ($Context.Config.PSObject.Properties.Name -contains "Modules") {
        @($Context.Config.Modules | Where-Object { $_.Kind -in @("android-application", "android-library", "android-test") })
    }
    else {
        @($Context.Config.ApplicationModules)
    }
    foreach ($module in $modules) {
        $searchRoot = Join-Path $module.AbsolutePath "build\reports"
        if (Test-Path -LiteralPath $searchRoot -PathType Container) {
            $candidates += Get-ChildItem -LiteralPath $searchRoot -Recurse -File -Filter "lint-results-*.xml" -ErrorAction SilentlyContinue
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

function Clear-AndroidLintXmlReports {
    param([Parameter(Mandatory)]$Context)

    foreach ($candidate in Get-AndroidLintXmlReportCandidates -Context $Context) {
        $relative = Get-RelativePathText -BasePath $Context.Root -Path $candidate.FullName
        if ($relative -notmatch '(^|[\\/])build[\\/]') {
            throw "REPORT_PATH_INVALID: refusing to remove non-build lint XML report '$relative'."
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

function Find-AndroidLintXmlReports {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][DateTime]$StartedAfter
    )

    foreach ($attempt in 1..5) {
        $candidates = @(
            Get-AndroidLintXmlReportCandidates -Context $Context |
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

function Read-AndroidLintXmlFindings {
    param([Parameter(Mandatory)][string]$ReportPath)

    if (-not (Test-Path -LiteralPath $ReportPath -PathType Leaf)) {
        throw "REPORT_INVALID: Android Lint XML -raportti puuttuu."
    }
    try {
        $document = [xml](Get-Content -Raw -LiteralPath $ReportPath -Encoding utf8)
    }
    catch {
        throw "REPORT_INVALID: Android Lint XML ei ole validia XML:ää."
    }
    if ($null -eq $document.DocumentElement -or $document.DocumentElement.LocalName -ne "issues") {
        throw "REPORT_INVALID: Android Lint XML:n juurielementti ei ole issues."
    }
    $format = [string]$document.DocumentElement.GetAttribute("format")
    $formatNumber = 0
    if ([string]::IsNullOrWhiteSpace($format) -or -not [int]::TryParse($format, [ref]$formatNumber) -or $formatNumber -lt 1) {
        throw "REPORT_INVALID: Android Lint XML:n format-attribuutti puuttuu tai on tuntematon."
    }

    $findings = @()
    foreach ($issue in @($document.SelectNodes("/*[local-name()='issues']/*[local-name()='issue']"))) {
        $issueId = [string]$issue.GetAttribute("id")
        $severity = [string]$issue.GetAttribute("severity")
        $message = [string]$issue.GetAttribute("message")
        $location = @($issue.SelectNodes("./*[local-name()='location']")) | Select-Object -First 1
        if (
            [string]::IsNullOrWhiteSpace($issueId) -or
            $severity -notin @("Warning", "Error", "Fatal", "Information", "Ignore") -or
            [string]::IsNullOrWhiteSpace($message) -or
            $null -eq $location -or
            [string]::IsNullOrWhiteSpace([string]$location.GetAttribute("file"))
        ) {
            throw "REPORT_INVALID: Android Lint XML sisältää tuntemattoman issue-skeeman."
        }
        $line = 0
        $lineText = [string]$location.GetAttribute("line")
        if (-not [string]::IsNullOrWhiteSpace($lineText) -and -not [int]::TryParse($lineText, [ref]$line)) {
            throw "REPORT_INVALID: Android Lint XML sisältää virheellisen rivinumeron."
        }
        $findings += [pscustomobject]@{
            Path = [string]$location.GetAttribute("file")
            Line = $line
            Severity = if ($severity -eq "Fatal") { "Error" } else { $severity }
            Message = $message
            IssueId = $issueId
        }
    }
    return @($findings)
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

    $findings = @(Read-AndroidLintFindings -ReportPath $ReportPath)
    $issueLineCount = [regex]::Matches($text, '(?m)\[[A-Za-z0-9_]+\]\s*$').Count
    if ($issueLineCount -ne $findings.Count) {
        return $false
    }

    $summaries = @([regex]::Matches($text, '(?im)\b(?<Errors>\d+)\s+errors?,\s+(?<Warnings>\d+)\s+warnings?\b'))
    if ($summaries.Count -gt 1) {
        return $false
    }
    if ($summaries.Count -eq 1) {
        $reportedCount =
            [int]$summaries[0].Groups["Errors"].Value +
            [int]$summaries[0].Groups["Warnings"].Value
        return $reportedCount -eq $findings.Count
    }

    return $findings.Count -eq 0 -and $text -match '(?im)\bno issues found\b'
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

function Select-UniqueAndroidLintFindings {
    param([object[]]$Findings = @())

    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $uniqueFindings = @()
    foreach ($finding in $Findings) {
        $keyParts =
            [string[]]@(
                ([string]$finding.Path).Replace("/", "\").Trim(),
                [string]$finding.Line,
                [string]$finding.Severity,
                ([string]$finding.Message).Trim(),
                ([string]$finding.IssueId).Trim()
            )
        $key = [string]::Join([char]0x1F, $keyParts)
        if ($seen.Add($key)) {
            $uniqueFindings += $finding
        }
    }

    return @($uniqueFindings)
}

function Test-GradleReportHasTechnicalFailure {
    param([Parameter(Mandatory)][string]$ReportPath)

    $reportText = Get-Content -Raw -LiteralPath $ReportPath
    return $reportText -match '(?i)Dependency verification failed|Could not resolve|Could not compile|Configuration cache state could not be cached|Gradle build daemon disappeared|Run failed with \d+ invalid config properties|Property .+ (?:is misspelled or does not exist|does not exist)'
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
            $policyIssueSet.Contains($_.IssueId) -or
                ($Policy -eq "HighRisk" -and $_.Severity -eq "Error")
        }
    )
}

function Add-AndroidLintReportDetails {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string]$ReportPath,
        [string[]]$LintXmlReportPaths = @(),
        [string[]]$LintReportPaths = @(),
        [object[]]$Findings = @(),
        [object[]]$BlockingFindings = @(),
        [Parameter(Mandatory)][string]$Policy
    )

    Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value @("", "== Android lint authoritative XML ==")
    if ($LintXmlReportPaths.Count -eq 0) {
        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value "ERROR: current-run Android lint XML report was not found under declared Android module build reports."
    }
    else {
        foreach ($lintXmlReportPath in $LintXmlReportPaths) {
            Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value "Source: $(Get-RelativePathText -BasePath $Context.Root -Path $lintXmlReportPath)"
        }
    }

    Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value @("", "== Android lint text evidence ==")
    if ($LintReportPaths.Count -eq 0) {
        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value "INFO: optional current-run Android lint text report was not found."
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

function Remove-GradleComments {
    param([AllowEmptyString()][string]$Text)

    $withoutBlockComments = [regex]::Replace($Text, '(?s)/\*.*?\*/', '')
    return [regex]::Replace($withoutBlockComments, '(?m)//.*$', '')
}

function Test-GoogleAndroidSecurityLintConfigured {
    param([Parameter(Mandatory)]$Context)

    $catalogPath = Join-Path $Context.Root "gradle\libs.versions.toml"
    $catalogText = if (Test-Path -LiteralPath $catalogPath -PathType Leaf) {
        Remove-GradleComments -Text (Get-Content -Raw -LiteralPath $catalogPath -Encoding utf8)
    }
    else {
        ""
    }
    $googleLintAliases = @(
        [regex]::Matches(
            $catalogText,
            '(?m)^\s*(?<Alias>[A-Za-z0-9_.-]+)\s*=\s*\{[^\r\n]*\bmodule\s*=\s*["'']com\.android\.security\.lint:lint["'']'
        ) |
            ForEach-Object { $_.Groups["Alias"].Value -replace '[-_]', '.' }
    )

    foreach ($module in @($Context.Config.ApplicationModules)) {
        $buildText = Remove-GradleComments -Text (Get-Content -Raw -LiteralPath $module.BuildFile -Encoding utf8)
        if ($buildText -match '(?s)\blintChecks\s*(?:\(\s*|\s+)["'']com\.android\.security\.lint:lint:[^"'']+["'']') {
            return $true
        }
        foreach ($alias in $googleLintAliases) {
            $escapedAlias = [regex]::Escape($alias)
            if ($buildText -match "(?s)\blintChecks\s*\(\s*libs\.$escapedAlias\s*\)") {
                return $true
            }
        }
    }

    return $false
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
        [int]$SuppressedCount = 0,
        [int]$AdvisoryCount = 0
    )

    return [pscustomobject]@{
        Valid = $Valid
        FindingCount = $FindingCount
        RawFindingCount = $FindingCount + $SuppressedCount
        ErrorCount = $ErrorCount
        SuppressedCount = $SuppressedCount
        AdvisoryCount = $AdvisoryCount
    }
}

function Convert-SemgrepJsonToText {
    param(
        [Parameter(Mandatory)][string]$RawJsonPath,
        [Parameter(Mandatory)][string]$JsonPath,
        [Parameter(Mandatory)][string]$TextPath,
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$Root
    )

    try {
        if (-not (Test-Path -LiteralPath $RawJsonPath -PathType Leaf)) {
            throw "SEMGREP_REPORT_MISSING"
        }
        $data = Get-Content -Raw -Encoding utf8 -LiteralPath $RawJsonPath | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $data.PSObject.Properties["results"] -or $null -eq $data.PSObject.Properties["errors"]) {
            throw "SEMGREP_REPORT_INVALID"
        }

        $results = @(ConvertTo-SafeSemgrepResults -Findings @($data.results) -Root $Root)
        $errors = @($data.errors)
        $lines = @("== $Title ==")
        if ($results.Count -eq 0) {
            $lines += "Ei loydoksia."
        } else {
            $lines += "Loydoksia: $($results.Count)"
            foreach ($item in $results) {
                $lines += "- $($item.path):$($item.startLine) [$($item.ruleId)] id=$($item.id)"
            }
        }
        if ($errors.Count -gt 0) {
            $lines += "Skannausvirheita: $($errors.Count)"
        }
        $lines += "JSON: $([IO.Path]::GetFileName($JsonPath))"
        $safeEnvelope = [ordered]@{
            schemaVersion = 1
            valid = $true
            errorCount = $errors.Count
            results = @($results)
        }
        Set-Content -LiteralPath $JsonPath -Encoding utf8 -Value ($safeEnvelope | ConvertTo-Json -Depth 6)
        Add-Content -LiteralPath $TextPath -Encoding utf8 -Value $lines
        $lines | ForEach-Object { Write-Host $_ }
        return New-JsonScanSummary -Valid $true -FindingCount $results.Count -ErrorCount $errors.Count
    }
    catch {
        $safeEnvelope = [ordered]@{
            schemaVersion = 1
            valid = $false
            errorCount = 1
            results = @()
        }
        Set-Content -LiteralPath $JsonPath -Encoding utf8 -Value ($safeEnvelope | ConvertTo-Json -Depth 4)
        Add-Content -LiteralPath $TextPath -Encoding utf8 -Value "ERROR: Semgrep-raporttia ei voitu käsitellä turvallisesti."
        return New-JsonScanSummary -Valid $false -FindingCount 0 -ErrorCount 1
    }
}

function ConvertTo-SafeSemgrepResults {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Findings,
        [Parameter(Mandatory)][string]$Root
    )

    $safe = @()
    foreach ($finding in $Findings) {
        if (
            $null -eq $finding -or
            [string]::IsNullOrWhiteSpace([string]$finding.check_id) -or
            [string]::IsNullOrWhiteSpace([string]$finding.path) -or
            $null -eq $finding.start -or
            $null -eq $finding.start.line
        ) {
            throw "SEMGREP_REPORT_INVALID"
        }

        $path = [string]$finding.path
        if ([IO.Path]::IsPathRooted($path)) {
            $relative = Get-RelativePathText -BasePath $Root -Path $path
            $path = if ($relative -match '^\.\.([\\/]|$)') { "<outside-project>" } else { $relative }
        }
        $startLine = [int]$finding.start.line
        $endLine = if ($null -ne $finding.end -and $null -ne $finding.end.line) {
            [int]$finding.end.line
        }
        else {
            $startLine
        }
        $ruleId = [string]$finding.check_id
        $id = Get-SafeFindingId -Value "$ruleId|$path|$startLine|$endLine"
        $safe += [pscustomobject][ordered]@{
            schemaVersion = 1
            id = $id
            ruleId = $ruleId
            path = $path
            startLine = $startLine
            endLine = $endLine
        }
    }
    return @($safe)
}

function Invoke-SemgrepScan {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string[]]$ConfigArgs,
        [Parameter(Mandatory)][string]$ReportName,
        [Parameter(Mandatory)][string]$JsonReportName,
        [switch]$ComprehensiveSecretScope
    )

    try {
        $semgrepExecutable = Resolve-LockedToolExecutable -Id 'semgrep'
    }
    catch {
        return New-SkipResult -Context $Context -Name $Name -ReportName $ReportName -Reason $_.Exception.Message -InstallCommand "tools\Install-AndroidCheckTools.ps1 -PlanOnly"
    }

    $reportPath = Join-Path $Context.ReportsDir $ReportName
    $jsonPath = Join-Path $Context.ReportsDir $JsonReportName
    $rawDirectory = Get-AndroidCheckToolDirectory -Context $Context -ToolName "semgrep"
    New-Item -ItemType Directory -Force -Path $rawDirectory | Out-Null
    $rawJsonPath = Join-Path $rawDirectory (".semgrep-raw-{0}.json" -f [guid]::NewGuid().ToString("N"))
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
    if ($ComprehensiveSecretScope) {
        $args += @(
            "--no-git-ignore",
            "--exclude", ".git",
            "--exclude", ".gradle",
            "--exclude", "build",
            "--exclude", "reports",
            "--exclude", ".superpowers",
            "--exclude", "gradle/verification-metadata.xml",
            "--exclude", "dependency-check-data",
            "--exclude", ".deepsec/data",
            "--exclude", ".deepsec/node_modules",
            "--exclude", "node_modules"
        )
    }
    else {
        $args += @(
            "--exclude", ".gradle",
            "--exclude", ".idea",
            "--exclude", ".vs",
            "--exclude", "app/build",
            "--exclude", "baselineprofile/build",
            "--exclude", "build",
            "--exclude", "reports"
        )
    }
    $args += @(
        "--disable-version-check",
        "--output", $rawJsonPath,
        "."
    )

    Ensure-ReportsDir -Context $Context
    Write-ReportHeader -Path $reportPath -Title $Name -Context $Context -CommandText (Join-CommandText -Executable $semgrepExecutable -Arguments $args)
    $processResult = $null
    try {
        $processResult = Invoke-ManagedProcess `
            -Executable $semgrepExecutable `
            -Arguments $args `
            -WorkingDirectory $Context.Root `
            -Environment (Get-NativeProcessEnvironment) `
            -TimeoutSeconds 900
        $semgrepSummary = Convert-SemgrepJsonToText `
            -RawJsonPath $rawJsonPath `
            -JsonPath $jsonPath `
            -TextPath $reportPath `
            -Title $Name `
            -Root $Context.Root
    }
    catch {
        $semgrepSummary = Convert-SemgrepJsonToText `
            -RawJsonPath $rawJsonPath `
            -JsonPath $jsonPath `
            -TextPath $reportPath `
            -Title $Name `
            -Root $Context.Root
    }
    finally {
        if (Test-Path -LiteralPath $rawJsonPath) {
            Remove-Item -LiteralPath $rawJsonPath -Force
        }
    }
    if ($ComprehensiveSecretScope) {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            "Scope: Git-ignored project source included; Semgrep-unsupported source binaries and archives are covered by Gitleaks and TruffleHog"
            "Excluded: $(Get-SecretScanExclusionSummary)"
        )
    }
    if ($null -eq $processResult) {
        return New-CheckResult -Name $Name -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "TOOL_ERROR"
    }
    if ($processResult.TimedOut) {
        return New-CheckResult -Name $Name -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "TIMEOUT"
    }
    if (-not $semgrepSummary.Valid) {
        return New-CheckResult -Name $Name -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "REPORT_INVALID"
    }
    if ($semgrepSummary.ErrorCount -gt 0) {
        return New-CheckResult -Name $Name -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "TOOL_ERROR"
    }
    if ($processResult.ExitCode -notin @(0, 1)) {
        return New-CheckResult -Name $Name -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "TOOL_ERROR"
    }
    if ($semgrepSummary.FindingCount -gt 0) {
        return New-CheckResult -Name $Name -Report $reportPath -ExitCode ([int]$processResult.ExitCode) -State "FINDINGS" -ReasonCode "FINDINGS_PRESENT"
    }
    if ($processResult.ExitCode -eq 1) {
        return New-CheckResult -Name $Name -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "REPORT_INCONSISTENT"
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

function Get-TextSha256 {
    param([AllowEmptyString()][string]$Text = "")

    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
        return ([BitConverter]::ToString($sha256.ComputeHash($bytes))).Replace("-", "").ToLowerInvariant()
    }
    finally {
        $sha256.Dispose()
    }
}

function Invoke-ReadOnlyGitCommand {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string[]]$Arguments,
        [switch]$AllowFailure
    )

    $git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $git) {
        return $null
    }
    $result = Invoke-ManagedProcess `
        -Executable $git.Source `
        -Arguments (@("-C", $Root) + $Arguments) `
        -WorkingDirectory $Root `
        -TimeoutSeconds 60
    if ($result.TimedOut -or ($result.ExitCode -ne 0 -and -not $AllowFailure)) {
        return $null
    }
    return [pscustomobject]@{
        ExitCode = [int]$result.ExitCode
        Output = [string]$result.StandardOutput
    }
}

function Test-LintInputRelativePath {
    param([Parameter(Mandatory)][string]$RelativePath)

    $path = $RelativePath.Replace('\', '/')
    $leaf = [IO.Path]::GetFileName($path)
    $extension = [IO.Path]::GetExtension($leaf).ToLowerInvariant()
    if ($path -match '(^|/)src/' -and $extension -in @(".kt", ".kts", ".java", ".xml", ".aidl", ".properties", ".pro")) {
        return $true
    }
    if ($leaf -in @("build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts", "gradle.properties", ".editorconfig", "lint.xml", "detekt-baseline.xml")) {
        return $true
    }
    if ($path -in @("gradle/libs.versions.toml", "gradle/wrapper/gradle-wrapper.properties")) {
        return $true
    }
    return $path.StartsWith("config/", [StringComparison]::OrdinalIgnoreCase) -and
        $extension -in @(".json", ".yml", ".yaml", ".toml", ".xml")
}

function Get-LintInputPaths {
    param([Parameter(Mandatory)][string]$Root)

    $gitFiles = Invoke-ReadOnlyGitCommand `
        -Root $Root `
        -Arguments @("ls-files", "-z", "--cached", "--others", "--exclude-standard")
    if ($null -ne $gitFiles) {
        return @(
            $gitFiles.Output -split "`0" |
                Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and (Test-LintInputRelativePath -RelativePath $_) } |
                Sort-Object -Unique
        )
    }

    $excludedDirectories = [System.Collections.Generic.HashSet[string]]::new(
        [string[]]@(".git", ".gradle", ".worktrees", "build", "node_modules", "reports"),
        [StringComparer]::OrdinalIgnoreCase
    )
    $pending = [System.Collections.Generic.Stack[string]]::new()
    $pending.Push($Root)
    $paths = @()
    while ($pending.Count -gt 0) {
        $directory = $pending.Pop()
        foreach ($file in Get-ChildItem -LiteralPath $directory -File -ErrorAction SilentlyContinue) {
            $relative = Get-RelativePathText -BasePath $Root -Path $file.FullName
            if (Test-LintInputRelativePath -RelativePath $relative) {
                $paths += $relative
            }
        }
        foreach ($child in Get-ChildItem -LiteralPath $directory -Directory -Force -ErrorAction SilentlyContinue) {
            if (-not $excludedDirectories.Contains($child.Name)) {
                $pending.Push($child.FullName)
            }
        }
    }
    return @($paths | Sort-Object -Unique)
}

function Get-LintCheckSourceState {
    param([Parameter(Mandatory)]$Context)

    $inputPaths = @(Get-LintInputPaths -Root $Context.Root)
    $inputRecords = foreach ($relativePath in $inputPaths) {
        $fullPath = Join-Path $Context.Root $relativePath
        if (Test-Path -LiteralPath $fullPath -PathType Leaf) {
            $hash = (Get-FileHash -LiteralPath $fullPath -Algorithm SHA256).Hash.ToLowerInvariant()
            "$($relativePath.Replace('\', '/'))`0$hash"
        }
    }
    $headResult = Invoke-ReadOnlyGitCommand -Root $Context.Root -Arguments @("rev-parse", "HEAD") -AllowFailure
    $branchResult = Invoke-ReadOnlyGitCommand -Root $Context.Root -Arguments @("symbolic-ref", "--quiet", "--short", "HEAD") -AllowFailure
    $statusResult = Invoke-ReadOnlyGitCommand -Root $Context.Root -Arguments @("status", "--porcelain=v1", "-z", "--untracked-files=all") -AllowFailure
    $statusText = if ($null -ne $statusResult -and $statusResult.ExitCode -eq 0) { $statusResult.Output } else { "" }
    return [pscustomobject][ordered]@{
        capturedAt = [DateTimeOffset]::Now.ToString("o")
        gitHead = if ($null -ne $headResult -and $headResult.ExitCode -eq 0) { $headResult.Output.Trim() } else { "" }
        gitBranch = if ($null -ne $branchResult -and $branchResult.ExitCode -eq 0) { $branchResult.Output.Trim() } else { "DETACHED_OR_UNAVAILABLE" }
        gitDirty = -not [string]::IsNullOrEmpty($statusText)
        gitStatusSha256 = Get-TextSha256 -Text $statusText
        inputFileCount = @($inputRecords).Count
        inputSha256 = Get-TextSha256 -Text (@($inputRecords) -join "`n")
    }
}

function Test-LintCheckSourceStateStable {
    param(
        [Parameter(Mandatory)]$Before,
        [Parameter(Mandatory)]$After
    )

    return (
        [string]$Before.gitHead -eq [string]$After.gitHead -and
        [string]$Before.inputSha256 -eq [string]$After.inputSha256 -and
        [int]$Before.inputFileCount -eq [int]$After.inputFileCount
    )
}

function Add-LintCheckSourceStateResult {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)]$Before,
        [Parameter(Mandatory)]$After
    )

    $stable = Test-LintCheckSourceStateStable -Before $Before -After $After
    $reportPath = Join-Path $Context.ReportsDir "input-state.txt"
    Write-ReportHeader -Path $reportPath -Title "lint-check input stability" -Context $Context -CommandText "lint-check"
    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
        "State: $(if ($stable) { 'STABLE' } else { 'INPUTS_CHANGED' })"
        "Before captured at: $($Before.capturedAt)"
        "After captured at: $($After.capturedAt)"
        "Before HEAD: $($Before.gitHead)"
        "After HEAD: $($After.gitHead)"
        "Before branch: $($Before.gitBranch)"
        "After branch: $($After.gitBranch)"
        "Before dirty: $($Before.gitDirty)"
        "After dirty: $($After.gitDirty)"
        "Before Git status SHA-256: $($Before.gitStatusSha256)"
        "After Git status SHA-256: $($After.gitStatusSha256)"
        "Before input SHA-256: $($Before.inputSha256)"
        "After input SHA-256: $($After.inputSha256)"
        "Before input files: $($Before.inputFileCount)"
        "After input files: $($After.inputFileCount)"
    )
    if (-not $stable) {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "ERROR: INPUTS_CHANGED: lint-check inputs changed during the run."
    }
    return New-CheckResult `
        -Name "lint-check inputs" `
        -Report $reportPath `
        -ExitCode $(if ($stable) { 0 } else { 2 }) `
        -State $(if ($stable) { "CLEAN" } else { "ERROR" }) `
        -ReasonCode $(if ($stable) { "INPUTS_STABLE" } else { "INPUTS_CHANGED" }) `
        -Tool "android-check-runtime" `
        -Detail $(if ($stable) { "stable; $($After.inputFileCount) input files; HEAD and input fingerprint unchanged" } else { "changed during execution; before $($Before.inputFileCount) files; after $($After.inputFileCount) files" }) `
        -Scope @("working-tree lint inputs")
}

function Invoke-LintCheckCommand {
    param(
        [Parameter(Mandatory)]$Context,
        [switch]$Full,
        [switch]$Fresh
    )

    $ktlintTasks = if ($Context.Config.PSObject.Properties.Name -contains 'KtlintTasks') { @($Context.Config.KtlintTasks) } else { @($Context.Config.KtlintTask) }
    $detektTasks = if ($Context.Config.PSObject.Properties.Name -contains 'DetektTasks') { @($Context.Config.DetektTasks) } else { @($Context.Config.DetektTask) }
    $lintTasks = if ($Full) {
        if ($Context.Config.PSObject.Properties.Name -contains 'FullLintTasks') { @($Context.Config.FullLintTasks) } else { @() }
    }
    elseif ($Context.Config.PSObject.Properties.Name -contains 'LintTasks') {
        @($Context.Config.LintTasks)
    }
    else {
        @($Context.Config.LintTask)
    }
    if ($Full -and $lintTasks.Count -eq 0) {
        throw "CONFIG_INVALID: lc -Full requires checks.fullLintTasks in config/android-check.json."
    }
    $freshArguments = @()
    if ($Fresh) {
        $freshArguments = @("--rerun-tasks", "--no-build-cache")
    }
    $results = @()
    if ($ktlintTasks.Count -gt 0 -and $detektTasks.Count -gt 0) {
        $results += Invoke-SharedGradleTaskReports `
            -Context $Context `
            -Task (@($ktlintTasks) + @($detektTasks)) `
            -Views @(
                [pscustomobject]@{ ReportName = "ktlint.txt"; Title = "ktlint"; Kind = "Ktlint"; Tasks = @($ktlintTasks) }
                [pscustomobject]@{ ReportName = "detekt.txt"; Title = "detekt"; Kind = "Detekt"; Tasks = @($detektTasks) }
            ) `
            -SnapshotReportName "code-quality-gradle.txt" `
            -SnapshotTitle "ktlint + detekt" `
            -ExtraArguments $freshArguments
    }
    elseif ($ktlintTasks.Count -gt 0) {
        $results += Invoke-GradleTaskReport -Context $Context -Task $ktlintTasks -ReportName "ktlint.txt" -Title "ktlint" -StaticAnalysisFindingPolicy "Ktlint" -ExtraArguments $freshArguments
    }
    else {
        $results += New-SkipResult -Context $Context -Name "ktlint" -ReportName "ktlint.txt" -Reason "ktlint tasks are not configured for this project." -InstallCommand "Configure checks.ktlintTasks in config/android-check.json." -NotApplicable
    }
    if ($ktlintTasks.Count -eq 0 -and $detektTasks.Count -gt 0) {
        $results += Invoke-GradleTaskReport -Context $Context -Task $detektTasks -ReportName "detekt.txt" -Title "detekt" -StaticAnalysisFindingPolicy "Detekt" -ExtraArguments $freshArguments
    }
    elseif ($detektTasks.Count -eq 0) {
        $results += New-SkipResult -Context $Context -Name "detekt" -ReportName "detekt.txt" -Reason "detekt tasks are not configured for this project." -InstallCommand "Configure checks.detektTasks in config/android-check.json." -NotApplicable
    }
    if ($lintTasks.Count -eq 0) {
        $results += New-CheckResult -Name "android lint" -Report "" -ExitCode 2 -State "ERROR" -ReasonCode "CONFIG_INVALID"
    }
    else {
        $results += Invoke-GradleTaskReport -Context $Context -Task $lintTasks -ReportName "lint.txt" -Title "android lint" -LintFindingPolicy "HighRisk" -ExtraArguments $freshArguments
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
    $targets = @(Get-GradleDependencyTargets -Context $Context)
    Write-ReportHeader -Path $reportPath -Title "gradle dependency verification" -Context $Context -CommandText "gradlew <required-module>:dependencies"
    foreach ($target in $targets) {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "== $($target.Module) / $($target.Configuration) =="
        try {
            $processResult = Invoke-ManagedProcess `
                -Executable $gradle `
                -Arguments @("--no-daemon", $target.Task, "--configuration", $target.Configuration, "--console=plain") `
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

function Get-GradleDependencyTargets {
    param([Parameter(Mandatory)]$Context)

    $targets = @()
    foreach ($module in Get-RequiredProjectModules -Context $Context) {
        $configurations = if ($module.GradlePath -eq $Context.Config.PrimaryModule.GradlePath) {
            @($Context.Config.GradleDependencyConfigurations)
        }
        elseif (
            $module.PSObject.Properties.Name -contains "Variants" -and
            @($module.Variants).Count -gt 0
        ) {
            @($module.Variants | ForEach-Object { "$($_)RuntimeClasspath" })
        }
        else {
            @("runtimeClasspath")
        }
        foreach ($configuration in $configurations | Sort-Object -Unique) {
            $targets += [pscustomobject]@{
                Module = [string]$module.GradlePath
                Task = "$($module.GradlePath):dependencies"
                Configuration = [string]$configuration
            }
        }
    }
    if ($Context.Config.PSObject.Properties.Name -contains "IncludedBuilds") {
        foreach ($includedBuild in @($Context.Config.IncludedBuilds | Where-Object { $_.Required })) {
            foreach ($task in @($includedBuild.DependencyTasks | Sort-Object -Unique)) {
                $targets += [pscustomobject]@{
                    Module = [string]$includedBuild.RelativePath
                    Task = [string]$task
                    Configuration = "runtimeClasspath"
                }
            }
        }
    }
    return @($targets)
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

    try {
        $processResult = Invoke-ManagedProcess `
            -Executable $Executable `
            -Arguments $Arguments `
            -WorkingDirectory $WorkingDirectory `
            -Environment (Get-NativeProcessEnvironment) `
            -TimeoutSeconds 900
        $filteredCount = 0
        $filteredCount += Add-OsvNativeOutput -ReportPath $ReportPath -Content $processResult.StandardOutput
        $filteredCount += Add-OsvNativeOutput -ReportPath $ReportPath -Content $processResult.StandardError

        return [pscustomobject]@{
            ExitCode = if ($processResult.TimedOut) { 2 } else { [int]$processResult.ExitCode }
            FilteredCount = $filteredCount
            TimedOut = [bool]$processResult.TimedOut
        }
    }
    catch {
        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value $_.Exception.Message
        return [pscustomobject]@{
            ExitCode = 2
            FilteredCount = 0
            TimedOut = $false
        }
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

    $results = if ($null -eq $json.results) { @() } else { @($json.results) }
    $resultCount = $results.Count
    $sourcePaths = [System.Collections.Generic.List[string]]::new()
    $packageCount = 0
    $findingCount = 0

    foreach ($result in $results) {
        if (
            $null -ne $result -and
            $null -ne $result.PSObject.Properties["source"] -and
            $null -ne $result.source -and
            $null -ne $result.source.PSObject.Properties["path"] -and
            -not [string]::IsNullOrWhiteSpace([string]$result.source.path)
        ) {
            $sourcePaths.Add([string]$result.source.path)
        }
        foreach ($package in @($result.packages)) {
            $packageCount++
            $groups = @($package.groups | Where-Object { $null -ne $_ })
            if ($groups.Count -gt 0) {
                $findingCount += $groups.Count
            } else {
                $findingCount += @($package.vulnerabilities | Where-Object { $null -ne $_ }).Count
            }
        }
    }

    return [pscustomobject]@{
        ResultCount = $resultCount
        SourcePaths = @($sourcePaths | Sort-Object -Unique)
        PackageCount = $packageCount
        FindingCount = $findingCount
    }
}

function Get-OsvFindingRecords {
    param([Parameter(Mandatory)][string]$JsonPath)

    if (-not (Test-Path -LiteralPath $JsonPath -PathType Leaf)) {
        throw "OSV JSON -raportti puuttuu: $JsonPath"
    }

    $json = Get-Content -Raw -Encoding utf8 -LiteralPath $JsonPath | ConvertFrom-Json
    if ($null -eq $json.PSObject.Properties["results"]) {
        throw "OSV JSON -raportista puuttuu results-kentta: $JsonPath"
    }

    $records = [System.Collections.Generic.List[object]]::new()
    $results = if ($null -eq $json.results) { @() } else { @($json.results) }
    foreach ($result in $results) {
        $sourcePath = "<unknown-source>"
        if (
            $null -ne $result -and
            $null -ne $result.PSObject.Properties["source"] -and
            $null -ne $result.source -and
            $null -ne $result.source.PSObject.Properties["path"] -and
            -not [string]::IsNullOrWhiteSpace([string]$result.source.path)
        ) {
            $sourcePath = [string]$result.source.path
        }

        foreach ($packageEntry in @($result.packages)) {
            $packageName = "<unknown-package>"
            $packageVersion = "<unknown-version>"
            $ecosystem = "<unknown-ecosystem>"
            if ($null -ne $packageEntry -and $null -ne $packageEntry.PSObject.Properties["package"] -and $null -ne $packageEntry.package) {
                if ($null -ne $packageEntry.package.PSObject.Properties["name"] -and -not [string]::IsNullOrWhiteSpace([string]$packageEntry.package.name)) {
                    $packageName = [string]$packageEntry.package.name
                }
                if ($null -ne $packageEntry.package.PSObject.Properties["version"] -and -not [string]::IsNullOrWhiteSpace([string]$packageEntry.package.version)) {
                    $packageVersion = [string]$packageEntry.package.version
                }
                if ($null -ne $packageEntry.package.PSObject.Properties["ecosystem"] -and -not [string]::IsNullOrWhiteSpace([string]$packageEntry.package.ecosystem)) {
                    $ecosystem = [string]$packageEntry.package.ecosystem
                }
            }

            $groups = @($packageEntry.groups | Where-Object { $null -ne $_ })
            if ($groups.Count -gt 0) {
                foreach ($group in $groups) {
                    $ids = @(
                        @($group.ids) |
                            ForEach-Object { [string]$_ } |
                            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
                            Sort-Object -Unique
                    )
                    $aliases = @(
                        @($group.aliases) |
                            ForEach-Object { [string]$_ } |
                            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
                            Sort-Object -Unique
                    )
                    $allIdentifiers = @($ids + $aliases | Sort-Object -Unique)
                    if ($ids.Count -eq 0) {
                        $ids = @($allIdentifiers)
                    }
                    $identity = @($ids) -join ","
                    $records.Add([pscustomobject]@{
                        Key = "$sourcePath|$packageName|$packageVersion|$ecosystem|$identity"
                        Source = $sourcePath
                        Package = $packageName
                        Version = $packageVersion
                        Ecosystem = $ecosystem
                        Ids = @($ids)
                        AllIdentifiers = @($allIdentifiers)
                    })
                }
                continue
            }

            foreach ($vulnerability in @($packageEntry.vulnerabilities)) {
                if ($null -eq $vulnerability) {
                    continue
                }
                $id = if ($null -ne $vulnerability.PSObject.Properties["id"]) { [string]$vulnerability.id } else { "<unknown-advisory>" }
                $aliases = @(
                    @($vulnerability.aliases) |
                        ForEach-Object { [string]$_ } |
                        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
                )
                $allIdentifiers = @(@($id) + $aliases | Sort-Object -Unique)
                $records.Add([pscustomobject]@{
                    Key = "$sourcePath|$packageName|$packageVersion|$ecosystem|$id"
                    Source = $sourcePath
                    Package = $packageName
                    Version = $packageVersion
                    Ecosystem = $ecosystem
                    Ids = @($id)
                    AllIdentifiers = @($allIdentifiers)
                })
            }
        }
    }

    return @($records)
}

function Get-OsvIgnoredVulnIds {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return @()
    }

    $ids = [System.Collections.Generic.List[string]]::new()
    $insideIgnoredVuln = $false
    foreach ($line in Get-Content -LiteralPath $Path -Encoding utf8) {
        $trimmed = $line.Trim()
        if ($trimmed -match '^\[\[IgnoredVulns\]\]') {
            $insideIgnoredVuln = $true
            continue
        }
        if ($trimmed -match '^\[\[') {
            $insideIgnoredVuln = $false
            continue
        }
        if (-not $insideIgnoredVuln) {
            continue
        }

        $withoutComment = ($line -replace "\s+#.*$", "").Trim()
        if ($withoutComment -match '^id\s*=\s*"(?<Id>[^"]+)"\s*$') {
            $ids.Add([string]$Matches["Id"])
        }
    }

    return @($ids | Sort-Object -Unique)
}

function Get-OsvSuppressionSummary {
    param(
        [Parameter(Mandatory)][string]$RawJsonPath,
        [Parameter(Mandatory)][string]$FilteredJsonPath,
        [Parameter(Mandatory)][string]$ConfigPath
    )

    $rawRecords = @(Get-OsvFindingRecords -JsonPath $RawJsonPath)
    $filteredRecords = @(Get-OsvFindingRecords -JsonPath $FilteredJsonPath)
    $filteredKeyCounts = @{}
    foreach ($record in $filteredRecords) {
        $key = [string]$record.Key
        if (-not $filteredKeyCounts.ContainsKey($key)) {
            $filteredKeyCounts[$key] = 0
        }
        $filteredKeyCounts[$key] = [int]$filteredKeyCounts[$key] + 1
    }

    $suppressedRecords = [System.Collections.Generic.List[object]]::new()
    foreach ($record in $rawRecords) {
        $key = [string]$record.Key
        if ($filteredKeyCounts.ContainsKey($key) -and [int]$filteredKeyCounts[$key] -gt 0) {
            $filteredKeyCounts[$key] = [int]$filteredKeyCounts[$key] - 1
            continue
        }
        $suppressedRecords.Add($record)
    }

    $unexpectedFilteredCount = 0
    foreach ($remainingCount in $filteredKeyCounts.Values) {
        $unexpectedFilteredCount += [int]$remainingCount
    }
    if ($unexpectedFilteredCount -gt 0) {
        throw "OSV_FILTERED_RESULT_NOT_SUBSET_OF_RAW"
    }

    $ignoredIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($id in @(Get-OsvIgnoredVulnIds -Path $ConfigPath)) {
        [void]$ignoredIds.Add([string]$id)
    }

    $advisorySuppressed = [System.Collections.Generic.List[object]]::new()
    $packageSuppressed = [System.Collections.Generic.List[object]]::new()
    foreach ($record in $suppressedRecords) {
        $matchesIgnoredAdvisory = $false
        foreach ($identifier in @($record.AllIdentifiers)) {
            if ($ignoredIds.Contains([string]$identifier)) {
                $matchesIgnoredAdvisory = $true
                break
            }
        }
        if ($matchesIgnoredAdvisory) {
            $advisorySuppressed.Add($record)
        }
        else {
            $packageSuppressed.Add($record)
        }
    }

    return [pscustomobject]@{
        RawRecords = @($rawRecords)
        FilteredRecords = @($filteredRecords)
        AdvisorySuppressedRecords = @($advisorySuppressed)
        PackageSuppressedRecords = @($packageSuppressed)
        BlockingCount = $filteredRecords.Count + $packageSuppressed.Count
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

function Get-OsvPackageOverrideEntries {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return @()
    }

    $blocks = [System.Collections.Generic.List[object]]::new()
    $currentBlock = $null
    foreach ($line in (Get-Content -LiteralPath $Path -Encoding utf8)) {
        $trimmed = $line.Trim()
        if ($trimmed -match '^\[\[PackageOverrides\]\]') {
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

    return @($blocks | ForEach-Object {
        $block = $_
        $values = @{}
        foreach ($line in $block) {
            $withoutComment = ($line -replace "\s+#.*$", "").Trim()
            if ($withoutComment -notmatch '^(name|version|ecosystem|reason|effectiveUntil|ignore|vulnerability\.ignore)\s*=\s*(.+)$') {
                continue
            }
            $name = $Matches[1]
            $value = $Matches[2].Trim()
            if ($value.Length -ge 2 -and $value.StartsWith('"') -and $value.EndsWith('"')) {
                $value = $value.Substring(1, $value.Length - 2)
            }
            $values[$name] = $value
        }

        [pscustomobject]@{
            Values = $values
            IgnoreEnabled =
                ([string]$values["ignore"] -eq "true") -or
                ([string]$values["vulnerability.ignore"] -eq "true")
        }
    })
}

function Get-OsvPackageOverrideConfigError {
    param([Parameter(Mandatory)][string]$Path)

    foreach ($entry in @(Get-OsvPackageOverrideEntries -Path $Path)) {
        $values = $entry.Values

        if (-not $entry.IgnoreEnabled) {
            continue
        }

        $label = if ($values.ContainsKey("name")) { [string]$values["name"] } else { "<missing-name>" }
        foreach ($requiredName in @("name", "version", "ecosystem", "reason", "effectiveUntil")) {
            if (-not $values.ContainsKey($requiredName) -or [string]::IsNullOrWhiteSpace([string]$values[$requiredName])) {
                return "OSV PackageOverrides -poikkeus '$label' puuttuu pakollinen $requiredName-kenttä."
            }
        }

        $effectiveUntil = [datetime]::MinValue
        if (-not [datetime]::TryParseExact([string]$values["effectiveUntil"], "yyyy-MM-dd", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$effectiveUntil)) {
            return "OSV PackageOverrides -poikkeuksen '$label' effectiveUntil ei ole muodossa yyyy-MM-dd."
        }
        if ($effectiveUntil.Date -lt (Get-Date).Date) {
            return "OSV PackageOverrides -poikkeus '$label' vanheni $($values["effectiveUntil"])."
        }
    }

    return $null
}

function Get-OsvPackageOverrideIgnoreCount {
    param([Parameter(Mandatory)][string]$Path)

    return @(
        Get-OsvPackageOverrideEntries -Path $Path |
            Where-Object { $_.IgnoreEnabled }
    ).Count
}

function Get-OwaspSuppressionConfigError {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $null
    }

    try {
        $document = [xml](Get-Content -Raw -LiteralPath $Path -Encoding utf8)
    }
    catch {
        return "OWASP-suppressiotiedosto '$Path' ei ole validia XML:ää."
    }

    $suppressions = @($document.SelectNodes("//*[local-name()='suppress']"))
    foreach ($suppression in $suppressions) {
        $packageUrls = @($suppression.SelectNodes("./*[local-name()='packageUrl']"))
        $label = if ($packageUrls.Count -gt 0) { [string]$packageUrls[0].InnerText.Trim() } else { "<missing-packageUrl>" }
        $notes = @($suppression.SelectNodes("./*[local-name()='notes']"))
        if ($notes.Count -eq 0 -or [string]::IsNullOrWhiteSpace([string]$notes[0].InnerText)) {
            return "OWASP-suppressio '$label' puuttuu pakollinen notes-perustelu."
        }
        if ($packageUrls.Count -eq 0 -or [string]::IsNullOrWhiteSpace([string]$packageUrls[0].InnerText)) {
            return "OWASP-suppressio '$label' puuttuu täsmällinen packageUrl-rajaus."
        }

        $untilText = [string]$suppression.GetAttribute("until")
        if ([string]::IsNullOrWhiteSpace($untilText)) {
            return "OWASP-suppressio '$label' puuttuu pakollinen until-määräaika."
        }
        $until = [datetime]::MinValue
        if (-not [datetime]::TryParseExact($untilText, "yyyy-MM-dd'Z'", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$until)) {
            return "OWASP-suppression '$label' until ei ole muodossa yyyy-MM-ddZ."
        }
        if ($until.Date -lt (Get-Date).Date) {
            return "OWASP-suppressio '$label' vanheni $untilText."
        }
    }

    return $null
}

function Add-OsvScanSummary {
    param(
        [Parameter(Mandatory)][string]$ReportPath,
        [Parameter(Mandatory)][string]$RawJsonPath,
        [Parameter(Mandatory)][string]$FilteredJsonPath,
        [Parameter(Mandatory)][string]$ConfigPath,
        [int]$AdvisoryLogFilteredCount = 0,
        [int]$PackageOverrideCount = 0
    )

    try {
        $rawSummary = Get-OsvJsonSummary -JsonPath $RawJsonPath
        $filteredSummary = Get-OsvJsonSummary -JsonPath $FilteredJsonPath
        $suppressionSummary = Get-OsvSuppressionSummary `
            -RawJsonPath $RawJsonPath `
            -FilteredJsonPath $FilteredJsonPath `
            -ConfigPath $ConfigPath
        $lines = @(
            ""
            "OSV-yhteenveto"
            "Poikkeukseton JSON: $([IO.Path]::GetFileName($RawJsonPath))"
            "Poikkeuksettomat OSV-tuloskohteet: $($rawSummary.ResultCount)"
            "Poikkeuksettomat skannatut lahteet: $($rawSummary.SourcePaths.Count)"
            "Poikkeuksettomat skannatut paketit: $($rawSummary.PackageCount)"
            "Poikkeuksettomat OSV-loydokset: $($rawSummary.FindingCount)"
            "Projektipoikkeuksilla suodatettu JSON: $([IO.Path]::GetFileName($FilteredJsonPath))"
            "Projektipoikkeusten jalkeiset OSV-loydokset: $($filteredSummary.FindingCount)"
            "Advisory-kohtaisesti hyvaksyttyja loydoksia: $($suppressionSummary.AdvisorySuppressedRecords.Count)"
            "PackageOverrides-saantojen piilottamia estavia loydoksia: $($suppressionSummary.PackageSuppressedRecords.Count)"
            "Estavia OSV-loydoksia: $($suppressionSummary.BlockingCount)"
            "Aktiivisia pakettipoikkeussaantoja: $PackageOverrideCount"
            "PackageOverrides ei vahenna estavien loydosten maaraa; pakettitason poikkeus ei saa piilottaa nykyista tai tulevaa advisorya."
        )
        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value $lines
        $lines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { Write-Host $_ }

        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value @("", "Poikkeuksettomat OSV-loydokset:")
        if ($suppressionSummary.RawRecords.Count -eq 0) {
            Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value "- Ei loydoksia."
        }
        else {
            foreach ($record in $suppressionSummary.RawRecords) {
                $ids = @($record.Ids) -join ", "
                Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value (
                    "- {0}@{1} [{2}] / {3}: {4}" -f $record.Package, $record.Version, $record.Ecosystem, $record.Source, $ids
                )
            }
        }

        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value @("", "Advisory-kohtaisesti hyvaksytyt loydokset:")
        if ($suppressionSummary.AdvisorySuppressedRecords.Count -eq 0) {
            Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value "- Ei loydoksia."
        }
        else {
            foreach ($record in $suppressionSummary.AdvisorySuppressedRecords) {
                $ids = @($record.Ids) -join ", "
                Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value (
                    "- {0}@{1} [{2}] / {3}: {4}" -f $record.Package, $record.Version, $record.Ecosystem, $record.Source, $ids
                )
            }
        }

        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value @("", "PackageOverrides-saantojen piilottamat estavat loydokset:")
        if ($suppressionSummary.PackageSuppressedRecords.Count -eq 0) {
            Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value "- Ei loydoksia."
        }
        else {
            foreach ($record in $suppressionSummary.PackageSuppressedRecords) {
                $ids = @($record.Ids) -join ", "
                Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value (
                    "- {0}@{1} [{2}] / {3}: {4}" -f $record.Package, $record.Version, $record.Ecosystem, $record.Source, $ids
                )
            }
        }

        return [pscustomobject]@{
            Valid = $true
            ResultCount = $rawSummary.ResultCount
            SourcePaths = @($rawSummary.SourcePaths)
            PackageCount = $rawSummary.PackageCount
            FindingCount = $rawSummary.FindingCount
            FilteredFindingCount = $filteredSummary.FindingCount
            AdvisorySuppressedCount = $suppressionSummary.AdvisorySuppressedRecords.Count
            PackageSuppressedCount = $suppressionSummary.PackageSuppressedRecords.Count
            BlockingCount = $suppressionSummary.BlockingCount
            PackageOverrideCount = $PackageOverrideCount
            WarningCount = $suppressionSummary.AdvisorySuppressedRecords.Count
        }
    }
    catch {
        $lines = @(
            ""
            "OSV-yhteenveto"
            "Poikkeukseton JSON: $([IO.Path]::GetFileName($RawJsonPath))"
            "Projektipoikkeuksilla suodatettu JSON: $([IO.Path]::GetFileName($FilteredJsonPath))"
            "OSV JSON -raporttia ei voitu tulkita: $($_.Exception.Message)"
            "OSV-lokin advisory-suodatusriveja: $AdvisoryLogFilteredCount"
            "Aktiivisia pakettipoikkeussaantoja: $PackageOverrideCount"
        )
        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value $lines
        $lines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { Write-Host $_ }
        return [pscustomobject]@{
            Valid = $false
            ResultCount = 0
            SourcePaths = @()
            PackageCount = 0
            FindingCount = 0
            FilteredFindingCount = 0
            AdvisorySuppressedCount = 0
            PackageSuppressedCount = 0
            BlockingCount = 0
            PackageOverrideCount = $PackageOverrideCount
            WarningCount = 0
        }
    }
}

function Invoke-OsvScanCommand {
    param([Parameter(Mandatory)]$Context)

    $reportPath = Join-Path $Context.ReportsDir "osv.txt"
    $rawJsonPath = Join-Path $Context.ReportsDir "osv.json"
    $filteredReportPath = Join-Path $Context.ReportsDir "osv-filtered.txt"
    $filteredJsonPath = Join-Path $Context.ReportsDir "osv-filtered.json"
    $configPath = Join-Path $Context.Root "gradle\osv-scanner.toml"
    $sharedRoot = Split-Path -Parent $PSScriptRoot
    $neutralConfigPath = Join-Path $sharedRoot "config\osv-no-suppressions.toml"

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

    $packageOverrideConfigError = Get-OsvPackageOverrideConfigError -Path $configPath
    if (-not [string]::IsNullOrWhiteSpace([string]$packageOverrideConfigError)) {
        Ensure-ReportsDir -Context $Context
        Write-ReportHeader -Path $reportPath -Title "osv-scanner" -Context $Context -CommandText "osv-scanner config validation"
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            $packageOverrideConfigError,
            "Jokainen ignore=true PackageOverrides tarvitsee tarkan nimen, version, ekosysteemin, perustelun ja effectiveUntil = yyyy-MM-dd -määräajan."
        )
        return New-CheckResult -Name "osv-scanner" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "CONFIG_INVALID"
    }
    $packageOverrideCount = Get-OsvPackageOverrideIgnoreCount -Path $configPath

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

    if (-not (Test-Path -LiteralPath $neutralConfigPath -PathType Leaf)) {
        Ensure-ReportsDir -Context $Context
        Write-ReportHeader -Path $reportPath -Title "osv-scanner" -Context $Context -CommandText "osv-scanner neutral config validation"
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "Poikkeuksettoman OSV-skannauksen konfiguraatio puuttuu: $neutralConfigPath"
        return New-CheckResult -Name "osv-scanner" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "CONFIG_INVALID"
    }

    $baseArgs = @(
        "scan",
        "source",
        "--recursive",
        "--allow-no-lockfiles",
        "--all-packages",
        "--experimental-exclude", ".worktrees",
        "--experimental-exclude", ".deepsec",
        "--experimental-exclude", "caches",
        "--format", "json",
        "--verbosity", "error"
    )
    $rawArgs = @($baseArgs) + @("--config", $neutralConfigPath, "--output-file", $rawJsonPath, ".")
    $rawScanResult = Invoke-OsvNativeReport `
        -Executable $tool `
        -Arguments $rawArgs `
        -WorkingDirectory $Context.Root `
        -ReportPath $reportPath `
        -Context $Context

    $filteredScanResult = $rawScanResult
    $effectiveFilteredJsonPath = $rawJsonPath
    if (Test-Path -LiteralPath $configPath -PathType Leaf) {
        $filteredArgs = @($baseArgs) + @("--config", $configPath, "--output-file", $filteredJsonPath, ".")
        $filteredScanResult = Invoke-OsvNativeReport `
            -Executable $tool `
            -Arguments $filteredArgs `
            -WorkingDirectory $Context.Root `
            -ReportPath $filteredReportPath `
            -Context $Context
        $effectiveFilteredJsonPath = $filteredJsonPath
    }

    $rawCode = [int]$rawScanResult.ExitCode
    $filteredCode = [int]$filteredScanResult.ExitCode
    $jsonSummary = Add-OsvScanSummary `
        -ReportPath $reportPath `
        -RawJsonPath $rawJsonPath `
        -FilteredJsonPath $effectiveFilteredJsonPath `
        -ConfigPath $configPath `
        -AdvisoryLogFilteredCount $filteredScanResult.FilteredCount `
        -PackageOverrideCount $packageOverrideCount
    if ($rawScanResult.TimedOut -or $filteredScanResult.TimedOut) {
        return New-CheckResult -Name "osv-scanner" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "TIMEOUT"
    }
    if (-not $jsonSummary.Valid) {
        return New-CheckResult -Name "osv-scanner" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "REPORT_INVALID"
    }
    if ($rawCode -notin @(0, 1) -or $filteredCode -notin @(0, 1)) {
        return New-CheckResult -Name "osv-scanner" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "TOOL_ERROR"
    }
    if (
        ($rawCode -eq 1 -and $jsonSummary.FindingCount -eq 0) -or
        ($filteredCode -eq 1 -and $jsonSummary.FilteredFindingCount -eq 0)
    ) {
        return New-CheckResult -Name "osv-scanner" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "REPORT_INCONSISTENT"
    }
    $androidDependencyMetadataCovered = $false
    foreach ($sourcePath in @($jsonSummary.SourcePaths)) {
        $normalizedSourcePath = ([string]$sourcePath).Replace('\', '/')
        if (
            $normalizedSourcePath.Equals("gradle/verification-metadata.xml", [StringComparison]::OrdinalIgnoreCase) -or
            $normalizedSourcePath.EndsWith("/gradle/verification-metadata.xml", [StringComparison]::OrdinalIgnoreCase)
        ) {
            $androidDependencyMetadataCovered = $true
            break
        }
    }
    if ($jsonSummary.PackageCount -eq 0 -or -not $androidDependencyMetadataCovered) {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            "",
            "OSV-kattavuus on puutteellinen: gradle/verification-metadata.xml ei sisaltynyt skannattuihin lahteisiin tai skannattuja paketteja oli 0."
        )
        return New-CheckResult -Name "osv-scanner" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "COVERAGE_INCOMPLETE"
    }
    if ($jsonSummary.BlockingCount -gt 0) {
        $reasonCode = if ($jsonSummary.PackageSuppressedCount -gt 0) { "PACKAGE_OVERRIDE_FINDINGS_PRESENT" } else { "FINDINGS_PRESENT" }
        return New-CheckResult -Name "osv-scanner" -Report $reportPath -ExitCode 1 -State "FINDINGS" -ReasonCode $reasonCode -AdvisoryCount $jsonSummary.WarningCount -FindingCount $jsonSummary.BlockingCount
    }
    return New-CheckResult -Name "osv-scanner" -Report $reportPath -ExitCode 0 -State "CLEAN" -ReasonCode "CLEAN" -AdvisoryCount $jsonSummary.WarningCount
}

function Assert-OwaspDependencyReportSchema {
    param([Parameter(Mandatory)]$Data)

    if ($null -eq $Data -or $Data -isnot [pscustomobject]) {
        throw "OWASP_REPORT_INVALID"
    }
    $dependenciesProperty = $Data.PSObject.Properties["dependencies"]
    if (
        $null -eq $dependenciesProperty -or
        $null -eq $dependenciesProperty.Value -or
        $dependenciesProperty.Value -isnot [System.Array]
    ) {
        throw "OWASP_REPORT_INVALID"
    }
    if ($dependenciesProperty.Value.Count -eq 0) {
        throw "OWASP_REPORT_EMPTY"
    }
    foreach ($dependency in @($dependenciesProperty.Value)) {
        if ($null -eq $dependency -or $dependency -isnot [pscustomobject]) {
            throw "OWASP_REPORT_INVALID"
        }
        foreach ($arrayPropertyName in @("packages", "vulnerabilities")) {
            $arrayProperty = $dependency.PSObject.Properties[$arrayPropertyName]
            if (
                $null -ne $arrayProperty -and
                $null -ne $arrayProperty.Value -and
                $arrayProperty.Value -isnot [System.Array]
            ) {
                throw "OWASP_REPORT_INVALID"
            }
        }
    }
}

function Get-DependencyCheckDataDirectory {
    param([Parameter(Mandatory)]$Context)

    foreach ($scope in @("Process", "User")) {
        $configuredPath = [Environment]::GetEnvironmentVariable("DEPENDENCY_CHECK_DATA_DIRECTORY", $scope)
        if ([string]::IsNullOrWhiteSpace($configuredPath)) {
            continue
        }

        $expandedPath = [Environment]::ExpandEnvironmentVariables($configuredPath.Trim())
        if (-not [IO.Path]::IsPathRooted($expandedPath)) {
            throw "CONFIG_INVALID: DEPENDENCY_CHECK_DATA_DIRECTORY must be an absolute path."
        }
        return [IO.Path]::GetFullPath($expandedPath)
    }

    $dependencyCheckVersion = Get-VersionCatalogToolVersion `
        -Root $Context.Root `
        -Keys @("owaspDependencyCheck", "dependencyCheck", "owasp-dependency-check")
    if (
        [string]::IsNullOrWhiteSpace($dependencyCheckVersion) -or
        $dependencyCheckVersion -notmatch '^[0-9A-Za-z][0-9A-Za-z._-]*$'
    ) {
        return Join-Path $Context.Root ".gradle\dependency-check-data"
    }

    $localApplicationData = [Environment]::GetFolderPath(
        [Environment+SpecialFolder]::LocalApplicationData
    )
    if ([string]::IsNullOrWhiteSpace($localApplicationData)) {
        return Join-Path $Context.Root ".gradle\dependency-check-data"
    }

    return Join-Path $localApplicationData "AndroidCheck\dependency-check-data\$dependencyCheckVersion"
}

function Invoke-OwaspDependencyCheck {
    param([Parameter(Mandatory)]$Context)

    $reportPath = Join-Path $Context.ReportsDir "security-deps.txt"
    $rawReportPath = Join-Path $Context.ReportsDir "security-deps-raw.txt"
    $jsonReportPath = Join-Path $Context.ReportsDir "dependency-check-report.json"
    $htmlReportPath = Join-Path $Context.ReportsDir "dependency-check-report.html"
    $generatedJsonReportPath = Join-Path $Context.ReportsRoot "dependency-check-report.json"
    $generatedHtmlReportPath = Join-Path $Context.ReportsRoot "dependency-check-report.html"
    $dataDir = Get-DependencyCheckDataDirectory -Context $Context
    $gradleHome = Join-Path $Context.Root ".gradle\security-check-home"
    $tasks = if (-not [string]::IsNullOrWhiteSpace($env:DEPENDENCY_CHECK_TASK)) {
        @(
            $env:DEPENDENCY_CHECK_TASK -split '[,;]' |
                ForEach-Object { $_.Trim() } |
                Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
        )
    }
    elseif ($Context.Config.PSObject.Properties.Name -contains "DependencyCheckTasks") {
        @($Context.Config.DependencyCheckTasks)
    }
    else {
        @($Context.Config.DependencyCheckTask)
    }
    $dependencyConfigurations = @($Context.Config.GradleDependencyConfigurations)
    $owaspScope = @(
        @($tasks | ForEach-Object { "Gradle task: $_" })
        @($dependencyConfigurations | ForEach-Object { "Gradle configuration: $_" })
    )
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
    else {
        $envMap["NVD_API_KEY"] = $null
    }

    Ensure-ReportsDir -Context $Context
    $suppressionPaths = @(
        (Join-Path $Context.Root "config\dependency-check\suppressions.xml"),
        (Join-Path $Context.Root "config\dependency-check-suppressions.xml")
    ) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }
    foreach ($suppressionPath in $suppressionPaths) {
        $suppressionConfigError = Get-OwaspSuppressionConfigError -Path $suppressionPath
        if (-not [string]::IsNullOrWhiteSpace([string]$suppressionConfigError)) {
            Write-ReportHeader -Path $reportPath -Title "owasp dependency-check" -Context $Context -CommandText "dependency-check suppression validation"
            Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
                $suppressionConfigError,
                "Jokainen suppress tarvitsee notes-perustelun, täsmällisen packageUrl-rajauksen ja until = yyyy-MM-ddZ -määräajan."
            )
            return New-CheckResult -Name "owasp dependency-check" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "CONFIG_INVALID" -Scope $owaspScope
        }
    }

    Set-Content -LiteralPath $rawReportPath -Encoding utf8 -Value @()
    Remove-Item -LiteralPath $jsonReportPath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $htmlReportPath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $generatedJsonReportPath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $generatedHtmlReportPath -Force -ErrorAction SilentlyContinue
    $gradle = Get-GradleExecutable -Context $Context
    if ($tasks.Count -eq 0) {
        Write-ReportHeader -Path $reportPath -Title "owasp dependency-check" -Context $Context -CommandText "CONFIG_INVALID"
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "ERROR: no OWASP Dependency-Check task was declared."
        return New-CheckResult -Name "owasp dependency-check" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "CONFIG_INVALID" -Scope $owaspScope
    }
    $args = @("--no-daemon") + @($tasks) + @("--no-configuration-cache", "--console=plain")
    $code = Invoke-NativeReport -Executable $gradle -Arguments $args -WorkingDirectory $Context.Root -ReportPath $rawReportPath -Title "owasp dependency-check raw" -Context $Context -Environment $envMap -TimeoutSeconds $script:OwaspTimeoutSeconds
    $nativeCode = $code
    if (Test-Path -LiteralPath $generatedJsonReportPath -PathType Leaf) {
        Copy-Item -LiteralPath $generatedJsonReportPath -Destination $jsonReportPath -Force
    }
    if (Test-Path -LiteralPath $generatedHtmlReportPath -PathType Leaf) {
        Copy-Item -LiteralPath $generatedHtmlReportPath -Destination $htmlReportPath -Force
    }

    Write-ReportHeader -Path $reportPath -Title "owasp dependency-check" -Context $Context -CommandText (Join-CommandText -Executable $gradle -Arguments $args)
    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
        "OWASP-kattavuus: vain määritetyt Gradle Dependency-Check -taskit ja konfiguraatiot."
        "OWASP-taskit: $($tasks -join ', ')"
        "Gradle-konfiguraatiot: $($dependencyConfigurations -join ', ')"
        "Muut projektin manifestit ja lockfilet kuuluvat erillisen osv-scanner-vaiheen kattavuuteen."
        ""
    )
    if ($code -ne 0) {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "Dependency-check palautti virhekoodin $code. Raakaloki: $rawReportPath"
    }

    if (-not (Test-Path -LiteralPath $jsonReportPath)) {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            "Yhteenvetoa ei voitu muodostaa: dependency-check-report.json puuttuu."
            "Raakaloki: $rawReportPath"
        )
        return New-CheckResult -Name "owasp dependency-check" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "REPORT_MISSING" -Scope $owaspScope
    }

    try {
        $data = Get-Content -Raw -Encoding utf8 -LiteralPath $jsonReportPath | ConvertFrom-Json
        Assert-OwaspDependencyReportSchema -Data $data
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
        return New-CheckResult -Name "owasp dependency-check" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "REPORT_INVALID" -Scope $owaspScope
    }

    $findingThresholdFailure = $nativeCode -eq 1 -and $packageVulns.Count -gt 0
    if ($nativeCode -ne 0 -and -not $findingThresholdFailure) {
        return New-CheckResult -Name "owasp dependency-check" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "TOOL_ERROR" -Scope $owaspScope
    }
    return New-CheckResult -Name "owasp dependency-check" -Report $reportPath -ExitCode $code -FindingCount $packageVulns.Count -Scope $owaspScope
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

    if (-not [string]::IsNullOrWhiteSpace($env:ANDROID_CHECK_TRUFFLEHOG_EXECUTABLE)) {
        $candidate = $env:ANDROID_CHECK_TRUFFLEHOG_EXECUTABLE
        if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            throw "TOOL_MISSING: ANDROID_CHECK_TRUFFLEHOG_EXECUTABLE does not point to a file."
        }
        $definition = Get-LockedToolDefinition -Id 'trufflehog'
        $versionResult = Invoke-ManagedProcess `
            -Executable $candidate `
            -Arguments @($definition.versionArguments) `
            -WorkingDirectory $Context.Root `
            -TimeoutSeconds 30
        $versionText = "$($versionResult.StandardOutput)`n$($versionResult.StandardError)"
        if ($versionResult.ExitCode -ne 0 -or $versionText -notmatch [regex]::Escape([string]$definition.version)) {
            throw "TOOL_VERSION_MISMATCH: 'trufflehog' must be version $($definition.version)."
        }
        return (Resolve-Path -LiteralPath $candidate).Path
    }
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
        "(^|[\\/])build([\\/]|$)",
        "(^|[\\/])reports([\\/]|$)",
        "(^|[\\/])\.superpowers([\\/]|$)",
        "(^|[\\/])gradle[\\/]verification-metadata\.xml$",
        "(^|[\\/])dependency-check-data([\\/]|$)",
        "(^|[\\/])\.deepsec[\\/]data([\\/]|$)",
        "(^|[\\/])\.deepsec[\\/]node_modules([\\/]|$)",
        "(^|[\\/])node_modules([\\/]|$)"
    )
}

function Get-SecretScanExclusionSummary {
    return ".git metadata (covered by Git history), generated Gradle/build trees, Gradle verification metadata, local SDD artifacts, scanner runtime/data/reports, and third-party node_modules trees"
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
        'description = "Scanner-owned runtime paths and third-party package trees"',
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

    $utf8NoBom = [Text.UTF8Encoding]::new($false)
    [IO.File]::WriteAllLines($gitleaksConfigPath, [string[]]$tomlLines, $utf8NoBom)
    [IO.File]::WriteAllLines($truffleHogExcludePath, [string[]]$patterns, $utf8NoBom)

    return [pscustomobject]@{
        GitleaksConfig = $gitleaksConfigPath
        TruffleHogExcludePaths = $truffleHogExcludePath
    }
}

function Invoke-GitleaksScan {
    param([Parameter(Mandatory)]$Context)

    Ensure-ReportsDir -Context $Context
    $reportPath = Join-Path $Context.ReportsDir "gitleaks.txt"
    $jsonPath = Join-Path $Context.ReportsDir "gitleaks.json"
    Set-Content -LiteralPath $jsonPath -Encoding utf8 -Value "[]"

    try {
        $tool = Resolve-GitleaksExecutable -Context $Context
    }
    catch {
        return New-SkipResult -Context $Context -Name "gitleaks" -ReportName "gitleaks.txt" -Reason "gitleaksia ei voitu asentaa: $($_.Exception.Message)" -InstallCommand "Lataa uusin gitleaks_windows_*.zip osoitteesta https://github.com/gitleaks/gitleaks/releases ja lisaa se PATHiin."
    }

    $supportFiles = New-SecretScanSupportFiles -Context $Context
    $rawJsonPath = Join-Path (Split-Path -Parent $supportFiles.GitleaksConfig) (".gitleaks-working-raw-{0}.json" -f [guid]::NewGuid().ToString("N"))
    $args = @(
        "dir",
        ".",
        "--redact",
        "--no-banner",
        "--no-color",
        "--max-archive-depth", "2",
        "--max-decode-depth", "2",
        "--config", $supportFiles.GitleaksConfig,
        "--report-format", "json",
        "--report-path", $rawJsonPath
    )
    Write-ReportHeader -Path $reportPath -Title "gitleaks" -Context $Context -CommandText (Join-CommandText -Executable $tool -Arguments $args)

    $safeFindings = @()
    try {
        $processResult = Invoke-ManagedProcess -Executable $tool -Arguments $args -WorkingDirectory $Context.Root -Environment (Get-NativeProcessEnvironment) -TimeoutSeconds 1800
        if ($processResult.TimedOut) {
            throw "TIMEOUT"
        }
        if ($processResult.ExitCode -notin @(0, 1)) {
            throw "TOOL_ERROR"
        }

        $safeFindings = @(Read-SafeGitleaksReport -RawJsonPath $rawJsonPath -Root $Context.Root)
        $hasFindings = $safeFindings.Count -gt 0
        if (($processResult.ExitCode -eq 1) -ne $hasFindings) {
            throw "REPORT_INCONSISTENT"
        }

        Set-Content -LiteralPath $jsonPath -Encoding utf8 -Value (ConvertTo-Json -InputObject @($safeFindings) -Depth 6)
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            "Scope: project working tree, including non-generated ignored files and source archives (depth 2)"
            "Excluded: $(Get-SecretScanExclusionSummary)"
            "State source: sanitized Gitleaks JSON"
            "Findings: $($safeFindings.Count)"
        )
        foreach ($finding in $safeFindings) {
            Add-Content -LiteralPath $reportPath -Encoding utf8 -Value (
                "{0}: {1}:{2} id={3}" -f
                    $finding.ruleId,
                    $finding.path,
                    $finding.startLine,
                    $finding.id
            )
        }

        $state = if ($hasFindings) { "FINDINGS" } else { "CLEAN" }
        $code = if ($hasFindings) { 1 } else { 0 }
        $reasonCode = if ($hasFindings) { "FINDINGS_PRESENT" } else { "CLEAN" }
    }
    catch {
        Set-Content -LiteralPath $jsonPath -Encoding utf8 -Value "[]"
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "ERROR: Gitleaks output could not be processed safely."
        $state = "ERROR"
        $code = 2
        $reasonCode = "REPORT_INVALID"
    }
    finally {
        if (Test-Path -LiteralPath $rawJsonPath) {
            Remove-Item -LiteralPath $rawJsonPath -Force
        }
    }

    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "JSON: gitleaks.json"
    Write-Host "gitleaks: $state ($($safeFindings.Count))"
    return New-CheckResult -Name "gitleaks" -Report $reportPath -ExitCode $code -State $state -ReasonCode $reasonCode
}

function ConvertTo-SafeGitleaksResults {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Findings,
        [Parameter(Mandatory)][string]$Root
    )

    $safe = [System.Collections.Generic.List[object]]::new()
    foreach ($finding in @($Findings)) {
        if ($null -eq $finding -or $finding -isnot [pscustomobject]) {
            throw "GITLEAKS_OUTPUT_INVALID"
        }
        $propertyNames = @($finding.PSObject.Properties.Name)
        foreach ($requiredProperty in @("RuleID", "File", "StartLine")) {
            if ($requiredProperty -notin $propertyNames) {
                throw "GITLEAKS_OUTPUT_INVALID"
            }
        }

        $ruleId = [string]$finding.RuleID
        $file = [string]$finding.File
        if (
            [string]::IsNullOrWhiteSpace($ruleId) -or
            $ruleId -notmatch '^[A-Za-z0-9_.:-]{1,200}$' -or
            [string]::IsNullOrWhiteSpace($file)
        ) {
            throw "GITLEAKS_OUTPUT_INVALID"
        }

        $rootFullPath = [IO.Path]::GetFullPath($Root).TrimEnd([char[]]"\/")
        $candidatePath = if ([IO.Path]::IsPathRooted($file)) { $file } else { Join-Path $rootFullPath $file }
        $candidateFullPath = [IO.Path]::GetFullPath($candidatePath)
        $rootPrefix = $rootFullPath + [IO.Path]::DirectorySeparatorChar
        if (
            $candidateFullPath -ne $rootFullPath -and
            -not $candidateFullPath.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)
        ) {
            throw "GITLEAKS_OUTPUT_INVALID"
        }
        $file = (Get-RelativePathText -BasePath $rootFullPath -Path $candidateFullPath).Replace("\", "/")

        $commit = [string]$finding.Commit
        if (-not [string]::IsNullOrWhiteSpace($commit) -and $commit -notmatch '^[0-9a-fA-F]{7,64}$') {
            throw "GITLEAKS_OUTPUT_INVALID"
        }
        try {
            $startLine = [int]$finding.StartLine
            $endLine = if ($null -ne $finding.EndLine) { [int]$finding.EndLine } else { $startLine }
        }
        catch {
            throw "GITLEAKS_OUTPUT_INVALID"
        }
        if ($startLine -lt 1 -or $endLine -lt $startLine) {
            throw "GITLEAKS_OUTPUT_INVALID"
        }
        $id = Get-SafeFindingId -Value "$ruleId|$file|$startLine|$endLine|$commit"

        $safe.Add([pscustomobject][ordered]@{
            schemaVersion = 1
            id = $id
            ruleId = $ruleId
            path = $file
            startLine = $startLine
            endLine = $endLine
            commit = $commit
        })
    }
    return @($safe)
}

function Read-SafeGitleaksReport {
    param(
        [Parameter(Mandatory)][string]$RawJsonPath,
        [Parameter(Mandatory)][string]$Root
    )

    if (-not (Test-Path -LiteralPath $RawJsonPath -PathType Leaf)) {
        throw "GITLEAKS_REPORT_MISSING"
    }
    $rawJson = Get-Content -Raw -Encoding utf8 -LiteralPath $RawJsonPath
    $trimmed = $rawJson.Trim()
    if (-not ($trimmed.StartsWith("[") -and $trimmed.EndsWith("]"))) {
        throw "GITLEAKS_OUTPUT_INVALID"
    }
    $parsedOutput = $rawJson | ConvertFrom-Json -ErrorAction Stop
    $parsed = @($parsedOutput)
    return @(ConvertTo-SafeGitleaksResults -Findings $parsed -Root $Root)
}

function Invoke-GitleaksHistoryScan {
    param([Parameter(Mandatory)]$Context)

    try {
        $tool = Resolve-GitleaksExecutable -Context $Context
    }
    catch {
        return New-SkipResult -Context $Context -Name "gitleaks history" -ReportName "gitleaks-history.txt" -Reason "gitleaksia ei voitu asentaa: $($_.Exception.Message)" -InstallCommand "Asenna config/tools.lock.json-tiedostoon lukittu Gitleaks tools/Install-AndroidCheckTools.ps1-komennolla."
    }

    Ensure-ReportsDir -Context $Context
    $reportPath = Join-Path $Context.ReportsDir "gitleaks-history.txt"
    $jsonPath = Join-Path $Context.ReportsDir "gitleaks-history.json"
    $supportFiles = New-SecretScanSupportFiles -Context $Context
    $rawJsonPath = Join-Path (Split-Path -Parent $supportFiles.GitleaksConfig) (".gitleaks-history-raw-{0}.json" -f [guid]::NewGuid().ToString("N"))
    $args = @(
        "git",
        ".",
        "--log-opts", "--all",
        "--redact",
        "--no-banner",
        "--no-color",
        "--max-archive-depth", "2",
        "--max-decode-depth", "2",
        "--config", $supportFiles.GitleaksConfig,
        "--report-format", "json",
        "--report-path", $rawJsonPath
    )
    Write-ReportHeader -Path $reportPath -Title "gitleaks history" -Context $Context -CommandText (Join-CommandText -Executable $tool -Arguments $args)

    $safeFindings = @()
    try {
        if (Test-Path -LiteralPath $jsonPath) {
            Remove-Item -LiteralPath $jsonPath -Force
        }
        $processResult = Invoke-ManagedProcess -Executable $tool -Arguments $args -WorkingDirectory $Context.Root -Environment (Get-NativeProcessEnvironment) -TimeoutSeconds 1800
        if ($processResult.TimedOut) {
            throw "TIMEOUT"
        }
        if ($processResult.ExitCode -notin @(0, 1)) {
            throw "TOOL_ERROR"
        }
        $safeFindings = @(Read-SafeGitleaksReport -RawJsonPath $rawJsonPath -Root $Context.Root)
        if (($processResult.ExitCode -eq 1) -ne ($safeFindings.Count -gt 0)) {
            throw "REPORT_INCONSISTENT"
        }

        $safeJson = ConvertTo-Json -InputObject @($safeFindings) -Depth 6
        Set-Content -LiteralPath $jsonPath -Encoding utf8 -Value $safeJson
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            "Scope: all reachable Git history (--all)"
            "Excluded: third-party node_modules trees"
            "State source: sanitized Gitleaks JSON"
            "Findings: $($safeFindings.Count)"
        )
        foreach ($finding in $safeFindings) {
            Add-Content -LiteralPath $reportPath -Encoding utf8 -Value (
                "{0}: {1}:{2} commit={3} id={4}" -f
                    $finding.ruleId,
                    $finding.path,
                    $finding.startLine,
                    $finding.commit,
                    $finding.id
            )
        }

        $state = if ($safeFindings.Count -gt 0) { "FINDINGS" } else { "CLEAN" }
        $code = if ($state -eq "FINDINGS") { 1 } else { 0 }
        $reasonCode = if ($state -eq "FINDINGS") { "FINDINGS_PRESENT" } else { "CLEAN" }
    }
    catch {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "ERROR: Gitleaks history output could not be processed safely."
        $state = "ERROR"
        $code = 2
        $reasonCode = "REPORT_INVALID"
    }
    finally {
        if (Test-Path -LiteralPath $rawJsonPath) {
            Remove-Item -LiteralPath $rawJsonPath -Force
        }
    }

    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "JSON: gitleaks-history.json"
    Write-Host "gitleaks history: $state ($($safeFindings.Count))"
    return New-CheckResult -Name "gitleaks history" -Report $reportPath -ExitCode $code -State $state -ReasonCode $reasonCode
}

function Invoke-TruffleHogScan {
    param([Parameter(Mandatory)]$Context)

    Ensure-ReportsDir -Context $Context
    $reportPath = Join-Path $Context.ReportsDir "trufflehog.txt"
    $jsonPath = Join-Path $Context.ReportsDir "trufflehog.jsonl"
    Set-Content -LiteralPath $jsonPath -Encoding utf8 -Value ""

    try {
        $tool = Resolve-TruffleHogExecutable -Context $Context
    }
    catch {
        return New-SkipResult -Context $Context -Name "trufflehog" -ReportName "trufflehog.txt" -Reason "trufflehogia ei voitu asentaa: $($_.Exception.Message)" -InstallCommand "Lataa uusin trufflehog_windows_*.tar.gz osoitteesta https://github.com/trufflesecurity/trufflehog/releases ja lisaa se PATHiin."
    }

    $supportFiles = New-SecretScanSupportFiles -Context $Context
    $args = @(
        "filesystem",
        "--json",
        "--no-update",
        "--no-color",
        "--fail-on-scan-errors",
        "--exclude-paths", $supportFiles.TruffleHogExcludePaths,
        "."
    )
    Write-ReportHeader -Path $reportPath -Title "trufflehog" -Context $Context -CommandText (Join-CommandText -Executable $tool -Arguments $args)

    $safeFindings = @()
    try {
        $processResult = Invoke-ManagedProcess -Executable $tool -Arguments $args -WorkingDirectory $Context.Root -Environment (Get-NativeProcessEnvironment) -TimeoutSeconds 900
        $safeFindings = @(ConvertTo-SafeTruffleHogResults -JsonLines $processResult.StandardOutput -Root $Context.Root)
        $safeJsonLines = @($safeFindings | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 5 })
        Set-Content -LiteralPath $jsonPath -Encoding utf8 -Value $safeJsonLines

        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            "Scope: project working tree, including non-generated ignored files, source binaries, and archives"
            "Excluded: $(Get-SecretScanExclusionSummary)"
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
            throw "TRUFFLEHOG_OUTPUT_INVALID: JSONL-rivi ei ole kelvollista JSONia."
        }
        if ($record.PSObject.Properties.Name -notcontains 'DetectorName') {
            throw "TRUFFLEHOG_OUTPUT_INVALID: JSONL-tietueesta puuttuu DetectorName."
        }

        $file = ''
        $line = 0
        $commit = ""
        if ($null -ne $record.SourceMetadata -and $null -ne $record.SourceMetadata.Data) {
            if ($null -ne $record.SourceMetadata.Data.Filesystem) {
                $file = [string]$record.SourceMetadata.Data.Filesystem.file
                if ($null -ne $record.SourceMetadata.Data.Filesystem.line) {
                    $line = [int]$record.SourceMetadata.Data.Filesystem.line
                }
            }
            elseif ($null -ne $record.SourceMetadata.Data.Git) {
                $file = [string]$record.SourceMetadata.Data.Git.file
                if ($null -ne $record.SourceMetadata.Data.Git.line) {
                    $line = [int]$record.SourceMetadata.Data.Git.line
                }
                $commit = [string]$record.SourceMetadata.Data.Git.commit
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
            commit = $commit
            verified = [bool]$record.Verified
        })
    }
    return @($safe)
}

function Invoke-TruffleHogHistoryScan {
    param([Parameter(Mandatory)]$Context)

    Ensure-ReportsDir -Context $Context
    $reportPath = Join-Path $Context.ReportsDir "trufflehog-history.txt"
    $jsonPath = Join-Path $Context.ReportsDir "trufflehog-history.jsonl"
    Set-Content -LiteralPath $jsonPath -Encoding utf8 -Value ""

    try {
        $tool = Resolve-TruffleHogExecutable -Context $Context
    }
    catch {
        return New-SkipResult -Context $Context -Name "trufflehog history" -ReportName "trufflehog-history.txt" -Reason "trufflehogia ei voitu asentaa: $($_.Exception.Message)" -InstallCommand "Asenna config/tools.lock.json-tiedostoon lukittu TruffleHog tools/Install-AndroidCheckTools.ps1-komennolla."
    }

    $supportFiles = New-SecretScanSupportFiles -Context $Context
    $resolvedRoot = (Resolve-Path -LiteralPath $Context.Root).Path
    $repositoryUri = if ($resolvedRoot -match '^[A-Za-z]:[\\/]') {
        "file://" + ($resolvedRoot -replace '\\', '/')
    }
    else {
        ([Uri]$resolvedRoot).AbsoluteUri
    }
    $args = @(
        "git",
        "--json",
        "--no-update",
        "--no-color",
        "--no-verification",
        "--fail-on-scan-errors",
        "--exclude-paths", $supportFiles.TruffleHogExcludePaths,
        $repositoryUri
    )
    Write-ReportHeader -Path $reportPath -Title "trufflehog history" -Context $Context -CommandText (Join-CommandText -Executable $tool -Arguments $args)

    $safeFindings = @()
    try {
        if (Test-Path -LiteralPath $jsonPath) {
            Remove-Item -LiteralPath $jsonPath -Force
        }
        $processResult = Invoke-ManagedProcess -Executable $tool -Arguments $args -WorkingDirectory (Split-Path -Parent $Context.Root) -Environment (Get-NativeProcessEnvironment) -TimeoutSeconds 1800
        $safeFindings = @(ConvertTo-SafeTruffleHogResults -JsonLines $processResult.StandardOutput -Root $Context.Root)
        $safeJsonLines = @($safeFindings | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 6 })
        Set-Content -LiteralPath $jsonPath -Encoding utf8 -Value $safeJsonLines

        if ($processResult.TimedOut) {
            $state = "ERROR"
            $code = 2
            $reasonCode = "TIMEOUT"
        }
        elseif ($processResult.ExitCode -ne 0) {
            $state = "ERROR"
            $code = 2
            $reasonCode = "TOOL_ERROR"
        }
        elseif ($safeFindings.Count -gt 0) {
            $state = "FINDINGS"
            $code = 1
            $reasonCode = "FINDINGS_PRESENT"
        }
        else {
            $state = "CLEAN"
            $code = 0
            $reasonCode = "CLEAN"
        }

        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            "Scope: all reachable Git history"
            "Excluded: third-party node_modules trees"
            "Verification: disabled for local history scan"
            "State source: sanitized TruffleHog JSONL"
            "Findings: $($safeFindings.Count)"
        )
        foreach ($finding in $safeFindings) {
            Add-Content -LiteralPath $reportPath -Encoding utf8 -Value (
                "{0}: {1}:{2} commit={3} verified={4} id={5}" -f
                    $finding.detector,
                    $finding.path,
                    $finding.line,
                    $finding.commit,
                    $finding.verified,
                    $finding.id
            )
        }
    }
    catch {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "ERROR: TruffleHog history output could not be processed safely."
        $state = "ERROR"
        $code = 2
        $reasonCode = "REPORT_INVALID"
    }

    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "JSONL: trufflehog-history.jsonl"
    Write-Host "trufflehog history: $state ($($safeFindings.Count))"
    return New-CheckResult -Name "trufflehog history" -Report $reportPath -ExitCode $code -State $state -ReasonCode $reasonCode
}

function Invoke-SecretScanCommand {
    param(
        [Parameter(Mandatory)]$Context,
        [switch]$History
    )

    $results = @(
        Invoke-GitleaksScan -Context $Context
        Invoke-TruffleHogScan -Context $Context
        Invoke-SemgrepScan -Context $Context -Name "semgrep secrets" -ConfigArgs @("p/secrets") -ReportName "semgrep-secrets.txt" -JsonReportName "semgrep-secrets.json" -ComprehensiveSecretScope
    )
    if ($History) {
        $results += Invoke-GitleaksHistoryScan -Context $Context
        $results += Invoke-TruffleHogHistoryScan -Context $Context
    }
    return $results
}

function Get-MobSfScanPaths {
    param([Parameter(Mandatory)]$Context)

    Assert-MobSfSourceSetCoverage -Context $Context
    $paths = @(
        Get-ConfiguredModuleSourceSetDirectories -Context $Context |
            ForEach-Object { ([string]$_.RelativePath).Replace("\", "/") }
    )
    if ($paths.Count -eq 0) {
        throw "CONFIG_INVALID: no declared module source-set directories are available for MobSF."
    }
    return @($paths | Sort-Object -Unique)
}

function Assert-MobSfConfigScope {
    param(
        [Parameter(Mandatory)]$Context,
        [string[]]$ScanPaths = @()
    )

    $configPath = Join-Path $Context.Root ".mobsf"
    if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) {
        return
    }

    $sections = @{
        "ignore-paths" = @()
        "ignore-rules" = @()
    }
    $currentSection = ""
    foreach ($line in Get-Content -LiteralPath $configPath -Encoding utf8) {
        if ($line -match '^(ignore-paths|ignore-rules):\s*(.*)$') {
            $currentSection = $Matches[1]
            $inlineValue = ($Matches[2] -replace '\s+#.*$', '').Trim()
            if (-not [string]::IsNullOrWhiteSpace($inlineValue)) {
                if ($inlineValue -ne "[]") {
                    throw "CONFIG_INVALID: .mobsf $currentSection must use a block list so its scope can be validated."
                }
                $currentSection = ""
            }
            continue
        }
        if ($line -match '^\S[^:]*:\s*(?:#.*)?$') {
            $currentSection = ""
            continue
        }
        if (
            -not [string]::IsNullOrWhiteSpace($currentSection) -and
            $line -match '^\s+-\s+(.+?)\s*(?:#.*)?$'
        ) {
            $value = $Matches[1].Trim().Trim('"', "'")
            if (-not [string]::IsNullOrWhiteSpace($value)) {
                $sections[$currentSection] += $value
            }
        }
    }

    if (@($sections["ignore-rules"]).Count -gt 0) {
        throw "CONFIG_INVALID: .mobsf ignore-rules is not allowed; use exact mobsfscan exceptions with findingPath in config/check-exceptions.json."
    }

    $effectiveScanPaths = if (@($ScanPaths).Count -gt 0) {
        @($ScanPaths)
    }
    else {
        @(Get-MobSfScanPaths -Context $Context)
    }
    foreach ($ignoredPath in @($sections["ignore-paths"])) {
        $normalizedIgnoredPath = ([string]$ignoredPath -replace '\\', '/').Trim().TrimStart('.', '/').TrimEnd('/')
        if ([string]::IsNullOrWhiteSpace($normalizedIgnoredPath)) {
            continue
        }
        foreach ($scanPath in $effectiveScanPaths) {
            $normalizedScanPath = ([string]$scanPath -replace '\\', '/').Trim().TrimStart('.', '/').TrimEnd('/')
            $overlapsDeclaredScope =
                $normalizedIgnoredPath.Equals($normalizedScanPath, [StringComparison]::OrdinalIgnoreCase) -or
                $normalizedIgnoredPath.StartsWith("$normalizedScanPath/", [StringComparison]::OrdinalIgnoreCase) -or
                $normalizedScanPath.StartsWith("$normalizedIgnoredPath/", [StringComparison]::OrdinalIgnoreCase)
            if ($overlapsDeclaredScope) {
                throw "CONFIG_INVALID: .mobsf ignore-paths entry '$ignoredPath' overlaps declared MobSF scan path '$scanPath'."
            }
        }
    }
}

function Get-RequiredProjectModules {
    param([Parameter(Mandatory)]$Context)

    if ($Context.Config.PSObject.Properties.Name -contains "Modules") {
        return @(
            $Context.Config.Modules |
                Where-Object {
                    $_.Required -and
                    $_.Kind -in @("android-application", "android-library", "android-test", "kotlin-library")
                }
        )
    }
    return @($Context.Config.ApplicationModules)
}

function Get-RequiredSourceScopeEntries {
    param([Parameter(Mandatory)]$Context)

    $entries = @(Get-RequiredProjectModules -Context $Context)
    if ($Context.Config.PSObject.Properties.Name -contains "IncludedBuilds") {
        $entries += @(
            $Context.Config.IncludedBuilds |
                Where-Object {
                    $_.Required -and
                    @($_.SourceSets).Count -gt 0
                }
        )
    }
    return @($entries)
}

function Get-ConfiguredModuleSourceSetDirectories {
    param([Parameter(Mandatory)]$Context)

    $directories = @()
    foreach ($module in Get-RequiredSourceScopeEntries -Context $Context) {
        $sourceRoot = Get-ContainedFullPath -Root $Context.Root -Path (Join-Path $module.AbsolutePath "src") -Description "module '$($module.GradlePath)' source root"
        if (-not (Test-Path -LiteralPath $sourceRoot -PathType Container)) {
            throw "CONFIG_INVALID: declared module '$($module.GradlePath)' source root is missing."
        }

        $hasDeclaredSourceSets = (
            $module.PSObject.Properties.Name -contains "SourceSets" -and
            @($module.SourceSets).Count -gt 0
        )
        $sourceSets = if ($hasDeclaredSourceSets) {
            @($module.SourceSets)
        }
        else {
            @(
                Get-ChildItem -LiteralPath $sourceRoot -Directory -Force -ErrorAction SilentlyContinue |
                    Select-Object -ExpandProperty Name
            )
        }
        foreach ($sourceSet in $sourceSets | Sort-Object -Unique) {
            $sourceSetName = [string]$sourceSet
            if ([string]::IsNullOrWhiteSpace($sourceSetName) -or [IO.Path]::IsPathRooted($sourceSetName)) {
                throw "CONFIG_INVALID: module '$($module.GradlePath)' has an invalid source set."
            }
            $absolutePath = Get-ContainedFullPath -Root $sourceRoot -Path $sourceSetName -Description "module '$($module.GradlePath)' source set '$sourceSetName'"
            if (-not (Test-Path -LiteralPath $absolutePath -PathType Container)) {
                if ($hasDeclaredSourceSets) {
                    throw "CONFIG_INVALID: declared source set '$sourceSetName' is missing for module '$($module.GradlePath)'."
                }
                continue
            }
            $directories += [pscustomobject]@{
                Module = $module
                SourceSet = $sourceSetName
                AbsolutePath = $absolutePath
                RelativePath = Get-RelativePathText -BasePath $Context.Root -Path $absolutePath
            }
        }
    }
    return @($directories | Sort-Object RelativePath -Unique)
}

function Test-MobSfRelevantSourceSet {
    param([Parameter(Mandatory)][string]$Path)

    foreach ($file in @(Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue)) {
        if ($file.Extension -in $script:MobSfRelevantSourceExtensions) {
            return $true
        }
    }
    return $false
}

function Assert-MobSfSourceSetCoverage {
    param([Parameter(Mandatory)]$Context)

    foreach ($module in Get-RequiredSourceScopeEntries -Context $Context) {
        $sourceRoot = Get-ContainedFullPath `
            -Root $Context.Root `
            -Path (Join-Path $module.AbsolutePath "src") `
            -Description "module '$($module.GradlePath)' source root"
        $declaredSourceSets = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($sourceSet in @($module.SourceSets)) {
            [void]$declaredSourceSets.Add([string]$sourceSet)
        }

        $undeclaredSourceSets = @(
            Get-ChildItem -LiteralPath $sourceRoot -Directory -Force -ErrorAction SilentlyContinue |
                Where-Object {
                    -not $declaredSourceSets.Contains($_.Name) -and
                    (Test-MobSfRelevantSourceSet -Path $_.FullName)
                } |
                Select-Object -ExpandProperty Name |
                Sort-Object -Unique
        )
        if ($undeclaredSourceSets.Count -gt 0) {
            throw (
                "CONFIG_INVALID: module '$($module.GradlePath)' has MobSF-relevant undeclared source sets: {0}. " +
                "Add them to config/android-check.json modules[].sourceSets."
            ) -f ($undeclaredSourceSets -join ", ")
        }
    }
}

function Get-MobSfJsonSummary {
    param(
        [Parameter(Mandatory)][string]$JsonPath,
        [string]$Root = "",
        [object[]]$Exceptions = @()
    )

    if (-not (Test-Path -LiteralPath $JsonPath -PathType Leaf)) {
        return New-JsonScanSummary -Valid $false -FindingCount 0 -ErrorCount 1
    }

    try {
        $data = Get-Content -Raw -Encoding utf8 -LiteralPath $JsonPath | ConvertFrom-Json
        if ($null -eq $data -or $data -isnot [pscustomobject]) {
            throw "MOBSF_OUTPUT_INVALID"
        }
        $propertyNames = @($data.PSObject.Properties.Name)
        foreach ($requiredProperty in @("mobsfscan_version", "results", "errors")) {
            if ($requiredProperty -notin $propertyNames) {
                throw "MOBSF_OUTPUT_INVALID"
            }
        }
        if (
            [string]::IsNullOrWhiteSpace([string]$data.mobsfscan_version) -or
            $null -eq $data.results -or
            $data.results -isnot [pscustomobject] -or
            $data.errors -isnot [System.Array]
        ) {
            throw "MOBSF_OUTPUT_INVALID"
        }

        $errors = @($data.errors)
        $findingCount = 0
        $suppressedCount = 0
        $advisoryCount = 0
        foreach ($resultProperty in @($data.results.PSObject.Properties)) {
                if (
                    [string]::IsNullOrWhiteSpace([string]$resultProperty.Name) -or
                    $null -eq $resultProperty.Value -or
                    $resultProperty.Value -isnot [pscustomobject]
                ) {
                    throw "MOBSF_OUTPUT_INVALID"
                }
                $metadataProperty = $resultProperty.Value.PSObject.Properties["metadata"]
                if (
                    $null -ne $metadataProperty -and
                    $metadataProperty.Value -is [pscustomobject] -and
                    [string]$metadataProperty.Value.severity -eq "INFO"
                ) {
                    $advisoryCount++
                    continue
                }
                if (
                    $resultProperty.Value.PSObject.Properties.Name -notcontains "files" -or
                    $resultProperty.Value.files -isnot [System.Array] -or
                    @($resultProperty.Value.files).Count -eq 0
                ) {
                    throw "MOBSF_OUTPUT_INVALID"
                }
                foreach ($fileRecord in @($resultProperty.Value.files)) {
                    if (
                        $null -eq $fileRecord -or
                        $fileRecord -isnot [pscustomobject] -or
                        $fileRecord.PSObject.Properties.Name -notcontains "file_path" -or
                        [string]::IsNullOrWhiteSpace([string]$fileRecord.file_path)
                    ) {
                        throw "MOBSF_OUTPUT_INVALID"
                    }
                }

                $expectedPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                foreach ($exception in @($Exceptions | Where-Object { [string]$_.tool -eq "mobsfscan" -and [string]$_.rule -eq $resultProperty.Name })) {
                    $expectedPath = ([string]$exception.findingPath -replace '\\', '/').TrimStart('.', '/')
                    if ([string]::IsNullOrWhiteSpace($expectedPath)) {
                        continue
                    }
                    [void]$expectedPaths.Add($expectedPath)
                }

                $suppressed = $false
                if ($expectedPaths.Count -gt 0) {
                    $files = @($resultProperty.Value.files)
                    $allFilesMatch = $true
                    foreach ($file in $files) {
                        $actualPath = [string]$file.file_path
                        if ([IO.Path]::IsPathRooted($actualPath) -and -not [string]::IsNullOrWhiteSpace($Root)) {
                            $actualPath = Get-RelativePathText -BasePath $Root -Path $actualPath
                        }
                        $actualPath = ($actualPath -replace '\\', '/').TrimStart('.', '/')
                        if (-not $expectedPaths.Contains($actualPath)) {
                            $allFilesMatch = $false
                            break
                        }
                    }
                    if ($allFilesMatch) {
                        $suppressed = $true
                    }
                }

                if ($suppressed) {
                    $suppressedCount++
                }
                else {
                    $findingCount++
                }
        }
        return New-JsonScanSummary -Valid $true -FindingCount $findingCount -ErrorCount $errors.Count -SuppressedCount $suppressedCount -AdvisoryCount $advisoryCount
    }
    catch {
        return New-JsonScanSummary -Valid $false -FindingCount 0 -ErrorCount 1
    }
}

function Invoke-MobSfScanCommand {
    param([Parameter(Mandatory)]$Context)

    try {
        $toolExecutable = Resolve-LockedToolExecutable -Id 'mobsfscan'
        $invokeExecutable = $toolExecutable
        $invokePrefixArguments = @()
        if ($IsWindows) {
            $semgrepExecutable = Resolve-LockedToolExecutable -Id 'semgrep'
            $mobSfPython = Join-Path (Split-Path -Parent $toolExecutable) 'venv\Scripts\python.exe'
            $mobSfLauncher = Join-Path $PSScriptRoot 'Invoke-MobSfScan.py'
            if (-not (Test-Path -LiteralPath $mobSfPython -PathType Leaf)) {
                throw "TOOL_MISSING: mobsfscan Windows runtime is missing venv\Scripts\python.exe."
            }
            if (-not (Test-Path -LiteralPath $mobSfLauncher -PathType Leaf)) {
                throw "TOOL_MISSING: mobsfscan Windows launcher is missing."
            }
            $invokeExecutable = $mobSfPython
            $invokePrefixArguments = @($mobSfLauncher, (Split-Path -Parent $semgrepExecutable))
        }
    }
    catch {
        return New-SkipResult -Context $Context -Name "mobsfscan" -ReportName "mobsfscan.txt" -Reason $_.Exception.Message -InstallCommand "tools\Install-AndroidCheckTools.ps1 -PlanOnly"
    }

    $reportPath = Join-Path $Context.ReportsDir "mobsfscan.txt"
    $jsonPath = Join-Path $Context.ReportsDir "mobsfscan.json"
    $scanPaths = Get-MobSfScanPaths -Context $Context
    Assert-MobSfConfigScope -Context $Context -ScanPaths $scanPaths
    $args = @("--json", "--type", "android", "--exit-warning")
    $configPath = Join-Path $Context.Root ".mobsf"
    if (Test-Path -LiteralPath $configPath -PathType Leaf) {
        $args += @("--config", $configPath)
    }
    $args += @("--output", $jsonPath)
    $args += $scanPaths
    $code = Invoke-NativeReport -Executable $invokeExecutable -Arguments (@($invokePrefixArguments) + @($args)) -WorkingDirectory $Context.Root -ReportPath $reportPath -Title "mobsfscan" -Context $Context
    $exceptions = @()
    if (Test-Path -LiteralPath $Context.Config.ExceptionRegistryPath -PathType Leaf) {
        $registry = Get-Content -Raw -LiteralPath $Context.Config.ExceptionRegistryPath -Encoding utf8 | ConvertFrom-Json -ErrorAction Stop
        $exceptions = @($registry.exceptions | Where-Object { [string]$_.tool -eq "mobsfscan" })
    }
    $mobSfSummary = Get-MobSfJsonSummary -JsonPath $jsonPath -Root $Context.Root -Exceptions $exceptions
    if (-not $mobSfSummary.Valid -or $mobSfSummary.ErrorCount -gt 0) {
        $code = 2
    }
    elseif ($mobSfSummary.FindingCount -gt 0) {
        $code = 1
    }
    elseif ($code -in @(0, 1)) {
        $code = 0
    }
    else {
        $code = 2
    }
    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
        "Raw finding groups: $($mobSfSummary.RawFindingCount)"
        "Blocking finding groups: $($mobSfSummary.FindingCount)"
        "Suppressed finding groups by exact exception: $($mobSfSummary.SuppressedCount)"
        "Informational advisory groups: $($mobSfSummary.AdvisoryCount)"
        "Errors: $($mobSfSummary.ErrorCount)"
    )
    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "Scan paths: $($scanPaths -join ', ')"
    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "JSON: mobsfscan.json"
    return New-CheckResult `
        -Name "mobsfscan" `
        -Report $reportPath `
        -ExitCode $code `
        -FindingCount $mobSfSummary.FindingCount `
        -AdvisoryCount $mobSfSummary.AdvisoryCount `
        -SuppressionCount $mobSfSummary.SuppressedCount `
        -Scope $scanPaths
}

function Test-DeepSecConsentText {
    param([AllowNull()][string]$Value)

    return (
        -not [string]::IsNullOrWhiteSpace($Value) -and
        $Value.Length -le 512 -and
        $Value -notmatch "[\x00-\x1F\x7F]"
    )
}

function Get-DeepSecConsentValidation {
    param(
        [switch]$AllowExternalAI,
        [string]$Provider,
        [string]$ExternalAIDataScope,
        [string]$ExternalAICostEstimate,
        [string]$ExternalAIRetentionPolicy
    )

    $reasonCode = ""
    $message = ""
    if (-not $AllowExternalAI) {
        $reasonCode = "EXTERNAL_AI_APPROVAL_REQUIRED"
        $message = "Explicit per-run -AllowExternalAI approval is required."
    }
    elseif (-not (Test-DeepSecConsentText -Value $Provider)) {
        $reasonCode = "EXTERNAL_AI_PROVIDER_REQUIRED"
        $message = "A single-line external AI provider identifier is required."
    }
    elseif (-not [string]::Equals($ExternalAIDataScope, $script:DeepSecExternalAiDataScope, [StringComparison]::Ordinal)) {
        $reasonCode = "EXTERNAL_AI_DATA_SCOPE_REQUIRED"
        $message = "The exact data-scope identifier '$($script:DeepSecExternalAiDataScope)' is required."
    }
    elseif (-not (Test-DeepSecConsentText -Value $ExternalAICostEstimate)) {
        $reasonCode = "EXTERNAL_AI_COST_ESTIMATE_REQUIRED"
        $message = "A single-line estimated maximum cost is required."
    }
    elseif (-not (Test-DeepSecConsentText -Value $ExternalAIRetentionPolicy)) {
        $reasonCode = "EXTERNAL_AI_RETENTION_POLICY_REQUIRED"
        $message = "A single-line provider retention policy is required."
    }

    return [pscustomobject]@{
        Valid = [string]::IsNullOrWhiteSpace($reasonCode)
        ReasonCode = $reasonCode
        Message = $message
    }
}

function New-DeepSecConsentBlockedResult {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)]$Validation
    )

    Ensure-ReportsDir -Context $Context
    $reportPath = Join-Path $Context.ReportsDir "deepsec.txt"
    Write-ReportHeader -Path $reportPath -Title "deepsec" -Context $Context -CommandText "BLOCKED"
    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
        "ERROR: $($Validation.ReasonCode)"
        $Validation.Message
        "DeepSec can send source context to an external provider and may incur cost."
        "Required per-run consent fields:"
        "  - AllowExternalAI: true"
        "  - Provider: single-line provider identifier"
        "  - Data scope: $($script:DeepSecExternalAiDataScope)"
        "  - Estimated cost: single-line maximum estimate"
        "  - Retention policy: single-line provider policy"
    )
    return New-CheckResult -Name "deepsec" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode $Validation.ReasonCode
}

function Get-DeepSecSensitiveEnvironmentValues {
    $values = @(
        [Environment]::GetEnvironmentVariables("Process").GetEnumerator() |
            Where-Object {
                [string]$_.Key -match "(?i)(TOKEN|SECRET|PASSWORD|API[_-]?KEY|AUTH[_-]?TOKEN|ACCESS[_-]?KEY|PRIVATE[_-]?KEY|CREDENTIAL)" -and
                -not [string]::IsNullOrWhiteSpace([string]$_.Value) -and
                ([string]$_.Value).Length -ge 8
            } |
            ForEach-Object { [string]$_.Value } |
            Sort-Object Length -Descending -Unique
    )
    return $values
}

function Protect-DeepSecLogText {
    param(
        [AllowNull()][string]$Text,
        [string[]]$SensitiveValues = @()
    )

    if ($null -eq $Text) {
        return ""
    }

    $safeText = [string]$Text
    foreach ($sensitiveValue in $SensitiveValues) {
        if (-not [string]::IsNullOrEmpty($sensitiveValue)) {
            $safeText = $safeText.Replace($sensitiveValue, "[REDACTED]")
        }
    }
    return $safeText
}

function Invoke-DeepSecProviderReport {
    param(
        [Parameter(Mandatory)][string]$Executable,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory)][string]$WorkingDirectory,
        [Parameter(Mandatory)][string]$ReportPath,
        [Parameter(Mandatory)]$Context
    )

    Ensure-ReportsDir -Context $Context
    Write-ReportHeader -Path $ReportPath -Title "deepsec" -Context $Context -CommandText (Join-CommandText -Executable $Executable -Arguments $Arguments)
    $sensitiveValues = @(Get-DeepSecSensitiveEnvironmentValues)
    try {
        $processResult = Invoke-ManagedProcess `
            -Executable $Executable `
            -Arguments $Arguments `
            -WorkingDirectory $WorkingDirectory `
            -Environment (Get-NativeProcessEnvironment) `
            -TimeoutSeconds $script:DeepSecTimeoutSeconds
        $script:LastManagedProcessResult = $processResult
        foreach ($streamText in @($processResult.StandardOutput, $processResult.StandardError)) {
            if ([string]::IsNullOrWhiteSpace([string]$streamText)) {
                continue
            }
            $safeStreamText = Protect-DeepSecLogText -Text ([string]$streamText) -SensitiveValues $sensitiveValues
            Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value $safeStreamText
            Write-Host $safeStreamText
        }
        if ($processResult.TimedOut) {
            Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value "ERROR: TIMEOUT after $($script:DeepSecTimeoutSeconds) seconds."
        }
        return [int]$processResult.ExitCode
    }
    catch {
        $safeError = Protect-DeepSecLogText -Text $_.Exception.Message -SensitiveValues $sensitiveValues
        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value $safeError
        Write-Host $safeError
        return 2
    }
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
        [string]$Provider,
        [string]$ExternalAIDataScope,
        [string]$ExternalAICostEstimate,
        [string]$ExternalAIRetentionPolicy
    )

    $consent = Get-DeepSecConsentValidation `
        -AllowExternalAI:$AllowExternalAI `
        -Provider $Provider `
        -ExternalAIDataScope $ExternalAIDataScope `
        -ExternalAICostEstimate $ExternalAICostEstimate `
        -ExternalAIRetentionPolicy $ExternalAIRetentionPolicy
    if (-not $consent.Valid) {
        Write-Host "ERROR/2 $($consent.ReasonCode): $($consent.Message)"
        return New-DeepSecConsentBlockedResult -Context $Context -Validation $consent
    }

    $pnpm = Get-Command pnpm -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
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
    $sensitiveValues = @(Get-DeepSecSensitiveEnvironmentValues)
    $safeProvider = Protect-DeepSecLogText -Text $Provider -SensitiveValues $sensitiveValues
    $safeCostEstimate = Protect-DeepSecLogText -Text $ExternalAICostEstimate -SensitiveValues $sensitiveValues
    $safeRetentionPolicy = Protect-DeepSecLogText -Text $ExternalAIRetentionPolicy -SensitiveValues $sensitiveValues
    Write-Host "DeepSec external provider: $safeProvider"
    Write-Host "DeepSec data scope: $($script:DeepSecExternalAiDataScope)"
    Write-Host "DeepSec estimated cost: $safeCostEstimate"
    Write-Host "DeepSec retention policy: $safeRetentionPolicy"
    $code = Invoke-DeepSecProviderReport `
        -Executable $pnpm.Source `
        -Arguments $args `
        -WorkingDirectory $deepSecRoot `
        -ReportPath $reportPath `
        -Context $Context
    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
        "External provider: $safeProvider"
        "Data scope: $($script:DeepSecExternalAiDataScope)"
        "Estimated cost: $safeCostEstimate"
        "Retention policy: $safeRetentionPolicy"
    )
    if ($code -eq 0 -and (Get-Content -Raw -LiteralPath $reportPath) -match "No files to process") {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            ""
            "INFO: DeepSec reused existing analyses; zero new analyses does not mean that the scan produced zero candidates."
            "Use ds -Revalidate when existing verdicts must be checked against the current source."
        )
    }
    if ($code -eq 0) {
        $reportText = Get-Content -Raw -LiteralPath $reportPath
        $exportMatches = [regex]::Matches($reportText, 'Exported\s+(\d+)\s+finding\(s\)')
        if ($exportMatches.Count -gt 0) {
            $activeFindingCount = [int]$exportMatches[$exportMatches.Count - 1].Groups[1].Value
            Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "Active exported findings: $activeFindingCount"
            if ($activeFindingCount -gt 0) {
                $code = 1
            }
        }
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
    foreach ($sourceSet in Get-ConfiguredModuleSourceSetDirectories -Context $Context) {
        foreach ($languageDirectoryName in @("java", "kotlin")) {
            $languageDirectory = Join-Path $sourceSet.AbsolutePath $languageDirectoryName
            if (-not (Test-Path -LiteralPath $languageDirectory -PathType Container)) {
                continue
            }
            $hasFiles = $null -ne (
                Get-ChildItem -LiteralPath $languageDirectory -Recurse -File -Filter $extension -ErrorAction SilentlyContinue |
                    Select-Object -First 1
            )
            if ($hasFiles) {
                $directories += Get-RelativePathText -BasePath $Context.Root -Path $languageDirectory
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
    $scope = @(
        (@($languageDirectories.kotlin) + @($languageDirectories.java)) |
            ForEach-Object { ([string]$_).Replace('\', '/') } |
            Sort-Object -Unique
    )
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
        if ($code -eq 4 -and $overallCode -eq 0) {
            $overallCode = 4
        }
        elseif ($code -ne 0 -and $code -ne 4 -and $overallCode -in @(0, 4)) {
            $overallCode = $code
        }
    }

    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "Minimum tokens: $minimumTokens"
    if ($overallCode -eq 4) {
        return New-CheckResult -Name "PMD CPD" -Report $reportPath -ExitCode 4 -State "FINDINGS" -ReasonCode "FINDINGS_PRESENT" -Scope $scope
    }
    if ($overallCode -ne 0) {
        return New-CheckResult -Name "PMD CPD" -Report $reportPath -ExitCode $overallCode -State "ERROR" -ReasonCode "TOOL_ERROR" -Scope $scope
    }
    return New-CheckResult -Name "PMD CPD" -Report $reportPath -ExitCode 0 -State "CLEAN" -ReasonCode "CLEAN" -Scope $scope
}

function Invoke-ComposeStabilityCommand {
    param([Parameter(Mandatory)]$Context)

    $projectText = Get-ProjectText -Context $Context
    if ($projectText -notmatch "com\.github\.skydoves\.compose\.stability\.analyzer" -and $projectText -notmatch "stability[.-]analyzer") {
        return New-ConfigurationResult -Context $Context -Name "compose stability analyzer" -ReportName "compose-stability.txt" -Message "Compose Stability Analyzer Gradle -pluginia ei ole konfiguroitu." -Instructions @(
            "Lisaa libs.versions.toml [plugins] -osioon: stability-analyzer = { id = `"com.github.skydoves.compose.stability.analyzer`", version = `"<Kotlin-yhteensopiva-versio>`" }",
            "Lisaa root build.gradle.kts: alias(libs.plugins.stability.analyzer) apply false",
            "Lisaa sovellusmoduulin build.gradle.kts plugins-osioon: alias(libs.plugins.stability.analyzer)",
            "Varmista aina pluginin dokumentaation Kotlin compatibility -taulukosta projektin Kotlin-versiolle sopiva pluginversio: https://skydoves.github.io/compose-stability-analyzer/"
        )
    }

    $tasks = if ($Context.Config.PSObject.Properties.Name -contains "StabilityCheckTasks") {
        @($Context.Config.StabilityCheckTasks)
    }
    else {
        @($Context.Config.StabilityCheckTask)
    }
    if ($tasks.Count -eq 0) {
        return New-ConfigurationResult -Context $Context -Name "compose stability analyzer" -ReportName "compose-stability.txt" -Message "Compose Stability Analyzer -taskia ei ole ilmoitettu." -Instructions @(
            "Ilmoita kaikki tarkistettavat taskit checks.stabilityTasks-taulukkona config/android-check.json-tiedostossa."
        )
    }

    $gradle = Get-GradleExecutable -Context $Context
    $reportPath = Join-Path $Context.ReportsDir "compose-stability.txt"
    $arguments = @("--no-daemon") + @($tasks) + @("--console=plain")
    $code = Invoke-NativeReport `
        -Executable $gradle `
        -Arguments $arguments `
        -WorkingDirectory $Context.Root `
        -ReportPath $reportPath `
        -Title "compose stability analyzer" `
        -Context $Context
    $reportText = Get-Content -Raw -LiteralPath $reportPath -Encoding utf8

    if ($code -eq 0 -and $reportText -match '(?i)No stability baseline found') {
        return New-CheckResult -Name "compose stability analyzer" -Report $reportPath -ExitCode 1 -State "FINDINGS" -ReasonCode "BASELINE_MISSING"
    }
    if ($code -eq 0) {
        return New-CheckResult -Name "compose stability analyzer" -Report $reportPath -ExitCode 0 -State "CLEAN" -ReasonCode "CLEAN"
    }
    if ($null -ne $script:LastManagedProcessResult -and $script:LastManagedProcessResult.TimedOut) {
        return New-CheckResult -Name "compose stability analyzer" -Report $reportPath -ExitCode $code -State "ERROR" -ReasonCode "TIMEOUT"
    }

    $failedTasks = @(
        [regex]::Matches($reportText, "(?im)Execution failed for task ['`"](?<Task>[^'`"]+)['`"]") |
            ForEach-Object { $_.Groups["Task"].Value }
    )
    $onlyStabilityTasksFailed =
        $failedTasks.Count -gt 0 -and
        @($failedTasks | Where-Object { $_ -notmatch '(?i)(?:^|:)[A-Za-z0-9_-]*stabilityCheck$' }).Count -eq 0
    $hasTechnicalFailure =
        $reportText -match '(?i)Dependency verification failed|Could not resolve|Could not compile|Configuration cache state could not be cached|Gradle build daemon disappeared'
    if (
        $onlyStabilityTasksFailed -and
        -not $hasTechnicalFailure -and
        $reportText -match '(?i)Stability check failed!'
    ) {
        return New-CheckResult -Name "compose stability analyzer" -Report $reportPath -ExitCode 1 -State "FINDINGS" -ReasonCode "STABILITY_CHANGES"
    }

    return New-CheckResult -Name "compose stability analyzer" -Report $reportPath -ExitCode $code -State "ERROR" -ReasonCode "TOOL_ERROR"
}

function Invoke-ComposeRulesCommand {
    param([Parameter(Mandatory)]$Context)

    $projectText = Get-ProjectText -Context $Context
    $composeRulesGroupPattern = 'io\.nlopez\.compose\.rules'
    $hasDetektRules = $projectText -match "(?im)${composeRulesGroupPattern}:detekt" -or
        $projectText -match "(?im)group\s*=\s*['""]$composeRulesGroupPattern['""].*name\s*=\s*['""]detekt['""]" -or
        $projectText -match "(?im)name\s*=\s*['""]detekt['""].*group\s*=\s*['""]$composeRulesGroupPattern['""]"
    $hasKtlintRules = $projectText -match "(?im)${composeRulesGroupPattern}:ktlint" -or
        $projectText -match "(?im)group\s*=\s*['""]$composeRulesGroupPattern['""].*name\s*=\s*['""]ktlint['""]" -or
        $projectText -match "(?im)name\s*=\s*['""]ktlint['""].*group\s*=\s*['""]$composeRulesGroupPattern['""]"
    if (-not $hasDetektRules -and -not $hasKtlintRules) {
        return New-ConfigurationResult -Context $Context -Name "compose-rules" -ReportName "compose-rules.txt" -Message "mrmans0n/compose-rules ei ole konfiguroitu detekt- tai ktlint-saeaentoihin." -Instructions @(
            "Valitse projektin Detekt- ja ktlint-versioihin yhteensopiva Compose Rules -versio virallisesta compatibility matrixista.",
            "Lisaa version catalogiin io.nlopez.compose.rules:detekt ja tarvittaessa io.nlopez.compose.rules:ktlint.",
            "Lisaa sovellusmoduulin build.gradle.kts dependencies-osioon detektPlugins(...) ja ktlintia kayttavissa projekteissa ktlintRuleset(...)."
        )
    }

    $ktlintTasks = if ($Context.Config.PSObject.Properties.Name -contains "KtlintTasks") {
        @($Context.Config.KtlintTasks)
    }
    else {
        @($Context.Config.KtlintTask)
    }
    $detektTasks = if ($Context.Config.PSObject.Properties.Name -contains "DetektTasks") {
        @($Context.Config.DetektTasks)
    }
    else {
        @($Context.Config.DetektTask)
    }

    if ($hasKtlintRules -and $hasDetektRules) {
        return Invoke-SharedGradleTaskReports `
            -Context $Context `
            -Task (@($ktlintTasks) + @($detektTasks)) `
            -Views @(
                [pscustomobject]@{ ReportName = "compose-rules-ktlint.txt"; Title = "compose-rules ktlint"; Kind = "Ktlint"; Tasks = @($ktlintTasks) }
                [pscustomobject]@{ ReportName = "compose-rules-detekt.txt"; Title = "compose-rules detekt"; Kind = "Detekt"; Tasks = @($detektTasks) }
            ) `
            -SnapshotReportName "compose-rules-gradle.txt" `
            -SnapshotTitle "compose-rules ktlint + detekt"
    }

    $ktlintResult = if ($hasKtlintRules) {
        Invoke-GradleTaskReport `
            -Context $Context `
            -Task $ktlintTasks `
            -ReportName "compose-rules-ktlint.txt" `
            -Title "compose-rules ktlint" `
            -StaticAnalysisFindingPolicy "Ktlint"
    }
    else {
        New-SkipResult `
            -Context $Context `
            -Name "compose-rules ktlint" `
            -ReportName "compose-rules-ktlint.txt" `
            -Reason "Compose Rules -ktlint-saeaentokirjastoa ei ole konfiguroitu." `
            -InstallCommand "Lisaa io.nlopez.compose.rules:ktlint ktlintRuleset-riippuvuudeksi." `
            -NotApplicable
    }
    $detektResult = if ($hasDetektRules) {
        Invoke-GradleTaskReport `
            -Context $Context `
            -Task $detektTasks `
            -ReportName "compose-rules-detekt.txt" `
            -Title "compose-rules detekt" `
            -StaticAnalysisFindingPolicy "Detekt"
    }
    else {
        New-SkipResult `
            -Context $Context `
            -Name "compose-rules detekt" `
            -ReportName "compose-rules-detekt.txt" `
            -Reason "Compose Rules -Detekt-saeaentokirjastoa ei ole konfiguroitu." `
            -InstallCommand "Lisaa io.nlopez.compose.rules:detekt detektPlugins-riippuvuudeksi ja aktivoi saeaennoet detekt.yml-tiedostossa." `
            -NotApplicable
    }
    $results = @($ktlintResult, $detektResult)

    $snapshotPath = Join-Path $Context.ReportsDir "compose-rules-gradle.txt"
    Write-ReportHeader -Path $snapshotPath -Title "compose-rules ktlint + detekt" -Context $Context -CommandText "separate Gradle task reports"
    foreach ($reportName in @("compose-rules-ktlint.txt", "compose-rules-detekt.txt")) {
        Add-Content -LiteralPath $snapshotPath -Encoding utf8 -Value @(
            "== $reportName =="
            (Get-Content -Raw -LiteralPath (Join-Path $Context.ReportsDir $reportName))
            ""
        )
    }
    return $results
}

function Invoke-GoogleAndroidSecurityCommand {
    param([Parameter(Mandatory)]$Context)

    if (-not (Test-GoogleAndroidSecurityLintConfigured -Context $Context)) {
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
    try {
        $processResult = Invoke-ManagedProcess `
            -Executable $gradle `
            -Arguments @(
                "--no-daemon",
                "--no-configuration-cache",
                $Context.Config.DependencyInsightTask,
                "--configuration",
                $Configuration,
                "--dependency",
                "io.sentry",
                "--console=plain"
            ) `
            -WorkingDirectory $Context.Root `
            -Environment (Get-NativeProcessEnvironment) `
            -TimeoutSeconds 1200
        $outputText = "$($processResult.StandardOutput)`n$($processResult.StandardError)"
        if (-not [string]::IsNullOrWhiteSpace($outputText)) {
            Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value $outputText
            Write-Host $outputText
        }
        $code = if ($processResult.TimedOut) { 2 } else { [int]$processResult.ExitCode }
        $containsSentry = $outputText -match "io[.]sentry"
        return [pscustomobject]@{
            ExitCode = $code
            ContainsSentry = $containsSentry
            ContainsForbiddenSentry = $outputText -match "sentry-android-replay|sentry-android-ndk|sentry-native-ndk"
            TimedOut = [bool]$processResult.TimedOut
        }
    }
    catch {
        Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value $_.Exception.Message
        return [pscustomobject]@{
            ExitCode = 2
            ContainsSentry = $false
            ContainsForbiddenSentry = $false
            TimedOut = $false
        }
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

function Get-CodeQlGitState {
    param([Parameter(Mandatory)]$Context)

    $git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $git) {
        throw "git ei ole PATHissa."
    }
    $headResult = Invoke-ManagedProcess `
        -Executable $git.Source `
        -Arguments @("rev-parse", "HEAD") `
        -WorkingDirectory $Context.Root `
        -Environment (Get-NativeProcessEnvironment) `
        -TimeoutSeconds 30
    $headSha = ([string]$headResult.StandardOutput).Trim()
    if ($headResult.TimedOut -or $headResult.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($headSha)) {
        throw "Nykyista Git commit-SHA:ta ei voitu ratkaista."
    }
    $statusResult = Invoke-ManagedProcess `
        -Executable $git.Source `
        -Arguments @("status", "--porcelain=v1", "--untracked-files=all") `
        -WorkingDirectory $Context.Root `
        -Environment (Get-NativeProcessEnvironment) `
        -TimeoutSeconds 60
    if ($statusResult.TimedOut -or $statusResult.ExitCode -ne 0) {
        throw "Git-tyopuun tilaa ei voitu lukea."
    }
    return [pscustomobject]@{
        Executable = $git.Source
        HeadSha = $headSha
        Dirty = -not [string]::IsNullOrWhiteSpace([string]$statusResult.StandardOutput)
    }
}

function Get-CodeQlRemoteOutcome {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)]$GitState,
        [AllowEmptyString()][string]$WorkflowPath,
        [switch]$CurrentCommit
    )

    if ([string]::IsNullOrWhiteSpace($WorkflowPath)) {
        return [pscustomobject]@{
            State = "NOT_APPLICABLE"
            ReasonCode = "REMOTE_WORKFLOW_NOT_CONFIGURED"
            AnalyzedSha = ""
            Lines = @("REMOTE: NOT_APPLICABLE - .github/workflows/codeql.yml tai codeql.yaml puuttuu.")
        }
    }
    try {
        $gh = Resolve-LockedToolExecutable -Id 'github-cli'
        $repoResult = Invoke-ManagedProcess `
            -Executable $gh `
            -Arguments @("repo", "view", "--json", "nameWithOwner,defaultBranchRef") `
            -WorkingDirectory $Context.Root `
            -Environment (Get-NativeProcessEnvironment) `
            -TimeoutSeconds 60
        $repoText = ([string]$repoResult.StandardOutput).Trim()
        if ($repoResult.TimedOut -or $repoResult.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($repoText)) {
            throw "GitHub-repositorion oletushaaraa ei voitu ratkaista."
        }
        $repo = $repoText | ConvertFrom-Json -ErrorAction Stop
        $branchName = [string]$repo.defaultBranchRef.name
        $nameWithOwner = [string]$repo.nameWithOwner
        if ([string]::IsNullOrWhiteSpace($branchName) -or [string]::IsNullOrWhiteSpace($nameWithOwner)) {
            throw "GitHub-repositorion nimi tai oletushaara puuttuu vastauksesta."
        }
        $commitResult = Invoke-ManagedProcess `
            -Executable $gh `
            -Arguments @("api", "repos/$nameWithOwner/commits/$branchName", "--jq", ".sha") `
            -WorkingDirectory $Context.Root `
            -Environment (Get-NativeProcessEnvironment) `
            -TimeoutSeconds 60
        $defaultSha = ([string]$commitResult.StandardOutput).Trim()
        if ($commitResult.TimedOut -or $commitResult.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($defaultSha)) {
            throw "Oletushaaran uusinta commit-SHA:ta ei voitu ratkaista."
        }
        $expectedSha = if ($CurrentCommit) { [string]$GitState.HeadSha } else { $defaultSha }
        $workflowName = Split-Path -Leaf $WorkflowPath
        $fields = "status,conclusion,displayTitle,workflowName,headBranch,headSha,event,databaseId,createdAt,url"
        $runArguments = @("run", "list", "--workflow", $workflowName)
        if ($CurrentCommit) {
            $runArguments += @("--commit", $expectedSha)
        }
        else {
            $runArguments += @("--branch", $branchName)
        }
        $runArguments += @("--limit", "1", "--json", $fields)
        $runResult = Invoke-ManagedProcess `
            -Executable $gh `
            -Arguments $runArguments `
            -WorkingDirectory $Context.Root `
            -Environment (Get-NativeProcessEnvironment) `
            -TimeoutSeconds 120
        $runText = ([string]$runResult.StandardOutput).Trim()
        if ($runResult.TimedOut -or $runResult.ExitCode -ne 0) {
            $runError = ([string]$runResult.StandardError).Trim()
            if (
                -not $runResult.TimedOut -and
                $runError -match '(?i)(could not find any workflows named|HTTP\s+404:\s+workflow\s+\S+\s+not found on the default branch)'
            ) {
                return [pscustomobject]@{
                    State = "NOT_APPLICABLE"
                    ReasonCode = "REMOTE_WORKFLOW_NOT_PUBLISHED"
                    AnalyzedSha = ""
                    Lines = @("REMOTE: NOT_APPLICABLE - paikallinen CodeQL-workflow ei ole viela GitHubin oletushaarassa.")
                }
            }
            throw "CodeQL-workflow-tilaa ei voitu lukea: $runError"
        }
        $runs = if ([string]::IsNullOrWhiteSpace($runText)) { @() } else { @($runText | ConvertFrom-Json -ErrorAction Stop) }
        if ($runs.Count -eq 0) {
            return [pscustomobject]@{
                State = "NOT_APPLICABLE"
                ReasonCode = "REMOTE_WORKFLOW_HAS_NO_RUNS"
                AnalyzedSha = ""
                Lines = @("REMOTE: NOT_APPLICABLE - CodeQL-workflow on julkaistu, mutta GitHub Actions -ajoja ei ole viela valmistunut.")
            }
        }
        $latest = $runs[0]
        $runLine = "{0}`t{1}`t{2}`t{3}`t{4}`t{5}`t{6}`t{7}" -f $latest.status, $latest.conclusion, $latest.displayTitle, $latest.workflowName, $latest.headBranch, $latest.event, $latest.databaseId, $latest.createdAt
        $lines = @(
            "Scope: $(if ($CurrentCommit) { "GitHub-ajo paikalliselle HEAD-commitille $expectedSha" } else { "GitHubin oletushaara $branchName commitissa $expectedSha" })"
            $runLine
        )
        if ([string]$latest.headSha -ne $expectedSha) {
            return [pscustomobject]@{ State = "ERROR"; ReasonCode = "STALE_REMOTE_RUN"; AnalyzedSha = [string]$latest.headSha; Lines = $lines + "REMOTE: ERROR - CodeQL-ajon SHA $($latest.headSha) ei vastaa odotettua SHA:ta $expectedSha." }
        }
        if ([string]$latest.status -ne "completed") {
            return [pscustomobject]@{ State = "ERROR"; ReasonCode = "REMOTE_RUN_INCOMPLETE"; AnalyzedSha = $expectedSha; Lines = $lines + "REMOTE: ERROR - CodeQL-ajo ei ole valmis: $($latest.status)." }
        }
        if ([string]$latest.conclusion -ne "success") {
            return [pscustomobject]@{ State = "ERROR"; ReasonCode = "REMOTE_RUN_FAILED"; AnalyzedSha = $expectedSha; Lines = $lines + "REMOTE: ERROR - CodeQL-ajo paattyi tilaan $($latest.conclusion): $($latest.url)" }
        }

        $openAlertCount = 0
        if ($expectedSha -eq $defaultSha) {
            $alertsResult = Invoke-ManagedProcess `
                -Executable $gh `
                -Arguments @("api", "--paginate", "--slurp", "repos/$nameWithOwner/code-scanning/alerts?state=open&tool_name=CodeQL&per_page=100") `
                -WorkingDirectory $Context.Root `
                -Environment (Get-NativeProcessEnvironment) `
                -TimeoutSeconds 120
            $alertsText = ([string]$alertsResult.StandardOutput).Trim()
            if ($alertsResult.TimedOut -or $alertsResult.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($alertsText)) {
                throw "Avoimia CodeQL-halytyksia ei voitu lukea."
            }
            if ($alertsText -notmatch '^\[\s*\[\s*\]\s*\]$' -and $alertsText -notmatch '^\s*\[\s*\]\s*$') {
                $alertPages = @($alertsText | ConvertFrom-Json -ErrorAction Stop)
                foreach ($page in $alertPages) {
                    if ($page -is [System.Array]) {
                        foreach ($alert in $page) {
                            if ($null -ne $alert) {
                                $openAlertCount++
                            }
                        }
                    }
                    elseif ($null -ne $page) {
                        $openAlertCount++
                    }
                }
            }
        }
        if ($openAlertCount -gt 0) {
            return [pscustomobject]@{ State = "FINDINGS"; ReasonCode = "REMOTE_ALERTS_OPEN"; AnalyzedSha = $expectedSha; FindingCount = $openAlertCount; Lines = $lines + "REMOTE: FINDINGS - avoimia CodeQL-halytyksia: $openAlertCount; $($latest.url)" }
        }
        return [pscustomobject]@{ State = "CLEAN"; ReasonCode = "CLEAN"; AnalyzedSha = $expectedSha; Lines = $lines + "REMOTE: CLEAN - workflow onnistui ja avoimia CodeQL-halytyksia ei ole: $($latest.url)" }
    }
    catch {
        return [pscustomobject]@{
            State = "ERROR"
            ReasonCode = "REMOTE_STATE_UNAVAILABLE"
            AnalyzedSha = ""
            Lines = @("REMOTE: ERROR - $($_.Exception.Message)")
        }
    }
}

function ConvertTo-CodeQlSha256 {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $algorithm = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
        return ([BitConverter]::ToString($algorithm.ComputeHash($bytes))).Replace("-", "").ToLowerInvariant()
    }
    finally {
        $algorithm.Dispose()
    }
}

function Get-CodeQlInputFingerprint {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)]$GitState,
        [Parameter(Mandatory)][string]$CodeQlVersion
    )

    $filesResult = Invoke-ManagedProcess `
        -Executable $GitState.Executable `
        -Arguments @("ls-files", "--cached", "--others", "--exclude-standard", "-z") `
        -WorkingDirectory $Context.Root `
        -Environment (Get-NativeProcessEnvironment) `
        -TimeoutSeconds 120
    if ($filesResult.TimedOut -or $filesResult.ExitCode -ne 0) {
        throw "CodeQL-input-tiedostoja ei voitu luetteloida Gitista."
    }
    $relativePaths = @(([string]$filesResult.StandardOutput).Split([char]0) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $relevantPaths = @(
        $relativePaths |
            Where-Object {
                $normalized = ([string]$_).Replace("\", "/")
                $leaf = Split-Path -Leaf $normalized
                $extension = [IO.Path]::GetExtension($normalized).ToLowerInvariant()
                $extension -in @(".java", ".kt", ".kts", ".gradle") -or
                    $leaf -in @("gradle.properties", "libs.versions.toml", "gradle-wrapper.properties", "gradle-wrapper.jar", "AndroidManifest.xml") -or
                    $normalized -eq "config/android-check.json"
            } |
            Sort-Object -Unique
    )
    $records = [System.Collections.Generic.List[string]]::new()
    $records.Add("codeql=$CodeQlVersion")
    $records.Add("suite=$($script:CodeQlQuerySuite)")
    $records.Add("kotlinCompilerStrategy=$($script:CodeQlKotlinCompilerStrategy)")
    $records.Add("tasks=$(@($Context.Config.BuildTasks) -join ',')")
    foreach ($relativePath in $relevantPaths) {
        $fullPath = Join-Path $Context.Root ([string]$relativePath).Replace("/", "\")
        if (Test-Path -LiteralPath $fullPath -PathType Leaf) {
            $hash = (Get-FileHash -LiteralPath $fullPath -Algorithm SHA256).Hash.ToLowerInvariant()
            $records.Add("$relativePath`0$hash")
        }
    }
    return [pscustomobject]@{
        Fingerprint = ConvertTo-CodeQlSha256 -Text ($records -join "`n")
        FileCount = $relevantPaths.Count
    }
}

function Get-CodeQlSarifSummary {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "CodeQL SARIF -raportti puuttuu: $Path"
    }
    $sarif = Get-Content -Raw -LiteralPath $Path -Encoding utf8 | ConvertFrom-Json -ErrorAction Stop
    $findings = [System.Collections.Generic.List[object]]::new()
    $expectedProductionSources = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $extractedSources = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $invocationCount = 0
    $diagnosticCount = 0
    foreach ($run in @($sarif.runs)) {
        foreach ($invocation in @($run.invocations | Where-Object { $null -ne $_ })) {
            $invocationCount++
            if (
                $null -eq $invocation.PSObject.Properties["executionSuccessful"] -or
                -not [bool]$invocation.executionSuccessful
            ) {
                throw "CodeQL SARIF ilmoittaa epaonnistuneesta analyysiajosta."
            }

            foreach ($notification in @($invocation.toolExecutionNotifications | Where-Object { $null -ne $_ })) {
                $descriptorId = [string]$notification.descriptor.id
                if ($descriptorId -in @("java/diagnostics/extraction-errors", "java/diagnostics/extraction-warnings")) {
                    $diagnosticCount++
                }
                if ($descriptorId -notin @("java/baseline/expected-extracted-files", "java/diagnostics/successfully-extracted-files")) {
                    continue
                }

                foreach ($location in @($notification.locations | Where-Object { $null -ne $_ })) {
                    $uri = [string]$location.physicalLocation.artifactLocation.uri
                    if ([string]::IsNullOrWhiteSpace($uri)) {
                        continue
                    }
                    $normalizedUri = $uri.Replace("\", "/").TrimStart(".", "/")
                    if ($descriptorId -eq "java/diagnostics/successfully-extracted-files") {
                        [void]$extractedSources.Add($normalizedUri)
                    }
                    elseif ($normalizedUri -match '(?i)(^|/)src/main/.*\.(java|kt)$') {
                        [void]$expectedProductionSources.Add($normalizedUri)
                    }
                }
            }
        }

        foreach ($result in @($run.results)) {
            if ($null -eq $result) {
                continue
            }
            $location = @($result.locations) | Select-Object -First 1
            $physicalLocation = if ($null -ne $location) { $location.physicalLocation } else { $null }
            $artifactLocation = if ($null -ne $physicalLocation) { $physicalLocation.artifactLocation } else { $null }
            $region = if ($null -ne $physicalLocation) { $physicalLocation.region } else { $null }
            $findings.Add([pscustomobject]@{
                RuleId = [string]$result.ruleId
                Message = [string]$result.message.text
                Path = if ($null -ne $artifactLocation) { [string]$artifactLocation.uri } else { "" }
                Line = if ($null -ne $region) { [int]$region.startLine } else { 0 }
            })
        }
    }

    if ($invocationCount -eq 0) {
        throw "CodeQL SARIF ei sisalla analyysiajon valmistumistietoa."
    }
    if ($expectedProductionSources.Count -eq 0) {
        throw "CodeQL-kattavuutta ei voitu varmistaa: SARIF ei ilmoita odotettuja src/main Java/Kotlin -lahteita."
    }

    $missingProductionSources = @(
        $expectedProductionSources |
            Where-Object { -not $extractedSources.Contains($_) } |
            Sort-Object
    )
    if ($missingProductionSources.Count -gt 0) {
        $example = $missingProductionSources | Select-Object -First 1
        throw "CodeQL-kattavuus on puutteellinen: $($missingProductionSources.Count)/$($expectedProductionSources.Count) src/main Java/Kotlin -lahdetta jai purkamatta. Esimerkki: $example"
    }

    return [pscustomobject]@{
        FindingCount = $findings.Count
        Findings = @($findings)
        ProductionSourceCount = $expectedProductionSources.Count
        ProductionCoveredCount = $expectedProductionSources.Count - $missingProductionSources.Count
        DiagnosticCount = $diagnosticCount
    }
}

function Resolve-CodeQlExecutableForCheck {
    try {
        return Resolve-LockedToolExecutable -Id 'codeql'
    }
    catch {
        $definition = Get-LockedToolDefinition -Id 'codeql'
        $autoInstallProperty = $definition.PSObject.Properties["autoInstallDuringCheck"]
        if ($null -eq $autoInstallProperty -or -not [bool]$autoInstallProperty.Value) {
            throw
        }
        $installer = Join-Path (Split-Path -Parent $PSScriptRoot) "tools\Install-AndroidCheckTools.ps1"
        Write-Host "LOCAL WORKTREE: CodeQL $($definition.version) puuttuu; ql lataa ja asentaa lukitun bundlen kerran yhteiseen valimuistiin."
        & $installer -Install -Tool codeql 6>&1 | ForEach-Object { Write-Host $_ }
        return Resolve-LockedToolExecutable -Id 'codeql'
    }
}

function Remove-CodeQlWorkDirectory {
    param(
        [Parameter(Mandatory)][string]$BasePath,
        [Parameter(Mandatory)][string]$TargetPath
    )

    if (-not (Test-Path -LiteralPath $TargetPath)) {
        return
    }
    $resolvedBase = [IO.Path]::GetFullPath($BasePath).TrimEnd("\", "/") + [IO.Path]::DirectorySeparatorChar
    $resolvedTarget = [IO.Path]::GetFullPath($TargetPath)
    if (-not $resolvedTarget.StartsWith($resolvedBase, [StringComparison]::OrdinalIgnoreCase)) {
        throw "CodeQL-tyohakemisto ei ole sallitun juuren alla: $resolvedTarget"
    }
    Remove-Item -LiteralPath $resolvedTarget -Recurse -Force
}

function Assert-CodeQlLocalCliUseAllowed {
    param(
        [Parameter(Mandatory)]$Context,
        [switch]$VerifiedRemoteCodeQl
    )

    if ($VerifiedRemoteCodeQl) {
        return
    }
    if ([string]$env:ANDROID_CHECK_CODEQL_LICENSED_USE -in @("1", "true", "TRUE")) {
        return
    }

    $gh = Resolve-LockedToolExecutable -Id 'github-cli'
    $repoResult = Invoke-ManagedProcess `
        -Executable $gh `
        -Arguments @("repo", "view", "--json", "nameWithOwner,visibility") `
        -WorkingDirectory $Context.Root `
        -Environment (Get-NativeProcessEnvironment) `
        -TimeoutSeconds 60
    $repoText = ([string]$repoResult.StandardOutput).Trim()
    if ($repoResult.TimedOut -or $repoResult.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($repoText)) {
        throw "Paikallisen CodeQL CLI:n kayttooikeutta ei voitu varmistaa GitHubista. Julkinen GitHub-repo toimii automaattisesti; lisensoidussa yksityiskaytossa aseta ANDROID_CHECK_CODEQL_LICENSED_USE=1."
    }
    $repo = $repoText | ConvertFrom-Json -ErrorAction Stop
    if ([string]$repo.visibility -ne "PUBLIC") {
        throw "Paikallista CodeQL CLI -analyysia ei kaynnistetty, koska repo ei ole julkinen GitHub-repo. GitHub Code Security -lisensoidussa kaytossa aseta ANDROID_CHECK_CODEQL_LICENSED_USE=1."
    }
}

function Invoke-CodeQlLocalOutcome {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)]$GitState,
        [Parameter(Mandatory)][string]$ReportPath,
        [switch]$VerifiedRemoteCodeQl
    )

    try {
        Assert-CodeQlLocalCliUseAllowed -Context $Context -VerifiedRemoteCodeQl:$VerifiedRemoteCodeQl
        $definition = Get-LockedToolDefinition -Id 'codeql'
        $codeQlVersion = [string]$definition.version
        $fingerprintBefore = Get-CodeQlInputFingerprint -Context $Context -GitState $GitState -CodeQlVersion $codeQlVersion
        if ($fingerprintBefore.FileCount -eq 0) {
            return [pscustomobject]@{ State = "NOT_APPLICABLE"; ReasonCode = "NO_CODEQL_INPUTS"; FindingCount = 0; DiagnosticCount = 0; Lines = @("LOCAL WORKTREE: NOT_APPLICABLE - Java/Kotlin- tai build-inputteja ei loytynyt.") }
        }
        $cacheRoot = Join-Path $Context.ReportsRoot ".codeql-cache"
        $cacheMetadataPath = Join-Path $cacheRoot "local-result.json"
        $cacheSarifPath = Join-Path $cacheRoot "local-result.sarif"
        $currentSarifPath = Join-Path $Context.ReportsDir "codeql.sarif"
        if ((Test-Path -LiteralPath $cacheMetadataPath -PathType Leaf) -and (Test-Path -LiteralPath $cacheSarifPath -PathType Leaf)) {
            try {
                $cache = Get-Content -Raw -LiteralPath $cacheMetadataPath -Encoding utf8 | ConvertFrom-Json -ErrorAction Stop
                if ([string]$cache.fingerprint -eq $fingerprintBefore.Fingerprint -and [string]$cache.codeQlVersion -eq $codeQlVersion) {
                    Copy-Item -LiteralPath $cacheSarifPath -Destination $currentSarifPath -Force
                    $cachedSummary = Get-CodeQlSarifSummary -Path $currentSarifPath
                    $fingerprintAfterCache = Get-CodeQlInputFingerprint -Context $Context -GitState $GitState -CodeQlVersion $codeQlVersion
                    if ($fingerprintAfterCache.Fingerprint -ne $fingerprintBefore.Fingerprint) {
                        throw "Paikalliset CodeQL-inputit muuttuivat valimuistituloksen varmennuksen aikana."
                    }
                    $cachedState = if ($cachedSummary.FindingCount -gt 0) { "FINDINGS" } else { "CLEAN" }
                    return [pscustomobject]@{
                        State = $cachedState
                        ReasonCode = if ($cachedState -eq "CLEAN") { "LOCAL_CACHE_CLEAN" } else { "LOCAL_CACHE_FINDINGS" }
                        FindingCount = $cachedSummary.FindingCount
                        DiagnosticCount = $cachedSummary.DiagnosticCount
                        Lines = @("LOCAL WORKTREE: $cachedState - varmennettu valimuistiosuma; tuotantolahteet $($cachedSummary.ProductionCoveredCount)/$($cachedSummary.ProductionSourceCount), loydoksia $($cachedSummary.FindingCount), diagnostiikkoja $($cachedSummary.DiagnosticCount).")
                    }
                }
            }
            catch {
                Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value "LOCAL CACHE: ohitettiin virheellisena tai muuttuneena: $($_.Exception.Message)"
            }
        }

        $codeQl = Resolve-CodeQlExecutableForCheck
        $gradle = Get-GradleExecutable -Context $Context
        $buildTasks = @($Context.Config.BuildTasks | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
        if ($buildTasks.Count -eq 0) {
            throw "config/android-check.json ei maarita paikallisen CodeQL-analyysin buildTasks-tehtavia."
        }
        $workBase = Join-Path $Context.ReportsRoot ".codeql-work"
        $workRoot = Join-Path $workBase $Context.RunId
        $databasePath = Join-Path $workRoot "database"
        New-Item -ItemType Directory -Force -Path $workRoot | Out-Null
        try {
            $buildArguments = @("clean") + $buildTasks + @(
                "-Pkotlin.compiler.execution.strategy=$($script:CodeQlKotlinCompilerStrategy)",
                "--no-daemon",
                "--console=plain",
                "--no-build-cache"
            )
            $buildCommand = Join-ProcessArguments -Arguments (@($gradle) + $buildArguments)
            $createArguments = @(
                "database", "create", $databasePath,
                "--language=java-kotlin",
                "--source-root=$($Context.Root)",
                "--working-dir=$($Context.Root)",
                "--command=$buildCommand",
                "--overwrite",
                "--threads=0"
            )
            Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value @(
                "LOCAL: CodeQL $codeQlVersion"
                "LOCAL: input fingerprint $($fingerprintBefore.Fingerprint)"
                "LOCAL: input files $($fingerprintBefore.FileCount)"
                "LOCAL: build tasks $($buildTasks -join ', ')"
                "LOCAL: Kotlin compiler strategy $($script:CodeQlKotlinCompilerStrategy)"
                "LOCAL: database create alkaa; ensimmainen ajo voi kestaa ja asentaa riippuvuuksia."
            )
            Write-Host "LOCAL WORKTREE: analysoidaan CodeQL $codeQlVersion -bundella ($($buildTasks -join ', '))."
            $createResult = Invoke-ManagedProcess `
                -Executable $codeQl `
                -Arguments $createArguments `
                -WorkingDirectory $Context.Root `
                -Environment (Get-NativeProcessEnvironment) `
                -TimeoutSeconds $script:CodeQlCreateTimeoutSeconds
            Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value @(
                "== codeql database create stdout =="
                ([string]$createResult.StandardOutput)
                "== codeql database create stderr =="
                ([string]$createResult.StandardError)
            )
            if ($createResult.TimedOut) {
                throw "CodeQL-tietokannan luonti aikakatkaistiin."
            }
            if ($createResult.ExitCode -ne 0) {
                throw "CodeQL-tietokannan luonti epaonnistui exit-koodilla $($createResult.ExitCode)."
            }
            $analyzeArguments = @(
                "database", "analyze", $databasePath,
                $script:CodeQlQuerySuite,
                "--format=sarif-latest",
                "--output=$currentSarifPath",
                "--threads=0"
            )
            $analyzeResult = Invoke-ManagedProcess `
                -Executable $codeQl `
                -Arguments $analyzeArguments `
                -WorkingDirectory $Context.Root `
                -Environment (Get-NativeProcessEnvironment) `
                -TimeoutSeconds $script:CodeQlAnalyzeTimeoutSeconds
            Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value @(
                "== codeql database analyze stdout =="
                ([string]$analyzeResult.StandardOutput)
                "== codeql database analyze stderr =="
                ([string]$analyzeResult.StandardError)
            )
            if ($analyzeResult.TimedOut) {
                throw "CodeQL-kyselyajo aikakatkaistiin."
            }
            if ($analyzeResult.ExitCode -ne 0) {
                throw "CodeQL-kyselyajo epaonnistui exit-koodilla $($analyzeResult.ExitCode)."
            }
            $summary = Get-CodeQlSarifSummary -Path $currentSarifPath
            $fingerprintAfter = Get-CodeQlInputFingerprint -Context $Context -GitState $GitState -CodeQlVersion $codeQlVersion
            if ($fingerprintAfter.Fingerprint -ne $fingerprintBefore.Fingerprint) {
                throw "Paikalliset CodeQL-inputit muuttuivat analyysin aikana; tulosta ei hyvaksyta."
            }
            Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value "== local CodeQL findings ($($summary.FindingCount)) =="
            Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value @(
                "LOCAL: production source coverage $($summary.ProductionCoveredCount)/$($summary.ProductionSourceCount)"
                "LOCAL: extraction diagnostics $($summary.DiagnosticCount)"
            )
            foreach ($finding in @($summary.Findings)) {
                Add-Content -LiteralPath $ReportPath -Encoding utf8 -Value ("{0}:{1}: {2}: {3}" -f $finding.Path, $finding.Line, $finding.RuleId, $finding.Message)
            }
            New-Item -ItemType Directory -Force -Path $cacheRoot | Out-Null
            Copy-Item -LiteralPath $currentSarifPath -Destination $cacheSarifPath -Force
            [ordered]@{
                schemaVersion = 1
                fingerprint = $fingerprintBefore.Fingerprint
                codeQlVersion = $codeQlVersion
                querySuite = $script:CodeQlQuerySuite
                buildTasks = $buildTasks
                findingCount = $summary.FindingCount
                completedAt = [DateTimeOffset]::Now.ToString('o')
            } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $cacheMetadataPath -Encoding utf8
            $state = if ($summary.FindingCount -gt 0) { "FINDINGS" } else { "CLEAN" }
            return [pscustomobject]@{
                State = $state
                ReasonCode = if ($state -eq "CLEAN") { "LOCAL_SCAN_CLEAN" } else { "LOCAL_FINDINGS_PRESENT" }
                FindingCount = $summary.FindingCount
                DiagnosticCount = $summary.DiagnosticCount
                Lines = @("LOCAL WORKTREE: $state - CodeQL CLI varmisti tuotantolahteet $($summary.ProductionCoveredCount)/$($summary.ProductionSourceCount); inputteja $($fingerprintBefore.FileCount), loydoksia $($summary.FindingCount), diagnostiikkoja $($summary.DiagnosticCount).")
            }
        }
        finally {
            Remove-CodeQlWorkDirectory -BasePath $workBase -TargetPath $workRoot
        }
    }
    catch {
        return [pscustomobject]@{
            State = "ERROR"
            ReasonCode = "LOCAL_ANALYSIS_ERROR"
            FindingCount = 0
            DiagnosticCount = 1
            Lines = @("LOCAL WORKTREE: ERROR - $($_.Exception.Message)")
        }
    }
}

function Invoke-CodeQlCheckCommand {
    param(
        [Parameter(Mandatory)]$Context,
        [switch]$CurrentCommit
    )

    Ensure-ReportsDir -Context $Context
    $reportPath = Join-Path $Context.ReportsDir "codeql.txt"
    Write-ReportHeader `
        -Path $reportPath `
        -Title "codeql-check" `
        -Context $Context `
        -CommandText "GitHub CodeQL baseline + automatic local working-tree CodeQL CLI analysis"
    $workflowPath = @(
        (Join-Path $Context.Root ".github\workflows\codeql.yml"),
        (Join-Path $Context.Root ".github\workflows\codeql.yaml")
    ) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1

    try {
        $gitState = Get-CodeQlGitState -Context $Context
    }
    catch {
        $gitState = $null
        $gitError = $_.Exception.Message
    }
    $remoteOutcome = if ($null -ne $gitState) {
        Get-CodeQlRemoteOutcome -Context $Context -GitState $gitState -WorkflowPath $workflowPath -CurrentCommit:$CurrentCommit
    }
    else {
        [pscustomobject]@{ State = "ERROR"; ReasonCode = "LOCAL_GIT_STATE_UNAVAILABLE"; AnalyzedSha = ""; Lines = @("REMOTE: ERROR - paikallista HEAD-SHA:ta ei voitu ratkaista: $gitError") }
    }
    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @("== remote baseline ==")
    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @($remoteOutcome.Lines)

    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @("", "== local working tree ==")
    $localOutcome = if ($null -eq $gitState) {
        [pscustomobject]@{ State = "ERROR"; ReasonCode = "LOCAL_GIT_STATE_UNAVAILABLE"; Lines = @("LOCAL WORKTREE: ERROR - $gitError") }
    }
    elseif (
        -not $gitState.Dirty -and
        -not [string]::IsNullOrWhiteSpace([string]$remoteOutcome.AnalyzedSha) -and
        [string]$remoteOutcome.AnalyzedSha -eq [string]$gitState.HeadSha -and
        $remoteOutcome.State -in @("CLEAN", "FINDINGS")
    ) {
        [pscustomobject]@{
            State = "CLEAN"
            ReasonCode = "LOCAL_COVERED_BY_REMOTE"
            Lines = @("LOCAL WORKTREE: CLEAN - puhdas HEAD $($gitState.HeadSha) sisaltyy varmennettuun remote-CodeQL-ajoon.")
        }
    }
    else {
        Invoke-CodeQlLocalOutcome `
            -Context $Context `
            -GitState $gitState `
            -ReportPath $reportPath `
            -VerifiedRemoteCodeQl:($remoteOutcome.State -in @("CLEAN", "FINDINGS"))
    }
    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @($localOutcome.Lines)

    $states = @($remoteOutcome.State, $localOutcome.State)
    $state = if ($states -contains "ERROR") {
        "ERROR"
    }
    elseif ($states -contains "FINDINGS") {
        "FINDINGS"
    }
    else {
        "CLEAN"
    }
    $reasonCode = switch ($state) {
        "ERROR" { "CODEQL_REMOTE_OR_LOCAL_ERROR" }
        "FINDINGS" { "CODEQL_FINDINGS_PRESENT" }
        default { "CLEAN" }
    }
    $exitCode = switch ($state) {
        "ERROR" { 2 }
        "FINDINGS" { 1 }
        default { 0 }
    }
    $summaryLines = @(
        ""
        "== combined result =="
        "REMOTE: $($remoteOutcome.State)"
        "LOCAL WORKTREE: $($localOutcome.State)"
        "codeql-check: $state"
    )
    Add-Content -LiteralPath $reportPath -Encoding utf8 -Value $summaryLines
    $summaryLines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { Write-Host $_ }

    $definition = Get-LockedToolDefinition -Id 'codeql'
    $findingCount = 0
    foreach ($outcome in @($remoteOutcome, $localOutcome)) {
        if ($null -ne $outcome.PSObject.Properties["FindingCount"]) {
            $findingCount += [int]$outcome.FindingCount
        }
    }
    return New-CheckResult `
        -Name "codeql-check" `
        -Report $reportPath `
        -ExitCode $exitCode `
        -State $state `
        -ReasonCode $reasonCode `
        -FindingCount $findingCount `
        -DiagnosticCount $(if ($null -ne $localOutcome.PSObject.Properties["DiagnosticCount"]) { [int]$localOutcome.DiagnosticCount } else { 0 }) `
        -Tool "github-cli + codeql-cli" `
        -ToolVersion "gh $((Get-LockedToolDefinition -Id 'github-cli').version); CodeQL $($definition.version)" `
        -Command "remote CodeQL status and alerts + local CodeQL CLI when current files are not remotely covered" `
        -Scope @("GitHub CodeQL baseline", "local Android working tree")
}

function Get-DependabotApiOutcome {
    param(
        [Parameter(Mandatory)][int]$ExitCode,
        [Parameter(Mandatory)][bool]$TimedOut,
        [AllowEmptyString()][string]$StandardOutput = "",
        [AllowEmptyString()][string]$StandardError = ""
    )

    $diagnostic = @($StandardError, $StandardOutput) |
        Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } |
        ForEach-Object { ([string]$_).Trim() }
    $diagnosticText = ($diagnostic -join [Environment]::NewLine).Trim()

    if ($TimedOut) {
        return [pscustomobject]@{
            State = "ERROR"
            ReasonCode = "TIMEOUT"
            ExitCode = 2
            HttpStatus = $null
            Alerts = @()
            Diagnostic = "GitHub API -kutsu aikakatkaistiin."
        }
    }

    if ($ExitCode -ne 0) {
        if ($diagnosticText -match '(?i)Dependabot alerts are disabled for this repository') {
            return [pscustomobject]@{
                State = "NOT_APPLICABLE"
                ReasonCode = "DEPENDABOT_ALERTS_DISABLED"
                ExitCode = 0
                HttpStatus = 404
                Alerts = @()
                Diagnostic = "Dependabot-alertit on poistettu käytöstä tässä repositoriossa."
            }
        }

        $httpStatus = $null
        if ($diagnosticText -match '(?i)\bHTTP\s+(?<Status>\d{3})\b') {
            $httpStatus = [int]$Matches["Status"]
        }
        $reasonCode = switch ($httpStatus) {
            401 { "GITHUB_AUTHENTICATION_FAILED" }
            403 {
                if ($diagnosticText -match '(?i)rate[\s-]?limit|secondary rate|API rate limit exceeded') {
                    "GITHUB_RATE_LIMITED"
                }
                else {
                    "GITHUB_ACCESS_FORBIDDEN"
                }
            }
            404 { "GITHUB_RESOURCE_NOT_FOUND_OR_HIDDEN" }
            429 { "GITHUB_RATE_LIMITED" }
            default { "GITHUB_API_ERROR" }
        }
        return [pscustomobject]@{
            State = "ERROR"
            ReasonCode = $reasonCode
            ExitCode = 2
            HttpStatus = $httpStatus
            Alerts = @()
            Diagnostic = if ([string]::IsNullOrWhiteSpace($diagnosticText)) { "GitHub API -kutsu epäonnistui ilman virheviestiä." } else { $diagnosticText }
        }
    }

    $alertText = $StandardOutput.Trim()
    if ([string]::IsNullOrWhiteSpace($alertText)) {
        return [pscustomobject]@{
            State = "ERROR"
            ReasonCode = "GITHUB_API_RESPONSE_EMPTY"
            ExitCode = 2
            HttpStatus = 200
            Alerts = @()
            Diagnostic = "GitHub API palautti tyhjän vastauksen kelvollisen JSON-taulukon sijaan."
        }
    }
    if (-not ($alertText.StartsWith("[") -and $alertText.EndsWith("]"))) {
        return [pscustomobject]@{
            State = "ERROR"
            ReasonCode = "GITHUB_API_RESPONSE_INVALID"
            ExitCode = 2
            HttpStatus = 200
            Alerts = @()
            Diagnostic = "GitHub API -vastauksen ylätaso ei ole JSON-taulukko."
        }
    }

    try {
        $parsedAlerts = ConvertFrom-Json -InputObject $alertText -ErrorAction Stop
        $openAlertList = [System.Collections.Generic.List[object]]::new()
        foreach ($entry in @($parsedAlerts)) {
            if ($entry -is [System.Array]) {
                foreach ($nestedEntry in $entry) {
                    if ($null -ne $nestedEntry) {
                        $openAlertList.Add($nestedEntry)
                    }
                }
            }
            elseif ($null -ne $entry) {
                $openAlertList.Add($entry)
            }
        }
        $openAlerts = @($openAlertList)
    }
    catch {
        return [pscustomobject]@{
            State = "ERROR"
            ReasonCode = "GITHUB_API_RESPONSE_INVALID"
            ExitCode = 2
            HttpStatus = 200
            Alerts = @()
            Diagnostic = "Dependabot-alerttien JSON-tulkinta epäonnistui: $($_.Exception.Message)"
        }
    }

    foreach ($alert in $openAlerts) {
        if (
            $null -eq $alert -or
            $null -eq $alert.PSObject.Properties["number"] -or
            [string]::IsNullOrWhiteSpace([string]$alert.dependency.package.name) -or
            [string]::IsNullOrWhiteSpace([string]$alert.dependency.package.ecosystem) -or
            [string]::IsNullOrWhiteSpace([string]$alert.dependency.manifest_path) -or
            [string]::IsNullOrWhiteSpace([string]$alert.security_advisory.severity) -or
            [string]::IsNullOrWhiteSpace([string]$alert.html_url)
        ) {
            return [pscustomobject]@{
                State = "ERROR"
                ReasonCode = "GITHUB_API_RESPONSE_INVALID"
                ExitCode = 2
                HttpStatus = 200
                Alerts = @()
                Diagnostic = "Dependabot-alertin pakollisia kenttiä puuttuu."
            }
        }
        if ($null -ne $alert.PSObject.Properties["state"] -and [string]$alert.state -ne "open") {
            return [pscustomobject]@{
                State = "ERROR"
                ReasonCode = "GITHUB_API_RESPONSE_INCONSISTENT"
                ExitCode = 2
                HttpStatus = 200
                Alerts = @()
                Diagnostic = "Avoimiin alertteihin rajattu vastaus sisälsi muun kuin open-tilan."
            }
        }
    }

    if ($openAlerts.Count -gt 0) {
        return [pscustomobject]@{
            State = "FINDINGS"
            ReasonCode = "OPEN_DEPENDABOT_ALERTS"
            ExitCode = 1
            HttpStatus = 200
            Alerts = $openAlerts
            Diagnostic = ""
        }
    }

    return [pscustomobject]@{
        State = "CLEAN"
        ReasonCode = "NO_OPEN_DEPENDABOT_ALERTS"
        ExitCode = 0
        HttpStatus = 200
        Alerts = @()
        Diagnostic = ""
    }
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
    if (
        $Context.Config.PSObject.Properties.Name -contains "DependabotEnabled" -and
        -not [bool]$Context.Config.DependabotEnabled
    ) {
        $skipReason = "Projektilla ei ole Dependabot-tarkistukseen soveltuvaa GitHub-repositoriota."
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            "State: NOT_APPLICABLE"
            "Reason code: GITHUB_REPOSITORY_NOT_CONFIGURED"
            $skipReason
        )
        Write-Host "dependabot-check: NOT_APPLICABLE - $skipReason"
        return New-CheckResult `
            -Name "dependabot-check" `
            -Report $reportPath `
            -ExitCode 0 `
            -State "NOT_APPLICABLE" `
            -ReasonCode "GITHUB_REPOSITORY_NOT_CONFIGURED" `
            -SkipReason $skipReason
    }
    $configMissing = $false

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
            $configMissing = $true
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

    try {
        $repoResult = Invoke-ManagedProcess `
            -Executable $gh.Source `
            -Arguments @("repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner") `
            -WorkingDirectory $Context.Root `
            -Environment (Get-NativeProcessEnvironment) `
            -TimeoutSeconds 60
        if ($repoResult.TimedOut) {
            Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "ERROR: GitHub-repositorion ratkaisu aikakatkaistiin."
            return New-CheckResult -Name "dependabot-check" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "TIMEOUT"
        }
        if ($repoResult.ExitCode -ne 0) {
            $repoDiagnostic = @($repoResult.StandardError, $repoResult.StandardOutput) |
                Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } |
                ForEach-Object { ([string]$_).Trim() }
            Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
                "ERROR: GitHub-repositorion ratkaisu epäonnistui."
                ($repoDiagnostic -join [Environment]::NewLine)
            )
            return New-CheckResult -Name "dependabot-check" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "GITHUB_REPOSITORY_RESOLUTION_FAILED"
        }
        $repo = $repoResult.StandardOutput.Trim()
        if ([string]::IsNullOrWhiteSpace($repo)) {
            Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "ERROR: GitHub-repositorion ratkaisu palautti tyhjän tuloksen."
            return New-CheckResult -Name "dependabot-check" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "GITHUB_REPOSITORY_RESOLUTION_FAILED"
        }

        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "Repo: $repo"
        $alertResult = Invoke-ManagedProcess `
            -Executable $gh.Source `
            -Arguments @("api", "--paginate", "--slurp", "repos/$repo/dependabot/alerts?state=open&per_page=100") `
            -WorkingDirectory $Context.Root `
            -Environment (Get-NativeProcessEnvironment) `
            -TimeoutSeconds 120
        $outcome = Get-DependabotApiOutcome `
            -ExitCode $alertResult.ExitCode `
            -TimedOut $alertResult.TimedOut `
            -StandardOutput $alertResult.StandardOutput `
            -StandardError $alertResult.StandardError

        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value @(
            "State: $($outcome.State)"
            "Reason code: $($outcome.ReasonCode)"
            "HTTP status: $(if ($null -eq $outcome.HttpStatus) { 'unknown' } else { $outcome.HttpStatus })"
            "Avoimet Dependabot-alertit: $(@($outcome.Alerts).Count)"
        )
        if (-not [string]::IsNullOrWhiteSpace([string]$outcome.Diagnostic)) {
            Add-Content -LiteralPath $reportPath -Encoding utf8 -Value $outcome.Diagnostic
        }
        foreach ($alert in @($outcome.Alerts)) {
            Add-Content -LiteralPath $reportPath -Encoding utf8 -Value (
                "OPEN #{0}: {1}/{2} {3} {4} {5}" -f
                    $alert.number,
                    $alert.dependency.package.ecosystem,
                    $alert.dependency.package.name,
                    $alert.security_advisory.severity,
                    $alert.dependency.manifest_path,
                    $alert.html_url
            )
        }

        if ($outcome.State -eq "ERROR") {
            return New-CheckResult -Name "dependabot-check" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode $outcome.ReasonCode
        }
        if ($outcome.State -eq "FINDINGS") {
            return New-CheckResult -Name "dependabot-check" -Report $reportPath -ExitCode 1 -State "FINDINGS" -ReasonCode $outcome.ReasonCode -AdvisoryCount @($outcome.Alerts).Count
        }
        if ($configMissing) {
            return New-CheckResult -Name "dependabot-check" -Report $reportPath -ExitCode 1 -State "FINDINGS" -ReasonCode "DEPENDABOT_CONFIG_MISSING"
        }
        if ($outcome.State -eq "NOT_APPLICABLE") {
            return New-CheckResult -Name "dependabot-check" -Report $reportPath -ExitCode 0 -State "NOT_APPLICABLE" -ReasonCode $outcome.ReasonCode -SkipReason "Dependabot-alertit on poistettu käytöstä."
        }

        return New-CheckResult -Name "dependabot-check" -Report $reportPath -ExitCode 0 -State "CLEAN" -ReasonCode $outcome.ReasonCode
    }
    catch {
        Add-Content -LiteralPath $reportPath -Encoding utf8 -Value "ERROR: $($_.Exception.Message)"
        return New-CheckResult -Name "dependabot-check" -Report $reportPath -ExitCode 2 -State "ERROR" -ReasonCode "TOOL_ERROR"
    }
}

function Invoke-SecurityCheckCommand {
    param(
        [Parameter(Mandatory)]$Context,
        [switch]$Full,
        [switch]$WithoutDeps,
        [switch]$InitVerification,
        [switch]$History
    )

    $results = @()
    if (-not $WithoutDeps) {
        $results += Invoke-DependencyCheckCommand -Context $Context -InitVerification:$InitVerification
    }
    $results += Invoke-SecretScanCommand -Context $Context -History:$History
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
        [switch]$Fresh,
        [switch]$WithoutDeps,
        [switch]$InitVerification,
        [switch]$EnsureConfig,
        [switch]$CurrentCommit,
        [switch]$History,
        [switch]$AllowExternalAI,
        [string]$Provider,
        [string]$ExternalAIDataScope,
        [string]$ExternalAICostEstimate,
        [string]$ExternalAIRetentionPolicy
    )

    switch ($Command) {
        "lint-check" {
            $lintTasks = if ($Full -and $Context.Config.PSObject.Properties.Name -contains "FullLintTasks") {
                @($Context.Config.FullLintTasks)
            }
            else {
                @($Context.Config.LintTasks)
            }
            return @(
                "lint-check",
                "  - mode: $(if ($Full) { 'full' } else { 'default' }); execution: $(if ($Fresh) { 'fresh (--rerun-tasks --no-build-cache)' } else { 'incremental/cache-aware' })",
                "  - ktlint tasks: $($Context.Config.KtlintTasks -join ', ') -> reports/ktlint.txt",
                "  - detekt tasks: $($Context.Config.DetektTasks -join ', ') -> reports/detekt.txt",
                "  - android lint tasks: $($lintTasks -join ', ') -> reports/lint.txt",
                "  - input fingerprint: reports/input-state.txt"
            )
        }
        "build-check" {
            return @("build-check", "  - tasks: $($Context.Config.BuildTasks -join ', ')", "  - report: reports/build.txt")
        }
        "test-check" {
            return @("test-check", "  - tasks: $($Context.Config.TestTasks -join ', ')", "  - report: reports/test.txt", "  - connected/device tests are not run implicitly")
        }
        "android-check" {
            $semgrepConfig = ([string]$Context.Config.SemgrepConfig) -replace '\\', '/'
            return @("android-check", "  - project semgrep config: $semgrepConfig -> reports/security-android-semgrep.txt", "  - mobsfscan: reports/mobsfscan.txt", "  - DeepSec is not included; run ds with explicit approval")
        }
        "dependency-check" {
            $verification = if ($InitVerification) { "gradle verification init" } else { "gradle dependency verification" }
            $verificationMetadataPath = Join-Path $Context.Root "gradle\verification-metadata.xml"
            $verificationMetadataState = if ($InitVerification) {
                "initialization explicitly requested; review generated gradle/verification-metadata.xml before trusting it"
            }
            elseif (Test-Path -LiteralPath $verificationMetadataPath -PathType Leaf) {
                "gradle/verification-metadata.xml is present"
            }
            else {
                "BLOCKED: gradle/verification-metadata.xml is missing; run sc -InitVerification once and review the generated trust data"
            }
            $dependencyTargets = @(
                Get-GradleDependencyTargets -Context $Context |
                    ForEach-Object { "$($_.Task)[$($_.Configuration)]" }
            ) -join ", "
            $owaspTasks = if ($Context.Config.PSObject.Properties.Name -contains "DependencyCheckTasks") {
                @($Context.Config.DependencyCheckTasks) -join ", "
            }
            else {
                [string]$Context.Config.DependencyCheckTask
            }
            return @(
                "dependency-check"
                "  - verification metadata: $verificationMetadataState"
                "  - Gradle verification scope: every declared required module/variant and included-build dependency target ($dependencyTargets)"
                "  - ${verification}: reports/dependency-verification.txt"
                "  - osv-scanner: reports/osv.txt (uses gradle/osv-scanner.toml when present)"
                "  - OWASP aggregate tasks: $owaspTasks"
                "  - owasp dependency-check: reports/security-deps.txt (timeout $script:OwaspTimeoutSeconds seconds)"
            )
        }
        "secret-scan" {
            $lines = @(
                "secret-scan"
                "  - scope: project working tree + all reachable Git history by default"
                "  - gitleaks working tree (non-generated ignored files, archive depth 2, decode depth 2): reports/gitleaks.txt"
                "  - trufflehog filesystem (binaries and archives included): reports/trufflehog.txt"
                "  - semgrep secrets (Git-ignored source included): reports/semgrep-secrets.txt"
                "  - gitleaks history (--all, archive depth 2, decode depth 2): reports/gitleaks-history.txt"
                "  - trufflehog history (local Git, binaries and archives included, verification disabled): reports/trufflehog-history.txt"
                "  - reports are redacted: secret values and Raw fields are never published"
                "  - excluded only: $(Get-SecretScanExclusionSummary)"
            )
            return $lines
        }
        "deep-sec" {
            $consent = Get-DeepSecConsentValidation `
                -AllowExternalAI:$AllowExternalAI `
                -Provider $Provider `
                -ExternalAIDataScope $ExternalAIDataScope `
                -ExternalAICostEstimate $ExternalAICostEstimate `
                -ExternalAIRetentionPolicy $ExternalAIRetentionPolicy
            $approval = if ($consent.Valid) {
                $sensitiveValues = @(Get-DeepSecSensitiveEnvironmentValues)
                $safeProvider = Protect-DeepSecLogText -Text $Provider -SensitiveValues $sensitiveValues
                $safeCostEstimate = Protect-DeepSecLogText -Text $ExternalAICostEstimate -SensitiveValues $sensitiveValues
                $safeRetentionPolicy = Protect-DeepSecLogText -Text $ExternalAIRetentionPolicy -SensitiveValues $sensitiveValues
                @(
                    "  - external AI approved for provider: $safeProvider"
                    "  - Data scope: $($script:DeepSecExternalAiDataScope)"
                    "  - Estimated cost: $safeCostEstimate"
                    "  - Retention policy: $safeRetentionPolicy"
                )
            }
            else {
                @(
                    "  - BLOCKED: $($consent.ReasonCode)"
                    "  - requires -AllowExternalAI, -Provider, -ExternalAIDataScope '$($script:DeepSecExternalAiDataScope)', -ExternalAICostEstimate and -ExternalAIRetentionPolicy"
                )
            }
            return @("deep-sec") + $approval + @("  - pnpm deepsec:report:custom by default", "  - -Full uses deepsec:report", "  - -Scan uses deepsec:scan", "  - -Revalidate uses deepsec:revalidate")
        }
        "mobsf-scan" {
            $scanPaths = @(Get-MobSfScanPaths -Context $Context)
            $lines = @(
                "mobsf-scan"
                "  - scope: $($scanPaths -join ', ')"
                "  - policy: WARNING/ERROR groups are blocking unless covered by exact rule + findingPath exceptions"
                "  - report separates raw, suppressed and blocking finding groups: reports/mobsfscan.txt"
            )
            if (
                $Context.Config.PSObject.Properties.Name -contains "ExceptionRegistryPath" -and
                (Test-Path -LiteralPath $Context.Config.ExceptionRegistryPath -PathType Leaf)
            ) {
                $registry = Get-Content -Raw -LiteralPath $Context.Config.ExceptionRegistryPath -Encoding utf8 | ConvertFrom-Json -ErrorAction Stop
                foreach ($exception in @($registry.exceptions | Where-Object { [string]$_.tool -eq "mobsfscan" })) {
                    $lines += "  - exception $($exception.id): rule=$($exception.rule); findingPath=$($exception.findingPath)"
                }
            }
            return $lines
        }
        "osv-scan" {
            return @(
                "osv-scan",
                "  - project root: $($Context.Root)",
                "  - osv-scanner scan source --recursive --allow-no-lockfiles --all-packages; includes gradle/verification-metadata.xml and excludes generated worktrees/caches: reports/osv.txt",
                "  - raw findings: reports/osv.json",
                "  - exception-filtered view: reports/osv-filtered.json",
                "  - uses gradle/osv-scanner.toml when present"
            )
        }
        "codeql-check" {
            $remoteScope = if ($CurrentCommit) { "matching GitHub run for local HEAD (legacy override)" } else { "latest commit on GitHub default branch" }
            return @(
                "codeql-check"
                "  - remote scope: $remoteScope; language: java-kotlin; verifies workflow state and open CodeQL alerts"
                "  - network: reads GitHub workflow and alert state; PlanOnly performs no GitHub API or CLI analysis"
                "  - local scope: current Java/Kotlin and Gradle working-tree inputs"
                "  - a clean local HEAD already covered by the verified remote SHA is reused"
                "  - otherwise ql automatically runs the pinned CodeQL CLI with buildTasks from config/android-check.json and -Pkotlin.compiler.execution.strategy=$script:CodeQlKotlinCompilerStrategy"
                "  - every expected src/main Java/Kotlin file must be extracted; incomplete SARIF coverage fails closed"
                "  - exact unchanged inputs reuse a coverage-verified local SARIF cache; changing inputs during analysis fails closed"
                "  - the first local run automatically installs the SHA-256-pinned CodeQL bundle; no results are uploaded"
                "  - local CLI use requires verified remote CodeQL, a public GitHub repository, or ANDROID_CHECK_CODEQL_LICENSED_USE=1"
                "  - reports: reports/codeql.txt and reports/codeql.sarif"
            )
        }
        "dependabot-check" {
            $mode = if (
                $Context.Config.PSObject.Properties.Name -contains "DependabotEnabled" -and
                -not [bool]$Context.Config.DependabotEnabled
            ) {
                "not applicable: GitHub repository is not configured"
            }
            elseif ($EnsureConfig) {
                "check and create config when missing"
            }
            else {
                "check config only"
            }
            return @("dependabot-check", "  - $mode", "  - gh api dependabot alerts: reports/dependabot.txt")
        }
        "pmd-check" {
            $scope = @(
                @(Get-PmdLanguageSourceDirectories -Context $Context -Language "kotlin")
                @(Get-PmdLanguageSourceDirectories -Context $Context -Language "java")
            ) | ForEach-Object { ([string]$_).Replace('\', '/') } | Sort-Object -Unique
            return @(
                "pmd-check",
                "  - source scope: $($scope -join ', ')",
                "  - build/generated excluded by source-directory discovery",
                "  - PMD CPD duplicate scan: reports/pmd-cpd.txt"
            )
        }
        "compose-stability" {
            $stabilityTasks = if ($Context.Config.PSObject.Properties.Name -contains "StabilityCheckTasks") {
                @($Context.Config.StabilityCheckTasks) -join ", "
            }
            else {
                [string]$Context.Config.StabilityCheckTask
            }
            return @("compose-stability", "  - scope: every checks.stabilityTasks entry ($stabilityTasks); test sources are not included implicitly", "  - Gradle stabilityCheck tasks: reports/compose-stability.txt", "  - stabilityDump is never run implicitly")
        }
        "compose-rules" {
            $ktlintTasks = if ($Context.Config.PSObject.Properties.Name -contains "KtlintTasks") { @($Context.Config.KtlintTasks) } else { @($Context.Config.KtlintTask) }
            $detektTasks = if ($Context.Config.PSObject.Properties.Name -contains "DetektTasks") { @($Context.Config.DetektTasks) } else { @($Context.Config.DetektTask) }
            return @(
                "compose-rules",
                "  - shared Gradle tasks: $((@($ktlintTasks) + @($detektTasks)) -join ', ') -> reports/compose-rules-gradle.txt",
                "  - ktlint compose rules: reports/compose-rules-ktlint.txt",
                "  - detekt compose rules: reports/compose-rules-detekt.txt",
                "  - uses existing configured rule sets; no dependency or plugin changes"
            )
        }
        "google-android-security" {
            $lintTask = if ($Context.Config.PSObject.Properties.Name -contains "LintTask") { [string]$Context.Config.LintTask } else { [string]@($Context.Config.LintTasks)[0] }
            return @(
                "google-android-security",
                "  - current-run Android Lint task: $lintTask",
                "  - google/android-security-lints findings: reports/google-android-security.txt",
                "  - stale or missing current-run lint evidence is an error"
            )
        }
        "sentry" {
            return @("sentry", "  - debugRuntimeClasspath must contain io.sentry: reports/sentry.txt", "  - debugRuntimeClasspath must not contain Sentry replay/NDK artifacts: reports/sentry.txt", "  - releaseRuntimeClasspath must not contain io.sentry: reports/sentry.txt", "  - debug DSN is read from debug.credentials.properties sentry.dsn, <PROJECT>_SENTRY_DSN, or SENTRY_DSN")
        }
        "security-check" {
            $lines = @("security-check", "  - DeepSec/external AI is never included; run ds with explicit approval")
            if (-not $WithoutDeps) {
                $dependencyPlan = @(Get-CheckPlan -Command "dependency-check" -Context $Context -InitVerification:$InitVerification)
                $lines += "  - dependency-check:"
                $lines += @($dependencyPlan | Select-Object -Skip 1 | ForEach-Object { "  $_" })
            }
            $secretScope = if ($History) { "working tree + opt-in Git history" } else { "working tree only" }
            $lines += "  - secret-scan: ss ($secretScope)"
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
        [switch]$WriteSecuritySummary,
        [switch]$SuppressConsole
    )

    $consoleLines = @(
        "$Command summary"
        "Root: $($Context.Root)"
    )
    $reportLines = @(
        "$Command summary"
        "Project: $($Context.Config.Name)"
        "Scope root: ."
    )
    foreach ($result in $Results) {
        if ($null -eq $result) {
            continue
        }
        $status = if ($result.State -eq "CLEAN" -and $result.AdvisoryCount -gt 0) {
            if ($result.Name -eq "mobsfscan") {
                $advisoryLabel = if ($result.AdvisoryCount -eq 1) { "informational advisory" } else { "informational advisories" }
                "CLEAN ($($result.AdvisoryCount) $advisoryLabel)"
            }
            else {
                "WARNINGS ($($result.AdvisoryCount))"
            }
        }
        else {
            $result.State
        }
        $displayStatus = if ([string]::IsNullOrWhiteSpace([string]$result.Detail)) {
            $status
        }
        else {
            "$status ($($result.Detail))"
        }
        $consoleLines += ("{0}: {1} -> {2}" -f $result.Name, $displayStatus, $result.Report)
        $relativeReport = if ([string]::IsNullOrWhiteSpace([string]$result.Report)) {
            ""
        }
        else {
            Get-RelativePathText -BasePath $Context.Root -Path $result.Report
        }
        $reportLines += ("{0}: {1} -> {2}" -f $result.Name, $displayStatus, $relativeReport)
    }

    if (-not $SuppressConsole) {
        Write-Host ""
        $consoleLines | ForEach-Object { Write-Host $_ }
    }

    if ($WriteSecuritySummary) {
        Ensure-ReportsDir -Context $Context
        Set-Content -LiteralPath (Join-Path $Context.ReportsDir "security-summary.txt") -Encoding utf8 -Value $reportLines
        Set-Content -LiteralPath (Join-Path $Context.ReportsDir "security-code.txt") -Encoding utf8 -Value @(
            "Current-run security compatibility summary"
            $reportLines
        )
    }

    $aggregateState = Get-AggregateCheckState -Results $Results
    $global:AndroidProjectCheckLastState = $aggregateState
    $global:AndroidProjectCheckLastExitCode = Get-CheckStateExitCode -State $aggregateState
}

function Import-AndroidManifestEngine {
    if ($PSVersionTable.PSVersion.Major -lt 7) {
        throw "MANIFEST_ENGINE_REQUIRES_POWERSHELL_7: build-check and test-check require PowerShell 7."
    }
    if ($null -eq (Get-Command New-AndroidCheckExecutionContext -ErrorAction SilentlyContinue)) {
        throw "MANIFEST_ENGINE_UNAVAILABLE: ProjectCheckCore.psm1 did not expose the manifest engine."
    }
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

    try {
        Import-AndroidManifestEngine
    }
    catch {
        $global:AndroidProjectCheckLastState = "ERROR"
        $global:AndroidProjectCheckLastExitCode = 2
        Write-Output "ERROR/2 CONFIG_INVALID: $($_.Exception.Message)"
        return
    }

    $executionContext = New-AndroidCheckExecutionContext
    if ($ResolveOnly) {
        $project = Resolve-AndroidCheckProject -ProjectRoot $Root -ExpectedProjectId $ProjectId
        $global:AndroidProjectCheckLastExitCode = [int]$project.exitCode
        if ([string]$project.state -eq "ERROR") {
            Write-Output "ERROR/2: CONFIG_INVALID"
        }
        else {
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
        [ValidateSet("lint-check", "build-check", "test-check", "android-check", "dependency-check", "secret-scan", "deep-sec", "mobsf-scan", "osv-scan", "codeql-check", "dependabot-check", "pmd-check", "compose-stability", "compose-rules", "google-android-security", "security-check", "sentry")]
        [string]$Command,

        [string]$Root = (Get-Location).Path,
        [AllowNull()][AllowEmptyString()][string]$ProjectId,
        [switch]$ResolveOnly,
        [switch]$PlanOnly,
        [Alias("List")]
        [switch]$ListOnly,
        [switch]$Full,
        [switch]$Fresh,
        [switch]$WithoutDeps,
        [switch]$InitVerification,
        [switch]$EnsureConfig,
        [switch]$CurrentCommit,
        [switch]$Scan,
        [switch]$Report,
        [switch]$ReportCustom,
        [switch]$Revalidate,
        [switch]$History,
        [AllowNull()][AllowEmptyString()][string]$CommitRange,
        [switch]$AllowExternalAI,
        [string]$Provider,
        [string]$ExternalAIDataScope,
        [string]$ExternalAICostEstimate,
        [string]$ExternalAIRetentionPolicy
    )

    Initialize-AndroidCheckEnvironment
    $global:AndroidProjectCheckLastExitCode = 0

    if ($Command -in @("build-check", "test-check")) {
        $usesManifestEngine = $true
        try {
            $projectRoot = Resolve-AndroidProjectRoot -Start $Root
            $manifestPath = Join-Path $projectRoot "config\android-check.json"
            $manifest = Get-Content -Raw -LiteralPath $manifestPath -Encoding utf8 | ConvertFrom-Json -ErrorAction Stop
            $usesManifestEngine = $null -ne $manifest.PSObject.Properties["phases"]
        }
        catch {
            $usesManifestEngine = $true
        }

        if ($usesManifestEngine) {
            Invoke-ManifestBackedAndroidCommand `
                -Phase $(if ($Command -eq "build-check") { "build" } else { "test" }) `
                -Root $Root `
                -ProjectId $ProjectId `
                -ResolveOnly:$ResolveOnly `
                -PlanOnly:$PlanOnly `
                -ListOnly:$ListOnly
            return
        }
    }

    if ($History -and $Command -notin @("secret-scan", "security-check")) {
        $global:AndroidProjectCheckLastState = "ERROR"
        $global:AndroidProjectCheckLastExitCode = 2
        Write-Output "ERROR/2 HISTORY_SCOPE_INVALID: -History is supported only by secret-scan and security-check."
        return
    }
    if ($Fresh -and $Command -ne "lint-check") {
        $global:AndroidProjectCheckLastState = "ERROR"
        $global:AndroidProjectCheckLastExitCode = 2
        Write-Output "ERROR/2 FRESH_SCOPE_INVALID: -Fresh is supported only by lint-check."
        return
    }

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
        $context = if ($Command -eq "deep-sec") {
            New-StandaloneCheckContext -Root $Root -UseDeepSecProjectId
        }
        elseif ($Command -eq "secret-scan") {
            New-StandaloneCheckContext -Root $Root
        }
        elseif ($Command -eq "compose-stability") {
            New-ComposeStabilityContext -Root $Root
        }
        else {
            New-AndroidCheckContext -Root $Root
        }
    }
    catch {
        $global:AndroidProjectCheckLastState = "ERROR"
        $global:AndroidProjectCheckLastExitCode = 2
        Write-Output "ERROR/2 CONFIG_INVALID: $($_.Exception.Message)"
        return
    }

    if ($Command -eq "mobsf-scan") {
        try {
            Assert-MobSfConfigScope -Context $context
        }
        catch {
            $global:AndroidProjectCheckLastState = "ERROR"
            $global:AndroidProjectCheckLastExitCode = 2
            Write-Output "ERROR/2 CONFIG_INVALID: $($_.Exception.Message)"
            return
        }
    }

    if ($PlanOnly -or $ListOnly) {
        $plan = @(
            Get-CheckPlan `
                -Command $Command `
                -Context $context `
                -Full:$Full `
                -Fresh:$Fresh `
                -WithoutDeps:$WithoutDeps `
                -InitVerification:$InitVerification `
                -EnsureConfig:$EnsureConfig `
                -CurrentCommit:$CurrentCommit `
                -History:$History `
                -AllowExternalAI:$AllowExternalAI `
                -Provider $Provider `
                -ExternalAIDataScope $ExternalAIDataScope `
                -ExternalAICostEstimate $ExternalAICostEstimate `
                -ExternalAIRetentionPolicy $ExternalAIRetentionPolicy
        )
        $plan | ForEach-Object { Write-Output $_ }

        $dependencyVerificationRequired =
            $Command -eq "dependency-check" -or
            ($Command -eq "security-check" -and -not $WithoutDeps)
        $verificationMetadataPath = Join-Path $context.Root "gradle\verification-metadata.xml"
        if (
            $dependencyVerificationRequired -and
            -not $InitVerification -and
            -not (Test-Path -LiteralPath $verificationMetadataPath -PathType Leaf)
        ) {
            $global:AndroidProjectCheckLastState = "ERROR"
            $global:AndroidProjectCheckLastExitCode = 2
        }
        return
    }

    $script:ActiveContext = $context
    $script:ActiveCommand = $Command
    try {
        $run = Enter-CheckRun -ReportsRoot $context.ReportsRoot -ProjectId $context.Config.Name -Command $Command
    }
    catch {
        $global:AndroidProjectCheckLastState = "ERROR"
        $global:AndroidProjectCheckLastExitCode = 2
        Write-Output "ERROR/2 RUN_LIFECYCLE_ERROR: $($_.Exception.Message)"
        $script:ActiveContext = $null
        $script:ActiveCommand = ""
        return
    }
    $context.ReportsDir = $run.StagingRoot
    $context.RunId = $run.RunId
    $lintSourceStateBefore = $null
    if ($Command -eq "lint-check") {
        $lintSourceStateBefore = Get-LintCheckSourceState -Context $context
        $run | Add-Member -NotePropertyName SourceState -NotePropertyValue ([ordered]@{
            stable = $null
            before = $lintSourceStateBefore
            after = $null
        })
    }
    $results = @()
    try {
        switch ($Command) {
        "lint-check" {
            $results += Invoke-LintCheckCommand -Context $context -Full:$Full -Fresh:$Fresh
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
            # ss on tarkoituksella yksi perusteellinen komento: Git-historia kuuluu
            # oletukseen kaikissa keskitettyä Android-checkiä käyttävissä projekteissa.
            $results += Invoke-SecretScanCommand -Context $context -History
        }
        "deep-sec" {
            $results += Invoke-DeepSecCommand `
                -Context $context `
                -Full:$Full `
                -Scan:$Scan `
                -Report:$Report `
                -ReportCustom:$ReportCustom `
                -Revalidate:$Revalidate `
                -AllowExternalAI:$AllowExternalAI `
                -Provider $Provider `
                -ExternalAIDataScope $ExternalAIDataScope `
                -ExternalAICostEstimate $ExternalAICostEstimate `
                -ExternalAIRetentionPolicy $ExternalAIRetentionPolicy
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
            $results += Invoke-SecurityCheckCommand -Context $context -Full:$Full -WithoutDeps:$WithoutDeps -InitVerification:$InitVerification -History:$History
        }
        }

        if ($Command -eq "lint-check") {
            $lintSourceStateAfter = Get-LintCheckSourceState -Context $context
            $sourceStateStable = Test-LintCheckSourceStateStable -Before $lintSourceStateBefore -After $lintSourceStateAfter
            $run.SourceState["stable"] = $sourceStateStable
            $run.SourceState["after"] = $lintSourceStateAfter
            $sourceStateResult = Add-LintCheckSourceStateResult `
                -Context $context `
                -Before $lintSourceStateBefore `
                -After $lintSourceStateAfter
            if ($null -ne $sourceStateResult) {
                $results += $sourceStateResult
            }
        }

        foreach ($result in $results) {
            if ($null -ne $result) {
                $result.RunId = $run.RunId
            }
        }
        if ($Command -eq "security-check") {
            Write-CheckSummary -Context $context -Command $Command -Results $results -WriteSecuritySummary -SuppressConsole
        }
        $results = @(Complete-CheckRun -Run $run -Results $results -PassThru)
        Write-CheckSummary -Context $context -Command $Command -Results $results
    }
    catch {
        $runtimeException = $_
        if (Test-Path -LiteralPath $run.FinalRoot -PathType Container) {
            # Ajosukupolvi on jo siirretty muuttumattomaan runs/<runId>-polkuun.
            # Yhteensopivuusjulkaisun virhettä ei voi julkaista samalle runId:lle
            # uudelleen, joten pidä latest ennallaan ja palauta semanttinen ERROR/2.
            $global:AndroidProjectCheckLastState = "ERROR"
            $global:AndroidProjectCheckLastExitCode = 2
            Write-Output "ERROR/2 REPORT_PUBLICATION_FAILED: $($runtimeException.Exception.Message)"
            return
        }
        Ensure-ReportsDir -Context $context
        $errorReport = Join-Path $context.ReportsDir "runtime-error.txt"
        Write-ReportHeader -Path $errorReport -Title "runtime error" -Context $context -CommandText $Command
        Add-Content -LiteralPath $errorReport -Encoding utf8 -Value $runtimeException.Exception.Message
        $results = @(
            New-CheckResult -Name "runtime" -Report $errorReport -ExitCode 2 -State "ERROR" -ReasonCode "RUNTIME_ERROR"
        )
        if ($Command -eq "security-check") {
            Write-CheckSummary -Context $context -Command $Command -Results $results -WriteSecuritySummary -SuppressConsole
        }
        $results = @(Complete-CheckRun -Run $run -Results $results -PassThru)
        Write-CheckSummary -Context $context -Command $Command -Results $results
    }
    finally {
        Exit-CheckRun -Run $run
        $script:ActiveContext = $null
        $script:ActiveCommand = ""
    }
}

Export-ModuleMember -Function Invoke-AndroidProjectCheck
