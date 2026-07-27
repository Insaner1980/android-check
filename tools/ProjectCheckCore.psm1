#Requires -Version 7.0

Set-StrictMode -Version Latest

$coreModules = @(
    "core\ProjectCheckResult.psm1"
    "core\ControlledProcess.psm1"
    "core\RunLifecycle.psm1"
    "core\ProjectCheckConfiguration.psm1"
)

foreach ($relativeModulePath in $coreModules) {
    Import-Module (Join-Path $PSScriptRoot $relativeModulePath) -Force -Scope Local -ErrorAction Stop
}

Import-Module (Join-Path $PSScriptRoot "ProjectCheckManifestEngine.psm1") -Force -Scope Local -ErrorAction Stop

Export-ModuleMember -Function @(
    "Assert-ProjectCheckResult"
    "New-ProjectCheckResult"
    "Get-ProjectCheckAggregate"
    "Get-ProjectCheckTimeout"
    "Invoke-ControlledProcess"
    "Enter-ProjectCheckRun"
    "Stop-ProjectCheckRun"
    "Publish-ProjectCheckRun"
    "Import-ProjectCheckToolLock"
    "Import-AndroidCheckManifest"
    "Import-ProjectCheckExceptions"
    "Import-ProjectCheckConfiguration"
    "Test-LockedPathToolVersion"
    "Resolve-AndroidCheckProject"
    "Get-GradleSettingsModel"
    "Test-AndroidManifestScope"
    "New-AndroidCheckExecutionContext"
    "Get-AndroidManifestPhasePlan"
    "Invoke-AndroidManifestPhase"
)
