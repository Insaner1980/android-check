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

function Invoke-BoundedLineHandler {
    param(
        [Parameter(Mandatory)][scriptblock]$Handler,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Line,
        [Parameter(Mandatory)][Diagnostics.Stopwatch]$Stopwatch,
        [Parameter(Mandatory)][timespan]$Timeout,
        [Parameter(Mandatory)][Threading.CancellationToken]$CancellationToken
    )

    if ($CancellationToken.IsCancellationRequested) {
        return [pscustomobject]@{ timedOut = $false; cancelled = $true; output = @() }
    }
    if ($Stopwatch.Elapsed -ge $Timeout) {
        return [pscustomobject]@{ timedOut = $true; cancelled = $false; output = @() }
    }

    $runspace = [runspacefactory]::CreateRunspace()
    $runspace.Open()
    $powerShell = [powershell]::Create()
    $powerShell.Runspace = $runspace
    $asyncResult = $null
    try {
        if ($null -ne $Handler.Module) {
            $parameterNames = @(
                $Handler.Ast.ParamBlock.Parameters |
                    ForEach-Object { $_.Name.VariablePath.UserPath }
            )
            $automaticNames = @(
                "args", "input", "null", "true", "false", "_", "PSItem",
                "this", "Error", "Host", "PID", "PSHOME", "PSScriptRoot"
            )
            $referencedNames = @(
                $Handler.Ast.FindAll(
                    {
                        param($ast)
                        $ast -is [Management.Automation.Language.VariableExpressionAst]
                    },
                    $true
                ) |
                    ForEach-Object { $_.VariablePath.UserPath } |
                    Where-Object { $_ -notin $parameterNames -and $_ -notin $automaticNames } |
                    Sort-Object -Unique
            )
            foreach ($name in $referencedNames) {
                $variable = $Handler.Module.SessionState.PSVariable.Get($name)
                if ($null -ne $variable) {
                    $runspace.SessionStateProxy.SetVariable($name, $variable.Value)
                }
            }
        }

        $null = $powerShell.AddScript($Handler.ToString()).AddArgument($Line)
        $asyncResult = $powerShell.BeginInvoke()

        while (-not $asyncResult.IsCompleted) {
            if ($CancellationToken.IsCancellationRequested) {
                $powerShell.Stop()
                try { $null = $powerShell.EndInvoke($asyncResult) } catch {}
                return [pscustomobject]@{ timedOut = $false; cancelled = $true; output = @() }
            }
            if ($Stopwatch.Elapsed -ge $Timeout) {
                $powerShell.Stop()
                try { $null = $powerShell.EndInvoke($asyncResult) } catch {}
                return [pscustomobject]@{ timedOut = $true; cancelled = $false; output = @() }
            }
            [void]$asyncResult.AsyncWaitHandle.WaitOne(10)
        }

        $output = @($powerShell.EndInvoke($asyncResult))
        if ($powerShell.HadErrors) {
            throw "Handler pipeline reported an error."
        }
        return [pscustomobject]@{ timedOut = $false; cancelled = $false; output = $output }
    }
    finally {
        if ($null -ne $asyncResult -and -not $asyncResult.IsCompleted) {
            $powerShell.Stop()
            try { $null = $powerShell.EndInvoke($asyncResult) } catch {}
        }
        $powerShell.Dispose()
        $runspace.Dispose()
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
        $rawStdoutLines = [Collections.Generic.List[string]]::new()
        $rawStderrLines = [Collections.Generic.List[string]]::new()
        $stdoutComplete = $false
        $stderrComplete = $false
        $stdoutTask = $process.StandardOutput.ReadLineAsync()
        $stderrTask = $process.StandardError.ReadLineAsync()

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
                    $rawStdoutLines.Add($line)
                    $stdoutTask = $process.StandardOutput.ReadLineAsync()
                }
            }
            if (-not $stderrComplete -and $stderrTask.IsCompleted) {
                $line = $stderrTask.GetAwaiter().GetResult()
                if ($null -eq $line) {
                    $stderrComplete = $true
                }
                else {
                    $rawStderrLines.Add($line)
                    $stderrTask = $process.StandardError.ReadLineAsync()
                }
            }
            if (-not $process.HasExited -or -not $stdoutComplete -or -not $stderrComplete) {
                Start-Sleep -Milliseconds 10
            }
        }

        if (-not $timedOut -and -not $cancelled) {
            $process.WaitForExit()
            $terminationVerified = $process.HasExited
        }

        if (-not $timedOut -and -not $cancelled) {
            try {
                $handlerBoundaryReached = $false
                foreach ($line in $rawStdoutLines) {
                    $safeLines = if ($null -eq $StdoutLineHandler) {
                        @(Protect-ProcessText -Text $line -Secrets $Secrets)
                    } else {
                        $handlerResult = Invoke-BoundedLineHandler `
                            -Handler $StdoutLineHandler `
                            -Line $line `
                            -Stopwatch $stopwatch `
                            -Timeout $Timeout `
                            -CancellationToken $CancellationToken
                        if ($handlerResult.timedOut -or $handlerResult.cancelled) {
                            $timedOut = $handlerResult.timedOut
                            $cancelled = $handlerResult.cancelled
                            $handlerBoundaryReached = $true
                            break
                        }
                        @($handlerResult.output)
                    }
                    foreach ($safeLine in $safeLines) {
                        if ($null -ne $safeLine) {
                            $stdoutLines.Add((Protect-ProcessText -Text ([string]$safeLine) -Secrets $Secrets))
                        }
                    }
                }
                if (-not $handlerBoundaryReached) {
                    foreach ($line in $rawStderrLines) {
                        $safeLines = if ($null -eq $StderrLineHandler) {
                            @(Protect-ProcessText -Text $line -Secrets $Secrets)
                        } else {
                            $handlerResult = Invoke-BoundedLineHandler `
                                -Handler $StderrLineHandler `
                                -Line $line `
                                -Stopwatch $stopwatch `
                                -Timeout $Timeout `
                                -CancellationToken $CancellationToken
                            if ($handlerResult.timedOut -or $handlerResult.cancelled) {
                                $timedOut = $handlerResult.timedOut
                                $cancelled = $handlerResult.cancelled
                                $handlerBoundaryReached = $true
                                break
                            }
                            @($handlerResult.output)
                        }
                        foreach ($safeLine in $safeLines) {
                            if ($null -ne $safeLine) {
                                $stderrLines.Add((Protect-ProcessText -Text ([string]$safeLine) -Secrets $Secrets))
                            }
                        }
                    }
                }
                if ($handlerBoundaryReached) {
                    $stdoutLines.Clear()
                    $stderrLines.Clear()
                }
            }
            catch {
                $handlerFailureType = $_.Exception.GetType().Name
                throw "OUTPUT_HANDLER_FAILED: process output could not be sanitized ($handlerFailureType)."
            }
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
