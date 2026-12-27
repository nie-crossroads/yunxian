#Requires -Version 5.1
# Build a closed set of installer inputs. Never package the Flutter output
# recursively: stale files, local server profiles and debug artefacts can coexist
# with a valid Release build.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $ReleaseDir,
    [Parameter(Mandatory)][string] $Destination,
    [Parameter(Mandatory)][ValidatePattern('^\d+\.\d+\.\d+\+\d+$')][string] $Version,
    [Parameter(Mandatory)][string] $BackupExe,
    [Parameter(Mandatory)][string] $Manual,
    [Parameter(Mandatory)][string] $IsccPath,
    [string] $FlutterRoot,
    [switch] $Baseline
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path -LiteralPath "$PSScriptRoot\..\..").ProviderPath
$client = "$root\client"
if (!$FlutterRoot) { $FlutterRoot = "$root\.flutter-sdk\flutter" }
$ReleaseDir = (Resolve-Path -LiteralPath $ReleaseDir).ProviderPath
$Destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)
$inno = Split-Path -LiteralPath (Resolve-Path -LiteralPath $IsccPath).ProviderPath
$cache = (Resolve-Path -LiteralPath "$FlutterRoot\bin\cache").ProviderPath
$engine = "$cache\artifacts\engine"
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$staged = [Collections.Generic.List[string]]::new()

function Get-Digest([string] $Path) {
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Assert-RegularItem($Item) {
    if ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "Refusing link or junction: $($Item.Name)"
    }
}

function Get-RelativeFiles([IO.DirectoryInfo] $Directory, [string] $Prefix = '') {
    Assert-RegularItem $Directory
    foreach ($item in $Directory.EnumerateFileSystemInfos()) {
        Assert-RegularItem $item
        if ($item -is [IO.DirectoryInfo]) {
            Get-RelativeFiles $item "$Prefix$($item.Name)/"
        } else {
            "$Prefix$($item.Name)"
        }
    }
}

function Assert-X64([string] $Path) {
    $stream = [IO.BinaryReader]::new([IO.File]::OpenRead($Path))
    try {
        $stream.BaseStream.Position = 0x3c
        $stream.BaseStream.Position = $stream.ReadUInt32()
        if ($stream.ReadUInt32() -ne 0x4550 -or $stream.ReadUInt16() -ne 0x8664) {
            throw "Expected a Windows x64 binary: $Path"
        }
    } finally {
        $stream.Dispose()
    }
}

function Copy-Payload([string] $Source, [string] $Relative) {
    $file = Get-Item -Force -LiteralPath $Source
    Assert-RegularItem $file
    if ($file.Length -eq 0) { throw "Empty payload: $Relative" }
    $target = Join-Path $Destination $Relative
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
    # Copy the unnamed data stream only. Do not carry NTFS alternate data streams.
    $inputFile = $file.OpenRead()
    try {
        $outputFile = [IO.File]::Open($target, [IO.FileMode]::CreateNew)
        try { $inputFile.CopyTo($outputFile) } finally { $outputFile.Dispose() }
    } finally {
        $inputFile.Dispose()
    }
    if ($Relative -match '\.(dll|exe)$') { Assert-X64 $target }
    $staged.Add($Relative)
}

function Find-CrtDirectory {
    $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    $vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if (!$vs) { throw 'Visual Studio x64 C++ tools not found.' }
    $redist = (Get-Content -LiteralPath "$vs\VC\Auxiliary\Build\Microsoft.VCRedistVersion.default.txt" -Raw).Trim()
    $dirs = @(Get-ChildItem -LiteralPath "$vs\VC\Redist\MSVC\$redist\x64" -Directory -Filter 'Microsoft.VC*.CRT')
    if ($dirs.Count -ne 1) { throw 'Expected one Visual Studio x64 CRT directory.' }
    $dirs[0].FullName
}

