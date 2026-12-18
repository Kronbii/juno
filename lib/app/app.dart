import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:juno/app/router.dart';
import 'package:juno/core/db/backups.dart';
import 'package:juno/core/db/category_restructure.dart';
import 'package:juno/core/db/housekeeping.dart';
import 'package:juno/core/deeplink/deep_link_handler.dart';
import 'package:juno/core/ios/intent_inbox.dart';
import 'package:juno/core/lock/app_lock.dart';
import 'package:juno/core/notify/reminder_runner.dart';
import 'package:juno/core/platform/background_time.dart';
import 'package:juno/core/providers.dart';
import 'package:juno/core/sync/sync_engine.dart';
import 'package:juno/core/toast.dart';
import 'package:juno/core/ui/ui.dart';
import 'package:juno/features/onboarding/onboarding_screen.dart';
import 'package:juno/features/plan/recurrence.dart';
import 'package:juno/features/settings/ai_screen.dart' show aiAssistProvider;
import 'package:juno/features/smart/categorizer.dart';

class JunoApp extends ConsumerStatefulWidget {
  const JunoApp({super.key});

  @override
  ConsumerState<JunoApp> createState() => _JunoAppState();
}

class _JunoAppState extends ConsumerState<JunoApp> with WidgetsBindingObserver {
  /// While the app is in front, a quiet sync every few minutes: a desktop
  /// window that stays focused for hours otherwise only pulled the phone's
  /// changes after its own next save.
  Timer? _pull;
  bool _inFront = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _onForeground();
    WidgetsBinding.instance.addPostFrameCallback((_) => _maybeOnboard());
    _pull = Timer.periodic(const Duration(minutes: 10), (_) {
      if (_inFront && !_foregroundRunning) ref.read(syncEngineProvider.notifier).syncNow();
    });
  }

  @override
  void dispose() {
    _pull?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  bool _flushing = false;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _inFront = state == AppLifecycleState.resumed;
    if ((state == AppLifecycleState.hidden || state == AppLifecycleState.paused) && !_flushing) {
      // Leaving the screen: push what's waiting now, with a little time
      // from iOS to finish, instead of on the next open.
      _flushing = true;
      unawaited(
        BackgroundTime.run(() => ref.read(syncEngineProvider.notifier).flush()).whenComplete(() => _flushing = false),
      );
    }
    if (state == AppLifecycleState.resumed) {
      // Back after a while: the date may have moved on — if it did, the
      // new-day listener below does the foreground work.
      final before = ref.read(todayProvider);
      ref.read(todayProvider.notifier).refresh();
      if (ref.read(todayProvider) == before) _onForeground();
    }
  }

  /// First launch on a fresh device: a short welcome. Skipped when there is
  /// already data (a reinstall that synced, or the sample data).
  Future<void> _maybeOnboard() async {
    final prefs = ref.read(prefsProvider);
    if (prefs.getBool(OnboardingScreen.doneKey) ?? false) return;
    final any = await ref.read(databaseProvider).customSelect('SELECT COUNT(*) AS n FROM transactions').getSingle();
    if (any.read<int>('n') > 0) {
      await prefs.setBool(OnboardingScreen.doneKey, true);
      return;
    }
    final nav = rootNavigatorKey.currentState;
    if (nav == null) return;
    await nav.push(MaterialPageRoute<void>(fullscreenDialog: true, builder: (_) => const OnboardingScreen()));
  }

  bool _foregroundRunning = false;
  bool _foregroundAgain = false;

  /// Launch, resume and a new day: one run at a time — a resume that also
  /// changes the date asks twice, and two inbox drains would collide. A
  /// request while running queues one more run.
  Future<void> _onForeground() async {
    if (_foregroundRunning) {
      _foregroundAgain = true;
      return;
    }
    _foregroundRunning = true;
    try {
      do {
        _foregroundAgain = false;
        await _foregroundOnce();
      } while (_foregroundAgain && mounted);
    } finally {
      _foregroundRunning = false;
    }
  }

  /// Runs one foreground step; a failure is logged and the rest carry on.
  /// (One bad inbox item used to stop the sync and every chore after it.)
  Future<void> _step(String name, Future<void> Function() work) async {
    try {
      await work();
    } on Object catch (e, st) {
      debugPrint('Foreground step "$name" failed: $e\n$st');
    }
  }

  /// Phone entries first, then catch up with other devices, then post due
  /// recurring entries from the latest copy of each rule (a phone opened
  /// after weeks doesn't post bills deleted or changed elsewhere), then the
  /// chores. Each step stands alone.
  Future<void> _foregroundOnce() async {
    final db = ref.read(databaseProvider);
    final sync = ref.read(syncEngineProvider.notifier);
    // Once: two scopes and the new lists, after a labelled backup.
    await _step('categories', () async {
      if (!await needsRestructure(db)) return;
      if (!Platform.environment.containsKey('FLUTTER_TEST')) await Backups(db).snapshot(label: 'before-categories');
      final r = await restructureCategories(db);
      if (r != null && r.entriesMoved + r.categoriesRenamed + r.categoriesCreated > 0) {
        showToast('Categories updated to your new lists. A backup from before is in Settings → Backups.');
      }
    });
    // Entries logged from Siri/Shortcuts/Back Tap while Juno was closed.
    await _step('inbox', () async {
      final imported = await IntentInbox.drain(db);
      if (imported > 0) showToast('Added $imported entr${imported == 1 ? 'y' : 'ies'} logged from Shortcuts');
    });
    await _step('sync', sync.syncNow);
    await _step('catalog', () => IntentInbox.publishCatalog(db));
    await _step('recurring', () async {
      if (await materializeRecurring(db) > 0) await sync.syncNow();
    });
    await _step(
      'filing',
      () => fileQuickEntries(db, ledger: ref.read(ledgerProvider), ai: ref.read(aiAssistProvider)),
    );
    if (!Platform.environment.containsKey('FLUTTER_TEST')) {
      await _step('backup', () => Backups(db).snapshotIfDue());
    }
    await _step('housekeeping', () => Housekeeping.runIfDue(db, ref.read(prefsProvider)));
    await _step('reminders', () => ref.read(reminderRunnerProvider.notifier).run());
  }

  @override
  Widget build(BuildContext context) {
    // A new day with the app open (midnight on a desktop left running):
    // post the day's bills and re-plan reminders, as on launch.
    ref.listen(todayProvider, (before, now) {
      if (before != null && before != now) _onForeground();
    });
    final mode = ref.watch(themeModeProvider);
    return MaterialApp.router(
      title: 'Juno',
      debugShowCheckedModeBanner: false,
      theme: JTheme.light(),
      darkTheme: JTheme.dark(),
      themeMode: mode,
      routerConfig: router,
      scaffoldMessengerKey: scaffoldMessengerKey,
      builder: (context, child) {
        final c = context.jc;
        return AnnotatedRegion<SystemUiOverlayStyle>(
          value: JTheme.overlay(c),
          child: JCursor(
            child: LockGate(child: DeepLinkHandler(child: child!)),
          ),
        );
      },
    );
  }
}
