import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';

/// Asks iOS for a little time to finish work after the app leaves the
/// screen. Without it the app is suspended within a second or two, and a
/// sync that just started is frozen until the next open. Elsewhere it just
/// runs the work.
abstract final class BackgroundTime {
  static const _channel = MethodChannel('juno/background');

  static Future<void> run(Future<void> Function() work, {Duration limit = const Duration(seconds: 25)}) async {
    final ios = Platform.isIOS && !Platform.environment.containsKey('FLUTTER_TEST');
    if (ios) await _call('begin');
    try {
      await work().timeout(limit);
    } on Object {
      // Whatever didn't finish is retried on the next open.
    } finally {
      if (ios) await _call('end');
    }
  }

  static Future<void> _call(String method) async {
    try {
      await _channel.invokeMethod<void>(method);
    } on Object {
      // An older build without the channel: carry on without the extra time.
    }
  }
}
