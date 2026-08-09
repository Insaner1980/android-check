#Requires -Version 5.1

$ErrorActionPreference = "Stop"

$workspaceRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $workspaceRoot "tools\AndroidProjectChecks.psm1"
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("android check scope fixture " + [guid]::NewGuid().ToString("N"))

function Assert-True {
    param(
        [Parameter(Mandatory)][bool]$Condition,
        [Parameter(Mandatory)][string]$Message
    )

    if (-not $Condition) {
        throw $Message
    }
}

function Assert-Equal {
    param(
        [Parameter(Mandatory)]$Expected,
        [Parameter(Mandatory)]$Actual,
        [Parameter(Mandatory)][string]$Message
    )

    if ($Expected -ne $Actual) {
        throw "$Message Expected: '$Expected'. Actual: '$Actual'."
    }
}

Import-Module $modulePath -Force
$androidModule = Get-Module AndroidProjectChecks

try {
    $reportsRoot = Join-Path $tempRoot "reports"
    $appRoot = Join-Path $tempRoot "mobile app"
    $libraryRoot = Join-Path $tempRoot "features\nested library"
    New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $tempRoot "config") | Out-Null
    Set-Content -LiteralPath (Join-Path $tempRoot "config\android-check.json") -Encoding utf8 -Value @'
{
  "schemaVersion": 1,
  "projectId": "missing-semgrep-config",
  "checks": {
    "semgrepConfig": null
  }
}
'@
    $missingSemgrepConfigRejected = $false
    try {
        & $androidModule {
            param($Root)
            Get-AndroidProjectConfig -Root $Root
        } $tempRoot | Out-Null
    }
    catch {
        $missingSemgrepConfigRejected = $_.Exception.Message -match "checks\.semgrepConfig is required"
    }
    Assert-True $missingSemgrepConfigRejected "Null Semgrep -konfiguraatio ei saa muuttua projektijuuren skannaukseksi."

    Set-Content -LiteralPath (Join-Path $tempRoot "settings.gradle.kts") -Encoding utf8 -Value @'
include(":mobile")
val unrelatedLabel = ":ghost"
val documentedInclude = """include(":documented")"""
val documentedIncludedBuild = """includeBuild("outside-build")"""
// include(":commented")
includeBuild("build-logic")
'@
    $settingsModules = @(& $androidModule {
        param($Root)
        Get-SettingsModulePaths -Root $Root
    } $tempRoot)
    Assert-Equal 1 $settingsModules.Count "Settings-parseri ei saa tulkita kommentteja tai irrallisia merkkijonoja moduuleiksi."
    Assert-Equal ":mobile" $settingsModules[0] "Settings-parseri ei löytänyt include-direktiivin moduulia."
    $settingsIncludedBuilds = @(& $androidModule {
        param($Root)
        Get-SettingsIncludedBuildPaths -Root $Root
    } $tempRoot)
    Assert-Equal 1 $settingsIncludedBuilds.Count "Settings-parseri ei löytänyt includeBuild-direktiiviä."
    Assert-Equal "build-logic" $settingsIncludedBuilds[0] "Settings-parseri palautti väärän included build -polun."

    foreach ($path in @(
        $reportsRoot,
        (Join-Path $appRoot "src\main\kotlin"),
        (Join-Path $appRoot "src\test\kotlin"),
        (Join-Path $appRoot "src\benchmark\kotlin"),
        (Join-Path $libraryRoot "src\main\java"),
        (Join-Path $libraryRoot "src\androidTest\java"),
        (Join-Path $tempRoot "build-logic\src\main\kotlin")
    )) {
        New-Item -ItemType Directory -Force -Path $path | Out-Null
    }
    Set-Content -LiteralPath (Join-Path $appRoot "src\main\kotlin\App.kt") -Encoding utf8 -Value "class App"
    Set-Content -LiteralPath (Join-Path $appRoot "src\test\kotlin\AppTest.kt") -Encoding utf8 -Value "class AppTest"
    Set-Content -LiteralPath (Join-Path $appRoot "build.gradle.kts") -Encoding utf8 -Value ""
    Set-Content -LiteralPath (Join-Path $appRoot "src\benchmark\kotlin\benchmark-profile.txt") -Encoding utf8 -Value "fixture"
    Set-Content -LiteralPath (Join-Path $libraryRoot "src\main\java\Library.java") -Encoding utf8 -Value "class Library {}"
    Set-Content -LiteralPath (Join-Path $libraryRoot "src\androidTest\java\LibraryTest.java") -Encoding utf8 -Value "class LibraryTest {}"
    Set-Content -LiteralPath (Join-Path $tempRoot "build-logic\src\main\kotlin\Convention.kt") -Encoding utf8 -Value "class Convention"
    New-Item -ItemType Directory -Force -Path (Join-Path $tempRoot "gradle\wrapper") | Out-Null
    Set-Content -LiteralPath (Join-Path $tempRoot "gradle\wrapper\gradle-wrapper.properties") -Encoding utf8 -Value "distributionUrl=https\://services.gradle.org/distributions/gradle-9.6.1-bin.zip"
    Set-Content -LiteralPath (Join-Path $tempRoot "gradle\libs.versions.toml") -Encoding utf8 -Value @'
