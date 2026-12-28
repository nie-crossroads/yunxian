import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'components.dart';
import 'connection_sheets.dart';
import 'demo_session.dart';
import 'rules.dart';
import 'overview_session.dart';
import 'profile_sheets.dart';
import 'vpn_rules.dart';
import 'vpn_session.dart';

class OverviewPage extends StatelessWidget {
  const OverviewPage({
    super.key,
    required this.header,
    required this.session,
    required this.onTraffic,
    required this.onRules,
  });
  final Widget header;
  final OverviewSession session;
  final VoidCallback onTraffic, onRules;

  @override
  Widget build(BuildContext context) {
    final c = MobileColors.of(context);
    final top = MediaQuery.paddingOf(context).top;
    final model = session;
    return LayoutBuilder(
      builder: (context, bounds) {
        final h = bounds.maxHeight - top;
        final small = h < 650;
        final compact = h < 720;
        final scene = (h * (compact ? .39 : .41)).clamp(210.0, 345.0);
        final body = math.max(0.0, h - scene - 3);
        Widget section(double share, Widget child) => Container(
          constraints: BoxConstraints(minHeight: body * share),
          alignment: Alignment.centerLeft,
          padding: EdgeInsets.symmetric(vertical: small ? 4 : 8),
          child: child,
        );
        return SingleChildScrollView(
          child: Column(
            children: [
              _Landscape(
                header: header,
                session: session,
                height: scene,
                top: top,
              ),
              Padding(
                padding: EdgeInsets.symmetric(horizontal: pagePadding(context)),
                child: Column(
                  children: [
                    InkWell(
                      onTap: switch (model) {
                        VpnSession(busy: true) => null,
                        VpnSession(ready: false) => model.retryCatalog,
                        VpnSession() => () => showProfileSheet(context, model),
                        _ => () => showServers(context, model as DemoSession),
                      },
                      child: section(.20, _Server(session: session)),
                    ),
                    const Divider(),
                    section(
                      .35,
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              const Expanded(
                                child: Text(
                                  '分流模式',
                                  style: TextStyle(
                                    fontSize: 17,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              InkWell(
                                onTap: onRules,
                                child: SizedBox(
                                  height: small ? 34 : 42,
                                  child: Row(
                                    children: [
                                      Text(
                                        '规则',
                                        style: TextStyle(
                                          color: c.jade,
                                          fontSize: 14,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                      Icon(
                                        Icons.chevron_right,
                                        color: c.jade,
                                        size: 18,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                          if (!small) const SizedBox(height: 4),
                          if (model is VpnSession) ...[
                            VpnModePicker(
                              host: model,
                              compact: true,
                              disabledNote: model.ruleNotice,
                            ),
                            if (model.error case final error?)
                              Semantics(
                                liveRegion: true,
                                child: Text(
                                  error,
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    height: 1.5,
                                    color: c.danger,
                                  ),
                                ),
                              ),
                          ] else
                            ModePicker(rules: (model as DemoSession).rules),
                        ],
                      ),
                    ),
                    const Divider(),
                    section(
                      .30,
                      ValueListenableBuilder(
                        valueListenable: session.seconds,
                        builder: (context, elapsed, _) => IntrinsicHeight(
                          child: Row(
                            spacing: 16,
                            children: [
                              Expanded(
                                child: _Rate(
                                  values: session.download,
                                  color: c.jade,
                                  download: true,
                                  compact: compact,
                                ),
                              ),
                              VerticalDivider(width: 1, color: c.line),
                              Expanded(
                                child: _Rate(
                                  values: session.upload,
                                  color: c.blue,
                                  download: false,
                                  compact: compact,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    const Divider(),
                    InkWell(
                      onTap: onTraffic,
                      child: section(
                        .15,
                        Row(
                          spacing: 7,
                          children: [
                            const Glyph('pulse', size: 20),
                            const Expanded(
                              child: Text(
                                '本次流量',
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            Expanded(
                              child: FittedBox(
                                alignment: Alignment.centerRight,
                                fit: BoxFit.scaleDown,
                                child: ValueListenableBuilder(
                                  valueListenable: session.seconds,
                                  builder: (_, _, _) =>
                                      _Quantity(session.volume, size: 18.2),
                                ),
                              ),
                            ),
                            Icon(Icons.chevron_right, color: c.soft, size: 19),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _Landscape extends StatelessWidget {
  const _Landscape({
    required this.header,
    required this.session,
    required this.height,
    required this.top,
  });
  final Widget header;
  final OverviewSession session;
  final double height, top;

  String _elapsed(int total) => [
    total ~/ 3600,
    total ~/ 60 % 60,
    total % 60,
  ].map((n) => n.toString().padLeft(2, '0')).join(':');

  @override
  Widget build(BuildContext context) {
    final c = MobileColors.of(context);
    final compact = height < 270;
    final model = session;
    final canCancel =
        !model.idle &&
        !model.connected &&
        (model is! VpnSession || model.canStop);
    final powerSize = (height * .315).clamp(69.0, 106.0);
    final image = Image.asset(
      c.dark ? 'assets/mobile/night.webp' : 'assets/mobile/day.webp',
      gaplessPlayback: true,
      fit: BoxFit.fill,
      excludeFromSemantics: true,
    );
    return ColoredBox(
      color: Color(c.dark ? 0xff0b2c41 : 0xffbee4ee),
      child: Stack(
        children: [
          Positioned.fill(
            child: RepaintBoundary(
              child: session.idle
                  ? ColorFiltered(
                      colorFilter: const ColorFilter.matrix([
                        .49,
                        .46,
                        .05,
                        0,
                        0,
                        .14,
                        .81,
                        .05,
                        0,
                        0,
                        .14,
                        .46,
                        .40,
                        0,
                        0,
                        0,
                        0,
                        0,
                        1,
                        0,
                      ]),
                      child: image,
                    )
                  : image,
            ),
          ),
          Padding(
            padding: EdgeInsets.only(top: top),
            child: Column(
              children: [
                header,
                Container(
                  constraints: BoxConstraints(minHeight: height - 60),
                  padding: EdgeInsets.only(
                    top: compact ? 4 : 8,
                    bottom: compact ? 8 : 25,
                  ),
                  alignment: Alignment.center,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _Power(session: session, size: powerSize),
                      SizedBox(height: compact ? 14 : 21),
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          session.status,
                          style: TextStyle(
                            fontSize: compact ? 21.5 : 24,
                            fontWeight: FontWeight.w700,
                            letterSpacing: 1.6,
                            height: 1.45,
                          ),
                        ),
                      ),
                      ValueListenableBuilder(
                        valueListenable: session.seconds,
                        builder: (_, seconds, _) => Text(
                          canCancel &&
                                  !(model is VpnSession && model.recovering)
                              ? '点按取消'
                              : _elapsed(seconds),
                          style: TextStyle(
                            fontSize: 15.7,
                            letterSpacing: 1.4,
                            height: 1.45,
                            color: Color(c.dark ? 0xffc2dce4 : 0xff3b5c60),
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Power extends StatelessWidget {
  const _Power({required this.session, required this.size});
  final OverviewSession session;
  final double size;
  @override
  Widget build(BuildContext context) {
    final c = MobileColors.of(context);
    final busy = !session.idle && !session.connected;
    final model = session;
    final enabled =
        model is! VpnSession || (!model.busy && (model.idle || model.canStop));
    return Semantics(
      label: model is VpnSession && model.recovering
          ? '停止重连'
          : busy
          ? '取消连接'
          : session.connected
          ? '断开连接'
          : '连接 VPN',
      button: true,
      enabled: enabled,
      toggled: session.connected,
      child: GestureDetector(
        key: const ValueKey('power'),
        onTap: !enabled
            ? null
            : () {
                if (model is DemoSession) {
                  pressPower(context, model);
                } else if (model is VpnSession) {
                  if (model.busy) return;
                  if (model.canStop) {
                    model.stop();
                  } else if (!model.ready) {
                    model.retryCatalog();
                  } else if (!model.direct && model.profile == null) {
                    showProfileSheet(context, model);
                  } else {
                    model.connect();
                  }
                }
              },
        behavior: HitTestBehavior.opaque,
        child: Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.center,
          children: [
            for (final outer in [true, false])
              Positioned.fill(
                left: outer ? -18 : -9,
                top: outer ? -18 : -9,
                right: outer ? -18 : -9,
                bottom: outer ? -18 : -9,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: outer
                        ? null
                        : Color(c.dark ? 0x0be3ffff : 0x44ffffff),
                    border: Border.all(
                      color: Colors.white.withValues(
                        alpha: c.dark
                            ? .34
                            : outer
                            ? .65
                            : .88,
                      ),
                    ),
                  ),
                ),
              ),
            if (busy && !(model is VpnSession && model.waitingToRetry))
              Positioned.fill(
                left: -9,
                right: -9,
                top: -9,
                bottom: -9,
                child: CircularProgressIndicator(strokeWidth: 3, color: c.jade),
              ),
            Container(
              width: size,
              height: size,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: session.idle ? c.paper : null,
                gradient: session.idle
                    ? null
                    : const LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [Color(0xff34c8b0), Color(0xff008e81)],
                        stops: [0, .78],
                      ),
                border: Border.all(
                  color: Color(c.dark ? 0xbcc1fff7 : 0xf2ffffff),
                  width: 4,
                ),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x7312685d),
                    blurRadius: 24,
                    offset: Offset(0, 11),
                    spreadRadius: -6,
                  ),
                ],
              ),
              child: busy
                  ? Icon(
                      Icons.stop_rounded,
                      color: Colors.white,
                      size: size * .47,
                    )
                  : Glyph(
                      'power',
                      color: session.idle ? c.soft : Colors.white,
                      size: size * .47,
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Server extends StatelessWidget {
  const _Server({required this.session});
  final OverviewSession session;

  @override
  Widget build(BuildContext context) {
    final c = MobileColors.of(context);
    final narrow = MediaQuery.sizeOf(context).width < 354;
    final model = session;
    final demo = model is DemoSession ? model : null;
    final vpn = model is VpnSession ? model : null;
    final direct = vpn?.direct ?? demo?.direct ?? false;
    final server = demo?.server;
    final latency = vpn?.checkLatency ?? vpn?.latencyMs ?? server?.delay;
    final transport = direct ? '本机直连' : 'WireGuard';
    final detail = vpn != null && vpn.recoveries > 0
        ? '已恢复 ${vpn.recoveries} 次'
        : transport;
    final profile = vpn?.profile;
    final missing = vpn != null && !vpn.ready
        ? (vpn.busy ? '正在读取服务器资料' : '点按重新读取资料')
        : vpn?.connected == true
        ? '当前服务器资料不可用'
        : '添加个人服务器';
    return Row(
      spacing: narrow ? 8 : 12,
      children: [
        ServerIcon(direct: direct),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 3,
            children: [
              Text(
                direct
                    ? '直连模式'
                    : server?.name ?? profile?['label'] as String? ?? missing,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: narrow ? 14.8 : 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              Text(
                vpn != null && vpn.connected && vpn.networkType != null
                    ? '${vpn.networkLabel} · $detail'
                    : direct
                    ? '服务器未使用'
                    : profile != null
                    ? 'WireGuard · ${vpn!.otherVpn
                          ? '其他 VPN 在用'
                          : vpn.authorized
                          ? '已获系统授权'
                          : '连接时检查授权'}'
                    : server == null
                    ? (vpn != null && (!vpn.ready || vpn.connected)
                          ? 'WireGuard'
                          : '尚未登记设备')
                    : '${server.country} · WireGuard',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: narrow ? 11.8 : 12.7, color: c.soft),
              ),
            ],
          ),
        ),
        if (session.connected && !direct && latency != null)
          Row(
            spacing: 5,
            children: [
              const Glyph('signal', size: 16),
              Text(
                '$latency ms',
                style: TextStyle(
                  fontSize: narrow ? 12 : 13.4,
                  fontWeight: FontWeight.w600,
                  color: c.jade,
                ),
              ),
            ],
          ),
        Icon(Icons.chevron_right, color: c.soft, size: 19),
      ],
    );
  }
}

class _Quantity extends StatelessWidget {
  const _Quantity(this.text, {required this.size});
  final String text;
  final double size;
  @override
  Widget build(BuildContext context) {
    final parts = text.split(' ');
    return Text.rich(
      TextSpan(
        text: parts.first,
        style: TextStyle(
          fontSize: size,
          letterSpacing: -size * .03,
          height: 1.2,
          fontWeight: FontWeight.w600,
        ),
        children: [
          TextSpan(
            text: ' ${parts.last}',
            style: TextStyle(
              color: MobileColors.of(context).soft,
              letterSpacing: 0,
              fontSize: 12.5,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}

class _Rate extends StatelessWidget {
  const _Rate({
    required this.values,
    required this.color,
    required this.download,
    required this.compact,
  });
  final List<double> values;
  final Color color;
  final bool download, compact;
  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: compact ? 4 : 6,
    children: [
      Row(
        spacing: 5,
        children: [
          Icon(
            download ? Icons.arrow_downward : Icons.arrow_upward,
            size: 18,
            color: color,
          ),
          Flexible(
            child: Text(
              download ? '下载速率' : '上传速率',
              style: TextStyle(
                fontSize: 13.6,
                color: MobileColors.of(context).soft,
              ),
            ),
          ),
        ],
      ),
      FittedBox(
        fit: BoxFit.scaleDown,
        child: _Quantity(
          '${values.last.toStringAsFixed(2)} MB/s',
          size: MediaQuery.sizeOf(context).width < 354 ? 24.5 : 28.8,
        ),
      ),
      SizedBox(
        height: compact ? 29 : 36,
        width: double.infinity,
        child: CustomPaint(painter: _Sparkline(List.of(values), color)),
      ),
    ],
  );
}

class _Sparkline extends CustomPainter {
  const _Sparkline(this.values, this.color);
  final List<double> values;
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    final max = math.max(.001, values.reduce(math.max)) * 1.08;
    final line = Path();
    for (final (i, value) in values.indexed) {
      final x = i * size.width / (values.length - 1);
      final y = size.height - 1 - (size.height - 2) * value / max;
      if (i == 0) {
        line.moveTo(x, y);
      } else {
        line.lineTo(x, y);
      }
    }
    final fill = Path.from(line)
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(
      fill,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [color.withValues(alpha: .23), color.withValues(alpha: .015)],
        ).createShader(Offset.zero & size),
    );
    canvas.drawPath(
      line,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.85
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );
  }

  @override
  bool shouldRepaint(_Sparkline oldDelegate) => true;
}
