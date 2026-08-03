#Requires -Version 7.0

Set-StrictMode -Version Latest

function Resolve-ContainedPath {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$RelativePath,
        [Parameter(Mandatory)][string]$ReasonCode
    )

    if ([string]::IsNullOrWhiteSpace($RelativePath) -or [System.IO.Path]::IsPathRooted($RelativePath)) {
        throw "${ReasonCode}: path must be project-relative."
    }

    $resolvedRoot = [System.IO.Path]::GetFullPath($Root).TrimEnd([char[]]"\/") + [System.IO.Path]::DirectorySeparatorChar
    $resolvedPath = [System.IO.Path]::GetFullPath((Join-Path $Root $RelativePath))
    if (-not $resolvedPath.StartsWith($resolvedRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "${ReasonCode}: path escapes its permitted root."
    }
    return $resolvedPath
}

function Assert-PublicationNotCancelled {
    param([System.Threading.CancellationToken]$CancellationToken)

    if ($CancellationToken.IsCancellationRequested) {
        throw "CANCELLED: run publication was cancelled."
    }
}

function Write-DurableAtomicTextFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Content,
        [Parameter(Mandatory)][string]$RunId
    )

    $temporaryPath = "$Path.tmp.$RunId"
    $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($Content)
    $stream = [System.IO.FileStream]::new(
        $temporaryPath,
        [System.IO.FileMode]::Create,
        [System.IO.FileAccess]::Write,
        [System.IO.FileShare]::None,
        4096,
        [System.IO.FileOptions]::WriteThrough
    )
    try {
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
    }
    finally {
        $stream.Dispose()
    }
    [System.IO.File]::Move($temporaryPath, $Path, $true)
}

