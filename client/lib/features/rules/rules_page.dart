import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/appearance.dart';
import '../../application/rules_controller.dart';
import '../../application/session_controller.dart';
import '../../domain/rules.dart';
import '../../domain/session.dart';
import '../../infrastructure/platform/installed_apps.dart';
import '../../widgets/controls.dart';
import '../../widgets/mode_selector.dart';

class RulesPage extends ConsumerStatefulWidget {
  const RulesPage({super.key, required this.demo});
  final bool demo;

  @override
  ConsumerState<RulesPage> createState() => _RulesPageState();
}

class _RulesPageState extends ConsumerState<RulesPage> {
  @override
  Widget build(BuildContext context) {
    return widget.demo ? _DemoRules() : _RealRules();
  }
}

class _DemoRules extends ConsumerStatefulWidget {
  @override
  ConsumerState<_DemoRules> createState() => _DemoRulesState();
}

class _DemoRulesState extends ConsumerState<_DemoRules> {
  final _rules = {'Microsoft Edge': 'default', 'OneDrive': 'default'};

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(sessionProvider);
    final direct = state.mode == RouteMode.direct;
    final editable = state.mode == RouteMode.rule;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          '分流规则',
          style: TextStyle(fontSize: 25, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 10),
        ControlRow(
          label: '分流模式',
          stackBelow: 640,
          description: state.mode.description,
          control: const ModeSelector(),
        ),
        ControlRow(
          label: '局域网直连',
          description: direct ? '直连模式下始终开启' : '在本地访问打印机和家用存储设备',
          control: LabeledSwitch(
            '局域网直连',
            state.effectiveLan,
            direct
                ? null
                : (value) =>
                      ref.read(sessionProvider.notifier).select(lan: value),
          ),
        ),
        const SizedBox(height: 21),
        const Text(
          '按应用分流',
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 8),
        Detail(
          !editable
              ? '当前模式暂停应用规则，切回默认后恢复。'
              : !state.tun && state.proxy
              ? '系统代理只对已接管且来源可识别的请求应用规则。'
              : '应用规则优先于网站分流。选择“跟随默认”可恢复按网站分流。',
        ),
        for (final entry in _rules.entries)
          ControlRow(
            label: entry.key,
            divider: entry.key != _rules.keys.last,
            control: Picker<String>(
              label: '${entry.key} 出口',
              options: const {
                'default': '跟随默认',
                'server': '个人服务器',
                'direct': '直接连接',
              },
              value: entry.value,
              onChanged: editable
                  ? (value) => setState(() => _rules[entry.key] = value)
                  : null,
            ),
          ),
      ],
    );
  }
}

