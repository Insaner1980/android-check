#Requires -Version 7.0

Set-StrictMode -Version Latest

$script:AndroidCommandMap = [ordered]@{
    lc = 'lint-check'
    sc = 'security-check'
    ac = 'android-check'
    dc = 'dependency-check'
    ss = 'secret-scan'
    ds = 'deep-sec'
    ms = 'mobsf-scan'
    os = 'osv-scan'
    ql = 'codeql-check'
    db = 'dependabot-check'
    pc = 'pmd-check'
    cs = 'compose-stability'
    cr = 'compose-rules'
    ga = 'google-android-security'
    sentry = 'sentry'
}

$script:WindowsCommandMap = [ordered]@{
    lc = 'lint'
    sc = 'security'
    bc = 'build'
    tc = 'test'
    dc = 'dependency'
    ss = 'secret'
    ql = 'codeql'
    db = 'dependabot'
}

$script:KnownCommands = @(
    'lc'
    'sc'
    'ac'
    'dc'
    'ss'
    'ds'
    'ms'
    'os'
    'ql'
    'db'
    'pc'
    'cs'
    'cr'
    'ga'
    'sentry'
    'bc'
    'tc'
    'rs'
    'rst'
)

function Test-AndroidCheckInstallation {
    param([Parameter(Mandatory)][string]$Root)

    if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
        return $false
    }
    return (
        (Test-Path -LiteralPath (Join-Path $Root 'tools\ProjectCheckRouting.psm1') -PathType Leaf) -and
        (Test-Path -LiteralPath (Join-Path $Root 'tools\InvokeProjectCheck.ps1') -PathType Leaf)
    )
}

function Test-WindowsCheckInstallation {
    param([Parameter(Mandatory)][string]$Root)

    return (
        (Test-Path -LiteralPath $Root -PathType Container) -and
        (Test-Path -LiteralPath (Join-Path $Root 'tools\InvokeWindowsProjectCheck.ps1') -PathType Leaf)
    )
}

function Resolve-AndroidCheckInstallation {
    [CmdletBinding()]
    param(
        [string]$AndroidCheckRoot = $env:ANDROID_CHECK_ROOT,
        [string]$WindowsCheckRoot = $env:WINDOWS_CHECK_ROOT,
        [string]$DefaultRoot = 'C:\Dev\Android-check'
    )

    if (-not [string]::IsNullOrWhiteSpace($AndroidCheckRoot)) {
        if (-not (Test-AndroidCheckInstallation -Root $AndroidCheckRoot)) {
            throw 'ANDROID_CHECK_ROOT_INVALID: configured Android-check root is missing required entrypoints.'
        }
        return (Resolve-Path -LiteralPath $AndroidCheckRoot).Path
    }

    if (-not [string]::IsNullOrWhiteSpace($WindowsCheckRoot)) {
        $windowsParent = Split-Path -Parent ([IO.Path]::GetFullPath($WindowsCheckRoot))
        $sibling = Join-Path $windowsParent 'Android-check'
        if (Test-AndroidCheckInstallation -Root $sibling) {
            return (Resolve-Path -LiteralPath $sibling).Path
        }
    }

    if (Test-AndroidCheckInstallation -Root $DefaultRoot) {
        return (Resolve-Path -LiteralPath $DefaultRoot).Path
    }

    throw 'ANDROID_CHECK_ROOT_INVALID: no validated Android-check installation was found.'
}

function Resolve-WindowsCheckInstallation {
    [CmdletBinding()]
    param([string]$WindowsCheckRoot = $env:WINDOWS_CHECK_ROOT)

    $candidate = if ([string]::IsNullOrWhiteSpace($WindowsCheckRoot)) {
        'C:\Dev\Windows-check'
    }
    else {
        $WindowsCheckRoot
    }

    if (-not (Test-WindowsCheckInstallation -Root $candidate)) {
        throw 'WINDOWS_CHECK_ROOT_INVALID: configured Windows-check root is missing its entrypoint.'
    }
    return (Resolve-Path -LiteralPath $candidate).Path
}

function Test-AndroidModule {
    param([Parameter(Mandatory)][string]$Root)

    $ignoredSegments = '(^|[\\/])(?:[.]git|[.]gradle|build|reports|node_modules|[.]idea|[.]worktrees)(?:[\\/]|$)'
    $pluginPattern = @(
        'com[.]android[.](?:application|library|dynamic-feature|test)'
        'org[.]jetbrains[.]kotlin[.](?:android|jvm|multiplatform)'
        'kotlin\s*\(\s*["''](?:android|jvm|multiplatform)["'']\s*\)'
    ) -join '|'

    foreach ($buildFile in Get-ChildItem -LiteralPath $Root -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -in @('build.gradle', 'build.gradle.kts') }) {
        $relative = [IO.Path]::GetRelativePath($Root, $buildFile.FullName)
        if ($relative -match $ignoredSegments) {
            continue
        }
        $content = Get-Content -Raw -LiteralPath $buildFile.FullName -ErrorAction SilentlyContinue
        if ($content -match $pluginPattern) {
            return $true
        }
    }
    return $false
}

