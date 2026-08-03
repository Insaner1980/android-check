#Requires -Version 7.0

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot "core\ProjectCheckResult.psm1") -Force -Scope Local -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot "core\ControlledProcess.psm1") -Force -Scope Local -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot "core\ProjectCheckConfiguration.psm1") -Force -Scope Local -ErrorAction Stop

function New-ManifestEngineError {
    param(
        [string]$ProjectId = "unknown",
        [Parameter(Mandatory)][string]$ReasonCode,
        [Parameter(Mandatory)][string]$Summary,
        [bool]$Required = $true,
        [string]$Phase = "configuration"
    )

    $now = [datetimeoffset]::UtcNow
    New-ProjectCheckResult `
        -State "ERROR" `
        -ExitCode 2 `
        -ReasonCode $ReasonCode `
        -Required $Required `
        -Tool "gradle-wrapper" `
        -ToolVersion "manifest" `
        -Project $ProjectId `
        -Module "all" `
        -Variant "manifest" `
        -SourceSet "manifest" `
        -DisplayCommand $Phase `
        -RunId "manifest-$([guid]::NewGuid().ToString('N'))" `
        -StartedAt $now `
        -CompletedAt $now `
        -Summary $Summary `
        -FindingCount 0
}

function Find-AndroidManifestRoot {
    param([Parameter(Mandatory)][string]$Start)

    $resolved = Resolve-Path -LiteralPath $Start -ErrorAction Stop
    $current = if ((Get-Item -LiteralPath $resolved.Path).PSIsContainer) {
        $resolved.Path
    } else {
        Split-Path -Parent $resolved.Path
    }
    while (-not [string]::IsNullOrWhiteSpace($current)) {
        $hasManifest = Test-Path -LiteralPath (Join-Path $current "config\android-check.json") -PathType Leaf
        $hasSettings = (Test-Path -LiteralPath (Join-Path $current "settings.gradle.kts") -PathType Leaf) -or
            (Test-Path -LiteralPath (Join-Path $current "settings.gradle") -PathType Leaf)
        $hasWrapper = (Test-Path -LiteralPath (Join-Path $current "gradlew.bat") -PathType Leaf) -or
            (Test-Path -LiteralPath (Join-Path $current "gradlew") -PathType Leaf)
        if ($hasManifest -and $hasSettings -and $hasWrapper) {
            return $current
        }
        $parent = Split-Path -Parent $current
        if ([string]::IsNullOrWhiteSpace($parent) -or $parent -eq $current) {
            break
        }
        $current = $parent
    }
    throw "CONFIG_INVALID/ERROR: project root with config/android-check.json was not found."
}

