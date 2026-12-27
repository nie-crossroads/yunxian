import 'package:material_ui/material_ui.dart';

import '../app/appearance.dart';

class MobileColors extends Palette {
  const MobileColors(super.dark);

  factory MobileColors.of(BuildContext context) =>
      MobileColors(Theme.of(context).brightness == Brightness.dark);

  Color get soft => muted;
  Color get jade => accent;
  Color get blue => upload;
  Color get sub => control;
  Color get paper => panel;
  Color get wash => Color(dark ? 0xff1b403f : 0xffe6f4f1);
  Color get danger => Color(dark ? 0xffff9d96 : 0xffb03c34);
  Color get raised => Color(dark ? 0xff29454b : 0xffffffff);

  @override
  ThemeData theme() {
    final scheme = ColorScheme.fromSeed(
      seedColor: jade,
      brightness: dark ? Brightness.dark : Brightness.light,
    ).copyWith(primary: jade, surface: paper, onSurface: ink);
    return ThemeData(
      colorScheme: scheme,
      scaffoldBackgroundColor: paper,
      dividerColor: line,
      dividerTheme: DividerThemeData(color: line, space: 1, thickness: 1),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: sub,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
      ),
    );
  }
}

double pagePadding(BuildContext context) {
  final width = MediaQuery.sizeOf(context).width;
  return width < 354 ? 15 : (width * .054).clamp(17, 25).toDouble();
}

class Glyph extends StatelessWidget {
  const Glyph(this.name, {super.key, this.color, this.size = 21});
  final String name;
  final Color? color;
  final double size;

  @override
  Widget build(BuildContext context) => Image.asset(
    'assets/mobile/$name.png',
    color: color ?? MobileColors.of(context).jade,
    width: size,
    height: size,
    excludeFromSemantics: true,
  );
}

class Brand extends StatelessWidget {
  const Brand({super.key});
  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    spacing: 9,
    children: [
      Image.asset(
        MobileColors.of(context).dark
            ? 'assets/mobile/sail_dark.png'
            : 'assets/mobile/sail.png',
        width: 32,
        height: 32,
        excludeFromSemantics: true,
      ),
      const Text(
        '云弦',
        style: TextStyle(
          fontSize: 21,
          fontWeight: FontWeight.w700,
          letterSpacing: 1.2,
        ),
      ),
    ],
  );
}

const appNames = ['Chrome', '微信', '哔哩哔哩', 'YouTube', '高德地图', '网易云音乐'];

class AppBadge extends StatelessWidget {
  const AppBadge(this.index, {super.key});
  final int index;
  @override
  Widget build(BuildContext context) => Image.asset(
    'assets/mobile/app$index.png',
    width: 34,
    height: 34,
    excludeFromSemantics: true,
  );
}

class Segments extends StatelessWidget {
  const Segments({
    super.key,
    required this.labels,
    required this.selected,
    required this.onChanged,
  });
  final List<String> labels;
  final int selected;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = MobileColors.of(context);
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: c.sub,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        spacing: 4,
        children: [
          for (final (i, label) in labels.indexed)
            Expanded(
              child: Semantics(
                button: true,
                selected: selected == i,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => onChanged(i),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 150),
                    constraints: const BoxConstraints(minHeight: 40),
                    padding: const EdgeInsets.symmetric(vertical: 5),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: selected == i ? c.raised : Colors.transparent,
                      borderRadius: BorderRadius.circular(10),
                      boxShadow: selected == i
                          ? const [
                              BoxShadow(
                                color: Color(0x15113335),
                                blurRadius: 6,
                                offset: Offset(0, 2),
                              ),
                            ]
                          : null,
                    ),
                    child: Text(
                      label,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 15,
                        color: i == selected ? c.jade : c.soft,
                        fontWeight: i == selected
                            ? FontWeight.w600
                            : FontWeight.w400,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class Note extends StatelessWidget {
  const Note(this.text, {super.key});
  final String text;
  @override
  Widget build(BuildContext context) => Text(
    text,
    style: TextStyle(
      fontSize: 13,
      height: 1.5,
      color: MobileColors.of(context).soft,
    ),
  );
}

class MobileSwitch extends StatelessWidget {
  const MobileSwitch(this.value, {super.key});
  final bool value;
  @override
  Widget build(BuildContext context) {
    final c = MobileColors.of(context);
    return AnimatedContainer(
      duration: const Duration(milliseconds: 180),
      alignment: value ? Alignment.centerRight : Alignment.centerLeft,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        color: value ? c.jade : Color(c.dark ? 0xff50676d : 0xff93a8ac),
      ),
      width: 45,
      height: 26,
      padding: const EdgeInsets.all(3),
      child: DecoratedBox(
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: value && c.dark ? const Color(0xff10332e) : Colors.white,
        ),
        child: const SizedBox.square(dimension: 20),
      ),
    );
  }
}

class MobileRow extends StatelessWidget {
  const MobileRow({
    super.key,
    required this.title,
    this.leading,
    this.subtitle,
    this.value,
    this.trailing,
    this.onTap,
    this.enabled = true,
    this.minHeight = 59,
    this.valueColor,
    this.arrow = true,
  });
  final String title;
  final Widget? leading, trailing;
  final String? subtitle, value;
  final VoidCallback? onTap;
  final bool enabled, arrow;
  final double minHeight;
  final Color? valueColor;