[versions]
agp = "9.3.1"
detekt = "2.0.0-alpha.5"
ktlintGradle = "14.2.0"
owaspDependencyCheck = "12.2.2"
composeStabilityAnalyzer = "0.12.0"
detektComposeRules = "0.6.3"
'@

    $appModule = [pscustomobject]@{
        RelativePath = "mobile app"
        AbsolutePath = $appRoot
        GradlePath = ":mobile"
        Kind = "android-application"
        Required = $true
        Variants = @("debug", "release")
        SourceSets = @("main", "test")
    }
    $libraryModule = [pscustomobject]@{
        RelativePath = "features\nested library"
        AbsolutePath = $libraryRoot
        GradlePath = ":features:nested"
        Kind = "android-library"
        Required = $true
        Variants = @("debug", "release")
        SourceSets = @("main", "androidTest")
    }
    $includedBuild = [pscustomobject]@{
        RelativePath = "build-logic"
        AbsolutePath = (Join-Path $tempRoot "build-logic")
        GradlePath = ":build-logic"
        Kind = "included-build"
        Required = $true
        Variants = @()
        SourceSets = @("main")
        DependencyTasks = @(":build-logic:dependencies")
    }
    $context = [pscustomobject]@{
        Root = $tempRoot
        ReportsDir = $reportsRoot
        RunId = "scope-fixture"
        Config = [pscustomobject]@{
            Name = "scope-fixture"
            PrimaryModule = $appModule
            Modules = @($appModule, $libraryModule)
            ApplicationModules = @($appModule)
            IncludedBuilds = @($includedBuild)
            GradleDependencyConfigurations = @("debugRuntimeClasspath", "releaseRuntimeClasspath")
        }
    }

    $missingKtlintTasksRejected = $false
    try {
        & $androidModule {
            Get-RequiredLintCheckTasks `
                -Checks ([pscustomobject]@{ ktlintTasks = @() }) `
                -PropertyName "ktlintTasks"
        } | Out-Null
    }
    catch {
        $missingKtlintTasksRejected = $_.Exception.Message -match "checks\.ktlintTasks must declare at least one Gradle task"
    }
    Assert-True $missingKtlintTasksRejected "lc ei saa hyväksyä projektia, jolta puuttuvat ktlint-tehtävät."

    $missingDependencyCheckTasksRejected = $false
    try {
        & $androidModule {
            Get-RequiredLintCheckTasks `
                -Checks ([pscustomobject]@{ dependencyCheckTasks = @() }) `
                -PropertyName "dependencyCheckTasks"
        } | Out-Null
    }
    catch {
        $missingDependencyCheckTasksRejected = $_.Exception.Message -match "checks\.dependencyCheckTasks must declare at least one Gradle task"
    }
    Assert-True $missingDependencyCheckTasksRejected "sc ei saa arvata puuttuvaa OWASP Dependency-Check -tehtävää."

    $unknownDependencyCheckModuleRejected = $false
    try {
        & $androidModule {
            param($Modules)
            Assert-DependencyCheckTaskScope `
                -Modules $Modules `
                -Tasks @(":undeclared:dependencyCheckAggregate")
        } @($appModule, $libraryModule)
    }
    catch {
        $unknownDependencyCheckModuleRejected =
            $_.Exception.Message -match "checks\.dependencyCheckTasks" -and
            $_.Exception.Message -match ":undeclared"
    }
    Assert-True $unknownDependencyCheckModuleRejected "sc ei saa suorittaa OWASP-tehtävää manifestin ulkopuolisessa moduulissa."

    $incompleteLintCoverageRejected = $false
    try {
        & $androidModule {
            param($Modules)
            Assert-LintCheckTaskCoverage `
                -Modules $Modules `
                -KtlintTasks @(":mobile:ktlintCheck") `
                -DetektTasks @(":mobile:detekt") `
                -LintTasks @(":mobile:lintDebug")
        } @($appModule, $libraryModule)
    }
    catch {
        $incompleteLintCoverageRejected =
            $_.Exception.Message -match "checks\.ktlintTasks" -and
            $_.Exception.Message -match ":features:nested"
    }
    Assert-True $incompleteLintCoverageRejected "lc ei saa ohittaa manifestissa vaadittua Android-moduulia."

    & $androidModule {
        param($Modules)
        Assert-LintCheckTaskCoverage `
            -Modules $Modules `
            -KtlintTasks @("ktlintCheck") `
            -DetektTasks @("detektCheck") `
            -LintTasks @("lint")
    } @($appModule, $libraryModule)

    $provenance = & $androidModule {
        param($Context)
        $previousContext = $script:ActiveContext
        try {
            $script:ActiveContext = $Context
            return [pscustomobject]@{
                Detekt = Get-CheckResultProvenance -Name "detekt"
                Ktlint = Get-CheckResultProvenance -Name "ktlint"
                AndroidLint = Get-CheckResultProvenance -Name "android lint"
                Owasp = Get-CheckResultProvenance -Name "owasp dependency-check"
                Stability = Get-CheckResultProvenance -Name "compose stability analyzer"
                ComposeRules = Get-CheckResultProvenance -Name "compose-rules"
            }
        }
        finally {
            $script:ActiveContext = $previousContext
        }
    } $context
    Assert-Equal "detekt" $provenance.Detekt.Tool "Detekt-provenienssi ei nimeä todellista analysaattoria."
    Assert-Equal "2.0.0-alpha.5" $provenance.Detekt.ToolVersion "Detekt-provenienssi ei käytä version catalogin versiota."
    Assert-Equal "ktlint-gradle" $provenance.Ktlint.Tool "ktlint-provenienssi ei nimeä Gradle-pluginia."
    Assert-Equal "14.2.0" $provenance.Ktlint.ToolVersion "ktlint-provenienssi ei käytä version catalogin pluginiversiota."
    Assert-Equal "android-lint" $provenance.AndroidLint.Tool "Android Lint -provenienssi ei nimeä analysaattoria."
    Assert-Equal "9.3.1" $provenance.AndroidLint.ToolVersion "Android Lint -provenienssi ei sido AGP-versiota."
    Assert-Equal "dependency-check-gradle" $provenance.Owasp.Tool "OWASP-provenienssi ei nimeä Gradle-pluginia."
    Assert-Equal "12.2.2" $provenance.Owasp.ToolVersion "OWASP-provenienssi ei käytä version catalogin versiota."
    Assert-Equal "stability-analyzer" $provenance.Stability.Tool "Stability-provenienssi ei nimeä analysaattoria."
    Assert-Equal "0.12.0" $provenance.Stability.ToolVersion "Stability-provenienssi ei käytä version catalogin versiota."
    Assert-Equal "compose-rules" $provenance.ComposeRules.Tool "Compose Rules -provenienssi ei nimeä sääntökokoelmaa."
    Assert-Equal "0.6.3" $provenance.ComposeRules.ToolVersion "Compose Rules -provenienssi ei käytä version catalogin versiota."

    $mobSfPaths = @(& $androidModule {
        param($Context)
        Get-MobSfScanPaths -Context $Context
    } $context)
    Assert-True ($mobSfPaths -contains "mobile app/src/main") "MobSF ei kata sovellusmoduulin manifestissa ilmoitettua main-source setiä."
    Assert-True ($mobSfPaths -contains "mobile app/src/test") "MobSF ei kata sovellusmoduulin manifestissa ilmoitettua test-source setiä."
    Assert-True ($mobSfPaths -contains "features/nested library/src/main") "MobSF ei kata sisäkkäisen kirjastomoduulin main-source setiä."
    Assert-True ($mobSfPaths -contains "features/nested library/src/androidTest") "MobSF ei kata sisäkkäisen kirjastomoduulin androidTest-source setiä."
    Assert-True ($mobSfPaths -contains "build-logic/src/main") "MobSF ei kata manifestissa ilmoitetun included buildin lähteitä."
    Assert-True ($mobSfPaths -notcontains "mobile app/src/benchmark") "MobSF ei saa laajentaa kattavuutta manifestin ulkopuoliseen source setiin."

    $exceptionRegistryPath = Join-Path $tempRoot "config\check-exceptions.json"
    Set-Content -LiteralPath $exceptionRegistryPath -Encoding utf8 -Value @'
{"schemaVersion":1,"exceptions":[{"id":"fixture-mobsf","tool":"mobsfscan","rule":"android_task_hijacking2","findingPath":"mobile app/src/main/AndroidManifest.xml"}]}
'@
    $context.Config | Add-Member -NotePropertyName ExceptionRegistryPath -NotePropertyValue $exceptionRegistryPath
    $mobSfPlan = & $androidModule { param($Context) Get-CheckPlan -Command "mobsf-scan" -Context $Context } $context
    $mobSfPlanText = $mobSfPlan -join "`n"
    Assert-True ($mobSfPlanText -match [regex]::Escape("fixture-mobsf")) "MobSF-suunnitelma ei nimea kaytettavaa poikkeusta."
    Assert-True ($mobSfPlanText -match [regex]::Escape("android_task_hijacking2")) "MobSF-suunnitelma ei rajaa poikkeusta yhteen saantoon."
    Assert-True ($mobSfPlanText -match [regex]::Escape("mobile app/src/main/AndroidManifest.xml")) "MobSF-suunnitelma ei kerro poikkeuksen tarkkaa findingPath-polkua."

    $undeclaredRoot = Join-Path $tempRoot "undeclared source app"
    foreach ($path in @(
        (Join-Path $undeclaredRoot "src\main\kotlin"),
        (Join-Path $undeclaredRoot "src\debug\kotlin")
    )) {
        New-Item -ItemType Directory -Force -Path $path | Out-Null
    }
    Set-Content -LiteralPath (Join-Path $undeclaredRoot "src\main\kotlin\Main.kt") -Encoding utf8 -Value "class Main"
    Set-Content -LiteralPath (Join-Path $undeclaredRoot "src\debug\kotlin\DebugOnly.kt") -Encoding utf8 -Value "class DebugOnly"
    $undeclaredModule = [pscustomobject]@{
        RelativePath = "undeclared source app"
        AbsolutePath = $undeclaredRoot
        GradlePath = ":undeclared"
        Kind = "android-application"
        Required = $true
        Variants = @("debug")
        SourceSets = @("main")
    }
    $undeclaredContext = [pscustomobject]@{
        Root = $tempRoot
        Config = [pscustomobject]@{
            Modules = @($undeclaredModule)
            ApplicationModules = @($undeclaredModule)
        }
    }
    $undeclaredSourceSetRejected = $false
    try {
        & $androidModule {
            param($Context)
            Get-MobSfScanPaths -Context $Context
        } $undeclaredContext | Out-Null
    }
    catch {
        $undeclaredSourceSetRejected =
            $_.Exception.Message -match "CONFIG_INVALID" -and
            $_.Exception.Message -match "debug"
    }
    Assert-True $undeclaredSourceSetRejected "MobSF ei saa ohittaa ilmoittamatonta koodia sisältävää source setiä."

    Set-Content -LiteralPath (Join-Path $tempRoot ".mobsf") -Encoding utf8 -Value @'
