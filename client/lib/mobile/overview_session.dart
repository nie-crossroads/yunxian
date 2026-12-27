import 'package:flutter/foundation.dart';

/// Presentation shared by the explicitly selected demo and the Android tunnel.
abstract class OverviewSession extends ChangeNotifier {
  bool get connected;
  bool get idle;
  String get status;
  ValueNotifier<int> get seconds;
  List<double> get download;
  List<double> get upload;
  String get volume;
  void setVisible(bool visible);

  @override
  void dispose() {
    seconds.dispose();
    super.dispose();
  }
}
