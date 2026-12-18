import 'package:material_ui/material_ui.dart';

class Palette {
  const Palette(this.dark);
  factory Palette.of(BuildContext context) =>
      Palette(Theme.of(context).brightness == Brightness.dark);

  final bool dark;
  Color get outer => Color(dark ? 0xff0a191f : 0xffe9f0f1);
  Color get panel => Color(dark ? 0xff13282e : 0xffffffff);
  Color get ink => Color(dark ? 0xffedfffd : 0xff142f34);
  Color get muted => Color(dark ? 0xffacc1c6 : 0xff567076);
  Color get accent => Color(dark ? 0xff58d5bd : 0xff08786e);
  Color get upload => Color(dark ? 0xff86b1ff : 0xff497fdc);
  Color get line => Color(dark ? 0xff294147 : 0xffdbe7e6);
  Color get control => Color(dark ? 0xff0d2026 : 0xfff0f5f5);
  Color get menu => Color(dark ? 0xff203b41 : 0xffffffff);

  ThemeData theme() {
    final brightness = dark ? Brightness.dark : Brightness.light;
    final scheme = ColorScheme.fromSeed(
      seedColor: accent,
      brightness: brightness,
    ).copyWith(primary: accent, surface: panel, onSurface: ink);
    return ThemeData(
      brightness: brightness,
      colorScheme: scheme,
      fontFamily: 'Segoe UI',
      fontFamilyFallback: const ['Microsoft YaHei UI'],
      scaffoldBackgroundColor: outer,
      dividerColor: line,
    );
  }
}
