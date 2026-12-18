import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../app/appearance.dart';

class Detail extends StatelessWidget {
  const Detail(this.text, {super.key, this.size = 13});
  final String text;
  final double size;

  @override
  Widget build(BuildContext context) => Text(
    text,
    style: TextStyle(
      color: Palette.of(context).muted,
      fontSize: size,
      height: 1.4,
    ),
  );
}

class ControlRow extends StatelessWidget {
  const ControlRow({
    super.key,
    required this.label,
    required this.control,
    this.description,
    this.subtitle,
    this.icon,
    this.divider = true,
    this.titleSize = 15,
    this.stackBelow = 540,
  });

  final String label;
  final String? description;
  final Widget? subtitle;
  final Widget control;
  final IconData? icon;
  final bool divider;
  final double titleSize;
  final double stackBelow;

  @override
  Widget build(BuildContext context) {
    final colors = Palette.of(context);
    final title = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (icon != null) ...[
          Container(
            width: 43,
            height: 43,
            decoration: BoxDecoration(
              color: colors.accent.withValues(alpha: .09),
              borderRadius: BorderRadius.circular(13),
            ),
            child: Icon(icon, color: colors.accent, size: 22),
          ),
          const SizedBox(width: 14),
        ],
        Flexible(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                label,
                style: TextStyle(
                  fontSize: titleSize,
                  fontWeight: FontWeight.w600,
                  height: 1.35,
                ),
              ),
              if (description != null || subtitle != null) ...[
                const SizedBox(height: 3),
                subtitle ?? Detail(description!),
              ],
            ],
          ),
        ),
      ],
    );
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 14),
      decoration: divider
          ? BoxDecoration(
              border: Border(bottom: BorderSide(color: colors.line)),
            )
          : null,
      child: LayoutBuilder(
        builder: (context, size) => size.maxWidth < stackBelow
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  title,
                  const SizedBox(height: 8),
                  Align(alignment: Alignment.centerRight, child: control),
                ],
              )
            : Row(
                children: [
                  Expanded(child: title),
                  const SizedBox(width: 18),
                  control,
                ],
              ),
      ),
    );
  }
}

class Segments<T> extends StatelessWidget {
  const Segments({
    super.key,
    required this.values,
    required this.active,
    required this.label,
    required this.onChanged,
    this.segmentWidth = 84,
    this.expand = false,
  });

  final List<T> values;
  final T active;
  final String Function(T) label;
  final ValueChanged<T> onChanged;
  final double segmentWidth;
  final bool expand;

  @override
  Widget build(BuildContext context) {
    final colors = Palette.of(context);
    Widget segment(T value) => Semantics(
      selected: value == active,
      child: TextButton(
        style: TextButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 8),
          foregroundColor: value == active ? colors.accent : colors.muted,
          backgroundColor: value == active ? colors.panel : null,
          overlayColor: Colors.transparent,
          textStyle: TextStyle(
            fontSize: 14,
            fontWeight: value == active ? FontWeight.w600 : FontWeight.w400,
          ),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
        ),
        onPressed: () => onChanged(value),
        child: Text(label(value), textAlign: TextAlign.center),
      ),
    );
    return Container(
      width: expand ? double.infinity : null,
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: colors.control,
        borderRadius: BorderRadius.circular(12),
      ),
      child: expand
          ? Row(
              children: [
                for (final value in values) Expanded(child: segment(value)),
              ],
            )
          : Wrap(
              spacing: 4,
              children: [
                for (final value in values)
                  SizedBox(width: segmentWidth, child: segment(value)),
              ],
            ),
    );
  }
}

class LabeledSwitch extends StatelessWidget {
  const LabeledSwitch(
    this.label,
    this.value,
    this.onChanged, {
    super.key,
    this.showLabel = false,
  });
  final String label;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final bool showLabel;

  @override
  Widget build(BuildContext context) {
    final toggle = _Toggle(
      value: value,
      onChanged: onChanged,
      semanticLabel: showLabel ? null : label,
    );
    if (!showLabel) return toggle;
    final enabled = onChanged != null;
    return MergeSemantics(
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? () => onChanged!(!value) : null,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(label, style: const TextStyle(fontSize: 14)),
              const SizedBox(width: 7),
              toggle,
            ],
          ),
        ),
      ),
    );
  }
}

