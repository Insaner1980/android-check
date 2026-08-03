$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

function Assert-ThrowsLike {
    param(
        [Parameter(Mandatory)][scriptblock]$Action,
        [Parameter(Mandatory)][string]$Pattern,
        [Parameter(Mandatory)][string]$Message
    )
    try {
        & $Action
    }
    catch {
        if ($_.Exception.Message -match $Pattern) {
            return
        }
        throw "$Message Actual: $($_.Exception.Message)"
    }
    throw $Message
}

$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root "tools\AndroidProjectChecks.psm1") -Force
$module = Get-Module AndroidProjectChecks
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("android-check-exceptions-" + [guid]::NewGuid().ToString("N"))

function Write-Registry {
    param(
        [string]$Expires = "2099-12-31",
        [string]$Scope = "src/main/Example.kt rule",
        [string]$Selector = "EXAMPLE_RULE",
        [string]$Tool = "fixture",
        [string]$Rule = "EXAMPLE_RULE",
        [string]$FindingPath = ""
    )
    $exception = [ordered]@{
        id = "fixture-exception"
        tool = $Tool
        rule = $Rule
        scope = $Scope
        reason = "Controlled validator fixture."
        owner = "tests"
        added = "2026-07-28"
        expires = $Expires
        tracking = "local-review:fixture-exception"
        sourcePath = "source.txt"
        selector = $Selector
    }
    if (-not [string]::IsNullOrWhiteSpace($FindingPath)) {
        $exception.findingPath = $FindingPath
    }
    $registry = [ordered]@{
        schemaVersion = 1
        exceptions = @($exception)
    }
    $registry | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $tempRoot "check-exceptions.json") -Encoding utf8
}

try {
    New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null
    Set-Content -LiteralPath (Join-Path $tempRoot "source.txt") -Encoding utf8 -Value "EXAMPLE_RULE"

    Write-Registry
    $valid = & $module {
        param($Root)
        Assert-CheckExceptionsConfig -Root $Root -RelativePath "check-exceptions.json"
    } $tempRoot
    if ($valid.Count -ne 1) {
        throw "Valid exception registry was not accepted."
    }

    Write-Registry -Expires "2026-01-01"
    Assert-ThrowsLike {
        & $module {
            param($Root)
            Assert-CheckExceptionsConfig -Root $Root -RelativePath "check-exceptions.json"
        } $tempRoot
    } "expired" "Expired exception did not fail closed."

    Write-Registry -Scope "*"
    Assert-ThrowsLike {
        & $module {
            param($Root)
            Assert-CheckExceptionsConfig -Root $Root -RelativePath "check-exceptions.json"
        } $tempRoot
    } "overly broad" "Broad exception scope did not fail closed."

    Write-Registry -Selector "MISSING_RULE"
    Assert-ThrowsLike {
        & $module {
            param($Root)
            Assert-CheckExceptionsConfig -Root $Root -RelativePath "check-exceptions.json"
        } $tempRoot
    } "selector is stale" "Stale exception selector did not fail closed."

    Write-Registry -Tool "mobsfscan" -Rule "android_task_hijacking2"
    Assert-ThrowsLike {
        & $module {
            param($Root)
            Assert-CheckExceptionsConfig -Root $Root -RelativePath "check-exceptions.json"
        } $tempRoot
    } "findingPath" "MobSF-poikkeus ilman täsmällistä findingPath-rajausta ei pysähtynyt."

    New-Item -ItemType Directory -Force -Path (Join-Path $tempRoot "app\src\main") | Out-Null
    Set-Content -LiteralPath (Join-Path $tempRoot "app\src\main\AndroidManifest.xml") -Encoding utf8 -Value "<manifest />"
    Write-Registry -Tool "mobsfscan" -Rule "android_task_hijacking2" -FindingPath "app/src/main/AndroidManifest.xml"
    $validMobSf = & $module {
        param($Root)
        Assert-CheckExceptionsConfig -Root $Root -RelativePath "check-exceptions.json"
    } $tempRoot
    if ($validMobSf.Count -ne 1) {
        throw "Täsmällistä MobSF-poikkeusta ei hyväksytty."
    }

    Write-Output "CheckExceptions.Tests.ps1 OK"
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        $tempBase = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
        $resolved = [IO.Path]::GetFullPath($tempRoot)
        if (-not $resolved.StartsWith($tempBase, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Temporary exception test root escaped the temp directory."
        }
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
