import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:clock/clock.dart';
import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:home_widget/home_widget.dart';
import 'package:juno/core/ai/assist.dart';
import 'package:juno/core/attachments/attachment_store.dart';
import 'package:juno/core/db/category_restructure.dart';
import 'package:juno/core/db/database.dart';
import 'package:juno/core/db/ledger.dart';
import 'package:juno/core/db/seed.dart';
import 'package:juno/core/dev_guard.dart';
import 'package:juno/core/ios/intent_inbox.dart';
import 'package:juno/core/money.dart';
import 'package:juno/core/providers.dart';
import 'package:juno/core/sync/server_inbox.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// Supabase project, passed at build time:
/// `flutter run --dart-define=SUPABASE_URL=… --dart-define=SUPABASE_ANON_KEY=…`
/// (or `--dart-define-from-file=supabase.json`). Without them Juno runs
/// local-only and the sync UI says so.
const _url = String.fromEnvironment('SUPABASE_URL');
const _anonKey = String.fromEnvironment('SUPABASE_ANON_KEY');

/// Juno's AI relay on the same Supabase project: the `ai` edge function,
/// called with the signed-in session.
class SupabaseAiCloud implements AiCloud {
  const SupabaseAiCloud();

  GoTrueClient get _auth => Supabase.instance.client.auth;

  @override
  bool get available => SyncEngine.configured && _auth.currentUser != null;

  @override
  Future<(Uri, Map<String, String>)?> endpoint() async {
    if (!available) return null;
    var session = _auth.currentSession;
    if (session == null) return null;
    if (session.isExpired) session = (await _auth.refreshSession()).session;
    if (session == null) return null;
    return (
      Uri.parse('$_url/functions/v1/ai'),
      {'Authorization': 'Bearer ${session.accessToken}', 'apikey': _anonKey},
    );
  }
}

enum SyncPhase { disabled, signedOut, idle, syncing, error }

class SyncStatus {
  const SyncStatus(this.phase, {this.lastSynced, this.message, this.email});

  final SyncPhase phase;
  final DateTime? lastSynced;
  final String? message;
  final String? email;

  SyncStatus copyWith({SyncPhase? phase, DateTime? lastSynced, String? message, String? email}) => SyncStatus(
    phase ?? this.phase,
    lastSynced: lastSynced ?? this.lastSynced,
    message: message,
    email: email ?? this.email,
  );
}

/// Abstracts the server so the merge logic can be tested without Supabase.
abstract class SyncRemote {
  String? get userId;

  /// Writes [rows]. With [keepExisting], a row the server already has is
  /// left as it is (insert-only), whatever its timestamps.
  Future<void> upsert(String table, List<Map<String, dynamic>> rows, {bool keepExisting = false});

  /// Rows changed on the server after [cursor], ordered by
  /// (server_updated_at, id), at most [limit]. Keyset paging on the pair:
  /// many rows share one server timestamp (Postgres now() is per
  /// transaction), so paging on the timestamp alone skips rows.
  Future<List<Map<String, dynamic>>> changedSince(String table, SyncCursor? cursor, int limit);
}

/// Position in a table's change feed.
class SyncCursor {
  const SyncCursor(this.at, this.id);

  /// Stored as `at|id`. A bare timestamp (older builds) resumes with id ''
  /// — every id sorts after it, so nothing at that timestamp is skipped.
  factory SyncCursor.parse(String s) {
    final i = s.lastIndexOf('|');
    return i < 0 ? SyncCursor(s, '') : SyncCursor(s.substring(0, i), s.substring(i + 1));
  }

  final String at;
  final String id;

  /// Postgres returns `…123456+00:00`; a `+` inside a PostgREST filter is
  /// read as a space, which silently breaks the equality branch of the
  /// keyset query. UTC `…Z` keeps microsecond precision with no `+`.
  static String normalize(String ts) => DateTime.parse(ts).toUtc().toIso8601String();

  @override
  String toString() => '$at|$id';

