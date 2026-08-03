#Requires -Version 5.1

$ErrorActionPreference = "Stop"

function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    if ($Expected -ne $Actual) {
        throw "$Message Expected '$Expected', got '$Actual'."
    }
}

$profilePath = Join-Path $HOME "Documents\WindowsPowerShell\Microsoft.PowerShell_profile.ps1"
$projectRoot = "C:\Dev\Anchor"
$command = @"
`$ErrorActionPreference = "Stop"
. "$profilePath"
Set-Location "$projectRoot"
ss -PlanOnly
if (`$global:AndroidProjectCheckLastExitCode -ne 0) {
    exit `$global:AndroidProjectCheckLastExitCode
}
cs -PlanOnly
if (`$global:AndroidProjectCheckLastExitCode -ne 0) {
    exit `$global:AndroidProjectCheckLastExitCode
}
"@

$encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
$output = & powershell.exe -NoLogo -NoProfile -EncodedCommand $encodedCommand 2>&1 | Out-String
$exitCode = $LASTEXITCODE

Assert-Equal 0 $exitCode "Windows PowerShell 5.1:n ss-komento ei reitittynyt onnistuneesti."
if ($output -notmatch "secret-scan") {
    throw "Windows PowerShell 5.1:n ss-komento ei tuottanut secret-scan-suunnitelmaa."
}
if ($output -notmatch "compose-stability") {
    throw "Windows PowerShell 5.1:n cs-komento ei tuottanut compose-stability-suunnitelmaa."
}

Write-Output "WindowsPowerShellProfile.Tests.ps1 OK"