class _RealRules extends ConsumerWidget {
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(sessionProvider);
    final rules = ref.watch(rulesProvider);
    final controller = ref.read(rulesProvider.notifier);
    final colors = Palette.of(context);
    final direct = state.mode == RouteMode.direct;
    final paused = state.mode != RouteMode.rule;
    final conflicts = rules.conflicts.where((c) => !c.blocking).toList();
    final appRules = rules.rules
        .where((r) => r.kind == RuleKind.application)
        .toList();
    final domainRules = rules.rules
        .where((r) => r.kind == RuleKind.domain)
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 14,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          alignment: WrapAlignment.spaceBetween,
          children: [
            const Text(
              '分流规则',
              style: TextStyle(fontSize: 25, fontWeight: FontWeight.w700),
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Detail(rules.versionLabel),
                const SizedBox(width: 10),
                OutlinedButton.icon(
                  onPressed: () =>
                      _openEditor(context, ref, RuleKind.application),
                  icon: const Icon(Icons.add, size: 16),
                  label: const Text('添加应用规则'),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: () => _openEditor(context, ref, RuleKind.domain),
                  icon: const Icon(Icons.add, size: 16),
                  label: const Text('添加域名规则'),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 6),
        const Detail('规则修改后立即生效；连接中修改会自动重新确认入口与出口。'),
        const SizedBox(height: 8),
        ControlRow(
          label: '分流模式',
          stackBelow: 640,
          description: state.mode.description,
          control: const ModeSelector(),
        ),
        ControlRow(
          label: '局域网直连',
          description: direct ? '直连模式下始终开启' : '在本地访问打印机和家用存储设备',
          control: LabeledSwitch(
            '局域网直连',
            state.effectiveLan,
            direct
                ? null
                : (value) =>
                      ref.read(sessionProvider.notifier).select(lan: value),
          ),
        ),
        if (rules.loadError != null) ...[
          const SizedBox(height: 12),
          _Notice(
            message: rules.loadError!,
            error: true,
            action: TextButton(
              onPressed: () => controller.resetAll(),
              child: const Text('重置规则文件'),
            ),
          ),
        ],
        if (rules.notice != null) ...[
          const SizedBox(height: 12),
          _Notice(message: rules.notice!, error: rules.noticeIsError),
        ],
        if (paused) ...[
          const SizedBox(height: 12),
          const _Notice(message: '当前为全局或直连模式，应用与自定义域名规则已暂停并保留；切回默认后恢复。'),
        ],
        if (!rules.loaded) ...[
          const SizedBox(height: 12),
          const Detail('正在读取规则…'),
        ],
        if (conflicts.isNotEmpty) ...[
          const SizedBox(height: 12),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: colors.control,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: colors.line),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '冲突与优先级提示',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 6),
                for (final conflict in conflicts.take(6))
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Detail('· ${conflict.message}'),
                  ),
                if (conflicts.length > 6)
                  Detail('另有 ${conflicts.length - 6} 条提示，可在规则列表中查看命中顺序。'),
              ],
            ),
          ),
        ],
        const SizedBox(height: 20),
        _SectionHeader(
          title: '按应用分流',
          subtitle: rules.rules.isEmpty
              ? '尚未添加应用规则。可从本机已安装或正在运行的程序中选择。'
              : paused
              ? '默认模式下指定应用出口优先于网站分流；当前模式暂停。'
              : !state.tun && state.proxy
              ? '系统代理只对已接管且来源可识别的请求有效；应用规则优先于网站分流。'
              : '应用规则优先于网站分流；“跟随默认”继续按网站分流。',
        ),
        if (appRules.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: Detail('暂无应用规则'),
          )
        else
          for (final (index, rule) in appRules.indexed)
            _RuleRow(
              rule: rule,
              divider: index != appRules.length - 1,
              conflicts: conflicts
                  .where((c) => c.ruleId == rule.id || c.otherRuleId == rule.id)
                  .map((c) => c.message)
                  .toList(),
              onEdit: () => _openEditor(
                context,
                ref,
                RuleKind.application,
                existing: rule,
              ),
              onToggle: (value) => controller.setEnabled(rule.id, value),
              onDelete: () => _confirmDelete(context, ref, rule),
            ),
        const SizedBox(height: 24),
        const _SectionHeader(
          title: '自定义域名',
          subtitle: '为特定域名指定出口；优先于国内/境外分类，冲突时按列表顺序由靠前的规则生效。',
        ),
        if (domainRules.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: Detail('暂无域名规则'),
          )
        else
          for (final (index, rule) in domainRules.indexed)
            _RuleRow(
              rule: rule,
              divider: index != domainRules.length - 1,
              conflicts: conflicts
                  .where((c) => c.ruleId == rule.id || c.otherRuleId == rule.id)
                  .map((c) => c.message)
                  .toList(),
              onEdit: () =>
                  _openEditor(context, ref, RuleKind.domain, existing: rule),
              onToggle: (value) => controller.setEnabled(rule.id, value),
              onDelete: () => _confirmDelete(context, ref, rule),
            ),
        const SizedBox(height: 22),
        const _SectionHeader(title: '匹配顺序与说明', subtitle: null),
        const SizedBox(height: 6),
        for (final note in ruleOrderNotes())
          Padding(
            padding: const EdgeInsets.only(bottom: 5),
            child: Detail('· $note'),
          ),
      ],
    );
  }

  Future<void> _openEditor(
    BuildContext context,
    WidgetRef ref,
    RuleKind kind, {
    PolicyRule? existing,
  }) async {
    await showDialog<void>(
      context: context,
      builder: (_) => _RuleEditorDialog(kind: kind, existing: existing),
    );
  }

  Future<void> _confirmDelete(
    BuildContext context,
    WidgetRef ref,
    PolicyRule rule,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除规则'),
        content: Text('删除 ${rule.targetLabel} 的${rule.kindLabel}规则？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: Colors.red.shade600),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await ref.read(rulesProvider.notifier).remove(rule.id);
    }
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title, required this.subtitle});
  final String title;
  final String? subtitle;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        title,
        style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
      ),
      if (subtitle != null) ...[const SizedBox(height: 5), Detail(subtitle!)],
    ],
  );
}

