import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yunxian/application/server_coordinator.dart';
import 'package:yunxian/application/server_ports.dart';
import 'package:yunxian/application/session_controller.dart';
import 'package:yunxian/domain/server.dart';
import 'package:yunxian/features/settings/server_settings_page.dart';
import 'package:yunxian/infrastructure/mihomo/core_locator.dart';
import 'package:yunxian/infrastructure/storage/server_repository.dart';
import 'package:yunxian/infrastructure/windows/windows_network_engine.dart';

import 'support/fakes.dart';

class _FailedRefresh extends EventEngine {
  bool fail = false;

  @override
  Future<EngineSnapshot?> inspect() async {
    if (fail) throw StateError('offline test');
    return super.inspect();
  }
}

Future<void> _waitFor(WidgetTester tester, Finder target) async {
  for (var i = 0; i < 100 && target.evaluate().isEmpty; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(target, findsWidgets);
  await tester.pumpAndSettle();
}

void main() {
  late AppPaths paths;
  late WindowsNetworkEngine engine;
  late JsonServerRepository repository;

  setUp(() {
    final root = Directory.systemTemp.createTempSync('yunxian-delete-');
    paths = AppPaths(root: root, coreDir: Directory('assets/core'));
    paths.keysDir.createSync();
    engine = WindowsNetworkEngine(paths: paths);
    repository = engine.servers;
  });

  tearDown(() => paths.root.deleteSync(recursive: true));

  File keyFile(String id) => File('${paths.keysDir.path}/$id.key');

  void seed(List<ServerProfile> profiles) {
    paths.serversFile.writeAsStringSync(
      jsonEncode({'schema': 1, 'servers': profiles}),
    );
  }

  Future<ProviderContainer> mount(
    WidgetTester tester, {
    EventEngine? session,
    FakeServerProber? prober,
  }) async {
    final fake = session ?? EventEngine();
    addTearDown(fake.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          networkEngineProvider.overrideWithValue(fake),
          serverCatalogProvider.overrideWithValue(repository),
          serverProberProvider.overrideWithValue(prober ?? FakeServerProber()),
        ],
        child: MaterialApp(home: ServerSettingsPage(engine: engine)),
      ),
    );
    await _waitFor(tester, find.text('删除'));
    return ProviderScope.containerOf(
      tester.element(find.byType(ServerSettingsPage)),
    );
  }

  test('删除唯一资料后清理真实的临时设备密钥，自检失败不误报为删除失败', () async {
    final device = await engine.keyStore.create('delete-test');
    final profile = ServerProfile.fromJson({
      ...testServer('a').toJson(),
      'keyRef': device.keyRef,
    });
    await repository.save(profile);
    final session = _FailedRefresh();
    addTearDown(session.dispose);
    final app = ProviderContainer(
      overrides: [
        networkEngineProvider.overrideWithValue(session),
        serverCatalogProvider.overrideWithValue(repository),
      ],
    );
    addTearDown(app.dispose);
    final controller = app.read(sessionProvider.notifier);
    await app.read(serverCoordinatorProvider.notifier).ensureLoaded();
    expect(
      await engine.keyStore.readPublicKey(device.keyRef),
      device.publicKey,
    );
    session.fail = true;
    await controller.configureServers(() async {
      expect(
        await repository.remove(profile.id, keyStore: engine.keyStore),
        ServerRemoval.keyRemoved,
      );
    });
    expect(keyFile(device.keyRef).existsSync(), isFalse);
    expect(app.read(serverCoordinatorProvider).profiles, isEmpty);
    expect(app.read(sessionProvider).engine?.detail, contains('自检失败'));
    expect(controller.canConfigureServers, isTrue);
  });

  test('删除非首选时保留其他资料、大小写不同的共享密钥和已导出备份', () async {
    final shared = ServerProfile.fromJson({
      ...testServer('b').toJson(),
      'keyRef': 'A',
    });
    seed([testServer('a'), shared, testServer('c')]);
    keyFile('A').writeAsStringSync('shared');
    final backup = File('${paths.root.path}/before.yxbak')
      ..writeAsStringSync('backup');
    expect(
      await repository.remove('b', keyStore: engine.keyStore),
      ServerRemoval.keyRetained,
    );
    expect((await repository.list()).map((p) => p.id), ['a', 'c']);
    expect(keyFile('A').readAsStringSync(), 'shared');
    expect(backup.readAsStringSync(), 'backup');
  });

  test('确认后资料变化、标识重复或保存失败时不删除密钥', () async {
    final before = [testServer('a')];
    final changed = testServer('a', label: '新资料');
    keyFile('a').writeAsStringSync('keep');
    seed([changed]);
    await expectLater(
      repository.remove(
        'a',
        expectedProfiles: before,
        keyStore: engine.keyStore,
      ),
      throwsStateError,
    );
    expect((await repository.list()).single.label, '新资料');
    seed([...before, changed]);
    await expectLater(
      repository.remove('a', keyStore: engine.keyStore),
      throwsStateError,
    );
    expect(await repository.list(), hasLength(2));
    seed(before);
    Directory('${paths.serversFile.path}.tmp').createSync();
    await expectLater(
      repository.remove('a', keyStore: engine.keyStore),
      throwsA(isA<FileSystemException>()),
    );
    expect((await repository.list()).single.id, 'a');
    expect(keyFile('a').readAsStringSync(), 'keep');
  });

  testWidgets('取消删除不更改资料，删除当前服务器后选中余下首项，删除最后一台清空测速和选择', (tester) async {
    seed([testServer('a', label: '主机'), testServer('b', label: '备用机')]);
    keyFile('a').writeAsStringSync('first');
    keyFile('b').writeAsStringSync('second');
    final container = await mount(tester);
    await tester.tap(find.text('删除').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('将选中「备用机」'), findsOneWidget);
    expect(find.textContaining('服务器端移除'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect((await tester.runAsync(repository.list))!, hasLength(2));
    expect(keyFile('a').readAsStringSync(), 'first');

    await tester.tap(find.text('删除').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认删除'));
    await _waitFor(tester, find.textContaining('单机显示可用性'));
    expect(container.read(serverCoordinatorProvider).selectedId, 'b');
    expect((await tester.runAsync(repository.list))!.single.id, 'b');
    expect(keyFile('a').existsSync(), isFalse);
    expect(keyFile('b').readAsStringSync(), 'second');
    await tester.tap(find.text('测试延迟'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('限量测速'));
    await tester.pumpAndSettle();
    expect(container.read(serverCoordinatorProvider).speedTest?.serverId, 'b');

    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(find.textContaining('最后一台服务器'), findsOneWidget);
    await tester.tap(find.text('确认删除'));
    await _waitFor(tester, find.text('添加本人部署的 WireGuard 服务器。'));
    final pool = container.read(serverCoordinatorProvider);
    expect(pool.selectedProfile, isNull);
    expect(pool.health, isEmpty);
    expect(pool.speedTest, isNull);
    expect(await tester.runAsync(repository.list), isEmpty);
    expect(keyFile('b').existsSync(), isFalse);
  });

  testWidgets('未能清理密钥时提示部分失败，刷新已提交的服务器列表', (tester) async {
    seed([testServer('a')]);
    final unexpected = Directory(keyFile('a').path)..createSync();
    final container = await mount(tester);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认删除'));
    await _waitFor(tester, find.textContaining('设备密钥未能清理'));
    expect(container.read(serverCoordinatorProvider).profiles, isEmpty);
    expect(unexpected.existsSync(), isTrue);
  });

  testWidgets('探测时禁用删除，确认期间托盘发起连接时再次检查会话锁', (tester) async {
    seed([testServer('a')]);
    final session = EventEngine();
    final pending = Completer<List<ServerProbeResult>>();
    final prober = FakeServerProber()..onProbe = (_, _) => pending.future;
    final container = await mount(tester, session: session, prober: prober);
    final delete = find.widgetWithText(TextButton, '删除');
    await tester.tap(find.text('测试延迟'));
    await tester.pump();
    expect(tester.widget<TextButton>(delete).onPressed, isNull);
    pending.complete([]);
    await tester.pumpAndSettle();
    await tester.tap(delete);
    await tester.pumpAndSettle();
    container.read(sessionProvider.notifier).toggle();
    await tester.pump();
    await tester.tap(find.text('确认删除'));
    await tester.pumpAndSettle();
    expect(find.textContaining('请先断开当前会话'), findsOneWidget);
    expect(tester.widget<TextButton>(delete).onPressed, isNull);
    session.pending.single.complete();
    await tester.pumpAndSettle();
    expect(tester.widget<TextButton>(delete).onPressed, isNull);
    expect((await tester.runAsync(repository.list))!.single.id, 'a');
  });
}
