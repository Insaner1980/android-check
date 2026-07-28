#Requires -Version 5.1

Set-StrictMode -Version Latest

$script:AndroidCommands = @{
    lc = 'lint-check'
    sc = 'security-check'
    bc = 'build-check'
    tc = 'test-check'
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

$script:WindowsCommands = @{
    lc = 'lint'
    sc = 'security'
    bc = 'build'
    tc = 'test'
    dc = 'dependency'
    ss = 'secret'
    ql = 'codeql'
    db = 'dependabot'
}

$script:ProjectLocalCommands = @{
    rs = 'rs'
    rst = 'rst'
}

function Resolve-ExistingDirectory {
    param([Parameter(Mandatory)][string]$Path)

    $resolved = Resolve-Path -LiteralPath $Path -ErrorAction Stop
    $directory = $resolved.Path
    if (Test-Path -LiteralPath $directory -PathType Leaf) {
        $directory = Split-Path -Parent $directory
    }
    return $directory
}

function Test-AndroidProjectDirectory {
    param([Parameter(Mandatory)][string]$Path)

    $hasWrapper =
        (Test-Path -LiteralPath (Join-Path $Path 'gradlew.bat') -PathType Leaf) -or
        (Test-Path -LiteralPath (Join-Path $Path 'gradlew') -PathType Leaf)
    $hasSettings =
        (Test-Path -LiteralPath (Join-Path $Path 'settings.gradle.kts') -PathType Leaf) -or
        (Test-Path -LiteralPath (Join-Path $Path 'settings.gradle') -PathType Leaf)
    if (-not ($hasWrapper -and $hasSettings)) {
        return $false
    }

    $hasBuildFile =
        (Test-Path -LiteralPath (Join-Path $Path 'build.gradle.kts') -PathType Leaf) -or
        (Test-Path -LiteralPath (Join-Path $Path 'build.gradle') -PathType Leaf)
    if ($hasBuildFile) {
        return $true
    }

    return $null -ne (
        Get-ChildItem -LiteralPath $Path -Recurse -File -ErrorAction SilentlyContinue |
            Where-Object {
                $_.Name -in @('build.gradle.kts', 'build.gradle') -and
                $_.FullName -notmatch '([\\/])(\.gradle|\.git|\.kotlin|build|node_modules)([\\/])'
            } |
            Select-Object -First 1
    )
}

function Test-WindowsProjectDirectory {
    param([Parameter(Mandatory)][string]$Path)

    return $null -ne (
        Get-ChildItem -LiteralPath $Path -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -in @('.sln', '.slnx') } |
            Select-Object -First 1
    )
}

function Resolve-ProjectDirectory {
    param([Parameter(Mandatory)][string]$Start)

    $directory = Resolve-ExistingDirectory -Path $Start
    while (-not [string]::IsNullOrWhiteSpace($directory)) {
        if (Test-AndroidProjectDirectory -Path $directory) {
            return [pscustomobject]@{
                ProjectType = 'Android'
                Root = $directory
            }
        }
        if (Test-WindowsProjectDirectory -Path $directory) {
            return [pscustomobject]@{
                ProjectType = 'Windows'
                Root = $directory
            }
        }

        $parent = Split-Path -Parent $directory
        if ([string]::IsNullOrWhiteSpace($parent) -or $parent -eq $directory) {
            break
        }
        $directory = $parent
    }

    return $null
}

