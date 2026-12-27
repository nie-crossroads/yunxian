import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yunxian/application/extra_preferences.dart';
import 'package:yunxian/application/intake_preferences.dart';
import 'package:yunxian/application/session_controller.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/infrastructure/storage/preferences.dart';

import 'support/fakes.dart';

void main() {
  late Directory root;
  late File file;
  late EventEngine engine;

  setUp(() {
    root = Directory.systemTemp.createTempSync('yunxian-intake-');
    file = File('${root.path}/shared_preferences.json');
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() {
    SharedPreferences.setMockInitialValues({});
    root.deleteSync(recursive: true);
  });

  Future<ProviderContainer> launch({bool login = false}) async {
    SharedPreferences.resetStatic();
    final prefs = await openPreferences(dataOverride: root.path);
    engine = EventEngine();
    addTearDown(engine.dispose);
    final container = ProviderContainer(
      overrides: [
        preferencesProvider.overrideWithValue(prefs),
        loginLaunchProvider.overrideWithValue(login),
        networkEngineProvider.overrideWithValue(engine),
        initialAutoReconnectProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    container.read(sessionProvider);
    await Future<void>.delayed(Duration.zero);
    return container;
  }

  test('旧版本偏好保持初始入口，未知字段或非法值不触发连接和写回', () async {
    for (final original in [
      '{"flutter.dark":true}',
      '{"flutter.tun":1,"flutter.proxy":"false","flutter.lanPreference":0,'
          '"flutter.mode":"unknown","other":12}',
    ]) {
      file.writeAsStringSync(original);
      final app = await launch();
      final state = app.read(sessionProvider);
      expect(state.tun, isFalse);
      expect(state.proxy, isTrue);
      expect(state.lanPreference, isTrue);
      expect(state.mode, RouteMode.rule);
      expect(state.autoReconnect, isFalse);
      expect(engine.plans, isEmpty);
      await app.read(sessionProvider.notifier).shutdown();
      expect(file.readAsStringSync(), original);
    }
  });

  test('连续修改后立即退出，手动重开沿用四项选择，直连不覆盖局域网偏好', () async {
    file.writeAsStringSync('{"flutter.loginAutoConnect":true,"other":12}');
    final first = await launch();
    final actions = first.read(sessionProvider.notifier);
    actions.select(tun: true);
    actions.select(proxy: false);
    actions.select(lan: false);
    actions.select(mode: RouteMode.global);
    actions.select(mode: RouteMode.direct);
    await actions.shutdown();
    expect(jsonDecode(file.readAsStringSync()), {
      'flutter.loginAutoConnect': true,
      'other': 12,
      'flutter.tun': true,
      'flutter.proxy': false,
      'flutter.lanPreference': false,
      'flutter.mode': 'direct',
    });

    final second = await launch();
    final state = second.read(sessionProvider);
    expect(engine.plans, isEmpty);
    expect(state.phase, SessionPhase.idle);
    expect(state.tun, isTrue);
    expect(state.proxy, isFalse);
    expect(state.mode, RouteMode.direct);
    expect(state.effectiveLan, isTrue);
    expect(state.lanPreference, isFalse);
    final controller = second.read(sessionProvider.notifier);
    controller.select(mode: RouteMode.rule);
    expect(second.read(sessionProvider).effectiveLan, isFalse);
    controller.select(tun: false);
    await controller.shutdown();

    final third = await launch(login: false);
    expect(third.read(sessionProvider).hasIntake, isFalse);
    expect(third.read(sessionProvider.notifier).canToggle, isFalse);
    expect(engine.plans, isEmpty);
  });

  test('模拟登录仅开启自启时恢复双开及全局模式，保持未连接', () async {
    file.writeAsStringSync('{"flutter.tun":true,"flutter.mode":"global"}');
    final app = await launch(login: true);
    final state = app.read(sessionProvider);
    expect(state.tun, isTrue);
    expect(state.proxy, isTrue);
    expect(state.mode, RouteMode.global);
    expect(engine.plans, isEmpty);
  });

  test('双关、仅 TUN 的已存偏好不改变登录自动连接，手动修改只写入对应项', () async {
    for (final tun in [false, true]) {
      final saved = {
        'flutter.loginAutoConnect': true,
        'flutter.proxy': false,
        'flutter.tun': tun,
        'flutter.mode': 'direct',
        'flutter.lanPreference': false,
      };
      file.writeAsStringSync(jsonEncode(saved));
      final app = await launch(login: true);
      final plan = engine.plans.single;
      expect(plan.tun, isFalse);
      expect(plan.proxy, isTrue);
      expect(plan.mode, RouteMode.rule);
      expect(plan.lan, isFalse);
      engine.pending.single.complete();
      await Future<void>.delayed(Duration.zero);
      final controller = app.read(sessionProvider.notifier);
      await controller.stop();
      expect(jsonDecode(file.readAsStringSync()), saved);
      controller.select(lan: true);
      await controller.shutdown();
      expect(jsonDecode(file.readAsStringSync()), {
        ...saved,
        'flutter.lanPreference': true,
      });
    }
  });

  test('演示和暂停保存时不读写正式偏好，运行中损坏的文件不会被覆盖', () async {
    final prefs = await openPreferences(dataOverride: root.path);
    await prefs.setString('mode', 'global');
    final original = file.readAsStringSync();
    for (final paused in [false, true]) {
      final app = ProviderContainer(
        overrides: [
          if (paused) preferencesProvider.overrideWithValue(prefs),
          preferencesUnavailableProvider.overrideWithValue(paused),
        ],
      );
      addTearDown(app.dispose);
      expect(app.read(sessionProvider).mode, RouteMode.rule);
      app.read(sessionProvider.notifier).select(mode: RouteMode.direct);
      await app.read(intakePreferencesProvider).flush();
      expect(file.readAsStringSync(), original);
    }
    final settings = IntakePreferences(prefs);
    file.writeAsStringSync('{');
    settings.save(proxy: false);
    await settings.flush();
    expect(file.readAsStringSync(), '{');
    file.writeAsStringSync(original);
    settings.save(tun: true);
    await settings.flush();
    expect(jsonDecode(file.readAsStringSync()), {
      'flutter.mode': 'global',
      'flutter.tun': true,
    });
  });
}