function Write-PublicationJournal {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$Journal
    )

    Write-DurableAtomicTextFile `
        -Path $Path `
        -Content ($Journal | ConvertTo-Json -Depth 20) `
        -RunId ([string]$Journal.runId)
}

function Get-JournalProperty {
    param(
        [Parameter(Mandatory)]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) {
        throw "REPORT_INVALID: publication journal is missing '$Name'."
    }
    return $property.Value
}

function New-PublicationRecoveryException {
    param(
        [Parameter(Mandatory)]$Journal,
        [Parameter(Mandatory)][System.Exception]$RecoveryError,
        [string]$PrimaryErrorMessage
    )

    if ([string]::IsNullOrWhiteSpace($PrimaryErrorMessage) -and $null -ne $Journal.PSObject.Properties["originalError"]) {
        $PrimaryErrorMessage = [string]$Journal.originalError
    }
    if ([string]::IsNullOrWhiteSpace($PrimaryErrorMessage)) {
        $PrimaryErrorMessage = "PUBLICATION_INTERRUPTED: incomplete compatibility publication"
    }

    $exception = [System.IO.IOException]::new(
        "$PrimaryErrorMessage (publication recovery pending: $($RecoveryError.Message))",
        $RecoveryError
    )
    $exception.Data["primaryError"] = $PrimaryErrorMessage
    $exception.Data["recoveryError"] = $RecoveryError.Message
    return $exception
}

function Restore-InterruptedPublication {
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [Parameter(Mandatory)][string]$ReportsDirectory,
        [Parameter(Mandatory)][string]$JournalPath,
        [string]$PrimaryErrorMessage
    )

    if (-not (Test-Path -LiteralPath $JournalPath -PathType Leaf)) {
        return
    }

    $journal = $null
    try {
        $journal = Get-Content -Raw -LiteralPath $JournalPath -Encoding utf8 | ConvertFrom-Json -Depth 20 -ErrorAction Stop
        if ([int](Get-JournalProperty -InputObject $journal -Name "schemaVersion") -ne 1) {
            throw "REPORT_INVALID: unsupported publication journal schemaVersion."
        }
        $runId = [string](Get-JournalProperty -InputObject $journal -Name "runId")
        if ([string]::IsNullOrWhiteSpace($runId)) {
            throw "REPORT_INVALID: publication journal runId is empty."
        }
        $records = @((Get-JournalProperty -InputObject $journal -Name "records"))

        $latestRunId = $null
        $latestPath = Join-Path $ReportsDirectory "latest.json"
        if (Test-Path -LiteralPath $latestPath -PathType Leaf) {
            try {
                $latestRunId = [string]((Get-Content -Raw -LiteralPath $latestPath -Encoding utf8 | ConvertFrom-Json -ErrorAction Stop).runId)
            }
            catch {
                $latestRunId = $null
            }
        }
        $publicationCommitted = $latestRunId -ceq $runId

        foreach ($record in $records) {
            $destination = Resolve-ContainedPath `
                -Root $ProjectRoot `
                -RelativePath ([string](Get-JournalProperty -InputObject $record -Name "destination")) `
                -ReasonCode "REPORT_INVALID"
            $temporary = Resolve-ContainedPath `
                -Root $ProjectRoot `
                -RelativePath ([string](Get-JournalProperty -InputObject $record -Name "temporary")) `
                -ReasonCode "REPORT_INVALID"
            $backup = Resolve-ContainedPath `
                -Root $ProjectRoot `
                -RelativePath ([string](Get-JournalProperty -InputObject $record -Name "backup")) `
                -ReasonCode "REPORT_INVALID"
            $rollbackDiscard = "$backup.rollback-discard"
            if ((Split-Path -Parent $destination) -ne $ReportsDirectory) {
                throw "REPORT_INVALID: publication journal destination is not a flat report."
            }

            $restored = $null -ne $record.PSObject.Properties["restored"] -and [bool]$record.restored
            if (-not $publicationCommitted -and -not $restored) {
                $hadOriginal = [bool](Get-JournalProperty -InputObject $record -Name "hadOriginal")
                if ($hadOriginal) {
                    if ([System.IO.File]::Exists($backup)) {
                        if ([System.IO.File]::Exists($destination)) {
                            [System.IO.File]::Replace($backup, $destination, $rollbackDiscard, $true)
                        } else {
                            [System.IO.File]::Move($backup, $destination)
                        }
                    } elseif (-not [System.IO.File]::Exists($destination)) {
                        throw "REPORT_MISSING: publication recovery has neither the prior flat nor its backup."
                    }
                } elseif ([System.IO.File]::Exists($destination)) {
                    [System.IO.File]::Delete($destination)
                }

                if ($null -eq $record.PSObject.Properties["restored"]) {
                    Add-Member -InputObject $record -NotePropertyName "restored" -NotePropertyValue $true
                } else {
                    $record.restored = $true
                }
                Write-PublicationJournal -Path $JournalPath -Journal $journal
            }

            if ([System.IO.File]::Exists($temporary)) {
                [System.IO.File]::Delete($temporary)
            }
            if ($publicationCommitted -and [System.IO.File]::Exists($backup)) {
                [System.IO.File]::Delete($backup)
            }
            if ([System.IO.File]::Exists($rollbackDiscard)) {
                [System.IO.File]::Delete($rollbackDiscard)
            }
        }

        [System.IO.File]::Delete($JournalPath)
    }
    catch {
        if ($null -eq $journal) {
            $journal = [pscustomobject]@{}
        }
        throw (New-PublicationRecoveryException `
            -Journal $journal `
            -RecoveryError $_.Exception `
            -PrimaryErrorMessage $PrimaryErrorMessage)
    }
}

function Enter-ProjectCheckRun {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectRoot
    )

    $resolvedProjectRoot = (Resolve-Path -LiteralPath $ProjectRoot -ErrorAction Stop).Path
    $reportsDirectory = Join-Path $resolvedProjectRoot "reports"
    $stagingRoot = Join-Path $reportsDirectory ".staging"
    $runsDirectory = Join-Path $reportsDirectory "runs"
    New-Item -ItemType Directory -Path $reportsDirectory -Force | Out-Null

    $lockPath = Join-Path $reportsDirectory ".project-check.run.lock"
    try {
        $lockStream = [System.IO.File]::Open(
            $lockPath,
            [System.IO.FileMode]::OpenOrCreate,
            [System.IO.FileAccess]::ReadWrite,
            [System.IO.FileShare]::None
        )
    }
    catch [System.IO.IOException] {
        throw "RUN_LOCKED: another project check run is active for '$resolvedProjectRoot'."
    }

    try {
        $publicationJournalPath = Join-Path $reportsDirectory ".publication-journal.json"
        Restore-InterruptedPublication `
            -ProjectRoot $resolvedProjectRoot `
            -ReportsDirectory $reportsDirectory `
            -JournalPath $publicationJournalPath

        $runId = "{0}-{1}" -f [datetime]::UtcNow.ToString("yyyyMMddTHHmmssfffZ"), [guid]::NewGuid().ToString("N")
        New-Item -ItemType Directory -Path $stagingRoot -Force | Out-Null
        New-Item -ItemType Directory -Path $runsDirectory -Force | Out-Null
        $stagingDirectory = Join-Path $stagingRoot $runId
        New-Item -ItemType Directory -Path $stagingDirectory -ErrorAction Stop | Out-Null

        $lockStream.SetLength(0)
        $lockWriter = [System.IO.StreamWriter]::new($lockStream, [System.Text.UTF8Encoding]::new($false), 1024, $true)
        try {
            $lockWriter.Write($runId)
            $lockWriter.Flush()
            $lockStream.Flush($true)
        }
        finally {
            $lockWriter.Dispose()
        }

        return [pscustomobject][ordered]@{
            projectRoot = $resolvedProjectRoot
            reportsDirectory = $reportsDirectory
            stagingRoot = $stagingRoot
            stagingDirectory = $stagingDirectory
            runsDirectory = $runsDirectory
            latestPath = Join-Path $reportsDirectory "latest.json"
            publicationJournalPath = $publicationJournalPath
            lockPath = $lockPath
            lockStream = $lockStream
            lockReleased = $false
            runId = $runId
            startedAt = [datetimeoffset]::UtcNow
        }
    }
    catch {
        $lockStream.Dispose()
        throw
    }
}

