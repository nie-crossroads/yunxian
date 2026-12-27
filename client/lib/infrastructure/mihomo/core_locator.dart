import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// Filesystem layout for the regular (non-demo) app. Everything mutable stays
/// under the per-user application data directory.
class AppPaths {
  AppPaths({required this.root, required this.coreDir});

  final Directory root;
  final Directory coreDir;

  Directory get homeDir => Directory(_join(root.path, 'mihomo'));
  Directory get runtimeDir => Directory(_join(root.path, 'runtime'));
  Directory get keysDir => Directory(_join(root.path, 'keys'));
  Directory get logsDir => Directory(_join(root.path, 'logs'));
  File get serversFile => File(_join(root.path, 'servers.json'));
  File get journalFile => File(_join(root.path, 'system-recovery.json'));
  File get rulesFile => File(_join(root.path, 'rules.json'));
  File get usageFile => File(_join(root.path, 'usage.json'));
  File get instanceLockFile => File(_join(root.path, 'instance.lock'));
  Directory get geoDir => Directory(_join(root.path, 'geo'));
  Directory get geoCurrentDir => Directory(_join(geoDir.path, 'current'));
  Directory get geoPreviousDir => Directory(_join(geoDir.path, 'previous'));

  static String _join(String a, String b) => '$a${Platform.pathSeparator}$b';

  static String? _env(Map<String, String> env, String key) {
    for (final entry in env.entries) {
      if (entry.key.toLowerCase() == key.toLowerCase()) return entry.value;
    }
    return null;
  }

  static bool _hasManifest(String dir) =>
      File(_join(dir, 'manifest.json')).existsSync();

  static AppPaths resolve({
    Map<String, String>? environment,
    String? currentDirectory,
    String? executablePath,
  }) {
    final env = environment ?? Platform.environment;
    final cwd = currentDirectory ?? Directory.current.path;
    final executable = executablePath ?? Platform.resolvedExecutable;
    final local =
        _env(env, 'LOCALAPPDATA') ??
        _env(env, 'APPDATA') ??
        Directory.systemTemp.path;
    final rootPath = _env(env, 'YUNXIAN_APP_DATA') ?? _join(local, 'Yunxian');
    if (rootPath.trim().isEmpty) {
      throw const FormatException('应用数据目录为空');
    }
    final candidates = <String>[
      if (_env(env, 'YUNXIAN_CORE_DIR') case final explicit?) explicit,
      _join(Directory(executable).parent.path, 'core'),
      _join(cwd, 'assets${Platform.pathSeparator}core'),
      _join(
        cwd,
        'client${Platform.pathSeparator}assets${Platform.pathSeparator}core',
      ),
      _join(
        cwd,
        '..${Platform.pathSeparator}client${Platform.pathSeparator}assets${Platform.pathSeparator}core',
      ),
    ];
    final explicit = _env(env, 'YUNXIAN_CORE_DIR');
    var corePath = explicit ?? candidates.first;
    if (explicit == null) {
      for (final candidate in candidates) {
        if (_hasManifest(candidate)) {
          corePath = candidate;
          break;
        }
      }
    }
    return AppPaths(root: Directory(rootPath), coreDir: Directory(corePath));
  }
}

class GeoFileInfo {
  const GeoFileInfo({
    required this.name,
    required this.sha256,
    required this.size,
  });
  final String name;
  final String sha256;
  final int size;
}

class CoreManifest {
  CoreManifest({
    required this.version,
    required this.asset,
    required this.url,
    required this.sha256,
    required this.binaryName,
    required this.binarySha256,
    required this.binarySize,
    required this.license,
    required this.licenseFile,
    required this.geoFiles,
    required this.snapshotDate,
  });

  final String version;
  final String asset;
  final String url;
  final String sha256;
  final String binaryName;
  final String binarySha256;
  final int binarySize;
  final String license;
  final String licenseFile;
  final List<GeoFileInfo> geoFiles;
  final String snapshotDate;

