// Offline interoperability check for the shipping .NET utility and Dart stores.
// Run with dart tool/phase6_backup.dart <path-to-YunxianBackup.exe>.
import 'dart:io';

import 'package:yunxian/domain/rules.dart';
import 'package:yunxian/domain/server.dart';
import 'package:yunxian/infrastructure/mihomo/core_locator.dart';
import 'package:yunxian/infrastructure/security/device_key_store.dart';
import 'package:yunxian/infrastructure/storage/rule_repository.dart';
import 'package:yunxian/infrastructure/storage/server_repository.dart';

Future<void> main(List<String> args) async {
  if (!Platform.isWindows ||
      args.length != 1 ||
      !File(args.single).existsSync()) {
    throw ArgumentError('请指定已构建的 YunxianBackup.exe');
  }
  final utility = File(args.single).absolute;
  final temp = await Directory.systemTemp.createTemp('yunxian-roundtrip-');
  AppPaths paths(String name) =>
      AppPaths(root: Directory('${temp.path}/$name'), coreDir: temp);
  final source = paths('模拟旧版');
  final target = paths('恢复目标');
  Future<void> run(String action, AppPaths profile) async {
    final result = await Process.run(
      utility.path,
      [action, '${temp.path}/profile.yxbak'],
      environment: {'YUNXIAN_APP_DATA': profile.root.path},
    );
    if (result.exitCode != 0) {
      throw StateError('$action 失败，退出码 ${result.exitCode}');
    }
  }

  try {
    final device = await FileDeviceKeyStore(directory: source.keysDir)
        .create('interop');
    final server = ServerProfile(
      id: 'fixture',
      label: '测试服务器',
      endpoint: 'example.invalid:51820',
      publicKey: device.publicKey,
      deviceId: 'interop',
      keyRef: device.keyRef,
      addresses: const ['192.0.2.2/32'],
    );
    await JsonServerRepository(source.serversFile).save(server);
    final policy = upsertRule(
      const PolicyRuleSet(),
      kind: RuleKind.domain,
      target: 'example.invalid',
      action: RuleAction.direct,
    );
    await JsonRuleRepository(source.rulesFile).save(policy);
    await run('--backup', source);
    await run('--restore', target);
    final restored = (await JsonServerRepository(
      target.serversFile,
    ).list()).single;
    final identity = await FileDeviceKeyStore(directory: target.keysDir)
        .readPublicKey(restored.keyRef);
    final rules = await JsonRuleRepository(target.rulesFile).load();
    if (identity != device.publicKey ||
        restored.label != server.label ||
        restored.endpoint != server.endpoint ||
        restored.keyRef != server.keyRef ||
        rules.encode() != policy.encode()) {
      throw StateError('恢复后设备身份、服务器资料或规则发生变化');
    }
    stdout.writeln('PASS Dart → YunxianBackup → Dart 设备公钥、服务器和规则一致');
  } finally {
    await temp.delete(recursive: true);
  }
}
