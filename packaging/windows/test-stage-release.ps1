#Requires -Version 5.1
# Test a disposable copy, a versioned stub and a short synthetic manual.
# No installer or application is run.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $ReleaseDir,
    [Parameter(Mandatory)][string] $IsccPath,
    [string] $FlutterRoot
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path -LiteralPath "$PSScriptRoot\..\..").ProviderPath
if (!$FlutterRoot) { $FlutterRoot = "$root\.flutter-sdk\flutter" }
$cache = [IO.Directory]::CreateDirectory("$root\.cache").FullName
$base = Join-Path $cache ("stage-test-" + [Guid]::NewGuid().ToString('N'))
$source = "$base\Release"
$target = "$base\payload"
$script = "$PSScriptRoot\stage-release.ps1"

function Assert-Rejected([string] $Reason, [string] $Pattern) {
    $options.Destination = Join-Path $base $Reason
    try {
        & $script @options
    } catch {
        if ($_.Exception.Message -notmatch $Pattern) { throw }
        if (Test-Path -LiteralPath "$($options.Destination)\release.json") {
            throw "Invalid payload got a release manifest ($Reason)."
        }
        Write-Host "PASS rejected $Reason"
        return
    }
    throw "Unexpectedly accepted $Reason"
}

try {
    [void][IO.Directory]::CreateDirectory($base)
    Copy-Item -LiteralPath $ReleaseDir -Destination $source -Recurse -Force
    [IO.File]::WriteAllText("$base\manual.txt", 'Demo')
    $numeric = (Get-Item -LiteralPath "$source\yunxian.exe").VersionInfo.ProductVersionRaw
    $displayVersion = $numeric.ToString(3)
    $version = "$displayVersion+$($numeric.Revision)"
    $stub = @"
using System.Reflection;
[assembly: AssemblyVersion("$numeric")]
[assembly: AssemblyFileVersion("$displayVersion")]
[assembly: AssemblyInformationalVersion("$displayVersion")]
class Stub { static void Main() {} }
"@
    [IO.File]::WriteAllText("$base\Stub.cs", $stub)
    & "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /target:winexe /platform:x64 "/out:$base\YunxianBackup.exe" "$base\Stub.cs"
    if ($LASTEXITCODE) { throw 'Cannot compile the backup test stub.' }
    $options = @{
        ReleaseDir = $source
        Destination = $target
        BackupExe = "$base\YunxianBackup.exe"
        Version = $version
        Manual = "$base\manual.txt"
        IsccPath = $IsccPath
        FlutterRoot = $FlutterRoot
    }
    & $script @options
    $manifest = Get-Content -LiteralPath "$target\release.json" -Raw -Encoding UTF8 | ConvertFrom-Json
    $actual = @(Get-ChildItem -LiteralPath $target -Recurse -File -Force)
    if ($manifest.version -cne $displayVersion -or $manifest.files.Count + 1 -ne $actual.Count -or
        (Compare-Object @($manifest.files.path | Sort-Object -Unique) @($manifest.files.path))) {
        throw 'Manifest coverage or version mismatch.'
    }
    foreach ($entry in $manifest.files) {
        $path = Join-Path $target $entry.path
        if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $entry.sha256 -or
            (Get-Item -LiteralPath $path).Length -ne $entry.size) {
            throw "Manifest mismatch: $($entry.path)"
        }
    }
    Write-Host "PASS version and $($manifest.files.Count) file sizes and hashes"
    $title = Get-Content -LiteralPath "$target\Dependencies.txt" -TotalCount 1 -Encoding UTF8
    if (!$title.StartsWith("云弦 $displayVersion ") -or
        (Select-String -LiteralPath "$target\release.json","$target\Dependencies.txt" -SimpleMatch $version -Quiet)) {
        throw 'Build suffix found in public metadata.'
    }
    Write-Host 'PASS three-part public release metadata'

    # A clean Flutter build can omit the duplicate at the root.
    $native = 'data\flutter_assets\NativeAssetsManifest.json'
    [IO.File]::Delete("$source\native_assets.json")
    $options.Destination = "$base\clean-native"
    & $script @options
    if ((Get-FileHash -LiteralPath "$base\clean-native\native_assets.json").Hash -ne
        (Get-FileHash -LiteralPath "$source\$native").Hash) { throw 'Missing or incorrect native manifest' }
    Write-Host 'PASS clean build without duplicate native manifest'
    Copy-Item -LiteralPath "$source\$native" -Destination "$source\native_assets.json"

    $options.Version = '99.0.0+99'
    Assert-Rejected 'wrong-version' 'requested release'
    $options.Version = "$displayVersion+$($numeric.Revision + 1)"
    Assert-Rejected 'wrong-build-same-display-version' 'requested release'
    $options.Version = $version
    $options.BackupExe = "$source\yunxian.exe"
    Assert-Rejected 'wrong-utility' 'YunxianBackup.exe is not the requested release'
    $options.BackupExe = "$base\YunxianBackup.exe"
    [void][IO.Directory]::CreateDirectory("$base\dirty")
    [IO.File]::WriteAllText("$base\dirty\servers.json", '{}')
    Assert-Rejected 'dirty' 'empty staging directory'
    [IO.File]::WriteAllText("$source\data\servers.json", '{}')
    Assert-Rejected 'unexpected-file' 'differs from allowlist'
    [IO.File]::Delete("$source\data\servers.json")

    foreach ($name in 'core\manifest.json', 'core\country.mmdb', 'core\geodata\geosite.dat', 'core\mihomo.exe',
        'data\app.so', 'tray_manager_plugin.dll', 'native_assets.json', 'data\flutter_assets\FontManifest.json') {
        [IO.File]::AppendAllText("$source\$name", ' ')
        Assert-Rejected ([IO.Path]::GetFileName($name)) 'Pinned file digest mismatch'
        $original = if ($name -eq 'native_assets.json') { $native } else { $name }
        Copy-Item -LiteralPath "$ReleaseDir\$original" -Destination "$source\$name" -Force
    }

    # Switch to a disposable copy of the script and its metadata inputs.
    # Never alter the actual client's dependency graph or lock file.
    $metadata = "$base\client\.dart_tool"
    [void][IO.Directory]::CreateDirectory($metadata)
    [void][IO.Directory]::CreateDirectory("$base\packaging\windows")
    Copy-Item -LiteralPath $script -Destination "$base\packaging\windows"
    $script = "$base\packaging\windows\stage-release.ps1"
    Copy-Item -LiteralPath "$root\client\.dart_tool\package_config.json" -Destination $metadata
    Copy-Item -LiteralPath "$root\client\pubspec.lock" -Destination "$base\client"
    $graph = Get-Content -Raw -Encoding UTF8 -LiteralPath "$root\client\.dart_tool\package_graph.json" | ConvertFrom-Json
    $app = $graph.packages | Where-Object name -eq 'yunxian'
    $app.version = '99.0.0+99'
    [IO.File]::WriteAllText("$metadata\package_graph.json", ($graph | ConvertTo-Json -Depth 6))
    Assert-Rejected 'stale-version' 'Stale Flutter metadata'
    $app.version = $version
    ($graph.packages | Where-Object name -eq 'crypto').version = '99.0.0'
    [IO.File]::WriteAllText("$metadata\package_graph.json", ($graph | ConvertTo-Json -Depth 6))
    Assert-Rejected 'stale-dependencies' 'differ from pubspec.lock'
} finally {
    if ((Test-Path -LiteralPath $base) -and
        (Resolve-Path -LiteralPath $base).ProviderPath -eq $base -and
        (Split-Path -LiteralPath $base) -eq $cache -and
        [IO.Path]::GetFileName($base) -match '^stage-test-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $base -Recurse -Force
    }
}
