import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:yunxian/domain/engine.dart';
import 'package:yunxian/domain/routing.dart';
import 'package:yunxian/domain/server.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/infrastructure/mihomo/mihomo_config.dart';

const _key = 'eCtXsJZ27+4PbhDkHnB923tkUn2Gj59wZw5wFA75MnU=';
const _serverPublic = 'Cr8hWlKvtDt7nrvf+f0brNQQzabAqrjfBvas9pmowjo=';

ServerProfile _profile({String? health}) => ServerProfile(
  id: 'lab',
  label: '受控测试服务器',
  endpoint: '[fd00::1]:51820',
  publicKey: _serverPublic,
  deviceId: 'dev-1',
  keyRef: 'device-dev-1-abc',
  addresses: const ['172.16.0.2/32', 'fd00::2/128'],
  healthCheckUrl: health,
);

SessionPlan _plan({
  RouteMode mode = RouteMode.rule,
  bool tun = false,
  bool proxy = true,
  bool lan = true,
  int revision = 1,
}) => SessionPlan(
  sessionId: 7,
  revision: revision,
  mode: mode,
  tun: tun,
  proxy: proxy,
  lan: lan,
);

String _render(SessionPlan plan, {ServerProfile? server, String? key}) =>
    buildMihomoConfig(
      plan: plan,
      server: server,
      privateKeyBase64: key,
      mixedPort: 17891,
      controllerPort: 17892,
      controllerSecret: 'controller-secret-123',
      hosts: const {'probe.yunxian.test': '10.66.0.2'},
    );

