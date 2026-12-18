import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yunxian/domain/engine.dart';
import 'package:yunxian/infrastructure/platform/recovery_journal.dart';
import 'package:yunxian/infrastructure/platform/system_proxy.dart';
import 'package:yunxian/infrastructure/platform/windows_registry.dart';

import 'support/fakes.dart';

class FlakyRegistryStore extends MemoryRegistryStore {
  String? failWriteName;
  int failuresLeft = 0;

  @override
  void write(String subKey, String name, RegistryValue value) {
    if (name == failWriteName && failuresLeft > 0) {
      failuresLeft--;
      throw const RegistryException('set', 5);
    }
    super.write(subKey, name, value);
  }
}

void main() {
  late MemoryRegistryStore registry;
  late SystemProxyAdapter adapter;
  late Directory temp;
  late RecoveryJournal journal;

  setUp(() {
    registry = MemoryRegistryStore();
    registry.seed(internetSettingsKey, {
      'ProxyEnable': const RegistryValue.dword(0),
      'ProxyServer': const RegistryValue.string('old.proxy:3128'),
    });
    adapter = SystemProxyAdapter(registry);
    temp = Directory.systemTemp.createTempSync('yunxian-journal-');
    journal = RecoveryJournal(File('${temp.path}/system-recovery.json'));
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  RecoveryRecord recordFor(int port) {
    final record = RecoveryRecord(
      sessionId: 3,
      createdAt: DateTime.utc(2026, 12, 18),
      subKey: internetSettingsKey,
      mixedPort: port,
      items: adapter.buildItems(port: port),
    );
    return record;
  }

  test('预检拒绝已启用代理或自动配置脚本，且不写任何值', () {
    registry.seed(internetSettingsKey, {
      'ProxyEnable': const RegistryValue.dword(1),
      'ProxyServer': const RegistryValue.string('corp.proxy:8080'),
    });
    expect(
      () => adapter.ensureNoConflict(),
      throwsA(
        isA<ProxyConflict>().having(
          (e) => e.message,
          'message',
          allOf(contains('corp.proxy:8080'), contains('关闭')),
        ),
      ),
    );
    expect(registry.writes, isEmpty);

    registry.seed(internetSettingsKey, {
      'ProxyEnable': const RegistryValue.dword(0),
      'AutoConfigUrl': const RegistryValue.string(
        'http://pac.example/proxy.pac',
      ),
    });
    expect(
      () => adapter.ensureNoConflict(),
      throwsA(
        isA<ProxyConflict>().having(
          (e) => e.message,
          'message',
          contains('自动代理'),
        ),
      ),
    );
    expect(registry.writes, isEmpty);
  });

  test('应用只写三个归属项，恢复按项写回原值并删除原本不存在的值', () async {
    final record = recordFor(17891);
    await journal.save(record);
    expect(
      registry.read(internetSettingsKey, 'ProxyEnable'),
      const RegistryValue.dword(0),
    );
    adapter.apply(record);
    expect(
      registry.read(internetSettingsKey, 'ProxyEnable'),
      const RegistryValue.dword(1),
    );
    expect(
      registry.read(internetSettingsKey, 'ProxyServer'),
      const RegistryValue.string('127.0.0.1:17891'),
    );
    expect(
      registry.read(internetSettingsKey, 'ProxyOverride'),
      const RegistryValue.string(defaultProxyBypass),
    );
    expect(registry.read(internetSettingsKey, 'AutoConfigUrl'), isNull);
    expect(registry.notifications, 1);

    final report = await adapter.restore(journal, record);
    expect(report.hasPending, isFalse);
    expect(
      report.items.every((item) => item.state == RecoveryItemState.restored),
      isTrue,
    );
    expect(
      registry.read(internetSettingsKey, 'ProxyEnable'),
      const RegistryValue.dword(0),
    );
    expect(
      registry.read(internetSettingsKey, 'ProxyServer'),
      const RegistryValue.string('old.proxy:3128'),
    );
    expect(registry.read(internetSettingsKey, 'ProxyOverride'), isNull);
    expect(
      journal.current!.items.every(
        (item) => item.state == RecoveryItemState.restored,
      ),
      isTrue,
    );
    // Repeating cleanup is a no-op.
    final writesBefore = registry.writes.length;
    final second = await adapter.restore(journal, record);
    expect(second.hasPending, isFalse);
    expect(registry.writes.length, writesBefore);
  });

  test('会话期间被其他程序修改的项保留新值并标记外部修改', () async {
    final record = recordFor(17891);
    await journal.save(record);
    adapter.apply(record);
    // The user changes the proxy server while the session is active.
    registry.write(
      internetSettingsKey,
      'ProxyServer',
      const RegistryValue.string('user.new.proxy:9999'),
    );
    final report = await adapter.restore(journal, record);
    expect(report.hasPending, isFalse);
    final byKind = {for (final item in report.items) item.kind: item};
    expect(
      byKind[RecoveryItemKind.proxyServer]!.state,
      RecoveryItemState.externalChanged,
    );
    expect(
      byKind[RecoveryItemKind.proxyEnable]!.state,
      RecoveryItemState.restored,
    );
    expect(
      byKind[RecoveryItemKind.proxyOverride]!.state,
      RecoveryItemState.restored,
    );
    expect(
      registry.read(internetSettingsKey, 'ProxyServer'),
      const RegistryValue.string('user.new.proxy:9999'),
    );
    expect(
      registry.read(internetSettingsKey, 'ProxyEnable'),
      const RegistryValue.dword(0),
    );
    expect(report.summary, contains('保留'));
  });

  test('部分项写回失败保留待恢复项，可重试且不重复处理已完成项', () async {
    final flaky = FlakyRegistryStore()
      ..seed(internetSettingsKey, {
        'ProxyEnable': const RegistryValue.dword(0),
        'ProxyServer': const RegistryValue.string('old.proxy:3128'),
      });
    final flakyAdapter = SystemProxyAdapter(flaky);
    final record = RecoveryRecord(
      sessionId: 4,
      createdAt: DateTime.utc(2026, 12, 18),
      subKey: internetSettingsKey,
      mixedPort: 17891,
      items: flakyAdapter.buildItems(port: 17891),
    );
    await journal.save(record);
    flakyAdapter.apply(record);
    flaky.failWriteName = 'ProxyServer';
    flaky.failuresLeft = 1;
    final first = await flakyAdapter.restore(journal, record);
    expect(first.hasPending, isTrue);
    final server = first.items.singleWhere(
      (i) => i.kind == RecoveryItemKind.proxyServer,
    );
    expect(server.state, RecoveryItemState.failed);
    expect(server.detail, contains('5'));
    expect(
      flaky.read(internetSettingsKey, 'ProxyEnable'),
      const RegistryValue.dword(0),
      reason: '其他项仍按项撤销',
    );
    expect(
      flaky.read(internetSettingsKey, 'ProxyServer'),
      const RegistryValue.string('127.0.0.1:17891'),
    );

    // Persisted progress survived a fresh journal read.
    final reloaded = await RecoveryJournal(journal.file).load();
    final reloadedServer = reloaded!.items.singleWhere(
      (i) => i.kind == RecoveryItemKind.proxyServer,
    );
    expect(reloadedServer.state, RecoveryItemState.failed);
    expect(
      reloaded.items
          .singleWhere((i) => i.kind == RecoveryItemKind.proxyEnable)
          .state,
      RecoveryItemState.restored,
    );

    final writesBeforeRetry = flaky.writes.length;
    final second = await flakyAdapter.restore(journal, reloaded);
    expect(second.hasPending, isFalse);
    expect(
      flaky.read(internetSettingsKey, 'ProxyServer'),
      const RegistryValue.string('old.proxy:3128'),
    );
    expect(flaky.writes.length - writesBeforeRetry, 1, reason: '只重试之前失败的项');
  });

  test('恢复日志可原子往返并保留核心归属信息', () async {
    final record = recordFor(17891)
      ..core = const CoreOwnership(
        pid: 4321,
        path: r'C:\Program Files\Yunxian\core\mihomo.exe',
        home: r'C:\Users\x\AppData\Local\Yunxian\mihomo',
      )
      ..runtimeFiles = [r'C:\tmp\session.yaml'];
    await journal.save(record);
    final loaded = await RecoveryJournal(journal.file).load();
    expect(loaded!.core!.pid, 4321);
    expect(loaded.items, hasLength(3));
    expect(loaded.items.first.original, const RegistryValue.dword(0));
    expect(loaded.items.last.original, isNull);
    expect(loaded.runtimeFiles, [r'C:\tmp\session.yaml']);
    await journal.clear();
    expect(await RecoveryJournal(journal.file).load(), isNull);
  });

  test('Windows 注册表 FFI 读写删往返且只操作测试子键', () {
    final store = WindowsRegistryStore();
    final key =
        'Software\\Yunxian\\Tests\\${DateTime.now().microsecondsSinceEpoch}';
    try {
      expect(store.read(key, 'ProxyEnable'), isNull);
      store.ensureKey(key);
      expect(store.read(key, 'ProxyEnable'), isNull, reason: '新键中值不存在');
      store.write(key, 'ProxyEnable', const RegistryValue.dword(1));
      store.write(
        key,
        'ProxyServer',
        const RegistryValue.string('127.0.0.1:17891'),
      );
      expect(store.read(key, 'ProxyEnable'), const RegistryValue.dword(1));
      expect(
        store.read(key, 'ProxyServer'),
        const RegistryValue.string('127.0.0.1:17891'),
      );
      store.write(key, 'ProxyEnable', const RegistryValue.dword(0));
      expect(store.read(key, 'ProxyEnable'), const RegistryValue.dword(0));
      store.delete(key, 'ProxyServer');
      expect(store.read(key, 'ProxyServer'), isNull);
      store.delete(key, 'ProxyServer'); // idempotent on missing value
      store.write(
        key,
        'AutoConfigUrl',
        const RegistryValue(2, '%APPDATA%\\test.pac'),
      );
      expect(
        store.read(key, 'AutoConfigUrl'),
        const RegistryValue(2, '%APPDATA%\\test.pac'),
      );
    } finally {
      store.deleteTree(key);
    }
    expect(store.read(key, 'ProxyEnable'), isNull);
  });
}