class _Notice extends StatelessWidget {
  const _Notice({required this.message, this.error = false, this.action});
  final String message;
  final bool error;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final colors = Palette.of(context);
    final color = error ? Colors.red.shade600 : colors.accent;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: .08),
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: color.withValues(alpha: .35)),
      ),
      child: Row(
        children: [
          Icon(
            error ? Icons.error_outline : Icons.info_outline,
            size: 17,
            color: color,
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              message,
              style: TextStyle(color: color, fontSize: 13, height: 1.35),
            ),
          ),
          if (action != null) action!,
        ],
      ),
    );
  }
}

class _RuleRow extends StatelessWidget {
  const _RuleRow({
    required this.rule,
    required this.divider,
    required this.conflicts,
    required this.onEdit,
    required this.onToggle,
    required this.onDelete,
  });

  final PolicyRule rule;
  final bool divider;
  final List<String> conflicts;
  final VoidCallback onEdit;
  final ValueChanged<bool> onToggle;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final actions = rule.kind == RuleKind.application
        ? const {
            RuleAction.followDefault: '跟随默认',
            RuleAction.server: '个人服务器',
            RuleAction.direct: '直接连接',
          }
        : const {RuleAction.server: '个人服务器', RuleAction.direct: '直接连接'};
    final description = [
      rule.kind == RuleKind.application ? '应用' : '域名 · ${rule.match.label}',
      if (!rule.enabled) '已停用',
      if (conflicts.isNotEmpty) '存在 ${conflicts.length} 条优先级提示',
    ].join(' · ');
    return ControlRow(
      label: rule.targetLabel,
      description: description,
      divider: divider,
      stackBelow: 600,
      control: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Picker<RuleAction>(
            label: '${rule.targetLabel} 出口',
            options: actions,
            value: rule.action,
            onChanged: (value) => _editAction(context, value),
          ),
          const SizedBox(width: 10),
          LabeledSwitch('${rule.targetLabel} 启用', rule.enabled, onToggle),
          IconButton(
            tooltip: '编辑 ${rule.targetLabel}',
            onPressed: onEdit,
            icon: const Icon(Icons.edit_outlined, size: 18),
          ),
          IconButton(
            tooltip: '删除 ${rule.targetLabel}',
            onPressed: onDelete,
            icon: Icon(
              Icons.delete_outline,
              size: 18,
              color: Colors.red.shade600,
            ),
          ),
        ],
      ),
    );
  }

  void _editAction(BuildContext context, RuleAction value) {
    if (value == rule.action) return;
    final container = ProviderScope.containerOf(context, listen: false);
    container
        .read(rulesProvider.notifier)
        .saveRule(
          id: rule.id,
          kind: rule.kind,
          target: rule.target,
          action: value,
          match: rule.match,
          enabled: rule.enabled,
        );
  }
}

class _RuleEditorDialog extends ConsumerStatefulWidget {
  const _RuleEditorDialog({required this.kind, this.existing});
  final RuleKind kind;
  final PolicyRule? existing;

  @override
  ConsumerState<_RuleEditorDialog> createState() => _RuleEditorDialogState();
}

class _RuleEditorDialogState extends ConsumerState<_RuleEditorDialog> {
  late final TextEditingController _target;
  late RuleAction _action;
  late DomainMatch _match;
  late bool _enabled;
  String? _error;
  bool _saving = false;
  bool _scanning = false;
  List<String> _suggestions = const [];

