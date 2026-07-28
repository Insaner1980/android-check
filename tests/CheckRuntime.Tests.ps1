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

$modulePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\CheckRuntime.psm1'
Import-Module $modulePath -Force -ErrorAction Stop

foreach ($case in @(
    @('CLEAN', 0),
    @('FINDINGS', 1),
    @('ERROR', 2),
    @('NOT_APPLICABLE', 3),
    @('UNKNOWN', 4)
)) {
    $result = New-SemanticCheckResult -Name test -State $case[0] -ReasonCode TEST
    Assert-Equal $case[1] $result.ExitCode "State $($case[0]) exit code is incorrect."
}

$aggregate = Get-AggregateCheckState -Results @(
    (New-SemanticCheckResult -Name clean -State CLEAN -ReasonCode CLEAN),
    (New-SemanticCheckResult -Name finding -State FINDINGS -ReasonCode FINDINGS_PRESENT),
    (New-SemanticCheckResult -Name error -State ERROR -ReasonCode TOOL_MISSING)
)
Assert-Equal 'ERROR' $aggregate 'Aggregate precedence is incorrect.'

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) "check-runtime-$([guid]::NewGuid().ToString('N'))"
try {
    $reportsRoot = Join-Path $tempRoot 'reports'
    $run = Enter-CheckRun -ReportsRoot $reportsRoot -ProjectId fixture -Command lint-check
    $normalizedReportsRoot = [IO.Path]::GetFullPath($reportsRoot).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    $normalizedLockPath = [IO.Path]::GetFullPath($run.LockPath)
    $lockIsOutsideReports = -not $normalizedLockPath.StartsWith($normalizedReportsRoot, [StringComparison]::OrdinalIgnoreCase)
    Set-Content -LiteralPath (Join-Path $run.StagingRoot 'lint.txt') -Encoding utf8 -Value 'fixture'
    $result = New-SemanticCheckResult -Name lint -State CLEAN -ReasonCode CLEAN -Report (Join-Path $run.StagingRoot 'lint.txt') -RunId $run.RunId
    Complete-CheckRun -Run $run -Results @($result)
    Exit-CheckRun -Run $run

    Assert-True $lockIsOutsideReports 'Run lock must not be created inside the generated reports tree.'
    Assert-True (Test-Path -LiteralPath (Join-Path $run.FinalRoot 'manifest.json')) 'Run manifest was not published.'
    Assert-True (Test-Path -LiteralPath (Join-Path $reportsRoot 'lint.txt')) 'Compatibility report was not published.'
    $latest = Get-Content -Raw -LiteralPath (Join-Path $reportsRoot 'latest.json') | ConvertFrom-Json
    Assert-Equal $run.RunId $latest.runId 'Latest pointer refers to the wrong run.'
    Assert-Equal 'CLEAN' $latest.state 'Latest pointer state is incorrect.'

    $lockedRun = Enter-CheckRun -ReportsRoot (Join-Path $tempRoot 'locked-reports') -ProjectId fixture -Command test
    try {
        $lockFailed = $false
        try {
            Enter-CheckRun -ReportsRoot (Join-Path $tempRoot 'locked-reports') -ProjectId fixture -Command test | Out-Null
        }
        catch {
            $lockFailed = $_.Exception.Message -match 'RUN_LOCKED'
        }
        Assert-True $lockFailed 'Concurrent run lock did not fail closed.'
    }
    finally {
        Exit-CheckRun -Run $lockedRun
    }

    $process = Invoke-ManagedProcess -Executable "$env:SystemRoot\System32\cmd.exe" -Arguments @('/d', '/c', 'echo managed') -WorkingDirectory $tempRoot -TimeoutSeconds 5
    Assert-Equal 0 $process.ExitCode 'Managed process failed.'
    Assert-True ($process.StandardOutput -match 'managed') 'Managed process output is missing.'

    $timeout = Invoke-ManagedProcess -Executable "$env:SystemRoot\System32\ping.exe" -Arguments @('127.0.0.1', '-n', '20') -WorkingDirectory $tempRoot -TimeoutSeconds 1
    Assert-True $timeout.TimedOut 'Managed process timeout did not trigger.'
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        foreach ($attempt in 1..10) {
            try {
                Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction Stop
                break
            }
            catch {
                if ($attempt -eq 10) {
                    throw
                }
                Start-Sleep -Milliseconds 100
            }
        }
    }
}

Write-Output 'CheckRuntime.Tests.ps1 OK'