ignore-rules:
  - android_task_hijacking2

ignore-paths:
  - reports
'@
    $broadMobSfRuleRejected = $false
    try {
        & $androidModule {
            param($Context)
            Assert-MobSfConfigScope -Context $Context
        } $context
    }
    catch {
        $broadMobSfRuleRejected =
            $_.Exception.Message -match "CONFIG_INVALID" -and
            $_.Exception.Message -match "ignore-rules"
    }
    Assert-True $broadMobSfRuleRejected "MobSF:n projektinlaajuinen ignore-rules ei saa ohittaa täsmällistä poikkeusrekisteriä."

    Set-Content -LiteralPath (Join-Path $tempRoot ".mobsf") -Encoding utf8 -Value @'
ignore-paths:
  - mobile app/src/test
'@
    $declaredMobSfSourceSetIgnoreRejected = $false
    try {
        & $androidModule {
            param($Context)
            Assert-MobSfConfigScope -Context $Context
        } $context
    }
    catch {
        $declaredMobSfSourceSetIgnoreRejected =
            $_.Exception.Message -match "CONFIG_INVALID" -and
            $_.Exception.Message -match "mobile app/src/test"
    }
    Assert-True $declaredMobSfSourceSetIgnoreRejected "MobSF ei saa ohittaa manifestissa ilmoitettua source setiä .mobsf-polulla."

    Set-Content -LiteralPath (Join-Path $tempRoot ".mobsf") -Encoding utf8 -Value @'
