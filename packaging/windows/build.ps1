#Requires -Version 5.1
[CmdletBinding(DefaultParameterSetName='Release')]
param(
    [string] $IsccPath,
    [string] $FlutterRoot,
    [Parameter(ParameterSetName='Release')][switch] $SkipBuild,
    # Repackage a retained pre-release build for upgrade tests only. Never
    # publish it or write its metadata into the production output directory.
    [Parameter(Mandatory,ParameterSetName='Fixture')][string] $BaselineReleaseDir,
    [Parameter(ParameterSetName='Fixture')][ValidatePattern('^[a-f0-9]{32}$')][string] $TestId
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path -LiteralPath "$PSScriptRoot\..\..").ProviderPath
$fixture = $PSCmdlet.ParameterSetName -eq 'Fixture'
function Assert-PlainDirectory([string] $Path) {
    if (!(Test-Path -LiteralPath $Path)) { return }
    $dir = Get-Item -LiteralPath $Path -Force
    if (!$dir.PSIsContainer -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Refusing linked or invalid build directory: $Path"
    }
}

function Assert-BundleDirectory([string] $Path, [string[]] $Files) {
    Assert-PlainDirectory $Path
    if (!(Test-Path -LiteralPath $Path)) { return }
    foreach ($item in Get-ChildItem -LiteralPath $Path -Force) {
        if ($item.PSIsContainer -or $item.Name -cnotin $Files -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Unexpected file or link in release directory. Keep personal data and backups outside the bundle.'
        }
    }
}

if (!$IsccPath) {
    $compiler = Get-Command ISCC.exe -ErrorAction SilentlyContinue
    if ($compiler) {
        $IsccPath = $compiler.Source
    } else {
        $IsccPath = @(
            "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe"
            "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe"
            'E:\buildTools\Inno\Inno6\ISCC.exe'
        ) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    }
}
if (!$IsccPath) { throw 'Specify the Inno Setup 6.7.4 compiler with -IsccPath.' }
$IsccPath = (Resolve-Path -LiteralPath $IsccPath).ProviderPath
if (!$FlutterRoot) { $FlutterRoot = "$root\.flutter-sdk\flutter" }
$FlutterRoot = (Resolve-Path -LiteralPath $FlutterRoot).ProviderPath
Assert-PlainDirectory "$root\.cache"
$work = "$root\.cache\phase6-build-$([guid]::NewGuid().ToString('N'))"
$bundle = "$work\bundle"
$sidecars = @('release.json','Dependencies.txt','Manual.txt','YunxianBackup.exe')
[void][IO.Directory]::CreateDirectory($work)
if ($fixture) {
    $release = (Resolve-Path -LiteralPath $BaselineReleaseDir).ProviderPath
    $raw = (Get-Item -LiteralPath "$release\yunxian.exe").VersionInfo.ProductVersionRaw
    $version = "$($raw.ToString(3))+$($raw.Revision)"
} else {
    $spec = Get-Content -LiteralPath "$root\client\pubspec.yaml" -Encoding UTF8 -Raw
    if ($spec -notmatch '(?m)^version:\s*(\d+\.\d+\.\d+\+\d+)\s*$') { throw 'Invalid pubspec version.' }
    $version = $Matches[1]
    $release = "$root\client\build\windows\x64\runner\Release"
}

$displayVersion = $version.Split('+')[0]
$numeric = $version.Replace('+','.')
if ($fixture) {
    $out = $bundle
    $name = "TestOnly-Yunxian-$displayVersion"
} else {
    $out = "$root\dist\windows\$displayVersion"
    $name = "Yunxian-$displayVersion-windows-x64-setup"
    $filesToPublish = $sidecars + @("$name.exe",'SHA256SUMS.txt')
    Assert-PlainDirectory "$root\dist"
    Assert-PlainDirectory "$root\dist\windows"
    Assert-BundleDirectory $out $filesToPublish
    if (!$SkipBuild) {
        Push-Location "$root\client"
        try {
            & "$FlutterRoot\bin\flutter.bat" build windows --release --no-pub | Out-Host
            if ($LASTEXITCODE) { throw 'Flutter build failed.' }
        } finally { Pop-Location }
    }
}

