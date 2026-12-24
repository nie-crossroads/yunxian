import 'rules.dart';
import 'session.dart';

/// Pure-Dart description of the rule order compiled for the kernel.
/// LAN bypass is emitted first, then phase-4 application and custom-domain
/// rules, then regional classification and the final fallback.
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
/// Custom rules are only active in [RouteMode.rule]; global and direct pause
/// them while keeping the saved configuration.
List<String> buildKernelRules({
  required RouteMode mode,
  required bool effectiveLan,
  PolicyRuleSet? rules,
}) {
  final list = <String>[];
  final lan = <String>[];
  if (effectiveLan) {
    for (final cidr in lanV4Cidrs) {
      lan.add('IP-CIDR,$cidr,DIRECT,no-resolve');
    }
    for (final cidr in lanV6Cidrs) {
      lan.add('IP-CIDR6,$cidr,DIRECT,no-resolve');
    }
    for (final suffix in lanDomainSuffixes) {
      lan.add('DOMAIN-SUFFIX,$suffix,DIRECT');
    }
    lan.add('GEOSITE,private,DIRECT');
  }
  list.addAll(lan);
  switch (mode) {
    case RouteMode.direct:
      list.add('MATCH,DIRECT');
    case RouteMode.global:
      list.add('MATCH,$proxyOutbound');
    case RouteMode.rule:
      if (rules != null) {
        for (final rule in rules.rules) {
          if (rule.kind == RuleKind.application) {
            list.addAll(rule.kernelRules(proxyOutbound));
          }
        }
        for (final rule in rules.rules) {
          if (rule.kind == RuleKind.domain) {
            list.addAll(rule.kernelRules(proxyOutbound));
          }
        }
      }
      list.add('GEOSITE,cn,DIRECT');
      list.add('GEOIP,CN,DIRECT');
      list.add('MATCH,$proxyOutbound');
  }
  return list;
}

/// Human-readable explanation of why an outbound was chosen. Used by tests and
/// the hit-reason UI; unknown targets fall back to the server in default mode,
/// matching the kernel's `MATCH` rule.
class RouteDecision {
  const RouteDecision(
    this.direct,
    this.rule,
    this.reason, {
    this.ruleId,
    this.ruleLabel,
  });
  final bool direct;
  final String rule;
  final String reason;

  /// Matched policy rule id/label when a phase-4 rule decided the route.
  final String? ruleId;
  final String? ruleLabel;
}

RouteDecision explainRoute({
  required RouteMode mode,
  required bool effectiveLan,
  bool isLan = false,
  String? domain,
  String? processName,
  bool domainInChinaList = false,
  bool ipInChina = false,
  bool ipKnown = true,
  PolicyRuleSet? rules,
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
  final normalizedProcess = processName == null
      ? null
      : normalizeProcessName(processName);
  final normalizedDomain = domain?.trim().toLowerCase().replaceFirst(
    RegExp(r'\.$'),
    '',
  );
  if (rules != null) {
    for (final rule in rules.rules) {
      if (!rule.enabled || rule.kind != RuleKind.application) continue;
      if (rule.action == RuleAction.followDefault) continue;
      if (normalizedProcess == null || rule.target != normalizedProcess) {
        continue;
      }
      final direct = rule.action == RuleAction.direct;
      return RouteDecision(
        direct,
        'process:${rule.target}',
        '应用 ${rule.target} 指定${rule.action.label}',
        ruleId: rule.id,
        ruleLabel: rule.targetLabel,
      );
    }
    if (normalizedDomain != null && normalizedDomain.isNotEmpty) {
      for (final rule in rules.rules) {
        if (!rule.enabled || rule.kind != RuleKind.domain) continue;
        if (!rule.matchesDomain(normalizedDomain)) continue;
        final direct = rule.action == RuleAction.direct;
        return RouteDecision(
          direct,
          'domain:${rule.targetLabel}',
          '自定义域名 ${rule.targetLabel} 指定${rule.action.label}',
          ruleId: rule.id,
          ruleLabel: rule.targetLabel,
        );
      }
    }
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