  factory CoreManifest.fromJson(Map<String, Object?> json) {
    final mihomo = Map<String, Object?>.from(json['mihomo'] as Map);
    final geo = Map<String, Object?>.from(json['geodata'] as Map);
    final files = Map<String, Object?>.from(geo['files'] as Map);
    return CoreManifest(
      version: mihomo['version'] as String,
      asset: mihomo['asset'] as String,
      url: mihomo['url'] as String,
      sha256: mihomo['sha256'] as String,
      binaryName: mihomo['binary'] as String? ?? 'mihomo.exe',
      binarySha256: mihomo['binarySha256'] as String,
      binarySize: (mihomo['binarySize'] as num).toInt(),
      license: mihomo['license'] as String? ?? '',
      licenseFile: mihomo['licenseFile'] as String? ?? 'LICENSE.mihomo.txt',
      snapshotDate: geo['snapshotDate'] as String? ?? '',
      geoFiles: [
        for (final entry in files.entries)
          GeoFileInfo(
            name: entry.key,
            sha256: (entry.value as Map)['sha256'] as String,
            size: ((entry.value as Map)['size'] as num).toInt(),
          ),
      ],
    );
  }
}

class GeoVerification {
  const GeoVerification({
    required this.name,
    required this.ok,
    required this.detail,
  });
  final String name;
  final bool ok;
  final String? detail;
}

class CoreVersionProbe {
  const CoreVersionProbe({
    this.exitCode,
    this.stdout = '',
    this.stderr = '',
    this.error,
  });

  final int? exitCode;
  final String stdout;
  final String stderr;
  final String? error;

  String? get output {
    final text = stdout.trim().isEmpty ? stderr.trim() : stdout.trim();
    return text.isEmpty ? null : text.split('\n').first.trim();
  }

  bool matches(String version) =>
      exitCode == 0 &&
      (output?.split(RegExp(r'\s+')).contains(version) ?? false);
}

class CoreVerification {
  const CoreVerification({
    required this.manifest,
    required this.binaryOk,
    required this.binaryDetail,
    required this.versionOutput,
    required this.versionOk,
    required this.geo,
    this.versionProbe,
    this.activeGeoVersion,
  });

  final CoreManifest? manifest;
  final bool binaryOk;
  final String? binaryDetail;
  final String? versionOutput;
  final CoreVersionProbe? versionProbe;
  final bool versionOk;
  final List<GeoVerification> geo;
  final String? activeGeoVersion;

  String? get dataVersion => activeGeoVersion ?? manifest?.snapshotDate;
  bool get geoOk => geo.isNotEmpty && geo.every((item) => item.ok);
  bool get ok => manifest != null && binaryOk && versionOk && geoOk;

  String get detail {
    if (manifest == null) return '未找到内核清单 manifest.json';
    if (!binaryOk) return binaryDetail ?? '内核文件校验失败';
    if (!versionOk) {
      if (versionProbe?.error != null) return '无法运行内核版本探测';
      if (versionProbe?.exitCode case final code? when code != 0) {
        return '内核版本探测异常退出（$code）';
      }
      return '内核版本与固定清单不一致';
    }
    for (final item in geo) {
      if (!item.ok) return item.detail ?? '${item.name} 校验失败';
    }
    return '${manifest!.version} · 区域数据 $dataVersion';
  }
}

/// Locates, verifies and prepares the pinned Mihomo kernel and region data.
class CoreLocator {
  CoreLocator(this.paths);

  final AppPaths paths;
  CoreManifest? _manifest;

  File get binary => File(
    '${paths.coreDir.path}${Platform.pathSeparator}${_manifest?.binaryName ?? 'mihomo.exe'}',
  );

  bool get manifestFileExists =>
      File('${paths.coreDir.path}${Platform.pathSeparator}manifest.json')
          .existsSync();

  CoreManifest? loadManifest() {
    if (_manifest != null) return _manifest;
    final file = File(
      '${paths.coreDir.path}${Platform.pathSeparator}manifest.json',
    );
    if (!file.existsSync()) return null;
    try {
      _manifest = CoreManifest.fromJson(
        Map<String, Object?>.from(jsonDecode(file.readAsStringSync()) as Map),
      );
      return _manifest;
    } catch (_) {
      return null;
    }
  }

