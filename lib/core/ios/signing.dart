import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

/// When this iPhone install stops opening. Juno is signed with a free Apple
/// ID, which lasts seven days from each install; the profile embedded in
/// the app says exactly when. Null elsewhere, or when it can't be read.
Future<DateTime?> readAppExpiry({String? bundlePath}) async {
  try {
    final dir = bundlePath ?? File(Platform.resolvedExecutable).parent.path;
    final file = File('$dir/embedded.mobileprovision');
    if (!file.existsSync()) return null;
    return parseProfileExpiry(latin1.decode(await file.readAsBytes()));
  } on Object {
    return null;
  }
}

/// The ExpirationDate in a provisioning profile (a signed plist, readable
/// as text between the signature bytes).
DateTime? parseProfileExpiry(String profile) {
  final m = RegExp(r'<key>ExpirationDate</key>\s*<date>([^<]+)</date>').firstMatch(profile);
  return m == null ? null : DateTime.tryParse(m.group(1)!.trim());
}

final appExpiryProvider = FutureProvider<DateTime?>((ref) async {
  if (!Platform.isIOS || Platform.environment.containsKey('FLUTTER_TEST')) return null;
  return readAppExpiry();
});
