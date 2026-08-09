$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$repoRoot = Split-Path -Parent $PSScriptRoot
$coreModulePath = Join-Path $repoRoot "tools\ProjectCheckCore.psm1"
$engineModulePath = Join-Path $repoRoot "tools\ProjectCheckManifestEngine.psm1"

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    if ($Expected -ne $Actual) {
        throw "$Message Expected=<$Expected> Actual=<$Actual>"
    }
}

function Assert-ThrowsPattern {
    param([scriptblock]$Action, [string]$Pattern, [string]$Message)
    try {
        & $Action
    }
    catch {
        if ($_.Exception.Message -notmatch $Pattern) {
            throw "$Message Wrong error: $($_.Exception.Message)"
        }
        return
    }
    throw $Message
}

function New-Task {
    param([string]$Path, [string]$Availability = "declared")
    [ordered]@{ path = $Path; availability = $Availability }
}

function New-Module {
    param(
        [string]$Id,
        [string]$GradlePath,
        [string]$Type = "android-application",
        [object[]]$BuildTasks = @(),
        [object[]]$TestTasks = @()
    )
    [ordered]@{
        id = $Id
        gradlePath = $GradlePath
        type = $Type
        variants = @("debug")
        sourceSets = @("main", "test")
        tasks = [ordered]@{
            build = @($BuildTasks)
            test = @($TestTasks)
            lint = @()
            ktlint = @()
            detekt = @()
            stability = @()
        }
        dependencyConfigurations = @("debugRuntimeClasspath")
        scopes = [ordered]@{
            semgrep = @("$Id/src")
            mobsf = @()
            pmd = @("$Id/src")
            osv = @("gradle/libs.versions.toml")
            owasp = @()
        }
    }
}

function New-Manifest {
    param(
        [string]$ProjectId,
        [object[]]$Modules,
        [object[]]$IncludedBuilds = @(),
        [bool]$BuildRequired = $true,
        [bool]$TestRequired = $true
    )
    [ordered]@{
        schemaVersion = 1
        projectId = $ProjectId
        modules = @($Modules)
        includedBuilds = @($IncludedBuilds)
        phases = [ordered]@{
            build = [ordered]@{ required = $BuildRequired; applicable = $true; timeoutMinutes = 20 }
            test = [ordered]@{ required = $TestRequired; applicable = $true; timeoutMinutes = 20 }
            lint = [ordered]@{ required = $false; applicable = $false; timeoutMinutes = 20 }
            ktlint = [ordered]@{ required = $false; applicable = $false; timeoutMinutes = 20 }
            detekt = [ordered]@{ required = $false; applicable = $false; timeoutMinutes = 20 }
            stability = [ordered]@{ required = $false; applicable = $false; timeoutMinutes = 20 }
        }
        tools = @(
            [ordered]@{ id = "gradle-wrapper"; required = $true }
        )
        externalServices = @(
            [ordered]@{ id = "none"; required = $false; condition = "not-used" }
        )
        reports = [ordered]@{
            directory = "reports"
            compatibilityFiles = @("build-check.txt", "test-check.txt")
        }
        exceptions = [ordered]@{ registry = "config/check-exceptions.json" }
    }
}

function New-TestProject {
    param(
        [string]$Name,
        [hashtable]$Manifest,
        [string]$Settings
    )
    $root = Join-Path ([IO.Path]::GetTempPath()) ("android-manifest-engine-$Name-$([guid]::NewGuid().ToString('N'))")
    New-Item -ItemType Directory -Path (Join-Path $root "config") -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $root "settings.gradle.kts") -Value $Settings -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $root "gradlew.bat") -Value "@exit /b 91" -Encoding Ascii
    Set-Content -LiteralPath (Join-Path $root "config\android-check.json") -Value ($Manifest | ConvertTo-Json -Depth 30) -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $root "config\check-exceptions.json") -Value '{"schemaVersion":"1.0","exceptions":[]}' -Encoding UTF8
    $root
}

