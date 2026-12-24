#Requires -Version 5.1
[CmdletBinding(DefaultParameterSetName = 'Apk')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Apk')]
    [string] $StockApk,

    [Parameter(Mandatory, ParameterSetName = 'Library')]
    [string] $StockNativeLibrary
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$libraryName = 'librust_lib_bluebubbles.so'
$libraryEntry = "lib/arm64-v8a/$libraryName"
$libraryHash = 'D8E7FC7F7A56D93634B7FE827AE7F2A8BE3A39DD29D4A200A81CB7D959C110DA'
$apkPath = Join-Path $repo 'build/app/outputs/apk/alpha/debug/app-alpha-debug.apk'

function Copy-ZipEntry($ArchivePath, $EntryPath, $Destination) {
    $archive = [System.IO.Compression.ZipFile]::OpenRead($ArchivePath)
    try {
        $entry = $archive.GetEntry($EntryPath)
        if ($null -eq $entry) {
            throw "Missing $EntryPath in $ArchivePath."
        }
        [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $Destination)
    } finally {
        $archive.Dispose()
    }
}

function Assert-StockLibrary($Path) {
    $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash
    if ($hash -ne $libraryHash) {
        throw "Unexpected ARM64 native library SHA-256 $hash. Supply the matching OpenBubbles 1.15.0 ARM64 split, XAPK, or native library."
    }
}

function Test-AppliedDependencyPatch($Repository, $PatchPath) {
    # In Windows PowerShell, git's expected stderr on a failed check is an error record.
    $ErrorActionPreference = 'Continue'
    $null = & git -C $Repository apply --reverse --check $PatchPath 2>$null
    return $LASTEXITCODE -eq 0
}

function Initialize-Dependencies {
    $submodules = & git submodule status --recursive
    if ($LASTEXITCODE -ne 0) { throw 'Unable to read Git submodule status.' }
    if ($submodules -match '^U') { throw 'Resolve the Git submodule conflicts before building.' }
    if ($submodules -match '^-') {
        if ($submodules -match '^\+') {
            throw 'Initialize the missing submodules in a fresh checkout to preserve your existing submodule revisions.'
        }
        & git -c core.autocrlf=false -c core.eol=lf -c 'url.https://github.com/.insteadOf=git@github.com:' submodule update --init --recursive
        if ($LASTEXITCODE -ne 0) { throw 'Git submodule initialization failed.' }
    }

    $patches = [ordered] @{
        'telephony_plus' = 'telephony-plus.patch'
        'rustpush' = 'rustpush.patch'
        'rustpush/apple-private-apis' = 'apple-private-apis.patch'
    }
    $pending = @()
    foreach ($repository in $patches.Keys) {
        $patchPath = Join-Path $repo ('patches/' + $patches[$repository])
        if (!(Test-Path -LiteralPath $patchPath -PathType Leaf)) {
            throw "Missing dependency patch $patchPath."
        }
        if (Test-AppliedDependencyPatch $repository $patchPath) { continue }
        & git -C $repository apply --check $patchPath
        if ($LASTEXITCODE -ne 0) {
            throw "Cannot apply $patchPath to $repository. Build from a fresh checkout or resolve the conflicting changes there."
        }
        $pending += $repository
    }
    foreach ($repository in $pending) {
        $patchPath = Join-Path $repo ('patches/' + $patches[$repository])
        & git -C $repository apply $patchPath
        if ($LASTEXITCODE -ne 0) { throw "Git could not apply $patchPath to $repository." }
    }
}

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$flutter = (Get-Command flutter.bat -CommandType Application | Select-Object -First 1).Source
$flutterVersion = & $flutter --version
if ($LASTEXITCODE -ne 0 -or !($flutterVersion -match '^Flutter 3\.24\.0\s')) {
    Write-Warning 'Continuing with Flutter 3.27.4'
}
if (!$env:JAVA_HOME -or !(Test-Path -LiteralPath (Join-Path $env:JAVA_HOME 'bin/javac.exe'))) {
    throw 'Set JAVA_HOME to a JDK 21 installation.'
}
$javaVersion = & (Join-Path $env:JAVA_HOME 'bin/javac.exe') -version
if ($LASTEXITCODE -ne 0 -or $javaVersion -notmatch '^javac 21(?:\.|$)') {
    throw 'Set JAVA_HOME to a JDK 21 installation.'
}
$sdk = $env:ANDROID_HOME
if (!$sdk) { $sdk = $env:ANDROID_SDK_ROOT }
if (!$sdk) { $sdk = Join-Path $env:LOCALAPPDATA 'Android/Sdk' }
$buildTools = Get-ChildItem -LiteralPath (Join-Path $sdk 'build-tools') -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '^\d+\.\d+\.\d+$' -and [version] $_.Name -ge [version] '35.0.0' } |
    Sort-Object { [version] $_.Name } -Descending | Select-Object -First 1
