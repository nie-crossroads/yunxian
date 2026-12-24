import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'core_locator.dart';

/// Outcome of installing, failing to install or rolling back region data.
/// On any failure the previously verified data stays active.
class GeoUpdateResult {
  const GeoUpdateResult({
    required this.ok,
    required this.message,
    this.version,
    this.keptVersion,
    this.rolledBack = false,
  });

  final bool ok;
  final String message;
  final String? version;
  final String? keptVersion;
  final bool rolledBack;
}

/// Manages a verified, replaceable region-data set under `geo/current`.
/// New files are validated and staged before an atomic directory swap; a
/// failed update leaves `geo/current` untouched.
class GeoDataUpdater {
  GeoDataUpdater(
    this.paths, {
    this.minBytes = 1024,
    this.maxBytes = 256 * 1024 * 1024,
  });

  final AppPaths paths;
  final int minBytes;
  final int maxBytes;

  static const _requiredFiles = ['geosite.dat', 'country.mmdb'];
  bool _changing = false;

  GeoMeta? activeMeta() {
    final meta = File(
      '${paths.geoCurrentDir.path}${Platform.pathSeparator}meta.json',
    );
    if (!meta.existsSync()) return null;
    try {
      return GeoMeta.fromJson(
        Map<String, Object?>.from(jsonDecode(meta.readAsStringSync()) as Map),
      );
    } catch (_) {
      return null;
    }
  }

  Future<GeoUpdateResult> updateFromDirectory(
    Directory source, {
    String? version,
    String? sourceLabel,
  }) async {
    if (_changing) return _failed('区域数据正在更新，请稍后重试。');
    _changing = true;
    Directory? staged;
    try {
      await paths.geoDir.create(recursive: true);
      staged = await paths.geoDir.createTemp('staging-');
      final files = <String, GeoFileInfo>{};
      for (final name in _requiredFiles) {
        final input = File('${source.path}${Platform.pathSeparator}$name');
        if (!await input.exists()) {
          return _failed('更新包缺少 $name，已保留原来的区域数据。');
        }
        if (await input.length() > maxBytes) {
          return _failed('$name 超过大小限制，已保留原来的区域数据。');
        }
        final stagedFile = File('${staged.path}${Platform.pathSeparator}$name');
        await input.copy(stagedFile.path);
        final problem = _validateFile(stagedFile, name);
        if (problem != null) {
          return _failed('$problem，已保留原来的区域数据。');
        }
        files[name] = GeoFileInfo(
          name: name,
          sha256: CoreLocator.sha256OfFile(stagedFile),
          size: stagedFile.lengthSync(),
        );
      }
      if (!await _kernelAccepts(staged) || !_filesValid(staged, files)) {
        return _failed('Mihomo 无法加载更新包的区域数据，已保留原来的区域数据。');
      }
      final nextVersion = version ?? _defaultVersion();
      final meta = GeoMeta(
        version: nextVersion,
        updatedAt: DateTime.now().toUtc(),
        files: files,
        previousVersion: activeMeta()?.version,
        source: sourceLabel ?? source.path,
      );
      await File('${staged.path}${Platform.pathSeparator}meta.json')
          .writeAsString(
            const JsonEncoder.withIndent(' ').convert(meta.toJson()),
            flush: true,
          );
      await _install(staged);
      return GeoUpdateResult(
        ok: true,
        message: '区域数据已更新到 $nextVersion。',
        version: nextVersion,
      );
    } catch (error) {
      return _failed('更新区域数据失败：${_safeError(error)}。');
    } finally {
      if (staged != null) await _deleteQuietly(staged);
      _changing = false;
    }
  }

