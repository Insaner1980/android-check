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
$runtimeModule = Get-Module CheckRuntime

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

$previousIncludeLocalPaths = $env:ANDROID_CHECK_INCLUDE_LOCAL_PATHS
try {
    $env:ANDROID_CHECK_INCLUDE_LOCAL_PATHS = 'true'
    $localPathFixture = 'C:\Users\fixture\project'
    $debugText = ConvertTo-PublicReportText -Text "root=$localPathFixture" -ProjectRoot $localPathFixture
    Assert-Equal "root=$localPathFixture" $debugText 'Explicit local-debug opt-in did not preserve local paths.'
}
finally {
    $env:ANDROID_CHECK_INCLUDE_LOCAL_PATHS = $previousIncludeLocalPaths
}

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) "check-runtime-$([guid]::NewGuid().ToString('N'))"
try {
    $reportsRoot = Join-Path $tempRoot 'reports'
    $run = Enter-CheckRun -ReportsRoot $reportsRoot -ProjectId fixture -Command lint-check
    $run | Add-Member -NotePropertyName SourceState -NotePropertyValue ([ordered]@{
        stable = $true
        before = [ordered]@{
            gitHead = 'fixture-head'
            inputFileCount = 3
            inputSha256 = 'fixture-input-hash'
        }
        after = [ordered]@{
            gitHead = 'fixture-head'
            inputFileCount = 3
            inputSha256 = 'fixture-input-hash'
        }
    })
    $normalizedReportsRoot = [IO.Path]::GetFullPath($reportsRoot).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    $normalizedLockPath = [IO.Path]::GetFullPath($run.LockPath)
    $lockIsOutsideReports = -not $normalizedLockPath.StartsWith($normalizedReportsRoot, [StringComparison]::OrdinalIgnoreCase)
    $externalToolPath = 'C:\Users\fixture\AppData\Local\tool.exe'
    Set-Content -LiteralPath (Join-Path $run.StagingRoot 'lint.txt') -Encoding utf8 -Value @(
        "project=$tempRoot",
        "tool=$externalToolPath"
    )
    $result = New-SemanticCheckResult `
        -Name lint `
        -State CLEAN `
        -ReasonCode CLEAN `
        -Report (Join-Path $run.StagingRoot 'lint.txt') `
        -RunId $run.RunId `
        -Tool android-lint `
        -ToolVersion fixture-1 `
        -Command ':app:lintDebug' `
        -Scope @('app') `
        -FindingCount 0 `
        -SuppressionCount 25 `
        -DiagnosticCount 1 `
        -Detail 'debug variant; baseline entries 25; diagnostics 1'
    $publishedResults = @(Complete-CheckRun -Run $run -Results @($result) -PassThru)
    Exit-CheckRun -Run $run

    Assert-True $lockIsOutsideReports 'Run lock must not be created inside the generated reports tree.'
    Assert-Equal 1 $publishedResults.Count 'Run publication did not return the published result.'
    Assert-Equal (Join-Path $run.FinalRoot 'lint.txt') $publishedResults[0].Report 'Published result still points to staging.'
    Assert-True (Test-Path -LiteralPath (Join-Path $run.FinalRoot 'manifest.json')) 'Run manifest was not published.'
    Assert-True (Test-Path -LiteralPath (Join-Path $reportsRoot 'lint.txt')) 'Compatibility report was not published.'
    $publishedReport = Get-Content -Raw -LiteralPath (Join-Path $reportsRoot 'lint.txt')
    Assert-True (-not $publishedReport.Contains($tempRoot)) 'Published report leaked the local absolute project root.'
    Assert-True (-not $publishedReport.Contains($externalToolPath)) 'Published report leaked an external local tool path.'
    Assert-True ($publishedReport.Contains('project=.')) 'Published report did not preserve a relative project path.'
    Assert-True ($publishedReport.Contains('tool=<local-path>')) 'Published report did not redact an external local tool path.'
    $manifest = Get-Content -Raw -LiteralPath (Join-Path $run.FinalRoot 'manifest.json') | ConvertFrom-Json
    Assert-Equal 'android-lint' $manifest.results[0].tool 'Run manifest lost the tool identity.'
    Assert-Equal 'fixture-1' $manifest.results[0].toolVersion 'Run manifest lost the tool version.'
    Assert-Equal ':app:lintDebug' $manifest.results[0].command 'Run manifest lost the executed command.'
    Assert-Equal 'app' $manifest.results[0].scope[0] 'Run manifest lost the declared scope.'
    Assert-Equal 0 $manifest.results[0].findingCount 'Run manifest lost the finding count.'
    Assert-Equal 25 $manifest.results[0].suppressionCount 'Run manifest lost the suppression count.'
    Assert-Equal 1 $manifest.results[0].diagnosticCount 'Run manifest lost the diagnostic count.'
    Assert-Equal 'debug variant; baseline entries 25; diagnostics 1' $manifest.results[0].detail 'Run manifest lost the result detail.'
    Assert-True ([bool]$manifest.sourceState.stable) 'Run manifest lost the stable source-state result.'
    Assert-Equal 'fixture-input-hash' $manifest.sourceState.before.inputSha256 'Run manifest lost the source-state fingerprint.'
    $lintArtifact = @($manifest.artifacts | Where-Object { $_.name -eq 'lint.txt' }) | Select-Object -First 1
    Assert-True ($null -ne $lintArtifact) 'Run manifest has no lint.txt artifact hash.'
    Assert-Equal (Get-FileHash -LiteralPath (Join-Path $run.FinalRoot 'lint.txt') -Algorithm SHA256).Hash $lintArtifact.sha256 'Run manifest artifact hash does not match the published generation.'
    $latest = Get-Content -Raw -LiteralPath (Join-Path $reportsRoot 'latest.json') | ConvertFrom-Json
    Assert-Equal $run.RunId $latest.runId 'Latest pointer refers to the wrong run.'
    Assert-Equal 'CLEAN' $latest.state 'Latest pointer state is incorrect.'

    $manifestNameReportsRoot = Join-Path $tempRoot 'manifest-name-reports'
    $manifestNameOldRun = Enter-CheckRun -ReportsRoot $manifestNameReportsRoot -ProjectId fixture -Command lint-check
    Set-Content -LiteralPath (Join-Path $manifestNameOldRun.StagingRoot 'lint.txt') -Encoding utf8 -Value 'old manifest-name generation'
    $manifestNameOldResult = New-SemanticCheckResult -Name lint -State CLEAN -ReasonCode CLEAN -Report (Join-Path $manifestNameOldRun.StagingRoot 'lint.txt') -Tool lint -ToolVersion fixture -Command lint -Scope @('.')
    Complete-CheckRun -Run $manifestNameOldRun -Results @($manifestNameOldResult)
    Exit-CheckRun -Run $manifestNameOldRun
    $outsideSentinel = Join-Path $tempRoot 'outside-sentinel.txt'
    Set-Content -LiteralPath $outsideSentinel -Encoding utf8 -Value 'must survive'
    $manifestNameOldManifestPath = Join-Path $manifestNameOldRun.FinalRoot 'manifest.json'
    $manifestNameOldManifest = Get-Content -Raw -LiteralPath $manifestNameOldManifestPath | ConvertFrom-Json
    $manifestNameOldManifest.artifacts = @(
        $manifestNameOldManifest.artifacts
        [pscustomobject]@{
            name = '..\outside-sentinel.txt'
            sha256 = ('0' * 64)
            sizeBytes = 12
        }
    )
    Set-Content -LiteralPath $manifestNameOldManifestPath -Encoding utf8 -Value ($manifestNameOldManifest | ConvertTo-Json -Depth 8)
    $manifestNameNewRun = Enter-CheckRun -ReportsRoot $manifestNameReportsRoot -ProjectId fixture -Command lint-check
    Set-Content -LiteralPath (Join-Path $manifestNameNewRun.StagingRoot 'lint.txt') -Encoding utf8 -Value 'new manifest-name generation'
    $manifestNameNewResult = New-SemanticCheckResult -Name lint -State CLEAN -ReasonCode CLEAN -Report (Join-Path $manifestNameNewRun.StagingRoot 'lint.txt') -Tool lint -ToolVersion fixture -Command lint -Scope @('.')
    Complete-CheckRun -Run $manifestNameNewRun -Results @($manifestNameNewResult)
    Exit-CheckRun -Run $manifestNameNewRun
    Assert-True (Test-Path -LiteralPath $outsideSentinel -PathType Leaf) 'A previous manifest artifact name escaped reports root.'

    $retireReportsRoot = Join-Path $tempRoot 'retire-reports'
    New-Item -ItemType Directory -Force -Path $retireReportsRoot | Out-Null
    Set-Content -LiteralPath (Join-Path $retireReportsRoot 'osv.json') -Encoding utf8 -Value '{"results":[{"stale":true}]}'
    $retireRun = Enter-CheckRun -ReportsRoot $retireReportsRoot -ProjectId fixture -Command osv-scan
    Set-Content -LiteralPath (Join-Path $retireRun.StagingRoot 'osv.txt') -Encoding utf8 -Value 'ERROR: current JSON missing'
    $retireResult = New-SemanticCheckResult -Name osv -State ERROR -ReasonCode REPORT_MISSING -Report (Join-Path $retireRun.StagingRoot 'osv.txt') -Tool osv-scanner -ToolVersion fixture -Command scan -Scope @('.')
    Complete-CheckRun -Run $retireRun -Results @($retireResult)
    Exit-CheckRun -Run $retireRun
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $retireReportsRoot 'osv.json'))) 'Current run omitted osv.json but stale compatibility JSON survived.'

    $legacySecurityReportsRoot = Join-Path $tempRoot 'legacy-security-reports'
    New-Item -ItemType Directory -Force -Path $legacySecurityReportsRoot | Out-Null
    Set-Content -LiteralPath (Join-Path $legacySecurityReportsRoot 'security-code.txt') -Encoding utf8 -Value 'stale security findings'
    $legacySecurityRun = Enter-CheckRun -ReportsRoot $legacySecurityReportsRoot -ProjectId fixture -Command security-check
    Set-Content -LiteralPath (Join-Path $legacySecurityRun.StagingRoot 'security-summary.txt') -Encoding utf8 -Value 'current summary'
    $legacySecurityResult = New-SemanticCheckResult -Name security -State CLEAN -ReasonCode CLEAN -Report (Join-Path $legacySecurityRun.StagingRoot 'security-summary.txt') -Tool security-check -ToolVersion fixture -Command security-check -Scope @('.')
    Complete-CheckRun -Run $legacySecurityRun -Results @($legacySecurityResult)
    Exit-CheckRun -Run $legacySecurityRun
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $legacySecurityReportsRoot 'security-code.txt'))) 'First versioned security run left the untracked legacy security-code.txt report visible.'

    $crashReportsRoot = Join-Path $tempRoot 'crash-reports'
    $oldRun = Enter-CheckRun -ReportsRoot $crashReportsRoot -ProjectId fixture -Command lint-check
    Set-Content -LiteralPath (Join-Path $oldRun.StagingRoot 'lint.txt') -Encoding utf8 -Value 'old generation'
    $oldResult = New-SemanticCheckResult -Name lint -State CLEAN -ReasonCode CLEAN -Report (Join-Path $oldRun.StagingRoot 'lint.txt') -Tool lint -ToolVersion fixture -Command lint -Scope @('.')
    Complete-CheckRun -Run $oldRun -Results @($oldResult)
    Exit-CheckRun -Run $oldRun
    $newRun = Enter-CheckRun -ReportsRoot $crashReportsRoot -ProjectId fixture -Command lint-check
    $newRun | Add-Member -NotePropertyName FailBeforeLatest -NotePropertyValue $true
    Set-Content -LiteralPath (Join-Path $newRun.StagingRoot 'lint.txt') -Encoding utf8 -Value 'new generation'
    $newResult = New-SemanticCheckResult -Name lint -State CLEAN -ReasonCode CLEAN -Report (Join-Path $newRun.StagingRoot 'lint.txt') -Tool lint -ToolVersion fixture -Command lint -Scope @('.')
    $injectedFailure = $false
    try {
        Complete-CheckRun -Run $newRun -Results @($newResult)
    }
    catch {
        $injectedFailure = $_.Exception.Message -match 'INJECTED_BEFORE_LATEST'
    }
    finally {
        Exit-CheckRun -Run $newRun
    }
    Assert-True $injectedFailure 'Pre-latest failure injection did not stop publication.'
    $latestAfterFailure = Get-Content -Raw -LiteralPath (Join-Path $crashReportsRoot 'latest.json') | ConvertFrom-Json
    Assert-Equal $oldRun.RunId $latestAfterFailure.runId 'Pre-latest failure changed the authoritative generation.'
    Assert-Equal 'old generation' (Get-Content -Raw -LiteralPath (Join-Path $crashReportsRoot 'lint.txt')).Trim() 'Pre-latest failure partially replaced compatibility reports.'

    $transactionReportsRoot = Join-Path $tempRoot 'transaction-reports'
    $transactionOldRun = Enter-CheckRun -ReportsRoot $transactionReportsRoot -ProjectId fixture -Command lint-check
    Set-Content -LiteralPath (Join-Path $transactionOldRun.StagingRoot 'lint.txt') -Encoding utf8 -Value 'old lint'
    Set-Content -LiteralPath (Join-Path $transactionOldRun.StagingRoot 'ktlint.txt') -Encoding utf8 -Value 'old ktlint'
    $transactionOldResults = @(
        New-SemanticCheckResult -Name lint -State CLEAN -ReasonCode CLEAN -Report (Join-Path $transactionOldRun.StagingRoot 'lint.txt') -Tool lint -ToolVersion fixture -Command lint -Scope @('.')
        New-SemanticCheckResult -Name ktlint -State CLEAN -ReasonCode CLEAN -Report (Join-Path $transactionOldRun.StagingRoot 'ktlint.txt') -Tool ktlint -ToolVersion fixture -Command ktlint -Scope @('.')
    )
    Complete-CheckRun -Run $transactionOldRun -Results $transactionOldResults
    Exit-CheckRun -Run $transactionOldRun

    $transactionNewRun = Enter-CheckRun -ReportsRoot $transactionReportsRoot -ProjectId fixture -Command lint-check
    $transactionNewRun | Add-Member -NotePropertyName FailCompatibilityAfter -NotePropertyValue 1
    Set-Content -LiteralPath (Join-Path $transactionNewRun.StagingRoot 'lint.txt') -Encoding utf8 -Value 'new lint'
    Set-Content -LiteralPath (Join-Path $transactionNewRun.StagingRoot 'ktlint.txt') -Encoding utf8 -Value 'new ktlint'
    $transactionNewResults = @(
        New-SemanticCheckResult -Name lint -State CLEAN -ReasonCode CLEAN -Report (Join-Path $transactionNewRun.StagingRoot 'lint.txt') -Tool lint -ToolVersion fixture -Command lint -Scope @('.')
        New-SemanticCheckResult -Name ktlint -State CLEAN -ReasonCode CLEAN -Report (Join-Path $transactionNewRun.StagingRoot 'ktlint.txt') -Tool ktlint -ToolVersion fixture -Command ktlint -Scope @('.')
    )
    $compatibilityFailure = $false
    try {
        Complete-CheckRun -Run $transactionNewRun -Results $transactionNewResults
    }
    catch {
        $compatibilityFailure = $_.Exception.Message -match 'INJECTED_COMPATIBILITY_FAILURE'
    }
    finally {
        Exit-CheckRun -Run $transactionNewRun
    }
    Assert-True $compatibilityFailure 'Compatibility failure injection did not stop publication.'
    $latestAfterCompatibilityFailure = Get-Content -Raw -LiteralPath (Join-Path $transactionReportsRoot 'latest.json') | ConvertFrom-Json
    Assert-Equal $transactionOldRun.RunId $latestAfterCompatibilityFailure.runId 'Compatibility failure changed latest.json.'
    Assert-Equal 'old lint' (Get-Content -Raw -LiteralPath (Join-Path $transactionReportsRoot 'lint.txt')).Trim() 'Compatibility failure did not restore lint.txt.'
    Assert-Equal 'old ktlint' (Get-Content -Raw -LiteralPath (Join-Path $transactionReportsRoot 'ktlint.txt')).Trim() 'Compatibility failure did not restore ktlint.txt.'

    $invalidReportRoot = Join-Path $tempRoot 'invalid-report'
    $invalidReportRun = Enter-CheckRun -ReportsRoot $invalidReportRoot -ProjectId fixture -Command lint-check
    $missingReportResult = New-SemanticCheckResult -Name lint -State CLEAN -ReasonCode CLEAN -Report (Join-Path $invalidReportRun.StagingRoot 'missing.txt') -Tool lint -ToolVersion fixture -Command lint -Scope @('.')
    Complete-CheckRun -Run $invalidReportRun -Results @($missingReportResult)
    Exit-CheckRun -Run $invalidReportRun
    $invalidReportLatest = Get-Content -Raw -LiteralPath (Join-Path $invalidReportRoot 'latest.json') | ConvertFrom-Json
    Assert-Equal 'ERROR' $invalidReportLatest.state 'Puuttuva tulosraportti julkaistiin CLEAN-tilana.'
    Assert-Equal 2 $invalidReportLatest.exitCode 'Puuttuvan tulosraportin exit-koodi ei ole 2.'
    $invalidManifest = Get-Content -Raw -LiteralPath (Join-Path $invalidReportRun.FinalRoot 'manifest.json') | ConvertFrom-Json
    Assert-Equal 'REPORT_MISSING' $invalidManifest.results[0].reasonCode 'Puuttuvan raportin syykoodi ei säilynyt manifestissa.'
    Assert-True (-not [string]::IsNullOrWhiteSpace([string]$invalidManifest.results[0].reportSha256)) 'Puuttuvan raportin ERROR-todisteella ei ole hashia.'

    $outsideReportRoot = Join-Path $tempRoot 'outside-report'
    $outsideReportRun = Enter-CheckRun -ReportsRoot $outsideReportRoot -ProjectId fixture -Command lint-check
    $outsideEvidence = Join-Path $outsideReportRoot 'old\lint.txt'
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $outsideEvidence) | Out-Null
    Set-Content -LiteralPath $outsideEvidence -Encoding utf8 -Value 'outside evidence'
    Set-Content -LiteralPath (Join-Path $outsideReportRun.StagingRoot 'lint.txt') -Encoding utf8 -Value 'different staged evidence'
    $outsideResult = New-SemanticCheckResult -Name lint -State CLEAN -ReasonCode CLEAN -Report $outsideEvidence -Tool lint -ToolVersion fixture -Command lint -Scope @('.')
    Complete-CheckRun -Run $outsideReportRun -Results @($outsideResult)
    Exit-CheckRun -Run $outsideReportRun
    $outsideManifest = Get-Content -Raw -LiteralPath (Join-Path $outsideReportRun.FinalRoot 'manifest.json') | ConvertFrom-Json
    Assert-Equal 'ERROR' $outsideManifest.state 'Stagingin ulkopuolinen raportti julkaistiin CLEAN-tilana.'
    Assert-Equal 'REPORT_SCOPE_INVALID' $outsideManifest.results[0].reasonCode 'Ulkopuolisen raportin syykoodi ei ole REPORT_SCOPE_INVALID.'

    $runtimeRetireRoot = Join-Path $tempRoot 'runtime-retire'
    $runtimeErrorRun = Enter-CheckRun -ReportsRoot $runtimeRetireRoot -ProjectId fixture -Command lint-check
    Set-Content -LiteralPath (Join-Path $runtimeErrorRun.StagingRoot 'runtime-error.txt') -Encoding utf8 -Value 'old runtime error'
    $runtimeErrorResult = New-SemanticCheckResult -Name runtime -State ERROR -ReasonCode RUN_LIFECYCLE_ERROR -Report (Join-Path $runtimeErrorRun.StagingRoot 'runtime-error.txt') -Tool runtime -ToolVersion fixture -Command lint -Scope @('.')
    Complete-CheckRun -Run $runtimeErrorRun -Results @($runtimeErrorResult)
    Exit-CheckRun -Run $runtimeErrorRun
    Assert-True (Test-Path -LiteralPath (Join-Path $runtimeRetireRoot 'runtime-error.txt')) 'Runtime-virheraporttia ei julkaistu fixture-ajossa.'
    $runtimeCleanRun = Enter-CheckRun -ReportsRoot $runtimeRetireRoot -ProjectId fixture -Command lint-check
    Set-Content -LiteralPath (Join-Path $runtimeCleanRun.StagingRoot 'lint.txt') -Encoding utf8 -Value 'clean after runtime error'
    $runtimeCleanResult = New-SemanticCheckResult -Name lint -State CLEAN -ReasonCode CLEAN -Report (Join-Path $runtimeCleanRun.StagingRoot 'lint.txt') -Tool lint -ToolVersion fixture -Command lint -Scope @('.')
    Complete-CheckRun -Run $runtimeCleanRun -Results @($runtimeCleanResult)
    Exit-CheckRun -Run $runtimeCleanRun
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $runtimeRetireRoot 'runtime-error.txt'))) 'Onnistunut ajo jätti vanhan runtime-error.txt-raportin näkyviin.'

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

    $invalidLockReports = Join-Path $tempRoot 'invalid-lock-reports'
    $invalidLockRoot = Join-Path $tempRoot '.gradle\android-check-runtime'
    New-Item -ItemType Directory -Force -Path $invalidLockReports | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $invalidLockRoot 'run.lock') | Out-Null
    $invalidLockIsLifecycleError = $false
    try {
        Enter-CheckRun -ReportsRoot $invalidLockReports -ProjectId fixture -Command test | Out-Null
    }
    catch {
        $invalidLockIsLifecycleError =
            $_.Exception.Message -match 'RUN_LIFECYCLE_ERROR' -and
            $_.Exception.Message -notmatch 'RUN_LOCKED'
    }
    Assert-True $invalidLockIsLifecycleError 'Lukon polku-/käyttöoikeusvirhe luokiteltiin virheellisesti rinnakkaisajoksi.'

    $process = Invoke-ManagedProcess -Executable "$env:SystemRoot\System32\cmd.exe" -Arguments @('/d', '/c', 'echo managed') -WorkingDirectory $tempRoot -TimeoutSeconds 5
    Assert-Equal 0 $process.ExitCode 'Managed process failed.'
    Assert-True ($process.StandardOutput -match 'managed') 'Managed process output is missing.'

    $unassociatedProcess = [Diagnostics.Process]::new()
    try {
        $cleanupError = $null
        try {
            & $runtimeModule {
                param([Diagnostics.Process]$Process)
                Stop-ManagedProcessTree -Process $Process
            } $unassociatedProcess
        }
        catch {
            $cleanupError = $_
        }
        Assert-True ($null -eq $cleanupError) (
            "Prosessipuun siivous ei saa kaatua jo päättyneeseen tai irralliseen prosessiolioon: " +
                $cleanupError.Exception.Message
        )
    }
    finally {
        $unassociatedProcess.Dispose()
    }

    $timeout = Invoke-ManagedProcess -Executable "$env:SystemRoot\System32\ping.exe" -Arguments @('127.0.0.1', '-n', '20') -WorkingDirectory $tempRoot -TimeoutSeconds 1
    Assert-True $timeout.TimedOut 'Managed process timeout did not trigger.'

    $childPidPath = Join-Path $tempRoot 'managed-child.pid'
    $childFixturePath = Join-Path $tempRoot 'managed-child-fixture.ps1'
    Set-Content -LiteralPath $childFixturePath -Encoding utf8 -Value @'
param([string]$ChildPidPath, [string]$PwshPath)
$child = Start-Process -FilePath $PwshPath -ArgumentList @("-NoProfile", "-Command", "Start-Sleep -Seconds 30") -NoNewWindow -PassThru
Set-Content -LiteralPath $ChildPidPath -Encoding ascii -Value $child.Id
Wait-Process -Id $child.Id
'@
    $pwshPath = (Get-Process -Id $PID).Path
    $treeTimeout = Invoke-ManagedProcess -Executable $pwshPath -Arguments @('-NoProfile', '-File', $childFixturePath, $childPidPath, $pwshPath) -WorkingDirectory $tempRoot -TimeoutSeconds 2
    Assert-True $treeTimeout.TimedOut 'Managed child-tree timeout did not trigger.'
    Assert-True (Test-Path -LiteralPath $childPidPath) 'Managed child fixture did not publish its PID.'
    $childPid = [int](Get-Content -Raw -LiteralPath $childPidPath)
    $childStillRunning = $null -ne (Get-Process -Id $childPid -ErrorAction SilentlyContinue)
    Assert-True (-not $childStillRunning) 'Managed process timeout left a child process running.'

    $drainChildPidPath = Join-Path $tempRoot 'drain-child.pid'
    $drainFixturePath = Join-Path $tempRoot 'managed-drain-fixture.ps1'
    Set-Content -LiteralPath $drainFixturePath -Encoding utf8 -Value @'
param([string]$ChildPidPath, [string]$PwshPath)
$child = Start-Process -FilePath $PwshPath -ArgumentList @("-NoProfile", "-Command", "Start-Sleep -Seconds 30") -NoNewWindow -PassThru
Set-Content -LiteralPath $ChildPidPath -Encoding ascii -Value $child.Id
'@
    $drainTimeout = Invoke-ManagedProcess -Executable $pwshPath -Arguments @('-NoProfile', '-File', $drainFixturePath, $drainChildPidPath, $pwshPath) -WorkingDirectory $tempRoot -TimeoutSeconds 20
    Assert-True $drainTimeout.TimedOut 'Inherited output handles did not produce a managed drain timeout.'
    Assert-Equal 'OUTPUT_DRAIN_TIMEOUT' $drainTimeout.TimeoutReason 'Inherited output handle timeout reason is incorrect.'
    Assert-True (Test-Path -LiteralPath $drainChildPidPath) 'Drain-timeout fixture did not publish its child PID.'
    $drainChildPid = [int](Get-Content -Raw -LiteralPath $drainChildPidPath)
    $drainChildStillRunning = $null -ne (Get-Process -Id $drainChildPid -ErrorAction SilentlyContinue)
    if ($drainChildStillRunning) {
        Stop-Process -Id $drainChildPid -Force -ErrorAction SilentlyContinue
        Wait-Process -Id $drainChildPid -Timeout 10 -ErrorAction SilentlyContinue
    }
    Assert-True (-not $drainChildStillRunning) 'Managed output drain timeout left a child process running.'

    $pipelineStopPidPath = Join-Path $tempRoot 'pipeline-stop-child.pid'
    $pipelineStopFixturePath = Join-Path $tempRoot 'pipeline-stop-fixture.ps1'
    Set-Content -LiteralPath $pipelineStopFixturePath -Encoding utf8 -Value @'
param([string]$PidPath)
Set-Content -LiteralPath $PidPath -Encoding ascii -Value $PID
Start-Sleep -Seconds 30
'@
    $stoppablePipeline = [PowerShell]::Create()
    $pipelineStopScript = @'
param($ModulePath, $Executable, $FixturePath, $PidPath, $WorkingDirectory)
Import-Module $ModulePath -Force
Invoke-ManagedProcess -Executable $Executable -Arguments @('-NoProfile', '-File', $FixturePath, $PidPath) -WorkingDirectory $WorkingDirectory -TimeoutSeconds 30 | Out-Null
'@
    [void]$stoppablePipeline.AddScript($pipelineStopScript)
    foreach ($argument in @($modulePath, $pwshPath, $pipelineStopFixturePath, $pipelineStopPidPath, $tempRoot)) {
        [void]$stoppablePipeline.AddArgument($argument)
    }
    $pipelineStopAsync = $stoppablePipeline.BeginInvoke()
    try {
        foreach ($attempt in 1..100) {
            if (Test-Path -LiteralPath $pipelineStopPidPath -PathType Leaf) {
                break
            }
            Start-Sleep -Milliseconds 50
        }
        Assert-True (Test-Path -LiteralPath $pipelineStopPidPath -PathType Leaf) 'Pipeline-stop fixture did not publish its PID.'
        $pipelineStopPid = [int](Get-Content -Raw -LiteralPath $pipelineStopPidPath)
        $stoppablePipeline.Stop()
        try {
            [void]$stoppablePipeline.EndInvoke($pipelineStopAsync)
        }
        catch {
            # PipelineStoppedException on odotettu testisignaali.
        }
        Start-Sleep -Milliseconds 500
        $pipelineStopChildStillRunning = $null -ne (Get-Process -Id $pipelineStopPid -ErrorAction SilentlyContinue)
        if ($pipelineStopChildStillRunning) {
            Stop-Process -Id $pipelineStopPid -Force -ErrorAction SilentlyContinue
            Wait-Process -Id $pipelineStopPid -Timeout 10 -ErrorAction SilentlyContinue
        }
        Assert-True (-not $pipelineStopChildStillRunning) 'Stopping the PowerShell pipeline left the managed process running.'
    }
    finally {
        $stoppablePipeline.Dispose()
    }

    $cancelChildPidPath = Join-Path $tempRoot 'cancelled-child.pid'
    $cancellationSource = [Threading.CancellationTokenSource]::new()
    $cancellationSource.CancelAfter(1500)
    try {
        $cancelledTree = Invoke-ManagedProcess -Executable $pwshPath -Arguments @('-NoProfile', '-File', $childFixturePath, $cancelChildPidPath, $pwshPath) -WorkingDirectory $tempRoot -TimeoutSeconds 30 -CancellationToken $cancellationSource.Token
    }
    finally {
        $cancellationSource.Dispose()
    }
    Assert-True $cancelledTree.Cancelled 'Managed process cancellation did not produce CANCELLED state.'
    Assert-Equal 'CANCELLED' $cancelledTree.TimeoutReason 'Managed process cancellation reason is incorrect.'
    Assert-Equal 2 $cancelledTree.ExitCode 'Managed process cancellation exit code is not 2.'
    Assert-True (Test-Path -LiteralPath $cancelChildPidPath) 'Cancellation fixture did not publish its child PID.'
    $cancelChildPid = [int](Get-Content -Raw -LiteralPath $cancelChildPidPath)
    $cancelChildStillRunning = $null -ne (Get-Process -Id $cancelChildPid -ErrorAction SilentlyContinue)
    Assert-True (-not $cancelChildStillRunning) 'Managed process cancellation left a child process running.'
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