  static String sha256OfFile(File file) {
    final sink = _DigestSink();
    final converter = sha256.startChunkedConversion(sink);
    final handle = file.openSync();
    try {
      while (true) {
        final chunk = handle.readSync(1024 * 1024);
        if (chunk.isEmpty) break;
        converter.add(chunk);
      }
    } finally {
      handle.closeSync();
    }
    converter.close();
    return sink.digest.toString();
  }

  Future<String?> readVersion() async {
    final manifest = loadManifest();
    if (manifest == null) return null;
    final exe = binary;
    if (!exe.existsSync()) return null;
    final probe = await _probeVersion(exe);
    return probe.exitCode == 0 ? probe.output : null;
  }

  Future<CoreVersionProbe> _probeVersion(File exe) async {
    Process? process;
    try {
      process = await Process.start(exe.path, const ['-v']);
      final results = await Future.wait<Object>([
        process.exitCode,
        process.stdout
            .transform(const Utf8Decoder(allowMalformed: true))
            .join(),
        process.stderr
            .transform(const Utf8Decoder(allowMalformed: true))
            .join(),
      ]).timeout(const Duration(seconds: 8));
      return CoreVersionProbe(
        exitCode: results[0] as int,
        stdout: results[1] as String,
        stderr: results[2] as String,
      );
    } catch (error) {
      process?.kill();
      return CoreVersionProbe(error: '$error');
    }
  }

  Future<CoreVerification> verify({bool useActiveGeo = true}) async {
    final manifest = loadManifest();
    if (manifest == null) {
      return const CoreVerification(
        manifest: null,
        binaryOk: false,
        binaryDetail: '未找到内核清单 manifest.json',
        versionOutput: null,
        versionOk: false,
        geo: [],
      );
    }
    String? binaryDetail;
    var binaryOk = false;
    final exe = binary;
    if (!exe.existsSync()) {
      binaryDetail = '未找到内核 Mihomo，请先运行抓取脚本或重新安装应用';
    } else {
      try {
        final hash = sha256OfFile(exe);
        final size = exe.lengthSync();
        if (hash == manifest.binarySha256 && size == manifest.binarySize) {
          binaryOk = true;
        } else {
          binaryDetail = '内核文件校验失败，可能已损坏或被替换，请重新获取固定版本';
        }
      } catch (_) {
        binaryDetail = '无法读取内核文件';
      }
    }
    final versionProbe = binaryOk ? await _probeVersion(exe) : null;
    final versionOk = versionProbe?.matches(manifest.version) ?? false;
    final geo = <GeoVerification>[];
    final active = useActiveGeo ? readActiveGeoMeta() : null;
    for (final info in manifest.geoFiles) {
      final source = _sourceFor(info.name, active);
      if (source == null) {
        geo.add(
          GeoVerification(
            name: info.name,
            ok: false,
            detail: '缺少区域数据 ${info.name}',
          ),
        );
        continue;
      }
      final expected = active?.files[info.name];
      final expectedSha = expected?.sha256 ?? info.sha256;
      final expectedSize = expected?.size ?? info.size;
      try {
        final hash = sha256OfFile(source);
        final size = source.lengthSync();
        if (hash != expectedSha || size != expectedSize) {
          geo.add(
            GeoVerification(
              name: info.name,
              ok: false,
              detail: '区域数据 ${info.name} 校验失败',
            ),
          );
        } else {
          geo.add(GeoVerification(name: info.name, ok: true, detail: null));
        }
      } catch (_) {
        geo.add(
          GeoVerification(
            name: info.name,
            ok: false,
            detail: '无法读取区域数据 ${info.name}',
          ),
        );
      }
    }
    return CoreVerification(
      manifest: manifest,
      binaryOk: binaryOk,
      binaryDetail: binaryDetail,
      versionOutput: versionProbe?.output,
      versionProbe: versionProbe,
      versionOk: versionOk,
      geo: geo,
      activeGeoVersion: active?.version,
    );
  }

