#Requires -Version 7.0

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot "ControlledProcess.psm1") -Force -Scope Local -ErrorAction Stop

function New-ConfigurationException {
    param([Parameter(Mandatory)][string]$Message)

    $exception = [System.IO.InvalidDataException]::new("CONFIG_INVALID/ERROR: $Message")
    $exception.Data["state"] = "ERROR"
    $exception.Data["reasonCode"] = "CONFIG_INVALID"
    return $exception
}

function Throw-ConfigurationError {
    param([Parameter(Mandatory)][string]$Message)

    throw (New-ConfigurationException -Message $Message)
}

function Get-ConfigurationProperty {
    param(
        [Parameter(Mandatory)]$InputObject,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$DocumentName
    )

    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) {
        Throw-ConfigurationError "$DocumentName is missing '$Name'."
    }
    return $property.Value
}

function Read-ProjectCheckJson {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$DocumentName
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        Throw-ConfigurationError "$DocumentName is missing at '$Path'."
    }
    if ([System.IO.Path]::GetExtension($Path) -cne ".json") {
        Throw-ConfigurationError "$DocumentName must be a JSON document."
    }

    try {
        return [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $Path).Path, [System.Text.Encoding]::UTF8) |
            ConvertFrom-Json -Depth 100 -ErrorAction Stop
    }
    catch {
        Throw-ConfigurationError "$DocumentName is malformed JSON: $($_.Exception.Message)"
    }
}

function Assert-SchemaVersion {
    param(
        [Parameter(Mandatory)]$Document,
        [Parameter(Mandatory)][string]$DocumentName
    )

    $schemaVersion = Get-ConfigurationProperty -InputObject $Document -Name "schemaVersion" -DocumentName $DocumentName
    $isNumericSchema = $schemaVersion -is [byte] -or
        $schemaVersion -is [int16] -or
        $schemaVersion -is [int32] -or
        $schemaVersion -is [int64] -or
        $schemaVersion -is [decimal] -or
        $schemaVersion -is [double]
    if (-not $isNumericSchema -or [decimal]$schemaVersion -ne 1) {
        Throw-ConfigurationError "$DocumentName has unsupported schemaVersion '$schemaVersion'."
    }
}

function Assert-NonEmptyString {
    param(
        [AllowNull()]$Value,
        [Parameter(Mandatory)][string]$Name
    )

    if ($Value -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Value)) {
        Throw-ConfigurationError "$Name must be a non-empty string."
    }
}

function Assert-UniqueStrings {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Values,
        [Parameter(Mandatory)][string]$Name,
        [switch]$AllowEmpty
    )

    if (-not $AllowEmpty -and $Values.Count -eq 0) {
        Throw-ConfigurationError "$Name must not be empty."
    }
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($value in $Values) {
        Assert-NonEmptyString -Value $value -Name $Name
        if (-not $seen.Add([string]$value)) {
            Throw-ConfigurationError "$Name contains duplicate value '$value'."
        }
    }
}

function Assert-ToolArtifact {
    param([Parameter(Mandatory)]$Artifact)

    $id = Get-ConfigurationProperty -InputObject $Artifact -Name "id" -DocumentName "tool artifact"
    Assert-NonEmptyString -Value $id -Name "artifact id"
    if ([string]$id -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
        Throw-ConfigurationError "artifact id '$id' is invalid."
    }

    $version = Get-ConfigurationProperty -InputObject $Artifact -Name "version" -DocumentName "tool artifact '$id'"
    Assert-NonEmptyString -Value $version -Name "artifact version"
    if ([string]$version -match '(?i)latest|[\s*^~<>]') {
        Throw-ConfigurationError "artifact '$id' must use an exact version."
    }

    $sourceUrl = Get-ConfigurationProperty -InputObject $Artifact -Name "sourceUrl" -DocumentName "tool artifact '$id'"
    $sourceUri = $null
    if ($sourceUrl -isnot [string] -or -not [uri]::TryCreate([string]$sourceUrl, [System.UriKind]::Absolute, [ref]$sourceUri) -or $sourceUri.Scheme -cne "https") {
        Throw-ConfigurationError "artifact '$id' must use an official HTTPS source URL."
    }

    $artifactName = Get-ConfigurationProperty -InputObject $Artifact -Name "artifactName" -DocumentName "tool artifact '$id'"
    Assert-NonEmptyString -Value $artifactName -Name "artifact name"
    if ([System.IO.Path]::GetFileName([string]$artifactName) -cne [string]$artifactName) {
        Throw-ConfigurationError "artifact '$id' artifactName must be a file name."
    }

    $sha256 = Get-ConfigurationProperty -InputObject $Artifact -Name "sha256" -DocumentName "tool artifact '$id'"
    if ($sha256 -isnot [string] -or [string]$sha256 -notmatch '^[A-Fa-f0-9]{64}$') {
        Throw-ConfigurationError "artifact '$id' must declare a SHA-256 digest."
    }

    $operatingSystems = @((Get-ConfigurationProperty -InputObject $Artifact -Name "os" -DocumentName "tool artifact '$id'"))
    Assert-UniqueStrings -Values $operatingSystems -Name "artifact '$id' operating systems"
    foreach ($operatingSystem in $operatingSystems) {
        if ([string]$operatingSystem -notin @("windows", "linux", "macos")) {
            Throw-ConfigurationError "artifact '$id' has unsupported OS '$operatingSystem'."
        }
    }

    $architectures = @((Get-ConfigurationProperty -InputObject $Artifact -Name "architectures" -DocumentName "tool artifact '$id'"))
    Assert-UniqueStrings -Values $architectures -Name "artifact '$id' architectures"
    foreach ($architecture in $architectures) {
        if ([string]$architecture -notin @("x64", "arm64", "x86")) {
            Throw-ConfigurationError "artifact '$id' has unsupported architecture '$architecture'."
        }
    }

    $versionCommand = @((Get-ConfigurationProperty -InputObject $Artifact -Name "versionCommand" -DocumentName "tool artifact '$id'"))
    Assert-UniqueStrings -Values @($versionCommand[0]) -Name "artifact '$id' version command"
    foreach ($argument in $versionCommand) {
        if ($argument -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$argument)) {
            Throw-ConfigurationError "artifact '$id' versionCommand must be an argument array of non-empty strings."
        }
    }
}