void main() {
  group('分流规则顺序与 T08 出口矩阵', () {
    test('默认模式先局域网、再域名区域、IP 区域，最后回退服务器', () {
      final rules = buildKernelRules(mode: RouteMode.rule, effectiveLan: true);
      final lan = rules.indexWhere(
        (r) => r.startsWith('IP-CIDR,192.168.0.0/16'),
      );
      final lanV6 = rules.indexWhere((r) => r.startsWith('IP-CIDR6,fc00::/7'));
      final geosite = rules.indexOf('GEOSITE,cn,DIRECT');
      final geoip = rules.indexOf('GEOIP,CN,DIRECT');
      final match = rules.indexOf('MATCH,$proxyOutbound');
      expect(lan, greaterThanOrEqualTo(0));
      expect(lanV6, greaterThan(lan));
      expect(geosite, greaterThan(lanV6));
      expect(geoip, greaterThan(geosite));
      expect(match, rules.length - 1);
      expect(rules, contains('DOMAIN-SUFFIX,local,DIRECT'));
      expect(rules, contains('GEOSITE,private,DIRECT'));
      expect(rules, isNot(contains(contains('MATCH,DIRECT'))));
    });

    test('全局保留局域网例外，直连无需服务器', () {
      final global = buildKernelRules(
        mode: RouteMode.global,
        effectiveLan: true,
      );
      expect(global.first, startsWith('IP-CIDR,'));
      expect(global.last, 'MATCH,$proxyOutbound');
      expect(global, isNot(contains('GEOSITE,cn,DIRECT')));
      final direct = buildKernelRules(
        mode: RouteMode.direct,
        effectiveLan: false,
      );
      expect(direct, ['MATCH,DIRECT']);
      final globalNoLan = buildKernelRules(
        mode: RouteMode.global,
        effectiveLan: false,
      );
      expect(globalNoLan, ['MATCH,$proxyOutbound']);
    });

    test('出口矩阵：国内/境外/未知/局域网/三模式', () {
      RouteDecision decide(
        RouteMode mode, {
        bool lan = true,
        bool? china,
        bool known = true,
      }) => explainRoute(
        mode: mode,
        effectiveLan: lan,
        domain: 'example.test',
        domainInChinaList: china ?? false,
        ipInChina: china ?? false,
        ipKnown: known,
      );
      expect(decide(RouteMode.rule, china: true).direct, isTrue);
      expect(decide(RouteMode.rule, china: false).direct, isFalse);
      expect(decide(RouteMode.rule, known: false).rule, 'match');
      expect(decide(RouteMode.global, china: true).direct, isFalse);
      expect(decide(RouteMode.direct, china: false).direct, isTrue);
      final lanRoute = explainRoute(
        mode: RouteMode.global,
        effectiveLan: true,
        isLan: true,
      );
      expect(lanRoute.direct, isTrue);
      expect(lanRoute.rule, 'lan');
      final lanOff = explainRoute(
        mode: RouteMode.rule,
        effectiveLan: false,
        isLan: true,
        ipInChina: false,
      );
      expect(lanOff.direct, isFalse, reason: '关闭局域网直连后按默认规则走服务器');
    });
  });

  group('内核配置与密钥脱敏', () {
    test('默认模式配置包含 WireGuard、双栈地址与规则', () {
      final text = _render(_plan(), server: _profile(), key: _key);
      expect(text, contains('mixed-port: 17891'));
      expect(text, contains('external-controller: 127.0.0.1:17892'));
      expect(text, contains('allow-lan: false'));
      expect(text, contains('bind-address: 127.0.0.1'));
      expect(text, contains('name: "$proxyOutbound"'));
      expect(text, contains('type: wireguard'));
      expect(text, contains('server: "fd00::1"'));
      expect(text, contains('port: 51820'));
      expect(text, contains('ip: "172.16.0.2"'));
      expect(text, contains('ipv6: "fd00::2"'));
      expect(text, contains('private-key: "$_key"'));
      expect(text, contains('public-key: "$_serverPublic"'));
      expect(text, contains('allowed-ips:'));
      expect(text, contains('"0.0.0.0/0"'));
      expect(text, contains('"::/0"'));
      expect(text, contains('GEOSITE,cn,DIRECT'));
      expect(text, contains('GEOIP,CN,DIRECT'));
      expect(text, contains('MATCH,$proxyOutbound'));
      expect(text, contains('probe.yunxian.test'));
      expect(text, contains('  strict-route: true'));
      expect(text, contains('enable: false'), reason: 'TUN 由控制通道在确认出口后启用');
    });

    test('直连模式不生成服务器出站，也不需要设备密钥', () {
      final text = _render(_plan(mode: RouteMode.direct), key: null);
      expect(text, isNot(contains('proxies:')));
      expect(text, isNot(contains('private-key')));
      expect(text, contains('MATCH,DIRECT'));
    });

    test('缺少服务器配置或控制器密钥时拒绝生成', () {
      expect(() => _render(_plan()), throwsA(isA<StateError>()));
      expect(
        () => buildMihomoConfig(
          plan: _plan(),
          server: _profile(),
          privateKeyBase64: _key,
          mixedPort: 7890,
          controllerPort: 7890,
          controllerSecret: 'secret',
        ),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('脱敏函数移除私钥和控制器密码但保留公开结构', () {
      final text = _render(_plan(), server: _profile(), key: _key);
      final redacted = redactMihomoConfig(text);
      expect(redacted, isNot(contains(_key)));
      expect(redacted, isNot(contains('controller-secret-123')));
      expect(redacted, contains('private-key: "<redacted>"'));
      expect(redacted, contains('secret: "<redacted>"'));
      expect(redacted, contains('public-key: "$_serverPublic"'));
      expect(redacted, contains('type: wireguard'));
      expect(redacted, contains('mixed-port: 17891'));
    });
  });

  group('端点、失败分类与恢复报告', () {
    test('端点支持 IPv4、域名与方括号 IPv6', () {
      expect(Endpoint.parse('example.com:51820').host, 'example.com');
      expect(Endpoint.parse('127.0.0.1:51820').port, 51820);
      final v6 = Endpoint.parse('[fd00::1]:51820');
      expect(v6.host, 'fd00::1');
      expect(v6.toString(), '[fd00::1]:51820');
      for (final bad in [
        'example.com',
        ':80',
        'host:0',
        'host:70000',
        '[fd00::1]',
        'a:b:c',
      ]) {
        expect(() => Endpoint.parse(bad), throwsFormatException, reason: bad);
      }
    });

    test('服务器资料序列化往返且不包含私钥', () {
      final profile = _profile(health: 'http://10.66.0.2:8080/health');
      final json = profile.toJson();
      expect(jsonEncode(json), isNot(contains('private')));
      final round = ServerProfile.fromJson(json);
      expect(round.id, profile.id);
      expect(round.publicKey, profile.publicKey);
      expect(round.keyRef, profile.keyRef);
      expect(round.healthCheckUrl, 'http://10.66.0.2:8080/health');
      expect(round.addresses, ['172.16.0.2/32', 'fd00::2/128']);
    });

    test('恢复报告区分已恢复、外部修改与待恢复项', () {
      final report = RecoveryReport(
        items: const [
          RecoveryItemReport(
            kind: RecoveryItemKind.proxyEnable,
            state: RecoveryItemState.restored,
          ),
          RecoveryItemReport(
            kind: RecoveryItemKind.proxyServer,
            state: RecoveryItemState.externalChanged,
            detail: '保留新值',
          ),
        ],
        time: DateTime.utc(2026, 12, 18),
        hadJournal: true,
        coreStopped: true,
      );
      expect(report.hasPending, isFalse);
      expect(report.recoveredSomething, isTrue);
      expect(report.summary, contains('保留'));
      final restored = RecoveryReport.fromJson(report.toJson());
      expect(restored.items, hasLength(2));
      expect(restored.items.last.state, RecoveryItemState.externalChanged);
      final pending = RecoveryReport(
        items: const [
          RecoveryItemReport(
            kind: RecoveryItemKind.proxyEnable,
            state: RecoveryItemState.failed,
            detail: '系统错误 5',
          ),
        ],
        time: DateTime.utc(2026, 12, 18),
        hadJournal: true,
      );
      expect(pending.hasPending, isTrue);
      expect(pending.summary, contains('系统代理开关'));
    });

    test('引擎失败只暴露脱敏诊断字段', () {
      const failure = EngineFailure(
        '虚拟网卡需要管理员权限。',
        code: FailureCode.permissionDenied,
        step: FailureStep.applyTun,
        retryable: false,
      );
      expect(failure.code.id, 'permission_denied');
      final diagnostics = jsonEncode(failure.toDiagnostics());
      expect(diagnostics, contains('apply_tun'));
      expect(diagnostics, isNot(contains('private')));
      expect(diagnostics, isNot(contains('secret')));
    });
  });
}