function Resolve-AndroidCheckProject {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [string]$ExpectedProjectId
    )

    try {
        $root = Find-AndroidManifestRoot -Start $ProjectRoot
        $manifestPath = Join-Path $root "config\android-check.json"
        $manifest = Import-AndroidCheckManifest -Path $manifestPath
        if ($null -ne $manifest.PSObject.Properties["projects"]) {
            return New-ManifestEngineError -ReasonCode "CONFIG_INVALID" -Summary "The project manifest must describe exactly one project."
        }
        $projectId = [string]$manifest.projectId
        if (
            -not [string]::IsNullOrWhiteSpace($ExpectedProjectId) -and
            -not $projectId.Equals($ExpectedProjectId, [StringComparison]::Ordinal)
        ) {
            return New-ManifestEngineError `
                -ProjectId $projectId `
                -ReasonCode "CONFIG_INVALID" `
                -Summary "The requested projectId does not match the project manifest."
        }
        return [pscustomobject][ordered]@{
            state = "CLEAN"
            exitCode = 0
            reasonCode = "CLEAN"
            root = (Resolve-Path -LiteralPath $root).Path
            projectId = $projectId
            manifestPath = $manifestPath
            manifest = $manifest
        }
    }
    catch {
        return New-ManifestEngineError -ReasonCode "CONFIG_INVALID" -Summary "The project manifest could not be resolved safely."
    }
}

function ConvertTo-GradleDirectiveText {
    param([Parameter(Mandatory)][string]$Text)

    $builder = [Text.StringBuilder]::new()
    $literals = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
    $literalIndex = 0
    $index = 0
    while ($index -lt $Text.Length) {
        $current = $Text[$index]
        $next = if ($index + 1 -lt $Text.Length) { $Text[$index + 1] } else { [char]0 }

        if ($current -eq "/" -and $next -eq "/") {
            $index += 2
            while ($index -lt $Text.Length -and $Text[$index] -ne "`r" -and $Text[$index] -ne "`n") {
                $index++
            }
            continue
        }
        if ($current -eq "/" -and $next -eq "*") {
            $index += 2
            while ($index -lt $Text.Length) {
                if ($index + 1 -lt $Text.Length -and $Text[$index] -eq "*" -and $Text[$index + 1] -eq "/") {
                    $index += 2
                    break
                }
                if ($Text[$index] -eq "`r" -or $Text[$index] -eq "`n") {
                    [void]$builder.Append($Text[$index])
                }
                $index++
            }
            continue
        }

        if ($current -eq "'" -or $current -eq '"') {
            $isTripleQuoted = $current -eq '"' -and
                $index + 2 -lt $Text.Length -and
                $Text[$index + 1] -eq '"' -and
                $Text[$index + 2] -eq '"'
            $delimiterLength = if ($isTripleQuoted) { 3 } else { 1 }
            $quote = $current
            $literalBuilder = [Text.StringBuilder]::new()
            $lineBreaks = [Text.StringBuilder]::new()
            $index += $delimiterLength
            while ($index -lt $Text.Length) {
                if (
                    $isTripleQuoted -and
                    $index + 2 -lt $Text.Length -and
                    $Text[$index] -eq '"' -and
                    $Text[$index + 1] -eq '"' -and
                    $Text[$index + 2] -eq '"'
                ) {
                    $index += 3
                    break
                }
                if (-not $isTripleQuoted -and $Text[$index] -eq $quote) {
                    $index++
                    break
                }
                if (-not $isTripleQuoted -and $Text[$index] -eq "\" -and $index + 1 -lt $Text.Length) {
                    [void]$literalBuilder.Append($Text[$index + 1])
                    $index += 2
                    continue
                }
                [void]$literalBuilder.Append($Text[$index])
                if ($Text[$index] -eq "`r" -or $Text[$index] -eq "`n") {
                    [void]$lineBreaks.Append($Text[$index])
                }
                $index++
            }
            $token = "__ANDROID_CHECK_LITERAL_$($literalIndex.ToString('D6'))__"
            $literalIndex++
            $literals[$token] = $literalBuilder.ToString()
            [void]$builder.Append('"')
            [void]$builder.Append($token)
            [void]$builder.Append('"')
            [void]$builder.Append($lineBreaks)
            continue
        }
        [void]$builder.Append($current)
        $index++
    }

    [pscustomobject][ordered]@{
        text = $builder.ToString()
        literals = $literals
    }
}

function Get-GradleLiteralArguments {
    param(
        [Parameter(Mandatory)][string]$ArgumentText,
        [Parameter(Mandatory)]$Literals
    )

    @(
        [regex]::Matches($ArgumentText, '["''](?<value>[^"'']+)["'']') |
            ForEach-Object {
                $token = $_.Groups["value"].Value
                if ($Literals.ContainsKey($token)) {
                    $Literals[$token]
                }
            }
    )
}

function Get-GradleSettingsModel {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ProjectRoot)

    $settingsPath = @(
        (Join-Path $ProjectRoot "settings.gradle.kts")
        (Join-Path $ProjectRoot "settings.gradle")
    ) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    if ([string]::IsNullOrWhiteSpace($settingsPath)) {
        throw "CONFIG_INVALID/ERROR: Gradle settings file is missing."
    }
    $directiveText = ConvertTo-GradleDirectiveText -Text ([IO.File]::ReadAllText($settingsPath, [Text.Encoding]::UTF8))
    $content = $directiveText.text
    $modules = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $includedBuilds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

    foreach ($match in [regex]::Matches($content, '(?ms)\bincludeBuild\s*(?:\((?<args>.*?)\)|(?<args>[^\r\n;]+))')) {
        foreach ($value in Get-GradleLiteralArguments -ArgumentText $match.Groups["args"].Value -Literals $directiveText.literals) {
            $normalized = $value.Replace("\", "/").TrimStart(".", "/")
            if (-not [string]::IsNullOrWhiteSpace($normalized)) {
                [void]$includedBuilds.Add($normalized)
            }
        }
    }
    foreach ($match in [regex]::Matches($content, '(?ms)\binclude(?!Build)\s*(?:\((?<args>.*?)\)|(?<args>[^\r\n;]+))')) {
        foreach ($value in Get-GradleLiteralArguments -ArgumentText $match.Groups["args"].Value -Literals $directiveText.literals) {
            if ($value -match '^(:[A-Za-z0-9_.-]+)+$') {
                [void]$modules.Add($value)
            }
        }
    }
    [pscustomobject][ordered]@{
        settingsPath = $settingsPath
        modules = @($modules | Sort-Object)
        includedBuilds = @($includedBuilds | Sort-Object)
    }
}

function Test-AndroidManifestScope {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [Parameter(Mandatory)]$Manifest
    )

    try {
        $settings = Get-GradleSettingsModel -ProjectRoot $ProjectRoot
        $manifestModules = @($Manifest.modules | ForEach-Object { [string]$_.gradlePath } | Sort-Object -Unique)
        $manifestIncludedBuilds = @($Manifest.includedBuilds | ForEach-Object { ([string]$_.path).Replace("\", "/").TrimStart(".", "/") } | Sort-Object -Unique)
        $missingModules = @($manifestModules | Where-Object { $_ -notin $settings.modules })
        $extraModules = @($settings.modules | Where-Object { $_ -notin $manifestModules })
        $missingIncludedBuilds = @($manifestIncludedBuilds | Where-Object { $_ -notin $settings.includedBuilds })
        $extraIncludedBuilds = @($settings.includedBuilds | Where-Object { $_ -notin $manifestIncludedBuilds })
        $hasDrift = $missingModules.Count -gt 0 -or $extraModules.Count -gt 0 -or
            $missingIncludedBuilds.Count -gt 0 -or $extraIncludedBuilds.Count -gt 0
        [pscustomobject][ordered]@{
            state = if ($hasDrift) { "ERROR" } else { "CLEAN" }
            exitCode = if ($hasDrift) { 2 } else { 0 }
            reasonCode = if ($hasDrift) { "SCOPE_DRIFT" } else { "CLEAN" }
            settingsModules = @($settings.modules)
            includedBuilds = @($settings.includedBuilds)
            missingModules = $missingModules
            extraModules = $extraModules
            missingIncludedBuilds = $missingIncludedBuilds
            extraIncludedBuilds = $extraIncludedBuilds
        }
    }
    catch {
        [pscustomobject][ordered]@{
            state = "ERROR"
            exitCode = 2
            reasonCode = "CONFIG_INVALID"
            settingsModules = @()
            includedBuilds = @()
            missingModules = @()
            extraModules = @()
            missingIncludedBuilds = @()
            extraIncludedBuilds = @()
        }
    }
}

function New-AndroidCheckExecutionContext {
    [CmdletBinding()]
    param()

    [pscustomobject][ordered]@{
        taskListInvocationCount = 0
        taskCapabilitiesByBuild = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
        executedTasks = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        processResults = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    }
}

function Get-ManifestPhaseTasks {
    param(
        [Parameter(Mandatory)]$Manifest,
        [Parameter(Mandatory)][string]$Phase
    )

    $tasksByKey = [ordered]@{}
    foreach ($module in @($Manifest.modules)) {
        foreach ($task in @($module.tasks.$Phase)) {
            $key = ".|$([string]$task.path)"
            if (-not $tasksByKey.Contains($key)) {
                $tasksByKey[$key] = [pscustomobject][ordered]@{
                    key = $key
                    gradleProjectPath = "."
                    owner = [string]$module.gradlePath
                    path = [string]$task.path
                    availability = [string]$task.availability
                }
            }
        }
    }
    foreach ($includedBuild in @($Manifest.includedBuilds)) {
        foreach ($task in @($includedBuild.tasks.$Phase)) {
            $projectPath = ([string]$includedBuild.path).Replace("\", "/")
            $key = "$projectPath|$([string]$task.path)"
            if (-not $tasksByKey.Contains($key)) {
                $tasksByKey[$key] = [pscustomobject][ordered]@{
                    key = $key
                    gradleProjectPath = $projectPath
                    owner = [string]$includedBuild.id
                    path = [string]$task.path
                    availability = [string]$task.availability
                }
            }
        }
    }
    @($tasksByKey.Values)
}

function Get-GradleWrapperPath {
    param([Parameter(Mandatory)][string]$ProjectRoot)

    foreach ($name in @("gradlew.bat", "gradlew")) {
        $path = Join-Path $ProjectRoot $name
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            return $path
        }
    }
    throw "CONFIG_INVALID/ERROR: Gradle wrapper is missing."
}

function New-GradleRequest {
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [Parameter(Mandatory)][string[]]$Arguments,
        [Parameter(Mandatory)][TimeSpan]$Timeout
    )

    [pscustomobject][ordered]@{
        filePath = Get-GradleWrapperPath -ProjectRoot $ProjectRoot
        arguments = @($Arguments)
        workingDirectory = $ProjectRoot
        timeout = $Timeout
    }
}

function Invoke-DefaultGradleRequest {
    param([Parameter(Mandatory)]$Request)

    $filePath = [string]$Request.filePath
    $arguments = @($Request.arguments)
    if ([IO.Path]::GetExtension($filePath).Equals(".bat", [StringComparison]::OrdinalIgnoreCase)) {
        foreach ($value in @($filePath) + $arguments) {
            if ([string]$value -match '[\x00-\x1F\x7F&|<>%^!()"]') {
                throw "CONFIG_INVALID/ERROR: Gradle batch path or argument contains a shell metacharacter."
            }
        }
        $commandProcessor = if ([string]::IsNullOrWhiteSpace($env:ComSpec)) { "cmd.exe" } else { $env:ComSpec }
        return Invoke-ControlledProcess `
            -FilePath $commandProcessor `
            -Arguments (@("/d", "/s", "/c", "call", $filePath) + $arguments) `
            -WorkingDirectory $Request.workingDirectory `
            -Timeout $Request.timeout
    }
    Invoke-ControlledProcess `
        -FilePath $filePath `
        -Arguments $arguments `
        -WorkingDirectory $Request.workingDirectory `
        -Timeout $Request.timeout
}

function Get-AvailableGradleTasks {
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [Parameter(Mandatory)][string]$GradleProjectPath,
        [Parameter(Mandatory)]$ExecutionContext,
        [scriptblock]$TaskListProvider
    )

    if ($ExecutionContext.taskCapabilitiesByBuild.ContainsKey($GradleProjectPath)) {
        $cachedCapability = $ExecutionContext.taskCapabilitiesByBuild[$GradleProjectPath]
        if ([string]$cachedCapability.state -eq "failed") {
            throw "TASK_UNAVAILABLE/ERROR: Gradle task capability discovery failed."
        }
        return $cachedCapability.availableTasks
    }

    $capability = [pscustomobject][ordered]@{
        state = "loading"
        availableTasks = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    }
    $ExecutionContext.taskCapabilitiesByBuild[$GradleProjectPath] = $capability
    $ExecutionContext.taskListInvocationCount = [int]$ExecutionContext.taskListInvocationCount + 1
    try {
        $arguments = [Collections.Generic.List[string]]::new()
        if ($GradleProjectPath -ne ".") {
            $arguments.Add("-p")
            $arguments.Add($GradleProjectPath)
        }
        foreach ($argument in @("tasks", "--all", "--console=plain")) {
            $arguments.Add($argument)
        }
        $request = New-GradleRequest `
            -ProjectRoot $ProjectRoot `
            -Arguments @($arguments) `
            -Timeout ([TimeSpan]::FromMinutes(20))
        $providerResult = if ($null -ne $TaskListProvider) {
            & $TaskListProvider $request
        } else {
            Invoke-DefaultGradleRequest -Request $request
        }
        if (
            $null -ne $providerResult -and
            $null -ne $providerResult.PSObject.Properties["exitCode"] -and
            [int]$providerResult.exitCode -ne 0
        ) {
            throw "TASK_UNAVAILABLE/ERROR: Gradle task capability discovery failed."
        }
        $lines = if ($null -ne $providerResult -and $null -ne $providerResult.PSObject.Properties["stdout"]) {
            @(([string]$providerResult.stdout) -split "\r?\n")
        } else {
            @($providerResult | ForEach-Object { [string]$_ })
        }
        foreach ($line in $lines) {
            $trimmed = $line.Trim()
            if ($trimmed -match '^(?<task>:?(?:[A-Za-z0-9_.-]+:)+[A-Za-z][A-Za-z0-9_.-]*|[A-Za-z][A-Za-z0-9_.-]*)(?:\s+-.*)?$') {
                $taskPath = [string]$Matches.task
                if ($taskPath.Contains(":") -and -not $taskPath.StartsWith(":", [StringComparison]::Ordinal)) {
                    $taskPath = ":$taskPath"
                }
                [void]$capability.availableTasks.Add($taskPath)
            }
        }
        $capability.state = "loaded"
        return $capability.availableTasks
    }
    catch {
        $capability.state = "failed"
        throw "TASK_UNAVAILABLE/ERROR: Gradle task capability discovery failed."
    }
}