  /// Whether a row at ([rowAt], [rowId]) comes after this cursor.
  bool before(String rowAt, String rowId) {
    final a = DateTime.parse(rowAt).toUtc();
    final c = DateTime.parse(at).toUtc();
    return a.isAfter(c) || (a.isAtSameMomentAs(c) && rowId.compareTo(id) > 0);
  }
}

class SupabaseRemote implements SyncRemote {
  SupabaseRemote([this._client]);

  final SupabaseClient? _client;
  SupabaseClient get _c => _client ?? Supabase.instance.client;

  @override
  String? get userId => _c.auth.currentUser?.id;

  @override
  Future<void> upsert(String table, List<Map<String, dynamic>> rows, {bool keepExisting = false}) =>
      _c.from(table).upsert(rows, onConflict: 'user_id,id', ignoreDuplicates: keepExisting);

  @override
  Future<List<Map<String, dynamic>>> changedSince(String table, SyncCursor? cursor, int limit) async {
    var q = _c.from(table).select();
    if (cursor != null) {
      final at = '"${SyncCursor.normalize(cursor.at)}"';
      q = cursor.id.isEmpty
          ? q.gte('server_updated_at', SyncCursor.normalize(cursor.at))
          : q.or('server_updated_at.gt.$at,and(server_updated_at.eq.$at,id.gt.${cursor.id})');
    }
    // postgrest-dart's order() defaults to DESCENDING; the cursor needs
    // oldest-first, so both keys are explicit.
    final res = await q.order('server_updated_at', ascending: true).order('id', ascending: true).limit(limit);
    return List<Map<String, dynamic>>.from(res);
  }
}

/// Local-first sync: every table is pushed (dirty rows) then pulled
/// (server changes since the last cursor). Conflicts resolve last-write-wins
/// on the row's `updated_at`; deletes are soft so they travel like edits.
/// The device holds another account's data.
class AccountMismatch implements Exception {
  const AccountMismatch();

  @override
  String toString() =>
      'This device holds another account’s data. Sign in with that account, or reset local data to switch.';
}

class SyncCore {
  SyncCore(this.db, this.remote);

  final AppDatabase db;
  final SyncRemote remote;

  static const tables = [
    'accounts',
    'categories',
    'transactions',
    'budgets',
    'goals',
    'goal_contributions',
    'recurring_rules',
    'import_batches',
    'currency_rates',
    'attachments',
  ];

  static const _batch = 500;

  /// How long one request may take. A request left hanging (a laptop that
  /// slept mid-sync, a Wi-Fi switch) used to keep the engine "syncing" until
  /// the app was restarted; now it fails, and the next run retries it.
  static Duration callTimeout = const Duration(seconds: 30);

  /// The first thing that went wrong this run, for the status line.
  Object? firstError;

  void _failed(Object e) {
    failures++;
    firstError ??= e;
  }

  TableInfo<Table, dynamic> _table(String name) => db.allTables.firstWhere((t) => t.actualTableName == name);

  /// Rows (or whole tables) that failed this run. They stay dirty or keep
  /// their cursor, so the next run retries them; everything else proceeds.
  int failures = 0;

  /// Rows this run repaired locally (phantom bills, healed splits, entries
  /// put back in a category of their own scope).
  int repaired = 0;

  /// How far each pull re-reads behind its cursor. server_updated_at is the
  /// *start* of the writing transaction, so a long push can commit rows
  /// stamped earlier than ones another device already pulled. Re-reading a
  /// short window catches them; merging is idempotent.
  static const overlap = Duration(minutes: 2);

  static const ownerKey = 'owner_uid';

  /// Sync writes rows with raw SQL, which live queries don't see by
  /// themselves. Without this the badge said "1 waiting to sync" long after
  /// the entry was up, and pulled entries stayed off screen until something
  /// else changed.
  void _wrote(String table) => db.markTablesUpdated([_table(table)]);

