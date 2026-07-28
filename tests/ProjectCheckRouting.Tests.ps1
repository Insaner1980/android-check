#Requires -Version 5.1

$ErrorActionPreference = 'Stop'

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

$modulePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\ProjectCheckRouting.psm1'
Import-Module $modulePath -Force -ErrorAction Stop

$tempBase = [IO.Path]::GetTempPath()
$fixtureRoot = Join-Path $tempBase "project-routing-$([guid]::NewGuid().ToString('N'))"
try {
    $androidRoot = Join-Path $fixtureRoot 'renamed-android-worktree'
    New-Item -ItemType Directory -Force -Path (Join-Path $androidRoot 'mobile\src') | Out-Null
    Set-Content -LiteralPath (Join-Path $androidRoot 'settings.gradle.kts') -Encoding utf8 -Value 'include(":mobile")'
    Set-Content -LiteralPath (Join-Path $androidRoot 'gradlew.bat') -Encoding ascii -Value '@exit /b 0'
    Set-Content -LiteralPath (Join-Path $androidRoot 'mobile\build.gradle.kts') -Encoding utf8 -Value 'plugins { id("com.android.application") }'

    $androidRoute = Resolve-ProjectCheckRoute -Root (Join-Path $androidRoot 'mobile\src') -Command lc -AndroidCheckRoot 'C:\Dev\Android-check'
    Assert-Equal 0 $androidRoute.ExitCode 'Android route must resolve.'
    Assert-Equal 'Android' $androidRoute.ProjectType 'Android route must not fall back to Windows.'
    Assert-Equal 'lint-check' $androidRoute.BackendCommand 'Android alias mapping is incorrect.'
    Assert-Equal $androidRoot $androidRoute.Root 'Android root resolution is incorrect.'

    $windowsRoot = Join-Path $fixtureRoot 'windows-project'
    New-Item -ItemType Directory -Force -Path (Join-Path $windowsRoot 'src') | Out-Null
    Set-Content -LiteralPath (Join-Path $windowsRoot 'Example.sln') -Encoding utf8 -Value ''

    $windowsRoute = Resolve-ProjectCheckRoute -Root (Join-Path $windowsRoot 'src') -Command bc -WindowsCheckRoot 'C:\Dev\Windows-check'
    Assert-Equal 0 $windowsRoute.ExitCode 'Windows route must resolve.'
    Assert-Equal 'Windows' $windowsRoute.ProjectType 'Windows route type is incorrect.'
    Assert-Equal 'build' $windowsRoute.BackendCommand 'Windows alias mapping is incorrect.'

    $unknownRoot = Join-Path $fixtureRoot 'unknown'
    New-Item -ItemType Directory -Force -Path $unknownRoot | Out-Null
    $unknownRoute = Resolve-ProjectCheckRoute -Root $unknownRoot -Command lc
    Assert-Equal 2 $unknownRoute.ExitCode 'Unknown project must fail closed.'
    Assert-True ($unknownRoute.Reason -match 'PROJECT_TYPE_UNKNOWN') 'Unknown route reason is missing.'

    $notApplicable = Resolve-ProjectCheckRoute -Root $androidRoot -Command rst -AndroidCheckRoot 'C:\Dev\Android-check'
    Assert-Equal 2 $notApplicable.ExitCode 'Missing project-local command must fail closed.'
    Assert-True ($notApplicable.Reason -match 'COMMAND_NOT_APPLICABLE') 'Missing project-local command reason is incorrect.'
}
finally {
    if (Test-Path -LiteralPath $fixtureRoot) {
        Remove-Item -LiteralPath $fixtureRoot -Recurse -Force
    }
}

Write-Output 'ProjectCheckRouting.Tests.ps1 OK'
