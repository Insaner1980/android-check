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

    $remainingTicks = $Timeout.Ticks - $Stopwatch.Elapsed.Ticks
    if ($remainingTicks -le 0) {
        return [pscustomobject]@{ timedOut = $true; cancelled = $false; output = @() }
    }

    $handlerHostScript = @'
$ErrorActionPreference = "Stop"
try {
    $handlerText = [Text.Encoding]::UTF8.GetString(
        [Convert]::FromBase64String($env:PROJECT_CHECK_HANDLER_SCRIPT)
    )
    $line = [Text.Encoding]::UTF8.GetString(
        [Convert]::FromBase64String($env:PROJECT_CHECK_HANDLER_LINE)
    )
    $handler = [scriptblock]::Create($handlerText)
    foreach ($value in @(& $handler $line)) {
        if ($null -ne $value) {
            $encoded = [Convert]::ToBase64String(
                [Text.Encoding]::UTF8.GetBytes([string]$value)
            )
            [Console]::Out.WriteLine("HANDLER_VALUE:$encoded")
        }
    }
    exit 0
}
catch {
    [Console]::Error.WriteLine("HANDLER_FAILED")
    exit 90
}
'@
    $encodedHostScript = [Convert]::ToBase64String(
        [Text.Encoding]::Unicode.GetBytes($handlerHostScript)
    )
    $handlerEnvironment = @{
        PROJECT_CHECK_HANDLER_SCRIPT = [Convert]::ToBase64String(
            [Text.Encoding]::UTF8.GetBytes($Handler.ToString())
        )
        PROJECT_CHECK_HANDLER_LINE = [Convert]::ToBase64String(
            [Text.Encoding]::UTF8.GetBytes($Line)
        )
    }
    $handlerResult = Invoke-ControlledProcess `
        -FilePath (Join-Path $PSHOME "pwsh.exe") `
        -Arguments @("-NoProfile", "-NonInteractive", "-EncodedCommand", $encodedHostScript) `
        -Environment $handlerEnvironment `
        -Timeout ([timespan]::FromTicks($remainingTicks)) `
        -CancellationToken $CancellationToken

    if ($handlerResult.timedOut -or $handlerResult.cancelled) {
        return [pscustomobject]@{
            timedOut = $handlerResult.timedOut
            cancelled = $handlerResult.cancelled
            output = @()
        }
    }
    if ($handlerResult.exitCode -ne 0 -or -not [string]::IsNullOrWhiteSpace($handlerResult.stderr)) {
        throw "Handler process failed."
    }

    $output = [Collections.Generic.List[string]]::new()
    foreach ($encodedLine in @($handlerResult.stdout -split '\r?\n')) {
        if ([string]::IsNullOrWhiteSpace($encodedLine)) {
            continue
        }
        if ($encodedLine -notmatch '^HANDLER_VALUE:(?<Value>[A-Za-z0-9+/]*={0,2})$') {
            throw "Handler process returned invalid output."
        }
        $output.Add(
            [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches.Value))
        )
    }
    return [pscustomobject]@{
        timedOut = $false
        cancelled = $false
        output = @($output)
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
        [scriptblock]$StderrLineHandler,
        [scriptblock]$InternalOutputSanitizer
    )

    if (
        $null -ne $InternalOutputSanitizer -and
        ($null -ne $StdoutLineHandler -or $null -ne $StderrLineHandler)
    ) {
        throw "InternalOutputSanitizer cannot be combined with line handlers."
    }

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
                if ($null -ne $InternalOutputSanitizer) {
                    $sanitizedStreams = & $InternalOutputSanitizer @($rawStdoutLines) @($rawStderrLines)
                    if (
                        $null -eq $sanitizedStreams -or
                        $null -eq $sanitizedStreams.PSObject.Properties["stdout"] -or
                        $null -eq $sanitizedStreams.PSObject.Properties["stderr"]
                    ) {
                        throw "Internal output sanitizer returned an invalid result."
                    }
                    foreach ($safeLine in @($sanitizedStreams.stdout)) {
                        if ($null -ne $safeLine) {
                            $stdoutLines.Add(
                                (Protect-ProcessText -Text ([string]$safeLine) -Secrets $Secrets)
                            )
                        }
                    }
                    foreach ($safeLine in @($sanitizedStreams.stderr)) {
                        if ($null -ne $safeLine) {
                            $stderrLines.Add(
                                (Protect-ProcessText -Text ([string]$safeLine) -Secrets $Secrets)
                            )
                        }
                    }
                } else {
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
