#Requires -Version 5.1

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$workspaceRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $workspaceRoot "tools\AndroidProjectChecks.psm1"
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("android-check-pmd-scope-" + [guid]::NewGuid().ToString("N"))

function Assert-True {
    param([bool]$Condition, [Parameter(Mandatory)][string]$Message)

    if (-not $Condition) {
        throw $Message
    }
}

Import-Module $modulePath -Force
$module = Get-Module AndroidProjectChecks

try {
    $appRoot = Join-Path $tempRoot "app"
    $mainSource = Join-Path $appRoot "src\main\java"
    $testSource = Join-Path $appRoot "src\test\java"
    $generatedSource = Join-Path $appRoot "build\generated\java"
    $reportsRoot = Join-Path $tempRoot "reports"
    New-Item -ItemType Directory -Force -Path $mainSource, $testSource, $generatedSource, $reportsRoot | Out-Null
    Set-Content -LiteralPath (Join-Path $mainSource "Example.kt") -Encoding utf8 -Value "class Example"
    Set-Content -LiteralPath (Join-Path $testSource "ExampleTest.kt") -Encoding utf8 -Value "class ExampleTest"
    Set-Content -LiteralPath (Join-Path $generatedSource "Generated.kt") -Encoding utf8 -Value "class Generated"

    $context = [pscustomobject]@{
        Root = $tempRoot
        ReportsDir = $reportsRoot
        RunId = "pmd-scope-fixture"
        Config = [pscustomobject]@{
            Name = "pmd-scope-fixture"
            Modules = @(
                [pscustomobject]@{
                    AbsolutePath = $appRoot
                    GradlePath = ":app"
                    Required = $true
                    Kind = "android-application"
                    SourceSets = @("main", "test")
                }
            )
        }
    }

    $plan = & $module { param($Context) Get-CheckPlan -Command "pmd-check" -Context $Context } $context
    $planText = $plan -join "`n"
    Assert-True ($planText -match [regex]::Escape("app/src/main/java")) "PMD-suunnitelma ei kerro main-lahdescopea."
    Assert-True ($planText -match [regex]::Escape("app/src/test/java")) "PMD-suunnitelma ei kerro test-lahdescopea."
    Assert-True ($planText -match "build/generated excluded") "PMD-suunnitelma ei kerro generoitujen build-lahteiden poissulusta."

    $result = & $module {
        param($Context)

        $script:ActiveContext = $Context
        function Resolve-PmdExecutable { param($Context) "pmd" }
        function Invoke-NativeReport {
            param($Executable, $Arguments, $WorkingDirectory, $ReportPath, $Title, $Context)
            Set-Content -LiteralPath $ReportPath -Encoding utf8 -Value "fixture duplication"
            return 4
        }

        Invoke-PmdCheckCommand -Context $Context
    } $context

    Assert-True (@($result.Scope) -contains "app/src/main/java") "PMD-tuloksen scope ei sisalla main-lahteita."
    Assert-True (@($result.Scope) -contains "app/src/test/java") "PMD-tuloksen scope ei sisalla testilahteita."
    Assert-True (@($result.Scope | Where-Object { $_ -match "build|generated" }).Count -eq 0) "PMD-tuloksen scope sisaltaa generoidun build-polun."
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force
    }
}

Write-Output "PmdScope.Tests.ps1 OK"
