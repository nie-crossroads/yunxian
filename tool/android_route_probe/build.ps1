# Builds a local, debuggable test app only. No Flutter, Gradle, adb or device operations.
[CmdletBinding()]
param(
    [string]$SdkRoot = (Join-Path $PSScriptRoot '../../.cache/android-sdk'),
    [string]$JdkHome = $env:JAVA_HOME,
    [string]$DebugKeystore = (Join-Path $HOME '.android/debug.keystore')
)

$ErrorActionPreference = 'Stop'
$tools = Join-Path $SdkRoot 'build-tools/36.0.0'
$platform = Join-Path $SdkRoot 'platforms/android-36/android.jar'
$destination = Join-Path $PSScriptRoot '../../.cache/wg73'
$work = Join-Path $destination ('probe-' + [Guid]::NewGuid().ToString('N'))
$classes = Join-Path $work 'classes'
$unsigned = Join-Path $work 'unsigned.apk'
$aligned = Join-Path $work 'aligned.apk'
$apk = Join-Path $destination 'route-probe.apk'

function Invoke-RouteProbeBuildTool([string]$exe, [string[]]$arguments) {
    & $exe @arguments
    if ($LASTEXITCODE -ne 0) { throw "Build step failed: $(Split-Path -Leaf $exe)" }
}

if (!(Test-Path -LiteralPath $DebugKeystore -PathType Leaf)) { throw 'Missing Android debug keystore.' }
$null = New-Item -ItemType Directory -Path $classes -Force
Invoke-RouteProbeBuildTool "$tools/aapt2.exe" @(
    'link', '-I', $platform, '--manifest', "$PSScriptRoot/AndroidManifest.xml", '-o', $unsigned
)
Invoke-RouteProbeBuildTool "$JdkHome/bin/javac.exe" @(
    '--release', '11', '-encoding', 'UTF-8', '-classpath', $platform, '-d', $classes, "$PSScriptRoot/MainActivity.java"
)
Invoke-RouteProbeBuildTool "$JdkHome/bin/jar.exe" @(
    '--create', '--file', "$work/input.jar", '-C', $classes, '.'
)
Invoke-RouteProbeBuildTool "$tools/d8.bat" @(
    '--min-api', '29', '--lib', $platform, '--output', $work, "$work/input.jar"
)
$package = [IO.Compression.ZipFile]::Open($unsigned, [IO.Compression.ZipArchiveMode]::Update)
try {
    $null = [IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
        $package, "$work/classes.dex", 'classes.dex', [IO.Compression.CompressionLevel]::NoCompression
    )
} finally {
    $package.Dispose()
}
Invoke-RouteProbeBuildTool "$tools/zipalign.exe" @('-f', '4', $unsigned, $aligned)
$signing = @('sign', '--ks', $DebugKeystore, '--v4-signing-enabled', 'false')
if ($env:YUNXIAN_DEBUG_KS_PASS) { $signing += @('--ks-pass', 'env:YUNXIAN_DEBUG_KS_PASS') }
Invoke-RouteProbeBuildTool "$tools/apksigner.bat" ($signing + @('--out', $apk, $aligned))
Invoke-RouteProbeBuildTool "$tools/apksigner.bat" @('verify', $apk)
Invoke-RouteProbeBuildTool "$tools/zipalign.exe" @('-c', '4', $apk)
Write-Output (Resolve-Path -LiteralPath $apk).Path
