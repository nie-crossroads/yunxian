import 'package:cupertino_ui/cupertino_ui.dart'
    show GlobalCupertinoLocalizations;
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart'
    show GlobalWidgetsLocalizations;
import 'package:material_ui/material_ui.dart';

import 'components.dart';
import 'demo_session.dart';
import 'overview.dart';
import 'overview_session.dart';
import 'vpn_pages.dart';
import 'vpn_session.dart';
import 'rules.dart';
import 'settings.dart';
import 'traffic.dart';

class MobileApp extends StatefulWidget {
  const MobileApp({super.key, this.demo = false});
  final bool demo;

  @override
  State<MobileApp> createState() => _MobileAppState();
}

class _MobileAppState extends State<MobileApp> {
  bool _dark = true;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: '云弦',
    debugShowCheckedModeBanner: false,
    locale: const Locale('zh', 'CN'),
    supportedLocales: const [Locale('zh', 'CN')],
    localizationsDelegates: const [
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    theme: MobileColors(_dark).theme(),
    home: _Shell(
      demo: widget.demo,
      onTheme: () => setState(() => _dark = !_dark),
    ),
  );
}

enum _Tab {
  overview('概览', 'home', '云弦'),
  traffic('流量', 'chart', '流量统计'),
  rules('规则', 'rules', '分流规则'),
  settings('设置', 'settings', '设置');

  const _Tab(this.label, this.icon, this.title);
  final String label, icon, title;
}

class _Shell extends StatefulWidget {
  const _Shell({required this.onTheme, required this.demo});
  final bool demo;
  final VoidCallback onTheme;
  @override
  State<_Shell> createState() => _ShellState();
}

