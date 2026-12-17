import 'dart:async';
import 'package:crypto/crypto.dart';

String digest(List<int> der) => sha256.convert(der).toString();
String shortCode(String fingerprint) => [
  for (int i = 0; i < 16; i += 4) fingerprint.substring(i, i + 4).toUpperCase(),
].join(' ');

class FlowControl {
  Completer<void>? gate;
  bool cancelled = false;
  void Function()? onCancel;
  bool get paused => gate != null;
  void toggle() {
    if (paused) {
      gate!.complete();
      gate = null;
    } else {
      gate = Completer<void>();
    }
  }

  void cancel() {
    cancelled = true;
    onCancel?.call();
    if (paused) toggle();
  }

  Future<void> check() async {
    while (paused) {
      await gate!.future;
    }
    if (cancelled) throw Exception('Transfer cancelled');
  }
}
