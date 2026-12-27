import 'package:material_ui/material_ui.dart';

import '../domain/rules.dart';
import '../domain/session.dart';
import 'components.dart';

// An excluded Android app is outside the VPN, unlike an app routed directly.
enum _AppRoute {
  follow(RuleAction.followDefault, '根据域名和 IP 决定出口'),
  server(RuleAction.server, '已接管的公网请求走个人服务器'),
  direct(RuleAction.direct, '通过云弦直接联网'),
  excluded(null, '交给系统联网，不计入云弦流量');

  const _AppRoute(this.action, this.note);
  final RuleAction? action;
  final String note;
  String get label => action?.label ?? '不接入 VPN';
}

/// In-memory examples shared by the overview and rules tabs.
class MobileRules extends ChangeNotifier {
  MobileRules({this.canUseServer});

  final bool Function()? canUseServer;
  SessionState _routing = const SessionState(tun: true, proxy: false);
  final _apps = {0, 1, 3};
  final _routes = {
    1: _AppRoute.direct,
    3: _AppRoute.server,
    4: _AppRoute.direct,
  };
  PolicyRuleSet _domains = const PolicyRuleSet(
    rules: [
      PolicyRule(
        id: 'example',
        kind: RuleKind.domain,
        target: 'example.org',
        action: RuleAction.server,
      ),
      PolicyRule(
        id: 'home',
        kind: RuleKind.domain,
        target: 'home.arpa',
        action: RuleAction.direct,
      ),
    ],
  );

  RouteMode get mode => _routing.mode;
  bool get effectiveLan => _routing.effectiveLan;

  bool setMode(RouteMode mode) {
    if (mode == this.mode) return true;
    if (mode != RouteMode.direct && canUseServer?.call() == false) return false;
    _routing = _routing.select(mode: mode);
    notifyListeners();
    return true;
  }

  void _toggleLan() {
    if (mode == RouteMode.direct) return;
    _routing = _routing.select(lan: !effectiveLan);
    notifyListeners();
  }

  _AppRoute _routeFor(int index) => _routes[index] ?? _AppRoute.follow;

  void _toggleApp(int index) {
    if (!_apps.add(index)) {
      _apps.remove(index);
      _routes.remove(index);
    }
    notifyListeners();
  }

  void _setApp(int index, _AppRoute route) {
    _routes[index] = route;
    notifyListeners();
  }

  // The prototype accepts bare host names only. Keep the shared suffix rules
  // for matching and updates, but reject wildcards and IP literals here.
  static final _host = RegExp(
    r'^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$',
  );

  String? _saveDomain(String input, RuleAction action, String? id) {
    final name = input.trim().toLowerCase();
    if (!_host.hasMatch(name)) return '请输入有效域名，例如 example.com';
    if (_domains.rules.any((rule) => rule.target == name && rule.id != id)) {
      return '已存在相同域名';
    }
    _domains = upsertRule(
      _domains,
      id: id,
      kind: RuleKind.domain,
      target: name,
      action: action,
    );
    notifyListeners();
    return null;
  }

  void _deleteDomain(String id) {
    _domains = removeRule(_domains, id);
    notifyListeners();
  }
}

class ModePicker extends StatelessWidget {
  const ModePicker({super.key, required this.rules});
  final MobileRules rules;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Segments(
          labels: [for (final mode in RouteMode.values) mode.label],
          selected: rules.mode.index,
          onChanged: (index) {
            if (!rules.setMode(RouteMode.values[index])) {
              notice(context, '请先断开并添加个人服务器');
            }
          },
        ),
        SizedBox(height: MediaQuery.sizeOf(context).height <= 680 ? 6 : 11),
        Note(switch (rules.mode) {
          RouteMode.rule => RouteMode.rule.description,
          RouteMode.global => '已接管的公网流量全部走个人服务器',
          RouteMode.direct => '所有已接管的流量直接联网，保留本地统计',
        }),
      ],
    );
  }
}

class RulesPage extends StatelessWidget {
  const RulesPage({super.key, required this.rules});
  final MobileRules rules;

