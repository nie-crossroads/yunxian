# Build the Android client on Windows. Release uses the local debug certificate.
[CmdletBinding()]
param(
    [ValidateSet('debug', 'release')]
    [string] $Mode = 'debug',
    [string] $AndroidSdk,
    [switch] $NoPub
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$flutter = Join-Path $root '.flutter-sdk\flutter\bin\flutter.bat'
if (!(Test-Path -LiteralPath $flutter)) {
    $flutter = (Get-Command flutter.bat -CommandType Application).Source
}
if (!$AndroidSdk) {
    $localSdk = Join-Path $root '.cache\android-sdk'
    $AndroidSdk = if (Test-Path -LiteralPath $localSdk) { $localSdk } else { $env:ANDROID_HOME }
}
if (!$AndroidSdk -or !(Test-Path -LiteralPath "$AndroidSdk\platforms\android-36\android.jar")) {
    throw 'Pass -AndroidSdk with an Android SDK including platform 36.'
}

$sdk = (Resolve-Path -LiteralPath $AndroidSdk).Path
$previous = @{}
Push-Location -LiteralPath (Join-Path $root 'client')
try {
    foreach ($name in 'ANDROID_HOME','ANDROID_SDK_ROOT','PUB_CACHE','PUB_HOSTED_URL','FLUTTER_STORAGE_BASE_URL') {
        $previous[$name] = [Environment]::GetEnvironmentVariable($name)
    }
    $env:ANDROID_HOME = $sdk
    $env:ANDROID_SDK_ROOT = $sdk
    if (!$env:PUB_CACHE) { $env:PUB_CACHE = Join-Path $root '.flutter-sdk\pub-cache' }
    if (!$env:PUB_HOSTED_URL) { $env:PUB_HOSTED_URL = 'https://pub.flutter-io.cn' }
    if (!$env:FLUTTER_STORAGE_BASE_URL) { $env:FLUTTER_STORAGE_BASE_URL = 'https://storage.flutter-io.cn' }

    # Keep the Android version independent of the Windows release in pubspec.yaml.
    $options = @("--$Mode", '--target-platform=android-arm64', '--build-name=0.7.2', '--build-number=2')
    if ($NoPub) { $options += '--no-pub' }
    if ($VerbosePreference -eq 'Continue') { $options += '--verbose' }
    & $flutter build apk @options
    if ($LASTEXITCODE -ne 0) { throw "Android build failed (exit $LASTEXITCODE)." }

    # Flutter escapes Windows backslashes but leaves drive colons unescaped for Android lint.
    $properties = Join-Path $root 'client\android\local.properties'
    if (Test-Path -LiteralPath $properties) {
        $content = [IO.File]::ReadAllText($properties)
        $escaped = $content -creplace '(?m)^((?:sdk\.dir|flutter\.sdk)=[a-zA-Z]):', '$1\:'
        if ($escaped -cne $content) { [IO.File]::WriteAllText($properties, $escaped) }
    }
} finally {
    foreach ($name in $previous.Keys) {
        [Environment]::SetEnvironmentVariable($name, $previous[$name], 'Process')
    }
    Pop-Location
}
