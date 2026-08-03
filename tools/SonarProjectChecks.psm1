Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$runtimeModulePath = Join-Path $PSScriptRoot 'CheckRuntime.psm1'
Import-Module $runtimeModulePath -Force

function Assert-SonarIssuesResponse {
    param([Parameter(Mandatory)]$Data)

    if ($null -eq $Data -or $Data -isnot [pscustomobject]) {
        throw 'SONAR_ISSUES_REPORT_INVALID'
    }
    $propertyNames = @($Data.PSObject.Properties.Name)
    if ("total" -notin $propertyNames -or "issues" -notin $propertyNames) {
        throw 'SONAR_ISSUES_REPORT_INVALID'
    }
    if (
        $Data.total -is [string] -or
        $Data.total -is [double] -or
        $Data.total -is [single] -or
        $Data.total -is [decimal]
    ) {
        throw 'SONAR_ISSUES_REPORT_INVALID'
    }
    $total = 0L
    if (
        -not [long]::TryParse(
            [string]$Data.total,
            [Globalization.NumberStyles]::Integer,
            [Globalization.CultureInfo]::InvariantCulture,
            [ref]$total
        ) -or
        $total -lt 0 -or
        $Data.issues -isnot [System.Array] -or
        @($Data.issues).Count -ne $total
    ) {
        throw 'SONAR_ISSUES_REPORT_INVALID'
    }
    foreach ($issue in @($Data.issues)) {
        if (
            $null -eq $issue -or
            $issue -isnot [pscustomobject] -or
            $issue.PSObject.Properties.Name -notcontains "key" -or
            [string]::IsNullOrWhiteSpace([string]$issue.key)
        ) {
            throw 'SONAR_ISSUES_REPORT_INVALID'
        }
    }
}

function Invoke-SonarIssueExport {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Executable,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory)][string]$WorkingDirectory,
        [Parameter(Mandatory)][string]$ReportPath,
        [hashtable]$Environment = @{},
        [ValidateRange(1, 3600)][int]$TimeoutSeconds = 300
    )

    $reportDirectory = Split-Path -Parent $ReportPath
    if ([string]::IsNullOrWhiteSpace($reportDirectory)) {
        throw 'SONAR_ISSUES_REPORT_PATH_INVALID'
    }
    New-Item -ItemType Directory -Force -Path $reportDirectory | Out-Null
    if (Test-Path -LiteralPath $ReportPath) {
        Remove-Item -LiteralPath $ReportPath -Force
    }

    $temporaryReportPath = Join-Path $reportDirectory ".$([IO.Path]::GetFileName($ReportPath)).$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        $processResult =
            Invoke-ManagedProcess `
                -Executable $Executable `
                -Arguments $Arguments `
                -WorkingDirectory $WorkingDirectory `
                -Environment $Environment `
                -TimeoutSeconds $TimeoutSeconds

        if ($processResult.TimedOut) {
            throw 'SONAR_ISSUES_TIMEOUT'
        }
        if ($processResult.ExitCode -ne 0) {
            throw "SONAR_ISSUES_TOOL_ERROR: exit $($processResult.ExitCode)"
        }
        if ([string]::IsNullOrWhiteSpace($processResult.StandardOutput)) {
            throw 'SONAR_ISSUES_REPORT_EMPTY'
        }

        try {
            $data = $processResult.StandardOutput | ConvertFrom-Json -ErrorAction Stop
            Assert-SonarIssuesResponse -Data $data
        }
        catch {
            throw 'SONAR_ISSUES_REPORT_INVALID'
        }

        [IO.File]::WriteAllText(
            $temporaryReportPath,
            $processResult.StandardOutput,
            [Text.UTF8Encoding]::new($false)
        )
        [IO.File]::Move($temporaryReportPath, $ReportPath)

        return [pscustomobject]@{
            ExitCode = 0
            ReportPath = $ReportPath
            StartedAt = $processResult.StartedAt
            CompletedAt = $processResult.CompletedAt
        }
    }
    finally {
        if (Test-Path -LiteralPath $temporaryReportPath) {
            Remove-Item -LiteralPath $temporaryReportPath -Force
        }
    }
}

Export-ModuleMember -Function Invoke-SonarIssueExport