if (!$buildTools) { throw 'Install Android SDK Build-Tools 35.0.0 or later.' }
$aapt2 = Join-Path $buildTools.FullName 'aapt2.exe'
$apksigner = Join-Path $buildTools.FullName 'apksigner.bat'

$staging = Join-Path ([System.IO.Path]::GetTempPath()) ('openbubbles-alpha-' + [guid]::NewGuid())
$rustBuildDirectory = Join-Path $staging 'rust-build'
$stockLibrary = Join-Path $rustBuildDirectory "jniLibs/debug/arm64-v8a/$libraryName"
$null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $stockLibrary)

try {
    if ($PSCmdlet.ParameterSetName -eq 'Library') {
        Copy-Item -LiteralPath $StockNativeLibrary -Destination $stockLibrary
    } else {
        $source = (Resolve-Path -LiteralPath $StockApk).Path
        if ([System.IO.Path]::GetExtension($source) -ieq '.xapk') {
            $split = Join-Path $staging 'config.arm64_v8a.apk'
            Copy-ZipEntry $source 'config.arm64_v8a.apk' $split
            $source = $split
        }
        Copy-ZipEntry $source $libraryEntry $stockLibrary
    }
    Assert-StockLibrary $stockLibrary

    Push-Location $repo
    try {
        Initialize-Dependencies
        if (!(Test-Path -LiteralPath '.env')) {
            # Flutter expects this asset even when the optional keys are absent.
            $null = New-Item -ItemType File -Path '.env'
        }
        & $flutter pub get --enforce-lockfile
        if ($LASTEXITCODE -ne 0) { throw 'Flutter dependency resolution failed.' }
        & $flutter build apk --config-only --flavor alpha --debug --target-platform android-arm64 --no-pub
        if ($LASTEXITCODE -ne 0) { throw 'Flutter Android configuration failed.' }

        Push-Location 'android'
        try {
            $initScript = Join-Path $PSScriptRoot 'stock-native.init.gradle'
            & .\gradlew.bat --init-script $initScript "-PopenBubblesStockRustBuildDir=$rustBuildDirectory" `
                '-Ptarget-platform=android-arm64' :app:assembleAlphaDebug
            if ($LASTEXITCODE -ne 0) { throw 'Alpha debug assemble failed.' }
        } finally {
            Pop-Location
        }
    } finally {
        Pop-Location
    }

    $packageName = & $aapt2 dump packagename $apkPath
    if ($LASTEXITCODE -ne 0 -or $packageName -ne 'com.bluebubbles.messaging.alpha') {
        throw 'The output package is not com.bluebubbles.messaging.alpha.'
    }
    $apk = [System.IO.Compression.ZipFile]::OpenRead($apkPath)
    try {
        foreach ($entry in $apk.Entries) {
            if ($entry.FullName -match '^lib/(?!arm64-v8a/)[^/]+/.+') {
                throw "Unexpected native ABI in output APK ($($entry.FullName))."
            }
        }
    } finally {
        $apk.Dispose()
    }
    $packagedLibrary = Join-Path $staging 'packaged-native-library.so'
    Copy-ZipEntry $apkPath $libraryEntry $packagedLibrary
    Assert-StockLibrary $packagedLibrary
    & $apksigner verify $apkPath
    if ($LASTEXITCODE -ne 0) { throw 'APK signature verification failed.' }
    Get-FileHash -Algorithm SHA256 -LiteralPath $apkPath | Format-List Hash, Path
} finally {
    Remove-Item -LiteralPath $staging -Recurse
}
