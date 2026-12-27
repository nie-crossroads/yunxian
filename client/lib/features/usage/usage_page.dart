import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/appearance.dart';
import '../../application/extra_preferences.dart';
import '../../application/session_controller.dart';
import '../../application/usage_controller.dart';
import '../../domain/usage.dart';
import '../../widgets/controls.dart';
import 'quota_widgets.dart';

class UsagePage extends StatelessWidget {
  const UsagePage({super.key, required this.demo});
  final bool demo;

  @override
  Widget build(BuildContext context) =>
      demo ? const _DemoUsagePage() : const _RealUsagePage();
}

// ---------------------------------------------------------------------------
// Offline demo keeps the fixed sample chart used by the prototype tests.
// ---------------------------------------------------------------------------

class _DemoUsagePage extends StatefulWidget {
  const _DemoUsagePage();

  @override
  State<_DemoUsagePage> createState() => _DemoUsagePageState();
}

class _DemoUsagePageState extends State<_DemoUsagePage> {
  final _history = List.generate(
    30,
    (i) => (down: (4.0 + (i * 37 % 110) / 10), up: (.4 + (i * 19 % 24) / 10)),
  );
  int _days = 7;
  int? _selected;

  @override
  Widget build(BuildContext context) {
    final colors = Palette.of(context);
    final history = _history.sublist(_history.length - _days);
    final largest = history.map((day) => day.down + day.up).reduce(math.max);
    final down = history.fold(0.0, (total, day) => total + day.down);
    final up = history.fold(0.0, (total, day) => total + day.up);
    final selected = _selected;
    final today = DateTime.now();
    final date = selected == null
        ? null
        : DateTime(today.year, today.month, today.day - (_days - 1 - selected));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 24,
          runSpacing: 10,
          crossAxisAlignment: WrapCrossAlignment.center,
          alignment: WrapAlignment.spaceBetween,
          children: [
            const Text(
              '流量统计',
              style: TextStyle(fontSize: 25, fontWeight: FontWeight.w700),
            ),
            Segments(
              values: const [7, 30],
              active: _days,
              label: (days) => '近 $days 天',
              onChanged: (days) => setState(() {
                _days = days;
                _selected = null;
              }),
            ),
          ],
        ),
        const SizedBox(height: 10),
        const Detail('按本机收发数据估算，云端计费以 Oracle 控制台为准。'),
        const SizedBox(height: 23),
        Wrap(
          spacing: 72,
          runSpacing: 14,
          children: [
            _Total('累计下载', down, colors.accent),
            _Total('累计上传', up, colors.upload),
          ],
        ),
        const SizedBox(height: 22),
        SizedBox(
          height: 194,
          child: Stack(
            children: [
              Positioned.fill(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    for (var i = 0; i < 5; i++)
                      Divider(height: 1, color: colors.line),
                  ],
                ),
              ),
              LayoutBuilder(
                builder: (context, constraints) {
                  final slot = math.max(24.0, constraints.maxWidth / _days);
                  return SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (var i = 0; i < history.length; i++)
                          SizedBox(
                            width: slot,
                            height: 194,
                            child: TextButton(
                              key: ValueKey('usage-day-${_days - 1 - i}'),
                              style: TextButton.styleFrom(
                                minimumSize: Size.zero,
                                padding: EdgeInsets.zero,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                shape: const RoundedRectangleBorder(
                                  borderRadius: BorderRadius.vertical(
                                    top: Radius.circular(8),
                                  ),
                                ),
                                backgroundColor: i == selected
                                    ? colors.control
                                    : null,
                              ),
                              onPressed: () => setState(() => _selected = i),
                              child: Semantics(
                                label: i == _days - 1
                                    ? '今天'
                                    : '${_days - 1 - i} 天前',
                                selected: i == selected,
                                child: Align(
                                  alignment: Alignment.bottomCenter,
                                  child: ClipRRect(
                                    borderRadius: const BorderRadius.vertical(
                                      top: Radius.circular(4),
                                    ),
                                    child: SizedBox(
                                      width: math.min(48, slot * .59),
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          ColoredBox(
                                            color: colors.upload,
                                            child: SizedBox(
                                              height:
                                                  182 * history[i].up / largest,
                                              width: double.infinity,
                                            ),
                                          ),
                                          ColoredBox(
                                            color: colors.accent,
                                            child: SizedBox(
                                              height:
                                                  182 *
                                                  history[i].down /
                                                  largest,
                                              width: double.infinity,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  );
                },
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [Detail('${_days - 1} 天前'), const Detail('今天')],
        ),
        const SizedBox(height: 12),
        Semantics(
          liveRegion: true,
          child: Detail(
            selected == null || date == null
                ? '选择柱形可查看当天收发明细。'
                : '${date.month} 月 ${date.day} 日 · 下载 ${history[selected].down.toStringAsFixed(2)} GB · 上传 ${history[selected].up.toStringAsFixed(2)} GB',
          ),
        ),
      ],
    );
  }
}

class _Total extends StatelessWidget {
  const _Total(this.label, this.value, this.color);
  final String label;
  final double value;
  final Color color;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 9,
            height: 9,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(3),
            ),
          ),
          const SizedBox(width: 7),
          Detail(label, size: 14),
        ],
      ),
      const SizedBox(height: 4),
      Text(
        '${value.toStringAsFixed(2)} GB',
        style: const TextStyle(
          fontSize: 27,
          fontWeight: FontWeight.w600,
          height: 1.2,
        ),
      ),
    ],
  );
}