function New-LegacyTestProject {
    $root = Join-Path ([IO.Path]::GetTempPath()) ("android-manifest-engine-legacy-$([guid]::NewGuid().ToString('N'))")
    New-Item -ItemType Directory -Path (Join-Path $root "app\src\main") -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $root "config\semgrep") -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $root "settings.gradle.kts") -Value 'include(":app")' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $root "gradlew.bat") -Value "@exit /b 91" -Encoding Ascii
    Set-Content -LiteralPath (Join-Path $root "app\build.gradle.kts") -Value 'plugins { id("com.android.application") }' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $root "config\semgrep\fixture.yml") -Value 'rules: []' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $root "config\check-exceptions.json") -Value '{"schemaVersion":1,"exceptions":[]}' -Encoding UTF8
    [ordered]@{
        schemaVersion = 1
        exceptionsFile = "config/check-exceptions.json"
        projectId = "legacy-fixture"
        modules = @(
            [ordered]@{
                path = ":app"
                relativePath = "app"
                kind = "android-application"
                required = $true
                variants = @("debug")
                sourceSets = @("main")
            }
        )
        buildTasks = @(":app:assembleDebug")
        testTasks = @(":app:testDebugUnitTest")
        includedBuilds = @()
        checks = [ordered]@{
            ktlintTasks = @(":app:ktlintCheck")
            detektTasks = @(":app:detekt")
            lintTasks = @(":app:lintDebug")
            stabilityTasks = @()
            dependencyConfigurations = @("debugRuntimeClasspath")
            dependencyCheckTasks = @(":app:dependencyCheckAnalyze")
            semgrepConfig = "config/semgrep/fixture.yml"
        }
    } |
        ConvertTo-Json -Depth 20 |
        Set-Content -LiteralPath (Join-Path $root "config\android-check.json") -Encoding UTF8
    $root
}

if (-not (Test-Path -LiteralPath $engineModulePath -PathType Leaf)) {
    throw "Manifest engine module is missing: $engineModulePath"
}

Import-Module $coreModulePath -Force
Import-Module $engineModulePath -Force

