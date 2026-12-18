import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../application/session_controller.dart';
import '../domain/session.dart';
import 'controls.dart';

class ModeSelector extends ConsumerWidget {
  const ModeSelector({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Segments(
      values: RouteMode.values,
      active: ref.watch(sessionProvider.select((state) => state.mode)),
      label: (mode) => mode.label,
      expand: MediaQuery.sizeOf(context).width <= 660,
      onChanged: (mode) =>
          ref.read(sessionProvider.notifier).select(mode: mode),
    );
  }
}