function Stop-ProjectCheckRun {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Context
    )

    if (-not [bool]$Context.lockReleased) {
        $Context.lockStream.Dispose()
        $Context.lockReleased = $true
    }
}

function Remove-CurrentStagingDirectory {
    param([Parameter(Mandatory)]$Context)

    if (-not (Test-Path -LiteralPath $Context.stagingDirectory)) {
        return
    }

    $resolvedStagingRoot = [System.IO.Path]::GetFullPath($Context.stagingRoot).TrimEnd([char[]]"\/") + [System.IO.Path]::DirectorySeparatorChar
    $resolvedCurrent = (Resolve-Path -LiteralPath $Context.stagingDirectory).Path
    if (-not $resolvedCurrent.StartsWith($resolvedStagingRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "REPORT_INVALID: current staging directory escapes the staging root."
    }
    Remove-Item -LiteralPath $resolvedCurrent -Recurse -Force
}

function Get-RequiredArtifactProperty {
    param(
        [Parameter(Mandatory)]$Artifact,
        [Parameter(Mandatory)][string]$Name
    )

    $property = $Artifact.PSObject.Properties[$Name]
    if ($null -eq $property) {
        throw "REPORT_INVALID: artifact is missing '$Name'."
    }
    return $property.Value
}

function Test-RunArtifact {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)]$Artifact
    )

    $relativePath = [string](Get-RequiredArtifactProperty -Artifact $Artifact -Name "path")
    $required = [bool](Get-RequiredArtifactProperty -Artifact $Artifact -Name "required")
    $format = [string](Get-RequiredArtifactProperty -Artifact $Artifact -Name "format")
    $artifactPath = Resolve-ContainedPath -Root $Context.stagingDirectory -RelativePath $relativePath -ReasonCode "REPORT_INVALID"

    if (-not (Test-Path -LiteralPath $artifactPath -PathType Leaf)) {
        if ($required) {
            throw "REPORT_MISSING: required artifact '$relativePath' is missing."
        }
        return $null
    }

    try {
        $generatedAt = [datetimeoffset](Get-RequiredArtifactProperty -Artifact $Artifact -Name "generatedAt")
    }
    catch {
        throw "REPORT_INVALID: artifact '$relativePath' has an invalid generatedAt value."
    }
    $freshnessBoundary = ([datetimeoffset]$Context.startedAt).AddSeconds(-1)
    $fileTimestamp = [datetimeoffset](Get-Item -LiteralPath $artifactPath).LastWriteTimeUtc
    if ($generatedAt -lt $freshnessBoundary -or $fileTimestamp -lt $freshnessBoundary) {
        throw "REPORT_STALE: artifact '$relativePath' predates the current run."
    }

    $toolVersion = [string](Get-RequiredArtifactProperty -Artifact $Artifact -Name "toolVersion")
    $expectedToolVersion = [string](Get-RequiredArtifactProperty -Artifact $Artifact -Name "expectedToolVersion")
    if ([string]::IsNullOrWhiteSpace($toolVersion) -or $toolVersion -cne $expectedToolVersion) {
        throw "TOOL_VERSION_MISMATCH: artifact '$relativePath' was produced by '$toolVersion', expected '$expectedToolVersion'."
    }

    $coverage = @((Get-RequiredArtifactProperty -Artifact $Artifact -Name "coverage"))
    $expectedCoverage = @((Get-RequiredArtifactProperty -Artifact $Artifact -Name "expectedCoverage"))
    foreach ($scope in $expectedCoverage) {
        if ([string]$scope -notin @($coverage | ForEach-Object { [string]$_ })) {
            throw "SCOPE_DRIFT: artifact '$relativePath' does not cover '$scope'."
        }
    }

    switch ($format) {
        "json" {
            try {
                Get-Content -Raw -LiteralPath $artifactPath -Encoding utf8 | ConvertFrom-Json -ErrorAction Stop | Out-Null
            }
            catch {
                throw "REPORT_INVALID: artifact '$relativePath' is not valid JSON."
            }
        }
        "text" {
            if ((Get-Item -LiteralPath $artifactPath).Length -eq 0) {
                throw "REPORT_INVALID: artifact '$relativePath' is empty."
            }
        }
        default {
            throw "REPORT_INVALID: artifact '$relativePath' declares unsupported format '$format'."
        }
    }

    $compatibilityPath = $null
    if ($null -ne $Artifact.PSObject.Properties["compatibilityPath"]) {
        $compatibilityRelative = [string]$Artifact.compatibilityPath
        $compatibilityPath = Resolve-ContainedPath -Root $Context.projectRoot -RelativePath $compatibilityRelative -ReasonCode "REPORT_INVALID"
        $compatibilityParent = Split-Path -Parent $compatibilityPath
        if ($compatibilityParent -ne $Context.reportsDirectory) {
            throw "REPORT_INVALID: compatibility files must use existing flat names under reports."
        }
    }

    return [pscustomobject]@{
        relativePath = $relativePath
        stagedPath = $artifactPath
        compatibilityPath = $compatibilityPath
    }
}