  Future<void> run() async {
    final uid = remote.userId;
    if (uid == null) return;
    // A device's rows belong to one account. Syncing them into another
    // would leak them there and leave the other account's data unpulled.
    final owner = await db.meta(ownerKey);
    if (owner != null && owner != uid) throw const AccountMismatch();
    if (owner == null) await db.setMeta(ownerKey, uid);

    for (final t in tables) {
      try {
        await push(t, uid);
      } on Object catch (e) {
        _failed(e);
      }
    }
    for (final t in tables) {
      try {
        await pull(t);
      } on Object catch (e) {
        _failed(e);
      }
    }
    // Repairs made while pulling (phantom bills withdrawn, splits healed)
    // go out now, so the other device doesn't pull the broken copy first.
    await healSplits();
    // An older app version can still file a personal entry in Rent.
    final conformed = await conformCategories(db);
    repaired += conformed;
    for (final t in [
      if (repaired > 0) 'transactions',
      if (conformed > 0) ...['recurring_rules', 'budgets'],
    ]) {
      try {
        await push(t, uid);
      } on Object catch (e) {
        _failed(e);
      }
    }
  }

  /// Whether [v] is the stamp automatic postings carry (`seedStamp`, 2000).
  static bool _autoStamp(Object? v) => v != null && DateTime.parse(v.toString()).toUtc().isBefore(DateTime.utc(2001));

  /// A bill stopped on another device (deleted, paused or ended) while this
  /// one was offline and kept posting it from its old copy: those postings
  /// never happened. Only untouched automatic postings (still carrying the
  /// posting stamp) dated after the stop are taken back; anything the user
  /// edited stays.
  Future<void> _withdrawPhantoms(Map<String, dynamic> rule) async {
    final deleted = rule['deleted_at'] != null;
    final paused = rule['active'] == false || rule['active'] == 0;
    final end = rule['end_date'] as String?;
    if (!deleted && !paused && end == null) return;
    final stoppedOn = Day.of(DateTime.parse(rule['updated_at'].toString()).toLocal());
    final cutoff = deleted || paused ? stoppedOn : end!;
    final now = clock.now().toUtc().toIso8601String();
    await db.customStatement(
      'UPDATE transactions SET deleted_at = ?, updated_at = ?, dirty = 1 '
      'WHERE recurring_id = ? AND deleted_at IS NULL AND occurred_on > ? '
      "AND julianday(updated_at) < julianday('2001-01-01')",
      [now, now, rule['id'], cutoff],
    );
    final n = (await db.customSelect('SELECT changes() AS n').getSingle()).read<int>('n');
    repaired += n;
    if (n > 0) _wrote('transactions');
  }

  /// Splits whose original entry came back from a device that hadn't seen
  /// the split (its full old row replaced the first part): the money would
  /// count twice. The first part is restored as the rest of that entry — its
  /// latest amount less the other parts — so the total is what was last
  /// entered and the split holds. (A split's group is its original's id.)
  Future<void> healSplits() async {
    final broken = await db.customSelect('''
      SELECT r.id AS id, r.amount_cents AS amount, r.base_cents AS base, r.updated_at AS at,
        (SELECT SUM(o.amount_cents) FROM transactions o
          WHERE o.split_group = r.id AND o.id <> r.id AND o.deleted_at IS NULL) AS others,
        (SELECT SUM(o.base_cents) FROM transactions o
          WHERE o.split_group = r.id AND o.id <> r.id AND o.deleted_at IS NULL) AS other_base
      FROM transactions r
      WHERE r.deleted_at IS NULL AND (r.split_group IS NULL OR r.split_group <> r.id)
        AND EXISTS (SELECT 1 FROM transactions o WHERE o.split_group = r.id AND o.id <> r.id AND o.deleted_at IS NULL)
    ''').get();
    for (final b in broken) {
      final rest = b.read<int>('amount') - (b.readNullable<int>('others') ?? 0);
      if (rest <= 0) continue;
      final base = b.readNullable<int>('base');
      final restBase = base == null ? null : base - (b.readNullable<int>('other_base') ?? 0);
      // Stamped after the copy it fixes, whatever this device's clock says.
      final prev = DateTime.parse(b.read<String>('at')).toUtc();
      final now = clock.now().toUtc();
      final at = now.isAfter(prev) ? now : prev.add(const Duration(milliseconds: 1));
      await db.customStatement(
        'UPDATE transactions SET split_group = id, amount_cents = ?, base_cents = ?, updated_at = ?, dirty = 1 '
        'WHERE id = ?',
        [rest, restBase, at.toIso8601String(), b.read<String>('id')],
      );
      repaired++;
      _wrote('transactions');
    }
  }

