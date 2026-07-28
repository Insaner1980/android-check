#Requires -Version 5.1

Set-StrictMode -Version Latest

$script:StateExitCodes = @{
    CLEAN = 0
    FINDINGS = 1
    ERROR = 2
    NOT_APPLICABLE = 3
    UNKNOWN = 4
}

function Get-CheckStateExitCode {
    param(
        [Parameter(Mandatory)]
        [ValidateSet('CLEAN', 'FINDINGS', 'ERROR', 'NOT_APPLICABLE', 'UNKNOWN')]
        [string]$State
    )

    return [int]$script:StateExitCodes[$State]
}

function New-SemanticCheckResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)]
        [ValidateSet('CLEAN', 'FINDINGS', 'ERROR', 'NOT_APPLICABLE', 'UNKNOWN')]
        [string]$State,
        [Parameter(Mandatory)][string]$ReasonCode,
        [string]$Report = '',
        [bool]$Required = $true,
        [int]$AdvisoryCount = 0,
        [AllowNull()][Nullable[int]]$NativeExitCode = $null,
        [string]$Tool = '',
        [string]$ToolVersion = '',
        [string]$Command = '',
        [string[]]$Scope = @(),
        [string]$RunId = ''
    )

    return [pscustomobject][ordered]@{
        Name = $Name
        State = $State
        ExitCode = Get-CheckStateExitCode -State $State
        ReasonCode = $ReasonCode
        Required = $Required
        AdvisoryCount = $AdvisoryCount
        NativeExitCode = $NativeExitCode
        Tool = $Tool
        ToolVersion = $ToolVersion
        Command = $Command
        Scope = @($Scope)
        Report = $Report
        RunId = $RunId
        Skipped = $State -eq 'NOT_APPLICABLE'
        SkipReason = if ($State -eq 'NOT_APPLICABLE') { $ReasonCode } else { '' }
    }
}

function Get-AggregateCheckState {
    param([object[]]$Results = @())

    $requiredResults = @($Results | Where-Object { $null -ne $_ -and $_.Required })
    $considered = @(
        if ($requiredResults.Count -gt 0) {
            $requiredResults
        }
        else {
            $Results | Where-Object { $null -ne $_ }
        }
    )
    if ($considered.Count -eq 0) {
        return 'UNKNOWN'
    }
    if (@($considered | Where-Object { $_.State -eq 'ERROR' }).Count -gt 0) {
        return 'ERROR'
    }
    if (@($considered | Where-Object { $_.State -eq 'UNKNOWN' }).Count -gt 0) {
        return 'UNKNOWN'
    }
    if (@($considered | Where-Object { $_.State -eq 'FINDINGS' }).Count -gt 0) {
        return 'FINDINGS'
    }
    if (@($considered | Where-Object { $_.State -eq 'CLEAN' }).Count -gt 0) {
        return 'CLEAN'
    }
    return 'NOT_APPLICABLE'
}

function New-RunId {
    return '{0}-{1}' -f (Get-Date -Format 'yyyyMMddTHHmmssfff'), ([guid]::NewGuid().ToString('N').Substring(0, 8))
}

function Enter-CheckRun {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ReportsRoot,
        [Parameter(Mandatory)][string]$ProjectId,
        [Parameter(Mandatory)][string]$Command
    )

    New-Item -ItemType Directory -Force -Path $ReportsRoot | Out-Null
    $projectRoot = Split-Path -Parent ([IO.Path]::GetFullPath($ReportsRoot))
    $lockRoot = Join-Path $projectRoot '.gradle\android-check-runtime'
    New-Item -ItemType Directory -Force -Path $lockRoot | Out-Null
    $lockPath = Join-Path $lockRoot 'run.lock'
    try {
        $lockStream = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    }
    catch {
        throw "RUN_LOCKED: another Android check owns '$lockPath'."
    }

    $runId = New-RunId
    $stagingRoot = Join-Path (Join-Path $ReportsRoot '.staging') $runId
    $finalRoot = Join-Path (Join-Path $ReportsRoot 'runs') $runId
    try {
        New-Item -ItemType Directory -Force -Path $stagingRoot | Out-Null
    }
    catch {
        $lockStream.Dispose()
        throw
    }

    return [pscustomobject]@{
        RunId = $runId
        ProjectId = $ProjectId
        Command = $Command
        StartedAt = [DateTimeOffset]::Now
        ReportsRoot = $ReportsRoot
        StagingRoot = $stagingRoot
        FinalRoot = $finalRoot
        LockPath = $lockPath
        LockStream = $lockStream
        Completed = $false
    }
}