$temporaryRoots = [Collections.Generic.List[string]]::new()
try {
    $cornersManifest = New-Manifest `
        -ProjectId "com.finnvek.cornersapart" `
        -Modules @(
            (New-Module -Id "app" -GradlePath ":app" `
                -BuildTasks @((New-Task ":app:assembleDebug")) `
                -TestTasks @((New-Task ":app:testDebugUnitTest" "derived")))
        )
    $cornersClone = New-TestProject -Name "totally-unrelated-clone-name" -Manifest $cornersManifest -Settings 'include(":app")'
    $temporaryRoots.Add($cornersClone)
    $importedCorners = Import-AndroidCheckManifest -Path (Join-Path $cornersClone "config\android-check.json")
    Assert-Equal "com.finnvek.cornersapart" $importedCorners.projectId "Projektikohtainen manifesti ei jäsentynyt."
    $resolvedCorners = Resolve-AndroidCheckProject -ProjectRoot $cornersClone -ExpectedProjectId "com.finnvek.cornersapart"
    Assert-Equal "com.finnvek.cornersapart" $resolvedCorners.projectId "Corners-klooni ei ratkennut projectId:n perusteella."
    Assert-True ($resolvedCorners.root -eq (Resolve-Path $cornersClone).Path) "Resolveri ei palauttanut todellista projektijuurta."

    $wrongIdentity = Resolve-AndroidCheckProject -ProjectRoot $cornersClone -ExpectedProjectId "com.example.wrong"
    Assert-Equal "ERROR" $wrongIdentity.state "Väärä projectId ei palauttanut ERROR-tilaa."
    Assert-Equal 2 $wrongIdentity.exitCode "Väärä projectId ei palauttanut exit-koodia 2."
    Assert-Equal "CONFIG_INVALID" $wrongIdentity.reasonCode "Väärä projectId sai väärän syykoodin."

    $knitManifest = New-Manifest `
        -ProjectId "com.example.knittools" `
        -Modules @(
            (New-Module -Id "app" -GradlePath ":app" -BuildTasks @((New-Task ":app:assembleDebug")) -TestTasks @((New-Task ":app:testDebugUnitTest")))
            (New-Module -Id "baselineprofile" -GradlePath ":baselineprofile" -Type "baseline-profile" -BuildTasks @((New-Task ":baselineprofile:assembleBenchmark" "derived")) -TestTasks @())
        ) `
        -TestRequired $true
    $knitRoot = New-TestProject -Name "renamed-knit-worktree" -Manifest $knitManifest -Settings @'
// include(":commented")
include(":app", ":baselineprofile")
'@
    $temporaryRoots.Add($knitRoot)
    $resolvedKnit = Resolve-AndroidCheckProject -ProjectRoot $knitRoot -ExpectedProjectId "com.example.knittools"
    Assert-Equal 2 @($resolvedKnit.manifest.modules).Count "KnitToolsin monimoduulimanifesti ei ratkennut."

    $driftManifest = New-Manifest `
        -ProjectId "com.example.scope" `
        -Modules @(
            (New-Module -Id "app" -GradlePath ":app" -BuildTasks @((New-Task ":app:assembleDebug")) -TestTasks @((New-Task ":app:testDebugUnitTest")))
            (New-Module -Id "model" -GradlePath ":core:model" -Type "kotlin-jvm" -BuildTasks @((New-Task ":core:model:build")) -TestTasks @((New-Task ":core:model:test")))
            (New-Module -Id "feature" -GradlePath ":feature:deep:ui" -Type "android-library" -BuildTasks @((New-Task ":feature:deep:ui:assembleDebug")) -TestTasks @((New-Task ":feature:deep:ui:testDebugUnitTest" "derived")))
        ) `
        -IncludedBuilds @(
            [ordered]@{
                id = "build-logic"
                path = "build-logic"
                type = "included-build"
                tasks = [ordered]@{
                    build = @((New-Task "build" "derived"))
                    test = @((New-Task "test" "derived"))
                    lint = @()
                    ktlint = @()
                    detekt = @()
                    stability = @()
                }
            }
        )
    $driftRoot = New-TestProject -Name "scope" -Manifest $driftManifest -Settings @'
/* include(":block-commented") */
val escapedExample = "include(\":escaped-string\") and includeBuild(\"escaped-build\")"
val multilineExample = """
    include(":raw-string")
    includeBuild("raw-build")
"""
include(":app", ":core:model")
include ':feature:deep:ui' // include(":line-commented")
includeBuild("build-logic")
'@
    $temporaryRoots.Add($driftRoot)
    $scopeResult = Test-AndroidManifestScope -ProjectRoot $driftRoot -Manifest $driftManifest
    Assert-Equal "CLEAN" $scopeResult.state "Moniosainen moduulipolku/includeBuild tulkittiin driftiksi."
    Assert-True ($scopeResult.settingsModules -contains ":core:model") "Moniosaista moduulipolkua ei löydetty."
    Assert-True ($scopeResult.includedBuilds -contains "build-logic") "includeBuildiä ei löydetty."
    Assert-True ($scopeResult.settingsModules -notcontains ":commented") "Kommentoitu include tulkittiin moduuliksi."
    Assert-True ($scopeResult.settingsModules -notcontains ":escaped-string") "Escapatun merkkijonon include tulkittiin moduuliksi."
    Assert-True ($scopeResult.settingsModules -notcontains ":raw-string") "Monirivisen raw-merkkijonon include tulkittiin moduuliksi."
    Assert-True ($scopeResult.includedBuilds -notcontains "escaped-build") "Escapatun merkkijonon includeBuild tulkittiin buildiksi."
    Assert-True ($scopeResult.includedBuilds -notcontains "raw-build") "Monirivisen raw-merkkijonon includeBuild tulkittiin buildiksi."

    $groovyManifest = New-Manifest `
        -ProjectId "com.example.groovy" `
        -Modules @(
            (New-Module -Id "app" -GradlePath ":app" -BuildTasks @((New-Task ":app:assembleDebug")) -TestTasks @((New-Task ":app:test")))
            (New-Module -Id "game" -GradlePath ":game" -Type "android-library" -BuildTasks @((New-Task ":game:assembleDebug")) -TestTasks @((New-Task ":game:test")))
        )
    $groovyRoot = New-TestProject -Name "groovy-multi-include" -Manifest $groovyManifest -Settings "include ':app', ':game'"
    $temporaryRoots.Add($groovyRoot)
    $groovyScope = Test-AndroidManifestScope -ProjectRoot $groovyRoot -Manifest $groovyManifest
    Assert-Equal "CLEAN" $groovyScope.state "Groovyn usean argumentin include tulkittiin driftiksi."

    Add-Content -LiteralPath (Join-Path $driftRoot "settings.gradle.kts") -Value 'include(":unlisted")'
    $driftResult = Test-AndroidManifestScope -ProjectRoot $driftRoot -Manifest $driftManifest
    Assert-Equal "ERROR" $driftResult.state "Ilmoittamaton moduuli ei tuottanut ERROR-tilaa."
    Assert-Equal "SCOPE_DRIFT" $driftResult.reasonCode "Moduulidrift sai väärän syykoodin."

    $planContext = New-AndroidCheckExecutionContext
    $providerCalls = 0
    $plan = Get-AndroidManifestPhasePlan `
        -ProjectRoot $cornersClone `
        -Phase "test" `
        -ExecutionContext $planContext `
        -TaskListProvider { $script:shouldNeverRun = $true; throw "PlanOnly started capability discovery." }
    Assert-Equal "com.finnvek.cornersapart" $plan.projectId "PlanOnly ei näyttänyt projectId:tä."
    Assert-True ($plan.modulePaths -contains ":app") "PlanOnly ei näyttänyt moduuleja."
    Assert-True ($plan.tasks.path -contains ":app:testDebugUnitTest") "PlanOnly ei näyttänyt ratkaistuja tehtäviä."
    Assert-True ($plan.capabilityDiscoveryRequired -contains ":app:testDebugUnitTest") "PlanOnly ei näyttänyt tarvittavaa capability-listausta."
    Assert-True ($plan.tools -contains "gradle-wrapper") "PlanOnly ei näyttänyt työkaluja."
    Assert-True ($plan.externalServices -contains "none") "PlanOnly ei näyttänyt ulkoisia yhteyksiä."
    Assert-True ($plan.reportPaths -contains "reports/test-check.txt") "PlanOnly ei näyttänyt raporttipolkuja."
    Assert-Equal 0 $planContext.taskListInvocationCount "PlanOnly käynnisti task-listauksen."

    $requiredContext = New-AndroidCheckExecutionContext
    $requiredResult = Invoke-AndroidManifestPhase `
        -ProjectRoot $cornersClone `
        -Phase "test" `
        -ExecutionContext $requiredContext `
        -TaskListProvider {
            param($Request)
            $script:requiredProviderRequest = $Request
            @(":app:assembleDebug")
        } `
        -ProcessInvoker { throw "Missing required task must not start Gradle execution." }
    Assert-Equal "ERROR" $requiredResult.state "Puuttuva vaadittu tehtävä ei tuottanut ERROR-tilaa."
    Assert-Equal "TASK_UNAVAILABLE" $requiredResult.reasonCode "Puuttuva vaadittu tehtävä sai väärän syykoodin."
    Assert-Equal 1 $requiredContext.taskListInvocationCount "Capability-listaus ei käynnistynyt täsmälleen kerran."
    Assert-Equal "tasks|--all|--console=plain" (@($script:requiredProviderRequest.arguments) -join "|") "Capability-listauksen argumentit ovat väärät."

    $normalizedTaskRequests = [Collections.Generic.List[object]]::new()
    $normalizedTaskResult = Invoke-AndroidManifestPhase `
        -ProjectRoot $cornersClone `
        -Phase "test" `
        -ExecutionContext (New-AndroidCheckExecutionContext) `
        -TaskListProvider { @("app:testDebugUnitTest - Runs the app tests") } `
        -ProcessInvoker {
            param($Request)
            $script:normalizedTaskRequests.Add($Request)
            [pscustomobject]@{ exitCode = 0; timedOut = $false; cancelled = $false; displayCommand = "fake gradle" }
        }
    Assert-Equal "CLEAN" $normalizedTaskResult.state "Gradlen app:task-muotoa ei normalisoitu manifestin :app:task-muotoon."
    Assert-Equal 1 $normalizedTaskRequests.Count "Normalisoidun tehtävän ajo ei käynnistynyt täsmälleen kerran."
    Assert-True ($normalizedTaskRequests[0].arguments -contains ":app:testDebugUnitTest") "Manifestin täsmällinen tehtäväpolku ei säilynyt ajossa."

    $optionalManifest = New-Manifest `
        -ProjectId "com.example.optional" `
        -Modules @(
            (New-Module -Id "app" -GradlePath ":app" -BuildTasks @((New-Task ":app:assembleDebug")) -TestTasks @((New-Task ":app:testDebugUnitTest" "derived")))
        ) `
        -TestRequired $false
    $optionalRoot = New-TestProject -Name "optional" -Manifest $optionalManifest -Settings 'include(":app")'
    $temporaryRoots.Add($optionalRoot)
    $optionalResult = Invoke-AndroidManifestPhase `
        -ProjectRoot $optionalRoot `
        -Phase "test" `
        -ExecutionContext (New-AndroidCheckExecutionContext) `
        -TaskListProvider { @(":app:assembleDebug") } `
        -ProcessInvoker { throw "Optional missing task must not start Gradle." }
    Assert-Equal "NOT_APPLICABLE" $optionalResult.state "Puuttuva valinnainen tehtävä ei ollut NOT_APPLICABLE."
    Assert-Equal 3 $optionalResult.exitCode "NOT_APPLICABLE sai väärän exit-koodin."

    $invalidRequiredManifest = New-Manifest `
        -ProjectId "com.example.emptyrequired" `
        -Modules @(
            (New-Module -Id "app" -GradlePath ":app" -BuildTasks @() -TestTasks @((New-Task ":app:testDebugUnitTest")))
        )
    $invalidRequiredRoot = New-TestProject -Name "invalid-required" -Manifest $invalidRequiredManifest -Settings 'include(":app")'
    $temporaryRoots.Add($invalidRequiredRoot)
    Assert-ThrowsPattern `
        -Action { Import-AndroidCheckManifest -Path (Join-Path $invalidRequiredRoot "config\android-check.json") | Out-Null } `
        -Pattern "required phase 'build'.*task" `
        -Message "Tyhjä vaadittu build-vaihe hyväksyttiin."

    $includedExecutionManifest = New-Manifest `
        -ProjectId "com.example.included" `
        -Modules @(
            (New-Module -Id "app" -GradlePath ":app" -BuildTasks @((New-Task ":app:assembleDebug")) -TestTasks @((New-Task ":app:testDebugUnitTest")))
        ) `
        -IncludedBuilds @(
            [ordered]@{
                id = "build-logic"
                path = "build-logic"
                type = "included-build"
                tasks = [ordered]@{
                    build = @((New-Task "build"))
                    test = @((New-Task "test"))
                    lint = @()
                    ktlint = @()
                    detekt = @()
                    stability = @()
                }
            }
        )
    $includedExecutionManifest.phases.build.timeoutMinutes = 7
    $includedExecutionRoot = New-TestProject -Name "included-execution" -Manifest $includedExecutionManifest -Settings @'
include(":app")
includeBuild("build-logic")
'@
    $temporaryRoots.Add($includedExecutionRoot)
    $includedRequests = [Collections.Generic.List[object]]::new()
    $includedResult = Invoke-AndroidManifestPhase `
        -ProjectRoot $includedExecutionRoot `
        -Phase "build" `
        -ExecutionContext (New-AndroidCheckExecutionContext) `
        -TaskListProvider { throw "Declared included-build tasks must not need discovery." } `
        -ProcessInvoker {
            param($Request)
            $script:includedRequests.Add($Request)
            [pscustomobject]@{ exitCode = 0; timedOut = $false; cancelled = $false; displayCommand = "fake gradle" }
        }
    Assert-Equal "CLEAN" $includedResult.state "Included build -ajo ei valmistunut."
    Assert-Equal 2 $includedRequests.Count "Pääbuild ja included build eivät muodostaneet erillisiä Gradle-ajoja."
    Assert-True (@($includedRequests | Where-Object { (@($_.arguments) -join "|") -eq ":app:assembleDebug" }).Count -eq 1) "Pääbuildin argumenttilista on väärä."
    Assert-True (@($includedRequests | Where-Object { (@($_.arguments) -join "|") -eq "-p|build-logic|build" }).Count -eq 1) "Included buildin -p-argumenttilista on väärä."
    Assert-Equal ([TimeSpan]::FromMinutes(7)) $includedRequests[0].timeout "Manifestin timeout-override ei välittynyt."

    $derivedIncludedManifest = New-Manifest `
        -ProjectId "com.example.derivedincluded" `
        -Modules @(
            (New-Module -Id "app" -GradlePath ":app" -BuildTasks @((New-Task ":app:assembleDebug" "derived")) -TestTasks @((New-Task ":app:testDebugUnitTest")))
        ) `
        -IncludedBuilds @(
            [ordered]@{
                id = "build-logic"
                path = "build-logic"
                type = "included-build"
                tasks = [ordered]@{
                    build = @((New-Task "build" "derived"))
                    test = @()
                    lint = @()
                    ktlint = @()
                    detekt = @()
                    stability = @()
                }
            }
        )
    $derivedIncludedRoot = New-TestProject -Name "derived-included" -Manifest $derivedIncludedManifest -Settings @'
include(":app")
includeBuild("build-logic")
'@
    $temporaryRoots.Add($derivedIncludedRoot)

    $falseAcceptRequests = [Collections.Generic.List[object]]::new()
    $falseAcceptContext = New-AndroidCheckExecutionContext
    $falseAcceptResult = Invoke-AndroidManifestPhase `
        -ProjectRoot $derivedIncludedRoot `
        -Phase "build" `
        -ExecutionContext $falseAcceptContext `
        -TaskListProvider {
            param($Request)
            $script:falseAcceptRequests.Add($Request)
            if (@($Request.arguments) -contains "-p") {
                return @("test")
            }
            return @("app:assembleDebug", "build")
        } `
        -ProcessInvoker { throw "Included buildin puuttuvaa tehtävää ei saa hyväksyä pääbuildin listasta." }
    Assert-Equal "ERROR" $falseAcceptResult.state "Pääbuildin samanniminen tehtävä hyväksyi included buildistä puuttuvan tehtävän."
    Assert-Equal "TASK_UNAVAILABLE" $falseAcceptResult.reasonCode "Included buildin puuttuva tehtävä sai väärän syykoodin."
    Assert-Equal 2 $falseAcceptContext.taskListInvocationCount "Pääbuildiä ja included buildiä ei listattu erikseen."
    Assert-True (@($falseAcceptRequests | Where-Object { (@($_.arguments) -join "|") -eq "tasks|--all|--console=plain" }).Count -eq 1) "Pääbuildin capability-pyyntö on väärä."
    Assert-True (@($falseAcceptRequests | Where-Object { (@($_.arguments) -join "|") -eq "-p|build-logic|tasks|--all|--console=plain" }).Count -eq 1) "Included buildin capability-pyynnöstä puuttuu oikea -p-polku."

    $falseRejectRequests = [Collections.Generic.List[object]]::new()
    $falseRejectContext = New-AndroidCheckExecutionContext
    $falseRejectResult = Invoke-AndroidManifestPhase `
        -ProjectRoot $derivedIncludedRoot `
        -Phase "build" `
        -ExecutionContext $falseRejectContext `
        -TaskListProvider {
            param($Request)
            $script:falseRejectRequests.Add($Request)
            if (@($Request.arguments) -contains "-p") {
                return @("build")
            }
            return @("app:assembleDebug")
        } `
        -ProcessInvoker {
            [pscustomobject]@{ exitCode = 0; timedOut = $false; cancelled = $false; displayCommand = "fake gradle" }
        }
    Assert-Equal "CLEAN" $falseRejectResult.state "Included buildin oma tehtävä hylättiin pääbuildin listan perusteella."
    Assert-Equal 2 $falseRejectContext.taskListInvocationCount "False reject -tapaus ei listannut molempia buildeja."
    Assert-Equal 2 $falseRejectRequests.Count "False reject -tapauksen capability-pyynnöt eivät olleet buildikohtaisia."

    $cacheManifest = New-Manifest `
        -ProjectId "com.example.cache" `
        -Modules @(
            [ordered]@{
                id = "app"
                gradlePath = ":app"
                type = "android-application"
                variants = @("debug")
                sourceSets = @("main", "test")
                tasks = [ordered]@{
                    build = @(
                        (New-Task ":app:assembleDebug")
                        (New-Task ":app:sharedCheck" "derived")
                        (New-Task ":app:sharedCheck" "derived")
                    )
                    test = @(
                        (New-Task ":app:testDebugUnitTest" "derived")
                        (New-Task ":app:sharedCheck" "derived")
                    )
                    lint = @()
                    ktlint = @()
                    detekt = @()
                    stability = @()
                }
                dependencyConfigurations = @("debugRuntimeClasspath")
                scopes = [ordered]@{ semgrep = @("app/src"); mobsf = @(); pmd = @(); osv = @(); owasp = @() }
            }
        )
    $cacheRoot = New-TestProject -Name "cache" -Manifest $cacheManifest -Settings 'include(":app")'
    $temporaryRoots.Add($cacheRoot)
    $cacheContext = New-AndroidCheckExecutionContext
    $capabilityCalls = 0
    $executionRequests = [Collections.Generic.List[object]]::new()
    $taskProvider = {
        param($Request)
        $script:capabilityCalls++
        @(":app:assembleDebug", ":app:sharedCheck", ":app:testDebugUnitTest")
    }
    $processInvoker = {
        param($Request)
        $script:executionRequests.Add($Request)
        [pscustomobject]@{
            exitCode = 0
            timedOut = $false
            cancelled = $false
            displayCommand = "fake gradle"
        }
    }
    $buildResult = Invoke-AndroidManifestPhase -ProjectRoot $cacheRoot -Phase "build" -ExecutionContext $cacheContext -TaskListProvider $taskProvider -ProcessInvoker $processInvoker
    $testResult = Invoke-AndroidManifestPhase -ProjectRoot $cacheRoot -Phase "test" -ExecutionContext $cacheContext -TaskListProvider $taskProvider -ProcessInvoker $processInvoker
    Assert-Equal "CLEAN" $buildResult.state "Build-vaihe ei ollut CLEAN."
    Assert-Equal "CLEAN" $testResult.state "Test-vaihe ei ollut CLEAN."
    Assert-Equal 1 $cacheContext.taskListInvocationCount "Yhteinen capability-listaus käynnistyi useammin kuin kerran."
    Assert-Equal 2 $executionRequests.Count "Build/test eivät muodostaneet kahta tarvittavaa Gradle-ajoa."
    Assert-Equal 1 @($executionRequests[0].arguments | Where-Object { $_ -eq ":app:sharedCheck" }).Count "Build-ajon duplikaattitehtävää ei poistettu."
    Assert-True ($executionRequests[1].arguments -notcontains ":app:sharedCheck") "Yhteinen cache käynnisti saman tehtävän uudelleen test-vaiheessa."
    Assert-True ($executionRequests[1].arguments -contains ":app:testDebugUnitTest") "Testitehtävä ei ollut erillinen wrapper-argumentti."
    Assert-Equal ([TimeSpan]::FromMinutes(20)) $executionRequests[0].timeout "Build-oletusaikaraja ei ollut 20 min."

    $failedDiscoveryContext = New-AndroidCheckExecutionContext
    $failedDiscoveryCalls = 0
    $failedBuildResult = Invoke-AndroidManifestPhase `
        -ProjectRoot $cacheRoot `
        -Phase "build" `
        -ExecutionContext $failedDiscoveryContext `
        -TaskListProvider {
            $script:failedDiscoveryCalls++
            throw "simulated discovery failure"
        } `
        -ProcessInvoker { throw "Epäonnistuneen discoveryn jälkeen Gradlea ei saa ajaa." }
    $failedTestResult = Invoke-AndroidManifestPhase `
        -ProjectRoot $cacheRoot `
        -Phase "test" `
        -ExecutionContext $failedDiscoveryContext `
        -TaskListProvider {
            $script:failedDiscoveryCalls++
            throw "discovery must be memoized"
        } `
        -ProcessInvoker { throw "Memoisoidun discoveryn jälkeen Gradlea ei saa ajaa." }
    Assert-Equal "TASK_UNAVAILABLE" $failedBuildResult.reasonCode "Ensimmäinen discovery-virhe sai väärän syykoodin."
    Assert-Equal "TASK_UNAVAILABLE" $failedTestResult.reasonCode "Memoisoitu discovery-virhe ei säilynyt seuraavassa näkymässä."
    Assert-Equal 1 $failedDiscoveryCalls "Epäonnistunut capability-listaus käynnistettiin uudelleen samalle buildille."
    Assert-Equal 1 $failedDiscoveryContext.taskListInvocationCount "Epäonnistunutta buildikohtaista capability-listausta ei memoisoitu."

    Import-Module (Join-Path $repoRoot "tools\AndroidProjectChecks.psm1") -Force
    $publicBuildPlan = Invoke-AndroidProjectCheck -Command "build-check" -Root $cornersClone -PlanOnly 6>&1 | Out-String
    Assert-True ($publicBuildPlan -match "com[.]finnvek[.]cornersapart") "Julkinen bc/build-check PlanOnly ei näyttänyt projectId:tä."
    Assert-True ($publicBuildPlan -match ":app:assembleDebug") "Julkinen bc/build-check PlanOnly ei näyttänyt tehtävää."
    Assert-Equal 0 $global:AndroidProjectCheckLastExitCode "Julkinen build-check PlanOnly palautti virheen."
    $publicTestPlan = Invoke-AndroidProjectCheck -Command "test-check" -Root $cornersClone -PlanOnly 6>&1 | Out-String
    Assert-True ($publicTestPlan -match "capability.*:app:testDebugUnitTest") "Julkinen tc/test-check PlanOnly ei näyttänyt capability-tarvetta."
    Assert-Equal 0 $global:AndroidProjectCheckLastExitCode "Julkinen test-check PlanOnly palautti virheen."

    $legacyRoot = New-LegacyTestProject
    $temporaryRoots.Add($legacyRoot)
    $legacyBuildPlan = Invoke-AndroidProjectCheck -Command "build-check" -Root $legacyRoot -PlanOnly 6>&1 | Out-String
    Assert-True ($legacyBuildPlan -match "build-check") "Legacy-manifestin julkinen build-check ei käyttänyt build-backendia."
    Assert-True ($legacyBuildPlan -match ":app:assembleDebug") "Legacy-manifestin julkinen build-check ei näyttänyt manifestin tehtävää."
    Assert-Equal 0 $global:AndroidProjectCheckLastExitCode "Legacy-manifestin julkinen build-check PlanOnly palautti virheen."

    "ProjectCheckManifestEngine.Tests.ps1: OK"
}
finally {
    foreach ($root in $temporaryRoots) {
        if (Test-Path -LiteralPath $root) {
            Remove-Item -LiteralPath $root -Recurse -Force
        }
    }
}
