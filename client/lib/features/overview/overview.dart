import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/appearance.dart';
import '../../application/server_coordinator.dart';
import '../../application/session_controller.dart';
import '../../domain/server.dart';
import '../../domain/session.dart';
import '../../widgets/controls.dart';
import '../../widgets/mode_selector.dart';
import '../settings/network_dialog.dart';

const _trendLength = 24;

class Overview extends ConsumerStatefulWidget {
  const Overview({
    super.key,
    required this.demo,
    required this.inset,
    required this.showUsage,
    required this.showSettings,
  });

  final bool demo;
  final double inset;
  final VoidCallback showUsage;
  final VoidCallback showSettings;

  @override
  ConsumerState<Overview> createState() => _OverviewState();
}

class _OverviewState extends ConsumerState<Overview> {
  Timer? _ticker;
  final _samples = <TrafficSnapshot>[];

  @override
  void initState() {
    super.initState();
    // The overview stays mounted offstage. Use the engine's samples, not
    // repaints or the elapsed-time clock, so equal rates and zeros count.
    if (!widget.demo) ref.listenManual(sessionProvider, _recordTraffic);
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (ref.read(sessionProvider).startedAt != null) setState(() {});
    });
  }

  void _recordTraffic(SessionState? before, SessionState after) {
    if (!after.active || before?.startedAt != after.startedAt) {
      _samples.clear();
    }
    if (!after.running ||
        before?.running != true ||
        identical(before?.traffic, after.traffic)) {
      return;
    }
    if (_samples.length == _trendLength) _samples.removeAt(0);
    _samples.add(after.traffic);
  }

  List<double>? _trend(int Function(TrafficSnapshot) rate) {
    if (_samples.length < 2) return null;
    final values = _samples.map(rate).toList(growable: false);
    final peak = math.max(1, values.reduce(math.max));
    return [for (final value in values) 37.0 * value / peak];
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(sessionProvider);
    final actions = ref.read(sessionProvider.notifier);
    final selectedProfile = ref
        .watch(serverCoordinatorProvider)
        .selectedProfile;
    final colors = Palette.of(context);
    final connected = state.phase == SessionPhase.running;
    final direct = connected && state.mode == RouteMode.direct;
    final engine = state.engine;
    String description;
    if (!state.hasIntake) {
      description = '请选择接入方式';
    } else if (state.error != null) {
      description = state.error!;
    } else if (state.phase == SessionPhase.running) {
      description = _elapsed(state.startedAt);
    } else if (state.phase == SessionPhase.connecting) {
      description = widget.demo ? '00:00:00' : '正在准备本机内核并验证出口…';
    } else if (state.phase == SessionPhase.reconnecting) {
      description = '正在重新确认入口和出口…';
    } else if (state.phase == SessionPhase.stopping) {
      description = '正在恢复系统设置…';
    } else if (widget.demo) {
      description = '00:00:00';
    } else if (engine == null) {
      description = '请先配置个人服务器';
    } else if (!engine.ready) {
      description = engine.detail ?? '本机引擎不可用';
    } else if (state.mode == RouteMode.direct) {
      description = '直连模式无需服务器，点击连接开始';
    } else if (engine.serverHost != null) {
      description = '点击连接开始';
    } else {
      description = '请先配置个人服务器';
    }
    final notice =
        !widget.demo &&
            state.phase == SessionPhase.idle &&
            state.error == null &&
            (state.recovery?.recoveredSomething ?? false)
        ? state.recovery!.summary
        : null;
    final timer =
        state.hasIntake &&
        state.error == null &&
        state.phase == SessionPhase.running;
    final actionLabel = state.actionLabel;
    final seconds = state.startedAt == null
        ? 0
        : DateTime.now()
              .difference(state.startedAt!)
              .inSeconds
              .clamp(0, 1 << 30);
    final simulatedMB = connected ? seconds * 13.92 : 0.0;
    final traffic = state.traffic;
    final downRate = widget.demo
        ? (value: connected ? '12.68' : '0.00', unit: 'MB/s')
        : _rate(traffic.downBytesPerSecond);
    final upRate = widget.demo
        ? (value: connected ? '1.24' : '0.00', unit: 'MB/s')
        : _rate(traffic.upBytesPerSecond);
    String total;
    String totalUnit;
    if (widget.demo) {
      total = simulatedMB >= 1000
          ? (simulatedMB / 1000).toStringAsFixed(2)
          : simulatedMB.toStringAsFixed(2);
      totalUnit = simulatedMB >= 1000 ? 'GB' : 'MB';
    } else {
      final bytes = traffic.rxTotal + traffic.txTotal;
      if (bytes >= 1024 * 1024 * 1024) {
        total = (bytes / (1024 * 1024 * 1024)).toStringAsFixed(2);
        totalUnit = 'GB';
      } else {
        total = (bytes / (1024 * 1024)).toStringAsFixed(2);
        totalUnit = 'MB';
      }
    }
    final serverLabel =
        (connected ? state.serverLabel : null) ??
        selectedProfile?.label ??
        engine?.serverLabel;
    final endpoint = direct
        ? '直连模式 · 服务器未使用'
        : widget.demo
        ? 'IP 203.0.113.10 · 日本'
        : serverLabel != null
        ? 'IP ${_serverHost(selectedProfile) ?? engine?.serverHost ?? '地址未填写'} · '
              '${selectedProfile?.country ?? engine?.serverCountry ?? '国家未填写'}'
        : '添加本人部署的服务器后可连接';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LayoutBuilder(
          builder: (context, size) {
            final art =
                'assets/${colors.dark ? 'night' : 'day'}'
                '${size.maxWidth < 610 ? '-narrow' : ''}.png';
            return Stack(
              children: [
                Positioned.fill(
                  child: ColorFiltered(
                    colorFilter: ColorFilter.mode(
                      connected
                          ? Colors.transparent
                          : colors.panel.withValues(alpha: .27),
                      BlendMode.srcOver,
                    ),
                    child: Image.asset(
                      art,
                      fit: BoxFit.fill,
                      excludeFromSemantics: true,
                    ),
                  ),
                ),
                Container(
                  width: double.infinity,
                  constraints: BoxConstraints(
                    minHeight: size.maxWidth < 610 ? 210 : 240,
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 23,
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 113,
                        height: 113,
                        child: Stack(
                          alignment: Alignment.center,
                          clipBehavior: Clip.none,
                          children: [
                            Positioned(
                              left: -12,
                              top: -12,
                              right: -12,
                              bottom: -12,
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: Colors.white.withValues(
                                      alpha: colors.dark ? .22 : .56,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            Container(
                              width: 113,
                              height: 113,
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: .55),
                                ),
                              ),
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: actions.canToggle
                                      ? null
                                      : colors.panel.withValues(alpha: .85),
                                  gradient: actions.canToggle
                                      ? const LinearGradient(
                                          begin: Alignment.topLeft,
                                          end: Alignment.bottomRight,
                                          colors: [
                                            Color(0xff2cc8af),
                                            Color(0xff008e81),
                                          ],
                                          stops: [0, .78],
                                        )
                                      : null,
                                  border: Border.all(
                                    color: Colors.white.withValues(alpha: .9),
                                    width: 3,
                                  ),
                                  boxShadow: [
                                    BoxShadow(
                                      color: actions.canToggle
                                          ? const Color(0x4a116e65)
                                          : colors.panel.withValues(alpha: .3),
                                      blurRadius: 19,
                                      spreadRadius: -6,
                                      offset: const Offset(0, 9),
                                    ),
                                  ],
                                ),
                                child: IconButton(
                                  tooltip: actionLabel,
                                  onPressed: actions.canToggle
                                      ? actions.toggle
                                      : null,
                                  color: Colors.white,
                                  disabledColor: colors.muted,
                                  iconSize: 44,
                                  icon: Icon(
                                    state.phase == SessionPhase.connecting ||
                                            state.phase ==
                                                SessionPhase.reconnecting
                                        ? Icons.close
                                        : state.phase == SessionPhase.stopping
                                        ? Icons.hourglass_top
                                        : Icons.power_settings_new,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 13),
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          state.label,
                          style: TextStyle(
                            fontSize: 23,
                            fontWeight: FontWeight.w700,
                            letterSpacing: 1.8,
                            color: colors.ink,
                          ),
                        ),
                      ),
                      if (!widget.demo && state.hasIntake)
                        TextButton(
                          onPressed: widget.showSettings,
                          style: TextButton.styleFrom(
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            minimumSize: const Size(64, 34),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 6,
                            ),
                          ),
                          child: Text(description),
                        )
                      else
                        Text(
                          description,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: colors.ink.withValues(alpha: .76),
                            fontSize: timer ? 15 : 14,
                            letterSpacing: timer ? 1.2 : 0,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      if (notice != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            notice,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: colors.accent,
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(widget.inset, 0, widget.inset, 0),
          child: Column(
            children: [
              ControlRow(
                label: widget.demo ? '东京 · 个人服务器' : (serverLabel ?? '未配置服务器'),
                titleSize: 16,
                subtitle: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(child: Detail(endpoint)),
                    if (!widget.demo)
                      IconButton(
                        tooltip: connected ? '检测外网 IP（当前分流）' : '检测外网 IP（本机直连）',
                        icon: const Icon(Icons.public, size: 17),
                        color: colors.accent,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints.tightFor(
                          width: 32,
                          height: 26,
                        ),
                        style: const ButtonStyle(
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: () =>
                            showNetworkChecks(context, full: false),
                      ),
                    if (connected &&
                        !direct &&
                        (widget.demo || state.latencyMs != null))
                      Padding(
                        padding: const EdgeInsets.only(left: 10),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.signal_cellular_alt,
                              size: 13,
                              color: colors.accent,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              widget.demo ? '38 ms' : '${state.latencyMs} ms',
                              style: TextStyle(
                                color: colors.accent,
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
                icon: Icons.cloud_outlined,
                control: Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 20,
                  children: [
                    LabeledSwitch(
                      '系统代理',
                      state.proxy,
                      (value) => actions.select(proxy: value),
                      showLabel: true,
                    ),
                    LabeledSwitch(
                      '虚拟网卡',
                      state.tun,
                      (value) => actions.select(tun: value),
                      showLabel: true,
                    ),
                  ],
                ),
              ),
              ControlRow(
                label: '分流模式',
                titleSize: 16,
                stackBelow: 640,
                description: state.mode.description,
                icon: Icons.alt_route,
                control: const ModeSelector(),
              ),
              const SizedBox(height: 15),
              LayoutBuilder(
                builder: (context, size) {
                  final stats = [
                    _Stat(
                      label: '下载速率',
                      icon: Icons.arrow_downward,
                      value: downRate.value,
                      unit: downRate.unit,
                      color: colors.accent,
                      spark: !connected
                          ? null
                          : widget.demo
                          ? _downloadSpark
                          : _trend((s) => s.downBytesPerSecond),
                    ),
                    _Stat(
                      label: '上传速率',
                      icon: Icons.arrow_upward,
                      value: upRate.value,
                      unit: upRate.unit,
                      color: colors.upload,
                      spark: !connected
                          ? null
                          : widget.demo
                          ? _uploadSpark
                          : _trend((s) => s.upBytesPerSecond),
                    ),
                    _Stat(
                      label: '本次流量',
                      icon: Icons.show_chart,
                      value: total,
                      unit: totalUnit,
                      trailing: IconButton(
                        tooltip: '查看流量明细',
                        onPressed: widget.showUsage,
                        style: IconButton.styleFrom(
                          backgroundColor: colors.control,
                          foregroundColor: colors.ink,
                          minimumSize: const Size(38, 38),
                          fixedSize: const Size(38, 38),
                          padding: EdgeInsets.zero,
                        ),
                        icon: const Icon(Icons.arrow_forward, size: 18),
                      ),
                    ),
                  ];
                  final narrow = MediaQuery.sizeOf(context).width <= 660;
                  if (narrow) {
                    return Row(
                      children: [
                        for (final stat in stats)
                          Expanded(
                            child: _CompactStat(
                              label: stat.label,
                              icon: stat.icon,
                              value: stat.value,
                              unit: stat.unit,
                              color: stat.color,
                            ),
                          ),
                      ],
                    );
                  }
                  if (MediaQuery.textScalerOf(context).scale(14) > 18) {
                    return Column(
                      children: [
                        for (final stat in stats) ...[
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 10),
                            child: stat,
                          ),
                          if (stat != stats.last) const Divider(),
                        ],
                      ],
                    );
                  }
                  return Row(
                    children: [
                      for (var index = 0; index < stats.length; index++) ...[
                        if (index > 0)
                          SizedBox(
                            height: 54,
                            child: VerticalDivider(
                              width: 32,
                              color: colors.line,
                            ),
                          ),
                        Expanded(child: stats[index]),
                      ],
                    ],
                  );
                },
              ),
            ],
          ),
        ),
      ],
    );
  }

  String? _serverHost(ServerProfile? profile) {
    if (profile == null) return null;
    try {
      return profile.parsedEndpoint.host;
    } on FormatException {
      return null;
    }
  }

  String _elapsed(DateTime? startedAt) {
    final elapsed = startedAt == null
        ? Duration.zero
        : DateTime.now().difference(startedAt);
    return [
      elapsed.inHours,
      elapsed.inMinutes.remainder(60),
      elapsed.inSeconds.remainder(60),
    ].map((part) => part.toString().padLeft(2, '0')).join(':');
  }

  ({String value, String unit}) _rate(int bytesPerSecond) {
    if (bytesPerSecond >= 1024 * 1024) {
      return (
        value: (bytesPerSecond / (1024 * 1024)).toStringAsFixed(2),
        unit: 'MB/s',
      );
    }
    return (value: (bytesPerSecond / 1024).toStringAsFixed(1), unit: 'KB/s');
  }
}

class _Stat extends StatelessWidget {
  const _Stat({
    required this.label,
    required this.icon,
    required this.value,
    required this.unit,
    this.color,
    this.spark,
    this.trailing,
  });

  final String label;
  final IconData icon;
  final String value;
  final String unit;
  final Color? color;
  final List<double>? spark;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final colors = Palette.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final showSpark = spark != null && color != null;
        final compact = constraints.maxWidth < 200;
        final sparkWidth = showSpark
            ? math.min(
                106.0,
                math.max(42.0, constraints.maxWidth * (compact ? .30 : .42)),
              )
            : 0.0;
        return Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 5,
                    children: [
                      Icon(icon, color: color ?? colors.muted, size: 16),
                      Text(
                        label,
                        style: TextStyle(color: colors.muted, fontSize: 14),
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      spacing: 7,
                      children: [
                        Text(
                          value,
                          style: TextStyle(
                            fontSize: compact ? 26 : 30,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -.9,
                            height: 1.2,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Detail(unit),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            if (showSpark) ...[
              SizedBox(width: compact ? 8 : 10),
              SizedBox(
                width: sparkWidth,
                height: 42,
                child: CustomPaint(painter: RateTrendPainter(color!, spark!)),
              ),
            ],
            if (trailing != null) trailing!,
          ],
        );
      },
    );
  }
}

class _CompactStat extends StatelessWidget {
  const _CompactStat({
    required this.label,
    required this.icon,
    required this.value,
    required this.unit,
    this.color,
  });

  final String label;
  final IconData icon;
  final String value;
  final String unit;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final colors = Palette.of(context);
    return Column(
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, color: color ?? colors.muted, size: 15),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: colors.muted, fontSize: 12),
              ),
            ),
          ],
        ),
        const SizedBox(height: 3),
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            value,
            style: const TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.w600,
              letterSpacing: -.6,
              height: 1.2,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
        ),
        Detail(unit, size: 12),
      ],
    );
  }
}

