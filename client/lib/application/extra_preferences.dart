import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

final loginLaunchProvider = Provider<bool>((ref) => false);
final preferencesProvider = Provider<SharedPreferences?>((ref) => null);
final preferencesUnavailableProvider = Provider<bool>((ref) => false);

final extrasProvider = NotifierProvider<ExtraPreferences, ExtraOptions>(
  ExtraPreferences.new,
);

const bytesPerGB = 1000000000;
const maxQuotaGB = 1000000;

class ExtraOptions {
  const ExtraOptions({this.autoConnect = false, this.quotaGB = 0});
  final bool autoConnect;
  final int quotaGB;
}

class ExtraPreferences extends Notifier<ExtraOptions> {
  @override
  ExtraOptions build() {
    final preferences = ref.watch(preferencesProvider);
    final quota = preferences?.get('monthlyQuotaGB');
    return ExtraOptions(
      autoConnect: preferences?.get('loginAutoConnect') == true,
      quotaGB: quota is int && quota > 0 && quota <= maxQuotaGB ? quota : 0,
    );
  }

  Future<bool> setAutoConnect(bool value) async {
    try {
      if (await ref
              .read(preferencesProvider)
              ?.setBool('loginAutoConnect', value) !=
          true) {
        return false;
      }
      if (!ref.mounted) return false;
      state = ExtraOptions(autoConnect: value, quotaGB: state.quotaGB);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> setQuota(int value) async {
    if (value < 0 || value > maxQuotaGB) return false;
    try {
      if (await ref
              .read(preferencesProvider)
              ?.setInt('monthlyQuotaGB', value) !=
          true) {
        return false;
      }
      if (!ref.mounted) return false;
      state = ExtraOptions(autoConnect: state.autoConnect, quotaGB: value);
      return true;
    } catch (_) {
      return false;
    }
  }
}
