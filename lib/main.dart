import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:juno/app/app.dart';
import 'package:juno/core/db/database.dart';
import 'package:juno/core/dev_guard.dart';
import 'package:juno/core/providers.dart';
import 'package:juno/core/sync/sync_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // A debug build on a dev database keeps its own settings, and so its own
  // sync session, apart from the real app's (see DevGuard). Must come
  // before anything reads preferences.
  if (DevGuard.prefsPrefix case final prefix?) SharedPreferences.setPrefix(prefix);
  if (DevGuard.isDebugBuild) {
    debugPrint(
      'Juno debug build: database "${DevGuard.dbName}", sync ${syncAllowed ? 'allowed' : 'off'} '
      '(--dart-define=JUNO_DB=… / JUNO_DEV_SYNC=true to change)',
    );
  }
  final prefs = await SharedPreferences.getInstance();
  final db = AppDatabase();
  await SyncEngine.initialize();

  runApp(
    ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(db),
        prefsProvider.overrideWithValue(prefs),
      ],
      child: const JunoApp(),
    ),
  );
}