function Import-ProjectCheckToolLock {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $document = Read-ProjectCheckJson -Path $Path -DocumentName "tools.lock.json"
    Assert-SchemaVersion -Document $document -DocumentName "tools.lock.json"
    $artifacts = @((Get-ConfigurationProperty -InputObject $document -Name "artifacts" -DocumentName "tools.lock.json"))
    if ($artifacts.Count -eq 0) {
        Throw-ConfigurationError "tools.lock.json must declare artifacts."
    }

    $artifactIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($artifact in $artifacts) {
        $id = [string](Get-ConfigurationProperty -InputObject $artifact -Name "id" -DocumentName "tool artifact")
        if (-not $artifactIds.Add($id)) {
            Throw-ConfigurationError "tools.lock.json contains duplicate artifact id '$id'."
        }
        Assert-ToolArtifact -Artifact $artifact
    }
    return $document
}

function Assert-GradleTask {
    param(
        [AllowNull()]$Value,
        [Parameter(Mandatory)][string]$Name
    )

    if ($Value -isnot [string] -or [string]$Value -notmatch '^(:[A-Za-z0-9_.-]+){2,}$') {
        Throw-ConfigurationError "task '$Name' must be one exact Gradle task path."
    }
}

function Assert-ScopeValue {
    param(
        [AllowNull()]$Value,
        [Parameter(Mandatory)][string]$Tool
    )

    if ($Value -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Value)) {
        Throw-ConfigurationError "scope '$Tool' contains an empty value."
    }
    $scope = [string]$Value
    if ([System.IO.Path]::IsPathRooted($scope) -or $scope -match '(^|[\\/])[.][.]([\\/]|$)' -or $scope -match '[*?]' -or $scope -match '\s') {
        Throw-ConfigurationError "scope '$Tool' contains invalid value '$scope'."
    }
}