  @override
  Widget build(BuildContext context) {
    final c = MobileColors.of(context);
    final direct = rules.mode == RouteMode.direct;
    final enabled = rules.mode == RouteMode.rule;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ModePicker(rules: rules),
        const SizedBox(height: 15),
        Divider(color: c.line, height: 1),
        MobileRow(
          leading: const Glyph('lan'),
          title: '局域网直连',
          subtitle: direct ? '直连模式下始终开启' : '直接访问打印机和家庭存储设备',
          trailing: MobileSwitch(rules.effectiveLan),
          minHeight: 63,
          enabled: !direct,
          onTap: rules._toggleLan,
        ),
        _RuleGroup(
          title: '按应用分流',
          action: '选择应用',
          onTap: enabled ? () => _selectApps(context) : null,
          note: enabled ? '应用规则优先于域名规则，其余应用跟随默认。' : '当前模式暂停自定义分流，切回默认后恢复。',
          rows: [
            if (rules._apps.isEmpty) const Note('所有应用跟随默认分流。'),
            for (final index in rules._apps)
              MobileRow(
                leading: AppBadge(index),
                title: appNames[index],
                value: rules._routeFor(index).label,
                valueColor: c.jade,
                minHeight: 63,
                enabled: enabled,
                onTap: () => _editApp(context, index),
              ),
          ],
        ),
        _RuleGroup(
          title: '自定义域名',
          action: '添加域名',
          onTap: enabled ? () => _editDomain(context) : null,
          note: '同时匹配该域名及其子域名。',
          rows: [
            for (final rule in rules._domains.rules)
              MobileRow(
                leading: Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: c.sub,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Center(child: Glyph('globe')),
                ),
                title: rule.target,
                value: rule.actionLabel,
                valueColor: c.jade,
                minHeight: 63,
                enabled: enabled,
                onTap: () => _editDomain(context, rule),
              ),
          ],
        ),
      ],
    );
  }

  void _selectApps(BuildContext context) {
    mobileSheet<void>(context, '选择应用', (context) {
      final c = MobileColors.of(context);
      return ListenableBuilder(
        listenable: rules,
        builder: (context, _) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Note('勾选需要单独设置规则的应用。其他应用跟随默认分流。'),
            const SizedBox(height: 14),
            for (var i = 0; i < appNames.length; i++) ...[
              if (i > 0) Divider(height: 1, color: c.line),
              _Option(
                title: appNames[i],
                leading: AppBadge(i),
                selected: rules._apps.contains(i),
                onTap: () => rules._toggleApp(i),
              ),
            ],
            SheetAction('完成', () => Navigator.pop(context)),
          ],
        ),
      );
    });
  }

  Future<void> _editApp(BuildContext context, int index) async {
    final route = await mobileSheet<_AppRoute>(context, appNames[index], (
      context,
    ) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final route in _AppRoute.values) ...[
            if (route.index > 0)
              Divider(height: 1, color: MobileColors.of(context).line),
            _Option(
              title: route.label,
              subtitle: route.note,
              selected: rules._routeFor(index) == route,
              onTap: () => Navigator.pop(context, route),
            ),
          ],
        ],
      );
    });
    if (route == null || !context.mounted) return;
    rules._setApp(index, route);
    notice(context, '已更新应用规则');
  }

  Future<void> _editDomain(BuildContext context, [PolicyRule? rule]) async {
    final result = await mobileSheet<String>(
      context,
      rule == null ? '添加域名' : '域名规则',
      (_) => _DomainEditor(rules: rules, rule: rule),
    );
    if (result != null && context.mounted) notice(context, result);
  }
}

class _RuleGroup extends StatelessWidget {
  const _RuleGroup({
    required this.title,
    required this.action,
    required this.onTap,
    required this.note,
    required this.rows,
  });

  final String title;
  final String action;
  final VoidCallback? onTap;
  final String note;
  final List<Widget> rows;

  @override
  Widget build(BuildContext context) {
    final c = MobileColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: Text(
                title,
                style: TextStyle(
                  color: c.ink,
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            TextButton.icon(
              onPressed: onTap,
              style: TextButton.styleFrom(
                padding: EdgeInsets.zero,
                foregroundColor: c.jade,
                disabledForegroundColor: c.soft,
                textStyle: const TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
              icon: const Icon(Icons.add, size: 17),
              label: Text(action),
            ),
          ],
        ),
        Note(note),
        const SizedBox(height: 7),
        for (var i = 0; i < rows.length; i++) ...[
          if (i > 0) Divider(color: c.line, height: 1),
          rows[i],
        ],
      ],
    );
  }
}

class _Option extends StatelessWidget {
  const _Option({
    this.leading,
    required this.title,
    this.subtitle,
    required this.selected,
    required this.onTap,
  });

  final Widget? leading;
  final String title;
  final String? subtitle;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      selected: selected,
      child: MobileRow(
        title: title,
        leading: leading,
        subtitle: subtitle,
        onTap: onTap,
        arrow: false,
        trailing: selected
            ? Icon(Icons.check, color: MobileColors.of(context).jade)
            : null,
      ),
    );
  }
}

class _DomainEditor extends StatefulWidget {
  const _DomainEditor({required this.rules, this.rule});
  final MobileRules rules;
  final PolicyRule? rule;

  @override
  State<_DomainEditor> createState() => _DomainEditorState();
}

class _DomainEditorState extends State<_DomainEditor> {
  late String _name = widget.rule?.target ?? '';
  late RuleAction _action = widget.rule?.action ?? RuleAction.server;
  String? _error;

  void _save() {
    final error = widget.rules._saveDomain(_name, _action, widget.rule?.id);
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    Navigator.pop(context, '已保存域名规则');
  }

  @override
  Widget build(BuildContext context) {
    final c = MobileColors.of(context);
    final rule = widget.rule;
    const actions = [RuleAction.server, RuleAction.direct];
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Note('域名'),
        const SizedBox(height: 6),
        TextFormField(
          initialValue: _name,
          maxLength: 120,
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.done,
          autocorrect: false,
          enableSuggestions: false,
          style: TextStyle(color: c.ink, fontSize: 16),
          decoration: InputDecoration(
            hintText: 'example.com',
            counterText: '',
            errorText: _error,
            errorMaxLines: 2,
            contentPadding: const EdgeInsets.all(13),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide(color: c.line),
            ),
          ),
          onChanged: (value) {
            _name = value;
            if (_error != null) setState(() => _error = null);
          },
          onFieldSubmitted: (_) => _save(),
        ),
        const SizedBox(height: 14),
        Segments(
          labels: [for (final action in actions) action.label],
          selected: actions.indexOf(_action),
          onChanged: (index) => setState(() => _action = actions[index]),
        ),
        SheetAction('保存规则', _save),
        if (rule != null)
          SheetAction(
            '删除规则',
            () {
              widget.rules._deleteDomain(rule.id);
              Navigator.pop(context, '已删除域名规则');
            },
            secondary: true,
            danger: true,
          ),
      ],
    );
  }
}
