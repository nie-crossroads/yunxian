import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart'
    show GlobalCupertinoLocalizations;
import 'package:flutter_localizations/flutter_localizations.dart'
    show GlobalWidgetsLocalizations;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

import '../application/monthly_quota.dart';
import '../application/server_coordinator.dart';
import '../application/session_controller.dart';
import '../application/usage_controller.dart';
import '../domain/session.dart';
import '../features/overview/overview.dart';
import '../features/rules/rules_page.dart';
import '../features/settings/settings_page.dart';
import '../features/usage/quota_widgets.dart';
import '../features/usage/usage_page.dart';
import '../infrastructure/storage/event_log.dart';
import 'appearance.dart';
import 'desktop.dart';

/// Terminates the process after the tray exit has restored all owned system
/// settings. Replaced in widget tests so they can observe the exit request.
final processExitProvider = Provider<void Function(int exitCode)>(
  (ref) => exit,
);

class YunxianApp extends ConsumerStatefulWidget {
  const YunxianApp({
    super.key,
    required this.demo,
    this.preferences,
    this.desktop = false,
    this.onAutoReconnectSaved,
  });

  final bool demo;
  final SharedPreferences? preferences;
  final bool desktop;
  final ValueChanged<bool>? onAutoReconnectSaved;

  @override
  ConsumerState<YunxianApp> createState() => _YunxianAppState();
}

class _YunxianAppState extends ConsumerState<YunxianApp> {
  late bool _dark = widget.preferences?.get('dark') == true;
  late int _retention = switch (widget.preferences?.get('retentionDays')) {
    0 => 0,
    90 => 90,
    _ => 30,
  };

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: '云弦',
    debugShowCheckedModeBanner: false,
    theme: Palette(_dark).theme(),
    locale: const Locale('zh', 'CN'),
    supportedLocales: const [Locale('zh', 'CN')],
    localizationsDelegates: const [
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    home: _Shell(
      demo: widget.demo,
      desktop: widget.desktop,
      dark: _dark,
      retention: _retention,
      onAutoReconnectSaved: widget.onAutoReconnectSaved,
      onThemeChanged: (value) {
        setState(() => _dark = value);
        _save(widget.preferences?.setBool('dark', value));
      },
      onRetentionChanged: _setRetention,
    ),
  );

  Future<bool> _setRetention(int value) async {
    final prefs = widget.preferences;
    if (!widget.demo && prefs != null) {
      // Saving the user's choice must precede any irreversible history purge.
      try {
        if (!await prefs.setInt('retentionDays', value)) return false;
      } catch (_) {
        return false;
      }
    }
    if (!mounted) return false;
    setState(() => _retention = value);
    if (!widget.demo) {
      await ref.read(usageProvider.notifier).setRetention(value);
    }
    return true;
  }

  void _save(Future<bool>? write) {
    if (write == null) return;
    unawaited(
      write.then<void>(
        (saved) {
          if (!saved) debugPrint('云弦偏好写入失败');
        },
        onError: (Object _) {
          debugPrint('云弦偏好写入失败');
        },
      ),
    );
  }
}

class _Shell extends ConsumerStatefulWidget {
  const _Shell({
    required this.demo,
    required this.desktop,
    required this.dark,
    required this.retention,
    required this.onThemeChanged,
    required this.onRetentionChanged,
    this.onAutoReconnectSaved,
  });
  final bool demo;
  final bool desktop;
  final bool dark;
  final int retention;
  final ValueChanged<bool> onThemeChanged;
  final Future<bool> Function(int) onRetentionChanged;
  final ValueChanged<bool>? onAutoReconnectSaved;

  @override
  ConsumerState<_Shell> createState() => _ShellState();
}

class _ShellState extends ConsumerState<_Shell> with WindowListener {
  static const _labels = ['概览', '流量', '规则', '设置'];
  int _page = 0;
  DesktopBridge? _desktop;
  bool _maximized = false;

  @override
  void initState() {
    super.initState();
    if (widget.desktop) {
      windowManager.addListener(this);
      unawaited(_startDesktop());
    }
  }

  @override
  void onWindowMaximize() => setState(() => _maximized = true);

  @override
  void onWindowUnmaximize() => setState(() => _maximized = false);

  Future<void> _startDesktop() async {
    final bridge = DesktopBridge(
      onToggle: () => ref.read(sessionProvider.notifier).toggle(),
      onExit: () => ref.read(sessionProvider.notifier).shutdown(),
      exitProcess: ref.read(processExitProvider),
    );
    _desktop = bridge;
    try {
      await bridge.initialize();
      if (mounted) _updateTray(ref.read(sessionProvider));
    } catch (error) {
      debugPrint('云弦托盘初始化失败：$error');
      try {
        await bridge.dispose();
      } catch (cleanupError) {
        debugPrint('云弦托盘清理失败：$cleanupError');
      }
    }
  }

