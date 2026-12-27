import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/appearance.dart';
import '../../application/network_checks.dart';
import '../../application/session_controller.dart';
import '../../infrastructure/storage/event_log.dart';
import '../../widgets/controls.dart';

Future<void> showNetworkChecks(BuildContext context, {required bool full}) =>
    showDialog<void>(context: context, builder: (_) => _CheckDialog(full));

Future<void> showEventLog(BuildContext context, WidgetRef ref) async {
  final log = ref.read(eventLogProvider);
  final content = await log.recent();
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('运行日志'),
      content: SizedBox(
        width: 560,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Detail('最近 100 条，时间为 UTC。仅记录状态与错误分类，不记录 IP、域名或密钥。'),
              if (log.file != null) ...[
                const SizedBox(height: 8),
                SelectableText(
                  log.file!.path,
                  style: const TextStyle(fontSize: 12),
                ),
              ],
              const Divider(height: 24),
              SelectableText(
                content,
                style: const TextStyle(fontFamily: 'Consolas', fontSize: 12),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
        FilledButton(
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: content));
            if (context.mounted) Navigator.pop(context);
          },
          child: const Text('复制日志'),
        ),
      ],
    ),
  );
}

class _CheckDialog extends ConsumerStatefulWidget {
  const _CheckDialog(this.full);
  final bool full;
  @override
  ConsumerState<_CheckDialog> createState() => _CheckDialogState();
}

class _CheckDialogState extends ConsumerState<_CheckDialog> {
  late Future<List<CheckResult>> _future;
  late String _route;

  @override
  void initState() {
    super.initState();
    _start();
  }

  void _start() {
    final session = ref.read(sessionProvider);
    _route = session.running
        ? '当前${session.mode.label}模式 · 显示访问 Cloudflare 时的出口，其他网站可能不同。'
        : '未连接 · 外网 IP 通过本机直连 Cloudflare 查询。';
    _future = ref.read(networkChecksProvider).run(full: widget.full);
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<List<CheckResult>>(
    future: _future,
    builder: (context, snapshot) {
      final busy = snapshot.connectionState != ConnectionState.done;
      final results = busy ? null : snapshot.data;
      final colors = Palette.of(context);
      return AlertDialog(
        title: Text(widget.full ? '网络诊断' : '外网 IP 检测'),
        content: SizedBox(
          width: 410,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Detail(_route),
                const SizedBox(height: 12),
                if (busy) ...[
                  const LinearProgressIndicator(),
                  const SizedBox(height: 12),
                  Detail(widget.full ? '正在检查本机、DNS 和网络出口…' : '正在查询外网 IP…'),
                ] else if (results == null)
                  const Text('检测未完成，请稍后重试。')
                else
                  for (final item in results)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 7),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                            item.failed
                                ? Icons.error_outline
                                : item.outcome == Outcome.passed
                                ? Icons.check_circle_outline
                                : Icons.info_outline,
                            size: 19,
                            color: item.failed
                                ? Theme.of(context).colorScheme.error
                                : item.outcome == Outcome.passed
                                ? colors.accent
                                : colors.muted,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  item.label,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w600,
                                    fontSize: 14,
                                  ),
                                ),
                                const SizedBox(height: 3),
                                if (item.address != null)
                                  SelectableText(
                                    item.detail,
                                    style: TextStyle(
                                      color: colors.accent,
                                      fontSize: 16,
                                    ),
                                  )
                                else
                                  Detail(item.detail),
                              ],
                            ),
                          ),
                          if (item.address != null)
                            IconButton(
                              tooltip: '复制外网 IP',
                              icon: const Icon(Icons.copy, size: 18),
                              onPressed: () => Clipboard.setData(
                                ClipboardData(text: item.address!.address),
                              ),
                            ),
                        ],
                      ),
                    ),
              ],
            ),
          ),
        ),
        actions: [
          if (widget.full)
            TextButton(
              onPressed: () => showEventLog(context, ref),
              child: const Text('查看日志'),
            ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
          FilledButton(
            onPressed: busy ? null : () => setState(_start),
            child: const Text('重新检测'),
          ),
        ],
      );
    },
  );
}