function Assert-AndroidModule {
    param(
        [Parameter(Mandatory)]$Module,
        [Parameter(Mandatory)][string]$ProjectId
    )

    $moduleId = Get-ConfigurationProperty -InputObject $Module -Name "id" -DocumentName "module"
    Assert-NonEmptyString -Value $moduleId -Name "module id"
    if ([string]$moduleId -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
        Throw-ConfigurationError "module id '$moduleId' is invalid."
    }

    $gradlePath = Get-ConfigurationProperty -InputObject $Module -Name "gradlePath" -DocumentName "module '$moduleId'"
    if ($gradlePath -isnot [string] -or [string]$gradlePath -notmatch '^(:[A-Za-z0-9_.-]+)+$') {
        Throw-ConfigurationError "module '$moduleId' has invalid Gradle path."
    }

    $moduleType = Get-ConfigurationProperty -InputObject $Module -Name "type" -DocumentName "module '$moduleId'"
    if ([string]$moduleType -notin @("application", "library", "dynamic-feature", "test")) {
        Throw-ConfigurationError "module '$moduleId' has unsupported type '$moduleType'."
    }

    foreach ($collectionName in @("variants", "sourceSets")) {
        $values = @((Get-ConfigurationProperty -InputObject $Module -Name $collectionName -DocumentName "module '$moduleId'"))
        Assert-UniqueStrings -Values $values -Name "module '$moduleId' $collectionName"
        foreach ($value in $values) {
            if ([string]$value -notmatch '^[A-Za-z][A-Za-z0-9_-]*$') {
                Throw-ConfigurationError "module '$moduleId' has invalid $collectionName value '$value'."
            }
        }
    }

    $tasks = Get-ConfigurationProperty -InputObject $Module -Name "tasks" -DocumentName "module '$moduleId'"
    foreach ($taskName in @("build", "test", "lint", "ktlint", "detekt", "stability")) {
        $task = Get-ConfigurationProperty -InputObject $tasks -Name $taskName -DocumentName "module '$moduleId' tasks"
        Assert-GradleTask -Value $task -Name "$ProjectId/$moduleId/$taskName"
    }

    $dependencyConfigurations = @((Get-ConfigurationProperty -InputObject $Module -Name "dependencyConfigurations" -DocumentName "module '$moduleId'"))
    Assert-UniqueStrings -Values $dependencyConfigurations -Name "module '$moduleId' dependency configurations"
    foreach ($configuration in $dependencyConfigurations) {
        if ([string]$configuration -notmatch '^[A-Za-z][A-Za-z0-9_.-]*$') {
            Throw-ConfigurationError "module '$moduleId' has invalid dependency configuration '$configuration'."
        }
    }

    $scopes = Get-ConfigurationProperty -InputObject $Module -Name "scopes" -DocumentName "module '$moduleId'"
    foreach ($tool in @("semgrep", "mobsf", "pmd", "osv", "owasp")) {
        $scopeValues = @((Get-ConfigurationProperty -InputObject $scopes -Name $tool -DocumentName "module '$moduleId' scopes"))
        Assert-UniqueStrings -Values $scopeValues -Name "module '$moduleId' scope '$tool'"
        foreach ($scopeValue in $scopeValues) {
            Assert-ScopeValue -Value $scopeValue -Tool $tool
        }
    }
}

function Assert-AndroidProject {
    param([Parameter(Mandatory)]$Project)

    $projectId = Get-ConfigurationProperty -InputObject $Project -Name "projectId" -DocumentName "project"
    Assert-NonEmptyString -Value $projectId -Name "projectId"
    if ([string]$projectId -notmatch '^[a-z0-9][a-z0-9._-]*$') {
        Throw-ConfigurationError "projectId '$projectId' is not stable."
    }

    $modules = @((Get-ConfigurationProperty -InputObject $Project -Name "modules" -DocumentName "project '$projectId'"))
    if ($modules.Count -eq 0) {
        Throw-ConfigurationError "project '$projectId' must declare modules."
    }
    $moduleIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($module in $modules) {
        $moduleId = [string](Get-ConfigurationProperty -InputObject $module -Name "id" -DocumentName "module")
        if (-not $moduleIds.Add($moduleId)) {
            Throw-ConfigurationError "project '$projectId' contains duplicate module id '$moduleId'."
        }
        Assert-AndroidModule -Module $module -ProjectId $projectId
    }

    $externalServices = @((Get-ConfigurationProperty -InputObject $Project -Name "externalServices" -DocumentName "project '$projectId'"))
    $serviceIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($service in $externalServices) {
        $serviceId = Get-ConfigurationProperty -InputObject $service -Name "id" -DocumentName "external service"
        Assert-NonEmptyString -Value $serviceId -Name "external service id"
        if (-not $serviceIds.Add([string]$serviceId)) {
            Throw-ConfigurationError "project '$projectId' contains duplicate external service '$serviceId'."
        }
        $condition = Get-ConfigurationProperty -InputObject $service -Name "condition" -DocumentName "external service '$serviceId'"
        $field = Get-ConfigurationProperty -InputObject $condition -Name "field" -DocumentName "external service '$serviceId' condition"
        Assert-NonEmptyString -Value $field -Name "external service condition field"
        $operator = Get-ConfigurationProperty -InputObject $condition -Name "operator" -DocumentName "external service '$serviceId' condition"
        if ([string]$operator -notin @("equals", "notEquals", "exists", "enabled")) {
            Throw-ConfigurationError "external service '$serviceId' has unsupported condition operator '$operator'."
        }
        [void](Get-ConfigurationProperty -InputObject $condition -Name "value" -DocumentName "external service '$serviceId' condition")
    }

    $reports = Get-ConfigurationProperty -InputObject $Project -Name "reports" -DocumentName "project '$projectId'"
    $reportDirectory = Get-ConfigurationProperty -InputObject $reports -Name "directory" -DocumentName "project '$projectId' reports"
    if ([string]$reportDirectory -cne "reports") {
        Throw-ConfigurationError "project '$projectId' report directory must be 'reports'."
    }
    $compatibilityFiles = @((Get-ConfigurationProperty -InputObject $reports -Name "compatibilityFiles" -DocumentName "project '$projectId' reports"))
    Assert-UniqueStrings -Values $compatibilityFiles -Name "project '$projectId' compatibility files" -AllowEmpty
    foreach ($compatibilityFile in $compatibilityFiles) {
        if ([System.IO.Path]::GetFileName([string]$compatibilityFile) -cne [string]$compatibilityFile) {
            Throw-ConfigurationError "project '$projectId' compatibility files must be flat names."
        }
    }

    $exceptions = Get-ConfigurationProperty -InputObject $Project -Name "exceptions" -DocumentName "project '$projectId'"
    $exceptionRegistry = Get-ConfigurationProperty -InputObject $exceptions -Name "registry" -DocumentName "project '$projectId' exceptions"
    if ([string]$exceptionRegistry -cne "config/check-exceptions.json") {
        Throw-ConfigurationError "project '$projectId' must reference config/check-exceptions.json."
    }

    $requiredPhases = @((Get-ConfigurationProperty -InputObject $Project -Name "requiredPhases" -DocumentName "project '$projectId'"))
    $optionalPhases = @((Get-ConfigurationProperty -InputObject $Project -Name "optionalPhases" -DocumentName "project '$projectId'"))
    Assert-UniqueStrings -Values $requiredPhases -Name "project '$projectId' required phases"
    Assert-UniqueStrings -Values $optionalPhases -Name "project '$projectId' optional phases" -AllowEmpty
    foreach ($phase in $optionalPhases) {
        if ([string]$phase -in @($requiredPhases | ForEach-Object { [string]$_ })) {
            Throw-ConfigurationError "project '$projectId' phase '$phase' cannot be both required and optional."
        }
    }
}