function Write-AtomicTextFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Content,
        [Parameter(Mandatory)][string]$RunId
    )

    $temporaryPath = "$Path.tmp.$RunId"
    [System.IO.File]::WriteAllText($temporaryPath, $Content, [System.Text.UTF8Encoding]::new($false))
    [System.IO.File]::Move($temporaryPath, $Path, $true)
}

function Publish-ProjectCheckRun {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)]$Manifest,
        [System.Threading.CancellationToken]$CancellationToken = [System.Threading.CancellationToken]::None
    )

    $compatibilityRecords = [System.Collections.Generic.List[object]]::new()
    $journalDocument = $null
    try {
        Assert-PublicationNotCancelled -CancellationToken $CancellationToken
        if ([int]$Manifest.schemaVersion -ne 1) {
            throw "REPORT_INVALID: unsupported run manifest schemaVersion."
        }
        if ([string]$Manifest.runId -cne [string]$Context.runId) {
            throw "REPORT_INVALID: run manifest runId does not match the active run."
        }
        if ($null -eq $Manifest.PSObject.Properties["artifacts"] -or @($Manifest.artifacts).Count -eq 0) {
            throw "REPORT_INVALID: run manifest must declare artifacts."
        }

        $validatedArtifacts = @()
        $seenPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $seenCompatibilityPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($artifact in @($Manifest.artifacts)) {
            Assert-PublicationNotCancelled -CancellationToken $CancellationToken
            $record = Test-RunArtifact -Context $Context -Artifact $artifact
            if ($null -eq $record) {
                continue
            }
            if (-not $seenPaths.Add($record.relativePath)) {
                throw "REPORT_INVALID: duplicate artifact path '$($record.relativePath)'."
            }
            if ($null -ne $record.compatibilityPath -and -not $seenCompatibilityPaths.Add($record.compatibilityPath)) {
                throw "REPORT_INVALID: duplicate compatibility path '$($record.compatibilityPath)'."
            }
            $validatedArtifacts += $record
        }

        $publishedManifest = $Manifest | ConvertTo-Json -Depth 100 | ConvertFrom-Json
        for ($index = 0; $index -lt @($publishedManifest.artifacts).Count; $index++) {
            $relativeArtifactPath = [string]$publishedManifest.artifacts[$index].path
            $publishedManifest.artifacts[$index].path = "reports/runs/$($Context.runId)/$($relativeArtifactPath.Replace('\', '/'))"
        }
        if ($null -eq $publishedManifest.PSObject.Properties["startedAt"]) {
            Add-Member -InputObject $publishedManifest -NotePropertyName "startedAt" -NotePropertyValue $Context.startedAt
        }
        if ($null -eq $publishedManifest.PSObject.Properties["completedAt"]) {
            Add-Member -InputObject $publishedManifest -NotePropertyName "completedAt" -NotePropertyValue ([datetimeoffset]::UtcNow)
        }
        $manifestJson = $publishedManifest | ConvertTo-Json -Depth 100
        Write-AtomicTextFile -Path (Join-Path $Context.stagingDirectory "manifest.json") -Content $manifestJson -RunId $Context.runId

        Assert-PublicationNotCancelled -CancellationToken $CancellationToken
        $completedDirectory = Join-Path $Context.runsDirectory $Context.runId
        if (Test-Path -LiteralPath $completedDirectory) {
            throw "REPORT_INVALID: completed run directory already exists."
        }
        [System.IO.Directory]::Move($Context.stagingDirectory, $completedDirectory)

        foreach ($record in $validatedArtifacts | Where-Object { $null -ne $_.compatibilityPath }) {
            $sourcePath = Join-Path $completedDirectory $record.relativePath
            $temporaryPath = "$($record.compatibilityPath).tmp.$($Context.runId)"
            $backupPath = "$($record.compatibilityPath).backup.$($Context.runId)"
            [System.IO.File]::Copy($sourcePath, $temporaryPath, $true)
            $journalRecord = [pscustomobject][ordered]@{
                destination = [System.IO.Path]::GetRelativePath($Context.projectRoot, $record.compatibilityPath).Replace("\", "/")
                temporary = [System.IO.Path]::GetRelativePath($Context.projectRoot, $temporaryPath).Replace("\", "/")
                backup = [System.IO.Path]::GetRelativePath($Context.projectRoot, $backupPath).Replace("\", "/")
                hadOriginal = [System.IO.File]::Exists($record.compatibilityPath)
                replaced = $false
                restored = $false
            }
            $compatibilityRecords.Add([pscustomobject]@{
                destination = $record.compatibilityPath
                temporary = $temporaryPath
                backup = $backupPath
                hadOriginal = $journalRecord.hadOriginal
                replaced = $false
                journalRecord = $journalRecord
            })
        }

        if ($compatibilityRecords.Count -gt 0) {
            $journalDocument = [pscustomobject][ordered]@{
                schemaVersion = 1
                runId = $Context.runId
                originalError = ""
                records = @($compatibilityRecords | ForEach-Object { $_.journalRecord })
            }
            Write-PublicationJournal -Path $Context.publicationJournalPath -Journal $journalDocument
        }

        foreach ($record in $compatibilityRecords) {
            Assert-PublicationNotCancelled -CancellationToken $CancellationToken
            if ($record.hadOriginal) {
                [System.IO.File]::Replace($record.temporary, $record.destination, $record.backup, $true)
            } else {
                [System.IO.File]::Move($record.temporary, $record.destination)
            }
            $record.replaced = $true
            $record.journalRecord.replaced = $true
            Write-PublicationJournal -Path $Context.publicationJournalPath -Journal $journalDocument
        }

        Assert-PublicationNotCancelled -CancellationToken $CancellationToken
        $latest = [ordered]@{
            schemaVersion = 1
            runId = $Context.runId
            manifest = "reports/runs/$($Context.runId)/manifest.json"
            publishedAt = [datetimeoffset]::UtcNow
        }
        Write-AtomicTextFile -Path $Context.latestPath -Content ($latest | ConvertTo-Json) -RunId $Context.runId

        if ($null -ne $journalDocument) {
            try {
                Restore-InterruptedPublication `
                    -ProjectRoot $Context.projectRoot `
                    -ReportsDirectory $Context.reportsDirectory `
                    -JournalPath $Context.publicationJournalPath
            }
            catch {
                # Julkaisu on jo commitattu latest-osoittimella. Journalin
                # säilyttäminen antaa seuraavan ajon viimeistellä siivouksen.
            }
        }

        return [pscustomobject]@{
            state = "PUBLISHED"
            runId = $Context.runId
            completedDirectory = $completedDirectory
            latestPath = $Context.latestPath
        }
    }
    catch {
        $publicationError = $_.Exception
        $recoveryError = $null
        if ($null -ne $journalDocument) {
            $journalDocument.originalError = $publicationError.Message
            try {
                Write-PublicationJournal -Path $Context.publicationJournalPath -Journal $journalDocument
            }
            catch {
                $publicationError.Data["journalWriteError"] = $_.Exception.Message
            }
            try {
                Restore-InterruptedPublication `
                    -ProjectRoot $Context.projectRoot `
                    -ReportsDirectory $Context.reportsDirectory `
                    -JournalPath $Context.publicationJournalPath `
                    -PrimaryErrorMessage $publicationError.Message
            }
            catch {
                $recoveryError = $_.Exception
            }
        } else {
            foreach ($record in $compatibilityRecords) {
                if ([System.IO.File]::Exists($record.temporary)) {
                    try {
                        [System.IO.File]::Delete($record.temporary)
                    }
                    catch {
                        $publicationError.Data["temporaryCleanupError"] = $_.Exception.Message
                    }
                }
            }
        }

        try {
            Remove-CurrentStagingDirectory -Context $Context
        }
        catch {
            $publicationError.Data["stagingCleanupError"] = $_.Exception.Message
        }
        if ($null -ne $recoveryError) {
            throw $recoveryError
        }
        throw $publicationError
    }
    finally {
        Stop-ProjectCheckRun -Context $Context
    }
}

Export-ModuleMember -Function @(
    "Enter-ProjectCheckRun"
    "Stop-ProjectCheckRun"
    "Publish-ProjectCheckRun"
)
