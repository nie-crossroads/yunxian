import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../app/appearance.dart';
import '../../widgets/controls.dart';

class UsagePage extends StatefulWidget {
  const UsagePage({super.key, required this.demo});
  final bool demo;

  @override
  State<UsagePage> createState() => _UsagePageState();
}

class _UsagePageState extends State<UsagePage> {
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
        if (!widget.demo)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 30),
            child: Center(child: Detail('暂无统计。接入运行后可查看本机流量。')),
          )
        else ...[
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
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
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
                                                    182 *
                                                    history[i].up /
                                                    largest,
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