function Assert-BooleanProperty {
    param(
        [Parameter(Mandatory)]$InputObject,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$DocumentName
    )

    $value = Get-ConfigurationProperty -InputObject $InputObject -Name $Name -DocumentName $DocumentName
    if ($value -isnot [bool]) {
        Throw-ConfigurationError "$DocumentName '$Name' must be boolean."
    }
    return [bool]$value
}

function Assert-ManifestTaskList {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Tasks,
        [Parameter(Mandatory)][string]$Owner,
        [Parameter(Mandatory)][string]$Phase,
        [string]$RequiredGradlePrefix
    )

    foreach ($task in $Tasks) {
        $path = Get-ConfigurationProperty -InputObject $task -Name "path" -DocumentName "$Owner $Phase task"
        Assert-NonEmptyString -Value $path -Name "$Owner $Phase task path"
        if ([string]$path -notmatch '^(?::[A-Za-z0-9_.-]+)+$|^[A-Za-z][A-Za-z0-9_.-]*$') {
            Throw-ConfigurationError "$Owner $Phase task path '$path' is invalid."
        }
        if (
            -not [string]::IsNullOrWhiteSpace($RequiredGradlePrefix) -and
            -not [string]$path.StartsWith("$RequiredGradlePrefix`:", [StringComparison]::Ordinal)
        ) {
            Throw-ConfigurationError "$Owner $Phase task '$path' is outside its Gradle module."
        }
        $availability = Get-ConfigurationProperty -InputObject $task -Name "availability" -DocumentName "$Owner $Phase task '$path'"
        if ([string]$availability -notin @("declared", "derived")) {
            Throw-ConfigurationError "$Owner $Phase task '$path' has unsupported availability '$availability'."
        }
    }
}

