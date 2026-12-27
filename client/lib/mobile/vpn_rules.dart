import 'dart:typed_data';

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:material_ui/material_ui.dart';

import '../domain/rules.dart' show RuleAction;
import '../domain/session.dart';
import 'components.dart';

abstract interface class VpnRuleHost implements Listenable {
  VpnRules get rules;
  bool get canEditRules;
  Future<void> saveRules(VpnRules value);
  Future<List<Map<String, dynamic>>> listApps();
}

enum VpnRuleAction {
  follow(RuleAction.followDefault, '继续按域名和 IP 判断出口'),
  server(RuleAction.server, '已接管的公网流量走个人服务器'),
  direct(RuleAction.direct, '经 VPN 从本机直接联网，计入流量'),
  excluded(null, '交给系统联网，不计入云弦流量');

  const VpnRuleAction(this._action, this.note);
  final RuleAction? _action;
  final String note;
  String get id => _action?.id ?? 'excluded';
  String get label => _action?.label ?? '不接入 VPN';

  static VpnRuleAction _parse(Object? id) =>
      values.where((item) => item.id == id).firstOrNull ??
      (throw const FormatException('无法识别分流策略。'));
}

typedef VpnAppRule = ({String label, VpnRuleAction action});

/// Android stores the rules and increments the version after a successful save.
/// A draft keeps the version it was based on so stale writes can be rejected.
@immutable
class VpnRules {
  const VpnRules({
    this.mode = RouteMode.rule,
    this.lan = true,
    this.version = 0,
  }) : apps = const {},
       domains = const {};

  VpnRules._(
    this.mode,
    this.lan,
    this.version,
    Map<String, VpnAppRule> apps,
    Map<String, VpnRuleAction> domains,
  ) : apps = Map.unmodifiable(apps),
      domains = Map.unmodifiable(domains);

  final RouteMode mode;
  final bool lan;
  final int version;
  final Map<String, VpnAppRule> apps;
  final Map<String, VpnRuleAction> domains;
  bool get effectiveLan => mode == RouteMode.direct || lan;

  VpnRules withMode(RouteMode value) =>
      value == mode ? this : _edit(mode: value);

  factory VpnRules.fromMap(Map data) {
    const invalid = FormatException('无法读取分流规则。');
    final mode = RouteMode.values
        .where((m) => m.name == (data['mode'] ?? 'rule'))
        .firstOrNull;
    final version = data['version'] ?? 0;
    final lan = data['lan'] ?? true;
    final appRows = data['apps'] ?? const [];
    final domainRows = data['domains'] ?? const [];
    if (mode == null ||
        version is! int ||
        version < 0 ||
        lan is! bool ||
        appRows is! List ||
        domainRows is! List) {
      throw invalid;
    }
    final apps = <String, VpnAppRule>{};
    for (final row in appRows) {
      if (row is! Map) throw invalid;
      final package = row['packageName'], label = row['label'];
      if (package is! String ||
          package.isEmpty ||
          apps.containsKey(package) ||
          label is! String ||
          label.isEmpty) {
        throw invalid;
      }
      apps[package] = (
        label: label,
        action: VpnRuleAction._parse(row['action']),
      );
    }
    final domains = <String, VpnRuleAction>{};
    for (final row in domainRows) {
      if (row is! Map || row['domain'] is! String) throw invalid;
      final name = _domain(row['domain']);
      final action = VpnRuleAction._parse(row['action']);
      if (domains.containsKey(name) || !_domainActions.contains(action)) {
        throw invalid;
      }
      domains[name] = action;
    }
    return VpnRules._(mode, lan, version, apps, domains);
  }

  Map<String, dynamic> toMap() => {
    'mode': mode.name,
    'lan': lan,
    'version': version,
    'apps': [
      for (final entry in apps.entries)
        {
          'packageName': entry.key,
          'label': entry.value.label,
          'action': entry.value.action.id,
        },
    ],
    'domains': [
      for (final entry in domains.entries)
        {'domain': entry.key, 'action': entry.value.id},
    ],
  };

  VpnRules _edit({
    RouteMode? mode,
    bool? lan,
    Map<String, VpnAppRule>? apps,
    Map<String, VpnRuleAction>? domains,
  }) => VpnRules._(
    mode ?? this.mode,
    lan ?? this.lan,
    version,
    apps ?? this.apps,
    domains ?? this.domains,
  );

  static const _domainActions = [VpnRuleAction.server, VpnRuleAction.direct];
  static final _label = RegExp(r'^[\p{L}\p{M}\p{N}-]+$', unicode: true);