  Future<void> push(String name, String uid) async {
    final info = _table(name);
    final cols = {for (final c in info.$columns) c.name: c};
    final failed = <String>{};
    while (true) {
      final skip = failed.isEmpty ? '' : 'AND id NOT IN (${List.filled(failed.length, '?').join(',')})';
      final rows = await db
          .customSelect(
            'SELECT * FROM $name WHERE dirty = 1 $skip LIMIT $_batch',
            variables: [for (final id in failed) Variable.withString(id)],
          )
          .get();
      if (rows.isEmpty) return;
      Map<String, dynamic> toRemote(QueryRow r) => {
        for (final e in r.data.entries)
          if (e.key != 'dirty') e.key: _toRemote(cols[e.key], e.value),
        'user_id': uid,
      };

      // An untouched automatic posting of a recurring bill is insert-only: if
      // the server already has that occurrence (posted by another device,
      // perhaps from a newer version of the rule), this device's copy —
      // maybe made offline from an old copy of the rule — mustn't replace it.
      bool auto(QueryRow r) =>
          name == 'transactions' && r.data['recurring_id'] != null && _autoStamp(r.data['updated_at']);
      Future<void> send(List<QueryRow> batch) async {
        final plain = [
          for (final r in batch)
            if (!auto(r)) toRemote(r),
        ];
        final posted = [
          for (final r in batch)
            if (auto(r)) toRemote(r),
        ];
        if (plain.isNotEmpty) await remote.upsert(name, plain).timeout(callTimeout);
        if (posted.isNotEmpty) await remote.upsert(name, posted, keepExisting: true).timeout(callTimeout);
      }

      var sent = rows;
      try {
        await send(rows);
      } on TimeoutException {
        // The server isn't answering: retrying 500 rows one by one would
        // only wait 500 times. The table is retried next run.
        rethrow;
      } on Object {
        // Find the bad row(s): retry one by one, keep going with the rest.
        sent = [];
        for (final r in rows) {
          try {
            await send([r]);
            sent.add(r);
          } on TimeoutException {
            rethrow;
          } on Object catch (e) {
            failed.add(r.data['id'] as String);
            _failed(e);
          }
        }
      }
      // Clear dirty only if the row wasn't edited again while we pushed.
      await db.transaction(() async {
        for (final r in sent) {
          await db.customStatement(
            'UPDATE $name SET dirty = 0, user_id = ? WHERE id = ? AND updated_at = ?',
            [uid, r.data['id'], r.data['updated_at']],
          );
        }
      });
      if (sent.isNotEmpty) _wrote(name);
      if (rows.length < _batch && failed.isEmpty) return;
      if (sent.isEmpty && rows.length < _batch) return;
    }
  }

  Future<void> pull(String name) async {
    final info = _table(name);
    final cols = {for (final c in info.$columns) c.name: c};
    final key = 'cursor:$name';
    final stored = await db.meta(key);
    var cursor = stored == null ? null : SyncCursor.parse(stored);
    if (cursor != null) {
      final back = DateTime.parse(cursor.at).toUtc().subtract(overlap);
      cursor = SyncCursor(back.toIso8601String(), '');
    }
    while (true) {
      final rows = await remote.changedSince(name, cursor, _batch).timeout(callTimeout);
      if (rows.isEmpty) return;
      await db.transaction(() async {
        for (final r in rows) {
          try {
            await mergeRow(name, cols, r);
          } on Object catch (e) {
            _failed(e);
          }
        }
        if (name == 'recurring_rules') {
          for (final r in rows) {
            await _withdrawPhantoms(r);
          }
        }
      });
      _wrote(name);
      final last = rows.last;
      cursor = SyncCursor(SyncCursor.normalize(last['server_updated_at'] as String), last['id'] as String);
      await db.setMeta(key, cursor.toString());
      if (rows.length < _batch) return;
    }
  }