# Read only package identifiers and versions from pub's generated lockfile.
# Reject a stale or malformed dependency graph before serializing any of it.
function Get-LockedPackages($Graph, $Sdk) {
    $config = Get-Content -LiteralPath "$client\.dart_tool\package_config.json" -Encoding UTF8 -Raw | ConvertFrom-Json
    $app = @($Graph.packages | Where-Object name -ceq 'yunxian')
    if ($Graph.roots.Count -ne 1 -or $Graph.roots[0] -cne 'yunxian' -or $app.Count -ne 1 -or
        (!$Baseline -and $app[0].version -cne $Version) -or $config.flutterVersion -cne $Sdk.frameworkVersion -or
        $config.generatorVersion -cne $Sdk.dartSdkVersion) {
        throw 'Stale Flutter metadata. Run flutter pub get --offline --enforce-lockfile and rebuild.'
    }
    $locked = @()
    $name = $null
    foreach ($line in Get-Content -LiteralPath "$client\pubspec.lock" -Encoding UTF8) {
        if ($line -ceq 'sdks:') { break }
        if ($line -cmatch '^  ([a-z][a-z0-9_]*):$') {
            if ($name) { throw 'Missing locked package version.' }
            $name = $Matches[1]
        } elseif ($line -cmatch '^    version: "([0-9]+\.[0-9]+\.[0-9]+[-+.a-zA-Z0-9]*)"$') {
            if (!$name) { throw 'Missing locked package name.' }
            $locked += "$name $($Matches[1])"
            $name = $null
        }
    }
    $packages = @($Graph.packages | Where-Object name -cne 'yunxian' | Sort-Object name | Select-Object name, version)
    $resolved = @(foreach ($package in $packages) { "$($package.name) $($package.version)" })
    if ($name -or !$locked.Count -or (Compare-Object $locked $resolved -CaseSensitive)) {
        throw 'Resolved packages differ from pubspec.lock. Refresh the dependency graph and rebuild.'
    }
    $packages
}

if (Test-Path -LiteralPath $Destination) {
    $dir = Get-Item -Force -LiteralPath $Destination
    Assert-RegularItem $dir
    if (!$dir.PSIsContainer -or (Get-ChildItem -LiteralPath $Destination -Force)) {
        throw 'Destination must be an empty staging directory.'
    }
}

$allowed = @(
    'yunxian.exe', 'flutter_windows.dll', 'dartjni.dll', 'native_assets.json',
    'screen_retriever_windows_plugin.dll', 'tray_manager_plugin.dll', 'window_manager_plugin.dll',
    'core/manifest.json', 'core/mihomo.exe', 'core/country.mmdb', 'core/geodata/geosite.dat',
    'core/LICENSE.mihomo.txt', 'core/LICENSE.meta-rules-dat.txt',
    'data/app.so', 'data/icudtl.dat',
    'data/flutter_assets/AssetManifest.bin', 'data/flutter_assets/FontManifest.json',
    'data/flutter_assets/NativeAssetsManifest.json', 'data/flutter_assets/NOTICES.Z',
    'data/flutter_assets/assets/day-narrow.png', 'data/flutter_assets/assets/day.png',
    'data/flutter_assets/assets/night-narrow.png', 'data/flutter_assets/assets/night.png',
    'data/flutter_assets/assets/sail.ico', 'data/flutter_assets/assets/sail.png',
    'data/flutter_assets/fonts/MaterialIcons-Regular.otf',
    'data/flutter_assets/packages/material_ui/shaders/ink_sparkle.frag',
    'data/flutter_assets/shaders/ink_sparkle.frag', 'data/flutter_assets/shaders/stretch_effect.frag'
)
$actual = @(Get-RelativeFiles $ReleaseDir)
# Flutter Windows embeds the native manifest in flutter_assets. A second
# root copy may only exist after flutter test. Keep the installed layout
# stable across clean builds, and verify any existing copy before shipping.
$nativeManifest = 'data/flutter_assets/NativeAssetsManifest.json'
$hasNativeCopy = $actual -ccontains 'native_assets.json'
$required = if ($hasNativeCopy) { $allowed } else { $allowed -cne 'native_assets.json' }
if (Compare-Object $required $actual -CaseSensitive) {
    throw 'Release file set differs from allowlist. Rebuild in a clean directory or review the new asset names.'
}
$displayVersion = $Version.Split('+')[0]
$numeric = $Version.Replace('+', '.')
$exe = (Get-Item -LiteralPath "$ReleaseDir\yunxian.exe").VersionInfo
# Only a retained test fixture may still have the old x.y.z+build labels.
$legacy = $Baseline -and $exe.ProductVersion -ceq $Version
$runnerText = if ($legacy) { $Version } else { $displayVersion }
$runnerFile = if ($legacy) { $numeric } else { "$displayVersion.0" }
if ($exe.IsDebug -or $exe.ProductVersion -cne $runnerText -or $exe.FileVersion -cne $runnerText -or
    $exe.ProductVersionRaw.ToString() -cne $numeric -or $exe.FileVersionRaw.ToString() -cne $runnerFile -or
    $exe.OriginalFilename -ine 'yunxian.exe') {
    throw "yunxian.exe is not the requested release $Version."
}
$utility = (Get-Item -LiteralPath $BackupExe).VersionInfo
if ($utility.OriginalFilename -ine 'YunxianBackup.exe' -or $utility.ProductVersion -cne $displayVersion -or
    $utility.FileVersion -cne $displayVersion -or $utility.FileVersionRaw.ToString() -cne "$displayVersion.0" -or
    [Reflection.AssemblyName]::GetAssemblyName($BackupExe).Version.ToString() -cne $numeric) {
    throw "YunxianBackup.exe is not the requested release $Version."
}
$sdk = Get-Content -LiteralPath "$cache\flutter.version.json" -Encoding UTF8 -Raw | ConvertFrom-Json
$graph = Get-Content -LiteralPath "$client\.dart_tool\package_graph.json" -Encoding UTF8 -Raw | ConvertFrom-Json
$packages = @(Get-LockedPackages $graph $sdk)