// ---------------------------------------------------------------------------
// Real client: persisted daily aggregates, app ranking and live connections.
// ---------------------------------------------------------------------------

class _RealUsagePage extends ConsumerStatefulWidget {
  const _RealUsagePage();

  @override
  ConsumerState<_RealUsagePage> createState() => _RealUsagePageState();
}

class _RealUsagePageState extends ConsumerState<_RealUsagePage> {
  int _days = 7;
  String? _selectedDate;

  @override
  Widget build(BuildContext context) {
    final colors = Palette.of(context);
    final usage = ref.watch(usageProvider);
    final session = ref.watch(sessionProvider);
    final controller = ref.read(usageProvider.notifier);
    final ledger = usage.ledger;
    final series = ledger.series(_days);
    final selectedIndex = _selectedDate == null
        ? null
        : series.indexWhere((day) => day.date == _selectedDate);
    final selectedDay = selectedIndex == null || selectedIndex < 0
        ? null
        : series[selectedIndex];
    final period = ledger.totalForRange(series.map((d) => d.date).toList());
    final hasHistory = ledger.days.isNotEmpty && usage.retentionDays > 0;
    final largest = series
        .map((day) => day.rxBytes + day.txBytes)
        .fold<int>(0, math.max);
    final today = usage.retentionDays > 0
        ? ledger.dayTotals(ledger.todayKey())
        : const UsageTotals();
    final week = ledger.weekTotals();
    final month = ledger.monthTotals();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 24,
          runSpacing: 10,
          crossAxisAlignment: WrapCrossAlignment.center,
          alignment: WrapAlignment.spaceBetween,
          children: [
            const Text(
              '流量统计',
              style: TextStyle(fontSize: 25, fontWeight: FontWeight.w700),
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Segments(
                  values: const [7, 30],
                  active: _days,
                  label: (days) => '近 $days 天',
                  onChanged: (days) => setState(() {
                    _days = days;
                    _selectedDate = null;
                  }),
                ),
                const SizedBox(width: 10),
                OutlinedButton.icon(
                  onPressed: hasHistory
                      ? () => _confirmClear(context, controller)
                      : null,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.red.shade600,
                  ),
                  icon: const Icon(Icons.delete_outline, size: 16),
                  label: const Text('清除历史'),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 10),
        const Detail('统计本机已接管的流量（包含其中的直连流量）；云端计费以服务商控制台为准。'),
        const QuotaProgress(),
        if (usage.error != null) ...[
          const SizedBox(height: 8),
          Text(
            usage.error!,
            style: TextStyle(color: Colors.red.shade600, fontSize: 13),
          ),
        ],
        if (usage.notice != null) ...[
          const SizedBox(height: 8),
          Text(
            usage.notice!,
            style: TextStyle(color: colors.accent, fontSize: 13),
          ),
        ],
        const SizedBox(height: 18),
        if (!usage.loaded)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 24),
            child: Center(child: Detail('正在读取本机统计…')),
          )
        else if (ref.watch(preferencesUnavailableProvider)) ...[
          const _UsageNotice('偏好读取失败，已保留本机历史并暂停统计读写。请在设置页查看修复方法。'),
          const SizedBox(height: 18),
        ] else if (usage.retentionDays <= 0) ...[
          const _UsageNotice('当前保留期设置为“不保留”，历史不会写入磁盘；实时流量和活动连接仍然可用。'),
          const SizedBox(height: 18),
          _summaryRow(today, week, month, colors),
        ] else if (!hasHistory && usage.connections.isEmpty) ...[
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 30),
            child: Center(child: Detail('暂无统计。接入运行后可查看本机流量。')),
          ),
        ] else ...[
          if (!hasHistory)
            const Padding(
              padding: EdgeInsets.only(bottom: 12),
              child: Detail('暂无已保存的历史统计。接入运行并产生流量后将按日累计。'),
            )
          else ...[
            Wrap(
              spacing: 42,
              runSpacing: 12,
              children: [
                _BytesStat('近 $_days 天下载', period.rxBytes, colors.accent),
                _BytesStat('近 $_days 天上传', period.txBytes, colors.upload),
              ],
            ),
            const SizedBox(height: 18),
            _summaryRow(today, week, month, colors),
            const SizedBox(height: 18),
            SizedBox(
              height: 180,
              child: Stack(
                children: [
                  Positioned.fill(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        for (var i = 0; i < 5; i++)
                          Divider(height: 1, color: colors.line),
                      ],
                    ),
                  ),
                  LayoutBuilder(
                    builder: (context, constraints) {
                      final slot = math.max(24.0, constraints.maxWidth / _days);
                      final scale = largest <= 0 ? 1 : largest;
                      return SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            for (var i = 0; i < series.length; i++)
                              SizedBox(
                                width: slot,
                                height: 180,
                                child: TextButton(
                                  key: ValueKey('usage-day-${_days - 1 - i}'),
                                  style: TextButton.styleFrom(
                                    minimumSize: Size.zero,
                                    padding: EdgeInsets.zero,
                                    tapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                    shape: const RoundedRectangleBorder(
                                      borderRadius: BorderRadius.vertical(
                                        top: Radius.circular(8),
                                      ),
                                    ),
                                    backgroundColor: i == selectedIndex
                                        ? colors.control
                                        : null,
                                  ),
                                  onPressed: () => setState(() {
                                    _selectedDate = series[i].date;
                                  }),
                                  child: Semantics(
                                    label: i == series.length - 1
                                        ? '今天'
                                        : '${series.length - 1 - i} 天前',
                                    selected: i == selectedIndex,
                                    child: Align(
                                      alignment: Alignment.bottomCenter,
                                      child: ClipRRect(
                                        borderRadius:
                                            const BorderRadius.vertical(
                                              top: Radius.circular(4),
                                            ),
                                        child: SizedBox(
                                          width: math.min(48, slot * .59),
                                          child: Column(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              ColoredBox(
                                                color: colors.upload,
                                                child: SizedBox(
                                                  height:
                                                      168 *
                                                      series[i].txBytes /
                                                      scale,
                                                  width: double.infinity,
                                                ),
                                              ),
                                              ColoredBox(
                                                color: colors.accent,
                                                child: SizedBox(
                                                  height:
                                                      168 *
                                                      series[i].rxBytes /
                                                      scale,
                                                  width: double.infinity,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [Detail('${_days - 1} 天前'), const Detail('今天')],
            ),
            const SizedBox(height: 10),
            if (selectedDay != null)
              Detail(
                '${_monthDay(selectedDay)} · 下载 ${formatBytes(selectedDay.rxBytes)} · 上传 ${formatBytes(selectedDay.txBytes)}',
              )
            else
              const Detail('选择柱形可查看当天收发明细；下方应用排行按所选日期或当前范围汇总。'),
          ],
          const SizedBox(height: 20),
          _AppRanking(
            ranking: ledger.appRanking(
              date: selectedDay?.date,
              dates: selectedDay == null
                  ? series.map((d) => d.date).toList()
                  : null,
            ),
            scopeLabel: selectedDay == null
                ? '近 $_days 天'
                : '${selectedDay.localDate.month} 月 ${selectedDay.localDate.day} 日',
          ),
        ],
        const SizedBox(height: 22),
        _ConnectionsSection(
          connections: usage.connections,
          sessionActive: session.running,
        ),
      ],
    );
  }

  Widget _summaryRow(
    UsageTotals today,
    UsageTotals week,
    UsageTotals month,
    Palette colors,
  ) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
    decoration: BoxDecoration(
      color: colors.control,
      borderRadius: BorderRadius.circular(12),
    ),
    child: Wrap(
      spacing: 28,
      runSpacing: 8,
      children: [
        _MiniTotal('今日', today, colors.accent),
        _MiniTotal('近 7 天', week, colors.accent),
        _MiniTotal('本月', month, colors.upload),
      ],
    ),
  );

  String _monthDay(UsageDayTotal day) =>
      '${day.localDate.month} 月 ${day.localDate.day} 日';

  Future<void> _confirmClear(
    BuildContext context,
    UsageController controller,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('清除历史统计'),
        content: const Text('将删除本机全部日汇总与按应用统计，清除后重启不会恢复。当前连接和实时流量不受影响。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: Colors.red.shade600),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('清除'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await controller.clearHistory();
    }
  }
}

class _UsageNotice extends StatelessWidget {
  const _UsageNotice(this.message);
  final String message;

  @override
  Widget build(BuildContext context) {
    final colors = Palette.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: colors.control,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: colors.line),
      ),
      child: Detail(message),
    );
  }
}

class _BytesStat extends StatelessWidget {
  const _BytesStat(this.label, this.bytes, this.color);
  final String label;
  final int bytes;
  final Color color;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 9,
            height: 9,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(3),
            ),
          ),
          const SizedBox(width: 7),
          Detail(label, size: 14),
        ],
      ),
      const SizedBox(height: 4),
      Text(
        formatBytes(bytes),
        key: ValueKey('usage-total-$label'),
        style: const TextStyle(
          fontSize: 25,
          fontWeight: FontWeight.w600,
          height: 1.2,
        ),
      ),
    ],
  );
}