  // Android canonicalizes internationalized names to ASCII and checks the
  // encoded lengths and duplicates again before writing.
  static String _domain(String input) {
    var name = input.trim().toLowerCase().replaceAll(RegExp('[。．｡]'), '.');
    if (name.endsWith('.')) name = name.substring(0, name.length - 1);
    final labels = name.split('.');
    if (name.length > 253 ||
        labels.length < 2 ||
        RegExp(r'^\d').hasMatch(labels.last) ||
        labels.any(
          (label) =>
              label.length > 63 ||
              !_label.hasMatch(label) ||
              label.startsWith('-') ||
              label.endsWith('-'),
        )) {
      throw const FormatException('请填写有效域名，不含协议、通配符或路径。');
    }
    return name;
  }

  VpnRules _setDomain(String? previous, String input, VpnRuleAction action) {
    final name = _domain(input);
    if (previous != name && domains.containsKey(name)) {
      throw const FormatException('已存在相同域名');
    }
    if (previous == name && domains[name] == action) return this;
    final updated = {...domains}..remove(previous);
    updated[name] = action;
    return _edit(domains: updated);
  }
}

const _locked = '请先断开连接，再修改分流规则。';

Future<void> _save(
  BuildContext context,
  VpnRuleHost host,
  VpnRules next,
) async {
  if (!host.canEditRules) return;
  try {
    await host.saveRules(next);
  } on FormatException catch (error) {
    if (context.mounted) notice(context, error.message);
  }
}

class VpnModePicker extends StatelessWidget {
  const VpnModePicker({
    super.key,
    required this.host,
    this.compact = false,
    this.disabledNote,
  });
  final VpnRuleHost host;
  final bool compact;
  final String? disabledNote;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: host,
    builder: (context, _) {
      final rules = host.rules;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          IgnorePointer(
            ignoring: !host.canEditRules,
            child: Segments(
              labels: [for (final mode in RouteMode.values) mode.label],
              selected: rules.mode.index,
              onChanged: (index) {
                if (index != rules.mode.index) {
                  _save(context, host, rules.withMode(RouteMode.values[index]));
                }
              },
            ),
          ),
          SizedBox(height: compact ? 6 : 11),
          if (host.canEditRules || (!compact && disabledNote == null))
            Note(rules.mode.description),
          if (!host.canEditRules) Note(disabledNote ?? _locked),
        ],
      );
    },
  );
}

class VpnRulesPage extends StatefulWidget {
  const VpnRulesPage({super.key, required this.host, this.disabledNote});
  final VpnRuleHost host;
  final String? disabledNote;

  @override
  State<VpnRulesPage> createState() => _VpnRulesPageState();
}

