// Windows-only fixtures. All traffic uses loopback. wg-peer binds a dynamic
// wildcard UDP port and authorizes only this test's temporary client key.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunxian/domain/server.dart';
import 'package:yunxian/infrastructure/mihomo/core_locator.dart';
import 'package:yunxian/infrastructure/platform/system_proxy.dart';
import 'package:yunxian/infrastructure/windows/windows_network_engine.dart';

import '../test/support/fakes.dart';

Future<WindowsNetworkEngine> createIsolatedEngine() async {
  final root = await Directory.systemTemp.createTemp('yx-traffic-');
  addTearDown(() => root.delete(recursive: true));
  return WindowsNetworkEngine(
    paths: AppPaths(root: root, coreDir: Directory('assets/core').absolute),
    proxy: SystemProxyAdapter(MemoryRegistryStore()),
    tickInterval: const Duration(milliseconds: 150),
  );
}

Future<void> registerLoopbackPeer(
  WindowsNetworkEngine engine,
  int originPort, {
  required String id,
}) async {
  final executable = File('../.cache/wg-peer-phase6.exe').absolute;
  expect(executable.existsSync(), isTrue, reason: '缺少本机受控 WireGuard 测试端');
  final device = await engine.keyStore.create(id);
  final server = await X25519().newKeyPair();
  final Process peer;
  try {
    peer = await Process.start(executable.path, [
      '-private-key',
      base64.encode(await server.extractPrivateKeyBytes()),
      '-peer-public-key',
      device.publicKey,
      '-listen-port',
      '0',
      '-target',
      '127.0.0.1:$originPort',
      '-local-ip',
      '198.51.100.2',
    ]);
  } on ProcessException {
    // A ProcessException can include the arguments with the fixture key.
    throw StateError('本机受控 WireGuard 测试端启动失败');
  }
  addTearDown(() async {
    peer.kill();
    await peer.exitCode.timeout(const Duration(seconds: 5));
  });
  unawaited(peer.stderr.drain<void>());
  final ready = Completer<int>();
  peer.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((
    line,
  ) {
    final match = RegExp(r'^WIREGUARD_PEER_READY listen=0\.0\.0\.0:(\d+) ')
        .firstMatch(line);
    if (match != null && !ready.isCompleted) {
      ready.complete(int.parse(match[1]!));
    }
  });
  final port = await ready.future.timeout(const Duration(seconds: 10));
  expect(port, inInclusiveRange(1, 65535), reason: '请用当前源码构建支持动态端口的测试端');
  await engine.servers.save(
    ServerProfile(
      id: id,
      label: id,
      endpoint: '127.0.0.1:$port',
      publicKey: base64.encode((await server.extractPublicKey()).bytes),
      deviceId: id,
      keyRef: device.keyRef,
      addresses: const ['172.16.0.2/32', 'fd00::2/128'],
      healthCheckUrl: 'http://198.51.100.2:8080/health?peer=$id',
    ),
  );
}
