import 'dart:io';

import 'package:clock/clock.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:juno/core/db/database.dart';
import 'package:juno/core/db/ledger.dart';
import 'package:juno/core/db/seed.dart' show seedStamp;
import 'package:juno/core/dev_guard.dart';
import 'package:juno/core/sync/sync_engine.dart' show SyncCore;
import 'package:juno/features/plan/recurrence.dart' show dueDates, occurrenceId, willPost;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

class BackupFile {
  const BackupFile(this.file, this.at, this.bytes, {this.label});

  final File file;

  /// When it was taken (from its name; the file's date for one not named
  /// by Juno).
  final DateTime at;
  final int bytes;

  /// Set for a snapshot saved on purpose (before a restore, before a big
  /// change): kept apart from the daily rotation.
  final String? label;

  String get name => p.basename(file.path);
}

/// Local snapshots of the database (`VACUUM INTO`), and the two ways back.
///
/// - Daily: one a day when the app opens. Kept: the newest [keep], plus the
///   oldest of each of the last [keepWeeks] ISO weeks and [keepMonths]
///   months, so a mistake noticed weeks later can still be undone.
/// - Labelled ([snapshot] with a label, e.g. `before-restore`): never
///   rotated out by the daily ones; the newest [keepLabelled] are kept.
///
/// [replaceWith] makes the ledger match a backup on every device (it's the
/// one that undoes mistakes); [restore] only brings back what's missing.
class Backups {
  Backups(this.db, {Directory? dir}) : _dir = dir;

  final AppDatabase db;
  Directory? _dir;

  static const keep = 14;
  static const keepWeeks = 8;
  static const keepMonths = 12;
  static const keepLabelled = 10;

  /// The label of the snapshot [replaceWith] saves first.
  static const beforeRestore = 'before-restore';

  /// The real database's backups sit in `backups`; any other database's
  /// (a debug build's `juno-dev`, a demo) in a folder of its own, so they
  /// can't be restored over real data or rotate real backups out.
  static String folderFor(String dbName) => dbName == DevGuard.realDbName ? 'backups' : 'backups-$dbName';

  /// Where every [Backups] made without a folder keeps its files (tests).
  @visibleForTesting
  static Directory? directory;

  Future<Directory> dir() async {
    if (_dir != null) return _dir!;
    if (directory case final shared?) return _dir = shared;
    final base = await getApplicationSupportDirectory();
    return _dir = await Directory(p.join(base.path, folderFor(DevGuard.dbName))).create(recursive: true);
  }

  Future<List<BackupFile>> list() async {
    final d = await dir();
    final files = d.listSync().whereType<File>().where((f) => f.path.endsWith('.sqlite')).toList();
    final out = <BackupFile>[];
    for (final f in files) {
      final named = parseName(p.basename(f.path));
      try {
        out.add(BackupFile(f, named?.at ?? f.lastModifiedSync(), f.lengthSync(), label: named?.label));
      } on FileSystemException {
        // Removed while listing.
      }
    }
    return out..sort(_newestFirst);
  }

  static int _newestFirst(BackupFile a, BackupFile b) {
    final c = b.at.compareTo(a.at);
    return c != 0 ? c : b.name.compareTo(a.name);
  }

  // ------------------------------------------------------------- names

  static final _nameRe = RegExp(
    r'^juno-(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})(?:-(\d{3}))?(?:-([a-z0-9-]*[a-z][a-z0-9-]*))?\.sqlite$',
  );

  /// When a snapshot named by Juno was taken (local time) and its label;
  /// null for any other file name.
  static ({DateTime at, String? label})? parseName(String name) {
    final m = _nameRe.firstMatch(name);
    if (m == null) return null;
    int g(int i) => int.parse(m.group(i)!);
    final at = DateTime(g(1), g(2), g(3), g(4), g(5), g(6), m.group(7) == null ? 0 : g(7));
    return (at: at, label: m.group(8));
  }