# Trust the checked-in pins, never a manifest found alongside an unknown binary.
$pin = Get-Content -LiteralPath "$client\assets\core\manifest.json" -Encoding UTF8 -Raw | ConvertFrom-Json
$expected = @{
    'native_assets.json' = Get-Digest "$ReleaseDir\$nativeManifest"
    'flutter_windows.dll' = Get-Digest "$engine\windows-x64-release\flutter_windows.dll"
    'data/icudtl.dat' = Get-Digest "$engine\windows-x64\icudtl.dat"
    'core/manifest.json' = Get-Digest "$client\assets\core\manifest.json"
    'core/LICENSE.mihomo.txt' = Get-Digest "$client\assets\core\LICENSE.mihomo.txt"
    'core/LICENSE.meta-rules-dat.txt' = Get-Digest "$client\assets\core\LICENSE.meta-rules-dat.txt"
    'core/mihomo.exe' = $pin.mihomo.binarySha256
    'core/geodata/geosite.dat' = $pin.geodata.files.'geosite.dat'.sha256
    'core/country.mmdb' = $pin.geodata.files.'country.mmdb'.sha256
}
# The runner and Dart AOT have independent build steps. A current runner's
# version alone cannot identify an old app.so or a stale native plugin.
if (!$Baseline) {
    $plugins = "$client\build\windows\x64\plugins"
    $expected['data/app.so'] = Get-Digest "$client\build\windows\app.so"
    $expected['dartjni.dll'] = Get-Digest "$plugins\jni\shared\Release\dartjni.dll"
    foreach ($plugin in 'screen_retriever_windows', 'tray_manager', 'window_manager') {
        $dll = "$($plugin)_plugin.dll"
        $expected[$dll] = Get-Digest "$plugins\$plugin\Release\$dll"
    }
}
foreach ($name in $allowed) {
    if ($name.StartsWith('data/flutter_assets/assets/')) {
        $expected[$name] = Get-Digest "$client\assets\$([IO.Path]::GetFileName($name))"
    } elseif (!$Baseline -and $name.StartsWith('data/flutter_assets/')) {
        $expected[$name] = Get-Digest "$client\build\$($name.Substring(5))"
    }
    $sourceName = if ($name -ceq 'native_assets.json' -and !$hasNativeCopy) { $nativeManifest } else { $name }
    Copy-Payload "$ReleaseDir\$sourceName" $name
    if ($expected.ContainsKey($name) -and (Get-Digest "$Destination\$name") -ne $expected[$name]) {
        throw "Pinned file digest mismatch: $name"
    }
}
Copy-Payload $BackupExe 'YunxianBackup.exe'
Copy-Payload $Manual 'Manual.txt'
Copy-Payload "$root\LICENSE" 'licenses/Yunxian.txt'
Copy-Payload "$FlutterRoot\LICENSE" 'licenses/Flutter.txt'
Copy-Payload "$cache\dart-sdk\LICENSE" 'licenses/Dart.txt'
Copy-Payload "$inno\license.txt" 'licenses/InnoSetup.txt'
Copy-Payload "$engine\windows-x64-release\license.windows_flutter.md" 'licenses/Flutter-Windows.md'
$source = [IO.File]::OpenRead("$Destination\data\flutter_assets\NOTICES.Z")
try {
    $gzip = [IO.Compression.GZipStream]::new($source, [IO.Compression.CompressionMode]::Decompress)
    try {
        $notices = [IO.File]::Open("$Destination\licenses\NOTICES.txt", [IO.FileMode]::CreateNew)
        try { $gzip.CopyTo($notices) } finally { $notices.Dispose() }
    } finally {
        $gzip.Dispose()
    }
} finally {
    $source.Dispose()
}
if (!(Select-String -LiteralPath "$Destination\licenses\NOTICES.txt" -Encoding UTF8 -Pattern '^flutter_riverpod$' -Quiet)) {
    throw 'Missing Flutter dependency notices.'
}
$staged.Add('licenses/NOTICES.txt')

