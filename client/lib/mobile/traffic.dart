import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../domain/usage.dart';
import 'components.dart';

const _mb = 1000000;
const _gb = 1000 * _mb;

/// The offline preview owns a separate in-memory ledger. The chart, quota
/// and rankings all read the same 30 example days from the HTML prototype.
class MobileTraffic extends ChangeNotifier {
  MobileTraffic() {
    _loadSamples();
  }

  final _today = DateTime.now();
  final _ledger = UsageLedger();
  int _quota = 200;
  int _range = 7;
  int? _selected;

  int get period => _ledger.retentionDays;
  int get quota => _quota;

  void _loadSamples() {
    const lastWeek = [
      (2880, 410),
      (8120, 1350),
      (5230, 1210),
      (9360, 1620),
      (7040, 1740),
      (4150, 830),
      (7720, 1250),
    ];
    // Per-mille shares in appNames order, split before aggregating days.
    const shares = [360, 120, 160, 260, 35, 65];
    for (final (i, day) in _ledger.series(30, now: _today).indexed) {
      final (rx, tx) = i >= 23
          ? lastWeek[i - 23]
          : (
              (2700 + 1600 * math.sin(i * 3.67)).round(),
              (375 + 275 * math.cos(i * 5)).round(),
            );
      _ledger.days[day.date] = UsageDay(
        date: day.date,
        rxBytes: rx * _mb,
        txBytes: tx * _mb,
        apps: {
          for (final (index, share) in shares.indexed)
            appNames[index]: AppUsage(
              rxBytes: rx * _mb * share ~/ 1000,
              txBytes: tx * _mb * share ~/ 1000,
            ),
        },
      );
    }
  }

  void _setPeriod(int days) {
    _ledger.setRetentionDays(days, now: _today);
    if (days == 0) _selected = null;
    notifyListeners();
  }

  void _setQuota(int gb) {
    _quota = gb;
    notifyListeners();
  }

  void _clear() {
    _ledger.clear();
    _selected = null;
    notifyListeners();
  }

  void _reload() {
    _loadSamples();
    notifyListeners();
  }

  void _setRange(int days) {
    _range = days;
    _selected = null;
    notifyListeners();
  }

  void _pick(int index) {
    _selected = _selected == index ? null : index;
    notifyListeners();
  }
}

String vpnBytes(int bytes) {
  if (bytes == 0) return '0 MB';
  if (bytes < 1000) return '$bytes B';
  if (bytes < _mb) return '${(bytes / 1000).toStringAsFixed(1)} KB';
  if (bytes < _gb) return '${(bytes / _mb).toStringAsFixed(2)} MB';
  return '${(bytes / _gb).toStringAsFixed(2)} GB';
}

String _date(UsageDayTotal day, {bool short = false}) {
  final date = day.localDate;
  return short ? '${date.month}/${date.day}' : '${date.month} 月 ${date.day} 日';
}

const _bold = TextStyle(fontWeight: FontWeight.w600, fontSize: 16);

class TrafficPage extends StatelessWidget {
  const TrafficPage({super.key, required this.traffic});
  final MobileTraffic traffic;

