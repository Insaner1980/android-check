#Requires -Version 5.1

$ErrorActionPreference = "Stop"

$workspaceRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $workspaceRoot "tools\AndroidProjectChecks.psm1"
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("android-check-compose-stability-" + [guid]::NewGuid().ToString("N"))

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

function New-StabilityFixture {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)]
        [ValidateSet("clean", "missing-baseline", "stability-diff", "technical-error")]
        [string]$Mode,
        [ValidateSet("missing", "maintenance", "maintenance-debug")]
        [string]$ConfigMode = "missing"
    )

    $root = Join-Path $tempRoot $Name
    $appRoot = Join-Path $root "app"
    New-Item -ItemType Directory -Force -Path $appRoot | Out-Null
    Set-Content -LiteralPath (Join-Path $root "settings.gradle.kts") -Encoding utf8 -Value 'include(":app")'
    Set-Content -LiteralPath (Join-Path $root "build.gradle.kts") -Encoding utf8 -Value @'
plugins {
    id("com.github.skydoves.compose.stability.analyzer") apply false
}
'@
    Set-Content -LiteralPath (Join-Path $appRoot "build.gradle.kts") -Encoding utf8 -Value @'
plugins {
    id("com.android.application")
    id("com.github.skydoves.compose.stability.analyzer")
}
'@

    if ($ConfigMode -in @("maintenance", "maintenance-debug")) {
        New-Item -ItemType Directory -Force -Path (Join-Path $root "config") | Out-Null
        $stabilityTasks = if ($ConfigMode -eq "maintenance-debug") {
            '[{"path": ":app:debugStabilityCheck", "availability": "declared"}]'
        }
        else {
            '[
              {"path": ":app:stabilityCheckDebug", "availability": "derived"},
              {"path": ":app:stabilityCheckRelease", "availability": "derived"}
            ]'
        }
        $manifestText = @'
{
  "schemaVersion": 1,
  "projectId": "maintenance-stability-fixture",
  "modules": [
    {
      "id": "app",
      "gradlePath": ":app",
      "type": "android-application",
      "tasks": {
        "stability": __STABILITY_TASKS__
      }
    }
  ]
}
'@
        Set-Content `
            -LiteralPath (Join-Path $root "config\android-check.json") `
            -Encoding utf8 `
            -Value $manifestText.Replace("__STABILITY_TASKS__", $stabilityTasks)
    }

    $batchLines = switch ($Mode) {
        "clean" {
            @(
                "@echo off"
                "echo ^> Task :app:debugStabilityCheck"
                "echo Stability check passed."
                "echo BUILD SUCCESSFUL"
                "exit /b 0"
            )
        }
        "missing-baseline" {
            @(
                "@echo off"
                "echo ^> Task :app:debugStabilityCheck"
                "echo No stability baseline found for :app, skipping stability check"
                "echo BUILD SUCCESSFUL"
                "exit /b 0"
            )
        }
        "stability-diff" {
            @(
                "@echo off"
                "echo ^> Task :app:debugStabilityCheck FAILED"
                "echo Execution failed for task ':app:debugStabilityCheck'."
                "echo Stability check failed!"
                "echo + fixture.NewComposable ^(new composable^)"
                "echo BUILD FAILED"
                "exit /b 1"
            )
        }
        "technical-error" {
            @(
                "@echo off"
                "echo ^> Task :app:stabilityCheck FAILED"
                "echo Execution failed for task ':app:stabilityCheck'."
                "echo Dependency verification failed for configuration ':app:releaseRuntimeClasspath'"
                "echo BUILD FAILED"
                "exit /b 1"
            )
        }
    }
    Set-Content -LiteralPath (Join-Path $root "gradlew.bat") -Encoding ascii -Value $batchLines
    return $root
}

function Get-LatestStabilityResult {
    param([Parameter(Mandatory)][string]$Root)

    $latest = Get-Content -Raw -LiteralPath (Join-Path $Root "reports\latest.json") | ConvertFrom-Json
    $manifestPath = Join-Path (Join-Path (Join-Path $Root "reports\runs") $latest.runId) "manifest.json"
    $manifest = Get-Content -Raw -LiteralPath $manifestPath | ConvertFrom-Json
    return [pscustomobject]@{
        Latest = $latest
        Result = @($manifest.results)[0]
    }
}

Import-Module $modulePath -Force

try {
    $missingConfigRoot = New-StabilityFixture -Name "missing-config" -Mode "clean"
    $missingConfigPlan = Invoke-AndroidProjectCheck -Command "compose-stability" -Root $missingConfigRoot -PlanOnly 6>&1 | Out-String
    Assert-Equal 0 $global:AndroidProjectCheckLastExitCode "Compose-stability ei saa riippua muiden tarkistinten manifestista."
    Assert-True ($missingConfigPlan.Contains(":app:stabilityCheck")) "Manifestiton Compose-projekti ei saanut aggregate stabilityCheck -suunnitelmaa."

    $maintenanceRoot = New-StabilityFixture -Name "maintenance-config" -Mode "clean" -ConfigMode "maintenance"
    $maintenancePlan = Invoke-AndroidProjectCheck -Command "compose-stability" -Root $maintenanceRoot -PlanOnly 6>&1 | Out-String
    Assert-Equal 0 $global:AndroidProjectCheckLastExitCode "Maintenance-manifesti ei reitity compose-stability-ajoon."
    Assert-True ($maintenancePlan.Contains(":app:stabilityCheck")) "Maintenance-manifestin variantit eivät normalisoituneet aggregate stabilityCheck -tehtäväksi."
    Assert-True (-not $maintenancePlan.Contains("stabilityCheckDebug")) "Compose Stability Analyzerin task-nimiä ei saa kääntää väärään järjestykseen."

    $maintenanceDebugRoot = New-StabilityFixture -Name "maintenance-debug-config" -Mode "clean" -ConfigMode "maintenance-debug"
    $maintenanceDebugPlan = Invoke-AndroidProjectCheck -Command "compose-stability" -Root $maintenanceDebugRoot -PlanOnly 6>&1 | Out-String
    Assert-Equal 0 $global:AndroidProjectCheckLastExitCode "Kelvollinen maintenance-varianttitehtävä ei reitity compose-stability-ajoon."
    Assert-True ($maintenanceDebugPlan.Contains(":app:debugStabilityCheck")) "Kelvollinen debugStabilityCheck-tehtävä pitää säilyttää sellaisenaan."

    $cases = @(
        [pscustomobject]@{ Mode = "clean"; State = "CLEAN"; ExitCode = 0; ReasonCode = "CLEAN" },
        [pscustomobject]@{ Mode = "missing-baseline"; State = "FINDINGS"; ExitCode = 1; ReasonCode = "BASELINE_MISSING" },
        [pscustomobject]@{ Mode = "stability-diff"; State = "FINDINGS"; ExitCode = 1; ReasonCode = "STABILITY_CHANGES" },
        [pscustomobject]@{ Mode = "technical-error"; State = "ERROR"; ExitCode = 2; ReasonCode = "TOOL_ERROR" }
    )
    foreach ($case in $cases) {
        $root = New-StabilityFixture -Name $case.Mode -Mode $case.Mode
        Invoke-AndroidProjectCheck -Command "compose-stability" -Root $root 6>&1 | Out-Null
        $published = Get-LatestStabilityResult -Root $root
        Assert-Equal $case.State $published.Latest.state "Compose-stability julkaisi väärän tilan tapauksessa $($case.Mode)."
        Assert-Equal $case.ExitCode $published.Latest.exitCode "Compose-stability julkaisi väärän exit-koodin tapauksessa $($case.Mode)."
        Assert-Equal $case.ReasonCode $published.Result.reasonCode "Compose-stability julkaisi väärän reason-coden tapauksessa $($case.Mode)."
    }
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        $resolvedTempBase = (Resolve-Path -LiteralPath ([IO.Path]::GetTempPath())).Path
        $resolvedTempRoot = (Resolve-Path -LiteralPath $tempRoot).Path
        Assert-True ($resolvedTempRoot.StartsWith($resolvedTempBase, [StringComparison]::OrdinalIgnoreCase)) "Testihakemisto ei ole temp-juuren alla."
        Remove-Item -LiteralPath $resolvedTempRoot -Recurse -Force
    }
}

Write-Output "ComposeStability.Tests.ps1 OK"