function Set-AtomicTextFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Content
    )

    $directory = Split-Path -Parent $Path
    New-Item -ItemType Directory -Force -Path $directory | Out-Null
    $temporary = Join-Path $directory ('.{0}.{1}.tmp' -f ([IO.Path]::GetFileName($Path)), ([guid]::NewGuid().ToString('N')))
    try {
        [IO.File]::WriteAllText($temporary, $Content, [Text.UTF8Encoding]::new($false))
        Move-Item -LiteralPath $temporary -Destination $Path -Force
    }
    finally {
        if (Test-Path -LiteralPath $temporary) {
            Remove-Item -LiteralPath $temporary -Force
        }
    }
}

function Complete-CheckRun {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Run,
        [object[]]$Results = @()
    )

    if ($Run.Completed) {
        return
    }

    $completedAt = [DateTimeOffset]::Now
    $aggregateState = Get-AggregateCheckState -Results $Results
    $manifest = [ordered]@{
        schemaVersion = 1
        runId = $Run.RunId
        projectId = $Run.ProjectId
        command = $Run.Command
        startedAt = $Run.StartedAt.ToString('o')
        completedAt = $completedAt.ToString('o')
        state = $aggregateState
        exitCode = Get-CheckStateExitCode -State $aggregateState
        results = @(
            $Results | ForEach-Object {
                [ordered]@{
                    name = $_.Name
                    state = $_.State
                    exitCode = $_.ExitCode
                    reasonCode = $_.ReasonCode
                    required = $_.Required
                    advisoryCount = $_.AdvisoryCount
                    nativeExitCode = $_.NativeExitCode
                    tool = $_.Tool
                    toolVersion = $_.ToolVersion
                    command = $_.Command
                    scope = @($_.Scope)
                    report = if ([string]::IsNullOrWhiteSpace($_.Report)) { '' } else { [IO.Path]::GetFileName($_.Report) }
                }
            }
        )
    }
    $manifestJson = $manifest | ConvertTo-Json -Depth 8
    Set-AtomicTextFile -Path (Join-Path $Run.StagingRoot 'manifest.json') -Content $manifestJson

    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Run.FinalRoot) | Out-Null
    Move-Item -LiteralPath $Run.StagingRoot -Destination $Run.FinalRoot

    foreach ($file in Get-ChildItem -LiteralPath $Run.FinalRoot -File) {
        if ($file.Name -in @('manifest.json', 'latest.json')) {
            continue
        }
        $destination = Join-Path $Run.ReportsRoot $file.Name
        $temporary = Join-Path $Run.ReportsRoot ('.{0}.{1}.tmp' -f $file.Name, $Run.RunId)
        Copy-Item -LiteralPath $file.FullName -Destination $temporary -Force
        Move-Item -LiteralPath $temporary -Destination $destination -Force
    }

    $latest = [ordered]@{
        schemaVersion = 1
        runId = $Run.RunId
        projectId = $Run.ProjectId
        command = $Run.Command
        state = $aggregateState
        exitCode = Get-CheckStateExitCode -State $aggregateState
        completedAt = $completedAt.ToString('o')
        relativeRunPath = "runs/$($Run.RunId)"
    } | ConvertTo-Json -Depth 4
    Set-AtomicTextFile -Path (Join-Path $Run.ReportsRoot 'latest.json') -Content $latest
    $Run.Completed = $true
}

