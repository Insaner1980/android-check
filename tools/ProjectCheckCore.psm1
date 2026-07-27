#Requires -Version 7.0

Set-StrictMode -Version Latest

$coreModules = @(
    "core\ProjectCheckResult.psm1"
    "core\ControlledProcess.psm1"
)

foreach ($relativeModulePath in $coreModules) {
    Import-Module (Join-Path $PSScriptRoot $relativeModulePath) -Force -Scope Local -ErrorAction Stop
}

Export-ModuleMember -Function @(
    "Assert-ProjectCheckResult"
    "New-ProjectCheckResult"
    "Get-ProjectCheckAggregate"
    "Get-ProjectCheckTimeout"
    "Invoke-ControlledProcess"
)