  /// Insert, or overwrite when the incoming row is at least as new — the
  /// same rule as the server trigger, so ties resolve the same everywhere.
  /// A local row with a newer unpushed edit wins and is pushed next round.
  Future<void> mergeRow(String name, Map<String, GeneratedColumn> cols, Map<String, dynamic> remoteRow) async {
    final names = [
      for (final k in remoteRow.keys)
        if (cols.containsKey(k) && k != 'dirty') k,
    ];
    final values = [for (final k in names) _toLocal(cols[k]!, remoteRow[k])];
    final placeholders = List.filled(names.length + 1, '?').join(', ');
    final updates = [
      for (final k in names)
        if (k != 'id') _mergeColumn(name, k),
      'dirty = 0',
    ].join(', ');
    await db.customStatement(
      'INSERT INTO $name (${names.join(', ')}, dirty) VALUES ($placeholders) '
      'ON CONFLICT(id) DO UPDATE SET $updates '
      'WHERE julianday(excluded.updated_at) >= julianday($name.updated_at)',
      [...values, 0],
    );
  }

  /// How an incoming row's column replaces the local one. Two columns are
  /// this device's own bookkeeping and only move forward:
  /// - a bill's `next_due` moves on as this device posts it, without an edit
  ///   (so another device's copy carries an older date). Pulls re-read the
  ///   newest rows every run, and taking the server's date put the bill back
  ///   on a day already posted: Home showed it as due weeks ago. It changes
  ///   only with a real edit, which is newer.
  /// - an attachment's `uploaded`, which only goes from false to true.
  static String _mergeColumn(String table, String column) => switch ((table, column)) {
    ('recurring_rules', 'next_due') =>
      'next_due = CASE WHEN julianday(excluded.updated_at) > julianday(recurring_rules.updated_at) '
          'THEN excluded.next_due ELSE recurring_rules.next_due END',
    ('attachments', 'uploaded') => 'uploaded = MAX(attachments.uploaded, excluded.uploaded)',
    _ => '$column = excluded.$column',
  };

  static Object? _toRemote(GeneratedColumn<Object>? col, Object? v) {
    if (v == null || col == null) return v;
    if (col.type == DriftSqlType.bool) return v == 1 || v == true;
    return v;
  }

  static Object? _toLocal(GeneratedColumn<Object> col, Object? v) {
    if (v == null) return null;
    switch (col.type) {
      case DriftSqlType.bool:
        return v == true || v == 1 ? 1 : 0;
      case DriftSqlType.dateTime:
        // Store as drift does (UTC ISO-8601) so lexical and julianday
        // comparisons agree with locally written rows.
        return DateTime.parse(v.toString()).toUtc().toIso8601String();
      default:
        return v;
    }
  }
}

/// What a failed sync says on screen: the reason in plain words, never a
/// raw exception (and never a count of tables dressed up as entries).
String describeSyncError(Object? e, int failures) {
  final text = '$e';
  if (e is TimeoutException ||
      e is SocketException ||
      text.contains('SocketException') ||
      text.contains('ClientException') ||
      text.contains('Failed host lookup') ||
      text.contains('Connection')) {
    return 'Couldn’t reach the sync server. Juno tries again on its own.';
  }
  if (e is AuthException || text.contains('JWT') || text.contains('401')) {
    return 'Your sign-in expired. Sign in again in Settings → Cloud sync.';
  }
  return 'Some changes couldn’t sync ($failures). Juno tries again on its own.';
}

class SyncEngine extends Notifier<SyncStatus> {
  /// Sync is set up in this build. Debug builds never sync unless asked
  /// (`--dart-define=JUNO_DEV_SYNC=true`): a `flutter run` must not touch the
  /// real account (see dev_guard.dart).
  static bool get configured => _url.isNotEmpty && _anonKey.isNotEmpty && syncAllowed;

