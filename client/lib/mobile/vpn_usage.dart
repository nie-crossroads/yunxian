import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../domain/usage.dart';
import 'components.dart';
import 'traffic.dart';

/// Read-only view of Android's aggregates. Never integrate Flutter polling
/// samples here: the service continues counting with no Activity attached.
class VpnUsage extends ChangeNotifier {
  VpnUsage(this._channel);
  final MethodChannel _channel;
  UsageLedger? ledger;
  late DateTime today;
  int monthBytes = 0;
  Map<String, String> labels = const {};
  List<String> dates = const [];
  String? error;
  int range = 7;
  int? selected;
  bool expanded = false;
  bool saving = false;
  bool _reading = false;
  bool _refreshPending = false;
  bool _disposed = false;
  int? _revision;
  int _generation = 0;
  DateTime? _checkedAt;

  void checkDate() {
    final last = _checkedAt;
    if (hasListeners &&
        last != null &&
        !DateUtils.isSameDay(last, DateTime.now())) {
      refreshIfVisible();
    }
  }

  void refreshIfVisible([int? revision]) {
    if (hasListeners && (revision == null || revision != _revision)) {
      unawaited(refresh());
    }
  }

  Future<void> refresh() async {
    if (_disposed) return;
    if (saving || _reading) {
      _refreshPending = true;
      return;
    }
    _refreshPending = false;
    _reading = true;
    try {
      await _request('usage');
    } finally {
      _reading = false;
      if (_refreshPending && !saving) refreshIfVisible();
    }
  }

  Future<bool> change({int? keep}) async {
    if (saving || _disposed) return false;
    saving = true;
    notifyListeners();
    try {
      return await _request(keep == null ? 'clearUsage' : 'retainUsage', keep);
    } finally {
      saving = false;
      if (!_disposed) notifyListeners();
      if (_refreshPending && !_reading) refreshIfVisible();
    }
  }

  Future<bool> _request(String method, [int? keep]) async {
    final token = ++_generation;
    try {
      final data = (await _channel.invokeMapMethod<String, dynamic>(
        method,
        keep,
      ))!;
      if (_disposed || token != _generation) return false;
      // Android supplies calendar keys. Interpret them independently of the
      // Flutter process's cached timezone, including after a zone change.
      final date = DateTime.parse('${data['today']}T00:00:00Z');
      final next = UsageLedger(
        retentionDays: data['retention'] as int,
        offsetOf: (_) => Duration.zero,
      );
      for (final entry in (data['days'] as Map).entries) {
        next.days[entry.key as String] = UsageDay.fromJson(
          entry.key as String,
          Map<String, Object?>.from(entry.value as Map),
        );
      }
      if (ledger == null || date != today || method != 'usage') {
        selected = null;
        expanded = false;
      }
      labels = Map<String, String>.from(data['labels'] as Map);
      dates = List<String>.from(data['dates'] as List)..sort();
      monthBytes = data['monthBytes'] as int;
      today = date;
      ledger = next;
      _revision = data['revision'] as int;
      error = null;
      return true;
    } on PlatformException catch (e) {
      if (token == _generation) error = e.message ?? '无法读取流量统计。';
      return false;
    } finally {
      if (!_disposed && token == _generation) {
        _checkedAt = DateTime.now();
        notifyListeners();
      }
    }
  }

  void setRange(int days) {
    range = days;
    selected = null;
    expanded = false;
    notifyListeners();
  }

  void select(int i) {
    selected = selected == i ? null : i;
    expanded = false;
    notifyListeners();
  }