  @override
  void initState() {
    super.initState();
    final existing = widget.existing;
    _target = TextEditingController(text: existing?.target ?? '');
    _action =
        existing?.action ??
        (widget.kind == RuleKind.application
            ? RuleAction.server
            : RuleAction.direct);
    _match = existing?.match ?? DomainMatch.suffix;
    _enabled = existing?.enabled ?? true;
  }

  @override
  void dispose() {
    _target.dispose();
    super.dispose();
  }

  Future<void> _scanApps() async {
    setState(() => _scanning = true);
    try {
      final apps = await const InstalledApps().list();
      if (!mounted) return;
      setState(() {
        _suggestions = apps;
        _scanning = false;
        if (apps.isEmpty) _error = '未在本机找到可选应用，可直接输入进程名，如 chrome.exe。';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _scanning = false;
        _error = '读取本机应用失败，可直接输入进程名，如 chrome.exe。';
      });
    }
  }

  Future<void> _submit() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    final error = await ref
        .read(rulesProvider.notifier)
        .saveRule(
          id: widget.existing?.id,
          kind: widget.kind,
          target: _target.text,
          action: _action,
          match: _match,
          enabled: _enabled,
        );
    if (!mounted) return;
    if (error != null) {
      setState(() {
        _saving = false;
        _error = error;
      });
      return;
    }
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final isApp = widget.kind == RuleKind.application;
    final title = widget.existing == null
        ? (isApp ? '添加应用规则' : '添加域名规则')
        : (isApp ? '编辑应用规则' : '编辑域名规则');
    return AlertDialog(
      title: Text(title),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                key: const ValueKey('rule-target-field'),
                controller: _target,
                autofocus: !isApp || widget.existing != null,
                decoration: InputDecoration(
                  labelText: isApp ? '应用进程名或路径' : '域名',
                  hintText: isApp ? '例如 chrome.exe' : '例如 example.com',
                  helperText: isApp
                      ? '可填写完整路径，保存时只保留程序名。'
                      : '支持 example.com 或 *.example.com。',
                ),
                onChanged: (_) {
                  if (_error != null) setState(() => _error = null);
                },
              ),
              if (isApp) ...[
                const SizedBox(height: 10),
                Align(
                  alignment: Alignment.centerLeft,
                  child: OutlinedButton.icon(
                    onPressed: _scanning ? null : _scanApps,
                    icon: const Icon(Icons.search, size: 16),
                    label: Text(_scanning ? '正在读取本机应用…' : '读取本机应用'),
                  ),
                ),
                if (_suggestions.isNotEmpty)
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 132),
                    child: SingleChildScrollView(
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final name in _suggestions.take(40))
                            ActionChip(
                              label: Text(
                                name,
                                style: const TextStyle(fontSize: 12),
                              ),
                              onPressed: () => setState(() {
                                _target.text = name;
                                _error = null;
                              }),
                            ),
                        ],
                      ),
                    ),
                  ),
              ],
              const SizedBox(height: 14),
              if (!isApp) ...[
                const Text('匹配方式', style: TextStyle(fontSize: 13)),
                const SizedBox(height: 6),
                Segments<DomainMatch>(
                  values: DomainMatch.values,
                  active: _match,
                  label: (value) => value.label,
                  segmentWidth: 110,
                  onChanged: (value) => setState(() => _match = value),
                ),
                const SizedBox(height: 14),
              ],
              const Text('出口', style: TextStyle(fontSize: 13)),
              const SizedBox(height: 6),
              Segments<RuleAction>(
                values: isApp
                    ? RuleAction.values
                    : const [RuleAction.server, RuleAction.direct],
                active: _action,
                label: (value) => value.label,
                segmentWidth: isApp ? 100 : 120,
                onChanged: (value) => setState(() => _action = value),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  LabeledSwitch(
                    '启用规则',
                    _enabled,
                    (value) => setState(() => _enabled = value),
                    showLabel: true,
                  ),
                ],
              ),
              if (_error != null) ...[
                const SizedBox(height: 10),
                Text(
                  _error!,
                  style: TextStyle(color: Colors.red.shade600, fontSize: 13),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _saving ? null : _submit,
          child: Text(_saving ? '保存中…' : '保存'),
        ),
      ],
    );
  }
}