const _downloadSpark = <double>[
  5.0,
  11,
  10,
  20,
  17,
  12,
  24,
  17,
  18,
  14,
  22,
  33,
  24,
  27,
  16,
  15,
  18,
  28,
  19,
  25,
  37,
  29,
  33,
  21,
];
const _uploadSpark = <double>[
  5.0,
  11,
  6,
  9,
  7,
  15,
  11,
  17,
  12,
  16,
  27,
  21,
  20,
  13,
  16,
  10,
  13,
  7,
  16,
  21,
  15,
  19,
  15,
  27,
];

/// Scaled points in the prototype's 42-pixel plot. Leave the unobserved
/// portion empty until a complete window of samples has arrived.
class RateTrendPainter extends CustomPainter {
  const RateTrendPainter(this.color, this.values);
  final Color color;
  final List<double> values;

  @override
  void paint(Canvas canvas, Size size) {
    final step = size.width / (_trendLength - 1);
    final start = (_trendLength - values.length) * step;
    final sy = size.height / 42;
    final line = Path();
    for (var i = 0; i < values.length; i++) {
      final x = start + i * step;
      final y = (41 - values[i]) * sy;
      if (i == 0) {
        line.moveTo(x, y);
      } else {
        line.lineTo(x, y);
      }
    }
    final fill = Path.from(line)
      ..lineTo(size.width, size.height)
      ..lineTo(start, size.height)
      ..close();
    canvas.drawPath(
      fill,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [color.withValues(alpha: .24), color.withValues(alpha: 0)],
        ).createShader(Offset.zero & size),
    );
    canvas.drawPath(
      line,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.8
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(RateTrendPainter oldDelegate) =>
      color != oldDelegate.color || values != oldDelegate.values;
}