class _Toggle extends StatefulWidget {
  const _Toggle({
    required this.value,
    required this.onChanged,
    required this.semanticLabel,
  });
  final bool value;
  final ValueChanged<bool>? onChanged;
  final String? semanticLabel;

  @override
  State<_Toggle> createState() => _ToggleState();
}

class _ToggleState extends State<_Toggle> {
  bool _focused = false;

  bool get _enabled => widget.onChanged != null;

  void _toggle() {
    if (_enabled) widget.onChanged!(!widget.value);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Palette.of(context);
    final track = widget.value
        ? colors.accent
        : Color.alphaBlend(colors.muted.withValues(alpha: .45), colors.control);
    final knob = colors.dark && widget.value ? colors.control : Colors.white;
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 180);
    return FocusableActionDetector(
      enabled: _enabled,
      mouseCursor: _enabled ? SystemMouseCursors.click : MouseCursor.defer,
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
      },
      actions: {
        ActivateIntent: CallbackAction<ActivateIntent>(
          onInvoke: (_) {
            _toggle();
            return null;
          },
        ),
      },
      onShowFocusHighlight: (value) => setState(() => _focused = value),
      child: Semantics(
        toggled: widget.value,
        enabled: _enabled,
        label: widget.semanticLabel,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _enabled ? _toggle : null,
          child: Container(
            width: 48,
            height: 30,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: _focused ? colors.upload : Colors.transparent,
                width: 2,
              ),
            ),
            child: Opacity(
              opacity: _enabled ? 1 : .58,
              child: AnimatedContainer(
                duration: duration,
                width: 42,
                height: 24,
                padding: const EdgeInsets.all(3),
                decoration: BoxDecoration(
                  color: track,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: AnimatedAlign(
                  duration: duration,
                  curve: Curves.easeOut,
                  alignment: widget.value
                      ? Alignment.centerRight
                      : Alignment.centerLeft,
                  child: Container(
                    width: 18,
                    height: 18,
                    decoration: BoxDecoration(
                      color: knob,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class Picker<T> extends StatefulWidget {
  const Picker({
    super.key,
    required this.label,
    required this.options,
    required this.value,
    required this.onChanged,
  });
  final String label;
  final Map<T, String> options;
  final T value;
  final ValueChanged<T>? onChanged;

  @override
  State<Picker<T>> createState() => _PickerState<T>();
}

class _PickerState<T> extends State<Picker<T>> {
  final _trigger = FocusNode();
  final _menuController = MenuController();
  final _choices = <T, FocusNode>{};
  bool _hovered = false;
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _trigger.addListener(_syncFocus);
  }

  void _syncFocus() {
    if (_focused == _trigger.hasFocus) return;
    setState(() => _focused = _trigger.hasFocus);
  }

  @override
  void dispose() {
    _trigger.removeListener(_syncFocus);
    _trigger.dispose();
    for (final node in _choices.values) {
      node.dispose();
    }
    super.dispose();
  }

  void _toggleMenu(MenuController controller) {
    if (controller.isOpen) {
      controller.close();
      return;
    }
    controller.open();
  }

  KeyEventResult _navigate(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.tab) {
      final shift = HardwareKeyboard.instance.isShiftPressed;
      _menuController.close();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final focus = FocusManager.instance.primaryFocus;
        if (shift) {
          focus?.previousFocus();
        } else {
          focus?.nextFocus();
        }
      });
      return KeyEventResult.handled;
    }
    final keys = widget.options.keys.toList();
    final current = keys.indexWhere((key) => _choices[key]?.hasFocus ?? false);
    final from = current < 0 ? keys.indexOf(widget.value) : current;
    final target = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowDown => (from + 1).clamp(0, keys.length - 1),
      LogicalKeyboardKey.arrowUp => (from - 1).clamp(0, keys.length - 1),
      LogicalKeyboardKey.home => 0,
      LogicalKeyboardKey.end => keys.length - 1,
      _ => null,
    };
    if (target == null) return KeyEventResult.ignored;
    _choices[keys[target]]?.requestFocus();
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final colors = Palette.of(context);
    final enabled = widget.onChanged != null;
    final highlighted = _hovered || _focused;
    final text = widget.options[widget.value]!;
    return MenuAnchor(
      controller: _menuController,
      childFocusNode: _trigger,
      onOpen: () => _choices[widget.value]?.requestFocus(),
      style: MenuStyle(
        padding: const WidgetStatePropertyAll(EdgeInsets.all(5)),
        backgroundColor: WidgetStatePropertyAll(colors.menu),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        shadowColor: WidgetStatePropertyAll(
          colors.dark ? const Color(0x66000000) : const Color(0x330c3132),
        ),
        elevation: const WidgetStatePropertyAll(7),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        ),
      ),
      alignmentOffset: const Offset(0, 6),
      menuChildren: [
        for (final entry in widget.options.entries)
          Focus(
            canRequestFocus: false,
            onKeyEvent: _navigate,
            child: MenuItemButton(
              focusNode: _choices.putIfAbsent(entry.key, FocusNode.new),
              onPressed: enabled ? () => widget.onChanged!(entry.key) : null,
              style: ButtonStyle(
                minimumSize: const WidgetStatePropertyAll(Size(136, 36)),
                maximumSize: const WidgetStatePropertyAll(Size(136, 36)),
                padding: const WidgetStatePropertyAll(
                  EdgeInsets.symmetric(horizontal: 10),
                ),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                backgroundColor: WidgetStateProperty.resolveWith((states) {
                  if (states.contains(WidgetState.hovered) ||
                      states.contains(WidgetState.focused) ||
                      states.contains(WidgetState.pressed)) {
                    return colors.accent.withValues(alpha: .10);
                  }
                  return Colors.transparent;
                }),
                overlayColor: const WidgetStatePropertyAll(Colors.transparent),
                shape: WidgetStatePropertyAll(
                  RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(9),
                  ),
                ),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      entry.value,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        height: 1.2,
                        fontWeight: widget.value == entry.key
                            ? FontWeight.w600
                            : FontWeight.w400,
                        color: widget.value == entry.key
                            ? colors.accent
                            : colors.ink,
                      ),
                    ),
                  ),
                  if (widget.value == entry.key)
                    Icon(Icons.check, size: 16, color: colors.accent),
                ],
              ),
            ),
          ),
      ],
      builder: (context, controller, child) => MouseRegion(
        onEnter: enabled ? (_) => setState(() => _hovered = true) : null,
        onExit: enabled ? (_) => setState(() => _hovered = false) : null,
        child: Shortcuts(
          shortcuts: const {
            SingleActivator(LogicalKeyboardKey.arrowDown): ActivateIntent(),
          },
          child: Semantics(
            label: widget.label,
            expanded: controller.isOpen,
            child: SizedBox(
              width: 146,
              height: 42,
              child: Opacity(
                opacity: enabled ? 1 : .58,
                child: TextButton(
                  focusNode: _trigger,
                  style: TextButton.styleFrom(
                    foregroundColor: highlighted && enabled
                        ? colors.accent
                        : colors.ink,
                    backgroundColor: highlighted && enabled
                        ? Color.alphaBlend(
                            colors.accent.withValues(alpha: .12),
                            colors.panel,
                          )
                        : colors.control,
                    disabledForegroundColor: colors.ink,
                    disabledBackgroundColor: colors.control,
                    overlayColor: Colors.transparent,
                    minimumSize: const Size(146, 42),
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(11),
                    ),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: enabled ? () => _toggleMenu(controller) : null,
                  child: SizedBox(
                    width: 118,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          text,
                          style: TextStyle(
                            fontSize: 14,
                            decoration: _focused && !controller.isOpen
                                ? TextDecoration.underline
                                : null,
                            decorationColor: colors.accent,
                          ),
                        ),
                        Icon(
                          controller.isOpen
                              ? Icons.keyboard_arrow_up
                              : Icons.keyboard_arrow_down,
                          size: 18,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