function Get-AndroidManifestPhasePlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [Parameter(Mandatory)][ValidateSet("build", "test")][string]$Phase,
        $ExecutionContext = (New-AndroidCheckExecutionContext),
        [scriptblock]$TaskListProvider,
        [string]$ExpectedProjectId
    )

    $project = Resolve-AndroidCheckProject -ProjectRoot $ProjectRoot -ExpectedProjectId $ExpectedProjectId
    if ([string]$project.state -eq "ERROR") {
        return $project
    }
    $scope = Test-AndroidManifestScope -ProjectRoot $project.root -Manifest $project.manifest
    if ($scope.state -eq "ERROR") {
        return New-ManifestEngineError -ProjectId $project.projectId -ReasonCode $scope.reasonCode -Summary "The Gradle module scope differs from the project manifest." -Phase $Phase
    }
    $phasePolicy = $project.manifest.phases.$Phase
    $tasks = @(Get-ManifestPhaseTasks -Manifest $project.manifest -Phase $Phase)
    $reportPaths = @(
        $project.manifest.reports.compatibilityFiles |
            ForEach-Object { "reports/$($_)" }
    )
    [pscustomobject][ordered]@{
        state = "PLAN"
        exitCode = 0
        projectRoot = $project.root
        projectId = $project.projectId
        phase = $Phase
        required = [bool]$phasePolicy.required
        applicable = [bool]$phasePolicy.applicable
        timeout = [TimeSpan]::FromMinutes([int]$phasePolicy.timeoutMinutes)
        modulePaths = @($project.manifest.modules | ForEach-Object { [string]$_.gradlePath })
        includedBuilds = @($project.manifest.includedBuilds | ForEach-Object { [string]$_.path })
        tasks = $tasks
        capabilityDiscoveryRequired = @($tasks | Where-Object availability -eq "derived" | ForEach-Object path | Sort-Object -Unique)
        tools = @($project.manifest.tools | ForEach-Object { [string]$_.id })
        externalServices = @($project.manifest.externalServices | ForEach-Object { [string]$_.id })
        reportPaths = $reportPaths
        taskListInvocationCount = [int]$ExecutionContext.taskListInvocationCount
    }
}