  @override
  Widget build(BuildContext context) {
    final ledger = traffic._ledger;
    final days = ledger.series(traffic._range, now: traffic._today);
    final dates = days.map((day) => day.date);
    final selected = traffic._selected;
    final active = selected == null ? days.last : days[selected];
    final ranking = ledger.appRanking(
      date: selected == null ? null : active.date,
      dates: dates,
    );
    final c = MobileColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Segments(
          labels: const ['近 7 天', '近 30 天'],
          selected: days.length == 7 ? 0 : 1,
          onChanged: (i) => traffic._setRange(i == 0 ? 7 : 30),
        ),
        const SizedBox(height: 22),
        if (ledger.days.isEmpty)
          _empty(context)
        else ...[
          TrafficBreakdown(
            days: days,
            selected: selected,
            onSelect: traffic._pick,
          ),
          const SizedBox(height: 12),
          const Divider(),
          _month(context, ledger.quotaBytes(now: traffic._today)),
          const Divider(),
          const SizedBox(height: 20),
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              const Text(
                '应用排行',
                style: TextStyle(fontWeight: FontWeight.w600, fontSize: 17),
              ),
              Note(selected == null ? '近 ${days.length} 天' : _date(active)),
            ],
          ),
          const SizedBox(height: 7),
          for (final entry in ranking) ...[
            if (entry != ranking.first) const Divider(),
            _app(c, entry, ranking.first.totalBytes),
          ],
        ],
      ],
    );
  }

  Widget _empty(BuildContext context) {
    final c = MobileColors.of(context);
    final paused = traffic.period == 0;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: c.sub,
        borderRadius: BorderRadius.circular(17),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 30, horizontal: 14),
        child: Column(
          children: [
            Glyph('chart', size: 34, color: c.soft),
            const SizedBox(height: 12),
            Text(paused ? '已暂停历史统计' : '暂无统计', style: _bold),
            const SizedBox(height: 7),
            Note(paused ? '实时速率仍可在概览查看。' : '历史已清空，可重新载入演示用的统计数据。'),
            TextButton(
              onPressed: paused
                  ? () => showPeriod(context, traffic)
                  : traffic._reload,
              child: Text(
                paused ? '调整保留时间' : '载入示例数据',
                style: TextStyle(color: c.jade),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _month(BuildContext context, int bytes) {
    final c = MobileColors.of(context);
    final quota = traffic.quota;
    final used = quota == 0 ? 0.0 : bytes / (quota * _gb);
    return InkWell(
      onTap: () => showQuota(context, traffic),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 17),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                const Text('本月流量', style: _bold),
                Wrap(
                  spacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(vpnBytes(bytes), style: _bold),
                    if (quota > 0) Note('/ $quota GB'),
                    Icon(Icons.chevron_right, size: 17, color: c.soft),
                  ],
                ),
              ],
            ),
            if (quota > 0) ...[
              const SizedBox(height: 12),
              _meter(c, used, 8),
              const SizedBox(height: 7),
              Note('已使用 ${(used * 100).round()}% · 达到 80% 和 100% 时提醒'),
            ] else
              const Note('设置月流量提醒'),
          ],
        ),
      ),
    );
  }

  Widget _app(MobileColors c, AppRankingEntry entry, int peak) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 11),
      child: Row(
        spacing: 12,
        children: [
          AppBadge(appNames.indexOf(entry.app)),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 6,
              children: [
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  children: [
                    Text(
                      entry.app,
                      style: const TextStyle(
                        fontWeight: FontWeight.w500,
                        fontSize: 15,
                      ),
                    ),
                    Text(
                      vpnBytes(entry.totalBytes),
                      style: _bold.copyWith(fontSize: 14.5),
                    ),
                  ],
                ),
                _meter(c, entry.totalBytes / peak, 6),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _meter(MobileColors c, double value, double height) => ClipRRect(
    borderRadius: BorderRadius.circular(height),
    child: ColoredBox(
      color: c.sub,
      child: FractionallySizedBox(
        widthFactor: value.clamp(0, 1),
        alignment: Alignment.centerLeft,
        child: Container(
          height: height,
          decoration: BoxDecoration(
            color: c.jade,
            borderRadius: BorderRadius.circular(height),
          ),
        ),
      ),
    ),
  );
}

/// Shared presentation for the demo and the device's own zero-filled daily series.
class TrafficBreakdown extends StatelessWidget {
  const TrafficBreakdown({
    super.key,
    required this.days,
    required this.selected,
    required this.onSelect,
  });
  final List<UsageDayTotal> days;
  final int? selected;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) {
    final c = MobileColors.of(context);
    final active = days[selected ?? days.length - 1];
    final total = UsageTotals(
      rxBytes: days.fold(0, (sum, day) => sum + day.rxBytes),
      txBytes: days.fold(0, (sum, day) => sum + day.txBytes),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          spacing: 12,
          children: [
            _total(c, '累计下载', total.rxBytes, c.jade),
            _total(c, '累计上传', total.txBytes, c.blue),
          ],
        ),
        const SizedBox(height: 18),
        _Chart(days: days, selected: selected, onSelect: onSelect),
        const SizedBox(height: 17),
        _day(c, active, active == days.last),
      ],
    );
  }

  Widget _total(MobileColors c, String label, int bytes, Color color) {
    final [value, unit] = vpnBytes(bytes).split(' ');
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 4,
        children: [
          Row(
            spacing: 7,
            children: [
              Container(
                width: 9,
                height: 9,
                decoration: BoxDecoration(
                  color: color,
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
              Flexible(
                child: Text(
                  label,
                  style: TextStyle(color: c.soft, fontSize: 13.5),
                ),
              ),
            ],
          ),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text.rich(
              TextSpan(
                text: value,
                style: _bold.copyWith(
                  fontSize: 25,
                  height: 1.15,
                  letterSpacing: -.7,
                ),
                children: [
                  TextSpan(
                    text: ' $unit',
                    style: TextStyle(
                      color: c.soft,
                      fontSize: 12,
                      letterSpacing: 0,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _day(MobileColors c, UsageDayTotal active, bool today) {
    Widget value(IconData icon, Color color, String label, int bytes) => Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 5,
      children: [
        Icon(icon, size: 20, color: color),
        Flexible(
          child: Text(
            '$label ${vpnBytes(bytes)}',
            style: const TextStyle(fontSize: 13.5),
          ),
        ),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 5,
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(today ? '今天' : _date(active), style: _bold),
            if (selected == null)
              const Note('点按柱形查看当天明细')
            else
              InkWell(
                onTap: () => onSelect(selected!),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 5),
                  child: Text(
                    '查看整段',
                    style: TextStyle(fontSize: 13, color: c.jade),
                  ),
                ),
              ),
          ],
        ),
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          children: [
            value(Icons.arrow_downward_rounded, c.jade, '下载', active.rxBytes),
            value(Icons.arrow_upward_rounded, c.blue, '上传', active.txBytes),
          ],
        ),
      ],
    );
  }
}

class _Chart extends StatelessWidget {
  const _Chart({
    required this.days,
    required this.selected,
    required this.onSelect,
  });
  final List<UsageDayTotal> days;
  final int? selected;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) {
    final c = MobileColors.of(context);
    final weekly = days.length == 7;
    final height = (MediaQuery.sizeOf(context).height * .2).clamp(135.0, 185.0);
    final peak = days.map((day) => day.totalBytes).reduce(math.max);
    final scale = height / (math.max(1, peak) * 1.07);
    Widget tick(int index) => FittedBox(
      fit: BoxFit.scaleDown,
      child: Text(
        index == days.length - 1 ? '今天' : _date(days[index], short: true),
        style: TextStyle(color: c.soft, fontSize: 12),
      ),
    );
    return Column(
      spacing: 7,
      children: [
        SizedBox(
          height: height,
          child: Stack(
            fit: StackFit.expand,
            children: [
              Column(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: List.filled(5, const Divider()),
              ),
              Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final (i, day) in days.indexed)
                    Expanded(child: _bar(c, i, day, scale, weekly)),
                ],
              ),
            ],
          ),
        ),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: weekly
              ? [for (int i = 0; i < days.length; i++) Expanded(child: tick(i))]
              : [tick(0), tick(14), tick(29)],
        ),
      ],
    );
  }

  Widget _bar(
    MobileColors c,
    int index,
    UsageDayTotal day,
    double scale,
    bool weekly,
  ) {
    final active = selected == index;
    final alpha = active || selected == null ? 1.0 : .36;
    final stack = ClipRRect(
      borderRadius: BorderRadius.vertical(top: Radius.circular(weekly ? 5 : 2)),
      child: SizedBox(
        width: 27,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              height: day.txBytes * scale,
              color: c.blue.withValues(alpha: alpha),
            ),
            Container(
              height: day.rxBytes * scale,
              color: c.jade.withValues(alpha: alpha),
            ),
          ],
        ),
      ),
    );
    return Semantics(
      button: true,
      selected: active,
      label:
          '${_date(day)} 下载 ${vpnBytes(day.rxBytes)}，上传 ${vpnBytes(day.txBytes)}',
      child: InkWell(
        key: ValueKey('traffic-day-$index'),
        onTap: () => onSelect(index),
        child: Container(
          alignment: Alignment.bottomCenter,
          decoration: active
              ? BoxDecoration(
                  color: c.jade.withValues(alpha: .08),
                  borderRadius: BorderRadius.circular(7),
                )
              : null,
          child: FractionallySizedBox(
            widthFactor: weekly ? .54 : .74,
            child: Align(alignment: Alignment.bottomCenter, child: stack),
          ),
        ),
      ),
    );
  }
}