  @override
  Widget build(BuildContext context) {
    final c = MobileColors.of(context);
    final narrow = MediaQuery.sizeOf(context).width < 354;
    final toggle = trailing;
    return MergeSemantics(
      child: Semantics(
        button: toggle is! MobileSwitch && onTap != null,
        toggled: toggle is MobileSwitch ? toggle.value : null,
        enabled: enabled,
        child: Opacity(
          opacity: enabled ? 1 : .54,
          child: InkWell(
            onTap: enabled ? onTap : null,
            child: Container(
              constraints: BoxConstraints(minHeight: minHeight),
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: LayoutBuilder(
                builder: (context, box) => Row(
                  spacing: narrow ? 9 : 12,
                  children: [
                    ?leading,
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        spacing: 3,
                        children: [
                          Text(
                            title,
                            style: TextStyle(
                              fontSize: narrow ? 14 : 15,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                          if (subtitle != null) Note(subtitle!),
                        ],
                      ),
                    ),
                    if (trailing != null)
                      trailing!
                    else if (value != null || arrow)
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: box.maxWidth * .54,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          spacing: 3,
                          children: [
                            if (value != null)
                              Flexible(
                                child: Text(
                                  value!,
                                  textAlign: TextAlign.end,
                                  style: TextStyle(
                                    fontSize: narrow ? 12.7 : 13.8,
                                    color: enabled
                                        ? valueColor ?? c.soft
                                        : c.soft,
                                  ),
                                ),
                              ),
                            if (arrow)
                              Icon(
                                Icons.chevron_right,
                                color: c.soft,
                                size: 19,
                              ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class SheetAction extends StatelessWidget {
  const SheetAction(
    this.label,
    this.onTap, {
    super.key,
    this.secondary = false,
    this.danger = false,
  });
  final String label;
  final VoidCallback? onTap;
  final bool secondary, danger;
  @override
  Widget build(BuildContext context) {
    final c = MobileColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: FilledButton(
        style: FilledButton.styleFrom(
          minimumSize: const Size(double.infinity, 48),
          backgroundColor: secondary
              ? c.sub
              : danger
              ? const Color(0xffac3c34)
              : c.jade,
          foregroundColor: secondary
              ? (danger ? c.danger : c.ink)
              : c.dark && !danger
              ? const Color(0xff092721)
              : Colors.white,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
          textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
        onPressed: onTap,
        child: Text(label),
      ),
    );
  }
}

void notice(BuildContext context, String text) {
  ScaffoldMessenger.of(context)
    ..removeCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        duration: const Duration(milliseconds: 1900),
        content: Text(text, textAlign: TextAlign.center),
      ),
    );
}

Future<T?> mobileSheet<T>(
  BuildContext context,
  String title,
  WidgetBuilder builder,
) {
  ScaffoldMessenger.of(context).removeCurrentSnackBar();
  final nested = ModalRoute.of(context)?.isFirst == false;
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: MobileColors.of(context).paper,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(26)),
    ),
    builder: (context) {
      final c = MobileColors.of(context);
      return Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: SafeArea(
          top: false,
          minimum: EdgeInsets.fromLTRB(
            pagePadding(context),
            0,
            pagePadding(context),
            18,
          ),
          child: LayoutBuilder(
            builder: (context, constraints) {
              // On a landscape phone the IME can leave less than one header.
              final compact = constraints.maxHeight < 150;
              final body = SizedBox(
                width: double.infinity,
                child: Builder(builder: builder),
              );
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (!compact) ...[
                    Container(
                      width: 36,
                      height: 4,
                      margin: const EdgeInsets.only(top: 10),
                      decoration: BoxDecoration(
                        color: c.line,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                    ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 60),
                      child: Row(
                        children: [
                          if (nested)
                            IconButton(
                              tooltip: '返回',
                              onPressed: () => Navigator.pop(context),
                              icon: const Icon(Icons.chevron_left),
                            ),
                          Expanded(
                            child: Text(
                              title,
                              style: const TextStyle(
                                fontSize: 18.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          IconButton.filledTonal(
                            tooltip: '关闭',
                            style: IconButton.styleFrom(
                              backgroundColor: c.sub,
                              foregroundColor: c.soft,
                            ),
                            onPressed: () => Navigator.popUntil(
                              context,
                              (route) => route.isFirst,
                            ),
                            icon: const Icon(Icons.close, size: 21),
                          ),
                        ],
                      ),
                    ),
                  ],
                  Flexible(child: SingleChildScrollView(child: body)),
                ],
              );
            },
          ),
        ),
      );
    },
  );
}
