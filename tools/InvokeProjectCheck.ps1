#Requires -Version 5.1

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$ProjectCheckCommand,

    [string]$Root = (Get-Location).Path,
    [AllowNull()][AllowEmptyString()][string]$ProjectId,
    [switch]$ResolveOnly,
    [switch]$PlanOnly,
    [Alias("List")]
    [switch]$ListOnly,
    [switch]$Full,
    [switch]$Fresh,
    [switch]$WithoutDeps,
    [switch]$InitVerification,
    [switch]$EnsureConfig,
    [switch]$CurrentCommit,
    [switch]$Scan,
    [switch]$Report,
    [switch]$ReportCustom,
    [switch]$Revalidate,
    [switch]$History,
    [AllowNull()][AllowEmptyString()][string]$CommitRange,
    [switch]$AllowExternalAI,
    [AllowNull()][AllowEmptyString()][string]$Provider,
    [string]$ExternalAIDataScope,
    [string]$ExternalAICostEstimate,
    [string]$ExternalAIRetentionPolicy
)

$modulePath = Join-Path $PSScriptRoot "AndroidProjectChecks.psm1"
Import-Module $modulePath -Force -ErrorAction Stop

$invokeParams = @{}
foreach ($entry in $PSBoundParameters.GetEnumerator()) {
    if ($entry.Key -ne "ProjectCheckCommand") {
        $invokeParams[$entry.Key] = $entry.Value
    }
}

Invoke-AndroidProjectCheck -Command $ProjectCheckCommand @invokeParams

$exitCode = if ($null -ne $global:AndroidProjectCheckLastExitCode) {
    [int]$global:AndroidProjectCheckLastExitCode
} else {
    0
}

exit $exitCode