Future<bool?> confirmTrafficChange(
  BuildContext context,
  String title,
  String note,
  String label,
) => mobileSheet<bool>(
  context,
  title,
  (sheet) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      Text(note),
      Row(
        spacing: 11,
        children: [
          Expanded(
            child: SheetAction(
              '取消',
              () => Navigator.pop(sheet, false),
              secondary: true,
            ),
          ),
          Expanded(
            child: SheetAction(
              label,
              () => Navigator.pop(sheet, true),
              danger: true,
            ),
          ),
        ],
      ),
    ],
  ),
);

Future<void> showClearHistory(
  BuildContext context,
  MobileTraffic traffic,
) async {
  final clear = await confirmTrafficChange(
    context,
    '清除历史统计',
    '清除演示中的流量历史和应用排行？本次连接的流量不受影响。',
    '清除',
  );
  if (context.mounted && clear == true) {
    traffic._clear();
    notice(context, '已清除历史统计');
  }
}

Widget trafficChoices(
  BuildContext context,
  Map<int, String> choices,
  int selected,
  ValueChanged<int> onTap, {
  String? pausedNote,
}) {
  final c = MobileColors.of(context);
  return Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      for (final entry in choices.entries) ...[
        if (entry.key != choices.keys.first) const Divider(),
        Semantics(
          selected: entry.key == selected,
          child: MobileRow(
            title: entry.value,
            subtitle: entry.key == 0 ? pausedNote : null,
            arrow: false,
            trailing: entry.key == selected
                ? Icon(Icons.check, color: c.jade)
                : null,
            onTap: () => onTap(entry.key),
          ),
        ),
      ],
    ],
  );
}

