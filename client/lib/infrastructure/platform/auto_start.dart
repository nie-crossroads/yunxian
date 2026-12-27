import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'windows_registry.dart';

/// Injected in main. Null in demo mode and tests that do not override it.
final autoStartRegistrationProvider = Provider<AutoStartRegistration?>(
  (ref) => null,
);

/// Per-user Windows startup key. Writing here affects only the current user
/// and needs no administrator rights.
const String windowsRunKey = r'Software\Microsoft\Windows\CurrentVersion\Run';
const String yunxianAutoStartValue = 'Yunxian';
const String autoStartArgument = '--autostart';

/// Registers or removes the current executable from the user's startup key.
/// The registry entry is the source of truth for the settings switch.
class AutoStartRegistration {
  AutoStartRegistration({
    required this.registry,
    required this.executablePath,
    this.valueName = yunxianAutoStartValue,
  });

  final RegistryStore registry;
  final String executablePath;
  final String valueName;

  String get command {
    final path = executablePath.replaceAll('"', '');
    return '"$path" $autoStartArgument';
  }

  bool get isEnabled {
    final value = registry.read(windowsRunKey, valueName);
    return value != null &&
        value.value is String &&
        (value.value as String).trim().toLowerCase() == command.toLowerCase();
  }

  bool setEnabled(bool enabled) {
    if (enabled) {
      registry.ensureKey(windowsRunKey);
      registry.write(windowsRunKey, valueName, RegistryValue.string(command));
    } else if (isEnabled) {
      // Another installation may have replaced this value since the switch
      // was rendered. Only remove this executable's own startup command.
      registry.delete(windowsRunKey, valueName);
    }
    return isEnabled == enabled;
  }
}