function Assert-ProjectSpecificModule {
    param(
        [Parameter(Mandatory)]$Module,
        [Parameter(Mandatory)][string]$ProjectId,
        [Parameter(Mandatory)][string[]]$Phases
    )

    $moduleId = Get-ConfigurationProperty -InputObject $Module -Name "id" -DocumentName "module"
    Assert-NonEmptyString -Value $moduleId -Name "module id"
    if ([string]$moduleId -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
        Throw-ConfigurationError "module id '$moduleId' is invalid."
    }
    $gradlePath = Get-ConfigurationProperty -InputObject $Module -Name "gradlePath" -DocumentName "module '$moduleId'"
    if ($gradlePath -isnot [string] -or [string]$gradlePath -notmatch '^(:[A-Za-z0-9_.-]+)+$') {
        Throw-ConfigurationError "module '$moduleId' has invalid Gradle path."
    }
    $moduleType = Get-ConfigurationProperty -InputObject $Module -Name "type" -DocumentName "module '$moduleId'"
    if ([string]$moduleType -notin @("android-application", "android-library", "kotlin-jvm", "test", "baseline-profile")) {
        Throw-ConfigurationError "module '$moduleId' has unsupported type '$moduleType'."
    }
    foreach ($collectionName in @("variants", "sourceSets")) {
        $values = @((Get-ConfigurationProperty -InputObject $Module -Name $collectionName -DocumentName "module '$moduleId'"))
        Assert-UniqueStrings -Values $values -Name "module '$moduleId' $collectionName" -AllowEmpty
        foreach ($value in $values) {
            if ([string]$value -notmatch '^[A-Za-z][A-Za-z0-9_-]*$') {
                Throw-ConfigurationError "module '$moduleId' has invalid $collectionName value '$value'."
            }
        }
    }
    $tasks = Get-ConfigurationProperty -InputObject $Module -Name "tasks" -DocumentName "module '$moduleId'"
    foreach ($phase in $Phases) {
        $phaseTasks = @((Get-ConfigurationProperty -InputObject $tasks -Name $phase -DocumentName "module '$moduleId' tasks"))
        Assert-ManifestTaskList -Tasks $phaseTasks -Owner "module '$moduleId'" -Phase $phase -RequiredGradlePrefix $gradlePath
    }
    $dependencyConfigurations = @((Get-ConfigurationProperty -InputObject $Module -Name "dependencyConfigurations" -DocumentName "module '$moduleId'"))
    Assert-UniqueStrings -Values $dependencyConfigurations -Name "module '$moduleId' dependency configurations" -AllowEmpty
    foreach ($configuration in $dependencyConfigurations) {
        if ([string]$configuration -notmatch '^[A-Za-z][A-Za-z0-9_.-]*$') {
            Throw-ConfigurationError "module '$moduleId' has invalid dependency configuration '$configuration'."
        }
    }
    $scopes = Get-ConfigurationProperty -InputObject $Module -Name "scopes" -DocumentName "module '$moduleId'"
    foreach ($tool in @("semgrep", "mobsf", "pmd", "osv", "owasp")) {
        $scopeValues = @((Get-ConfigurationProperty -InputObject $scopes -Name $tool -DocumentName "module '$moduleId' scopes"))
        Assert-UniqueStrings -Values $scopeValues -Name "module '$moduleId' scope '$tool'" -AllowEmpty
        foreach ($scopeValue in $scopeValues) {
            Assert-ScopeValue -Value $scopeValue -Tool $tool
        }
    }
}

