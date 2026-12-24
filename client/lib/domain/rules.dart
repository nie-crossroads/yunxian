import 'dart:convert';

/// F04 policy rules: application rules and custom domain rules. Pure Dart so
/// the same decision order can be compiled for the kernel and used to explain
/// why a connection used a particular outbound.
enum RuleKind {
  application('app', '应用'),
  domain('domain', '域名');

  const RuleKind(this.id, this.label);
  final String id;
  final String label;

  static RuleKind parse(String? id) =>
      values.firstWhere((kind) => kind.id == id, orElse: () => RuleKind.domain);
}

enum DomainMatch {
  exact('exact', '完全匹配'),
  suffix('suffix', '域名后缀'),
  keyword('keyword', '包含关键词');

  const DomainMatch(this.id, this.label);
  final String id;
  final String label;

  static DomainMatch parse(String? id) => values.firstWhere(
    (value) => value.id == id,
    orElse: () => DomainMatch.suffix,
  );
}

enum RuleAction {
  followDefault('default', '跟随默认'),
  server('server', '个人服务器'),
  direct('direct', '直接连接');

  const RuleAction(this.id, this.label);
  final String id;
  final String label;

  static RuleAction parse(String? id) => values.firstWhere(
    (action) => action.id == id,
    orElse: () => RuleAction.followDefault,
  );
}

/// Normalizes a process name: accepts a full Windows path or a bare name.
/// Returns lowercase `name.exe` or null when invalid.
String? normalizeProcessName(String input) {
  var value = input.trim();
  if (value.isEmpty) return null;
  if (value.startsWith('"') && value.endsWith('"') && value.length > 1) {
    value = value.substring(1, value.length - 1);
  }
  final parts = value.split(RegExp(r'[\\/]'));
  value = parts.last.trim().toLowerCase();
  if (value.isEmpty || value.length > 260) return null;
  if (RegExp(r'[\x00-\x1f<>:"|?*,]').hasMatch(value)) return null;
  if (!value.endsWith('.exe') && !value.endsWith('.com')) {
    value = '$value.exe';
  }
  return value;
}

/// Normalizes a custom domain target. Supports `example.com`, `.example.com`
/// and `*.example.com` (stored without the leading wildcard).
String? normalizeDomainTarget(
  String input, {
  DomainMatch match = DomainMatch.suffix,
}) {
  var value = input.trim().toLowerCase();
  if (value.startsWith('*.')) value = value.substring(2);
  if (value.startsWith('.')) value = value.substring(1);
  if (value.endsWith('.')) value = value.substring(0, value.length - 1);
  if (value.isEmpty || value.length > 253) return null;
  if (value.contains(RegExp(r'\s'))) return null;
  if (match != DomainMatch.keyword &&
      !value.contains('.') &&
      value != 'localhost') {
    return null;
  }
  if (!RegExp(r'^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$').hasMatch(value)) {
    return null;
  }
  if (value.contains('..')) return null;
  return value;
}

class PolicyRule {
  const PolicyRule({
    required this.id,
    required this.kind,
    required this.target,
    required this.action,
    this.match = DomainMatch.suffix,
    this.enabled = true,
    this.note,
  });

  final String id;
  final RuleKind kind;

  /// Lowercase process name (`chrome.exe`) or normalized domain.
  final String target;
  final RuleAction action;

  /// Only meaningful for [RuleKind.domain].
  final DomainMatch match;
  final bool enabled;
  final String? note;

  String get kindLabel => kind.label;
  String get targetLabel => kind == RuleKind.application
      ? target
      : switch (match) {
          DomainMatch.exact => target,
          DomainMatch.suffix => '*.$target',
          DomainMatch.keyword => '*$target*',
        };

  String get actionLabel => action.label;

  /// Kernel rule lines this entry contributes. Application `followDefault`
  /// emits nothing; domain entries never accept `followDefault`.
  List<String> kernelRules(String proxyOutbound) {
    if (!enabled || action == RuleAction.followDefault) return const [];
    final outbound = action == RuleAction.direct ? 'DIRECT' : proxyOutbound;
    if (kind == RuleKind.application) {
      return ['PROCESS-NAME,$target,$outbound'];
    }
    return switch (match) {
      DomainMatch.exact => ['DOMAIN,$target,$outbound'],
      DomainMatch.suffix => ['DOMAIN-SUFFIX,$target,$outbound'],
      DomainMatch.keyword => ['DOMAIN-KEYWORD,$target,$outbound'],
    };
  }

