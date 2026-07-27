#Requires -Version 7.0

Set-StrictMode -Version Latest

$script:Timeouts = @{
    Resolver = [timespan]::FromMinutes(2)
    Gradle = [timespan]::FromMinutes(20)
    StaticAnalysis = [timespan]::FromMinutes(15)
    Owasp = [timespan]::FromMinutes(45)
    Sonar = [timespan]::FromMinutes(30)
    DeepSec = [timespan]::FromMinutes(120)
}

function Get-ProjectCheckTimeout {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet("Resolver", "Gradle", "StaticAnalysis", "Owasp", "Sonar", "DeepSec")]
        [string]$CheckType
    )

    return $script:Timeouts[$CheckType]
}

function Protect-ProcessText {
    param(
        [AllowNull()][string]$Text,
        [string[]]$Secrets
    )

    if ($null -eq $Text) {
        return ""
    }

    $protectedText = $Text
    foreach ($secret in @($Secrets | Where-Object { -not [string]::IsNullOrEmpty($_) } | Sort-Object Length -Descending -Unique)) {
        $protectedText = $protectedText.Replace($secret, "<REDACTED>", [System.StringComparison]::Ordinal)
    }
    return $protectedText
}

function ConvertTo-DisplayArgument {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Argument,
        [string[]]$Secrets
    )

    $protectedArgument = Protect-ProcessText -Text $Argument -Secrets $Secrets
    if ($protectedArgument -notmatch '[\s"]') {
        return $protectedArgument
    }

    return '"' + $protectedArgument.Replace('"', '\"') + '"'
}

function Stop-ProcessTree {
    param([Parameter(Mandatory)][System.Diagnostics.Process]$Process)

    if (-not $Process.HasExited) {
        try {
            $Process.Kill($true)
        }
        catch {
            if (-not $Process.HasExited) {
                throw
            }
        }
    }

    if (-not $Process.WaitForExit(5000) -or -not $Process.HasExited) {
        throw "The process tree did not terminate within five seconds."
    }
}