ignore-rules: [android_task_hijacking2]
'@
    $inlineMobSfRuleRejected = $false
    try {
        & $androidModule {
            param($Context)
            Assert-MobSfConfigScope -Context $Context
        } $context
    }
    catch {
        $inlineMobSfRuleRejected =
            $_.Exception.Message -match "CONFIG_INVALID" -and
            $_.Exception.Message -match "ignore-rules"
    }
    Assert-True $inlineMobSfRuleRejected "MobSF:n inline ignore-rules ei saa kiertää projektinlaajuisen ohituksen estoa."

    Set-Content -LiteralPath (Join-Path $tempRoot ".mobsf") -Encoding utf8 -Value @'
ignore-paths: [mobile app/src/test]
'@
    $inlineMobSfPathRejected = $false
    try {
        & $androidModule {
            param($Context)
            Assert-MobSfConfigScope -Context $Context
        } $context
    }
    catch {
        $inlineMobSfPathRejected =
            $_.Exception.Message -match "CONFIG_INVALID" -and
            $_.Exception.Message -match "ignore-paths"
    }
    Assert-True $inlineMobSfPathRejected "MobSF:n inline ignore-paths ei saa kiertää lähdekattavuuden validointia."

    Set-Content -LiteralPath (Join-Path $tempRoot ".mobsf") -Encoding utf8 -Value @'
