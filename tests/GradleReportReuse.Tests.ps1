#Requires -Version 5.1

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$workspaceRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $workspaceRoot "tools\AndroidProjectChecks.psm1"
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("android-check-gradle-report-reuse-" + [guid]::NewGuid().ToString("N"))

function Assert-True {
    param(
        [Parameter(Mandatory)][bool]$Condition,
        [Parameter(Mandatory)][string]$Message
    )

    if (-not $Condition) {
        throw $Message
    }
}

Assert-True (Test-Path -LiteralPath $modulePath -PathType Leaf) "AndroidProjectChecks.psm1 puuttuu."
Import-Module $modulePath -Force
$module = Get-Module AndroidProjectChecks

try {
    $reportsDirectory = Join-Path $tempRoot "reports"
    $appDirectory = Join-Path $tempRoot "app"
    New-Item -ItemType Directory -Force -Path $reportsDirectory | Out-Null
    New-Item -ItemType Directory -Force -Path $appDirectory | Out-Null
    Set-Content -LiteralPath (Join-Path $tempRoot "gradlew.bat") -Encoding ascii -Value "@exit /b 0"
    $context = [pscustomobject]@{
        Root = $tempRoot
        ReportsDir = $reportsDirectory
        RunId = "fixture-run"
        Config = [pscustomobject]@{
            Name = "fixture"
            Modules = @(
                [pscustomobject]@{
                    Kind = "android-application"
                    AbsolutePath = $appDirectory
                }
            )
            DetektBaselineExceptions = @()
            KtlintReportFormat = "detekt-checkstyle"
        }
    }

    $execution = & $module {
        param($Context)

        $script:gradleFixtureCallCount = 0
        $script:gradleFixtureArguments = @()
        function Invoke-ManagedProcess {
            param($Executable, $Arguments, $WorkingDirectory, $Environment, $TimeoutSeconds, $StandardInput)

            $script:gradleFixtureCallCount++
            $script:gradleFixtureArguments = @($Arguments)
            $ktlintReportDirectory = Join-Path $WorkingDirectory "app\build\reports\ktlint"
            $detektReportDirectory = Join-Path $WorkingDirectory "app\build\reports\detekt"
            New-Item -ItemType Directory -Force -Path $ktlintReportDirectory, $detektReportDirectory | Out-Null
            Set-Content `
                -LiteralPath (Join-Path $ktlintReportDirectory "ktlintCheck.xml") `
                -Encoding utf8 `
                -Value ('<?xml version="1.0" encoding="UTF-8"?><checkstyle version="4.3"><file name="' + $WorkingDirectory + '\app\src\main\Example.kt"><error line="3" column="1" severity="warning" message="Imports must be ordered" source="detekt.ktlint.ImportOrdering" /></file></checkstyle>')
            Set-Content `
                -LiteralPath (Join-Path $detektReportDirectory "detekt.xml") `
                -Encoding utf8 `
                -Value '<?xml version="1.0" encoding="UTF-8"?><checkstyle version="4.3"></checkstyle>'
            return [pscustomobject]@{
                ExitCode = 1
                TimedOut = $false
                StandardOutput = "fixture Gradle verification finding"
                StandardError = ""
            }
        }

        $results = @(
            Invoke-SharedGradleTaskReports `
                -Context $Context `
                -Task @(":app:ktlintCheck", ":app:detekt", ":app:detekt") `
                -Views @(
                    [pscustomobject]@{ ReportName = "ktlint.txt"; Title = "ktlint"; Kind = "Ktlint"; Tasks = @(':app:ktlintCheck') }
                    [pscustomobject]@{ ReportName = "detekt.txt"; Title = "detekt"; Kind = "Detekt"; Tasks = @(':app:detekt') }
                ) `
                -SnapshotReportName "code-quality-gradle.txt" `
                -SnapshotTitle "ktlint + detekt"
        )

        return [pscustomobject]@{
            CallCount = $script:gradleFixtureCallCount
            Arguments = @($script:gradleFixtureArguments)
            Results = @($results)
        }
    } $context

    Assert-True ($execution.CallCount -eq 1) "Jaettu ktlint+detekt-raportti käynnisti Gradlen useammin kuin kerran."
    Assert-True (@($execution.Results).Count -eq 2) "Jaettu Gradle-ajo ei tuottanut kahta semanttista raporttinäkymää."
    Assert-True (@($execution.Results | Where-Object { $_.Name -eq "ktlint" -and $_.State -eq "FINDINGS" -and $_.FindingCount -eq 1 }).Count -eq 1) "KtLint-löydöstä ei johdettu KtLintin omasta raportista."
    Assert-True (@($execution.Results | Where-Object { $_.Name -eq "detekt" -and $_.State -eq "CLEAN" -and $_.FindingCount -eq 0 }).Count -eq 1) "Detektin puhdas koneraportti ei säilynyt erillisenä tuloksena."
    Assert-True (@($execution.Arguments | Where-Object { $_ -eq ":app:ktlintCheck" }).Count -eq 1) "ktlintCheck-tehtävä ei esiintynyt täsmälleen kerran Gradle-komennossa."
    Assert-True (@($execution.Arguments | Where-Object { $_ -eq ":app:detekt" }).Count -eq 1) "detekt-tehtävän duplikaattia ei poistettu Gradle-komennosta."
    Assert-True (@($execution.Arguments | Where-Object { $_ -eq "--continue" }).Count -eq 1) "Jaettu Gradle-ajo ei jatka riippumattomia tarkistuksia löydöksen jälkeen."

    $context.Config = [pscustomobject]@{
        Name = "fixture"
        KtlintTasks = @(":app:ktlintCheck")
        DetektTasks = @(":app:detekt")
        LintTasks = @(":app:lintDebug")
        FullLintTasks = @(":app:lintDebug", ":app:lintRelease")
    }
    $lintPlan = & $module {
        param($Context)
        Get-CheckPlan -Command "lint-check" -Context $Context
    } $context
    Assert-True (($lintPlan -join "`n") -match [regex]::Escape("reports/input-state.txt")) "lint-check-suunnitelma ei kerro syotesormenjalkiraportista."

    $lintExecution = & $module {
        param($Context)

        $script:lintFixtureCallCount = 0
        $script:lintFixtureArguments = @()
        $script:lintFixtureExtraArguments = @()
        $script:lintFixtureAndroidLintTasks = @()
        function Invoke-SharedGradleTaskReports {
            param($Context, $Task, $Views, $SnapshotReportName, $SnapshotTitle, $ExtraArguments, $Environment)
            $script:lintFixtureCallCount++
            $script:lintFixtureArguments = @($Task)
            $script:lintFixtureExtraArguments = @($ExtraArguments)
            return @(
                [pscustomobject]@{ State = "CLEAN"; Name = "ktlint" }
                [pscustomobject]@{ State = "CLEAN"; Name = "detekt" }
            )
        }
        function Invoke-GradleTaskReport {
            param($Context, $Task, $ReportName, $Title, $ExtraArguments, $Environment, $LintFindingPolicy, $StaticAnalysisFindingPolicy)
            if ($Title -eq "android lint") {
                $script:lintFixtureAndroidLintTasks = @($Task)
            }
            return [pscustomobject]@{ State = "CLEAN"; Name = $Title }
        }

        $results = @(Invoke-LintCheckCommand -Context $Context -Full -Fresh)
        $freshExtraArguments = @($script:lintFixtureExtraArguments)
        $freshAndroidLintTasks = @($script:lintFixtureAndroidLintTasks)

        $script:lintFixtureCallCount = 0
        $script:lintFixtureArguments = @()
        $script:lintFixtureExtraArguments = @()
        $script:lintFixtureAndroidLintTasks = @()
        $normalResults = @(Invoke-LintCheckCommand -Context $Context)
        return [pscustomobject]@{
            CallCount = $script:lintFixtureCallCount
            Arguments = @($script:lintFixtureArguments)
            ExtraArguments = $freshExtraArguments
            AndroidLintTasks = $freshAndroidLintTasks
            NormalExtraArguments = @($script:lintFixtureExtraArguments)
            Results = @($results) + @($normalResults)
        }
    } $context
    Assert-True ($lintExecution.CallCount -eq 1) "lint-check käynnisti ktlint+detekt-Gradlen useammin kuin kerran."
    Assert-True (@($lintExecution.Arguments | Where-Object { $_ -eq ":app:ktlintCheck" }).Count -eq 1) "lint-check ei välittänyt ktlintCheck-tehtävää erillisenä argumenttina."
    Assert-True (@($lintExecution.Arguments | Where-Object { $_ -eq ":app:detekt" }).Count -eq 1) "lint-check ei välittänyt detekt-tehtävää erillisenä argumenttina."
    Assert-True (@($lintExecution.Arguments | Where-Object { $_ -eq ":app:ktlintCheck:app:detekt" }).Count -eq 0) "lint-check yhdisti tehtävänimet virheelliseksi merkkijonoksi."
    Assert-True (@($lintExecution.ExtraArguments | Where-Object { $_ -eq "--rerun-tasks" }).Count -eq 1) "lint-check -Fresh ei pakota tehtävien uudelleenajoa."
    Assert-True (@($lintExecution.ExtraArguments | Where-Object { $_ -eq "--no-build-cache" }).Count -eq 1) "lint-check -Fresh ei poista build cachen käyttöä."
    Assert-True ((@($lintExecution.AndroidLintTasks) -join ',') -eq ':app:lintDebug,:app:lintRelease') "lint-check -Full ei käytä fullLintTasks-tehtäviä."
    Assert-True (@($lintExecution.NormalExtraArguments).Count -eq 0) "Tavallinen lint-check välitti tyhjän lisäargumentin Gradlelle."

    $snapshotPath = Join-Path $reportsDirectory "code-quality-gradle.txt"
    $ktlintPath = Join-Path $reportsDirectory "ktlint.txt"
    $detektPath = Join-Path $reportsDirectory "detekt.txt"
    foreach ($path in @($snapshotPath, $ktlintPath, $detektPath)) {
        Assert-True (Test-Path -LiteralPath $path -PathType Leaf) "Jaetun Gradle-ajon raportti puuttuu: $path"
    }
    Assert-True ((Get-Content -Raw -LiteralPath $ktlintPath) -match 'Parsed findings: 1') "KtLintin erillinen löydösyhteenveto puuttuu."
    Assert-True ((Get-Content -Raw -LiteralPath $detektPath) -match 'Parsed findings: 0') "Detektin erillinen löydösyhteenveto puuttuu."
    Assert-True ((Get-FileHash -LiteralPath $ktlintPath -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $detektPath -Algorithm SHA256).Hash) "KtLint ja Detekt julkaistiin yhä identtisinä raportteina."

    $sourceDirectory = Join-Path $appDirectory "src\main"
    $sourcePath = Join-Path $sourceDirectory "Example.kt"
    New-Item -ItemType Directory -Force -Path $sourceDirectory | Out-Null
    Set-Content -LiteralPath $sourcePath -Encoding utf8 -Value "class Example"
    $sourceStateBefore = & $module { param($Context) Get-LintCheckSourceState -Context $Context } $context
    $stableComparison = & $module { param($Before) Test-LintCheckSourceStateStable -Before $Before -After $Before } $sourceStateBefore
    Assert-True $stableComparison "Muuttumattoman lint-lähdetilan pitää säilyä vakaana."
    $stableStateResult = & $module {
        param($Context, $State)
        Add-LintCheckSourceStateResult -Context $Context -Before $State -After $State
    } $context $sourceStateBefore
    Assert-True ($stableStateResult.State -eq 'CLEAN' -and $stableStateResult.ReasonCode -eq 'INPUTS_STABLE') "Vakaa lähdetila ei näy erillisenä CLEAN-tuloksena."

    Set-Content -LiteralPath $sourcePath -Encoding utf8 -Value "class ChangedExample"
    $sourceStateAfter = & $module { param($Context) Get-LintCheckSourceState -Context $Context } $context
    $changedStateResult = & $module {
        param($Context, $Before, $After)
        Add-LintCheckSourceStateResult -Context $Context -Before $Before -After $After
    } $context $sourceStateBefore $sourceStateAfter
    Assert-True (-not (& $module { param($Before, $After) Test-LintCheckSourceStateStable -Before $Before -After $After } $sourceStateBefore $sourceStateAfter)) "Muuttunutta lint-lähdetilaa ei havaittu."
    Assert-True ($changedStateResult.State -eq 'ERROR' -and $changedStateResult.ReasonCode -eq 'INPUTS_CHANGED') "Ajonaikainen lähdemuutos ei sulkeutunut INPUTS_CHANGED-virheeseen."
    Assert-True (Test-Path -LiteralPath (Join-Path $reportsDirectory 'input-state.txt') -PathType Leaf) "Lähdetilan muutosraportti puuttuu."
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force
    }
}

Write-Output "GradleReportReuse.Tests.ps1 OK"
