#Requires -Version 5.1

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$workspaceRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $workspaceRoot "tools\AndroidProjectChecks.psm1"
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("android-check-compose-rules-" + [guid]::NewGuid().ToString("N"))

function Assert-Equal {
    param($Expected, $Actual, [Parameter(Mandatory)][string]$Message)

    if ($Expected -ne $Actual) {
        throw "$Message Expected '$Expected', got '$Actual'."
    }
}

function Assert-True {
    param([bool]$Condition, [Parameter(Mandatory)][string]$Message)

    if (-not $Condition) {
        throw $Message
    }
}

Import-Module $modulePath -Force
$module = Get-Module AndroidProjectChecks

try {
    $reportsDirectory = Join-Path $tempRoot "reports"
    $gradleDirectory = Join-Path $tempRoot "gradle"
    New-Item -ItemType Directory -Force -Path $reportsDirectory, $gradleDirectory | Out-Null
    Set-Content -LiteralPath (Join-Path $tempRoot "gradlew.bat") -Encoding ascii -Value "@exit /b 0"
    Set-Content -LiteralPath (Join-Path $gradleDirectory "libs.versions.toml") -Encoding utf8 -Value @(
        "[libraries]"
        'compose-rules-detekt = { module = "io.nlopez.compose.rules:detekt", version = "0.5.9" }'
        'compose-rules-ktlint = { module = "io.nlopez.compose.rules:ktlint", version = "0.5.9" }'
    )

    $context = [pscustomobject]@{
        Root = $tempRoot
        ReportsDir = $reportsDirectory
        RunId = "compose-rules-fixture"
        Config = [pscustomobject]@{
            Name = "compose-rules-fixture"
            ApplicationModules = @()
            KtlintTask = ":app:ktlintCheck"
            KtlintTasks = @(":app:ktlintCheck")
            DetektTask = ":app:detekt"
            DetektTasks = @(":app:detekt")
            KtlintReportFormat = "detekt-checkstyle"
        }
    }

    $classification = & $module {
        param($Context)

        function Invoke-ManagedProcess {
            param($Executable, $Arguments, $WorkingDirectory, $Environment, $TimeoutSeconds, $StandardInput)

            return [pscustomobject]@{
                ExitCode = $script:composeRulesFixtureExitCode
                TimedOut = $false
                StandardOutput = $script:composeRulesFixtureOutput
                StandardError = ""
            }
        }

        $script:composeRulesFixtureExitCode = 1
        $script:composeRulesFixtureOutput = "Analysis failed with 2 issues."
        $detekt = Invoke-GradleTaskReport `
            -Context $Context `
            -Task @(":app:detekt") `
            -ReportName "detekt-findings.txt" `
            -Title "compose-rules detekt" `
            -StaticAnalysisFindingPolicy "Detekt"

        $script:composeRulesFixtureOutput = "KtLint found code style violations. Please see the following reports:"
        $ktlint = Invoke-GradleTaskReport `
            -Context $Context `
            -Task @(":app:ktlintCheck") `
            -ReportName "ktlint-findings.txt" `
            -Title "compose-rules ktlint" `
            -StaticAnalysisFindingPolicy "Ktlint"

        $script:composeRulesFixtureOutput = "Dependency verification failed for configuration 'detekt'."
        $technical = Invoke-GradleTaskReport `
            -Context $Context `
            -Task @(":app:detekt") `
            -ReportName "detekt-error.txt" `
            -Title "compose-rules detekt" `
            -StaticAnalysisFindingPolicy "Detekt"

        $script:composeRulesFixtureOutput = @"
Run failed with 3 invalid config properties.
Analysis failed with 28 issues.
"@
        $invalidConfig = Invoke-GradleTaskReport `
            -Context $Context `
            -Task @(":app:detekt") `
            -ReportName "detekt-invalid-config.txt" `
            -Title "compose-rules detekt" `
            -StaticAnalysisFindingPolicy "Detekt"

        return [pscustomobject]@{
            Detekt = $detekt
            Ktlint = $ktlint
            Technical = $technical
            InvalidConfig = $invalidConfig
        }
    } $context

    Assert-Equal "FINDINGS" $classification.Detekt.State "Detekt-löydös luokiteltiin tekniseksi virheeksi."
    Assert-Equal "FINDINGS" $classification.Ktlint.State "Ktlint-löydös luokiteltiin tekniseksi virheeksi."
    Assert-Equal "ERROR" $classification.Technical.State "Dependency verification -virhe luokiteltiin löydökseksi."
    Assert-Equal "ERROR" $classification.InvalidConfig.State "Virheellinen Detekt-konfiguraatio luokiteltiin löydökseksi."

    $plan = & $module {
        param($Context)
        Get-CheckPlan -Command "compose-rules" -Context $Context
    } $context
    $planText = $plan -join "`n"
    Assert-True ($planText -match [regex]::Escape(":app:ktlintCheck")) "Compose Rules -suunnitelma ei kerro ktlint-tehtävää."
    Assert-True ($planText -match [regex]::Escape(":app:detekt")) "Compose Rules -suunnitelma ei kerro Detekt-tehtävää."
    Assert-True ($planText -match [regex]::Escape("reports/compose-rules-gradle.txt")) "Compose Rules -suunnitelma ei kerro yhteistä Gradle-snapshotia."
    Assert-True ($planText -match "no dependency or plugin changes") "Compose Rules -suunnitelma ei rajaa riippuvuus- ja pluginimuutoksia pois."

    $execution = & $module {
        param($Context)

        $script:composeRulesProcessCalls = 0
        $script:composeRulesArguments = @()
        function Invoke-ManagedProcess {
            param($Executable, $Arguments, $WorkingDirectory, $Environment, $TimeoutSeconds, $StandardInput)

            $script:composeRulesProcessCalls++
            $script:composeRulesArguments = @($Arguments)
            $ktlintReportDirectory = Join-Path $WorkingDirectory "app\build\reports\ktlint"
            $detektReportDirectory = Join-Path $WorkingDirectory "app\build\reports\detekt"
            New-Item -ItemType Directory -Force -Path $ktlintReportDirectory, $detektReportDirectory | Out-Null
            Set-Content -LiteralPath (Join-Path $ktlintReportDirectory "ktlintCheck.xml") -Encoding utf8 -Value '<?xml version="1.0" encoding="UTF-8"?><checkstyle version="4.3"></checkstyle>'
            Set-Content -LiteralPath (Join-Path $detektReportDirectory "detekt.xml") -Encoding utf8 -Value '<?xml version="1.0" encoding="UTF-8"?><checkstyle version="4.3"></checkstyle>'
            return [pscustomobject]@{
                ExitCode = 0
                TimedOut = $false
                StandardOutput = "fixture Gradle success"
                StandardError = ""
            }
        }

        $results = @(Invoke-ComposeRulesCommand -Context $Context)
        return [pscustomobject]@{
            ProcessCalls = $script:composeRulesProcessCalls
            Arguments = @($script:composeRulesArguments)
            Results = @($results)
        }
    } $context

    Assert-Equal 1 $execution.ProcessCalls "Compose Rules ei ajanut ktlintia ja Detektiä samassa Gradle-snapshotissa."
    Assert-True ($execution.Arguments -contains ":app:ktlintCheck") "Compose Rules ei ajanut ktlint-tehtävää. Arguments: $($execution.Arguments -join ' | ')"
    Assert-True ($execution.Arguments -contains ":app:detekt") "Compose Rules ei ajanut Detekt-tehtävää. Arguments: $($execution.Arguments -join ' | ')"
    Assert-Equal 2 $execution.Results.Count "Compose Rules ei palauttanut kahta erillistä tulosta."
    Assert-True (Test-Path -LiteralPath (Join-Path $reportsDirectory "compose-rules-gradle.txt")) "Compose Rules -yhteenvetoraportti puuttuu."

    Set-Content -LiteralPath (Join-Path $gradleDirectory "libs.versions.toml") -Encoding utf8 -Value @(
        "[libraries]"
        'compose-rules-detekt = { module = "io.nlopez.compose.rules:detekt", version = "0.5.9" }'
    )
    $partialExecution = & $module {
        param($Context)

        $script:composeRulesTaskCalls = [System.Collections.Generic.List[string]]::new()
        function Invoke-GradleTaskReport {
            param(
                $Context,
                $Task,
                $ReportName,
                $Title,
                $ExtraArguments,
                $Environment,
                $LintFindingPolicy,
                $StaticAnalysisFindingPolicy
            )

            $script:composeRulesTaskCalls.Add((@($Task) -join " "))
            $reportPath = Join-Path $Context.ReportsDir $ReportName
            Set-Content -LiteralPath $reportPath -Encoding utf8 -Value "$Title fixture"
            return New-CheckResult -Name $Title -Report $reportPath -ExitCode 0 -State "CLEAN"
        }

        $results = @(Invoke-ComposeRulesCommand -Context $Context)
        return [pscustomobject]@{
            Calls = @($script:composeRulesTaskCalls)
            Results = @($results)
        }
    } $context

    Assert-Equal 1 $partialExecution.Calls.Count "Compose Rules ajoi työkalun, jonka sääntökirjastoa ei ole konfiguroitu."
    Assert-True ($partialExecution.Calls -contains ":app:detekt") "Compose Rules ei ajanut konfiguroitua Detekt-tarkastusta."
    Assert-Equal "NOT_APPLICABLE" $partialExecution.Results[0].State "Puuttuva ktlint-säännöstö ei saanut NOT_APPLICABLE-tilaa."
    Assert-Equal "CLEAN" $partialExecution.Results[1].State "Konfiguroitu Detekt-tarkastus ei säilynyt CLEAN-tilassa."
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force
    }
}

Write-Output "ComposeRules.Tests.ps1 OK"