  /// Whether this domain rule matches [domain] (already lowercase).
  bool matchesDomain(String domain) {
    if (kind != RuleKind.domain) return false;
    return switch (match) {
      DomainMatch.exact => domain == target,
      DomainMatch.suffix => domain == target || domain.endsWith('.$target'),
      DomainMatch.keyword => domain.contains(target),
    };
  }

  PolicyRule copyWith({
    String? target,
    RuleAction? action,
    DomainMatch? match,
    bool? enabled,
    String? note,
  }) => PolicyRule(
    id: id,
    kind: kind,
    target: target ?? this.target,
    action: action ?? this.action,
    match: match ?? this.match,
    enabled: enabled ?? this.enabled,
    note: note ?? this.note,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind.id,
    'target': target,
    'action': action.id,
    if (kind == RuleKind.domain) 'match': match.id,
    'enabled': enabled,
    if (note != null) 'note': note,
  };

  factory PolicyRule.fromJson(Map<String, Object?> json) => PolicyRule(
    id: json['id'] as String,
    kind: RuleKind.parse(json['kind'] as String?),
    target: json['target'] as String,
    action: RuleAction.parse(json['action'] as String?),
    match: DomainMatch.parse(json['match'] as String?),
    enabled: json['enabled'] as bool? ?? true,
    note: json['note'] as String?,
  );
}

class RuleConflict {
  const RuleConflict({
    required this.ruleId,
    required this.message,
    this.otherRuleId,
    this.blocking = false,
  });

  final String ruleId;
  final String? otherRuleId;
  final String message;

  /// Blocking conflicts cannot be saved (duplicate identical rules).
  final bool blocking;
}

/// Versioned rule set. [version] increases on every saved change and is part of
/// the kernel session plan so a rule edit can be applied while connected.
class PolicyRuleSet {
  const PolicyRuleSet({
    this.version = 0,
    this.updatedAt,
    this.rules = const [],
  });

  final int version;
  final DateTime? updatedAt;
  final List<PolicyRule> rules;

  List<PolicyRule> get enabledRules => [
    for (final rule in rules)
      if (rule.enabled) rule,
  ];

  bool get hasProcessRules => enabledRules.any(
    (rule) =>
        rule.kind == RuleKind.application &&
        rule.action != RuleAction.followDefault,
  );

  String get versionLabel {
    if (version <= 0) return '默认规则';
    final time = updatedAt?.toLocal();
    final stamp = time == null
        ? ''
        : ' · ${time.month.toString().padLeft(2, '0')}-${time.day.toString().padLeft(2, '0')} '
              '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
    return '规则版本 v$version$stamp';
  }

  PolicyRuleSet copyWith({
    int? version,
    DateTime? updatedAt,
    List<PolicyRule>? rules,
  }) => PolicyRuleSet(
    version: version ?? this.version,
    updatedAt: updatedAt ?? this.updatedAt,
    rules: rules ?? this.rules,
  );

  Map<String, Object?> toJson() => {
    'schema': 1,
    'version': version,
    if (updatedAt != null) 'updatedAt': updatedAt!.toUtc().toIso8601String(),
    'rules': [for (final rule in rules) rule.toJson()],
  };

  factory PolicyRuleSet.fromJson(Map<String, Object?> json) {
    final schema = json['schema'];
    if (schema != null && schema != 1) {
      throw FormatException('不支持的规则文件版本：$schema');
    }
    final raw = json['rules'];
    if (raw is! List) throw const FormatException('规则文件缺少 rules 列表');
    final rules = <PolicyRule>[];
    for (final item in raw) {
      final rule = PolicyRule.fromJson(Map<String, Object?>.from(item as Map));
      final normalized = switch (rule.kind) {
        RuleKind.application => normalizeProcessName(rule.target),
        RuleKind.domain => normalizeDomainTarget(
          rule.target,
          match: rule.match,
        ),
      };
      if (normalized == null) {
        throw FormatException('规则目标无效：${rule.target}');
      }
      if (rule.kind == RuleKind.domain &&
          rule.action == RuleAction.followDefault) {
        throw FormatException('域名规则不能跟随默认：${rule.target}');
      }
      rules.add(rule.copyWith(target: normalized));
    }
    return PolicyRuleSet(
      version: (json['version'] as num?)?.toInt() ?? 0,
      updatedAt: DateTime.tryParse(json['updatedAt'] as String? ?? ''),
      rules: List.unmodifiable(rules),
    );
  }