class _VpnRulesPageState extends State<VpnRulesPage> {
  VpnRuleHost get host => widget.host;
  final _icons = <String, Uint8List>{};

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: host,
    builder: (context, _) {
      final c = MobileColors.of(context);
      final rules = host.rules;
      final direct = rules.mode == RouteMode.direct;
      final custom = rules.mode == RouteMode.rule;
      final editable = host.canEditRules && custom;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          VpnModePicker(host: host, disabledNote: widget.disabledNote),
          const SizedBox(height: 15),
          const Divider(),
          MobileRow(
            leading: const Glyph('lan'),
            title: '局域网直连',
            subtitle: direct ? '直连模式下始终开启' : '优先直接访问打印机和家庭存储设备',
            trailing: MobileSwitch(rules.effectiveLan),
            enabled: host.canEditRules && !direct,
            onTap: () => _save(context, host, rules._edit(lan: !rules.lan)),
          ),
          _heading('按应用分流', '选择应用', editable ? () => _chooseApps(rules) : null),
          Note(custom ? '指定应用出口优先于域名规则。其余应用跟随默认。' : '当前模式暂停应用和域名规则，切回默认后恢复。'),
          for (final app in rules.apps.entries) ...[
            MobileRow(
              leading: _icon(context, _icons[app.key]),
              title: app.value.label,
              subtitle: app.key,
              value: app.value.action.label,
              valueColor: c.jade,
              enabled: editable,
              arrow: editable,
              onTap: () => _editApp(rules, app.key, app.value),
            ),
            const Divider(),
          ],
          _heading('自定义域名', '添加域名', editable ? () => _editDomain(rules) : null),
          const Note('同时匹配域名和子域名。多条命中时，较长的域名优先。'),
          for (final entry in rules.domains.entries) ...[
            MobileRow(
              leading: const Glyph('globe'),
              title: entry.key,
              value: entry.value.label,
              valueColor: c.jade,
              enabled: editable,
              arrow: editable,
              onTap: () => _editDomain(rules, entry.key),
            ),
            const Divider(),
          ],
          const SizedBox(height: 20),
          Note('规则版本 v${rules.version}'),
        ],
      );
    },
  );

  Widget _heading(String title, String action, VoidCallback? onTap) => Padding(
    padding: const EdgeInsets.only(top: 12),
    child: Row(
      children: [
        Expanded(
          child: Text(
            title,
            style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
          ),
        ),
        TextButton.icon(
          onPressed: onTap,
          style: TextButton.styleFrom(
            padding: EdgeInsets.zero,
            textStyle: const TextStyle(fontSize: 13.5),
          ),
          icon: const Icon(Icons.add, size: 17),
          label: Text(action),
        ),
      ],
    ),
  );

  void _chooseApps(VpnRules rules) {
    _edit(
      '选择应用',
      rules,
      (_, save) =>
          _AppChooser(host: host, original: rules, save: save, icons: _icons),
    );
  }

  void _editApp(VpnRules rules, String package, VpnAppRule app) {
    _edit(
      '应用规则',
      rules,
      (_, save) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(app.label, style: const TextStyle(fontWeight: FontWeight.w600)),
          Note(package),
          const SizedBox(height: 8),
          for (final action in VpnRuleAction.values) ...[
            Semantics(
              selected: app.action == action,
              child: MobileRow(
                title: action.label,
                subtitle: action.note,
                arrow: false,
                trailing: app.action == action
                    ? Icon(Icons.check, color: MobileColors.of(context).jade)
                    : null,
                onTap: () => save(
                  () => action == app.action
                      ? rules
                      : rules._edit(
                          apps: {
                            ...rules.apps,
                            package: (label: app.label, action: action),
                          },
                        ),
                ),
              ),
            ),
            const Divider(),
          ],
          SheetAction(
            '移除应用规则',
            () =>
                save(() => rules._edit(apps: {...rules.apps}..remove(package))),
            secondary: true,
            danger: true,
          ),
        ],
      ),
    );
  }

  void _editDomain(VpnRules rules, [String? original]) {
    var name = original ?? '';
    var action = rules.domains[original] ?? VpnRuleAction.server;
    const choices = VpnRules._domainActions;
    _edit(original == null ? '添加域名' : '域名规则', rules, (update, save) {
      void submit() => save(() => rules._setDomain(original, name, action));
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Note('填写域名即可，规则对它的子域名同样生效。'),
          const SizedBox(height: 12),
          TextFormField(
            initialValue: name,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.done,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            decoration: const InputDecoration(
              labelText: '域名',
              hintText: 'example.com',
            ),
            onChanged: (value) {
              name = value;
            },
            onFieldSubmitted: (_) => submit(),
          ),
          const SizedBox(height: 14),
          Segments(
            labels: [for (final item in choices) item.label],
            selected: choices.indexOf(action),
            onChanged: (index) => update(() => action = choices[index]),
          ),
          SheetAction('保存规则', submit),
          if (original != null)
            SheetAction(
              '删除规则',
              () => save(
                () =>
                    rules._edit(domains: {...rules.domains}..remove(original)),
              ),
              secondary: true,
              danger: true,
            ),
        ],
      );
    });
  }

  void _edit(
    String title,
    VpnRules rules,
    Widget Function(StateSetter, _Submit) form,
  ) {
    final session = host;
    String? error;
    bool saving = false;
    mobileSheet<void>(
      context,
      title,
      (_) => StatefulBuilder(
        builder: (sheet, update) {
          Future<void> save(VpnRules Function() change) async {
            if (saving || !session.canEditRules) return;
            FocusScope.of(sheet).unfocus();
            update(() {
              saving = true;
              error = null;
            });
            try {
              final next = change();
              if (next.apps.length > 512 || next.domains.length > 512) {
                throw const FormatException('应用和域名规则各最多 512 条。');
              }
              if (!identical(next, rules)) await session.saveRules(next);
              if (sheet.mounted && ModalRoute.of(sheet)?.isCurrent == true) {
                Navigator.pop(sheet);
              }
            } on FormatException catch (e) {
              if (sheet.mounted) {
                update(() {
                  error = e.message;
                  saving = false;
                });
              }
            }
          }

          return ListenableBuilder(
            listenable: session,
            builder: (context, _) {
              if (!saving) {
                if (!session.canEditRules) return const Note(_locked);
                if (session.rules.version != rules.version) {
                  return const Note('规则已更新，请重新打开后编辑。');
                }
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  IgnorePointer(ignoring: saving, child: form(update, save)),
                  if (saving) const LinearProgressIndicator(),
                  if (error != null)
                    Text(
                      error!,
                      style: TextStyle(color: MobileColors.of(context).danger),
                    ),
                ],
              );
            },
          );
        },
      ),
    );
  }
}

