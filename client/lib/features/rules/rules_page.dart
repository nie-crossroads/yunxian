import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../application/session_controller.dart';
import '../../domain/session.dart';
import '../../widgets/controls.dart';
import '../../widgets/mode_selector.dart';

class RulesPage extends ConsumerStatefulWidget {
  const RulesPage({super.key, required this.demo});
  final bool demo;

  @override
  ConsumerState<RulesPage> createState() => _RulesPageState();
}

class _RulesPageState extends ConsumerState<RulesPage> {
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
          !widget.demo
              ? '尚未添加应用规则。'
              : !editable
              ? '当前模式暂停应用规则，切回默认后恢复。'
              : !state.tun && state.proxy
              ? '系统代理只对已接管且来源可识别的请求应用规则。'
              : '应用规则优先于网站分流。选择“跟随默认”可恢复按网站分流。',
        ),
        if (widget.demo)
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
