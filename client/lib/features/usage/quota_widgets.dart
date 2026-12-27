import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/appearance.dart';
import '../../application/extra_preferences.dart';
import '../../application/monthly_quota.dart';
import '../../application/usage_controller.dart';
import '../../widgets/controls.dart';

class QuotaSetting extends ConsumerWidget {
  const QuotaSetting({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final limit = ref.watch(extrasProvider).quotaGB;
    final enabled = ref.watch(
      usageProvider.select((state) => state.retentionDays > 0),
    );
    return ControlRow(
      label: '流量额度提醒',
      description: !enabled
          ? '当前不保留历史，月度提醒已暂停'
          : limit == 0
          ? '按本机每月上传和下载总量提醒'
          : '每月 $limit GB，达到 80% 和 100% 时提醒',
      control: TextButton(
        onPressed: enabled || limit > 0
            ? () => showDialog<void>(
                context: context,
                builder: (_) => _QuotaDialog(limit),
              )
            : null,
        child: Text(limit == 0 ? '设置额度' : '调整额度'),
      ),
    );
  }
}

class _QuotaDialog extends ConsumerStatefulWidget {
  const _QuotaDialog(this.initial);
  final int initial;

  @override
  ConsumerState<_QuotaDialog> createState() => _QuotaDialogState();
}

class _QuotaDialogState extends ConsumerState<_QuotaDialog> {
  late final input = TextEditingController(
    text: widget.initial == 0 ? '' : '${widget.initial}',
  );
  String? error;
  bool busy = false;

  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  Future<void> save({bool disable = false}) async {
    if (busy) return;
    final value = disable ? 0 : int.tryParse(input.text.trim(), radix: 10);
    if (value == null || value > maxQuotaGB || (!disable && value < 1)) {
      setState(() => error = '请输入 1 至 $maxQuotaGB 的整数');
      return;
    }
    setState(() => busy = true);
    final saved = await ref.read(extrasProvider.notifier).setQuota(value);
    if (!mounted) return;
    if (saved) {
      Navigator.pop(context);
    } else {
      setState(() {
        busy = false;
        error = '无法保存额度，请检查本机设置权限';
      });
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('每月流量额度'),
    content: SizedBox(
      width: 380,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Detail('每月 1 日重新计算，达到 80% 和 100% 时在应用内提醒，连接保持不变。'),
            const SizedBox(height: 16),
            TextField(
              controller: input,
              autofocus: true,
              enabled: !busy,
              keyboardType: TextInputType.number,
              onSubmitted: (_) => save(),
              decoration: InputDecoration(
                labelText: '每月额度',
                suffixText: 'GB',
                errorText: error,
              ),
            ),
            const SizedBox(height: 12),
            const Detail(
              '按本机已统计的收发总量计算，含直连。1 GB 为 10 亿字节。清除历史会重置用量，云端账单以服务商为准。',
            ),
          ],
        ),
      ),
    ),
    actions: [
      if (widget.initial != 0)
        TextButton(
          onPressed: busy ? null : () => save(disable: true),
          child: const Text('关闭提醒'),
        ),
      TextButton(
        onPressed: busy ? null : () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: busy ? null : () => save(),
        child: const Text('保存'),
      ),
    ],
  );
}

class QuotaProgress extends ConsumerWidget {
  const QuotaProgress({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final quota = ref.watch(monthlyQuotaProvider);
    if (quota == null) return const SizedBox.shrink();
    final percent = (quota.used * 100 ~/ quota.limit);
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            children: [
              const Text('本月额度'),
              Text('${quota.progress}  ·  $percent%'),
            ],
          ),
          const SizedBox(height: 8),
          LinearProgressIndicator(
            value: (quota.used / quota.limit).clamp(0.0, 1.0),
            color: quota.threshold == 100
                ? Theme.of(context).colorScheme.error
                : Palette.of(context).accent,
          ),
        ],
      ),
    );
  }
}

class QuotaBanner extends StatefulWidget {
  const QuotaBanner({
    super.key,
    required this.threshold,
    required this.onDetails,
  });
  final int threshold;
  final VoidCallback onDetails;
  @override
  State<QuotaBanner> createState() => _QuotaBannerState();
}

class _QuotaBannerState extends State<QuotaBanner> {
  bool dismissed = false;
  @override
  Widget build(BuildContext context) {
    if (dismissed) return const SizedBox.shrink();
    final colors = Palette.of(context);
    return Material(
      color: colors.control,
      child: Row(
        children: [
          const SizedBox(width: 16),
          Expanded(
            child: Semantics(
              liveRegion: true,
              child: Text(
                '本月流量已达额度的 ${widget.threshold}%',
                style: TextStyle(
                  fontSize: 13,
                  color: widget.threshold == 100
                      ? Theme.of(context).colorScheme.error
                      : colors.accent,
                ),
              ),
            ),
          ),
          TextButton(onPressed: widget.onDetails, child: const Text('查看流量')),
          IconButton(
            tooltip: '知道了',
            icon: const Icon(Icons.close, size: 18),
            onPressed: () => setState(() => dismissed = true),
          ),
        ],
      ),
    );
  }
}