class _ShellState extends State<_Shell> {
  late final OverviewSession _session = widget.demo
      ? DemoSession()
      : VpnSession();
  late final _traffic = widget.demo ? MobileTraffic() : null;
  final _history = [_Tab.overview];
  _Tab get _tab => _history.last;
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onHide: () => _session.setVisible(false),
      onResume: () => _session.setVisible(true),
    );
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _session.dispose();
    _traffic?.dispose();
    super.dispose();
  }

  void _navigate(_Tab next) {
    ScaffoldMessenger.of(context).removeCurrentSnackBar();
    setState(() {
      if (next == _Tab.overview) {
        _history.clear();
      } else {
        _history.remove(next);
      }
      _history.add(next);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = MobileColors.of(context);
    final style = c.dark
        ? SystemUiOverlayStyle.light
        : SystemUiOverlayStyle.dark;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: style.copyWith(
        statusBarColor: Colors.transparent,
        systemNavigationBarColor: c.paper,
        systemNavigationBarIconBrightness: c.dark
            ? Brightness.light
            : Brightness.dark,
        systemNavigationBarContrastEnforced: false,
      ),
      child: PopScope(
        canPop: _history.length == 1,
        onPopInvokedWithResult: (popped, _) {
          if (!popped && _history.length > 1) {
            ScaffoldMessenger.of(context).removeCurrentSnackBar();
            setState(() => _history.removeLast());
          }
        },
        child: Scaffold(
          resizeToAvoidBottomInset: false,
          bottomNavigationBar: _Navigation(tab: _tab, onTap: _navigate),
          body: SafeArea(
            top: false,
            bottom: false,
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
                child: ListenableBuilder(
                  listenable: Listenable.merge([_session, _traffic]),
                  builder: _page,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _page(BuildContext context, Widget? child) {
    final session = _session;
    final header = _Header(
      demo: widget.demo,
      direct: session is VpnSession && session.direct,
      tab: _tab,
      onTheme: widget.onTheme,
    );
    if (_tab == _Tab.overview) {
      return OverviewPage(
        header: header,
        session: _session,
        onRules: () => _navigate(_Tab.rules),
        onTraffic: () => _navigate(_Tab.traffic),
      );
    }
    final pad = widget.demo && _tab == _Tab.settings
        ? 0.0
        : pagePadding(context);
    return Column(
      children: [
        SafeArea(bottom: false, child: header),
        Expanded(
          child: SingleChildScrollView(
            key: ValueKey(_tab),
            padding: EdgeInsets.fromLTRB(
              pad,
              6,
              pad,
              _tab == _Tab.settings ? 8 : 28,
            ),
            child: switch (_tab) {
              _Tab.traffic when session is VpnSession => VpnTrafficPage(
                session: session,
              ),
              _Tab.rules when session is VpnSession => VpnRoutesPage(
                session: session,
              ),
              _Tab.settings when session is VpnSession => VpnSettingsPage(
                session: session,
                onTheme: widget.onTheme,
              ),
              _Tab.traffic => TrafficPage(traffic: _traffic!),
              _Tab.rules => RulesPage(rules: (session as DemoSession).rules),
              _Tab.settings => SettingsPage(
                session: session as DemoSession,
                traffic: _traffic!,
                onTheme: widget.onTheme,
              ),
              _Tab.overview => throw StateError(
                'Overview has a landscape header',
              ),
            },
          ),
        ),
      ],
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({
    required this.tab,
    required this.onTheme,
    required this.demo,
    required this.direct,
  });
  final bool demo, direct;
  final _Tab tab;
  final VoidCallback onTheme;
  @override
  Widget build(BuildContext context) {
    final c = MobileColors.of(context);
    final hero = tab == _Tab.overview;
    final color = hero ? Color(c.dark ? 0xffd0edf3 : 0xff325960) : c.soft;
    final pad = pagePadding(context);
    return Container(
      constraints: BoxConstraints(minHeight: hero ? 60 : 70),
      padding: EdgeInsets.only(left: pad, right: pad - 5),
      child: Row(
        spacing: 10,
        children: [
          Expanded(
            child: hero
                ? const FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Brand(),
                  )
                : Text(
                    tab.title,
                    style: const TextStyle(
                      fontSize: 23.5,
                      fontWeight: FontWeight.w700,
                      letterSpacing: .5,
                    ),
                  ),
          ),
          Text(
            demo
                ? '离线演示'
                : direct
                ? '本机直连'
                : 'WireGuard',
            style: TextStyle(fontSize: 12, color: color, letterSpacing: .3),
          ),
          IconButton(
            tooltip: c.dark ? '切换浅色模式' : '切换深色模式',
            onPressed: onTheme,
            padding: EdgeInsets.zero,
            icon: Container(
              width: 36,
              height: 36,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: hero ? Color(c.dark ? 0x1ae5ffff : 0x8affffff) : c.sub,
              ),
              child: Glyph(c.dark ? 'sun' : 'moon', color: color),
            ),
          ),
        ],
      ),
    );
  }
}

class _Navigation extends StatelessWidget {
  const _Navigation({required this.tab, required this.onTap});
  final _Tab tab;
  final ValueChanged<_Tab> onTap;

  @override
  Widget build(BuildContext context) {
    final c = MobileColors.of(context);
    final pad = MediaQuery.sizeOf(context).height <= 770 ? 5.0 : 8.0;
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: c.line)),
      ),
      child: SafeArea(
        top: false,
        minimum: EdgeInsets.fromLTRB(8, pad, 8, pad),
        child: Row(
          children: [
            for (final item in _Tab.values)
              Expanded(
                child: Semantics(
                  button: true,
                  selected: tab == item,
                  child: InkWell(
                    key: ValueKey('tab-${item.name}'),
                    onTap: () => onTap(item),
                    splashFactory: NoSplash.splashFactory,
                    splashColor: Colors.transparent,
                    highlightColor: Colors.transparent,
                    hoverColor: Colors.transparent,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 54),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        mainAxisAlignment: MainAxisAlignment.center,
                        spacing: 2,
                        children: [
                          SizedBox(
                            height: 30,
                            child: Center(
                              child: Glyph(
                                item.icon,
                                size: 23,
                                color: item == tab ? c.jade : c.soft,
                              ),
                            ),
                          ),
                          Text(
                            item.label,
                            style: TextStyle(
                              fontSize: 12.2,
                              fontWeight: item == tab
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                              color: item == tab ? c.jade : c.soft,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
