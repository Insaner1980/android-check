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
        [string[]]$Secrets = @()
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
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()

        while (-not $process.HasExited) {
            if ($CancellationToken.IsCancellationRequested) {
                $cancelled = $true
                Stop-ProcessTree -Process $process
                $terminationVerified = $process.HasExited
                break
            }
            if ($stopwatch.Elapsed -ge $Timeout) {
                $timedOut = $true
                Stop-ProcessTree -Process $process
                $terminationVerified = $process.HasExited
                break
            }
            Start-Sleep -Milliseconds 20
        }

        if (-not $timedOut -and -not $cancelled) {
            $process.WaitForExit()
            $terminationVerified = $process.HasExited
        }

        $stdout = Protect-ProcessText -Text $stdoutTask.GetAwaiter().GetResult() -Secrets $Secrets
        $stderr = Protect-ProcessText -Text $stderrTask.GetAwaiter().GetResult() -Secrets $Secrets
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