function Assert-ProjectSpecificManifest {
    param([Parameter(Mandatory)]$Document)

    $phases = @("build", "test", "lint", "ktlint", "detekt", "stability")
    $projectId = Get-ConfigurationProperty -InputObject $Document -Name "projectId" -DocumentName "android-check.json"
    Assert-NonEmptyString -Value $projectId -Name "projectId"
    if ([string]$projectId -notmatch '^[a-z0-9][a-z0-9._-]*$') {
        Throw-ConfigurationError "projectId '$projectId' is not stable."
    }

    $modules = @((Get-ConfigurationProperty -InputObject $Document -Name "modules" -DocumentName "project '$projectId'"))
    if ($modules.Count -eq 0) {
        Throw-ConfigurationError "project '$projectId' must declare modules."
    }
    $moduleIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $gradlePaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($module in $modules) {
        $moduleId = [string](Get-ConfigurationProperty -InputObject $module -Name "id" -DocumentName "module")
        $gradlePath = [string](Get-ConfigurationProperty -InputObject $module -Name "gradlePath" -DocumentName "module '$moduleId'")
        if (-not $moduleIds.Add($moduleId) -or -not $gradlePaths.Add($gradlePath)) {
            Throw-ConfigurationError "project '$projectId' contains a duplicate module id or Gradle path."
        }
        Assert-ProjectSpecificModule -Module $module -ProjectId $projectId -Phases $phases
    }

    $includedBuilds = @((Get-ConfigurationProperty -InputObject $Document -Name "includedBuilds" -DocumentName "project '$projectId'"))
    $includedBuildPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($includedBuild in $includedBuilds) {
        $id = Get-ConfigurationProperty -InputObject $includedBuild -Name "id" -DocumentName "included build"
        Assert-NonEmptyString -Value $id -Name "included build id"
        $path = Get-ConfigurationProperty -InputObject $includedBuild -Name "path" -DocumentName "included build '$id'"
        Assert-ScopeValue -Value $path -Tool "included-build"
        if (-not $includedBuildPaths.Add([string]$path)) {
            Throw-ConfigurationError "project '$projectId' contains duplicate included build '$path'."
        }
        $type = Get-ConfigurationProperty -InputObject $includedBuild -Name "type" -DocumentName "included build '$id'"
        if ([string]$type -ne "included-build") {
            Throw-ConfigurationError "included build '$id' has unsupported type '$type'."
        }
        $tasks = Get-ConfigurationProperty -InputObject $includedBuild -Name "tasks" -DocumentName "included build '$id'"
        foreach ($phase in $phases) {
            $phaseTasks = @((Get-ConfigurationProperty -InputObject $tasks -Name $phase -DocumentName "included build '$id' tasks"))
            Assert-ManifestTaskList -Tasks $phaseTasks -Owner "included build '$id'" -Phase $phase
        }
    }

    $phasePolicies = Get-ConfigurationProperty -InputObject $Document -Name "phases" -DocumentName "project '$projectId'"
    foreach ($phase in $phases) {
        $policy = Get-ConfigurationProperty -InputObject $phasePolicies -Name $phase -DocumentName "project '$projectId' phases"
        $required = Assert-BooleanProperty -InputObject $policy -Name "required" -DocumentName "phase '$phase'"
        $applicable = Assert-BooleanProperty -InputObject $policy -Name "applicable" -DocumentName "phase '$phase'"
        if ($required -and -not $applicable) {
            Throw-ConfigurationError "phase '$phase' cannot be required and not applicable."
        }
        $timeoutMinutes = Get-ConfigurationProperty -InputObject $policy -Name "timeoutMinutes" -DocumentName "phase '$phase'"
        if ($timeoutMinutes -isnot [long] -and $timeoutMinutes -isnot [int]) {
            Throw-ConfigurationError "phase '$phase' timeoutMinutes must be an integer."
        }
        if ([int]$timeoutMinutes -lt 1 -or [int]$timeoutMinutes -gt 240) {
            Throw-ConfigurationError "phase '$phase' timeoutMinutes is outside 1..240."
        }
        $taskCount = 0
        foreach ($module in $modules) {
            $taskCount += @($module.tasks.$phase).Count
        }
        foreach ($includedBuild in $includedBuilds) {
            $taskCount += @($includedBuild.tasks.$phase).Count
        }
        if ($required -and $taskCount -eq 0) {
            Throw-ConfigurationError "required phase '$phase' must declare at least one task."
        }
        if (-not $applicable -and $taskCount -gt 0) {
            Throw-ConfigurationError "not-applicable phase '$phase' cannot declare tasks."
        }
    }

    $tools = @((Get-ConfigurationProperty -InputObject $Document -Name "tools" -DocumentName "project '$projectId'"))
    if ($tools.Count -eq 0) {
        Throw-ConfigurationError "project '$projectId' must declare tools."
    }
    $toolIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($tool in $tools) {
        $id = Get-ConfigurationProperty -InputObject $tool -Name "id" -DocumentName "tool"
        Assert-NonEmptyString -Value $id -Name "tool id"
        if (-not $toolIds.Add([string]$id)) {
            Throw-ConfigurationError "project '$projectId' contains duplicate tool '$id'."
        }
        [void](Assert-BooleanProperty -InputObject $tool -Name "required" -DocumentName "tool '$id'")
    }

    $externalServices = @((Get-ConfigurationProperty -InputObject $Document -Name "externalServices" -DocumentName "project '$projectId'"))
    $serviceIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($service in $externalServices) {
        $id = Get-ConfigurationProperty -InputObject $service -Name "id" -DocumentName "external service"
        Assert-NonEmptyString -Value $id -Name "external service id"
        if (-not $serviceIds.Add([string]$id)) {
            Throw-ConfigurationError "project '$projectId' contains duplicate external service '$id'."
        }
        [void](Assert-BooleanProperty -InputObject $service -Name "required" -DocumentName "external service '$id'")
        $condition = Get-ConfigurationProperty -InputObject $service -Name "condition" -DocumentName "external service '$id'"
        Assert-NonEmptyString -Value $condition -Name "external service '$id' condition"
    }

    $reports = Get-ConfigurationProperty -InputObject $Document -Name "reports" -DocumentName "project '$projectId'"
    if ([string](Get-ConfigurationProperty -InputObject $reports -Name "directory" -DocumentName "reports") -cne "reports") {
        Throw-ConfigurationError "project '$projectId' report directory must be 'reports'."
    }
    $compatibilityFiles = @((Get-ConfigurationProperty -InputObject $reports -Name "compatibilityFiles" -DocumentName "reports"))
    Assert-UniqueStrings -Values $compatibilityFiles -Name "project '$projectId' compatibility files" -AllowEmpty
    foreach ($file in $compatibilityFiles) {
        if ([IO.Path]::GetFileName([string]$file) -cne [string]$file) {
            Throw-ConfigurationError "project '$projectId' compatibility files must be flat names."
        }
    }
    $exceptions = Get-ConfigurationProperty -InputObject $Document -Name "exceptions" -DocumentName "project '$projectId'"
    if ([string](Get-ConfigurationProperty -InputObject $exceptions -Name "registry" -DocumentName "exceptions") -cne "config/check-exceptions.json") {
        Throw-ConfigurationError "project '$projectId' must reference config/check-exceptions.json."
    }
}

