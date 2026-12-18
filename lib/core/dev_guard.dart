import 'package:flutter/foundation.dart';

/// Keeps debug builds away from real data.
///
/// `flutter run` used to open the same database file and the same
/// preferences (which hold the sync session) as the installed app, so trying
/// a branch could edit — and sync — the real ledger. Now a debug build opens
/// `juno-dev` and doesn't sync unless asked:
///
///   `--dart-define=JUNO_DB=<name>`        open another database (`juno` = the real one)
///   `--dart-define=JUNO_DEV_SYNC=true`    let a debug build sync
///
/// Release and profile builds are unchanged.
abstract final class DevGuard {
  static const realDbName = 'juno';
  static const devDbName = 'juno-dev';

  /// Preferences prefix for debug builds on a dev database: their settings,
  /// and so their sync session, are kept apart from the real app's. It must
  /// not start with the default `flutter.`, or the real app would load them.
  static const devPrefsPrefix = 'juno-dev.';

  static const _dbDefine = String.fromEnvironment('JUNO_DB');
  static const _devSyncDefine = bool.fromEnvironment('JUNO_DEV_SYNC');

  /// Tests stand in for the build: null means the real build mode / define.
  @visibleForTesting
  static bool? debugBuildOverride;
  @visibleForTesting
  static String? dbDefineOverride;
  @visibleForTesting
  static bool? devSyncOverride;

  /// Puts every override back (tests' tearDown).
  @visibleForTesting
  static void reset() {
    debugBuildOverride = null;
    dbDefineOverride = null;
    devSyncOverride = null;
  }

  static bool get isDebugBuild => debugBuildOverride ?? kDebugMode;

  /// The database to open: `JUNO_DB` when given, else `juno-dev` in debug
  /// builds and `juno` otherwise.
  static String get dbName {
    final asked = dbDefineOverride ?? _dbDefine;
    if (asked.isNotEmpty) return asked;
    return isDebugBuild ? devDbName : realDbName;
  }

  /// Whether this build is on the real database.
  static bool get onRealData => dbName == realDbName;

  /// The preferences prefix to set before anything reads preferences, or
  /// null to keep the default (release builds, or a debug build explicitly
  /// pointed at the real database with `JUNO_DB=juno`).
  static String? get prefsPrefix => isDebugBuild && !onRealData ? devPrefsPrefix : null;
}

/// Whether this build may sync: always outside debug builds; in a debug
/// build only with `--dart-define=JUNO_DEV_SYNC=true`.
bool get syncAllowed => !DevGuard.isDebugBuild || (DevGuard.devSyncOverride ?? DevGuard._devSyncDefine);