Future<void> showPeriod(BuildContext context, MobileTraffic traffic) async {
  final period = await mobileSheet<int>(
    context,
    '统计保留时间',
    (sheet) => trafficChoices(
      sheet,
      const {30: '30 天', 90: '90 天', 0: '不保留'},
      traffic.period,
      (days) async {
        if (days < traffic.period) {
          final confirmed = await confirmTrafficChange(
            sheet,
            '缩短保留时间',
            '更早的历史明细会被清除，本次连接的流量不受影响。',
            '确认更改',
          );
          if (confirmed != true || !sheet.mounted) return;
        }
        Navigator.pop(sheet, days);
      },
      pausedNote: '仅显示实时流量，暂停额度提醒',
    ),
  );
  if (context.mounted && period != null) traffic._setPeriod(period);
}

Future<void> showQuota(BuildContext context, MobileTraffic traffic) async {
  final quota = await mobileSheet<int>(
    context,
    '每月流量提醒',
    (sheet) => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Note(
          '按自然月累计上传和下载，达到 80% 和 100% 时提醒。${traffic.period == 0 ? '不保留历史时暂停提醒。' : ''}',
        ),
        const SizedBox(height: 14),
        trafficChoices(
          sheet,
          const {
            0: '关闭',
            50: '50 GB',
            100: '100 GB',
            200: '200 GB',
            500: '500 GB',
          },
          traffic.quota,
          (value) => Navigator.pop(sheet, value),
        ),
      ],
    ),
  );
  if (context.mounted && quota != null) {
    traffic._setQuota(quota);
    notice(context, '已更新流量提醒');
  }
}