  static Future<void> initialize() async {
    if (!configured) return;
    await Supabase.initialize(url: _url, publishableKey: _anonKey);
  }

  Timer? _debounce;
  bool _running = false;
  bool _again = false;
  StreamSubscription<AuthState>? _authSub;

  /// When this device last finished a sync with nothing left over. Kept
  /// across launches, so "last synced" means something after a restart.
  static const lastSuccessKey = 'sync.lastSuccess';

  DateTime? _storedLastSuccess() {
    final v = ref.read(prefsProvider).getString(lastSuccessKey);
    return v == null ? null : DateTime.tryParse(v)?.toLocal();
  }

  GoTrueClient get _auth => Supabase.instance.client.auth;

  @override
  SyncStatus build() {
    ref.onDispose(() {
      _debounce?.cancel();
      _authSub?.cancel();
    });
    if (!configured) return const SyncStatus(SyncPhase.disabled);
    _authSub = _auth.onAuthStateChange.listen((s) {
      final user = s.session?.user;
      if (user == null) {
        state = const SyncStatus(SyncPhase.signedOut);
      } else {
        state = state.copyWith(phase: SyncPhase.idle, email: user.email);
        if (s.event == AuthChangeEvent.signedIn) unawaited(syncNow());
      }
    });
    final user = _auth.currentUser;
    return user == null
        ? const SyncStatus(SyncPhase.signedOut)
        : SyncStatus(SyncPhase.idle, email: user.email, lastSynced: _storedLastSuccess());
  }

  /// Called after local writes; batches bursts into one push.
  void schedule() {
    if (state.phase == SyncPhase.disabled || state.phase == SyncPhase.signedOut) return;
    _debounce?.cancel();
    _debounce = Timer(const Duration(seconds: 2), syncNow);
  }

  /// The app is going to the background: push now instead of after the
  /// debounce. An entry saved just before closing the app used to wait on
  /// the phone until it was next opened, because iOS suspends the timer.
  Future<void> flush() {
    _debounce?.cancel();
    _debounce = null;
    return syncNow();
  }

  /// A whole run may take this long before it's abandoned and retried.
  static const runTimeout = Duration(minutes: 3);

  Future<void> syncNow() async {
    if (!configured || _auth.currentUser == null) return;
    if (_running) {
      _again = true;
      return;
    }
    _running = true;
    var failures = 0;
    Object? firstError;
    state = state.copyWith(phase: SyncPhase.syncing);
    try {
      // A merge can ask for one more round (entries moved to the category
      // they were merged into); never more than a few.
      var rounds = 0;
      do {
        _again = false;
        final db = ref.read(databaseProvider);
        final core = SyncCore(db, SupabaseRemote());
        await core.run().timeout(runTimeout);
        // Back Tap entries the phone posted straight to the server.
        if (await _drainServerInbox(db) > 0) _again = true;
        await AttachmentStore(Ledger(db)).sync(Supabase.instance.client).timeout(runTimeout);
        failures = core.failures;
        firstError = core.firstError;
        if (await Ledger(db).remapMergedCategories() > 0) _again = true;
      } while (_again && ++rounds < 3);
      if (failures == 0) {
        await _shareUploadSecret();
        final now = clock.now();
        await ref.read(prefsProvider).setString(lastSuccessKey, now.toUtc().toIso8601String());
        state = state.copyWith(phase: SyncPhase.idle, lastSynced: now);
      } else {
        state = state.copyWith(phase: SyncPhase.error, message: describeSyncError(firstError, failures));
      }
    } on AccountMismatch catch (e) {
      state = state.copyWith(phase: SyncPhase.error, message: e.toString());
    } on Object catch (e) {
      state = state.copyWith(phase: SyncPhase.error, message: describeSyncError(e, 1));
    } finally {
      _running = false;
    }
  }