  /// A label as it goes in a file name: lowercase words joined by dashes,
  /// with at least one letter (so it can't be read as the milliseconds).
  static String cleanLabel(String label) {
    var s = label.toLowerCase().replaceAll(RegExp('[^a-z0-9]+'), '-').replaceAll(RegExp(r'^-+|-+$'), '');
    if (s.length > 40) s = s.substring(0, 40).replaceAll(RegExp(r'-+$'), '');
    if (s.isEmpty) return 'saved';
    return RegExp('[a-z]').hasMatch(s) ? s : 'at-$s';
  }

  static String _two(int v) => v.toString().padLeft(2, '0');

  static String _stampOf(DateTime t) =>
      '${t.year}${_two(t.month)}${_two(t.day)}-${_two(t.hour)}${_two(t.minute)}${_two(t.second)}';

  // --------------------------------------------------------- snapshots

  /// Takes a snapshot now. With [label] (`before-categories`) it is named
  /// `juno-20261218-213000-before-categories.sqlite` and kept apart from
  /// the daily rotation. Throws when it can't be written.
  Future<File> snapshot({String? label}) async {
    final d = await dir();
    final now = clock.now();
    final ms = now.millisecond.toString().padLeft(3, '0');
    final File file;
    if (label == null) {
      file = File(p.join(d.path, 'juno-${_stampOf(now)}-$ms.sqlite'));
      if (file.existsSync()) file.deleteSync();
    } else {
      final l = cleanLabel(label);
      // Never over another labelled snapshot: that one may be the way back.
      final tries = [
        'juno-${_stampOf(now)}-$l.sqlite',
        'juno-${_stampOf(now)}-$ms-$l.sqlite',
        for (var i = 2; i < 100; i++) 'juno-${_stampOf(now)}-$ms-$l-$i.sqlite',
      ];
      file = tries.map((n) => File(p.join(d.path, n))).firstWhere((f) => !f.existsSync());
    }
    await db.customStatement('VACUUM INTO ?', [file.path]);
    await _prune();
    return file;
  }

  /// Daily backup: only when the newest daily one is older than [every].
  Future<File?> snapshotIfDue({Duration every = const Duration(hours: 20)}) async {
    final daily = (await list()).where((b) => b.label == null).toList();
    // A backup "from the future" (the clock was once set ahead) isn't a
    // recent one: without this, no backup was taken until time caught up.
    final age = daily.isEmpty ? null : clock.now().difference(daily.first.at);
    if (age != null && !age.isNegative && age < every) return null;
    return snapshot();
  }

  Future<void> _prune() async {
    final all = await list();
    final kept = retain(all.map((b) => b.name));
    for (final b in all) {
      if (kept.contains(b.name)) continue;
      try {
        b.file.deleteSync();
      } on FileSystemException {
        // Already gone; next time.
      }
    }
  }

  /// Which snapshot names to keep: the newest [keepLabelled] labelled ones;
  /// the newest [keep] daily ones; and the oldest daily one of each of the
  /// last [keepWeeks] ISO weeks and [keepMonths] months that have any. A
  /// name Juno didn't make is never removed.
  static Set<String> retain(Iterable<String> names) {
    final kept = <String>{};
    final dated = <({String name, DateTime at, String? label})>[];
    for (final n in names) {
      final parsed = parseName(n);
      if (parsed == null) {
        kept.add(n);
      } else {
        dated.add((name: n, at: parsed.at, label: parsed.label));
      }
    }
    dated.sort((a, b) {
      final c = b.at.compareTo(a.at);
      return c != 0 ? c : b.name.compareTo(a.name);
    });
    kept.addAll(dated.where((b) => b.label != null).take(keepLabelled).map((b) => b.name));
    final daily = dated.where((b) => b.label == null).toList();
    kept.addAll(daily.take(keep).map((b) => b.name));
    void oldestOf(int Function(DateTime) period, int count) {
      final oldest = <int, String>{};
      for (final b in daily.reversed) {
        oldest.putIfAbsent(period(b.at), () => b.name);
      }
      final periods = oldest.keys.toList()..sort();
      kept.addAll(periods.reversed.take(count).map((k) => oldest[k]!));
    }

    oldestOf(isoWeek, keepWeeks);
    oldestOf((t) => t.year * 100 + t.month, keepMonths);
    return kept;
  }