function Resolve-ProjectCheckInstallation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Android', 'Windows')]
        [string]$ProjectType,
        [string]$ConfiguredRoot
    )

    $candidates = [System.Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrWhiteSpace($ConfiguredRoot)) {
        $candidates.Add($ConfiguredRoot)
    }

    if ($ProjectType -eq 'Android') {
        $candidates.Add((Split-Path -Parent $PSScriptRoot))
        $candidates.Add('C:\Dev\Android-check')
        $relativeEntryPoint = 'tools\InvokeProjectCheck.ps1'
    }
    else {
        $candidates.Add((Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'Windows-check'))
        $candidates.Add('C:\Dev\Windows-check')
        $relativeEntryPoint = 'tools\InvokeWindowsProjectCheck.ps1'
    }

    foreach ($candidate in $candidates | Select-Object -Unique) {
        if ([string]::IsNullOrWhiteSpace($candidate) -or -not (Test-Path -LiteralPath $candidate -PathType Container)) {
            continue
        }
        $resolvedRoot = (Resolve-Path -LiteralPath $candidate).Path
        $entryPoint = Join-Path $resolvedRoot $relativeEntryPoint
        if (Test-Path -LiteralPath $entryPoint -PathType Leaf) {
            return [pscustomobject]@{
                Root = $resolvedRoot
                EntryPoint = $entryPoint
            }
        }
    }

    throw "${ProjectType}_CHECK_ROOT_INVALID: a validated $relativeEntryPoint entry point was not found."
}

function New-RouteError {
    param([Parameter(Mandatory)][string]$Reason)

    return [pscustomobject]@{
        ExitCode = 2
        Reason = $Reason
        ProjectType = $null
        Root = $null
        EntryPoint = $null
        BackendCommand = $null
        InvocationStyle = $null
    }
}

function Resolve-ProjectCheckRoute {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Command,
        [string]$AndroidCheckRoot,
        [string]$WindowsCheckRoot
    )

    try {
        $project = Resolve-ProjectDirectory -Start $Root
    }
    catch {
        return New-RouteError -Reason "PROJECT_ROOT_ERROR: $($_.Exception.Message)"
    }

    if ($null -eq $project) {
        return New-RouteError -Reason "PROJECT_TYPE_UNKNOWN: no Android Gradle root or Windows solution was found from '$Root'."
    }

    if ($script:ProjectLocalCommands.ContainsKey($Command)) {
        if ($project.ProjectType -ne 'Android') {
            return New-RouteError -Reason "COMMAND_NOT_APPLICABLE: '$Command' is only available in a configured Android project."
        }
        $projectScript = Join-Path $project.Root "tools\$($script:ProjectLocalCommands[$Command]).ps1"
        if (-not (Test-Path -LiteralPath $projectScript -PathType Leaf)) {
            return New-RouteError -Reason "COMMAND_NOT_APPLICABLE: '$Command' has no project-local wrapper in '$($project.Root)'."
        }
        return [pscustomobject]@{
            ExitCode = 0
            Reason = 'OK'
            ProjectType = 'Android'
            Root = $project.Root
            EntryPoint = $projectScript
            BackendCommand = $Command
            InvocationStyle = 'ProjectScript'
        }
    }

    if ($project.ProjectType -eq 'Android') {
        if (-not $script:AndroidCommands.ContainsKey($Command)) {
            return New-RouteError -Reason "COMMAND_NOT_APPLICABLE: '$Command' is not an Android check command."
        }
        try {
            $installation = Resolve-ProjectCheckInstallation -ProjectType Android -ConfiguredRoot $AndroidCheckRoot
        }
        catch {
            return New-RouteError -Reason $_.Exception.Message
        }
        return [pscustomobject]@{
            ExitCode = 0
            Reason = 'OK'
            ProjectType = 'Android'
            Root = $project.Root
            EntryPoint = $installation.EntryPoint
            BackendCommand = $script:AndroidCommands[$Command]
            InvocationStyle = 'AndroidCheck'
        }
    }

    if (-not $script:WindowsCommands.ContainsKey($Command)) {
        return New-RouteError -Reason "COMMAND_NOT_APPLICABLE: '$Command' is not a Windows check command."
    }
    try {
        $installation = Resolve-ProjectCheckInstallation -ProjectType Windows -ConfiguredRoot $WindowsCheckRoot
    }
    catch {
        return New-RouteError -Reason $_.Exception.Message
    }
    return [pscustomobject]@{
        ExitCode = 0
        Reason = 'OK'
        ProjectType = 'Windows'
        Root = $project.Root
        EntryPoint = $installation.EntryPoint
        BackendCommand = $script:WindowsCommands[$Command]
        InvocationStyle = 'WindowsCheck'
    }
}

Export-ModuleMember -Function Resolve-ProjectCheckInstallation, Resolve-ProjectCheckRoute
