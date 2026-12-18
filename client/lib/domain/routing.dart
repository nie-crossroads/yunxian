import 'session.dart';

/// Pure-Dart description of the rule order compiled for the kernel.
/// Phase 2 covers regional routing, LAN bypass and the three modes; application
/// and custom-domain policy rules arrive in phase 4 before `GEOSITE,cn`.
const String proxyOutbound = 'YUNXIAN-EXIT';
const String proxyGroup = 'YUNXIAN';

const List<String> lanV4Cidrs = [
  '10.0.0.0/8',
  '100.64.0.0/10',
  '127.0.0.0/8',
  '169.254.0.0/16',
  '172.16.0.0/12',
  '192.168.0.0/16',
];

const List<String> lanV6Cidrs = ['fc00::/7', 'fe80::/10', '::1/128'];

const List<String> lanDomainSuffixes = ['local', 'lan', 'home.arpa'];

/// Ordered rules in Mihomo syntax for the given mode and LAN preference.
/// LAN bypass is emitted before the mode decision, so global mode keeps LAN
/// traffic direct while direct mode still routes everything direct.
List<String> buildKernelRules({
  required RouteMode mode,
  required bool effectiveLan,
}) {
  final rules = <String>[];
  if (effectiveLan) {
    for (final cidr in lanV4Cidrs) {
      rules.add('IP-CIDR,$cidr,DIRECT,no-resolve');
    }
    for (final cidr in lanV6Cidrs) {
      rules.add('IP-CIDR6,$cidr,DIRECT,no-resolve');
    }
    for (final suffix in lanDomainSuffixes) {
      rules.add('DOMAIN-SUFFIX,$suffix,DIRECT');
    }
    rules.add('GEOSITE,private,DIRECT');
  }
  switch (mode) {
    case RouteMode.direct:
      rules.add('MATCH,DIRECT');
    case RouteMode.global:
      rules.add('MATCH,$proxyOutbound');
    case RouteMode.rule:
      rules.add('GEOSITE,cn,DIRECT');
      rules.add('GEOIP,CN,DIRECT');
      rules.add('MATCH,$proxyOutbound');
  }
  return rules;
}

/// Human-readable explanation of why an outbound was chosen. Used by tests and
/// the phase-4 hit-reason UI; unknown targets fall back to the server in
/// default mode, matching the kernel's `MATCH` rule.
class RouteDecision {
  const RouteDecision(this.direct, this.rule, this.reason);
  final bool direct;
  final String rule;
  final String reason;
}

RouteDecision explainRoute({
  required RouteMode mode,
  required bool effectiveLan,
  bool isLan = false,
  String? domain,
  bool domainInChinaList = false,
  bool ipInChina = false,
  bool ipKnown = true,
}) {
  if (effectiveLan) {
    if (isLan) return const RouteDecision(true, 'lan', '局域网直连已开启');
    final lower = domain?.toLowerCase();
    if (lower != null &&
        lanDomainSuffixes.any((s) => lower == s || lower.endsWith('.$s'))) {
      return const RouteDecision(true, 'lan-domain', '本地域名');
    }
  }
  if (mode == RouteMode.direct) {
    return const RouteDecision(true, 'direct', '直连模式');
  }
  if (mode == RouteMode.global) {
    return const RouteDecision(false, 'global', '全局模式经个人服务器');
  }
  if (domainInChinaList) {
    return const RouteDecision(true, 'geosite:cn', '域名为中国大陆分类');
  }
  if (!ipKnown) {
    return const RouteDecision(false, 'match', '无法归类，按默认策略经个人服务器');
  }
  if (ipInChina) {
    return const RouteDecision(true, 'geoip:cn', '目标 IP 属于中国大陆');
  }
  return const RouteDecision(false, 'match', '非中国大陆目标经个人服务器');
}