  void toggleRanking() {
    expanded = !expanded;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

class UsagePanel extends StatefulWidget {
  const UsagePanel({super.key, required this.usage, this.settings = false});
  final VpnUsage usage;
  final bool settings;

  @override
  State<UsagePanel> createState() => _UsagePanelState();
}

class _UsagePanelState extends State<UsagePanel> {
  VpnUsage get usage => widget.usage;

  @override
  void initState() {
    super.initState();
    unawaited(usage.refresh());
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: usage,
    builder: (context, _) {
      if (usage.error case final error?) {
        return MobileRow(
          title: '历史统计暂不可用',
          subtitle: error,
          value: '重试',
          onTap: usage.refresh,
        );
      }
      final ledger = usage.ledger;
      if (ledger == null) return const Note('正在读取流量统计…');
      return widget.settings ? _settings(ledger) : _history(ledger);
    },
  );

  Widget _settings(UsageLedger ledger) => Column(
    children: [
      MobileRow(
        leading: const Glyph('clock'),
        title: '统计保留时间',
        value: ledger.retentionDays == 0 ? '不保留' : '${ledger.retentionDays} 天',
        subtitle: '按天汇总，仅保存在本机',
        enabled: !usage.saving,
        onTap: () => _period(ledger),
      ),
      const Divider(),
      MobileRow(
        leading: const Glyph('trash'),
        title: '清除历史统计',
        enabled:
            !usage.saving && (usage.dates.isNotEmpty || usage.monthBytes > 0),
        onTap: () async {
          final yes = await confirmTrafficChange(
            context,
            '清除历史统计',
            '清除本机所有历史流量、月汇总和应用排行？本次连接的流量不受影响。',
            '清除',
          );
          if (yes == true && mounted) await _apply();
        },
      ),
    ],
  );

  Future<void> _apply([int? days]) async {
    final ok = await usage.change(keep: days);
    if (mounted) {
      notice(
        context,
        ok ? (days == null ? '已清除历史统计' : '已更新保留时间') : '统计设置未能保存，请重试。',
      );
    }
  }

  Future<void> _period(UsageLedger ledger) async {
    final period = await mobileSheet<int>(
      context,
      '统计保留时间',
      (sheet) => trafficChoices(
        sheet,
        const {30: '30 天', 90: '90 天', 0: '不保留'},
        ledger.retentionDays,
        (days) async {
          if (days < ledger.retentionDays) {
            final cutoff = ledger.cutoffDate(days, usage.today);
            final removed = usage.dates
                .where((d) => d.compareTo(cutoff) < 0)
                .toList();
            final detail = days == 0
                ? '将清除全部历史流量、月汇总和应用排行，并停止保存新记录。'
                : removed.isEmpty
                ? '仅保留最近 30 天的明细，目前没有需要清除的日期。'
                : '将清除 ${removed.first} 至 ${removed.last} 共 ${removed.length} 天的明细。';
            final yes = await confirmTrafficChange(
              sheet,
              '缩短保留时间',
              '$detail本次连接的流量不受影响。',
              '确认更改',
            );
            if (yes != true || !sheet.mounted) return;
          }
          Navigator.pop(sheet, days);
        },
        pausedNote: '本次连接的收发量和速率仍可查看',
      ),
    );
    if (mounted && period != null && period != ledger.retentionDays) {
      await _apply(period);
    }
  }

  Widget _history(UsageLedger ledger) {
    final c = MobileColors.of(context);
    final paused = ledger.retentionDays == 0;
    if (paused || (usage.dates.isEmpty && usage.monthBytes == 0)) {
      return Container(
        decoration: BoxDecoration(
          color: c.sub,
          borderRadius: BorderRadius.circular(17),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 22),
        child: Column(
          spacing: 9,
          children: [
            Glyph('chart', size: 32, color: c.soft),
            Text(paused ? '已暂停历史统计' : '暂无流量记录', style: _title),
            Note(paused ? '本次流量仍会实时更新。' : '连接后，这里会显示每日流量和应用排行。'),
            if (paused)
              TextButton(
                onPressed: usage.saving ? null : () => _period(ledger),
                child: const Text('调整保留时间'),
              ),
          ],
        ),
      );
    }
    final days = ledger.series(usage.range, now: usage.today);
    final i = usage.selected;
    final active = days[i ?? days.length - 1];
    final ranking = ledger.appRanking(
      date: i == null ? null : active.date,
      dates: days.map((d) => d.date),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Segments(
          labels: const ['近 7 天', '近 30 天'],
          selected: usage.range == 7 ? 0 : 1,
          onChanged: (i) => usage.setRange(i == 0 ? 7 : 30),
        ),
        const SizedBox(height: 20),
        TrafficBreakdown(days: days, selected: i, onSelect: usage.select),
        const SizedBox(height: 18),
        const Divider(),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 14),
          child: Row(
            spacing: 8,
            children: [
              _summary('今日合计', days.last.totalBytes),
              _summary(
                '最近 7 天',
                ledger.weekTotals(now: usage.today).totalBytes,
              ),
              _summary('本月流量', usage.monthBytes),
            ],
          ),
        ),
        const Divider(),
        const SizedBox(height: 16),
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            const Text('应用排行', style: _title),
            Note(
              i == null
                  ? '近 ${days.length} 天'
                  : '${active.localDate.month} 月 ${active.localDate.day} 日',
            ),
          ],
        ),
        const SizedBox(height: 6),
        if (ranking.isEmpty) const Note('这段时间没有应用流量。'),
        for (final (rank, app)
            in ranking.take(usage.expanded ? ranking.length : 5).indexed)
          _app(c, app, rank, ranking.first.totalBytes),
        if (ranking.length > 5)
          TextButton(
            onPressed: usage.toggleRanking,
            child: Text(usage.expanded ? '收起排行' : '查看全部 ${ranking.length} 项'),
          ),
        if (ranking.any((a) => a.app.startsWith('@')))
          const Note('系统未提供唯一应用时，流量合并显示，仍计入总量。'),
      ],
    );
  }

  static const _title = TextStyle(fontSize: 17, fontWeight: FontWeight.w600);

  Widget _summary(String title, int bytes) => Expanded(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 5,
      children: [
        FittedBox(fit: BoxFit.scaleDown, child: Note(title)),
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(vpnBytes(bytes), style: _title.copyWith(fontSize: 15)),
        ),
      ],
    ),
  );

  Widget _app(MobileColors c, AppRankingEntry app, int index, int peak) {
    final label = usage.labels[app.app] ?? app.app;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 12,
        children: [
          Container(
            width: 32,
            height: 32,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: c.sub,
              borderRadius: BorderRadius.circular(10),
            ),
            child: FittedBox(
              child: Text(
                '${index + 1}',
                style: TextStyle(
                  color: index < 3 ? c.jade : c.soft,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 6,
              children: [
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  children: [
                    Text(
                      label,
                      style: const TextStyle(
                        fontWeight: FontWeight.w500,
                        fontSize: 15,
                      ),
                    ),
                    Text(
                      vpnBytes(app.totalBytes),
                      style: _title.copyWith(fontSize: 14.5),
                    ),
                  ],
                ),
                ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: SizedBox(
                    height: 6,
                    child: LayoutBuilder(
                      builder: (_, box) => ColoredBox(
                        color: c.sub,
                        child: Row(
                          children: [
                            Container(
                              width: box.maxWidth * (app.rxBytes / peak),
                              color: c.jade,
                            ),
                            Container(
                              width: box.maxWidth * (app.txBytes / peak),
                              color: c.blue,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  children: [
                    Note('下载 ${vpnBytes(app.rxBytes)}'),
                    Note('上传 ${vpnBytes(app.txBytes)}'),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