typedef _Submit = void Function(VpnRules Function());

Widget _icon(BuildContext context, Uint8List? bytes) {
  final fallback = Icon(
    Icons.apps_outlined,
    color: MobileColors.of(context).jade,
    size: 28,
  );
  return SizedBox.square(
    dimension: 34,
    child: bytes == null
        ? fallback
        : Image.memory(
            bytes,
            cacheWidth: 96,
            errorBuilder: (_, _, _) => fallback,
          ),
  );
}

class _AppChooser extends StatefulWidget {
  const _AppChooser({
    required this.host,
    required this.original,
    required this.save,
    required this.icons,
  });
  final VpnRuleHost host;
  final VpnRules original;
  final _Submit save;
  final Map<String, Uint8List> icons;

  @override
  State<_AppChooser> createState() => _AppChooserState();
}

class _AppChooserState extends State<_AppChooser> {
  late var _request = widget.host.listApps();
  late final _selected = {...widget.original.apps};
  String _search = '';

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _request,
    builder: (context, snapshot) {
      if (snapshot.hasError) {
        final error = snapshot.error;
        return Column(
          children: [
            Note(error is FormatException ? error.message : '无法读取本机应用。'),
            SheetAction(
              '重试',
              () => setState(() {
                _request = widget.host.listApps();
              }),
            ),
          ],
        );
      }
      if (!snapshot.hasData) {
        return const Padding(
          padding: EdgeInsets.all(24),
          child: Center(child: CircularProgressIndicator()),
        );
      }
      final all = snapshot.requireData;
      final results = all
          .where(
            (app) =>
                (app['label'] as String).toLowerCase().contains(_search) ||
                (app['packageName'] as String).toLowerCase().contains(_search),
          )
          .toList();
      final media = MediaQuery.of(context);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Note('勾选后点完成，再点应用选择出口。取消勾选会移除该应用的规则。'),
          const SizedBox(height: 12),
          TextField(
            decoration: const InputDecoration(
              hintText: '搜索应用名称或包名',
              prefixIcon: Icon(Icons.search),
            ),
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            textInputAction: TextInputAction.search,
            onChanged: (text) =>
                setState(() => _search = text.trim().toLowerCase()),
          ),
          const SizedBox(height: 8),
          if (results.isEmpty)
            Note(all.isEmpty ? '未找到可选择的应用。' : '没有匹配的应用。')
          else
            SizedBox(
              height: (media.size.height - media.viewInsets.bottom - 315).clamp(
                136.0,
                440.0,
              ),
              child: ListView.builder(
                primary: false,
                itemCount: results.length,
                itemBuilder: (context, index) {
                  final app = results[index];
                  final String key = app['packageName'], label = app['label'];
                  final selected = _selected.containsKey(key);
                  return Semantics(
                    selected: selected,
                    child: MobileRow(
                      title: label,
                      subtitle: key,
                      leading: _icon(context, app['icon'] as Uint8List?),
                      trailing: Icon(
                        selected
                            ? Icons.check_circle
                            : Icons.radio_button_unchecked,
                        color: selected
                            ? MobileColors.of(context).jade
                            : MobileColors.of(context).soft,
                      ),
                      onTap: () => setState(() {
                        if (selected) {
                          _selected.remove(key);
                        } else {
                          _selected[key] =
                              widget.original.apps[key] ??
                              (label: label, action: VpnRuleAction.follow);
                        }
                      }),
                    ),
                  );
                },
              ),
            ),
          SheetAction(
            '完成',
            () => widget.save(() {
              // Keep only selected icons in memory. No app list or icon is persisted.
              widget.icons.clear();
              for (final app in all) {
                final String package = app['packageName'];
                final icon = app['icon'];
                if (_selected.containsKey(package) && icon is Uint8List) {
                  widget.icons[package] = icon;
                }
              }
              if (mapEquals(_selected, widget.original.apps)) {
                return widget.original;
              }
              return widget.original._edit(apps: _selected);
            }),
          ),
        ],
      );
    },
  );
}
