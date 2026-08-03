#Requires -Version 5.1

Set-StrictMode -Version Latest

$script:StateExitCodes = @{
    CLEAN = 0
    FINDINGS = 1
    ERROR = 2
    NOT_APPLICABLE = 3
    UNKNOWN = 4
}

function Test-IncludeLocalReportPaths {
    return [string]$env:ANDROID_CHECK_INCLUDE_LOCAL_PATHS -in @('1', 'true', 'yes', 'on')
}

function ConvertTo-PublicReportText {
    [CmdletBinding()]
    param(
        [AllowEmptyString()][string]$Text = '',
        [Parameter(Mandatory)][string]$ProjectRoot
    )

    if ([string]::IsNullOrEmpty($Text) -or (Test-IncludeLocalReportPaths)) {
        return $Text
    }

    $normalizedRoot = [IO.Path]::GetFullPath($ProjectRoot).TrimEnd('\', '/')
    $rootForms = @(
        $normalizedRoot.Replace('\', '\\'),
        $normalizedRoot.Replace('\', '/'),
        $normalizedRoot
    ) | Sort-Object { $_.Length } -Descending | Select-Object -Unique

    $publicText = $Text
    foreach ($rootForm in $rootForms) {
        if (-not [string]::IsNullOrWhiteSpace($rootForm)) {
            $publicText = [regex]::Replace(
                $publicText,
                [regex]::Escape($rootForm),
                '.',
                [Text.RegularExpressions.RegexOptions]::IgnoreCase
            )
        }
    }

    foreach ($pattern in @(
        '(?<=")[A-Z]:\\[^"\r\n]+',
        '(?<![A-Za-z0-9_"])[A-Z]:\\[^\s"\r\n]+',
        '(?<=")/(?:home|Users|mnt|tmp)/[^"\r\n]+',
        '(?<![A-Za-z0-9_"])/(?:home|Users|mnt|tmp)/[^\s"\r\n]+'
    )) {
        $publicText = [regex]::Replace(
            $publicText,
            $pattern,
            '<local-path>',
            [Text.RegularExpressions.RegexOptions]::IgnoreCase
        )
    }

    return $publicText
}

function Protect-CheckReportLocalPaths {
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][string]$ProjectRoot
    )

    if ((Test-IncludeLocalReportPaths) -or -not (Test-Path -LiteralPath $Directory -PathType Container)) {
        return
    }

    $textExtensions = @('.txt', '.json', '.xml', '.sarif', '.md', '.html', '.htm', '.log', '.csv')
    foreach ($file in Get-ChildItem -LiteralPath $Directory -File -Recurse) {
        if ([IO.Path]::GetExtension($file.Name).ToLowerInvariant() -notin $textExtensions) {
            continue
        }
        $content = [IO.File]::ReadAllText($file.FullName)
        $protectedContent = ConvertTo-PublicReportText -Text $content -ProjectRoot $ProjectRoot
        if ($protectedContent -cne $content) {
            [IO.File]::WriteAllText($file.FullName, $protectedContent, [Text.UTF8Encoding]::new($false))
        }
    }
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
        [int]$FindingCount = 0,
        [int]$SuppressionCount = 0,
        [int]$DiagnosticCount = 0,
        [string]$Detail = '',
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
        FindingCount = $FindingCount
        SuppressionCount = $SuppressionCount
        DiagnosticCount = $DiagnosticCount
        Detail = $Detail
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
        $lockException = $_.Exception
        while ($null -ne $lockException.InnerException) {
            $lockException = $lockException.InnerException
        }
        $nativeErrorCode = $lockException.HResult -band 0xFFFF
        if ($lockException -is [IO.IOException] -and $nativeErrorCode -in @(32, 33)) {
            throw "RUN_LOCKED: another Android check owns the project run lock."
        }
        throw "RUN_LIFECYCLE_ERROR: the project run lock could not be opened ($($lockException.GetType().Name))."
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

function Get-CompatibilityReportNamesForCommand {
    param([Parameter(Mandatory)][string]$Command)

    $dependencyReports = @(
        'dependency-verification.txt',
        'osv.txt',
        'osv.json',
        'osv-filtered.txt',
        'osv-filtered.json',
        'security-deps.txt',
        'security-deps-raw.txt',
        'dependency-check-report.json',
        'dependency-check-report.html'
    )
    $secretReports = @(
        'gitleaks.txt',
        'gitleaks.json',
        'gitleaks-history.txt',
        'gitleaks-history.json',
        'trufflehog.txt',
        'trufflehog.jsonl',
        'trufflehog-history.txt',
        'trufflehog-history.jsonl',
        'semgrep-secrets.txt',
        'semgrep-secrets.json'
    )
    $androidReports = @(
        'security-android-semgrep.txt',
        'security-android-semgrep.json',
        'mobsfscan.txt',
        'mobsfscan.json'
    )

    return @(
        switch ($Command) {
            'lint-check' {
                'code-quality-gradle.txt'
                'ktlint.txt'
                'detekt.txt'
                'lint.txt'
            }
            'build-check' { 'build.txt' }
            'test-check' { 'test.txt' }
            'android-check' { $androidReports }
            'dependency-check' { $dependencyReports }
            'secret-scan' { $secretReports }
            'deep-sec' { 'deepsec.txt' }
            'mobsf-scan' {
                'mobsfscan.txt'
                'mobsfscan.json'
            }
            'osv-scan' {
                'osv.txt'
                'osv.json'
            }
            'codeql-check' { 'codeql.txt' }
            'dependabot-check' { 'dependabot.txt' }
            'pmd-check' {
                'pmd-cpd.txt'
                'pmd-cpd-kotlin.txt'
                'pmd-cpd-java.txt'
            }
            'compose-stability' { 'compose-stability.txt' }
            'compose-rules' {
                'compose-rules.txt'
                'compose-rules-gradle.txt'
                'compose-rules-ktlint.txt'
                'compose-rules-detekt.txt'
            }
            'google-android-security' { 'google-android-security.txt' }
            'security-check' {
                $dependencyReports
                $secretReports
                $androidReports
                'semgrep-kotlin.txt'
                'semgrep-kotlin.json'
                'security-code.txt'
                'security-summary.txt'
            }
            'sentry' { 'sentry.txt' }
        }
        'runtime-error.txt'
    ) | Sort-Object -Unique
}

function ConvertTo-PublishableCheckResults {
    param(
        [Parameter(Mandatory)]$Run,
        [object[]]$Results = @()
    )

    $stagingRoot = [IO.Path]::GetFullPath($Run.StagingRoot).TrimEnd('\', '/')
    $runtimeErrorPath = Join-Path $stagingRoot 'runtime-error.txt'
    $normalized = [System.Collections.Generic.List[object]]::new()
    $validationErrors = [System.Collections.Generic.List[string]]::new()

    foreach ($result in @($Results | Where-Object { $null -ne $_ })) {
        $reasonCode = ''
        $reportFullPath = ''
        if ([string]::IsNullOrWhiteSpace([string]$result.Report)) {
            $reasonCode = 'REPORT_MISSING'
        }
        else {
            try {
                $reportFullPath = [IO.Path]::GetFullPath([string]$result.Report)
                $reportParent = [IO.Path]::GetFullPath((Split-Path -Parent $reportFullPath)).TrimEnd('\', '/')
                if ($reportParent -ne $stagingRoot) {
                    $reasonCode = 'REPORT_SCOPE_INVALID'
                }
                elseif (-not (Test-Path -LiteralPath $reportFullPath -PathType Leaf)) {
                    $reasonCode = 'REPORT_MISSING'
                }
            }
            catch {
                $reasonCode = 'REPORT_SCOPE_INVALID'
            }
        }

        if ([string]::IsNullOrWhiteSpace($reasonCode)) {
            $normalized.Add($result)
            continue
        }

        $validationErrors.Add("$reasonCode`: result '$([string]$result.Name)' has no valid current-run report evidence.")
        $normalized.Add(
            (New-SemanticCheckResult `
                -Name ([string]$result.Name) `
                -State ERROR `
                -ReasonCode $reasonCode `
                -Report $runtimeErrorPath `
                -Required ([bool]$result.Required) `
                -AdvisoryCount ([int]$result.AdvisoryCount) `
                -FindingCount ([int]$result.FindingCount) `
                -SuppressionCount ([int]$result.SuppressionCount) `
                -DiagnosticCount ([int]$result.DiagnosticCount) `
                -Detail ([string]$result.Detail) `
                -NativeExitCode $result.NativeExitCode `
                -Tool ([string]$result.Tool) `
                -ToolVersion ([string]$result.ToolVersion) `
                -Command ([string]$result.Command) `
                -Scope @($result.Scope) `
                -RunId ([string]$Run.RunId))
        )
    }

    if ($validationErrors.Count -gt 0) {
        Set-Content -LiteralPath $runtimeErrorPath -Encoding utf8 -Value @(
            'Android check publication evidence validation'
            "Run ID: $($Run.RunId)"
            @($validationErrors)
        )
    }
    return @($normalized)
}

function Test-CompatibilityArtifactName {
    param([AllowEmptyString()][string]$Name)

    if (
        [string]::IsNullOrWhiteSpace($Name) -or
        $Name -in @('.', '..') -or
        $Name -match '[\\/:]' -or
        $Name.TrimEnd(' ', '.') -ne $Name -or
        [IO.Path]::IsPathRooted($Name) -or
        [IO.Path]::GetFileName($Name) -ne $Name -or
        $Name.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0
    ) {
        return $false
    }
    return $true
}

function Get-PreviousCompatibilityArtifactNames {
    param([Parameter(Mandatory)]$Run)

    $latestPath = Join-Path $Run.ReportsRoot 'latest.json'
    if (-not (Test-Path -LiteralPath $latestPath -PathType Leaf)) {
        return @()
    }
    try {
        $latestData = Get-Content -Raw -LiteralPath $latestPath -Encoding utf8 | ConvertFrom-Json -ErrorAction Stop
        if ([string]$latestData.command -ne [string]$Run.Command) {
            return @()
        }
        $runId = [string]$latestData.runId
        if ($runId -notmatch '^[A-Za-z0-9_.-]+$') {
            return @()
        }
        $manifestPath = Join-Path (Join-Path (Join-Path $Run.ReportsRoot 'runs') $runId) 'manifest.json'
        if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
            return @()
        }
        $manifest = Get-Content -Raw -LiteralPath $manifestPath -Encoding utf8 | ConvertFrom-Json -ErrorAction Stop
        return @(
            $manifest.artifacts |
                ForEach-Object { [string]$_.name } |
                Where-Object { Test-CompatibilityArtifactName -Name $_ } |
                Sort-Object -Unique
        )
    }
    catch {
        return @()
    }
}

function Publish-CompatibilityGeneration {
    param(
        [Parameter(Mandatory)]$Run,
        [Parameter(Mandatory)][object[]]$PublishedFiles,
        [Parameter(Mandatory)][string]$LatestJson
    )

    $transactionRoot = Join-Path (Join-Path $Run.ReportsRoot '.compatibility-staging') $Run.RunId
    $newRoot = Join-Path $transactionRoot 'new'
    $backupRoot = Join-Path $transactionRoot 'backup'
    $latestPath = Join-Path $Run.ReportsRoot 'latest.json'
    $latestBackupPath = Join-Path $backupRoot 'latest.json'
    $latestExisted = Test-Path -LiteralPath $latestPath -PathType Leaf
    $targetNames = @(
        Get-CompatibilityReportNamesForCommand -Command $Run.Command
        Get-PreviousCompatibilityArtifactNames -Run $Run
        @($PublishedFiles | Select-Object -ExpandProperty Name)
    ) | Sort-Object -Unique

    New-Item -ItemType Directory -Force -Path $newRoot, $backupRoot | Out-Null
    foreach ($file in $PublishedFiles) {
        $stagedPath = Join-Path $newRoot $file.Name
        Copy-Item -LiteralPath $file.FullName -Destination $stagedPath -Force
        if (
            (Get-FileHash -LiteralPath $stagedPath -Algorithm SHA256).Hash -ne
            (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
        ) {
            throw "COMPATIBILITY_STAGE_HASH_MISMATCH"
        }
    }
    foreach ($name in $targetNames) {
        $currentPath = Join-Path $Run.ReportsRoot $name
        if (Test-Path -LiteralPath $currentPath -PathType Leaf) {
            Copy-Item -LiteralPath $currentPath -Destination (Join-Path $backupRoot $name) -Force
        }
    }
    if ($latestExisted) {
        Copy-Item -LiteralPath $latestPath -Destination $latestBackupPath -Force
    }

    $appliedCount = 0
    try {
        foreach ($name in $targetNames) {
            $destination = Join-Path $Run.ReportsRoot $name
            $newPath = Join-Path $newRoot $name
            if (Test-Path -LiteralPath $newPath -PathType Leaf) {
                $temporary = Join-Path $Run.ReportsRoot ('.{0}.{1}.tmp' -f $name, $Run.RunId)
                try {
                    Copy-Item -LiteralPath $newPath -Destination $temporary -Force
                    Move-Item -LiteralPath $temporary -Destination $destination -Force
                }
                finally {
                    if (Test-Path -LiteralPath $temporary) {
                        Remove-Item -LiteralPath $temporary -Force
                    }
                }
            }
            elseif (Test-Path -LiteralPath $destination -PathType Leaf) {
                Remove-Item -LiteralPath $destination -Force
            }

            $appliedCount++
            if (
                $Run.PSObject.Properties.Name -contains 'FailCompatibilityAfter' -and
                [int]$Run.FailCompatibilityAfter -gt 0 -and
                $appliedCount -ge [int]$Run.FailCompatibilityAfter
            ) {
                throw 'INJECTED_COMPATIBILITY_FAILURE'
            }
        }

        if (
            $Run.PSObject.Properties.Name -contains 'FailBeforeLatest' -and
            [bool]$Run.FailBeforeLatest
        ) {
            throw 'INJECTED_BEFORE_LATEST'
        }
        Set-AtomicTextFile -Path $latestPath -Content $LatestJson
    }
    catch {
        $publicationException = $_
        try {
            foreach ($name in $targetNames) {
                $destination = Join-Path $Run.ReportsRoot $name
                $backupPath = Join-Path $backupRoot $name
                if (Test-Path -LiteralPath $destination -PathType Leaf) {
                    Remove-Item -LiteralPath $destination -Force
                }
                if (Test-Path -LiteralPath $backupPath -PathType Leaf) {
                    $restoreTemporary = Join-Path $Run.ReportsRoot ('.{0}.{1}.restore.tmp' -f $name, $Run.RunId)
                    Copy-Item -LiteralPath $backupPath -Destination $restoreTemporary -Force
                    Move-Item -LiteralPath $restoreTemporary -Destination $destination -Force
                }
            }
            if (Test-Path -LiteralPath $latestPath -PathType Leaf) {
                Remove-Item -LiteralPath $latestPath -Force
            }
            if ($latestExisted) {
                Copy-Item -LiteralPath $latestBackupPath -Destination $latestPath -Force
            }
        }
        catch {
            throw "COMPATIBILITY_ROLLBACK_FAILED: $($_.Exception.Message)"
        }
        throw $publicationException
    }
    finally {
        if (Test-Path -LiteralPath $transactionRoot) {
            Remove-Item -LiteralPath $transactionRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Complete-CheckRun {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Run,
        [object[]]$Results = @(),
        [switch]$PassThru
    )

    if ($Run.Completed) {
        return
    }

    $publishableResults = @(ConvertTo-PublishableCheckResults -Run $Run -Results $Results)
    $projectRoot = Split-Path -Parent ([IO.Path]::GetFullPath($Run.ReportsRoot))
    Protect-CheckReportLocalPaths -Directory $Run.StagingRoot -ProjectRoot $projectRoot

    $completedAt = [DateTimeOffset]::Now
    $aggregateState = Get-AggregateCheckState -Results $publishableResults
    $artifacts = @(
        Get-ChildItem -LiteralPath $Run.StagingRoot -File |
            Where-Object { $_.Name -notin @('manifest.json', 'latest.json') } |
            Sort-Object Name |
            ForEach-Object {
                [ordered]@{
                    name = $_.Name
                    sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
                    sizeBytes = $_.Length
                }
            }
    )
    $manifest = [ordered]@{
        schemaVersion = 1
        runId = $Run.RunId
        projectId = $Run.ProjectId
        command = $Run.Command
        startedAt = $Run.StartedAt.ToString('o')
        completedAt = $completedAt.ToString('o')
        sourceState = if ($Run.PSObject.Properties.Name -contains 'SourceState') { $Run.SourceState } else { $null }
        state = $aggregateState
        exitCode = Get-CheckStateExitCode -State $aggregateState
        results = @(
            $publishableResults | ForEach-Object {
                $reportFullPath = [IO.Path]::GetFullPath([string]$_.Report)
                $artifact = @(
                    $artifacts |
                        Where-Object {
                            [IO.Path]::GetFullPath((Join-Path $Run.StagingRoot $_.name)) -eq $reportFullPath
                        }
                ) | Select-Object -First 1
                if ($null -eq $artifact -or [string]::IsNullOrWhiteSpace([string]$artifact.sha256)) {
                    throw "REPORT_HASH_MISSING: result '$([string]$_.Name)' has no exact artifact hash."
                }
                [ordered]@{
                    name = $_.Name
                    state = $_.State
                    exitCode = $_.ExitCode
                    reasonCode = $_.ReasonCode
                    required = $_.Required
                    advisoryCount = $_.AdvisoryCount
                    findingCount = $_.FindingCount
                    suppressionCount = $_.SuppressionCount
                    diagnosticCount = $_.DiagnosticCount
                    detail = $_.Detail
                    nativeExitCode = $_.NativeExitCode
                    tool = $_.Tool
                    toolVersion = $_.ToolVersion
                    command = $_.Command
                    scope = @($_.Scope)
                    report = [IO.Path]::GetFileName($_.Report)
                    reportSha256 = $artifact.sha256
                }
            }
        )
        artifacts = $artifacts
    }
    $manifestJson = $manifest | ConvertTo-Json -Depth 8
    Set-AtomicTextFile -Path (Join-Path $Run.StagingRoot 'manifest.json') -Content $manifestJson

    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Run.FinalRoot) | Out-Null
    Move-Item -LiteralPath $Run.StagingRoot -Destination $Run.FinalRoot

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
    $publishedFiles = @(
        Get-ChildItem -LiteralPath $Run.FinalRoot -File |
            Where-Object { $_.Name -notin @('manifest.json', 'latest.json') }
    )
    Publish-CompatibilityGeneration -Run $Run -PublishedFiles $publishedFiles -LatestJson $latest
    foreach ($result in $publishableResults) {
        $result.Report = Join-Path $Run.FinalRoot ([IO.Path]::GetFileName([string]$result.Report))
    }
    $Run.Completed = $true
    if ($PassThru) {
        return @($publishableResults)
    }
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

    try {
        $processId = $Process.Id
        if ($env:OS -eq 'Windows_NT') {
            $children = @(
                Get-CimInstance -ClassName Win32_Process -Filter "ParentProcessId = $processId" -ErrorAction SilentlyContinue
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
    catch {
        $exception = $_.Exception
        $processWasAlreadyUnavailable =
            $exception -is [InvalidOperationException] -or
            $exception.InnerException -is [InvalidOperationException]
        if (-not $processWasAlreadyUnavailable) {
            throw
        }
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
        [AllowNull()][string]$StandardInput,
        [Threading.CancellationToken]$CancellationToken = [Threading.CancellationToken]::None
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

        $completed = $false
        $timedOut = $false
        $cancelled = $false
        $waitStopwatch = [Diagnostics.Stopwatch]::StartNew()
        while (-not $completed) {
            if ($CancellationToken.IsCancellationRequested) {
                $cancelled = $true
                break
            }
            $remainingMilliseconds = ($TimeoutSeconds * 1000) - [int]$waitStopwatch.ElapsedMilliseconds
            if ($remainingMilliseconds -le 0) {
                $timedOut = $true
                break
            }
            $waitSlice = [Math]::Min(100, $remainingMilliseconds)
            $completed = $process.WaitForExit($waitSlice)
        }
        $waitStopwatch.Stop()
        if (-not $completed) {
            Stop-ManagedProcessTree -Process $process
            [void]$process.WaitForExit(10000)
        }
        $stdoutCompleted = $stdoutTask.Wait(10000)
        $stderrCompleted = $stderrTask.Wait(10000)
        $outputDrainTimedOut = -not ($stdoutCompleted -and $stderrCompleted)
        if ($outputDrainTimedOut) {
            # Parentti voi olla jo päättynyt, vaikka sen lapsi pitää perittyjä
            # stdout/stderr-kahvoja auki. Siivoa puu myös tässä tilassa.
            Stop-ManagedProcessTree -Process $process
            if (-not $stdoutCompleted) {
                $stdoutCompleted = $stdoutTask.Wait(10000)
            }
            if (-not $stderrCompleted) {
                $stderrCompleted = $stderrTask.Wait(10000)
            }
        }
        $stdout = if ($stdoutCompleted) { $stdoutTask.GetAwaiter().GetResult() } else { "" }
        $stderr = if ($stderrCompleted) { $stderrTask.GetAwaiter().GetResult() } else { "" }
        return [pscustomobject]@{
            ExitCode = if ($completed -and -not $outputDrainTimedOut) { $process.ExitCode } else { 2 }
            TimedOut = $timedOut -or $outputDrainTimedOut
            Cancelled = $cancelled
            TimeoutReason = if ($cancelled) { "CANCELLED" } elseif ($timedOut) { "PROCESS_TIMEOUT" } elseif ($outputDrainTimedOut) { "OUTPUT_DRAIN_TIMEOUT" } else { "" }
            StartedAt = $startedAt
            CompletedAt = [DateTimeOffset]::Now
            StandardOutput = $stdout
            StandardError = $stderr
        }
    }
    catch {
        Stop-ManagedProcessTree -Process $process
        throw
    }
    finally {
        try {
            # PowerShell pipeline stop (Ctrl+C) voi ohittaa catch-haaran.
            # Finally siivoaa siksi aina mahdollisen jäljellä olevan prosessipuun.
            Stop-ManagedProcessTree -Process $process
        }
        finally {
            $process.Dispose()
        }
    }
}

Export-ModuleMember -Function Get-CheckStateExitCode, New-SemanticCheckResult, Get-AggregateCheckState, Enter-CheckRun, Complete-CheckRun, Exit-CheckRun, Invoke-ManagedProcess, ConvertTo-PublicReportText