  Future<GeoUpdateResult> updateFromUrl(Uri source, {String? version}) async {
    if (source.scheme != 'https' && source.scheme != 'http') {
      return _failed('仅支持 http 或 https 更新地址，已保留原来的区域数据。');
    }
    final temp = Directory(
      '${paths.geoDir.path}${Platform.pathSeparator}download-${DateTime.now().microsecondsSinceEpoch}',
    );
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
      ..userAgent = 'Yunxian';
    try {
      await temp.create(recursive: true);
      for (final name in _requiredFiles) {
        final uri = source.replace(
          path: '${source.path.replaceAll(RegExp(r'/$'), '')}/$name',
        );
        final request = await client
            .getUrl(uri)
            .timeout(const Duration(seconds: 15));
        final response = await request.close().timeout(
          const Duration(seconds: 30),
        );
        if (response.statusCode != HttpStatus.ok) {
          return _failed(
            '下载 $name 失败（HTTP ${response.statusCode}），已保留原来的区域数据。',
          );
        }
        final output = File('${temp.path}${Platform.pathSeparator}$name');
        final sink = output.openWrite();
        var received = 0;
        try {
          await for (final chunk in response.timeout(
            const Duration(seconds: 20),
          )) {
            received += chunk.length;
            if (received > maxBytes) {
              return _failed('区域数据过大，已保留原来的区域数据。');
            }
            sink.add(chunk);
          }
        } finally {
          await sink.close();
        }
      }
      return await updateFromDirectory(
        temp,
        version: version,
        sourceLabel: source
            .replace(userInfo: '', query: '', fragment: '')
            .toString(),
      );
    } catch (error) {
      return _failed('下载区域数据失败：${_safeError(error)}，已保留原来的区域数据。');
    } finally {
      client.close(force: true);
      await _deleteQuietly(temp);
    }
  }

  /// Switches back to the previously verified data set.
  Future<GeoUpdateResult> rollback() async {
    if (_changing) return _failed('区域数据正在更新，请稍后重试。');
    final current = paths.geoCurrentDir;
    final previous = paths.geoPreviousDir;
    _changing = true;
    try {
      if (!previous.existsSync()) {
        if (!current.existsSync()) return _failed('没有可回退的上一版区域数据。');
        final pinned = await CoreLocator(paths).verify(useActiveGeo: false);
        if (!pinned.geoOk) return _failed('内置区域数据校验失败，未回退。');
        current.renameSync(previous.path);
        return _rolledBack(pinned.dataVersion!);
      }
      final meta = _readMeta(previous);
      if (meta == null || !_filesValid(previous, meta.files)) {
        return _failed('上一版区域数据校验失败，未回退。');
      }
      final parking = await paths.geoDir.createTemp('rollback-');
      final parked = Directory(
        '${parking.path}${Platform.pathSeparator}current',
      );
      try {
        if (current.existsSync()) current.renameSync(parked.path);
        try {
          previous.renameSync(current.path);
          if (parked.existsSync()) parked.renameSync(previous.path);
        } catch (_) {
          if (current.existsSync() && !previous.existsSync()) {
            current.renameSync(previous.path);
          }
          if (parked.existsSync()) parked.renameSync(current.path);
          rethrow;
        }
      } finally {
        if (!parked.existsSync()) await _deleteQuietly(parking);
      }
      return _rolledBack(meta.version);
    } catch (error) {
      return GeoUpdateResult(
        ok: false,
        message: '回退区域数据失败：${_safeError(error)}',
        keptVersion: activeMeta()?.version,
      );
    } finally {
      _changing = false;
    }
  }

  GeoUpdateResult _rolledBack(String version) => GeoUpdateResult(
    ok: true,
    message: '已回退到区域数据 $version。',
    version: version,
    rolledBack: true,
  );

  Future<void> _install(Directory staged) async {
    final current = paths.geoCurrentDir;
    final previous = paths.geoPreviousDir;
    final parking = await paths.geoDir.createTemp('replace-');
    final parked = Directory(
      '${parking.path}${Platform.pathSeparator}previous',
    );
    var installed = false;
    try {
      if (current.existsSync() && previous.existsSync()) {
        previous.renameSync(parked.path);
      }
      var movedCurrent = false;
      try {
        if (current.existsSync()) {
          current.renameSync(previous.path);
          movedCurrent = true;
        }
        staged.renameSync(current.path);
        installed = true;
      } catch (_) {
        if (movedCurrent) previous.renameSync(current.path);
        if (parked.existsSync()) parked.renameSync(previous.path);
        rethrow;
      }
    } finally {
      if (installed || !parked.existsSync()) await _deleteQuietly(parking);
    }
  }

