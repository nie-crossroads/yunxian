import 'dart:convert';
import 'dart:io';

import '../../domain/routing.dart';
import '../../domain/rules.dart';
import '../../domain/server.dart';
import '../../domain/session.dart';

const firstOnlineMember = 'YX-ROUTE-1';

/// A malformed member could prevent the kernel loading every other peer.
/// Check each entry separately before including it in a shared config.
void validateWireGuardMember(ServerProfile profile) {
  bool validPrefix(String text, {bool address = false}) {
    final parts = text.split('/');
    final ip = InternetAddress.tryParse(parts.first);
    if (ip == null) return false;
    if (address && parts.length == 1) return true;
    final bits = parts.length == 2 ? int.tryParse(parts.last) : null;
    return bits != null &&
        bits >= 0 &&
        bits <= (ip.type == InternetAddressType.IPv4 ? 32 : 128);
  }

  profile.parsedEndpoint;
  if (base64.decode(profile.publicKey).length != 32 ||
      profile.addresses.isEmpty ||
      !profile.addresses.every((value) => validPrefix(value, address: true)) ||
      profile.allowedRoutes.isEmpty ||
      !profile.allowedRoutes.every(validPrefix) ||
      profile.mtu <= 0 ||
      profile.mtu > 65535 ||
      profile.persistentKeepalive < 0 ||
      profile.persistentKeepalive > 65535) {
    throw const FormatException('invalid WireGuard member');
  }
}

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
  List<ProbeProxyEntry> alternatives = const [],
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
  void renderExit(String name, ServerProfile serverProfile, String key) {
    final endpoint = serverProfile.parsedEndpoint;
    final v4 = _firstAddress(serverProfile.addresses, ipv6: false);
    final v6 = _firstAddress(serverProfile.addresses, ipv6: true);
    line('  - name: ${q(name)}');
    line('    type: wireguard');
    line('    server: ${q(endpoint.host)}');
    line('    port: ${endpoint.port}');
    if (v4 != null) line('    ip: ${q(v4)}');
    if (v6 != null) line('    ipv6: ${q(v6)}');
    line('    private-key: ${q(key)}');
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

  if (needsServer) {
    line('proxies:');
    if (plan.automaticSelection && alternatives.isNotEmpty) {
      renderExit(firstOnlineMember, server!, privateKeyBase64!);
      for (final entry in alternatives) {
        renderExit(entry.name, entry.server, entry.privateKeyBase64);
      }
      // Rules always target the same group. Selection is session-local.
      line('proxy-groups:');
      line('  - name: ${q(proxyOutbound)}');
      line('    type: select');
      line('    proxies:');
      line('      - ${q(firstOnlineMember)}');
      for (final entry in alternatives) {
        line('      - ${q(entry.name)}');
      }
    } else {
      renderExit(proxyOutbound, server!, privateKeyBase64!);
    }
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

class ProbeProxyEntry {
  const ProbeProxyEntry({
    required this.name,
    required this.server,
    required this.privateKeyBase64,
  });

  final String name;
  final ServerProfile server;
  final String privateKeyBase64;
}

/// Minimal kernel configuration used only for short-lived latency and speed
/// probes. It never creates TUN or changes system proxy settings.
String buildProbeConfig({
  required List<ProbeProxyEntry> entries,
  required int mixedPort,
  required int controllerPort,
  required String controllerSecret,
  String logLevel = 'warning',
}) {
  if (entries.isEmpty) throw ArgumentError('entries must not be empty');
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
  line('find-process-mode: off');
  line('geodata-mode: false');
  line('geo-auto-update: false');
  line('profile:');
  line('  store-selected: false');
  line('  store-fake-ip: false');
  line('tun:');
  line('  enable: false');
  line('dns:');
  line('  enable: true');
  line('  ipv6: true');
  line('  enhanced-mode: fake-ip');
  line('  fake-ip-range: 198.18.0.1/16');
  line('  default-nameserver:');
  for (final ns in const ['223.5.5.5', '119.29.29.29']) {
    line('    - ${q(ns)}');
  }
  line('  proxy-server-nameserver:');
  for (final ns in const ['223.5.5.5', '119.29.29.29']) {
    line('    - ${q(ns)}');
  }
  line('  nameserver:');
  for (final ns in const ['223.5.5.5', '119.29.29.29', 'tls://1.1.1.1:853']) {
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
  line('proxies:');
  for (final entry in entries) {
    final server = entry.server;
    final endpoint = server.parsedEndpoint;
    final v4 = _firstAddress(server.addresses, ipv6: false);
    final v6 = _firstAddress(server.addresses, ipv6: true);
    line('  - name: ${q(entry.name)}');
    line('    type: wireguard');
    line('    server: ${q(endpoint.host)}');
    line('    port: ${endpoint.port}');
    if (v4 != null) line('    ip: ${q(v4)}');
    if (v6 != null) line('    ipv6: ${q(v6)}');
    line('    private-key: ${q(entry.privateKeyBase64)}');
    line('    public-key: ${q(server.publicKey)}');
    line('    allowed-ips:');
    for (final route in server.allowedRoutes) {
      line('      - ${q(route)}');
    }
    line('    udp: true');
    line('    mtu: ${server.mtu}');
    line('    persistent-keepalive: ${server.persistentKeepalive}');
    line('    remote-dns-resolve: false');
  }
  line('rules:');
  // Speed tests use the mixed port. Batch latency checks address each
  // outbound explicitly via the control API and need no mixed-port route.
  final outbound = entries.length == 1 ? entries.single.name : 'REJECT';
  line('  - ${q('MATCH,$outbound')}');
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