class _MiniTotal extends StatelessWidget {
  const _MiniTotal(this.label, this.total, this.color);
  final String label;
  final UsageTotals total;
  final Color color;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: [
      Detail(label, size: 12),
      const SizedBox(height: 2),
      Text(
        '↓ ${formatBytes(total.rxBytes)}  ↑ ${formatBytes(total.txBytes)}',
        style: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w600,
          color: color,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    ],
  );
}

class _AppRanking extends StatelessWidget {
  const _AppRanking({required this.ranking, required this.scopeLabel});
  final List<AppRankingEntry> ranking;
  final String scopeLabel;

  @override
  Widget build(BuildContext context) {
    final colors = Palette.of(context);
    final top = ranking.take(6).toList();
    final maxTotal = top.isEmpty ? 1 : top.first.totalBytes;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '应用排行 · $scopeLabel',
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 8),
        const Detail('应用排行来自活动连接采样，可能漏掉两次采样之间结束的短连接。'),
        if (top.isEmpty)
          const Detail('所选时段暂无按应用统计。来源进程由内核识别，无法识别时归入未识别应用。')
        else
          for (final entry in top)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Row(
                children: [
                  Expanded(
                    flex: 3,
                    child: Text(
                      entry.app,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Expanded(
                    flex: 4,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: LinearProgressIndicator(
                        value: maxTotal <= 0 ? 0 : entry.totalBytes / maxTotal,
                        minHeight: 6,
                        backgroundColor: colors.control,
                        color: colors.accent,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  SizedBox(
                    width: 148,
                    child: Text(
                      '↓ ${formatBytes(entry.rxBytes)}  ↑ ${formatBytes(entry.txBytes)}',
                      textAlign: TextAlign.right,
                      style: const TextStyle(
                        fontSize: 12,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ],
              ),
            ),
      ],
    );
  }
}

class _ConnectionsSection extends StatelessWidget {
  const _ConnectionsSection({
    required this.connections,
    required this.sessionActive,
  });
  final List<ActiveConnection> connections;
  final bool sessionActive;

  @override
  Widget build(BuildContext context) {
    final colors = Palette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          '活动连接',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 5),
        const Detail('仅显示当前会话的目的地址与规则命中，默认不写入历史；断开后立即清空。'),
        const SizedBox(height: 8),
        if (connections.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Detail(sessionActive ? '当前没有活动连接。' : '连接后显示实时活动连接及采用的出口原因。'),
          )
        else
          for (final connection in connections.take(20))
            Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: colors.control,
                borderRadius: BorderRadius.circular(11),
                border: Border.all(color: colors.line),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '${connection.app} · ${connection.targetLabel}',
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      Detail(
                        '↓ ${formatBytes(connection.downloadBytes)}  ↑ ${formatBytes(connection.uploadBytes)}',
                        size: 12,
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Detail(
                    [
                      if (connection.network.isNotEmpty)
                        connection.network.toUpperCase(),
                      if (connection.destination.isNotEmpty)
                        connection.destination,
                      '出口 ${connection.outbound}',
                      '命中 ${connection.reasonLabel}',
                    ].where((part) => part.isNotEmpty).join(' · '),
                    size: 12,
                  ),
                ],
              ),
            ),
      ],
    );
  }
}

String formatBytes(int bytes) {
  final value = math.max(0, bytes);
  if (value >= 1024 * 1024 * 1024) {
    return '${(value / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
  if (value >= 1024 * 1024) {
    return '${(value / (1024 * 1024)).toStringAsFixed(2)} MB';
  }
  if (value >= 1024) {
    return '${(value / 1024).toStringAsFixed(1)} KB';
  }
  return '$value B';
}
