import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import '../domain/session.dart';

class DesktopBridge with TrayListener, WindowListener {
  DesktopBridge({
    required this.onToggle,
    required this.onExit,
    this.exitProcess = exit,
  });

  final VoidCallback onToggle;
  final Future<void> Function() onExit;
  final void Function(int exitCode) exitProcess;
  final _toggleItem = MenuItem(key: 'toggle', label: '连接', disabled: true);
  late final _menu = Menu(
    items: [
      MenuItem(key: 'show', label: '显示云弦'),
      _toggleItem,
      MenuItem.separator(),
      MenuItem(key: 'exit', label: '退出'),
    ],
  );
  Future<void> _updates = Future.value();
  bool _ready = false;
  bool _closed = false;
  bool _exiting = false;

  Future<void> initialize() async {
    await trayManager.setIcon('assets/sail.ico');
    if (_closed) {
      await trayManager.destroy();
      return;
    }
    trayManager.addListener(this);
    windowManager.addListener(this);
    await windowManager.setPreventClose(true);
    _ready = !_closed;
  }

  Future<void> render(
    SessionState state,
    bool canToggle, {
    int quotaThreshold = 0,
  }) {
    _updates = _updates
        .then((_) async {
          if (!_ready) return;
          final quota = quotaThreshold == 0 ? '' : ' · 本月流量已达 $quotaThreshold%';
          await trayManager.setToolTip('云弦 · ${state.label}$quota');
          _toggleItem.label = state.phase.actionLabel;
          _toggleItem.disabled = !canToggle;
          await trayManager.setContextMenu(_menu);
        })
        .catchError((Object error) {
          debugPrint('托盘菜单更新失败：$error');
        });
    return _updates;
  }

  Future<void> _show() async {
    // --autostart starts with skipTaskbar enabled while hidden; restore the
    // regular taskbar presence before the user opens the window from the tray.
    await windowManager.setSkipTaskbar(false);
    await windowManager.show();
    await windowManager.focus();
  }

  @override
  void onWindowClose() => unawaited(windowManager.hide());

  @override
  void onTrayIconMouseDown() => unawaited(_show());

  @override
  void onTrayIconRightMouseDown() {
    _updates = _updates
        .then((_) async {
          if (_ready) await trayManager.popUpContextMenu();
        })
        .catchError((Object error) {
          debugPrint('托盘菜单打开失败：$error');
        });
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    if (_exiting) return;
    switch (menuItem.key) {
      case 'show':
        unawaited(_show());
      case 'toggle':
        onToggle();
      case 'exit':
        _exiting = true;
        // The plugin is still dispatching this event to its listeners.
        unawaited(Future<void>.microtask(_exit));
    }
  }

  Future<void> _exit() async {
    try {
      try {
        // Give the engine time to restore owned system settings before the
        // process exits. A pending failure stays in the recovery journal.
        await onExit();
      } catch (error) {
        debugPrint('云弦退出清理失败：$error');
      }
      await dispose();
    } finally {
      // `windowManager.destroy()` only posts WM_QUIT; on this Flutter engine
      // the native teardown then waits roughly ten seconds before the window
      // disappears. Terminate after waiting for session and tray cleanup.
      exitProcess(0);
    }
  }

  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    _ready = false;
    trayManager.removeListener(this);
    windowManager.removeListener(this);
    await _updates;
    try {
      await windowManager.setPreventClose(false);
    } finally {
      await trayManager.destroy();
    }
  }
}

bool get supportsDesktopBridge => !kIsWeb && Platform.isWindows;