ignore-paths:
  - .gradle
  - reports

severity-filter:
  - WARNING
  - ERROR
'@
    & $androidModule {
        param($Context)
        Assert-MobSfConfigScope -Context $Context
    } $context

    $missingSourceSetModule = [pscustomobject]@{
        RelativePath = $appModule.RelativePath
        AbsolutePath = $appModule.AbsolutePath
        GradlePath = $appModule.GradlePath
        Kind = $appModule.Kind
        Required = $true
        Variants = @("debug")
        SourceSets = @("main", "declaredButMissing")
    }
    $missingSourceSetContext = [pscustomobject]@{
        Root = $tempRoot
        ReportsDir = $reportsRoot
        RunId = "missing-source-set"
        Config = [pscustomobject]@{
            Name = "missing-source-set"
            Modules = @($missingSourceSetModule)
            ApplicationModules = @($missingSourceSetModule)
        }
    }
    $missingSourceSetRejected = $false
    try {
        & $androidModule {
            param($Context)
            Get-MobSfScanPaths -Context $Context
        } $missingSourceSetContext | Out-Null
    }
    catch {
        $missingSourceSetRejected = $_.Exception.Message -match "CONFIG_INVALID"
    }
    Assert-True $missingSourceSetRejected "Manifestissa ilmoitettua puuttuvaa source setiä ei saa ohittaa."

    $escapingSourceSetModule = [pscustomobject]@{
        RelativePath = $appModule.RelativePath
        AbsolutePath = $appModule.AbsolutePath
        GradlePath = $appModule.GradlePath
        Kind = $appModule.Kind
        Required = $true
        Variants = @("debug")
        SourceSets = @("..\..\outside")
    }
    $escapingSourceSetContext = [pscustomobject]@{
        Root = $tempRoot
        ReportsDir = $reportsRoot
        RunId = "escaping-source-set"
        Config = [pscustomobject]@{
            Name = "escaping-source-set"
            Modules = @($escapingSourceSetModule)
            ApplicationModules = @($escapingSourceSetModule)
        }
    }
    $escapingSourceSetRejected = $false
    try {
        & $androidModule {
            param($Context)
            Get-MobSfScanPaths -Context $Context
        } $escapingSourceSetContext | Out-Null
    }
    catch {
        $escapingSourceSetRejected = $_.Exception.Message -match "CONFIG_INVALID"
    }
    Assert-True $escapingSourceSetRejected "Source set ei saa poistua moduulin src-juuresta."

    $escapingModuleRejected = $false
    try {
        & $androidModule {
            param($Root)
            Get-ManifestModule -Root $Root -Module ([pscustomobject]@{
                path = ":escape"
                relativePath = "..\outside"
                kind = "android-library"
                required = $true
                variants = @("debug")
                sourceSets = @("main")
            })
        } $tempRoot | Out-Null
    }
    catch {
        $escapingModuleRejected = $_.Exception.Message -match "CONFIG_INVALID"
    }
    Assert-True $escapingModuleRejected "Manifestimoduulin relativePath ei saa poistua projektijuuresta."

    $missingManifestSourceSetRejected = $false
    try {
        & $androidModule {
            param($Root, $RelativePath)
            Get-ManifestModule -Root $Root -Module ([pscustomobject]@{
                path = ":mobile"
                relativePath = $RelativePath
                kind = "android-application"
                required = $true
                variants = @("debug")
                sourceSets = @("main", "declaredButMissing")
            })
        } $tempRoot "mobile app" | Out-Null
    }
    catch {
        $missingManifestSourceSetRejected = $_.Exception.Message -match "declared source set 'declaredButMissing' is missing"
    }
    Assert-True $missingManifestSourceSetRejected "PlanOnly-kontekstin pitää hylätä puuttuva deklaroitu source set ennen skannereita."

    $pmdKotlinPaths = @(& $androidModule {
        param($Context)
        Get-PmdLanguageSourceDirectories -Context $Context -Language kotlin
    } $context)
    $pmdJavaPaths = @(& $androidModule {
        param($Context)
        Get-PmdLanguageSourceDirectories -Context $Context -Language java
    } $context)
    Assert-True ($pmdKotlinPaths -contains "mobile app\src\main\kotlin") "PMD ei kata sovellusmoduulin main-Kotlin-lähteitä."
    Assert-True ($pmdKotlinPaths -contains "mobile app\src\test\kotlin") "PMD ei kata manifestissa ilmoitettuja testilähteitä."
    Assert-True ($pmdKotlinPaths -notcontains "mobile app\src\benchmark\kotlin") "PMD ei saa skannata manifestin ulkopuolista source setiä."
    Assert-True ($pmdJavaPaths -contains "features\nested library\src\main\java") "PMD ei kata sisäkkäisen kirjastomoduulin Java-lähteitä."
    Assert-True ($pmdJavaPaths -contains "features\nested library\src\androidTest\java") "PMD ei kata kirjastomoduulin androidTest-lähteitä."
    Assert-True ($pmdKotlinPaths -contains "build-logic\src\main\kotlin") "PMD ei kata manifestissa ilmoitetun included buildin Kotlin-lähteitä."

    $dependencyTargets = @(& $androidModule {
        param($Context)
        Get-GradleDependencyTargets -Context $Context
    } $context)
    Assert-Equal 5 $dependencyTargets.Count "Riippuvuustarkistus ei muodosta kaikkia required-moduuli/variantti/included-build-kohteita."
    Assert-True (@($dependencyTargets | Where-Object { $_.Task -eq ":mobile:dependencies" -and $_.Configuration -eq "debugRuntimeClasspath" }).Count -eq 1) "Sovellusmoduulin debug-riippuvuuskohde puuttuu."
    Assert-True (@($dependencyTargets | Where-Object { $_.Task -eq ":features:nested:dependencies" -and $_.Configuration -eq "releaseRuntimeClasspath" }).Count -eq 1) "Kirjastomoduulin release-riippuvuuskohde puuttuu."
    Assert-True (@($dependencyTargets | Where-Object { $_.Task -eq ":build-logic:dependencies" -and $_.Configuration -eq "runtimeClasspath" }).Count -eq 1) "Included buildin riippuvuuskohde puuttuu."

    $stabilityInvocation = & $androidModule {
        param($Context)

        function Get-ProjectText {
            return "id(`"com.github.skydoves.compose.stability.analyzer`")"
        }
        function Get-GradleExecutable {
            return "gradle-fixture.cmd"
        }
        $script:CapturedStabilityArguments = @()
        function Invoke-NativeReport {
            param($Executable, $Arguments, $WorkingDirectory, $ReportPath, $Title, $Context, $Environment)
            $script:CapturedStabilityArguments = @($Arguments)
            Set-Content -LiteralPath $ReportPath -Encoding utf8 -Value "fixture"
            return 0
        }

        $Context.Config | Add-Member -NotePropertyName StabilityCheckTasks -NotePropertyValue @(":mobile:stabilityCheck", ":features:nested:stabilityCheck") -Force
        $Context.Config | Add-Member -NotePropertyName StabilityCheckTask -NotePropertyValue ":mobile:stabilityCheck" -Force
        $result = Invoke-ComposeStabilityCommand -Context $Context
        return [pscustomobject]@{
            Result = $result
            Arguments = @($script:CapturedStabilityArguments)
        }
    } $context
    Assert-Equal "CLEAN" $stabilityInvocation.Result.State "Usean stability-taskin ajo ei onnistunut fixturellä."
    Assert-True ($stabilityInvocation.Arguments -contains ":mobile:stabilityCheck") "Ensimmäinen stability-task puuttuu Gradle-kutsusta."
    Assert-True ($stabilityInvocation.Arguments -contains ":features:nested:stabilityCheck") "Toinen stability-task jäi ajamatta."

    $positiveCountOnlyPath = Join-Path $tempRoot "lint-positive-count-only.txt"
    $unknownSchemaPath = Join-Path $tempRoot "lint-unknown-schema.txt"
    $cleanCountPath = Join-Path $tempRoot "lint-clean-count.txt"
    Set-Content -LiteralPath $positiveCountOnlyPath -Encoding utf8 -Value "0 errors, 1 warnings"
    Set-Content -LiteralPath $unknownSchemaPath -Encoding utf8 -Value "Warning from an unknown lint layout [DataExtractionRules]"
    Set-Content -LiteralPath $cleanCountPath -Encoding utf8 -Value "0 errors, 0 warnings"

    $lintValidation = & $androidModule {
        param($PositiveCountOnlyPath, $UnknownSchemaPath, $CleanCountPath)
        [pscustomobject]@{
            PositiveCountOnly = Test-AndroidLintTextReport -ReportPath $PositiveCountOnlyPath
            UnknownSchema = Test-AndroidLintTextReport -ReportPath $UnknownSchemaPath
            CleanCount = Test-AndroidLintTextReport -ReportPath $CleanCountPath
        }
    } $positiveCountOnlyPath $unknownSchemaPath $cleanCountPath
    Assert-True (-not $lintValidation.PositiveCountOnly) "Positiivinen count-only Android Lint -raportti ei saa muuttua CLEAN-tulokseksi."
    Assert-True (-not $lintValidation.UnknownSchema) "Tuntematon Android Lint -riviskeema ei saa muuttua CLEAN-tulokseksi."
    Assert-True $lintValidation.CleanCount "Nollalöydöksen Android Lint -yhteenveto pitää hyväksyä."

    $pmdResult = & $androidModule {
        param($Context)

        function Resolve-PmdExecutable {
            return "pmd-fixture.cmd"
        }
        function Invoke-NativeReport {
            param($Executable, $Arguments, $WorkingDirectory, $ReportPath, $Title, $Context)
            Set-Content -LiteralPath $ReportPath -Encoding utf8 -Value "Found duplicated code"
            return 4
        }

        Invoke-PmdCheckCommand -Context $Context
    } $context
    Assert-Equal "FINDINGS" $pmdResult.State "PMD CPD:n native exit 4 pitää tulkita löydökseksi."
    Assert-Equal 1 $pmdResult.ExitCode "PMD CPD -löydöksen semanttisen exit-koodin pitää olla 1."
    Assert-Equal 4 $pmdResult.NativeExitCode "PMD CPD:n native exit 4 pitää säilyttää provenienssissa."

    $truffleRoot = Join-Path $tempRoot "truffle missing tool"
    $truffleReports = Join-Path $truffleRoot "reports"
    New-Item -ItemType Directory -Force -Path $truffleReports | Out-Null
    $legacyJsonPath = Join-Path $truffleReports "trufflehog.jsonl"
    Set-Content -LiteralPath $legacyJsonPath -Encoding utf8 -Value '{"DetectorName":"Fixture","Raw":"must-not-survive","RawV2":"must-not-survive"}'
    $truffleContext = [pscustomobject]@{
        Root = $truffleRoot
        ReportsDir = $truffleReports
        RunId = "missing-tool-fixture"
        Config = [pscustomobject]@{ Name = "missing-tool-fixture" }
    }
    $truffleResult = & $androidModule {
        param($Context)

        function Resolve-TruffleHogExecutable {
            throw "fixture tool missing"
        }

        Invoke-TruffleHogScan -Context $Context
    } $truffleContext
    Assert-Equal "ERROR" $truffleResult.State "Puuttuvan TruffleHogin pitää olla ERROR."
    $retiredJson = Get-Content -Raw -LiteralPath $legacyJsonPath
    Assert-True ($retiredJson -notmatch '"Raw(V2)?"') "Puuttuva TruffleHog ei saa jättää vanhaa raakasecret-JSONL:ää yhteensopivuuspolkuun."
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        $resolvedTempBase = (Resolve-Path -LiteralPath ([IO.Path]::GetTempPath())).Path
        $resolvedFixture = (Resolve-Path -LiteralPath $tempRoot).Path
        Assert-True ($resolvedFixture.StartsWith($resolvedTempBase, [StringComparison]::OrdinalIgnoreCase)) "Väliaikainen testihakemisto ei ole temp-hakemiston alla."
        Remove-Item -LiteralPath $resolvedFixture -Recurse -Force
    }
}

Write-Output "ScopeAndParserSafety.Tests.ps1 OK"
