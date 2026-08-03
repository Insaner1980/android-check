#Requires -Version 5.1

$ErrorActionPreference = "Stop"

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) {
        throw $Message
    }
}

function Assert-DelegatesToCanonicalSecurityCheck {
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [switch]$RequirePowerShellCompatibilityWrapper
    )

    $canonicalWrapper = Join-Path $ProjectRoot "tools\sc.ps1"
    $bashWrapper = Join-Path $ProjectRoot "scripts\security-check.sh"
    $bashFullWrapper = Join-Path $ProjectRoot "scripts\security-check-full.sh"
    Assert-True (Test-Path -LiteralPath $canonicalWrapper -PathType Leaf) "Canonical tools/sc.ps1 missing: $ProjectRoot"
    Assert-True (Test-Path -LiteralPath $bashWrapper -PathType Leaf) "Compatibility bash wrapper missing: $ProjectRoot"
    Assert-True (Test-Path -LiteralPath $bashFullWrapper -PathType Leaf) "Full compatibility bash wrapper missing: $ProjectRoot"

    $canonicalText = Get-Content -Raw -LiteralPath $canonicalWrapper
    $bashText = Get-Content -Raw -LiteralPath $bashWrapper
    $bashFullText = Get-Content -Raw -LiteralPath $bashFullWrapper
    Assert-True ($canonicalText -match 'ProjectCheckCommand\s*=\s*["'']security-check["'']') "Canonical wrapper command is incorrect: $ProjectRoot"
    Assert-True ($canonicalText -match 'InvokeProjectCheck\.ps1') "Canonical wrapper does not delegate to Android-check: $ProjectRoot"
    Assert-True ($bashText -match 'tools/sc\.ps1') "Bash wrapper does not delegate to tools/sc.ps1: $ProjectRoot"
    Assert-True ($bashText -match 'SECURITY_CHECK_ARGUMENT_UNSUPPORTED') "Unknown bash arguments do not fail closed: $ProjectRoot"
    Assert-True ($bashText -match 'SECURITY_CHECK_POWERSHELL_MISSING') "Missing PowerShell does not fail closed: $ProjectRoot"
    Assert-True ($bashText -notmatch '(?i)semgrep\s+(scan|ci)') "Bash wrapper still contains a separate Semgrep implementation: $ProjectRoot"
    Assert-True ($bashText -notmatch '(?i)(dependency-check|dependencyCheckAnalyze)\s') "Bash wrapper still contains a separate dependency-check implementation: $ProjectRoot"
    Assert-True ($bashFullText -match 'DEPENDENCY_CHECK_AUTO_UPDATE="\$\{DEPENDENCY_CHECK_AUTO_UPDATE:-true\}"') "Full bash wrapper must default to a fresh Dependency-Check database while preserving an explicit override: $ProjectRoot"
    Assert-True ($bashFullText -notmatch 'DEPENDENCY_CHECK_AUTO_UPDATE="\$\{DEPENDENCY_CHECK_AUTO_UPDATE:-false\}"') "Full bash wrapper must not silently default to stale Dependency-Check data: $ProjectRoot"

    if ($RequirePowerShellCompatibilityWrapper) {
        $powershellWrapper = Join-Path $ProjectRoot "scripts\security-check.ps1"
        Assert-True (Test-Path -LiteralPath $powershellWrapper -PathType Leaf) "Compatibility PowerShell wrapper missing: $ProjectRoot"
        $powershellText = Get-Content -Raw -LiteralPath $powershellWrapper
        Assert-True ($powershellText -match 'tools\\sc\.ps1') "Compatibility PowerShell wrapper does not delegate to tools/sc.ps1: $ProjectRoot"
        Assert-True ($powershellText -notmatch '(?i)Invoke-Semgrep|Invoke-DependencyCheck') "Compatibility PowerShell wrapper still contains a separate scanner implementation: $ProjectRoot"
    }
}

$projects = @(
    @{ Root = "C:\Dev\dBcheck"; PowerShellCompatibility = $true },
    @{ Root = "C:\Dev\KnitTools"; PowerShellCompatibility = $false }
)

foreach ($project in $projects) {
    Assert-DelegatesToCanonicalSecurityCheck `
        -ProjectRoot $project.Root `
        -RequirePowerShellCompatibilityWrapper:$project.PowerShellCompatibility
}

$bash = Get-Command bash -ErrorAction SilentlyContinue
if ($null -ne $bash) {
    $bashFiles = @(
        "C:\Dev\dBcheck\scripts\security-check.sh",
        "C:\Dev\dBcheck\scripts\security-check-full.sh",
        "C:\Dev\dBcheck\scripts\security-check-deps-init.sh",
        "C:\Dev\KnitTools\scripts\security-check.sh",
        "C:\Dev\KnitTools\scripts\security-check-full.sh",
        "C:\Dev\KnitTools\scripts\security-check-deps-init.sh",
        "C:\Dev\KnitTools\scripts\security-check-global.sh",
        "C:\Dev\KnitTools\scripts\security-check-full-global.sh",
        "C:\Dev\KnitTools\scripts\sc-global.sh",
        "C:\Dev\KnitTools\scripts\sc-full-global.sh"
    )
    foreach ($bashFile in $bashFiles) {
        Get-Content -Raw -LiteralPath $bashFile | & $bash.Source -n
        Assert-True ($LASTEXITCODE -eq 0) "Bash syntax failed: $bashFile"
    }
}

Write-Output "LegacySecurityEntrypoints.Tests.ps1 OK"
