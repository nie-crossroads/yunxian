// Acceptance helper: starts a real direct-mode session using an isolated test
// registry key and waits forever. The parent acceptance harness hard-kills this
// process to simulate an application crash while the kernel keeps running.
import 'dart:async';
import 'dart:io';

import 'package:yunxian/domain/session.dart';
import 'package:yunxian/infrastructure/mihomo/core_locator.dart';
import 'package:yunxian/infrastructure/platform/system_proxy.dart';
import 'package:yunxian/infrastructure/platform/windows_registry.dart';
import 'package:yunxian/infrastructure/windows/windows_network_engine.dart';

Future<void> main(List<String> args) async {
  String opt(String name) => args
      .firstWhere((a) => a.startsWith('--$name='))
      .substring(name.length + 3);
  final root = Directory(opt('root'));
  final core = Directory(opt('core'));
  final subKey = opt('subkey');
  final paths = AppPaths(root: root, coreDir: core);
  final registry = WindowsRegistryStore();
  registry.ensureKey(subKey);
  registry.write(subKey, 'ProxyEnable', const RegistryValue.dword(0));
  registry.write(
    subKey,
    'ProxyServer',
    const RegistryValue.string('old.proxy:3128'),
  );
  registry.delete(subKey, 'ProxyOverride');
  final engine = WindowsNetworkEngine(
    paths: paths,
    proxy: SystemProxyAdapter(registry, subKey: subKey),
  );
  await engine.activate(
    const SessionPlan(
      sessionId: 42,
      revision: 1,
      mode: RouteMode.direct,
      tun: false,
      proxy: true,
      lan: true,
    ),
  );
  stdout.writeln('CRASH_HELPER_READY');
  await stdout.flush();
  await Completer<void>().future;
}