function Invoke-ControlledProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [hashtable]$Environment = @{},
        [string]$WorkingDirectory,
        [Parameter(Mandatory)][ValidateScript({ $_ -gt [timespan]::Zero })][timespan]$Timeout,
        [System.Threading.CancellationToken]$CancellationToken = [System.Threading.CancellationToken]::None,
        [string[]]$Secrets = @(),
        [scriptblock]$StdoutLineHandler,
        [scriptblock]$StderrLineHandler
    )

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $FilePath
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    if (-not [string]::IsNullOrWhiteSpace($WorkingDirectory)) {
        $startInfo.WorkingDirectory = $WorkingDirectory
    }
    foreach ($argument in $Arguments) {
        [void]$startInfo.ArgumentList.Add($argument)
    }
    foreach ($entry in $Environment.GetEnumerator()) {
        if ($null -eq $entry.Value) {
            [void]$startInfo.Environment.Remove([string]$entry.Key)
        } else {
            $startInfo.Environment[[string]$entry.Key] = [string]$entry.Value
        }
    }

    $safeExecutable = Protect-ProcessText -Text $FilePath -Secrets $Secrets
    $displayArguments = @($Arguments | ForEach-Object { ConvertTo-DisplayArgument -Argument $_ -Secrets $Secrets })
    $displayCommand = (@($safeExecutable) + $displayArguments) -join " "

    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    $startedAt = [datetimeoffset]::UtcNow
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $timedOut = $false
    $cancelled = $false
    $terminationVerified = $false
    $started = $false

    try {
        try {
            $started = $process.Start()
            if (-not $started) {
                throw "The external process did not start."
            }
        }
        catch {
            $safeStartError = Protect-ProcessText -Text $_.Exception.Message -Secrets $Secrets
            throw "PROCESS_START_FAILED: '$safeExecutable': $safeStartError"
        }
        $stdoutLines = [Collections.Generic.List[string]]::new()
        $stderrLines = [Collections.Generic.List[string]]::new()
        $stdoutComplete = $false
        $stderrComplete = $false
        $stdoutTask = $process.StandardOutput.ReadLineAsync()
        $stderrTask = $process.StandardError.ReadLineAsync()
        $handlerFailed = $false
        $handlerFailureType = "Unknown"

        while (-not $process.HasExited -or -not $stdoutComplete -or -not $stderrComplete) {
            if ($CancellationToken.IsCancellationRequested) {
                $cancelled = $true
                Stop-ProcessTree -Process $process
                $terminationVerified = $process.HasExited
            }
            elseif ($stopwatch.Elapsed -ge $Timeout) {
                $timedOut = $true
                Stop-ProcessTree -Process $process
                $terminationVerified = $process.HasExited
            }

            if (-not $stdoutComplete -and $stdoutTask.IsCompleted) {
                $line = $stdoutTask.GetAwaiter().GetResult()
                if ($null -eq $line) {
                    $stdoutComplete = $true
                }
                else {
                    try {
                        $safeLines = if ($null -eq $StdoutLineHandler) {
                            @(Protect-ProcessText -Text $line -Secrets $Secrets)
                        }
                        else {
                            @(& $StdoutLineHandler $line)
                        }
                        foreach ($safeLine in $safeLines) {
                            if ($null -ne $safeLine) {
                                $stdoutLines.Add((Protect-ProcessText -Text ([string]$safeLine) -Secrets $Secrets))
                            }
                        }
                    }
                    catch {
                        $handlerFailed = $true
                        $handlerFailureType = $_.Exception.GetType().Name
                    }
                    if (-not $handlerFailed) {
                        $stdoutTask = $process.StandardOutput.ReadLineAsync()
                    }
                }
            }
            if (-not $stderrComplete -and $stderrTask.IsCompleted) {
                $line = $stderrTask.GetAwaiter().GetResult()
                if ($null -eq $line) {
                    $stderrComplete = $true
                }
                else {
                    try {
                        $safeLines = if ($null -eq $StderrLineHandler) {
                            @(Protect-ProcessText -Text $line -Secrets $Secrets)
                        }
                        else {
                            @(& $StderrLineHandler $line)
                        }
                        foreach ($safeLine in $safeLines) {
                            if ($null -ne $safeLine) {
                                $stderrLines.Add((Protect-ProcessText -Text ([string]$safeLine) -Secrets $Secrets))
                            }
                        }
                    }
                    catch {
                        $handlerFailed = $true
                        $handlerFailureType = $_.Exception.GetType().Name
                    }
                    if (-not $handlerFailed) {
                        $stderrTask = $process.StandardError.ReadLineAsync()
                    }
                }
            }
            if ($handlerFailed) {
                if (-not $process.HasExited) {
                    Stop-ProcessTree -Process $process
                }
                throw "OUTPUT_HANDLER_FAILED: process output could not be sanitized ($handlerFailureType)."
            }
            if (-not $process.HasExited -or -not $stdoutComplete -or -not $stderrComplete) {
                Start-Sleep -Milliseconds 10
            }
        }

        if (-not $timedOut -and -not $cancelled) {
            $process.WaitForExit()
            $terminationVerified = $process.HasExited
        }

        $stdout = $stdoutLines -join [Environment]::NewLine
        $stderr = $stderrLines -join [Environment]::NewLine
        $exitCode = if ($timedOut -or $cancelled) { -1 } else { $process.ExitCode }
        $errorSummary = if ($timedOut) {
            "TIMEOUT: $displayCommand"
        } elseif ($cancelled) {
            "CANCELLED: $displayCommand"
        } elseif ($exitCode -ne 0) {
            $detail = if ([string]::IsNullOrWhiteSpace($stderr)) { $stdout } else { $stderr }
            "EXIT_${exitCode}: $detail"
        } else {
            ""
        }

        return [pscustomobject][ordered]@{
            executable = $safeExecutable
            displayArguments = $displayArguments
            displayCommand = $displayCommand
            processId = $process.Id
            startedAt = $startedAt
            completedAt = [datetimeoffset]::UtcNow
            durationMilliseconds = [long]$stopwatch.ElapsedMilliseconds
            exitCode = $exitCode
            timedOut = $timedOut
            cancelled = $cancelled
            terminationVerified = $terminationVerified
            stdout = $stdout
            stderr = $stderr
            errorSummary = Protect-ProcessText -Text $errorSummary -Secrets $Secrets
        }
    }
    finally {
        $stopwatch.Stop()
        if ($started -and -not $process.HasExited) {
            Stop-ProcessTree -Process $process
        }
        $process.Dispose()
    }
}

Export-ModuleMember -Function @(
    "Get-ProjectCheckTimeout"
    "Invoke-ControlledProcess"
)