$backup = "$work\YunxianBackup.exe"
$attributes = @"
using System.Reflection;
[assembly: AssemblyProduct("云弦")]
[assembly: AssemblyTitle("云弦备份与恢复")]
[assembly: AssemblyVersion("$numeric")]
[assembly: AssemblyFileVersion("$displayVersion")]
[assembly: AssemblyInformationalVersion("$displayVersion")]
"@
[IO.File]::WriteAllText("$work\Version.cs", $attributes, [Text.Encoding]::UTF8)
& "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /target:winexe /platform:x64 /optimize+ /codepage:65001 /warnaserror+ /reference:System.Windows.Forms.dll /reference:System.Drawing.dll /reference:System.Security.dll /reference:System.Web.Extensions.dll "/win32icon:$root\client\assets\sail.ico" "/out:$backup" "$work\Version.cs" "$PSScriptRoot\Backup.cs" | Out-Host
if ($LASTEXITCODE) { throw 'Backup build failed.' }

$payload = "$work\payload"
& "$PSScriptRoot\stage-release.ps1" -ReleaseDir $release -Destination $payload -Version $version -BackupExe $backup -Manual "$PSScriptRoot\Manual.txt" -IsccPath $IsccPath -FlutterRoot $FlutterRoot -Baseline:$fixture
$manifest = Get-Content -LiteralPath "$payload\release.json" -Encoding UTF8 -Raw | ConvertFrom-Json
$manifestHash = (Get-FileHash -LiteralPath "$payload\release.json").Hash.ToLowerInvariant()
$files = @($manifest.files) + @([pscustomobject]@{path='release.json'; sha256=$manifestHash})
$entries = foreach ($file in $files) {
    $relative = $file.path.Replace('/','\')
    $target = '{app}'
    if ([IO.Path]::GetDirectoryName($relative)) { $target += '\' + [IO.Path]::GetDirectoryName($relative) }
    'Source: "{0}\{1}"; DestDir: "{2}"; Hash: "{3}"; Flags: ignoreversion' -f $payload, $relative, $target, $file.sha256
}
[IO.File]::WriteAllLines("$work\files.iss", [string[]]$entries, [Text.Encoding]::UTF8)
[void][IO.Directory]::CreateDirectory($bundle)
$defines = @("/DAppVersion=$displayVersion", "/DProductVersion=$numeric", "/DBuildDir=$bundle", "/DOutputName=$name", "/DPayloadList=$work\files.iss")
if ($fixture -and $TestId) { $defines += "/DTestRunKey=Software\Yunxian\Acceptance\$TestId" }
& $IsccPath /Q @defines "$PSScriptRoot\Yunxian.iss" | Out-Host
if ($LASTEXITCODE) { throw 'Installer build failed.' }
$exe = Get-Item -LiteralPath "$bundle\$name.exe"
if ($exe.VersionInfo.ProductVersion.Trim() -ne $displayVersion -or $exe.VersionInfo.FileVersion.Trim() -ne $displayVersion -or
    $exe.VersionInfo.ProductVersionRaw.ToString() -ne $numeric -or $exe.VersionInfo.FileVersionRaw.ToString() -ne "$displayVersion.0") {
    throw 'Installer version mismatch.'
}
$sha = (Get-FileHash -LiteralPath $exe.FullName).Hash.ToLowerInvariant()
$backupHash = ($manifest.files | Where-Object path -eq 'YunxianBackup.exe').sha256
[IO.File]::WriteAllLines("$bundle\SHA256SUMS.txt", @("$sha  $name.exe", "$manifestHash  release.json", "$backupHash  YunxianBackup.exe"), [Text.Encoding]::ASCII)

# Make the exact bundled utility available before the first upgrade from a
# portable build, which has no way to export its own configuration.
foreach ($item in $sidecars) {
    Copy-Item -LiteralPath "$payload\$item" -Destination "$bundle\$item"
    $digest = if ($item -eq 'release.json') { $manifestHash } else { ($manifest.files | Where-Object path -eq $item).sha256 }
    if ((Get-FileHash -LiteralPath "$bundle\$item" -Algorithm SHA256).Hash -ne $digest) {
        throw "Release companion file does not match the installer: $item"
    }
}
if (!$fixture) {
    # Never copy files into a live release one at a time. A failed compiler,
    # locked output or stale file must not leave a mixture of two installers.
    Assert-BundleDirectory $bundle $filesToPublish
    [void][IO.Directory]::CreateDirectory("$root\dist\windows")
    Assert-BundleDirectory $out $filesToPublish
    if ([IO.Directory]::Exists($out)) { [IO.Directory]::Move($out, "$work\previous") }
    try {
        [IO.Directory]::Move($bundle, $out)
    } catch {
        if ([IO.Directory]::Exists("$work\previous")) { [IO.Directory]::Move("$work\previous", $out) }
        throw
    }
}
Write-Host "$name.exe  SHA256 $sha"
[pscustomobject]@{ Installer="$out\$name.exe"; Version=$displayVersion; Manifest="$out\release.json"; SHA256=$sha }