  Future<bool> _kernelAccepts(Directory staged) async {
    final locator = CoreLocator(paths);
    final manifest = locator.loadManifest();
    final binary = locator.binary;
    if (manifest == null ||
        !binary.existsSync() ||
        binary.lengthSync() != manifest.binarySize ||
        CoreLocator.sha256OfFile(binary) != manifest.binarySha256) {
      return false;
    }
    final config = File('${staged.path}${Platform.pathSeparator}check.yaml');
    Process? process;
    try {
      await config.writeAsString('''
geodata-mode: false
geo-auto-update: false
geox-url:
  mmdb: http://127.0.0.1:0/country.mmdb
  geosite: http://127.0.0.1:0/geosite.dat
rules:
  - GEOSITE,private,DIRECT
  - GEOSITE,cn,DIRECT
  - GEOIP,CN,DIRECT
  - MATCH,DIRECT
''');
      process = await Process.start(binary.absolute.path, [
        '-t',
        '-d',
        staged.absolute.path,
        '-f',
        config.absolute.path,
      ]);
      final result = await Future.wait<Object?>([
        process.exitCode,
        process.stdout.drain<Object?>(),
        process.stderr.drain<Object?>(),
      ]).timeout(const Duration(seconds: 12));
      return result.first == 0;
    } on TimeoutException {
      process?.kill();
      await process?.exitCode;
      return false;
    } finally {
      await config.delete();
    }
  }

  GeoUpdateResult _failed(String message) => GeoUpdateResult(
    ok: false,
    message: message,
    keptVersion: activeMeta()?.version,
  );

  String? _validateFile(File file, String name) {
    final size = file.lengthSync();
    if (size < minBytes) return '$name 内容过小或为空';
    if (size > maxBytes) return '$name 超过大小限制';
    final bytes = file.openSync();
    try {
      final head = bytes.readSync(minBytes < size ? minBytes : size);
      final lower = String.fromCharCodes(head).toLowerCase();
      if (lower.contains('<!doctype') || lower.contains('<html')) {
        return '$name 不是有效的区域数据文件';
      }
      if (name == 'country.mmdb') {
        bytes.setPositionSync(size > 131072 ? size - 131072 : 0);
        final tail = String.fromCharCodes(
          bytes.readSync(size > 131072 ? 131072 : size),
        );
        if (!tail.contains('MaxMind.com')) {
          return 'country.mmdb 不是有效的 GeoIP 数据库';
        }
      }
    } finally {
      bytes.closeSync();
    }
    return null;
  }

  bool _filesValid(Directory dir, Map<String, GeoFileInfo> files) {
    for (final name in _requiredFiles) {
      final info = files[name];
      if (info == null) return false;
      final file = File('${dir.path}${Platform.pathSeparator}$name');
      if (!file.existsSync()) return false;
      try {
        if (file.lengthSync() != info.size ||
            CoreLocator.sha256OfFile(file) != info.sha256) {
          return false;
        }
      } catch (_) {
        return false;
      }
    }
    return true;
  }

  GeoMeta? _readMeta(Directory dir) {
    final file = File('${dir.path}${Platform.pathSeparator}meta.json');
    if (!file.existsSync()) return null;
    try {
      return GeoMeta.fromJson(
        Map<String, Object?>.from(jsonDecode(file.readAsStringSync()) as Map),
      );
    } catch (_) {
      return null;
    }
  }

  static String _defaultVersion() {
    final now = DateTime.now().toUtc();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${now.year}-${two(now.month)}-${two(now.day)} ${two(now.hour)}:${two(now.minute)}';
  }

  static String _safeError(Object error) => error is FileSystemException
      ? (error.message)
      : error.runtimeType.toString();

  static Future<void> _deleteQuietly(FileSystemEntity entity) async {
    try {
      if (await entity.exists()) await entity.delete(recursive: true);
    } catch (_) {}
  }
}