# dumpbin /dependents on the runner, native plugins and their CRT dependencies.
$crt = Find-CrtDirectory
$crtVersion = (Get-Item -LiteralPath "$crt\msvcp140.dll").VersionInfo.ProductVersion
foreach ($name in 'msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll') {
    Copy-Payload "$crt\$name" $name
    $meta = (Get-Item -LiteralPath "$Destination\$name").VersionInfo
    if ($meta.ProductVersion -ne $crtVersion -or $meta.CompanyName -ne 'Microsoft Corporation') {
        throw "Unexpected VC runtime metadata: $name"
    }
}

# Record versions, never include paths, mirror URLs or build environment values.
$history = Get-Content -LiteralPath "$inno\whatsnew.htm" -Raw -Encoding UTF8
if ($history -notmatch '<span class="ver">(\d+\.\d+\.\d+)') { throw 'Missing Inno Setup version.' }
$innoVersion = $Matches[1]
$info = @(
    "云弦 $displayVersion · Windows x64 · 自用手动更新版"
    '云弦及备份工具采用 MIT 许可，见 licenses/Yunxian.txt。'
    "Flutter $($sdk.frameworkVersion) · Dart $($sdk.dartSdkVersion)"
    '框架、引擎及第三方声明见 licenses 目录和 NOTICES.txt。'
    "Microsoft Visual C++ x64 运行库 $crtVersion · $($meta.LegalCopyright)"
    '备份工具使用系统 .NET Framework 4.x。'
    "Inno Setup $innoVersion · licenses/InnoSetup.txt"
    "Mihomo $($pin.mihomo.version) · $($pin.mihomo.license) · core/LICENSE.mihomo.txt"
    "  $($pin.mihomo.release)"
    "meta-rules-dat $($pin.geodata.snapshotDate) · $($pin.geodata.license) · core/LICENSE.meta-rules-dat.txt"
    "  $($pin.geodata.source)"
    '内核与区域数据来源、快照及校验值见 core/manifest.json。'
    ''
    '构建依赖图（包含开发及其他平台依赖，SDK 包版本沿用 0.0.0 占位）'
    foreach ($package in $packages) { "$($package.name) $($package.version)" }
)
[IO.File]::WriteAllLines("$Destination\Dependencies.txt", [string[]] $info, [Text.Encoding]::UTF8)
$staged.Add('Dependencies.txt')
if (Compare-Object $staged.ToArray() @(Get-RelativeFiles $Destination) -CaseSensitive) {
    throw 'Unexpected file in staging directory.'
}

$manifest = [ordered]@{
    schema = 1
    product = '云弦'
    platform = 'windows-x64'
    version = $displayVersion
    dependencies = [ordered]@{
        flutter = $sdk.frameworkVersion
        flutterRevision = $sdk.frameworkRevision
        dart = $sdk.dartSdkVersion
        mihomo = $pin.mihomo.version
        geodata = $pin.geodata.snapshotDate
        vcRuntime = $crtVersion
        innoSetup = $innoVersion
        pubspecLockSha256 = Get-Digest "$client\pubspec.lock"
        packages = $packages
    }
    files = @(foreach ($name in ($staged | Sort-Object)) {
        $path = Join-Path $Destination $name
        [ordered]@{ path = $name; size = (Get-Item -LiteralPath $path).Length; sha256 = Get-Digest $path }
    })
}
[IO.File]::WriteAllText("$Destination\release.json", ($manifest | ConvertTo-Json -Depth 8), $utf8)