function Test-AndroidProjectRoot {
    param([Parameter(Mandatory)][string]$Root)

    $hasWrapper = (
        (Test-Path -LiteralPath (Join-Path $Root 'gradlew') -PathType Leaf) -or
        (Test-Path -LiteralPath (Join-Path $Root 'gradlew.bat') -PathType Leaf)
    )
    $hasSettings = (
        (Test-Path -LiteralPath (Join-Path $Root 'settings.gradle') -PathType Leaf) -or
        (Test-Path -LiteralPath (Join-Path $Root 'settings.gradle.kts') -PathType Leaf)
    )
    return $hasWrapper -and $hasSettings -and (Test-AndroidModule -Root $Root)
}

function Test-WindowsProjectRoot {
    param([Parameter(Mandatory)][string]$Root)

    return $null -ne (
        Get-ChildItem -LiteralPath $Root -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -in @('.sln', '.slnx') } |
            Select-Object -First 1
    )
}

function Find-ProjectCheckRoot {
    param([Parameter(Mandatory)][string]$Start)

    $resolved = Resolve-Path -LiteralPath $Start -ErrorAction Stop
    $current = if ((Get-Item -LiteralPath $resolved.Path).PSIsContainer) {
        $resolved.Path
    }
    else {
        Split-Path -Parent $resolved.Path
    }

    while (-not [string]::IsNullOrWhiteSpace($current)) {
        if (Test-AndroidProjectRoot -Root $current) {
            return [pscustomobject]@{ ProjectType = 'Android'; Root = $current }
        }
        if (Test-WindowsProjectRoot -Root $current) {
            return [pscustomobject]@{ ProjectType = 'Windows'; Root = $current }
        }

        $parent = Split-Path -Parent $current
        if ([string]::IsNullOrWhiteSpace($parent) -or $parent -eq $current) {
            break
        }
        $current = $parent
    }

    return [pscustomobject]@{ ProjectType = 'Unknown'; Root = $resolved.Path }
}

function New-RouteError {
    param(
        [string]$ProjectType,
        [string]$Root,
        [string]$ReasonCode,
        [string]$Reason
    )

    return [pscustomobject][ordered]@{
        ProjectType = $ProjectType
        Root = $Root
        EntryPoint = $null
        BackendCommand = $null
        ExitCode = 2
        ReasonCode = $ReasonCode
        Reason = $Reason
    }
}

function Resolve-ProjectCheckRoute {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Command,
        [string]$AndroidCheckRoot = $env:ANDROID_CHECK_ROOT,
        [string]$WindowsCheckRoot = $env:WINDOWS_CHECK_ROOT
    )

    if ($Command -notin $script:KnownCommands) {
        return New-RouteError -ProjectType 'Unknown' -Root $Root -ReasonCode 'COMMAND_UNKNOWN' -Reason 'The project check command is not recognized.'
    }

    try {
        $project = Find-ProjectCheckRoot -Start $Root
    }
    catch {
        return New-RouteError -ProjectType 'Unknown' -Root $Root -ReasonCode 'PROJECT_ROOT_INVALID' -Reason 'The starting directory could not be resolved.'
    }

    if ($project.ProjectType -eq 'Unknown') {
        return New-RouteError -ProjectType 'Unknown' -Root $project.Root -ReasonCode 'PROJECT_TYPE_UNKNOWN' -Reason 'No supported Android or Windows project root was found.'
    }

    if ($project.ProjectType -eq 'Android') {
        if (-not $script:AndroidCommandMap.Contains($Command)) {
            return New-RouteError -ProjectType 'Android' -Root $project.Root -ReasonCode 'COMMAND_NOT_SUPPORTED' -Reason 'The Android backend does not support this command yet.'
        }
        try {
            $installation = Resolve-AndroidCheckInstallation -AndroidCheckRoot $AndroidCheckRoot -WindowsCheckRoot $WindowsCheckRoot
        }
        catch {
            return New-RouteError -ProjectType 'Android' -Root $project.Root -ReasonCode 'ANDROID_CHECK_ROOT_INVALID' -Reason 'The Android-check installation is not valid.'
        }
        return [pscustomobject][ordered]@{
            ProjectType = 'Android'
            Root = $project.Root
            EntryPoint = Join-Path $installation 'tools\InvokeProjectCheck.ps1'
            BackendCommand = $script:AndroidCommandMap[$Command]
            ExitCode = 0
            ReasonCode = 'ROUTE_RESOLVED'
            Reason = 'Android project route resolved.'
        }
    }

    if (-not $script:WindowsCommandMap.Contains($Command)) {
        return New-RouteError -ProjectType 'Windows' -Root $project.Root -ReasonCode 'COMMAND_NOT_SUPPORTED' -Reason 'The Windows backend does not support this command.'
    }
    try {
        $installation = Resolve-WindowsCheckInstallation -WindowsCheckRoot $WindowsCheckRoot
    }
    catch {
        return New-RouteError -ProjectType 'Windows' -Root $project.Root -ReasonCode 'WINDOWS_CHECK_ROOT_INVALID' -Reason 'The Windows-check installation is not valid.'
    }
    return [pscustomobject][ordered]@{
        ProjectType = 'Windows'
        Root = $project.Root
        EntryPoint = Join-Path $installation 'tools\InvokeWindowsProjectCheck.ps1'
        BackendCommand = $script:WindowsCommandMap[$Command]
        ExitCode = 0
        ReasonCode = 'ROUTE_RESOLVED'
        Reason = 'Windows project route resolved.'
    }
}

Export-ModuleMember -Function @(
    'Resolve-AndroidCheckInstallation'
    'Resolve-WindowsCheckInstallation'
    'Resolve-ProjectCheckRoute'
)
