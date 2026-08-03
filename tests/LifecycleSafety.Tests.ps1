#Requires -Version 5.1

$ErrorActionPreference = "Stop"
$env:ANDROID_CHECK_ALLOW_LEGACY_CONFIG = "1"

$workspaceRoot = Split-Path -Parent $PSScriptRoot
$androidModulePath = Join-Path $workspaceRoot "tools\AndroidProjectChecks.psm1"
$runtimeModulePath = Join-Path $workspaceRoot "tools\CheckRuntime.psm1"
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("android-check-lifecycle-" + [guid]::NewGuid().ToString("N"))

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) {
        throw $Message
    }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    if ($Expected -ne $Actual) {
        throw "$Message Expected '$Expected', got '$Actual'."
    }
}

Import-Module $runtimeModulePath -Force
Import-Module $androidModulePath -Force
$androidModule = Get-Module AndroidProjectChecks
$runtimeModule = Get-Module CheckRuntime -All | Select-Object -First 1

try {
    $lockedRoot = Join-Path $tempRoot "locked project"
    New-Item -ItemType Directory -Force -Path (Join-Path $lockedRoot "app") | Out-Null
    Set-Content -LiteralPath (Join-Path $lockedRoot "settings.gradle.kts") -Encoding utf8 -Value 'include(":app")'
    Set-Content -LiteralPath (Join-Path $lockedRoot "app\build.gradle.kts") -Encoding utf8 -Value 'plugins { id("com.android.application") }'
    Set-Content -LiteralPath (Join-Path $lockedRoot "gradlew.bat") -Encoding ascii -Value '@exit /b 0'
    $ownedRun = & $runtimeModule {
        param($ReportsRoot)
        Enter-CheckRun -ReportsRoot $ReportsRoot -ProjectId fixture -Command build-check
    } (Join-Path $lockedRoot "reports")
    try {
        $escaped = $false
        try {
            $lockOutput = Invoke-AndroidProjectCheck -Command "build-check" -Root $lockedRoot 6>&1 | Out-String
        }
        catch {
            $escaped = $true
            $lockOutput = $_.Exception.Message
        }
        Assert-True (-not $escaped) "RUN_LOCKED ei saa karata tarkistimen elinkaaren ulkopuolelle."
        Assert-Equal 2 $global:AndroidProjectCheckLastExitCode "RUN_LOCKED pitää normalisoida ERROR/2-tilaan."
        Assert-True ($lockOutput -match "RUN_LOCKED") "RUN_LOCKED-syy ei näy käyttäjälle."
        $activeContextCleared = & $androidModule { $null -eq $script:ActiveContext }
        Assert-True $activeContextCleared "RUN_LOCKED jätti aktiivisen kontekstin moduulitilaan."
    }
    finally {
        & $runtimeModule {
            param($Run)
            Exit-CheckRun -Run $Run
        } $ownedRun
    }

    $nativeRoot = Join-Path $tempRoot "native fixture"
    New-Item -ItemType Directory -Force -Path (Join-Path $nativeRoot ".github\workflows") | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $nativeRoot "reports") | Out-Null
    Set-Content -LiteralPath (Join-Path $nativeRoot ".github\workflows\codeql.yml") -Encoding utf8 -Value "name: CodeQL"
    $context = [pscustomobject]@{
        Root = $nativeRoot
        ReportsDir = Join-Path $nativeRoot "reports"
        RunId = "native-fixture"
        Config = [pscustomobject]@{
            Name = "native-fixture"
            DependencyInsightTask = ":app:dependencyInsight"
        }
    }

    $sentryResult = & $androidModule {
        param($Context)

        function Get-GradleExecutable {
            return "gradle-fixture.cmd"
        }
        function Invoke-ManagedProcess {
            param($Executable, $Arguments, $WorkingDirectory, $Environment, $TimeoutSeconds, $StandardInput)
            $script:SentryManagedInvocation = [pscustomobject]@{
                Executable = $Executable
                Arguments = @($Arguments)
                TimeoutSeconds = $TimeoutSeconds
            }
            return [pscustomobject]@{
                ExitCode = 0
                TimedOut = $false
                StandardOutput = "io.sentry:sentry-android-core:fixture"
                StandardError = ""
            }
        }

        $script:SentryManagedInvocation = $null
        $result = Invoke-SentryClasspathCheck -Context $Context -Configuration "debugRuntimeClasspath" -ReportPath (Join-Path $Context.ReportsDir "sentry-fixture.txt")
        [pscustomobject]@{
            Result = $result
            Invocation = $script:SentryManagedInvocation
        }
    } $context
    Assert-Equal 0 $sentryResult.Result.ExitCode "Sentry classpath -tarkistus ei käyttänyt hallittua prosessitulosta."
    Assert-True $sentryResult.Result.ContainsSentry "Sentry classpath -tarkistus ei jäsentänyt hallitun prosessin stdoutia."
    Assert-True ($null -ne $sentryResult.Invocation) "Sentry classpath -tarkistus ohitti Invoke-ManagedProcess-polun."
    Assert-True ($sentryResult.Invocation.TimeoutSeconds -gt 0) "Sentry classpath -tarkistuksella ei ole aikakatkaisua."

    $codeQlResult = & $androidModule {
        param($Context)

        $script:CodeQlManagedCalls = 0
        function Resolve-LockedToolExecutable {
            param($Id)
            return "$Id-fixture.exe"
        }
        function Invoke-ManagedProcess {
            param($Executable, $Arguments, $WorkingDirectory, $Environment, $TimeoutSeconds, $StandardInput)
            $script:CodeQlManagedCalls++
            $stdout = if ($Arguments[0] -eq "rev-parse") {
                "0123456789012345678901234567890123456789"
            }
            elseif ($Arguments[0] -eq "status") {
                ""
            }
            elseif ($Arguments[0] -eq "repo") {
                '{"nameWithOwner":"owner/repo","defaultBranchRef":{"name":"main"}}'
            }
            elseif ($Arguments[0] -eq "api" -and $Arguments -contains "--jq") {
                "0123456789012345678901234567890123456789"
            }
            elseif ($Arguments[0] -eq "api") {
                '[[]]'
            }
            else {
                '[{"status":"completed","conclusion":"success","displayTitle":"CodeQL","workflowName":"CodeQL","headBranch":"main","headSha":"0123456789012345678901234567890123456789","event":"push","databaseId":1,"createdAt":"2026-07-28T00:00:00Z","url":"https://example.invalid/run"}]'
            }
            return [pscustomobject]@{
                ExitCode = 0
                TimedOut = $false
                StandardOutput = $stdout
                StandardError = ""
            }
        }

        $result = Invoke-CodeQlCheckCommand -Context $Context
        [pscustomobject]@{
            Result = $result
            ManagedCalls = $script:CodeQlManagedCalls
        }
    } $context
    Assert-Equal "CLEAN" $codeQlResult.Result.State "CodeQL ei hyväksynyt hallitun prosessipolun validia mock-vastausta."
    Assert-Equal 6 $codeQlResult.ManagedCalls "CodeQL:n Git- ja GitHub CLI -kutsut eivät kulkeneet hallitun prosessipolun kautta."
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        $resolvedTempBase = (Resolve-Path -LiteralPath ([IO.Path]::GetTempPath())).Path
        $resolvedFixture = (Resolve-Path -LiteralPath $tempRoot).Path
        Assert-True ($resolvedFixture.StartsWith($resolvedTempBase, [StringComparison]::OrdinalIgnoreCase)) "Väliaikainen lifecycle-testihakemisto ei ole temp-hakemiston alla."
        Remove-Item -LiteralPath $resolvedFixture -Recurse -Force
    }
}

Write-Output "LifecycleSafety.Tests.ps1 OK"