function Import-AndroidCheckManifest {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $document = Read-ProjectCheckJson -Path $Path -DocumentName "android-check.json"
    Assert-SchemaVersion -Document $document -DocumentName "android-check.json"
    if ($null -ne $document.PSObject.Properties["projectId"]) {
        Assert-ProjectSpecificManifest -Document $document
        return $document
    }

    $projects = @((Get-ConfigurationProperty -InputObject $document -Name "projects" -DocumentName "android-check.json"))
    if ($projects.Count -eq 0) {
        Throw-ConfigurationError "android-check.json must declare projects."
    }

    $projectIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($project in $projects) {
        $projectId = [string](Get-ConfigurationProperty -InputObject $project -Name "projectId" -DocumentName "project")
        if (-not $projectIds.Add($projectId)) {
            Throw-ConfigurationError "android-check.json contains duplicate projectId '$projectId'."
        }
    }
    foreach ($project in $projects) {
        Assert-AndroidProject -Project $project
    }
    return $document
}

function ConvertTo-StrictDate {
    param(
        [AllowNull()]$Value,
        [Parameter(Mandatory)][string]$Name
    )

    if ($Value -isnot [string]) {
        Throw-ConfigurationError "$Name must use yyyy-MM-dd."
    }
    $parsed = [dateonly]::MinValue
    if (-not [dateonly]::TryParseExact([string]$Value, "yyyy-MM-dd", [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) {
        Throw-ConfigurationError "$Name must use yyyy-MM-dd."
    }
    return $parsed
}

function Import-ProjectCheckExceptions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [dateonly]$AsOf = [dateonly]::FromDateTime([datetime]::UtcNow)
    )

    $document = Read-ProjectCheckJson -Path $Path -DocumentName "check-exceptions.json"
    Assert-SchemaVersion -Document $document -DocumentName "check-exceptions.json"
    $entries = @((Get-ConfigurationProperty -InputObject $document -Name "exceptions" -DocumentName "check-exceptions.json"))
    $entryKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $entries) {
        $tool = Get-ConfigurationProperty -InputObject $entry -Name "tool" -DocumentName "exception"
        $ruleId = Get-ConfigurationProperty -InputObject $entry -Name "ruleId" -DocumentName "exception"
        Assert-NonEmptyString -Value $tool -Name "exception tool"
        Assert-NonEmptyString -Value $ruleId -Name "exception ruleId"
        if ([string]$tool -match '[*?]' -or [string]$ruleId -match '[*?]' -or [string]$ruleId -match '[.]all$') {
            Throw-ConfigurationError "exception rule '$ruleId' is needlessly broad."
        }

        $selector = Get-ConfigurationProperty -InputObject $entry -Name "selector" -DocumentName "exception '$tool/$ruleId'"
        $selectorType = Get-ConfigurationProperty -InputObject $selector -Name "type" -DocumentName "exception '$tool/$ruleId' selector"
        $selectorValue = Get-ConfigurationProperty -InputObject $selector -Name "value" -DocumentName "exception '$tool/$ruleId' selector"
        if ([string]$selectorType -notin @("path", "key", "package")) {
            Throw-ConfigurationError "exception '$tool/$ruleId' has invalid selector type."
        }
        Assert-NonEmptyString -Value $selectorValue -Name "exception selector value"
        if ([string]$selectorValue -match '[*?]' -or [string]$selectorValue -in @(".", "/", "\") -or [string]$selectorValue -match '(^|[\\/])[.][.]([\\/]|$)') {
            Throw-ConfigurationError "exception '$tool/$ruleId' selector is needlessly broad."
        }
        if ([string]$selectorType -eq "path" -and ([System.IO.Path]::IsPathRooted([string]$selectorValue) -or [string]$selectorValue -match '[\\/]$')) {
            Throw-ConfigurationError "exception '$tool/$ruleId' path selector is needlessly broad."
        }
        if ([string]$selectorType -eq "key" -and [string]$selectorValue -notmatch '^[A-Za-z0-9_.\[\]-]+$') {
            Throw-ConfigurationError "exception '$tool/$ruleId' key selector is invalid."
        }
        if ([string]$selectorType -eq "package" -and [string]$selectorValue -match '\s') {
            Throw-ConfigurationError "exception '$tool/$ruleId' package selector is invalid."
        }

        $justification = Get-ConfigurationProperty -InputObject $entry -Name "justification" -DocumentName "exception '$tool/$ruleId'"
        $owner = Get-ConfigurationProperty -InputObject $entry -Name "owner" -DocumentName "exception '$tool/$ruleId'"
        Assert-NonEmptyString -Value $justification -Name "exception justification"
        Assert-NonEmptyString -Value $owner -Name "exception owner"

        $addedDate = ConvertTo-StrictDate -Value (Get-ConfigurationProperty -InputObject $entry -Name "addedDate" -DocumentName "exception '$tool/$ruleId'") -Name "exception addedDate"
        $expiryDate = ConvertTo-StrictDate -Value (Get-ConfigurationProperty -InputObject $entry -Name "expiryDate" -DocumentName "exception '$tool/$ruleId'") -Name "exception expiryDate"
        if ($addedDate -gt $expiryDate) {
            Throw-ConfigurationError "exception '$tool/$ruleId' expiryDate precedes addedDate."
        }
        if ($expiryDate -lt $AsOf) {
            Throw-ConfigurationError "exception '$tool/$ruleId' expired on $expiryDate."
        }

        $trackingUrl = Get-ConfigurationProperty -InputObject $entry -Name "trackingUrl" -DocumentName "exception '$tool/$ruleId'"
        $trackingUri = $null
        if ($trackingUrl -isnot [string] -or -not [uri]::TryCreate([string]$trackingUrl, [System.UriKind]::Absolute, [ref]$trackingUri) -or $trackingUri.Scheme -cne "https") {
            Throw-ConfigurationError "exception '$tool/$ruleId' must have an HTTPS tracking link."
        }

        $entryKey = "$tool`n$ruleId`n$selectorType`n$selectorValue"
        if (-not $entryKeys.Add($entryKey)) {
            Throw-ConfigurationError "check-exceptions.json contains a duplicate exception '$tool/$ruleId'."
        }
    }
    return $document
}