  File? _sourceFor(String name, GeoMeta? active) {
    if (active != null) {
      final active = File(
        '${paths.geoCurrentDir.path}${Platform.pathSeparator}$name',
      );
      if (active.existsSync()) return active;
    }
    final candidates = [
      File(
        '${paths.coreDir.path}${Platform.pathSeparator}geodata${Platform.pathSeparator}$name',
      ),
      File('${paths.coreDir.path}${Platform.pathSeparator}$name'),
    ];
    for (final candidate in candidates) {
      if (candidate.existsSync()) return candidate;
    }
    return null;
  }

  /// Metadata for region data installed through an update. Returns null when
  /// none is installed or the metadata is unreadable/corrupt; the pinned
  /// bundled snapshot is then used unchanged.
  GeoMeta? readActiveGeoMeta() {
    final meta = File(
      '${paths.geoCurrentDir.path}${Platform.pathSeparator}meta.json',
    );
    if (!meta.existsSync()) return null;
    try {
      final parsed = GeoMeta.fromJson(
        Map<String, Object?>.from(jsonDecode(meta.readAsStringSync()) as Map),
      );
      for (final name in const ['geosite.dat', 'country.mmdb']) {
        final file = File(
          '${paths.geoCurrentDir.path}${Platform.pathSeparator}$name',
        );
        if (!parsed.files.containsKey(name) || !file.existsSync()) return null;
      }
      return parsed;
    } catch (_) {
      return null;
    }
  }

  /// Copies the active (or pinned) region data into the Mihomo home directory
  /// when missing or corrupt. Returns the verification of the source files.
  Future<CoreVerification> prepareHome() async {
    final verification = await verify();
    final manifest = verification.manifest;
    if (manifest == null || !verification.geoOk) return verification;
    await paths.homeDir.create(recursive: true);
    final active = readActiveGeoMeta();
    if (active?.version != verification.activeGeoVersion) {
      throw const FileSystemException('区域数据在准备期间发生变化');
    }
    for (final info in manifest.geoFiles) {
      final source = _sourceFor(info.name, active);
      if (source == null) continue;
      final expectedSha = active?.files[info.name]?.sha256 ?? info.sha256;
      final target = File(
        '${paths.homeDir.path}${Platform.pathSeparator}${info.name}',
      );
      var needsCopy = true;
      if (target.existsSync()) {
        try {
          needsCopy = sha256OfFile(target) != expectedSha;
        } catch (_) {
          needsCopy = true;
        }
      }
      if (needsCopy) {
        final temp = File('${target.path}.tmp');
        await source.copy(temp.path);
        if (sha256OfFile(temp) != expectedSha) {
          await temp.delete();
          throw const FileSystemException('区域数据复制后校验失败');
        }
        await temp.rename(target.path);
      }
    }
    return verification;
  }
}

class GeoMeta {
  const GeoMeta({
    required this.version,
    required this.updatedAt,
    required this.files,
    this.previousVersion,
    this.source,
  });

  final String version;
  final DateTime updatedAt;
  final Map<String, GeoFileInfo> files;
  final String? previousVersion;
  final String? source;

  Map<String, Object?> toJson() => {
    'schema': 1,
    'version': version,
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    if (previousVersion != null) 'previousVersion': previousVersion,
    if (source != null) 'source': source,
    'files': {
      for (final entry in files.entries)
        entry.key: {'sha256': entry.value.sha256, 'size': entry.value.size},
    },
  };

  factory GeoMeta.fromJson(Map<String, Object?> json) {
    final files = Map<String, Object?>.from(json['files'] as Map);
    return GeoMeta(
      version: json['version'] as String,
      updatedAt:
          DateTime.tryParse(json['updatedAt'] as String? ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      previousVersion: json['previousVersion'] as String?,
      source: json['source'] as String?,
      files: {
        for (final entry in files.entries)
          entry.key: GeoFileInfo(
            name: entry.key,
            sha256: (entry.value as Map)['sha256'] as String,
            size: ((entry.value as Map)['size'] as num).toInt(),
          ),
      },
    );
  }
}

class _DigestSink implements Sink<Digest> {
  late Digest digest;
  @override
  void add(Digest data) => digest = data;
  @override
  void close() {}
}
