import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yunxian/domain/routing.dart';
import 'package:yunxian/domain/rules.dart';
import 'package:yunxian/domain/server.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/infrastructure/mihomo/core_locator.dart';
import 'package:yunxian/infrastructure/mihomo/geo_updater.dart';
import 'package:yunxian/infrastructure/mihomo/mihomo_config.dart';
import 'package:yunxian/infrastructure/storage/rule_repository.dart';

Directory _tempDir(String prefix) {
  final dir = Directory.systemTemp.createTempSync(prefix);
  addTearDown(() {
    try {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows may hold a handle briefly.
    }
  });
  return dir;
}

PolicyRuleSet _setWith(List<PolicyRule> rules) => PolicyRuleSet(
  version: 1,
  updatedAt: DateTime.utc(2026, 12, 25),
  rules: rules,
);

PolicyRule _rule(
  String id,
  RuleKind kind,
  String target,
  RuleAction action, {
  DomainMatch match = DomainMatch.suffix,
  bool enabled = true,
}) => PolicyRule(
  id: id,
  kind: kind,
  target: target,
  action: action,
  match: match,
  enabled: enabled,
);

void main() {
  group('F04 规则模型与校验', () {
    test('规范化应用名与域名', () {
      expect(
        normalizeProcessName(
          r'C:\Program Files\Google\Chrome\Application\chrome.EXE',
        ),
        'chrome.exe',
      );
      expect(normalizeProcessName('Edge'), 'edge.exe');
      expect(normalizeProcessName('  '), isNull);
      expect(normalizeProcessName('Some App.exe'), 'some app.exe');
      expect(normalizeProcessName('bad,DIRECT.exe'), isNull);
      expect(
        normalizeDomainTarget('video', match: DomainMatch.keyword),
        'video',
      );
      expect(normalizeDomainTarget('*.Example.COM.'), 'example.com');
      expect(normalizeDomainTarget('.sub.example.com'), 'sub.example.com');
      expect(normalizeDomainTarget('localhost'), 'localhost');
      expect(normalizeDomainTarget('not a domain'), isNull);
      expect(normalizeDomainTarget('bad..example.com'), isNull);
      expect(normalizeDomainTarget('https://example.com'), isNull);
    });

    test('新增、去重、更新、停用和删除都会递增规则版本', () {
      var set = const PolicyRuleSet();
      set = upsertRule(
        set,
        kind: RuleKind.domain,
        target: 'Example.com',
        action: RuleAction.server,
        now: DateTime.utc(2026, 12, 25, 1),
      );
      expect(set.version, 1);
      expect(set.rules.single.target, 'example.com');
      expect(set.rules.single.match, DomainMatch.suffix);

      // Same target and match mode updates the existing rule instead of
      // creating a duplicate.
      set = upsertRule(
        set,
        kind: RuleKind.domain,
        target: 'example.com',
        action: RuleAction.direct,
        now: DateTime.utc(2026, 12, 25, 2),
      );
      expect(set.rules, hasLength(1));
      expect(set.rules.single.action, RuleAction.direct);
      expect(set.version, 2);

      set = upsertRule(
        set,
        kind: RuleKind.application,
        target: r'C:\Apps\Chat.exe',
        action: RuleAction.server,
      );
      expect(set.rules.last.target, 'chat.exe');
      expect(set.version, 3);

      set = setRuleEnabled(set, set.rules.first.id, false);
      expect(set.rules.first.enabled, isFalse);
      expect(set.version, 4);

      set = removeRule(set, set.rules.last.id);
      expect(set.rules, hasLength(1));
      expect(set.version, 5);

      expect(
        () => upsertRule(
          set,
          kind: RuleKind.domain,
          target: 'a.com',
          action: RuleAction.followDefault,
        ),
        throwsFormatException,
      );
      expect(
        () => upsertRule(
          set,
          kind: RuleKind.domain,
          target: 'bad..com',
          action: RuleAction.direct,
        ),
        throwsFormatException,
      );
    });

    test('冲突检测：应用优先于域名、重叠域名按顺序生效、重复规则阻塞', () {
      final set = _setWith([
        _rule('a', RuleKind.application, 'chrome.exe', RuleAction.direct),
        _rule('b', RuleKind.domain, 'example.com', RuleAction.server),
        _rule('c', RuleKind.domain, 'sub.example.com', RuleAction.direct),
        _rule(
          'd',
          RuleKind.domain,
          'example.com',
          RuleAction.direct,
          match: DomainMatch.keyword,
        ),
      ]);
      final conflicts = detectRuleConflicts(set);
      expect(
        conflicts.any(
          (c) =>
              c.message.contains('应用规则 chrome.exe') &&
              c.message.contains('优先于域名规则'),
        ),
        isTrue,
      );
      expect(
        conflicts.any(
          (c) =>
              c.ruleId == 'c' &&
              c.otherRuleId == 'b' &&
              c.message.contains('范围重叠'),
        ),
        isTrue,
      );
      expect(
        conflicts.any(
          (c) => c.ruleId == 'd' && c.message.contains('example.com'),
        ),
        isTrue,
      );
      // Duplicate identity is blocking and cannot be saved by upsertRule.
      final duplicate = _setWith([
        _rule('x', RuleKind.application, 'chat.exe', RuleAction.server),
        _rule('y', RuleKind.application, 'chat.exe', RuleAction.direct),
      ]);
      expect(detectRuleConflicts(duplicate).any((c) => c.blocking), isTrue);
    });
  });

  group('F04 内核规则编译与出口解释', () {
    test('默认模式顺序：局域网 → 应用 → 自定义域名 → 国内域名 → 国内 IP → 兜底', () {
      final set = _setWith([
        _rule('app1', RuleKind.application, 'chrome.exe', RuleAction.direct),
        _rule('app2', RuleKind.application, 'game.exe', RuleAction.server),
        _rule(
          'app3',
          RuleKind.application,
          'follow.exe',
          RuleAction.followDefault,
        ),
        _rule(
          'app4',
          RuleKind.application,
          'off.exe',
          RuleAction.server,
          enabled: false,
        ),
        _rule('dom1', RuleKind.domain, 'example.com', RuleAction.server),
        _rule(
          'dom2',
          RuleKind.domain,
          'intranet.test',
          RuleAction.direct,
          match: DomainMatch.exact,
        ),
        _rule(
          'dom3',
          RuleKind.domain,
          'ads',
          RuleAction.direct,
          match: DomainMatch.keyword,
        ),
      ]);
      final rules = buildKernelRules(
        mode: RouteMode.rule,
        effectiveLan: true,
        rules: set,
      );
      final lanLast = rules.lastIndexWhere(
        (r) => r.startsWith('GEOSITE,private') || r.startsWith('IP-CIDR'),
      );
      final app = rules.indexOf('PROCESS-NAME,chrome.exe,DIRECT');
      final appServer = rules.indexOf('PROCESS-NAME,game.exe,$proxyOutbound');
      final domain = rules.indexOf('DOMAIN-SUFFIX,example.com,$proxyOutbound');
      final exact = rules.indexOf('DOMAIN,intranet.test,DIRECT');
      final keyword = rules.indexOf('DOMAIN-KEYWORD,ads,DIRECT');
      final geosite = rules.indexOf('GEOSITE,cn,DIRECT');
      final geoip = rules.indexOf('GEOIP,CN,DIRECT');
      expect(lanLast, greaterThanOrEqualTo(0));
      expect(app, greaterThan(lanLast));
      expect(appServer, greaterThan(app));
      expect(domain, greaterThan(appServer));
      expect(exact, greaterThan(domain));
      expect(keyword, greaterThan(exact));
      expect(geosite, greaterThan(keyword));
      expect(geoip, greaterThan(geosite));
      expect(rules.last, 'MATCH,$proxyOutbound');
      expect(
        rules.any((r) => r.contains('follow.exe') || r.contains('off.exe')),
        isFalse,
      );
    });

    test('全局与直连暂停自定义规则并保留配置', () {
      final set = _setWith([
        _rule('a', RuleKind.application, 'chrome.exe', RuleAction.direct),
        _rule('d', RuleKind.domain, 'example.com', RuleAction.server),
      ]);
      final global = buildKernelRules(
        mode: RouteMode.global,
        effectiveLan: true,
        rules: set,
      );
      final direct = buildKernelRules(
        mode: RouteMode.direct,
        effectiveLan: true,
        rules: set,
      );
      expect(
        global.any(
          (r) => r.contains('chrome.exe') || r.contains('example.com'),
        ),
        isFalse,
      );
      expect(global.last, 'MATCH,$proxyOutbound');
      expect(
        direct.any(
          (r) => r.contains('chrome.exe') || r.contains('example.com'),
        ),
        isFalse,
      );
      expect(direct.last, 'MATCH,DIRECT');
    });

    test('解释应用优先于域名，再落到区域分类', () {
      final set = _setWith([
        _rule('app', RuleKind.application, 'chrome.exe', RuleAction.direct),
        _rule('dom', RuleKind.domain, 'video.example', RuleAction.server),
        _rule(
          'cn',
          RuleKind.domain,
          'cn.example',
          RuleAction.direct,
          match: DomainMatch.exact,
        ),
      ]);
      final app = explainRoute(
        mode: RouteMode.rule,
        effectiveLan: true,
        processName: r'C:\Program Files\Chrome\Chrome.exe',
        domain: 'video.example',
        rules: set,
      );
      expect(app.direct, isTrue);
      expect(app.ruleId, 'app');
      expect(app.reason, contains('应用 chrome.exe 指定直接连接'));

      final domain = explainRoute(
        mode: RouteMode.rule,
        effectiveLan: true,
        processName: 'other.exe',
        domain: 'cdn.video.example',
        rules: set,
      );
      expect(domain.direct, isFalse);
      expect(domain.ruleId, 'dom');
      expect(domain.reason, contains('自定义域名 *.video.example'));

      final exactOther = explainRoute(
        mode: RouteMode.rule,
        effectiveLan: true,
        domain: 'sub.cn.example',
        domainInChinaList: true,
        rules: set,
      );
      // Exact rule does not match subdomain; regional CN rule applies.
      expect(exactOther.rule, 'geosite:cn');
      expect(exactOther.direct, isTrue);

      final unknownProcess = explainRoute(
        mode: RouteMode.rule,
        effectiveLan: true,
        processName: '',
        domain: 'unknown.test',
        rules: set,
      );
      expect(unknownProcess.rule, 'match');
      expect(unknownProcess.direct, isFalse);

      // Global mode pauses custom rules.
      final global = explainRoute(
        mode: RouteMode.global,
        effectiveLan: true,
        processName: 'chrome.exe',
        domain: 'video.example',
        rules: set,
      );
      expect(global.direct, isFalse);
      expect(global.rule, 'global');
    });

    test('内核配置启用进程识别并写入自定义规则', () {
      final set = _setWith([
        _rule('a', RuleKind.application, 'chrome.exe', RuleAction.direct),
        _rule('d', RuleKind.domain, 'example.com', RuleAction.server),
      ]);
      const plan = SessionPlan(
        sessionId: 1,
        revision: 1,
        mode: RouteMode.rule,
        tun: false,
        proxy: true,
        lan: true,
        rulesVersion: 3,
      );
      final text = buildMihomoConfig(
        plan: plan,
        server: ServerProfile(
          id: 'lab',
          label: '受控测试服务器',
          endpoint: '192.0.2.1:51820',
          publicKey: 'Cr8hWlKvtDt7nrvf+f0brNQQzabAqrjfBvas9pmowjo=',
          deviceId: 'dev-1',
          keyRef: 'device-dev-1',
          addresses: const ['172.16.0.2/32'],
        ),
        privateKeyBase64: 'eCtXsJZ27+4PbhDkHnB923tkUn2Gj59wZw5wFA75MnU=',
        mixedPort: 17891,
        controllerPort: 17892,
        controllerSecret: 'secret-for-test',
        rules: set,
      );
      expect(text, contains('find-process-mode: always'));
      expect(text, contains('- "PROCESS-NAME,chrome.exe,DIRECT"'));
      expect(text, contains('- "DOMAIN-SUFFIX,example.com,YUNXIAN-EXIT"'));
      expect(
        text.indexOf('PROCESS-NAME,chrome.exe'),
        lessThan(text.indexOf('GEOSITE,cn')),
      );
    });
  });

  group('规则文件与区域数据更新恢复', () {
    test('规则文件保存、损坏回退备份、无备份时保留原文件并报错', () async {
      final dir = _tempDir('yunxian-rules-');
      final repo = JsonRuleRepository(File('${dir.path}/rules.json'));
      expect((await repo.load()).rules, isEmpty);

      final first = upsertRule(
        const PolicyRuleSet(),
        kind: RuleKind.domain,
        target: 'example.com',
        action: RuleAction.server,
      );
      await repo.save(first);
      expect((await repo.load()).rules.single.target, 'example.com');

      final second = upsertRule(
        first,
        kind: RuleKind.application,
        target: 'chrome.exe',
        action: RuleAction.direct,
      );
      await repo.save(second);
      // Backup holds the previous verified version.
      expect(File('${dir.path}/rules.json.bak').existsSync(), isTrue);

      // Corrupt the live file: loading recovers the backup instead of losing
      // the last verified rules.
      await File('${dir.path}/rules.json').writeAsString('{broken');
      final recovered = await repo.load();
      expect(recovered.rules, hasLength(1));
      expect(recovered.rules.single.target, 'example.com');
      expect(File('${dir.path}/rules.json.corrupt').existsSync(), isTrue);
      await File('${dir.path}/rules.json').writeAsString('{"rules":[1]}');
      expect((await repo.load()).version, first.version);
      await repo.save(second);
      expect((await repo.load()).version, second.version);
      expect(
        PolicyRuleSet.decode(
          await File('${dir.path}/rules.json.bak').readAsString(),
        ).version,
        first.version,
      );

      // If both files are unreadable, the original is kept and an error is
      // reported; nothing is silently overwritten.
      await File('${dir.path}/rules.json').writeAsString('{broken');
      await File('${dir.path}/rules.json.bak').writeAsString('also broken');
      await expectLater(repo.load(), throwsFormatException);
      expect(await File('${dir.path}/rules.json').readAsString(), '{broken');

      await repo.save(const PolicyRuleSet(), reset: true);
      expect((await repo.load()).rules, isEmpty);
    });

    final bundledCore = Directory('assets/core').absolute;
    test(
      '区域数据更新失败保留上一版，成功后校验，支持回退',
      () async {
        final root = _tempDir('yunxian-geo-');
        final paths = AppPaths(root: root, coreDir: bundledCore);
        final updater = GeoDataUpdater(paths, minBytes: 32);
        Directory source(
          String label, {
          bool goodMmdb = true,
          bool html = false,
          bool invalidGeo = false,
          bool fakeMmdb = false,
        }) {
          final dir = Directory('${root.path}/src-$label')
            ..createSync(recursive: true);
          final geo = '${dir.path}/geosite.dat';
          final mmdb = '${dir.path}/country.mmdb';
          if (html || invalidGeo) {
            File(geo).writeAsStringSync(
              html
                  ? '<!DOCTYPE html><html>not geodata</html>'
                  : 'GEOSITE-$label-${'x' * 40}',
            );
          } else {
            File('${bundledCore.path}/geodata/geosite.dat').copySync(geo);
          }
          if (goodMmdb && !fakeMmdb) {
            File('${bundledCore.path}/country.mmdb').copySync(mmdb);
          } else {
            File(mmdb).writeAsStringSync(
              fakeMmdb
                  ? 'MMDB-$label-${'y' * 40}-MaxMind.com'
                  : 'not a maxmind database-${'z' * 40}',
            );
          }
          return dir;
        }

        final ok1 = await updater.updateFromDirectory(
          source('v1'),
          version: '2026-12-25',
        );
        expect(ok1.ok, isTrue);
        expect(updater.activeMeta()?.version, '2026-12-25');
        final activeGeo = File('${paths.geoCurrentDir.path}/geosite.dat');
        final v1Hash = CoreLocator.sha256OfFile(activeGeo);
        expect((await updater.rollback()).version, '2026-12-18');
        expect(updater.activeMeta(), isNull);
        expect((await updater.rollback()).version, '2026-12-25');

        final ok2 = await updater.updateFromDirectory(
          source('v2'),
          version: '2026-12-26',
        );
        expect(ok2.ok, isTrue);
        expect(updater.activeMeta()?.version, '2026-12-26');

        // Missing file, HTML masquerading as data, bad mmdb and tiny files all
        // fail while the verified v2 data remains active and unchanged.
        final missing = Directory('${root.path}/missing')..createSync();
        final failMissing = await updater.updateFromDirectory(missing);
        expect(failMissing.ok, isFalse);
        expect(failMissing.keptVersion, '2026-12-26');

        final failHtml = await updater.updateFromDirectory(
          source('html', html: true),
        );
        expect(failHtml.ok, isFalse);
        expect(failHtml.keptVersion, '2026-12-26');

        final failMmdb = await updater.updateFromDirectory(
          source('bad', goodMmdb: false),
        );
        expect(failMmdb.ok, isFalse);
        expect(failMmdb.message, contains('country.mmdb'));
        expect(
          (await updater.updateFromDirectory(
            source('fake-site', invalidGeo: true),
          )).ok,
          isFalse,
        );
        expect(
          (await updater.updateFromDirectory(source('fake-db', fakeMmdb: true)))
              .ok,
          isFalse,
        );

        final tiny = Directory('${root.path}/tiny')..createSync();
        File('${tiny.path}/geosite.dat').writeAsStringSync('x');
        File('${tiny.path}/country.mmdb').writeAsStringSync('y');
        final failTiny = await updater.updateFromDirectory(tiny);
        expect(failTiny.ok, isFalse);
        expect(updater.activeMeta()?.version, '2026-12-26');
        expect(CoreLocator.sha256OfFile(activeGeo), v1Hash);
        expect(
          paths.geoDir.listSync().map(
            (dir) => dir.uri.pathSegments.where((s) => s.isNotEmpty).last,
          ),
          unorderedEquals(['current', 'previous']),
        );

        // Rollback switches to the previously verified v1 data.
        final rolled = await updater.rollback();
        expect(rolled.ok, isTrue);
        expect(updater.activeMeta()?.version, '2026-12-25');
        expect(CoreLocator.sha256OfFile(activeGeo), v1Hash);
        await File('${paths.geoPreviousDir.path}/country.mmdb')
            .writeAsString('truncated');
        expect((await updater.rollback()).ok, isFalse);
        expect(updater.activeMeta()?.version, '2026-12-25');
      },
      skip:
          !Platform.isWindows ||
          !File('${bundledCore.path}/mihomo.exe').existsSync(),
    );

    test('区域数据元信息损坏时回退内置校验口径', () async {
      final root = _tempDir('yunxian-geo-meta-');
      final core = Directory('${root.path}/core')..createSync(recursive: true);
      final geosite = File('${core.path}/geosite.dat')
        ..writeAsStringSync('pinned-geosite');
      final mmdb = File('${core.path}/country.mmdb')
        ..writeAsStringSync('pinned-mmdb-MaxMind.com');
      File('${core.path}/manifest.json').writeAsStringSync(
        jsonEncode({
          'mihomo': {
            'version': 'v1.19.35',
            'asset': 'x.zip',
            'url': 'https://example.invalid/x.zip',
            'sha256': 'a' * 64,
            'binary': 'mihomo.exe',
            'binarySha256': 'b' * 64,
            'binarySize': 10,
            'license': 'GPL-3.0',
          },
          'geodata': {
            'snapshotDate': '2026-12-18',
            'files': {
              'geosite.dat': {
                'sha256': CoreLocator.sha256OfFile(geosite),
                'size': geosite.lengthSync(),
              },
              'country.mmdb': {
                'sha256': CoreLocator.sha256OfFile(mmdb),
                'size': mmdb.lengthSync(),
              },
            },
          },
        }),
      );
      final paths = AppPaths(root: root, coreDir: core);
      final locator = CoreLocator(paths);

      // No active overlay: pinned files verify.
      var verification = await locator.verify();
      expect(verification.geoOk, isTrue);
      expect(locator.readActiveGeoMeta(), isNull);

      // Valid active metadata uses its own recorded hashes.
      final current = paths.geoCurrentDir..createSync(recursive: true);
      final activeGeo = File('${current.path}/geosite.dat')
        ..writeAsStringSync('updated-geosite');
      final activeMmdb = File('${current.path}/country.mmdb')
        ..writeAsStringSync('updated-mmdb-MaxMind.com');
      File('${current.path}/meta.json').writeAsStringSync(
        jsonEncode({
          'schema': 1,
          'version': '2026-12-25',
          'updatedAt': DateTime.utc(2026, 12, 25).toIso8601String(),
          'files': {
            'geosite.dat': {
              'sha256': CoreLocator.sha256OfFile(activeGeo),
              'size': activeGeo.lengthSync(),
            },
            'country.mmdb': {
              'sha256': CoreLocator.sha256OfFile(activeMmdb),
              'size': activeMmdb.lengthSync(),
            },
          },
        }),
      );
      expect(locator.readActiveGeoMeta()?.version, '2026-12-25');
      verification = await locator.verify();
      expect(verification.geoOk, isTrue);
      await locator.prepareHome();
      expect(
        File('${paths.homeDir.path}/geosite.dat').readAsStringSync(),
        'updated-geosite',
      );

      // Corrupt active metadata is ignored; the pinned bundled data still
      // verifies and the corrupt overlay is not trusted.
      File('${current.path}/meta.json').writeAsStringSync('{broken');
      expect(locator.readActiveGeoMeta(), isNull);
      verification = await locator.verify();
      expect(verification.geoOk, isTrue);
      await locator.prepareHome();
      expect(
        File('${paths.homeDir.path}/geosite.dat').readAsStringSync(),
        'pinned-geosite',
      );
    });
  });
}