function Invoke-AndroidManifestPhase {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [Parameter(Mandatory)][ValidateSet("build", "test")][string]$Phase,
        $ExecutionContext = (New-AndroidCheckExecutionContext),
        [scriptblock]$TaskListProvider,
        [scriptblock]$ProcessInvoker,
        [string]$ExpectedProjectId
    )

    $plan = Get-AndroidManifestPhasePlan `
        -ProjectRoot $ProjectRoot `
        -Phase $Phase `
        -ExecutionContext $ExecutionContext `
        -TaskListProvider $TaskListProvider `
        -ExpectedProjectId $ExpectedProjectId
    if ($plan.state -eq "ERROR") {
        return $plan
    }
    $now = [datetimeoffset]::UtcNow
    if (-not $plan.applicable -or $plan.tasks.Count -eq 0) {
        return New-ProjectCheckResult `
            -State "NOT_APPLICABLE" -ExitCode 3 -ReasonCode "NO_APPLICABLE_SOURCE" `
            -Required $false -Tool "gradle-wrapper" -ToolVersion "manifest" `
            -Project $plan.projectId -Module "all" -Variant "manifest" -SourceSet "manifest" `
            -DisplayCommand $Phase -RunId "manifest-$([guid]::NewGuid().ToString('N'))" `
            -StartedAt $now -CompletedAt $now -Summary "The optional phase has no applicable tasks." -FindingCount 0
    }

    $derivedTasks = @($plan.tasks | Where-Object availability -eq "derived")
    foreach ($buildGroup in @($derivedTasks | Group-Object gradleProjectPath)) {
        try {
            $availableTasks = Get-AvailableGradleTasks `
                -ProjectRoot $plan.projectRoot `
                -GradleProjectPath $buildGroup.Name `
                -ExecutionContext $ExecutionContext `
                -TaskListProvider $TaskListProvider
        }
        catch {
            return New-ManifestEngineError -ProjectId $plan.projectId -ReasonCode "TASK_UNAVAILABLE" -Summary "Gradle task capability discovery failed." -Required $plan.required -Phase $Phase
        }
        $missingTasks = @($buildGroup.Group | Where-Object { -not $availableTasks.Contains([string]$_.path) })
        if ($missingTasks.Count -gt 0) {
            if ($plan.required) {
                return New-ManifestEngineError -ProjectId $plan.projectId -ReasonCode "TASK_UNAVAILABLE" -Summary "A required Gradle task is unavailable." -Phase $Phase
            }
            return New-ProjectCheckResult `
                -State "NOT_APPLICABLE" -ExitCode 3 -ReasonCode "NO_APPLICABLE_SOURCE" `
                -Required $false -Tool "gradle-wrapper" -ToolVersion "manifest" `
                -Project $plan.projectId -Module "all" -Variant "manifest" -SourceSet "manifest" `
                -DisplayCommand $Phase -RunId "manifest-$([guid]::NewGuid().ToString('N'))" `
                -StartedAt $now -CompletedAt ([datetimeoffset]::UtcNow) `
                -Summary "An optional Gradle task is unavailable." -FindingCount 0
        }
    }

    $pendingTasks = @($plan.tasks | Where-Object { -not $ExecutionContext.executedTasks.Contains([string]$_.key) })
    if ($pendingTasks.Count -eq 0) {
        return New-ProjectCheckResult `
            -State "CLEAN" -ExitCode 0 -ReasonCode "CLEAN" -Required $plan.required `
            -Tool "gradle-wrapper" -ToolVersion "manifest" -Project $plan.projectId `
            -Module "all" -Variant "manifest" -SourceSet "manifest" -DisplayCommand "$Phase (cached)" `
            -RunId "manifest-$([guid]::NewGuid().ToString('N'))" -StartedAt $now -CompletedAt ([datetimeoffset]::UtcNow) `
            -Summary "All Gradle tasks were already completed in this execution context." -FindingCount 0
    }

    $processResults = [Collections.Generic.List[object]]::new()
    foreach ($group in $pendingTasks | Group-Object gradleProjectPath) {
        $logicalArguments = [Collections.Generic.List[string]]::new()
        if ($group.Name -ne ".") {
            $logicalArguments.Add("-p")
            $logicalArguments.Add($group.Name)
        }
        foreach ($task in $group.Group) {
            $logicalArguments.Add([string]$task.path)
        }
        $request = New-GradleRequest `
            -ProjectRoot $plan.projectRoot `
            -Arguments @($logicalArguments) `
            -Timeout $plan.timeout
        try {
            $processResult = if ($null -ne $ProcessInvoker) {
                & $ProcessInvoker $request
            } else {
                Invoke-DefaultGradleRequest -Request $request
            }
        }
        catch {
            return New-ManifestEngineError -ProjectId $plan.projectId -ReasonCode "PROCESS_FAILED" -Summary "The Gradle process failed to start safely." -Required $plan.required -Phase $Phase
        }
        $processResults.Add($processResult)
        if ([bool]$processResult.timedOut) {
            return New-ManifestEngineError -ProjectId $plan.projectId -ReasonCode "TIMEOUT" -Summary "The Gradle phase timed out." -Required $plan.required -Phase $Phase
        }
        if ([bool]$processResult.cancelled) {
            return New-ManifestEngineError -ProjectId $plan.projectId -ReasonCode "CANCELLED" -Summary "The Gradle phase was cancelled." -Required $plan.required -Phase $Phase
        }
        if ([int]$processResult.exitCode -ne 0) {
            return New-ManifestEngineError -ProjectId $plan.projectId -ReasonCode "PROCESS_FAILED" -Summary "The Gradle phase failed." -Required $plan.required -Phase $Phase
        }
        foreach ($task in $group.Group) {
            [void]$ExecutionContext.executedTasks.Add([string]$task.key)
            $ExecutionContext.processResults[[string]$task.key] = $processResult
        }
    }
    $displayCommand = @($processResults | ForEach-Object { [string]$_.displayCommand }) -join " ; "
    New-ProjectCheckResult `
        -State "CLEAN" -ExitCode 0 -ReasonCode "CLEAN" -Required $plan.required `
        -Tool "gradle-wrapper" -ToolVersion "manifest" -Project $plan.projectId `
        -Module "all" -Variant "manifest" -SourceSet "manifest" `
        -DisplayCommand $(if ([string]::IsNullOrWhiteSpace($displayCommand)) { $Phase } else { $displayCommand }) `
        -RunId "manifest-$([guid]::NewGuid().ToString('N'))" -StartedAt $now -CompletedAt ([datetimeoffset]::UtcNow) `
        -ReportArtifacts $plan.reportPaths -Summary "The Gradle phase completed successfully." -FindingCount 0
}

Export-ModuleMember -Function @(
    "Resolve-AndroidCheckProject"
    "Get-GradleSettingsModel"
    "Test-AndroidManifestScope"
    "New-AndroidCheckExecutionContext"
    "Get-AndroidManifestPhasePlan"
    "Invoke-AndroidManifestPhase"
)