function Import-ProjectCheckConfiguration {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [dateonly]$AsOf = [dateonly]::FromDateTime([datetime]::UtcNow)
    )

    $root = (Resolve-Path -LiteralPath $ProjectRoot -ErrorAction Stop).Path
    return [pscustomobject][ordered]@{
        toolLock = Import-ProjectCheckToolLock -Path (Join-Path $root "config\tools.lock.json")
        projectManifest = Import-AndroidCheckManifest -Path (Join-Path $root "config\android-check.json")
        exceptions = Import-ProjectCheckExceptions -Path (Join-Path $root "config\check-exceptions.json") -AsOf $AsOf
    }
}

function Test-LockedPathToolVersion {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Artifact,
        [timespan]$Timeout = [timespan]::FromMinutes(2),
        [hashtable]$Environment = @{}
    )

    Assert-ToolArtifact -Artifact $Artifact
    $command = @($Artifact.versionCommand)
    try {
        $processResult = Invoke-ControlledProcess `
            -FilePath ([string]$command[0]) `
            -Arguments @($command | Select-Object -Skip 1) `
            -Environment $Environment `
            -Timeout $Timeout
    }
    catch {
        $exception = [System.IO.FileNotFoundException]::new("TOOL_MISSING/ERROR: PATH tool '$($Artifact.id)' could not be started.", $_.Exception)
        $exception.Data["state"] = "ERROR"
        $exception.Data["reasonCode"] = "TOOL_MISSING"
        throw $exception
    }

    if ($processResult.timedOut) {
        throw "TIMEOUT/ERROR: PATH tool '$($Artifact.id)' version command timed out."
    }
    if ($processResult.cancelled -or $processResult.exitCode -ne 0) {
        throw "TOOL_MISSING/ERROR: PATH tool '$($Artifact.id)' version command failed."
    }

    $realizedVersion = if (-not [string]::IsNullOrWhiteSpace($processResult.stdout)) {
        $processResult.stdout.Trim()
    } else {
        $processResult.stderr.Trim()
    }
    if ($realizedVersion -cne [string]$Artifact.version) {
        $exception = [System.IO.InvalidDataException]::new(
            "TOOL_VERSION_MISMATCH/ERROR: PATH tool '$($Artifact.id)' reported '$realizedVersion', expected '$($Artifact.version)'."
        )
        $exception.Data["state"] = "ERROR"
        $exception.Data["reasonCode"] = "TOOL_VERSION_MISMATCH"
        throw $exception
    }

    return [pscustomobject][ordered]@{
        state = "CLEAN"
        reasonCode = "CLEAN"
        tool = [string]$Artifact.id
        toolVersion = $realizedVersion
        displayCommand = $processResult.displayCommand
        process = $processResult
    }
}

Export-ModuleMember -Function @(
    "Import-ProjectCheckToolLock"
    "Import-AndroidCheckManifest"
    "Import-ProjectCheckExceptions"
    "Import-ProjectCheckConfiguration"
    "Test-LockedPathToolVersion"
)
