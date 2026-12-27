import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:yunxian/domain/server.dart';
import 'package:yunxian/infrastructure/mihomo/core_locator.dart';
import 'package:yunxian/infrastructure/mihomo/loopback_ports.dart';
import 'package:yunxian/infrastructure/mihomo/mihomo_process.dart';
import 'package:yunxian/infrastructure/mihomo/server_prober.dart';
import 'package:yunxian/infrastructure/security/device_key_store.dart';

import 'support/fakes.dart';

Future<void> _bindAndClose(int port) async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
  await socket.close();
}

class _Locator extends CoreLocator {
  _Locator(super.paths);

  @override
  Future<CoreVerification> prepareHome() async => CoreVerification(
    manifest: loadManifest(),
    binaryOk: true,
    binaryDetail: null,
    versionOutput: null,
    versionOk: true,
    geo: const [GeoVerification(name: 'test', ok: true, detail: null)],
  );
}

class _Keys extends FileDeviceKeyStore {
  _Keys({required super.directory});

  @override
  Future<Uint8List> resolve(String keyRef) async =>
      Uint8List.fromList(List.filled(32, 7));
}

// Verify the hand-off to Mihomo without running an executable or contacting
// the configured server. Failing startup also exercises the cleanup path.
class _CheckHandoff implements CoreProcessLauncher {
  final ports = <int>[];

  @override
  Future<CoreProcessHandle> start({
    required String executable,
    required List<String> arguments,
    required String workingDirectory,
  }) async {
    final config = await File(arguments.last).readAsLines();
    for (final line in config) {
      if (line.startsWith('mixed-port:') ||
          line.startsWith('external-controller:')) {
        final port = int.parse(line.split(':').last.trim());
        await _bindAndClose(port);
        ports.add(port);
      }
    }
    throw const CoreProcessStartException('synthetic');
  }
}

void main() {
  test('两个回环端口均保留至显式释放，重复释放安全', () async {
    final ports = LoopbackPorts();
    addTearDown(ports.release);
    final pair = await ports.reserve();
    expect(pair.mixed, isNot(pair.controller));
    await expectLater(ports.reserve(), throwsStateError);
    for (final port in [pair.mixed, pair.controller]) {
      await expectLater(_bindAndClose(port), throwsA(isA<SocketException>()));
    }
    await ports.release();
    await ports.release();
    await _bindAndClose(pair.mixed);
    await _bindAndClose(pair.controller);
  });

  test('注入端口分配器时跳过无效值、重复值和上轮端口', () async {
    final values = [0, 65536, -1, 1111, 1111, 2222, 2222, 1111, 3333, 4444];
    final ports = LoopbackPorts(() async => values.removeAt(0));
    expect(await ports.reserve(), (mixed: 1111, controller: 2222));
    await ports.release();
    expect(await ports.reserve(), (mixed: 3333, controller: 4444));
    await ports.release();
    expect(values, isEmpty);
  });

  test('预留中断会清理已绑定的监听，允许随后重新申请', () async {
    final ports = LoopbackPorts();
    addTearDown(ports.release);
    var checks = 0;
    await expectLater(
      ports.reserve(
        check: () {
          if (++checks == 2) throw StateError('cancelled');
        },
      ),
      throwsStateError,
    );
    final pair = await ports.reserve();
    expect(pair.mixed, isNot(pair.controller));
  });

  for (final repeated in [true, false]) {
    test(
      repeated ? '延迟和测速的重复端口分配均有界失败' : '延迟和测速均在内核启动前释放端口，启动失败后清理配置',
      () async {
        final root = await Directory.systemTemp.createTemp('yunxian-ports-');
        final paths = AppPaths(root: root, coreDir: Directory('assets/core'));
        final launcher = _CheckHandoff();
        var calls = 0;
        final prober = MihomoServerProber(
          paths: paths,
          locator: _Locator(paths),
          launcher: launcher,
          keyStore: _Keys(directory: paths.keysDir),
          portAllocator: repeated
              ? () async {
                  if (++calls > 16) throw StateError('unbounded allocation');
                  return 12345;
                }
              : null,
        );
        addTearDown(() async {
          await prober.shutdown();
          await root.delete(recursive: true);
        });
        final profile = ServerProfile.fromJson({
          ...testServer('fixture').toJson(),
          'publicKey': base64.encode(List.filled(32, 3)),
        });
        expect(
          (await prober.probeLatency([profile])).single.reachable,
          isFalse,
        );
        expect((await prober.speedTest(profile)).ok, isFalse);
        if (repeated) {
          expect(calls, inInclusiveRange(4, 16));
          expect(launcher.ports, isEmpty);
        } else {
          expect(launcher.ports.toSet(), hasLength(4));
          expect(paths.runtimeDir.listSync(), isEmpty);
        }
      },
    );
  }
}