  static PolicyRuleSet decode(String text) {
    final decoded = jsonDecode(text);
    if (decoded is! Map) throw const FormatException('规则文件格式无效');
    return PolicyRuleSet.fromJson(Map<String, Object?>.from(decoded));
  }

  String encode() => const JsonEncoder.withIndent('  ').convert(toJson());
}

/// Returns the index of an existing rule with the same identity, or -1.
int findRuleIndex(
  List<PolicyRule> rules, {
  required RuleKind kind,
  required String target,
  DomainMatch match = DomainMatch.suffix,
}) {
  for (var i = 0; i < rules.length; i++) {
    final rule = rules[i];
    if (rule.kind != kind || rule.target != target) continue;
    if (kind == RuleKind.domain && rule.match != match) continue;
    return i;
  }
  return -1;
}

/// Reports rule overlaps and precedence notes without modifying the rules.
/// The kernel matches top-down, so the earlier rule wins.
List<RuleConflict> detectRuleConflicts(PolicyRuleSet set) {
  final conflicts = <RuleConflict>[];
  final enabled = [
    for (final rule in set.enabledRules)
      if (rule.action != RuleAction.followDefault) rule,
  ];
  for (var i = 0; i < enabled.length; i++) {
    for (var j = i + 1; j < enabled.length; j++) {
      final a = enabled[i];
      final b = enabled[j];
      if (a.kind != b.kind) {
        if (a.kind == RuleKind.application || b.kind == RuleKind.application) {
          final app = a.kind == RuleKind.application ? a : b;
          final domain = a.kind == RuleKind.domain ? a : b;
          if (app.action != domain.action) {
            conflicts.add(
              RuleConflict(
                ruleId: app.id,
                otherRuleId: domain.id,
                message:
                    '应用规则 ${app.target} 指定${app.action.label}，优先于域名规则 ${domain.targetLabel}（${domain.action.label}）。',
              ),
            );
          }
        }
        continue;
      }
      if (a.kind == RuleKind.application) continue;
      final overlap = _domainsOverlap(a, b);
      if (!overlap) continue;
      final sameAction = a.action == b.action;
      if (sameAction) {
        conflicts.add(
          RuleConflict(
            ruleId: b.id,
            otherRuleId: a.id,
            message:
                '域名规则 ${b.targetLabel} 与 ${a.targetLabel} 出口相同且范围重叠，将被前者优先匹配。',
          ),
        );
      } else {
        conflicts.add(
          RuleConflict(
            ruleId: b.id,
            otherRuleId: a.id,
            message:
                '域名规则 ${b.targetLabel}（${b.action.label}）与 ${a.targetLabel}（${a.action.label}）范围重叠，按顺序由前者生效。',
          ),
        );
      }
    }
  }
  // Duplicate identities are blocking.
  final seen = <String>{};
  for (final rule in set.rules) {
    final key = rule.kind == RuleKind.application
        ? 'app:${rule.target}'
        : 'domain:${rule.match.id}:${rule.target}';
    if (!seen.add(key)) {
      conflicts.add(
        RuleConflict(
          ruleId: rule.id,
          message: '存在重复规则：${rule.targetLabel}',
          blocking: true,
        ),
      );
    }
  }
  return conflicts;
}

bool _domainsOverlap(PolicyRule a, PolicyRule b) {
  bool covers(PolicyRule pattern, PolicyRule candidate) {
    // Does every domain matched by [candidate] also match [pattern]?
    switch (pattern.match) {
      case DomainMatch.exact:
        return candidate.match == DomainMatch.exact &&
            candidate.target == pattern.target;
      case DomainMatch.suffix:
        return switch (candidate.match) {
          DomainMatch.exact || DomainMatch.suffix =>
            candidate.target == pattern.target ||
                candidate.target.endsWith('.${pattern.target}'),
          DomainMatch.keyword => pattern.target.contains(candidate.target),
        };
      case DomainMatch.keyword:
        return candidate.target.contains(pattern.target);
    }
  }

  return covers(a, b) || covers(b, a);
}