  void _updateTray(SessionState state) {
    final desktop = _desktop;
    if (desktop != null) {
      unawaited(
        desktop.render(
          state,
          ref.read(sessionProvider.notifier).canToggle,
          quotaThreshold: ref.read(monthlyQuotaProvider)?.threshold ?? 0,
        ),
      );
    }
  }

  @override
  void dispose() {
    if (widget.desktop) windowManager.removeListener(this);
    final desktop = _desktop;
    if (desktop != null) unawaited(desktop.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final alert = ref.watch(
      monthlyQuotaProvider.select(
        (quota) => quota == null || quota.threshold == 0
            ? null
            : (quota.month, quota.limitGB, quota.threshold),
      ),
    );
    ref.listen(monthlyQuotaProvider.select((quota) => quota?.threshold ?? 0), (
      _,
      level,
    ) {
      if (level > 0) {
        ref
            .read(eventLogProvider)
            .record(RuntimeEvent.quota, Outcome.passed, threshold: level);
      }
      _updateTray(ref.read(sessionProvider));
    });
    ref.listen(sessionProvider, (_, state) => _updateTray(state));
    ref.listen(
      serverCoordinatorProvider.select((pool) => pool.busy),
      (_, _) => _updateTray(ref.read(sessionProvider)),
    );
    final colors = Palette.of(context);
    return Scaffold(
      backgroundColor: colors.panel,
      body: LayoutBuilder(
        builder: (context, viewport) {
          final narrow = viewport.maxWidth <= 660;
          final inset = narrow ? math.max(15.0, viewport.maxWidth * .05) : 40.0;
          final compactHeader =
              narrow || (widget.desktop && viewport.maxWidth < 740);
          return Material(
            color: colors.panel,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _header(context, inset, compactHeader),
                if (alert != null && !widget.demo)
                  QuotaBanner(
                    key: ValueKey(alert),
                    threshold: alert.$3,
                    onDetails: () => setState(() => _page = 1),
                  ),
                Expanded(
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      for (final (index, page) in <Widget>[
                        Overview(
                          demo: widget.demo,
                          inset: inset,
                          showUsage: () => setState(() => _page = 1),
                          showSettings: () => setState(() => _page = 3),
                        ),
                        UsagePage(demo: widget.demo),
                        RulesPage(demo: widget.demo),
                        SettingsPage(
                          demo: widget.demo,
                          dark: widget.dark,
                          onThemeChanged: widget.onThemeChanged,
                          retention: widget.retention,
                          onRetentionChanged: widget.onRetentionChanged,
                          onAutoReconnectSaved: widget.onAutoReconnectSaved,
                        ),
                      ].indexed)
                        Offstage(
                          offstage: _page != index,
                          child: ExcludeFocus(
                            excluding: _page != index,
                            child: SingleChildScrollView(
                              key: PageStorageKey(_labels[index]),
                              padding: index == 0
                                  ? const EdgeInsets.only(bottom: 20)
                                  : EdgeInsets.fromLTRB(inset, 26, inset, 24),
                              child: page,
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
      ),
    );
  }

  Widget _header(BuildContext context, double inset, bool narrow) {
    final colors = Palette.of(context);
    final logoSize = narrow ? 32.0 : 37.0;
    final logo = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Image.asset(
          'assets/sail.png',
          width: logoSize,
          height: logoSize,
          excludeFromSemantics: true,
        ),
        SizedBox(width: narrow ? 9 : 10),
        Text(
          '云弦',
          style: TextStyle(
            fontSize: narrow ? 19 : 21,
            fontWeight: FontWeight.w800,
            letterSpacing: narrow ? 1 : 1.4,
          ),
        ),
      ],
    );
    final brand = Align(alignment: Alignment.centerLeft, child: logo);
    final titleArea = widget.desktop ? DragToMoveArea(child: brand) : brand;
    final nav = Row(
      mainAxisSize: narrow ? MainAxisSize.max : MainAxisSize.min,
      mainAxisAlignment: narrow
          ? MainAxisAlignment.spaceAround
          : MainAxisAlignment.center,
      children: [
        for (final (index, label) in _labels.indexed) ...[
          if (!narrow && index > 0) const SizedBox(width: 16),
          _NavButton(
            label: label,
            selected: _page == index,
            height: narrow ? 40 : 64,
            narrow: narrow,
            onPressed: () => setState(() => _page = index),
          ),
        ],
      ],
    );
    final tools = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.demo)
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: Text(
              '离线演示',
              style: TextStyle(
                color: colors.accent,
                fontSize: 12,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        IconButton(
          style: IconButton.styleFrom(
            backgroundColor: colors.control,
            foregroundColor: colors.muted,
            minimumSize: const Size(38, 38),
            fixedSize: const Size(38, 38),
            padding: EdgeInsets.zero,
            shape: const CircleBorder(),
          ),
          tooltip: widget.dark ? '切换浅色主题' : '切换深色主题',
          onPressed: () => widget.onThemeChanged(!widget.dark),
          icon: Icon(
            widget.dark ? Icons.light_mode_outlined : Icons.dark_mode_outlined,
            size: 18,
          ),
        ),
        if (widget.desktop) ...[
          const SizedBox(width: 8),
          _windowButton('最小化', Icons.remove, windowManager.minimize),
          _windowButton(
            _maximized ? '向下还原' : '最大化',
            _maximized ? Icons.filter_none : Icons.crop_square,
            _maximized ? windowManager.unmaximize : windowManager.maximize,
          ),
          _windowButton('关闭到托盘', Icons.close, windowManager.close),
        ],
      ],
    );
    final border = Border(
      bottom: BorderSide(color: _page == 0 ? Colors.transparent : colors.line),
    );
    Widget withDragBackground(Widget content) {
      if (!widget.desktop) return content;
      return Stack(
        children: [
          const Positioned.fill(
            child: DragToMoveArea(child: SizedBox.expand()),
          ),
          content,
        ],
      );
    }

    if (narrow) {
      return Container(
        padding: EdgeInsets.only(
          left: inset,
          right: widget.desktop ? 12 : inset,
        ),
        decoration: BoxDecoration(border: border),
        child: withDragBackground(
          Column(
            children: [
              SizedBox(
                height: 54,
                child: Row(
                  children: [
                    Expanded(child: titleArea),
                    tools,
                  ],
                ),
              ),
              SizedBox(height: 40, child: nav),
            ],
          ),
        ),
      );
    }
    return Container(
      height: 64,
      padding: EdgeInsets.only(left: inset, right: widget.desktop ? 12 : inset),
      decoration: BoxDecoration(border: border),
      child: withDragBackground(
        Row(
          children: [
            Expanded(child: titleArea),
            nav,
            Expanded(
              child: Align(alignment: Alignment.centerRight, child: tools),
            ),
          ],
        ),
      ),
    );
  }

  Widget _windowButton(
    String label,
    IconData icon,
    Future<void> Function() action,
  ) => IconButton(
    tooltip: label,
    style: IconButton.styleFrom(
      minimumSize: const Size(32, 36),
      fixedSize: const Size(32, 36),
      padding: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    ),
    onPressed: () => unawaited(action()),
    icon: Icon(icon, size: 17),
  );
}

class _NavButton extends StatefulWidget {
  const _NavButton({
    required this.label,
    required this.selected,
    required this.height,
    required this.narrow,
    required this.onPressed,
  });

  final String label;
  final bool selected;
  final double height;
  final bool narrow;
  final VoidCallback onPressed;

  @override
  State<_NavButton> createState() => _NavButtonState();
}

class _NavButtonState extends State<_NavButton> {
  final _focusNode = FocusNode();
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _focusNode.addListener(_syncFocus);
  }

  void _syncFocus() {
    if (_focused == _focusNode.hasFocus) return;
    setState(() => _focused = _focusNode.hasFocus);
  }

  @override
  void dispose() {
    _focusNode.removeListener(_syncFocus);
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Palette.of(context);
    final showLine = widget.selected || _focused;
    return Semantics(
      selected: widget.selected,
      child: TextButton(
        focusNode: _focusNode,
        onPressed: widget.onPressed,
        style: TextButton.styleFrom(
          foregroundColor: widget.selected ? colors.accent : colors.muted,
          overlayColor: Colors.transparent,
          minimumSize: Size(widget.narrow ? 40 : 36, widget.height),
          padding: EdgeInsets.symmetric(
            horizontal: widget.narrow ? 4 : 10,
            vertical: 0,
          ),
          shape: const RoundedRectangleBorder(),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        child: SizedBox(
          height: widget.height,
          child: Stack(
            alignment: Alignment.bottomCenter,
            children: [
              Center(
                child: Text(
                  widget.label,
                  style: TextStyle(
                    fontSize: widget.narrow ? 14 : 15,
                    fontWeight: widget.selected
                        ? FontWeight.w700
                        : FontWeight.w500,
                  ),
                ),
              ),
              if (showLine)
                Positioned(
                  bottom: widget.narrow ? 1 : 7,
                  child: Container(
                    width: 20,
                    height: widget.narrow ? 2 : 3,
                    decoration: BoxDecoration(
                      color: widget.selected
                          ? colors.accent
                          : colors.accent.withValues(alpha: .55),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
