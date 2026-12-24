import 'dart:convert';

import '../../domain/routing.dart';
import '../../domain/rules.dart';
import '../../domain/server.dart';
import '../../domain/session.dart';

/// Builds the complete Mihomo configuration. The returned text contains
/// secrets when [privateKeyBase64] / [controllerSecret] are real values; never
/// log or persist it without [redactMihomoConfig].
String buildMihomoConfig({
  required SessionPlan plan,
  required ServerProfile? server,
  required String? privateKeyBase64,
  required int mixedPort,
  required int controllerPort,
  required String controllerSecret,
  Map<String, String> hosts = const {},
  String logLevel = 'info',
  PolicyRuleSet? rules,
}) {
  if (mixedPort < 1 || mixedPort > 65535) {
    throw ArgumentError.value(mixedPort, 'mixedPort');
  }
  if (controllerPort < 1 ||
      controllerPort > 65535 ||
      controllerPort == mixedPort) {
    throw ArgumentError.value(controllerPort, 'controllerPort');
  }
  if (controllerSecret.isEmpty) {
    throw ArgumentError('controllerSecret must not be empty');
  }
  final needsServer = plan.mode != RouteMode.direct;
  if (needsServer) {
    if (server == null) throw StateError('server profile required');
    if (privateKeyBase64 == null || privateKeyBase64.isEmpty) {
      throw StateError('device private key required');
    }
  }

  final out = StringBuffer();
  void line(String text) => out.writeln(text);
  String q(Object value) => jsonEncode(value);

  line('mixed-port: $mixedPort');
  line('allow-lan: false');
  line('bind-address: 127.0.0.1');
  line('mode: rule');
  line('log-level: $logLevel');
  line('ipv6: true');
  line('external-controller: 127.0.0.1:$controllerPort');
  line('external-controller-cors:');
  line('  allow-origins: []');
  line('  allow-private-network: false');
  line('secret: ${q(controllerSecret)}');
  line('unified-delay: false');
  line('tcp-concurrent: true');
  // `always` resolves the owning process for every accepted connection so the
  // rules page can target applications and usage statistics can group by app.
  line('find-process-mode: always');
  // Use the pinned Country.mmdb for GEOIP and geosite.dat for GEOSITE.
  line('geodata-mode: false');
  line('geo-auto-update: false');
  line('profile:');
  line('  store-selected: false');
  line('  store-fake-ip: false');
  line('tun:');
  line('  enable: false');
  line('  stack: gvisor');
  line('  auto-route: true');
  line('  auto-detect-interface: true');
  // Windows can send DNS in parallel over the physical adapter. Mihomo's
  // strict routing rules keep those queries on the TUN path while it is active.
  line('  strict-route: true');
  line('  device: Yunxian');
  line('  mtu: 1500');
  line('  dns-hijack:');
  line('    - any:53');
  line('dns:');
  line('  enable: true');
  line('  ipv6: true');
  line('  enhanced-mode: fake-ip');
  line('  fake-ip-range: 198.18.0.1/16');
  line('  fake-ip-filter:');
  for (final filter in const [
    '*.lan',
    '*.local',
    '+.home.arpa',
    'localhost.ptlogin2.qq.com',
  ]) {
    line('    - ${q(filter)}');
  }
  line('  default-nameserver:');
  for (final ns in const ['223.5.5.5', '119.29.29.29']) {
    line('    - ${q(ns)}');
  }
  line('  proxy-server-nameserver:');
  for (final ns in const ['223.5.5.5', '119.29.29.29']) {
    line('    - ${q(ns)}');
  }
  final nameservers = server?.dns.isNotEmpty == true
      ? server!.dns
      : const ['223.5.5.5', '119.29.29.29', 'tls://1.1.1.1:853'];
  line('  nameserver:');
  for (final ns in nameservers) {
    line('    - ${q(ns)}');
  }
  line('  fallback:');
  for (final ns in const ['tls://1.1.1.1:853', 'tls://8.8.4.4:853']) {
    line('    - ${q(ns)}');
  }
  line('  fallback-filter:');
  line('    geoip: true');
  line('    geoip-code: CN');
  line('    ipcidr:');
  line('      - 240.0.0.0/4');
  if (hosts.isNotEmpty) {
    line('hosts:');
    for (final entry in hosts.entries) {
      line('  ${q(entry.key)}: ${q(entry.value)}');
    }
  }
  if (needsServer) {
    final serverProfile = server!;
    final endpoint = serverProfile.parsedEndpoint;
    final v4 = _firstAddress(serverProfile.addresses, ipv6: false);
    final v6 = _firstAddress(serverProfile.addresses, ipv6: true);
    line('proxies:');
    line('  - name: ${q(proxyOutbound)}');
    line('    type: wireguard');
    line('    server: ${q(endpoint.host)}');
    line('    port: ${endpoint.port}');
    if (v4 != null) line('    ip: ${q(v4)}');
    if (v6 != null) line('    ipv6: ${q(v6)}');
    line('    private-key: ${q(privateKeyBase64!)}');
    line('    public-key: ${q(serverProfile.publicKey)}');
    line('    allowed-ips:');
    for (final route in serverProfile.allowedRoutes) {
      line('      - ${q(route)}');
    }
    line('    udp: true');
    line('    mtu: ${serverProfile.mtu}');
    line('    persistent-keepalive: ${serverProfile.persistentKeepalive}');
    line('    remote-dns-resolve: false');
  }
  line('rules:');
  for (final rule in buildKernelRules(
    mode: plan.mode,
    effectiveLan: plan.lan,
    rules: rules,
  )) {
    line('  - ${q(rule)}');
  }
  return out.toString();
}

String? _firstAddress(List<String> addresses, {required bool ipv6}) {
  for (final raw in addresses) {
    final address = raw.split('/').first.trim();
    final isV6 = address.contains(':');
    if (isV6 == ipv6 && address.isNotEmpty) return address;
  }
  return null;
}

final _secretPattern = RegExp(
  r'^(\s*(?:private-key|secret|pre-shared-key):\s*).*$',
  multiLine: true,
);

/// Removes key material and API credentials from a rendered configuration so
/// it can be shown in diagnostics or compared in tests.
String redactMihomoConfig(String yaml) => yaml.replaceAllMapped(
  _secretPattern,
  (match) => '${match.group(1)}"<redacted>"',
);