/// Applies an add-or-update operation while preserving stable order. Returns
/// the next set, or throws [FormatException] with a user-facing message.
PolicyRuleSet upsertRule(
  PolicyRuleSet set, {
  String? id,
  required RuleKind kind,
  required String target,
  required RuleAction action,
  DomainMatch match = DomainMatch.suffix,
  bool enabled = true,
  DateTime? now,
}) {
  final normalized = kind == RuleKind.application
      ? normalizeProcessName(target)
      : normalizeDomainTarget(target, match: match);
  if (normalized == null) {
    throw FormatException(
      kind == RuleKind.application
          ? '请输入有效的应用名称或路径（如 chrome.exe）'
          : '请输入有效的域名（如 example.com）',
    );
  }
  if (kind == RuleKind.domain && action == RuleAction.followDefault) {
    throw const FormatException('域名规则只能选择个人服务器或直接连接');
  }
  final rules = [...set.rules];
  final existing = id != null
      ? rules.indexWhere((rule) => rule.id == id)
      : findRuleIndex(rules, kind: kind, target: normalized, match: match);
  // A domain target with the same domain but another match mode is a different
  // rule and may intentionally coexist (the conflict list explains overlap).
  final nextRule = PolicyRule(
    id: existing >= 0 ? rules[existing].id : _newRuleId(set, kind, normalized),
    kind: kind,
    target: normalized,
    action: kind == RuleKind.application ? action : action,
    match: kind == RuleKind.application ? DomainMatch.suffix : match,
    enabled: enabled,
  );
  if (existing >= 0) {
    rules[existing] = nextRule;
  } else {
    rules.add(nextRule);
  }
  final next = set.copyWith(
    version: set.version + 1,
    updatedAt: now ?? DateTime.now(),
    rules: List.unmodifiable(rules),
  );
  final blocking = detectRuleConflicts(next).where((c) => c.blocking).toList();
  if (blocking.isNotEmpty) {
    throw FormatException(blocking.first.message);
  }
  return next;
}

PolicyRuleSet removeRule(PolicyRuleSet set, String id, {DateTime? now}) {
  final rules = [
    for (final rule in set.rules)
      if (rule.id != id) rule,
  ];
  if (rules.length == set.rules.length) return set;
  return set.copyWith(
    version: set.version + 1,
    updatedAt: now ?? DateTime.now(),
    rules: List.unmodifiable(rules),
  );
}

PolicyRuleSet setRuleEnabled(
  PolicyRuleSet set,
  String id,
  bool enabled, {
  DateTime? now,
}) {
  final index = set.rules.indexWhere((rule) => rule.id == id);
  if (index < 0 || set.rules[index].enabled == enabled) return set;
  final rules = [...set.rules];
  rules[index] = rules[index].copyWith(enabled: enabled);
  return set.copyWith(
    version: set.version + 1,
    updatedAt: now ?? DateTime.now(),
    rules: List.unmodifiable(rules),
  );
}

String _newRuleId(PolicyRuleSet set, RuleKind kind, String target) {
  final used = {for (final rule in set.rules) rule.id};
  final prefix = kind == RuleKind.application ? 'app' : 'domain';
  final slug = target.replaceAll(RegExp(r'[^a-z0-9]+'), '-');
  var candidate = '$prefix-$slug';
  var suffix = 2;
  while (used.contains(candidate)) {
    candidate = '$prefix-$slug-$suffix';
    suffix++;
  }
  return candidate;
}

/// Explicit precedence notes shown alongside the rule list.
List<String> ruleOrderNotes() => const [
  '同一连接自上而下匹配：局域网例外 → 应用规则 → 自定义域名 → 国内域名 → 国内 IP → 默认策略。',
  '应用规则优先于网站分流；全局和直连模式会暂停应用与自定义域名规则并保留配置。',
];