  /// ISO-8601 week of [t]'s calendar day, as `yyyyww` (the week's year
  /// can differ from the day's around New Year).
  @visibleForTesting
  static int isoWeek(DateTime t) {
    // Calendar arithmetic in UTC: no DST hour can shift the day.
    final d = DateTime.utc(t.year, t.month, t.day);
    final thursday = d.add(Duration(days: DateTime.thursday - d.weekday));
    final week = thursday.difference(DateTime.utc(thursday.year)).inDays ~/ 7 + 1;
    return thursday.year * 100 + week;
  }

  // ------------------------------------------------------------ restore

  static var _copies = 0;

  /// Runs [body] on a private copy of [backup]: opening runs migrations,
  /// which must not touch the backup itself. Throws [FormatException] when
  /// the file isn't a Juno database — opening an empty or foreign file
  /// would otherwise create a fresh ledger, and replacing with that would
  /// delete everything.
  Future<T> _withCopy<T>(File backup, Future<T> Function(AppDatabase source) body) async {
    final tmp = File('${backup.path}.restore-${clock.now().microsecondsSinceEpoch}-${_copies++}');
    await backup.copy(tmp.path);
    String? problem;
    final source = AppDatabase.memory(
      NativeDatabase(
        tmp,
        setup: (raw) {
          try {
            final tables = {
              for (final r in raw.select("SELECT name FROM sqlite_master WHERE type = 'table'")) r['name'] as String,
            };
            if (raw.userVersion < 1 || !tables.containsAll(const ['accounts', 'categories', 'transactions'])) {
              problem = 'it has no Juno ledger in it';
            }
          } on Object catch (e) {
            problem = 'it isn’t a database ($e)';
          }
          if (problem != null) throw FormatException('That file isn’t a Juno backup: $problem.');
        },
      ),
    );
    try {
      try {
        await source.customSelect('SELECT 1').get();
      } on Object {
        if (problem != null) throw FormatException('That file isn’t a Juno backup: $problem.');
        rethrow;
      }
      return await body(source);
    } finally {
      await source.close();
      for (final f in [tmp, File('${tmp.path}-journal'), File('${tmp.path}-wal'), File('${tmp.path}-shm')]) {
        if (f.existsSync()) f.deleteSync();
      }
    }
  }