function Exit-CheckRun {
    param([Parameter(Mandatory)]$Run)

    if ($null -ne $Run.LockStream) {
        $Run.LockStream.Dispose()
        $Run.LockStream = $null
    }
    if (Test-Path -LiteralPath $Run.LockPath) {
        Remove-Item -LiteralPath $Run.LockPath -Force -ErrorAction SilentlyContinue
    }
}

function ConvertTo-ProcessArgumentText {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Argument)

    if ($Argument -notmatch '[\s"]') {
        return $Argument
    }
    return '"' + ($Argument -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}

function Stop-ManagedProcessTree {
    param([Parameter(Mandatory)][Diagnostics.Process]$Process)

    if ($Process.HasExited) {
        return
    }

    if ($env:OS -eq 'Windows_NT') {
        $children = @(
            Get-CimInstance -ClassName Win32_Process -Filter "ParentProcessId = $($Process.Id)" -ErrorAction SilentlyContinue
        )
        foreach ($child in $children) {
            try {
                $childProcess = [Diagnostics.Process]::GetProcessById([int]$child.ProcessId)
                Stop-ManagedProcessTree -Process $childProcess
                $childProcess.Dispose()
            }
            catch {
                # Lapsiprosessi on jo voinut päättyä.
            }
        }
    }

    if (-not $Process.HasExited) {
        $Process.Kill()
    }
}

function Invoke-ManagedProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Executable,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory)][string]$WorkingDirectory,
        [hashtable]$Environment = @{},
        [ValidateRange(1, 86400)][int]$TimeoutSeconds = 900,
        [AllowNull()][string]$StandardInput
    )

    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $Executable
    $startInfo.WorkingDirectory = $WorkingDirectory
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.RedirectStandardInput = $null -ne $StandardInput

    $argumentListProperty = $startInfo.PSObject.Properties['ArgumentList']
    if ($null -ne $argumentListProperty) {
        foreach ($argument in $Arguments) {
            [void]$startInfo.ArgumentList.Add($argument)
        }
    }
    else {
        $startInfo.Arguments = ($Arguments | ForEach-Object { ConvertTo-ProcessArgumentText -Argument $_ }) -join ' '
    }

    foreach ($key in $Environment.Keys) {
        $value = $Environment[$key]
        if ($null -eq $value) {
            [void]$startInfo.EnvironmentVariables.Remove($key)
        }
        else {
            $startInfo.EnvironmentVariables[$key] = [string]$value
        }
    }

    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    $startedAt = [DateTimeOffset]::Now
    try {
        if (-not $process.Start()) {
            throw "PROCESS_START_FAILED: '$Executable' did not start."
        }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if ($null -ne $StandardInput) {
            $process.StandardInput.Write($StandardInput)
            $process.StandardInput.Close()
        }

        $completed = $process.WaitForExit($TimeoutSeconds * 1000)
        if (-not $completed) {
            Stop-ManagedProcessTree -Process $process
            [void]$process.WaitForExit(10000)
        }
        $stdout = $stdoutTask.GetAwaiter().GetResult()
        $stderr = $stderrTask.GetAwaiter().GetResult()
        return [pscustomobject]@{
            ExitCode = if ($completed) { $process.ExitCode } else { 2 }
            TimedOut = -not $completed
            StartedAt = $startedAt
            CompletedAt = [DateTimeOffset]::Now
            StandardOutput = $stdout
            StandardError = $stderr
        }
    }
    catch {
        if (-not $process.HasExited) {
            Stop-ManagedProcessTree -Process $process
        }
        throw
    }
    finally {
        $process.Dispose()
    }
}

Export-ModuleMember -Function Get-CheckStateExitCode, New-SemanticCheckResult, Get-AggregateCheckState, Enter-CheckRun, Complete-CheckRun, Exit-CheckRun, Invoke-ManagedProcess