  /// Imports entries posted to the server inbox (by the phone's Back Tap
  /// while Juno was closed). Ones that can't become entries are kept here
  /// for you to finish, and taken off the server. Before the server side is
  /// deployed this quietly does nothing. Returns how many were added.
  Future<int> _drainServerInbox(AppDatabase db) async {
    try {
      final remote = SupabaseServerInboxRemote(Supabase.instance.client);
      final unfinished = <InboxItem>[];
      final added = await drainServerInbox(
        db: db,
        remote: remote,
        onUnfiled: unfinished.addAll,
      ).timeout(runTimeout);
      if (unfinished.isNotEmpty) {
        await IntentInbox.keepUnfinished(db, unfinished);
        await remote.delete([for (final i in unfinished) i.id]).timeout(SyncCore.callTimeout);
      }
      return added;
    } on Object {
      return 0;
    }
  }

  bool _uploadShared = false;

  /// On the iPhone, gives Back Tap a secret of its own to post entries to
  /// the server inbox, so they reach the laptop without opening Juno. Once
  /// a launch; a failure (server side not deployed yet) is retried next
  /// launch and Back Tap keeps waiting for Juno to open, as before.
  Future<void> _shareUploadSecret() async {
    if (_uploadShared || !IntentInbox.supported) return;
    try {
      final prefs = ref.read(prefsProvider);
      await DeviceUploadSecret.ensureRegistered(
        SupabaseServerInboxRemote(Supabase.instance.client),
        prefs,
        label: 'iPhone',
      ).timeout(SyncCore.callTimeout);
      final secret = await DeviceUploadSecret.secret(prefs);
      await HomeWidget.setAppGroupId(IntentInbox.appGroup);
      await HomeWidget.saveWidgetData<String>(
        uploadConfigKey,
        jsonEncode(uploadConfig(url: _url, anonKey: _anonKey, secret: secret)),
      );
      _uploadShared = true;
    } on Object {
      // Next launch.
    }
  }

  /// Wipes this device and restores it: defaults re-seeded, then (when
  /// signed in) everything pulled back from the cloud. Waits for any sync in
  /// flight so a pull can't write a cursor after the wipe.
  Future<void> resetLocal() async {
    while (_running) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    _running = true;
    try {
      final db = ref.read(databaseProvider);
      await Ledger(db).wipe();
      await seedDefaults(db);
    } finally {
      _running = false;
    }
    await syncNow();
  }

  Future<String?> signIn(String email, String password) async {
    try {
      await _auth.signInWithPassword(email: email, password: password);
      return null;
    } on AuthException catch (e) {
      return e.message;
    } on Object catch (e) {
      // Network or platform failures must reach the screen too, not leave
      // the button spinning.
      return 'Couldn’t reach the sync server: $e';
    }
  }

  Future<String?> signUp(String email, String password) async {
    try {
      final r = await _auth.signUp(email: email, password: password);
      return r.session == null ? 'Check your inbox to confirm, then sign in.' : null;
    } on AuthException catch (e) {
      return e.message;
    } on Object catch (e) {
      // Network or platform failures must reach the screen too, not leave
      // the button spinning.
      return 'Couldn’t reach the sync server: $e';
    }
  }

  /// Sets a new password for the signed-in account; the current session
  /// stands in for the old one. Returns an error message, or null on success.
  Future<String?> changePassword(String password) async {
    try {
      await _auth.updateUser(UserAttributes(password: password));
      return null;
    } on AuthException catch (e) {
      return e.message;
    } on Object catch (e) {
      return 'Couldn’t reach the sync server: $e';
    }
  }

  Future<void> signOut() async {
    // Back Tap stops posting to this account.
    if (IntentInbox.supported) {
      try {
        await HomeWidget.setAppGroupId(IntentInbox.appGroup);
        await HomeWidget.saveWidgetData<String>(uploadConfigKey, null);
        await DeviceUploadSecret.forget(ref.read(prefsProvider));
      } on Object {
        // Signing out matters more.
      }
    }
    _uploadShared = false;
    await _auth.signOut();
  }
}

final syncEngineProvider = NotifierProvider<SyncEngine, SyncStatus>(SyncEngine.new);
