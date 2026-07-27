param(
    [Parameter(Mandatory)]
    [string]$ProjectRoot,

    [switch]$ResolveOnly,

    [switch]$NoBuild,

    [string]$ApkPath = "app\build\outputs\apk\debug\app-debug.apk",

    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$AdbArgs
)

$ErrorActionPreference = "Stop"

function Convert-LocalPropertiesValue {
    param([Parameter(Mandatory)][string]$Value)

    return $Value.Trim() `
        -replace "\\:", ":" `
        -replace "\\\\", "\"
}

$root = (Resolve-Path -LiteralPath $ProjectRoot).Path
$localPropertiesPath = Join-Path $root "local.properties"

if (-not (Test-Path -LiteralPath $localPropertiesPath)) {
    throw "local.properties puuttuu: $localPropertiesPath"
}

$sdkLine = Get-Content -LiteralPath $localPropertiesPath |
    Where-Object { $_ -match "^sdk\.dir=" } |
    Select-Object -First 1

if (-not $sdkLine) {
    throw "local.properties ei sisalla sdk.dir-arvoa: $localPropertiesPath"
}

$sdkDir = Convert-LocalPropertiesValue ($sdkLine -replace "^sdk\.dir=", "")
$adbPath = Join-Path $sdkDir "platform-tools\adb.exe"

if (-not (Test-Path -LiteralPath $adbPath)) {
    throw "adb.exe ei loydy Android SDK Platform Tools -hakemistosta: $adbPath"
}

if ($ResolveOnly) {
    Write-Output $adbPath
    return
}

$resolvedApkPath = Join-Path $root $ApkPath

if (-not $NoBuild) {
    $gradlePath = Join-Path $root "gradlew.bat"
    if (-not (Test-Path -LiteralPath $gradlePath)) {
        $gradlePath = Join-Path $root "gradlew"
    }

    if (-not (Test-Path -LiteralPath $gradlePath)) {
        throw "Gradle wrapper puuttuu projektista: $root"
    }

    Push-Location $root
    try {
        & $gradlePath assembleDebug
        if ($LASTEXITCODE -ne 0) {
            exit $LASTEXITCODE
        }
    } finally {
        Pop-Location
    }
}

if (-not (Test-Path -LiteralPath $resolvedApkPath)) {
    throw "Debug APK puuttuu: $resolvedApkPath"
}

& $adbPath install -r $resolvedApkPath @AdbArgs
exit $LASTEXITCODE