  /// Merges a backup into the live database: rows missing here or newer in
  /// the backup come back (and sync); nothing newer here is touched, so it
  /// can't undo a deletion or an edit. Returns rows restored or updated.
  Future<int> restore(File backup) => _withCopy(backup, (source) async {
    var changed = 0;
    // One transaction: all or nothing (an app killed mid-restore used to
    // leave a half-merged database), and ~50× faster than a commit a row.
    await db.transaction(() async {
      for (final table in SyncCore.tables) {
        final rows = await source.customSelect('SELECT * FROM $table').get();
        final cols = _columns(table);
        for (final r in rows) {
          final names = [
            for (final k in r.data.keys)
              if (cols.containsKey(k) && k != 'dirty') k,
          ];
          await db.customStatement(
            'INSERT INTO $table (${names.join(', ')}, dirty) VALUES (${List.filled(names.length + 1, '?').join(', ')}) '
            'ON CONFLICT(id) DO UPDATE SET ${[for (final k in names)
              if (k != 'id') '$k = excluded.$k', 'dirty = 1'].join(', ')} '
            'WHERE julianday(excluded.updated_at) > julianday($table.updated_at)',
            [for (final k in names) r.data[k], 1],
          );
          final after = await db.customSelect('SELECT changes() AS n').getSingle();
          if (after.read<int>('n') > 0) changed++;
        }
      }
    });
    _wake();
    return changed;
  });

  /// Makes the ledger match [backup], here and — through sync — on every
  /// device: rows changed since come back as they were, rows added since
  /// are deleted. Saves a [beforeRestore] snapshot first, so this can be
  /// undone the same way. Returns how many rows changed.
  ///
  /// Every row written carries one stamp, later than any row here or in the
  /// backup (even on a clock running behind), and is dirty, so it wins
  /// last-write-wins on the server and on the other devices. Rows the
  /// backup already matches are left alone. Two exceptions keep money and
  /// files from being lost for good:
  ///
  /// - A bill that fell due after the backup is posted the way the
  ///   backup's rule posts it, not deleted: a deleted occurrence is never
  ///   posted again, so the bill would be missing forever.
  /// - Receipts added since stay (their entries are deleted): deleting a
  ///   receipt's row deletes its file from this device and the cloud on the
  ///   next sync, and no snapshot holds files.
  ///
  /// Local-only state is kept, except AI-filing retry counts and category
  /// merges the backup undoes (a merge left in place would move the
  /// restored category's entries out again after the next sync).
  Future<int> replaceWith(File backup) => _withCopy(backup, (source) async {
    await snapshot(label: beforeRestore);
    final today = clock.now();
    // The backup's bills, as they'd post from now on: occurrence id → rule
    // and day, for every day due since the rule's next date.
    final accounts = {for (final a in await source.select(source.accounts).get()) a.id: a};
    final bills = <String, (RecurringRule, String)>{};
    for (final rule in await source.select(source.recurringRules).get()) {
      if (!willPost(rule, accounts[rule.accountId])) continue;
      for (final day in dueDates(rule, today).$1) {
        bills[occurrenceId(rule.id, day)] = (rule, day);
      }
    }
    var changed = 0;
    await db.transaction(() async {
      final stamp = (await _stampAfter(source)).toIso8601String();
      final repost = <String>[];
      for (final table in SyncCore.tables) {
        final cols = _columns(table);
        final live = {
          for (final r in await db.customSelect('SELECT * FROM $table').get()) r.data['id'] as String: r.data,
        };
        final inBackup = <String>{};
        for (final r in await source.customSelect('SELECT * FROM $table').get()) {
          final row = {
            for (final e in r.data.entries)
              if (cols.containsKey(e.key) && e.key != 'dirty') e.key: e.value,
          };
          final id = row['id'] as String;
          inBackup.add(id);
          final mine = live[id];
          if (mine != null) {
            if (mine['deleted_at'] != null && row['deleted_at'] != null) continue;
            if (_same(cols, mine, row)) continue;
          }
          final names = [
            for (final k in row.keys)
              if (k != 'updated_at') k,
          ];
          await db.customStatement(
            'INSERT INTO $table (${names.join(', ')}, updated_at, dirty) '
            'VALUES (${List.filled(names.length + 2, '?').join(', ')}) '
            'ON CONFLICT(id) DO UPDATE SET ${[for (final k in names)
              if (k != 'id' && k != 'user_id') '$k = excluded.$k', 'updated_at = excluded.updated_at', 'dirty = 1'].join(', ')}',
            [for (final k in names) row[k], stamp, 1],
          );
          changed++;
        }
        for (final MapEntry(key: id, value: r) in live.entries) {
          if (inBackup.contains(id)) continue;
          if (table == 'transactions' && bills.containsKey(id)) {
            repost.add(id);
            continue;
          }
          if (r['deleted_at'] != null || table == 'attachments') continue;
          await db.customStatement('UPDATE $table SET deleted_at = ?, updated_at = ?, dirty = 1 WHERE id = ?', [
            stamp,
            stamp,
            id,
          ]);
          changed++;
        }
      }
      // After every table, so bills are priced with the backup's accounts
      // and rates.
      for (final id in repost) {
        if (await _repost(id, bills[id]!, stamp)) changed++;
      }
      await db.customStatement("DELETE FROM local_meta WHERE substr(key, 1, 13) = 'quick.filing.'");
      await db.customStatement(
        "DELETE FROM local_meta WHERE substr(key, 1, 16) = 'category.merged.' "
        'AND substr(key, 17) IN (SELECT id FROM categories WHERE deleted_at IS NULL)',
      );
    });
    _wake();
    return changed;
  });

  /// Writes occurrence [id] as [bill]'s rule posts it on its day — what
  /// `materializeRecurring` would have posted had the ledger been the
  /// backup all along. False when it already is.
  Future<bool> _repost(String id, (RecurringRule, String) bill, String stamp) async {
    final (rule, day) = bill;
    final priced = await Ledger.price(
      db,
      TransactionsCompanion.insert(
        type: rule.type,
        scope: rule.scope,
        amountCents: rule.amountCents,
        accountId: rule.accountId,
        occurredOn: day,
      ),
    );
    // Every content column, so nothing of the edited copy survives.
    final want = <String, Object?>{
      'type': rule.type.name,
      'scope': rule.scope.name,
      'amount_cents': rule.amountCents,
      'account_id': rule.accountId,
      'to_account_id': null,
      'category_id': rule.categoryId,
      'occurred_on': day,
      'note': rule.note,
      'merchant': '',
      'recurring_id': rule.id,
      'import_batch_id': null,
      'dedupe_hash': null,
      'currency': priced.currency.value,
      'base_cents': priced.baseCents.value,
      'to_amount_cents': null,
      'tags': '',
      'split_group': null,
      'deleted_at': null,
    };
    final now =
        (await db.customSelect('SELECT * FROM transactions WHERE id = ?', variables: [Variable(id)]).get()).single.data;
    if (want.entries.every((e) => now[e.key] == e.value)) return false;
    await db.customStatement(
      'UPDATE transactions SET ${[for (final k in want.keys) '$k = ?'].join(', ')}, '
      'created_at = ?, updated_at = ?, dirty = 1 WHERE id = ?',
      [...want.values, seedStamp.toIso8601String(), stamp, id],
    );
    return true;
  }

  Map<String, GeneratedColumn> _columns(String table) => {
    for (final c in db.allTables.firstWhere((t) => t.actualTableName == table).$columns) c.name: c,
  };

  /// Whether two raw rows hold the same content (sync bookkeeping aside).
  static bool _same(Map<String, GeneratedColumn> cols, Map<String, Object?> a, Map<String, Object?> b) {
    for (final MapEntry(key: k, value: c) in cols.entries) {
      if (k == 'updated_at' || k == 'dirty' || k == 'user_id') continue;
      final x = a[k];
      final y = b[k];
      if (c.type == DriftSqlType.dateTime && x is String && y is String) {
        if (!DateTime.parse(x).isAtSameMomentAs(DateTime.parse(y))) return false;
      } else if (x != y) {
        return false;
      }
    }
    return true;
  }

  /// One stamp for a replace: now, but always after every row here and in
  /// [source] (to the millisecond, the precision SQLite compares at), so it
  /// wins even on a device whose clock runs behind.
  Future<DateTime> _stampAfter(AppDatabase source) async {
    var latest = DateTime.utc(2000);
    for (final d in [db, source]) {
      for (final t in SyncCore.tables) {
        final r = await d
            .customSelect('SELECT updated_at FROM $t ORDER BY julianday(updated_at) DESC LIMIT 1')
            .getSingleOrNull();
        final v = r == null ? null : DateTime.tryParse(r.data['updated_at'].toString())?.toUtc();
        if (v != null && v.isAfter(latest)) latest = v;
      }
    }
    final floor = DateTime.fromMillisecondsSinceEpoch(latest.millisecondsSinceEpoch + 1, isUtc: true);
    final now = DateTime.fromMillisecondsSinceEpoch(clock.now().millisecondsSinceEpoch, isUtc: true);
    return now.isBefore(floor) ? floor : now;
  }

  /// Wakes every stream so screens show the restored data.
  void _wake() => db.notifyUpdates({for (final t in db.allTables) TableUpdate.onTable(t)});
}
