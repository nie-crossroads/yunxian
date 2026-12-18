import 'dart:convert';
import 'dart:io';

import 'package:yunxian/infrastructure/mihomo/core_locator.dart';

Future<List<Map<String, Object?>>> runGeoMissing(
  Directory releaseCore,
  Directory scratch,
) async {
  final checks = <Map<String, Object?>>[];
  final fixture = Directory.fromUri(scratch.uri.resolve('core-no-geo/'));
  CoreLocator locator(Directory core) => CoreLocator(
    AppPaths(
      root: Directory.fromUri(scratch.uri.resolve('app-data/')),
      coreDir: core,
    ),
  );
  final release = locator(releaseCore);
  final copy = locator(fixture);

  void record(String id, CoreVerification result, bool passed) {
    final probe = result.versionProbe;
    checks.add({
      'id': id,
      'passed': passed,
      'detail': result.detail,
      'manifestVersion': result.manifest?.version,
      'coreSha256': result.manifest?.binarySha256,
      'binaryOk': result.binaryOk,
      'binaryDetail': result.binaryDetail,
      'versionOk': result.versionOk,
      if (probe != null)
        'versionProbe': {
          'exitCode': probe.exitCode,
          'stdout': probe.stdout.trim(),
          'stderr': probe.stderr.trim(),
          'error': probe.error,
        },
      'geoOk': result.geoOk,
      'geo': [
        for (final entry in result.geo)
          {'name': entry.name, 'ok': entry.ok, 'detail': entry.detail},
      ],
    });
  }

  final baseline = await release.verify();
  const expectedFiles = {'geosite.dat', 'country.mmdb'};
  final manifest = baseline.manifest;
  final knownCore =
      manifest?.version == 'v1.19.35' &&
      manifest?.binarySha256 ==
          'c9fd94ddd922bbf0151d046f3b3db4f4be02da9f8bfc32cf288acde0cd507f27' &&
      baseline.geo.length == expectedFiles.length &&
      baseline.geo.every((entry) => expectedFiles.contains(entry.name));
  record('T08.geo-release', baseline, baseline.ok && knownCore);
  if (!baseline.ok || !knownCore || manifest == null) return checks;

  await fixture.create();
  await release.binary.copy(
    fixture.uri.resolve(manifest.binaryName).toFilePath(),
  );
  await File.fromUri(releaseCore.uri.resolve('manifest.json'))
      .copy(fixture.uri.resolve('manifest.json').toFilePath());
  final copiedGeo = <File>[];
  for (final name in expectedFiles) {
    final nested = File.fromUri(releaseCore.uri.resolve('geodata/$name'));
    final source = await nested.exists()
        ? nested
        : File.fromUri(releaseCore.uri.resolve(name));
    copiedGeo.add(await source.copy(fixture.uri.resolve(name).toFilePath()));
  }
  final copiedBaseline = await copy.verify();
  record('T08.geo-copy-control', copiedBaseline, copiedBaseline.ok);

  // Probe the same copied executable at the same path with only the
  // fixture's region files removed, even if the copy control failed.
  for (final file in copiedGeo) {
    await file.delete();
  }
  final negative = await copy.verify();
  record(
    'T08.geo-missing',
    negative,
    !negative.ok &&
        negative.binaryOk &&
        negative.versionOk &&
        !negative.geoOk &&
        negative.geo.length == expectedFiles.length &&
        negative.geo.every(
          (entry) => !entry.ok && entry.detail == '缺少区域数据 ${entry.name}',
        ) &&
        negative.detail.startsWith('缺少区域数据 '),
  );
  return checks;
}

Future<void> main(List<String> args) async {
  final lab = File(Platform.resolvedExecutable).parent;
  String? option(String key) {
    for (final arg in args) {
      if (arg.startsWith('--$key=')) return arg.substring(key.length + 3);
    }
    return null;
  }

  final release = Directory(
    option('core') ??
        lab.uri
            .resolve('ProxApp/client/build/windows/x64/runner/Release/core/')
            .toFilePath(),
  ).absolute;
  final report = File(
    option('report') ??
        lab.uri
            .resolve('ProxApp/tool/phase2_geo_missing_report.json')
            .toFilePath(),
  ).absolute;
  final checks = <Map<String, Object?>>[];
  Directory? scratch;
  try {
    scratch = await Directory.systemTemp.createTemp('yunxian-t08-');
    checks.addAll(await runGeoMissing(release, scratch));
  } catch (error) {
    checks.add({'id': 'T08.harness', 'passed': false, 'detail': '$error'});
  } finally {
    if (scratch != null) {
      try {
        await scratch.delete(recursive: true);
        checks.add({'id': 'T08.cleanup', 'passed': true});
      } catch (error) {
        checks.add({'id': 'T08.cleanup', 'passed': false, 'detail': '$error'});
      }
    }
  }
  final passed = checks.where((entry) => entry['passed'] == true).length;
  final complete = checks.length == 4 && passed == 4;
  await report.parent.create(recursive: true);
  await report.writeAsString(
    const JsonEncoder.withIndent('  ').convert({
      'schema': 1,
      'phase': 2,
      'test': 'T08.geo-missing',
      'generatedAt': DateTime.now().toUtc().toIso8601String(),
      'os': Platform.operatingSystemVersion,
      'computerName': Platform.environment['COMPUTERNAME'],
      'sourceCore': release.path,
      'passed': passed,
      'failed': checks.length - passed,
      'complete': complete,
      'checks': checks,
    }),
  );
  for (final check in checks) {
    stdout.writeln(
      '[${check['passed'] == true ? 'PASS' : 'FAIL'}] ${check['id']} ${check['detail'] ?? ''}',
    );
  }
  stdout.writeln('T08 GEO-MISSING ${complete ? 'PASS' : 'FAIL'}');
  stdout.writeln('REPORT ${report.path}');
  if (!complete) exitCode = 1;
}
