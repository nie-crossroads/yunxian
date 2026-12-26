import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yunxian/application/server_coordinator.dart';
import 'package:yunxian/application/session_controller.dart';
import 'package:yunxian/domain/server.dart';
import 'package:yunxian/features/settings/server_settings_page.dart';
import 'package:yunxian/infrastructure/mihomo/core_locator.dart';
import 'package:yunxian/infrastructure/security/device_key_store.dart';
import 'package:yunxian/infrastructure/storage/server_repository.dart';
import 'package:yunxian/infrastructure/windows/windows_network_engine.dart';

import 'support/fakes.dart';

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 40; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump(const Duration(milliseconds: 20));
  }
}

Future<void> _fillAddresses(WidgetTester tester, String value) async {
  final fields = find.byType(TextFormField);
  expect(fields, findsNWidgets(5));
  await tester.enterText(fields.at(4), value);
}

Future<void> _saveEditor(WidgetTester tester) async {
  await tester.tap(find.widgetWithText(FilledButton, '保存'));
  await _settle(tester);
}

void main() {
  testWidgets('服务器编辑保留自定义路由并按地址族增删默认路由，设备公钥不变', (tester) async {
    final temp = Directory.systemTemp.createTempSync(
      'yunxian-server-settings-',
    );
    addTearDown(() async {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      try {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      } on FileSystemException {
        // Windows may still hold the repository lock briefly after the test.
      }
    });
    final paths = AppPaths(root: temp, coreDir: Directory('assets/core'));
    final store = FileDeviceKeyStore(directory: paths.keysDir);
    final repository = JsonServerRepository(paths.serversFile);
    final key = (await tester.runAsync(() async {
      final created = await store.create('windows-main');
      await repository.save(
        ServerProfile(
          id: 'aws-sydney',
          label: '旧 AWS 条目',
          endpoint: '192.0.2.1:51820',
          publicKey: created.publicKey,
          deviceId: 'windows-main',
          keyRef: created.keyRef,
          addresses: const ['10.88.77.2/32'],
          allowedRoutes: const ['10.88.77.0/24'],
          country: '测试地区',
        ),
      );
      return created;
    }))!;
    final engine = WindowsNetworkEngine(paths: paths);
    final fake = EventEngine();
    addTearDown(fake.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          networkEngineProvider.overrideWithValue(fake),
          serverCatalogProvider.overrideWithValue(repository),
        ],
        child: MaterialApp(home: ServerSettingsPage(engine: engine)),
      ),
    );
    await _settle(tester);

    // Old entry is readable in the existing list.
    expect(find.text('旧 AWS 条目'), findsOneWidget);
    expect(find.textContaining('192.0.2.1:51820'), findsOneWidget);
    expect(find.textContaining('测试地区'), findsOneWidget);
    expect(find.textContaining('当前服务器'), findsOneWidget);

    // Same-family address edit keeps the narrow custom route and the key.
    await tester.tap(find.widgetWithText(TextButton, '编辑'));
    await _settle(tester);
    expect(find.text('编辑服务器'), findsOneWidget);
    final nameField = tester.widget<TextFormField>(
      find.byType(TextFormField).at(0),
    );
    expect(nameField.controller!.text, '旧 AWS 条目');
    await _fillAddresses(tester, '10.88.77.22/32');
    await _saveEditor(tester);
    var saved = (await tester.runAsync(repository.list))!.single;
    expect(saved.addresses, ['10.88.77.22/32']);
    expect(saved.allowedRoutes, ['10.88.77.0/24']);
    expect(saved.keyRef, key.keyRef);
    expect(
      await tester.runAsync(() => store.readPublicKey(saved.keyRef)),
      key.publicKey,
    );

    // Adding an IPv6 address keeps existing IPv4 routes and adds ::/0.
    await tester.tap(find.widgetWithText(TextButton, '编辑'));
    await _settle(tester);
    await _fillAddresses(tester, '10.88.77.22/32, fd00::2/128');
    await _saveEditor(tester);
    saved = (await tester.runAsync(repository.list))!.single;
    expect(saved.addresses, ['10.88.77.22/32', 'fd00::2/128']);
    expect(saved.allowedRoutes, ['10.88.77.0/24', '::/0']);
    expect(saved.keyRef, key.keyRef);
    expect(
      await tester.runAsync(() => store.readPublicKey(saved.keyRef)),
      key.publicKey,
    );

    // Removing IPv6 removes the IPv6 family route but keeps IPv4.
    await tester.tap(find.widgetWithText(TextButton, '编辑'));
    await _settle(tester);
    await _fillAddresses(tester, '10.88.77.22/32');
    await _saveEditor(tester);
    saved = (await tester.runAsync(repository.list))!.single;
    expect(saved.addresses, ['10.88.77.22/32']);
    expect(saved.allowedRoutes, ['10.88.77.0/24']);
    expect(saved.keyRef, key.keyRef);
    expect(
      await tester.runAsync(() => store.readPublicKey(saved.keyRef)),
      key.publicKey,
    );
  });

  testWidgets('新增服务器生成独立设备公钥，设为当前后重启仍保留', (tester) async {
    final temp = Directory.systemTemp.createTempSync('yunxian-server-select-');
    addTearDown(() async {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      try {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      } on FileSystemException {
        // Windows may still hold the repository lock briefly after the test.
      }
    });
    final paths = AppPaths(root: temp, coreDir: Directory('assets/core'));
    final store = FileDeviceKeyStore(directory: paths.keysDir);
    final repository = JsonServerRepository(paths.serversFile);
    final oldKey = (await tester.runAsync(() async {
      final created = await store.create('windows-main');
      await repository.save(
        ServerProfile(
          id: 'aws-sydney',
          label: 'AWS Sydney',
          endpoint: '192.0.2.1:51820',
          publicKey: created.publicKey,
          deviceId: 'windows-main',
          keyRef: created.keyRef,
          addresses: const ['10.88.77.2/32'],
          allowedRoutes: const ['0.0.0.0/0'],
        ),
      );
      return created;
    }))!;
    final engine = WindowsNetworkEngine(paths: paths);
    final fake = EventEngine();
    addTearDown(fake.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          networkEngineProvider.overrideWithValue(fake),
          serverCatalogProvider.overrideWithValue(repository),
        ],
        child: MaterialApp(home: ServerSettingsPage(engine: engine)),
      ),
    );
    await _settle(tester);

    await tester.tap(find.widgetWithText(FilledButton, '添加服务器'));
    await _settle(tester);
    expect(find.text('添加服务器'), findsWidgets);
    final fields = find.byType(TextFormField);
    expect(fields, findsNWidgets(5));
    await tester.enterText(fields.at(0), 'Test IPv6');
    await tester.enterText(fields.at(1), '192.0.2.2:51820');
    await tester.enterText(fields.at(2), '测试地区');
    await tester.enterText(fields.at(3), oldKey.publicKey);
    await tester.enterText(fields.at(4), '10.88.77.3/32, fd00::3/128');
    await tester.pump();
    await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(FilledButton, '保存'));
      await Future<void>.delayed(const Duration(milliseconds: 600));
    });
    await _settle(tester);
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1500)),
    );
    await _settle(tester);

    final profiles = (await tester.runAsync(repository.list))!;
    expect(profiles.map((p) => p.label), ['AWS Sydney', 'Test IPv6']);
    final created = profiles[1];
    expect(created.keyRef, isNot(oldKey.keyRef));
    expect(created.id, created.keyRef);
    expect(created.allowedRoutes, ['0.0.0.0/0', '::/0']);
    final createdPublic = (await tester.runAsync(
      () => store.readPublicKey(created.keyRef),
    ))!;
    expect(createdPublic, isNot(oldKey.publicKey));
    // The new-device dialog shows the same key that the store resolves.
    expect(find.text('设备公钥'), findsWidgets);
    if (find.byType(SelectableText).evaluate().isEmpty) {
      final texts = tester.allWidgets
          .whereType<Text>()
          .map((widget) => widget.data ?? widget.textSpan?.toPlainText())
          .whereType<String>()
          .join(' | ');
      debugPrint('AFTER ADD TEXTS: $texts');
    }
    final selectable = tester.widget<SelectableText>(
      find.byType(SelectableText),
    );
    expect(selectable.data, contains(createdPublic));
    expect(
      selectable.data,
      contains('AllowedIPs = 10.88.77.3/32, fd00::3/128'),
    );
    await tester.tap(find.widgetWithText(TextButton, '关闭'));
    await _settle(tester);

    final setCurrent = find.widgetWithText(TextButton, '设为当前');
    expect(setCurrent, findsOneWidget);
    await tester.ensureVisible(setCurrent);
    await tester.tap(setCurrent);
    await _settle(tester);
    expect((await tester.runAsync(repository.list))!.first.label, 'Test IPv6');

    // A fresh provider container and engine read the same persisted order.
    final restarted = WindowsNetworkEngine(paths: paths);
    final secondFake = EventEngine();
    addTearDown(secondFake.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          networkEngineProvider.overrideWithValue(secondFake),
          serverCatalogProvider.overrideWithValue(
            JsonServerRepository(paths.serversFile),
          ),
        ],
        child: MaterialApp(home: ServerSettingsPage(engine: restarted)),
      ),
    );
    await _settle(tester);
    expect(
      (await tester.runAsync(
        () => JsonServerRepository(paths.serversFile).list(),
      ))!.first.label,
      'Test IPv6',
    );
    expect(find.text('Test IPv6'), findsOneWidget);
    expect(find.textContaining('当前服务器'), findsOneWidget);
  });
}
