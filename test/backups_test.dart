// Backups over months of real use: "Replace with this backup" makes the
// ledger match a snapshot here and on the other device (deleted entries come
// back, edits and renames are undone, entries added since go), retention
// keeps days, weeks and months, and snapshots saved on purpose survive the
// rotation. Every expectation is read back with plain SQL, against the
// backup file itself.
import 'dart:io';
import 'dart:math';

import 'package:clock/clock.dart';
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juno/core/db/backups.dart';
import 'package:juno/core/db/database.dart';
import 'package:juno/core/db/ledger.dart';
import 'package:juno/core/db/seed.dart';
import 'package:juno/core/money.dart';
import 'package:juno/core/sync/sync_engine.dart';
import 'package:juno/features/plan/recurrence.dart';

import 'support/fake_remote.dart';
import 'support/harness.dart';
import 'support/heavy_world.dart';

typedef Content = Map<String, Map<String, Map<String, Object?>>>;

/// Every synced table, raw: table → id → column → value. Timestamps as
/// instants; sync bookkeeping (`updated_at`, `dirty`, `user_id`) left out
/// unless [stamps] keeps `updated_at`.
Future<Content> content(AppDatabase db, {bool stamps = false}) async => {
  for (final t in SyncCore.tables)
    t: {
      for (final r in await db.customSelect('SELECT * FROM $t').get())
        r.data['id'] as String: {
          for (final e in r.data.entries)
            if (e.key != 'dirty' && e.key != 'user_id' && (stamps || e.key != 'updated_at'))
              e.key: e.key.endsWith('_at') && e.value is String
                  ? DateTime.parse(e.value! as String).microsecondsSinceEpoch
                  : e.value,
        },
    },
};

/// A backup file's content, read with plain SQL from a copy.
Future<Content> backupContent(File f) async {
  final copy = File('${f.path}.read')..writeAsBytesSync(f.readAsBytesSync());
  final db = AppDatabase.memory(NativeDatabase(copy));
  try {
    return await content(db);
  } finally {
    await db.close();
    copy.deleteSync();
  }
}

Future<int> n(AppDatabase db, String sql, [List<Object> args = const []]) async =>
    (await db.customSelect(sql, variables: [for (final a in args) Variable(a)]).getSingle()).read<int>('n');

Future<int> dirtyRows(AppDatabase db) async {
  var total = 0;
  for (final t in SyncCore.tables) {
    total += await n(db, 'SELECT COUNT(*) AS n FROM $t WHERE dirty = 1');
  }
  return total;
}

/// The latest `updated_at` anywhere in the synced tables.
Future<DateTime> latestStamp(AppDatabase db) async {
  var latest = DateTime.utc(2000);
  for (final t in SyncCore.tables) {
    for (final r in await db.customSelect('SELECT updated_at FROM $t').get()) {
      final v = DateTime.parse(r.data['updated_at'] as String);
      if (v.isAfter(latest)) latest = v;
    }
  }
  return latest;
}

TransactionsCompanion entry(String note, int cents, {String? category, String? day}) => TransactionsCompanion.insert(
  type: TxType.expense,
  scope: Scope.personal,
  amountCents: cents,
  accountId: seedId('acct:checking'),
  categoryId: Value(category),
  occurredOn: day ?? Day.today(),
  note: Value(note),
);

RecurringRulesCompanion rent(int cents, {String? id}) => RecurringRulesCompanion(
  id: id == null ? const Value.absent() : Value(id),
  type: const Value(TxType.expense),
  scope: const Value(Scope.household),
  amountCents: Value(cents),
  accountId: Value(seedId('acct:checking')),
  categoryId: Value(seedId('cat:h:Rent')),
  frequency: const Value(Frequency.monthly),
  anchorDate: const Value('2026-10-01'),
  nextDue: const Value('2026-10-01'),
  note: const Value('Rent'),
);

Future<void> later() => Future<void>.delayed(const Duration(milliseconds: 3));

/// A SQLite file that isn't Juno's: one table of notes, a schema version set.
Future<File> foreignDb(String path) async {
  final db = AppDatabase.memory(
    NativeDatabase.memory(
      setup: (raw) => raw
        ..execute('CREATE TABLE notes (x)')
        ..execute('PRAGMA user_version = 3')
        ..execute("VACUUM INTO '$path'")
        ..execute('DROP TABLE notes')
        ..execute('PRAGMA user_version = 0'),
    ),
  );
  await db.customSelect('SELECT 1').get();
  await db.close();
  return File(path);
}

void main() {
  late Directory dir;
  late FakeRemote remote;
  late AppDatabase desk;
  late AppDatabase phone;
  late Ledger ld;
  late Ledger lp;
  late Backups backups;

  Future<void> syncBoth() async {
    for (var pass = 0; pass < 2; pass++) {
      await SyncCore(desk, remote).run();
      await SyncCore(phone, remote).run();
    }
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('juno-replace');
    remote = FakeRemote();
    desk = AppDatabase.memory(NativeDatabase(File('${dir.path}/desk.sqlite')));
    phone = AppDatabase.memory(NativeDatabase.memory());
    ld = Ledger(desk);
    lp = Ledger(phone);
    backups = Backups(desk, dir: Directory('${dir.path}/backups')..createSync());
  });

  tearDown(() async {
    await desk.close();
    await phone.close();
    dir.deleteSync(recursive: true);
  });

  /// A small ledger on both devices, in step: three entries, one deleted
  /// before the backup.
  Future<Map<String, String>> ledger() async {
    final ids = {
      'rent': await ld.addTransaction(entry('rent', 145000, category: seedId('cat:h:Rent'))),
      'groceries': await ld.addTransaction(entry('groceries', 5400, category: seedId('cat:h:Groceries'))),
      'taxi': await ld.addTransaction(entry('taxi', 1200)),
      'gone': await ld.addTransaction(entry('deleted long ago', 999)),
    };
    await ld.deleteTransaction(ids['gone']!);
    await syncBoth();
    return ids;
  }

  /// The checks every replace must pass, by raw SQL against the backup file.
  Future<void> expectReplaced(File backup, {required int changed, required DateTime before}) async {
    final want = await backupContent(backup);
    final live = await content(desk);
    for (final t in SyncCore.tables) {
      for (final MapEntry(key: id, value: row) in want[t]!.entries) {
        expect(live[t]![id], row, reason: '$t $id is as in the backup');
      }
      for (final MapEntry(key: id, value: row) in live[t]!.entries) {
        if (want[t]!.containsKey(id)) continue;
        expect(row['deleted_at'], isNotNull, reason: '$t $id, added since, is deleted');
      }
    }
    // Everything changed — and nothing else — is dirty, under one stamp
    // later than every row there was.
    expect(await dirtyRows(desk), changed);
    final stamps = <String>{};
    for (final t in SyncCore.tables) {
      for (final r in await desk.customSelect('SELECT updated_at FROM $t WHERE dirty = 1').get()) {
        stamps.add(r.data['updated_at'] as String);
      }
    }
    expect(stamps, hasLength(changed == 0 ? 0 : 1));
    for (final s in stamps) {
      expect(DateTime.parse(s).isAfter(before), isTrue, reason: 'stamp $s after $before');
    }
    // Rows deleted by the replace carry that stamp as their deletion time.
    expect(
      await n(
        desk,
        'SELECT COUNT(*) AS n FROM transactions WHERE dirty = 1 AND deleted_at IS NOT NULL AND deleted_at <> updated_at',
      ),
      0,
    );
  }

  /// Syncs both devices and checks the phone ended up with the same data,
  /// which is the backup's.
  Future<void> expectPhoneFollows(File backup) async {
    await syncBoth();
    expect(await dirtyRows(desk), 0);
    expect(await dirtyRows(phone), 0);
    expect(await content(phone, stamps: true), await content(desk, stamps: true));
    final want = await backupContent(backup);
    final onPhone = await content(phone);
    for (final t in SyncCore.tables) {
      for (final MapEntry(key: id, value: row) in want[t]!.entries) {
        expect(onPhone[t]![id], row, reason: 'phone: $t $id is as in the backup');
      }
    }
  }

  final scenarios = <(String, Future<void> Function(Map<String, String> ids))>[
    ('an entry deleted by mistake', (ids) => ld.deleteTransaction(ids['groceries']!)),
    (
      'an edited amount',
      (ids) => ld.updateTransaction(ids['rent']!, const TransactionsCompanion(amountCents: Value(150000))),
    ),
    (
      'entries added after the backup',
      (ids) async {
        await ld.addTransaction(entry('coffee', 450, category: seedId('cat:p:Outings')));
        await lp.addTransaction(entry('logged on the phone', 2500));
      },
    ),
    (
      'a renamed category',
      (ids) async {
        final groceries = await (desk.select(
          desk.categories,
        )..where((c) => c.id.equals(seedId('cat:h:Groceries')))).getSingle();
        await ld.upsertCategory(groceries.toCompanion(false).copyWith(name: const Value('Food')));
      },
    ),
    (
      'all of it at once, partly on the phone',
      (ids) async {
        await lp.deleteTransaction(ids['groceries']!);
        await ld.updateTransaction(ids['rent']!, const TransactionsCompanion(amountCents: Value(150000)));
        await lp.addTransaction(entry('logged on the phone', 2500));
        final groceries = await (phone.select(
          phone.categories,
        )..where((c) => c.id.equals(seedId('cat:h:Groceries')))).getSingle();
        await lp.upsertCategory(groceries.toCompanion(false).copyWith(name: const Value('Food')));
      },
    ),
  ];

  for (final (name, change) in scenarios) {
    test('replace after $name: the ledger is the backup’s here and on the phone', () async {
      final ids = await ledger();
      final backup = await backups.snapshot();
      final goneBefore = (await content(desk, stamps: true))['transactions']![ids['gone']!];
      await later();
      await change(ids);
      await syncBoth();
      if (name.startsWith('all of it')) {
        // And one entry lost outright on this device (not a soft delete).
        await (desk.delete(desk.transactions)..where((t) => t.id.equals(ids['taxi']!))).go();
      }
      await desk.setMeta('quick.filing.tries.${ids['groceries']}', '2');
      expect(await dirtyRows(desk), 0);
      final before = await latestStamp(desk);
      final current = await content(desk);

      final changed = await backups.replaceWith(backup);

      expect(changed, greaterThan(0));
      await expectReplaced(backup, changed: changed, before: before);
      // Deleted in both: left exactly as it was.
      expect((await content(desk, stamps: true))['transactions']![ids['gone']!], goneBefore);
      // The way back: a labelled snapshot of the ledger just before.
      final saved = (await backups.list()).where((b) => b.label == Backups.beforeRestore).toList();
      expect(saved, hasLength(1));
      expect(await backupContent(saved.single.file), current);
      // Stale AI-filing counts go; sync cursors stay.
      expect(await desk.meta('quick.filing.tries.${ids['groceries']}'), isNull);
      expect(await desk.meta('cursor:transactions'), isNotNull);
      expect(backup.existsSync(), isTrue, reason: 'the backup itself is untouched');

      await expectPhoneFollows(backup);
      // Replacing again changes nothing.
      expect(await backups.replaceWith(backup), 0);
    });
  }

  test('replace and back: the before-restore snapshot undoes the replace', () async {
    final ids = await ledger();
    final backup = await backups.snapshot();
    await later();
    await ld.addTransaction(entry('coffee', 450));
    await ld.deleteTransaction(ids['taxi']!);
    await syncBoth();
    final current = await content(desk);
    await backups.replaceWith(backup);
    await syncBoth();
    final saved = (await backups.list()).firstWhere((b) => b.label == Backups.beforeRestore);
    await later();
    await backups.replaceWith(saved.file);
    expect(await content(desk), current);
    await syncBoth();
    expect(await content(phone), current);
  });

  test('a clock running behind still wins: the stamp is after every row, even the future', () async {
    final ids = await ledger();
    final backup = await backups.snapshot();
    // The phone's clock is a day ahead: its edit carries tomorrow's stamp.
    await withClock(
      Clock.fixed(DateTime.now().add(const Duration(days: 1))),
      () => lp.updateTransaction(ids['rent']!, const TransactionsCompanion(amountCents: Value(1))),
    );
    await syncBoth();
    final before = await latestStamp(desk);
    expect(before.isAfter(DateTime.now().toUtc()), isTrue);

    final changed = await backups.replaceWith(backup);

    await expectReplaced(backup, changed: changed, before: before);
    await expectPhoneFollows(backup);
    expect(await n(phone, 'SELECT amount_cents AS n FROM transactions WHERE id = ?', [ids['rent']!]), 145000);
  });

  test('a bill that fell due after the backup is still posted, at the backup rule’s amount', () async {
    // Backup on 28 Nov; rent posts on the 1st; on 2 Dec the rent goes up and
    // December's posting is edited to match; replaced on 3 Dec.
    late String ruleId;
    late File backup;
    await withClock(Clock.fixed(DateTime(2026, 11, 28, 9)), () async {
      ruleId = await ld.upsertRecurring(rent(100000));
      await materializeRecurring(desk, now: DateTime(2026, 11, 28, 9));
      await syncBoth();
      backup = await backups.snapshot();
    });
    final dec = occurrenceId(ruleId, '2026-12-01');
    await withClock(Clock.fixed(DateTime(2026, 12, 1, 8)), () async {
      expect(await materializeRecurring(desk, now: DateTime(2026, 12, 1, 8)), 1);
    });
    await withClock(Clock.fixed(DateTime(2026, 12, 2, 8)), () async {
      final rule = await (desk.select(desk.recurringRules)..where((r) => r.id.equals(ruleId))).getSingle();
      await ld.upsertRecurring(rule.toCompanion(false).copyWith(amountCents: const Value(120000)));
      await ld.updateTransaction(dec, const TransactionsCompanion(amountCents: Value(120000)));
      await ld.addTransaction(entry('coffee', 450, day: '2026-12-02'));
    });
    await syncBoth();
    final before = await latestStamp(desk);

    final changed = await withClock(Clock.fixed(DateTime(2026, 12, 3, 9)), () => backups.replaceWith(backup));

    // December's rent: there once, live, at the backup rule's amount — not
    // deleted, which would keep it from ever being posted again.
    final decRow = await desk.customSelect('SELECT * FROM transactions WHERE id = ?', variables: [Variable(dec)]).get();
    expect(decRow.single.data['deleted_at'], isNull);
    expect(decRow.single.data['amount_cents'], 100000);
    expect(decRow.single.data['dirty'], 1);
    expect(DateTime.parse(decRow.single.data['updated_at'] as String).isAfter(before), isTrue);
    expect(await n(desk, 'SELECT amount_cents AS n FROM recurring_rules WHERE id = ?', [ruleId]), 100000);
    // December's spending, from raw SQL: the rent alone (the coffee went).
    expect(
      await n(
        desk,
        "SELECT COALESCE(SUM(amount_cents), 0) AS n FROM transactions WHERE deleted_at IS NULL AND type = 'expense' "
        "AND occurred_on BETWEEN '2026-12-01' AND '2026-12-31'",
      ),
      100000,
    );
    // Everything else follows the backup as usual.
    final want = await backupContent(backup);
    final live = await content(desk);
    for (final t in SyncCore.tables) {
      for (final MapEntry(key: id, value: row) in want[t]!.entries) {
        expect(live[t]![id], row, reason: '$t $id');
      }
    }
    expect(await dirtyRows(desk), changed);
    // The next posting run adds nothing: December is already there (it only
    // moves the rule's next date on, which is local bookkeeping).
    expect(await materializeRecurring(desk, now: DateTime(2026, 12, 3, 9)), 0);
    expect(
      await n(desk, 'SELECT COUNT(*) AS n FROM transactions WHERE recurring_id = ? AND deleted_at IS NULL', [ruleId]),
      3,
      reason: 'October, November, December',
    );
    await syncBoth();
    expect(await content(phone, stamps: true), await content(desk, stamps: true));
    expect(await n(phone, 'SELECT amount_cents AS n FROM transactions WHERE id = ?', [dec]), 100000);
  });

  test('an untouched bill posted since the backup is left exactly as it was', () async {
    late String ruleId;
    late File backup;
    await withClock(Clock.fixed(DateTime(2026, 11, 28, 9)), () async {
      ruleId = await ld.upsertRecurring(rent(100000));
      await materializeRecurring(desk, now: DateTime(2026, 11, 28, 9));
      await syncBoth();
      backup = await backups.snapshot();
    });
    await materializeRecurring(desk, now: DateTime(2026, 12, 1, 8));
    await syncBoth();
    final dec = occurrenceId(ruleId, '2026-12-01');
    final posted = (await content(desk, stamps: true))['transactions']![dec];
    // The rule's next date is local bookkeeping (sync may already have put
    // the backup's back); the replace rewrites the rule only if it differs.
    final ruleDiffers = await n(
      desk,
      "SELECT COUNT(*) AS n FROM recurring_rules WHERE id = ? AND next_due <> '2026-12-01'",
      [ruleId],
    );

    final changed = await withClock(Clock.fixed(DateTime(2026, 12, 3, 9)), () => backups.replaceWith(backup));

    expect(changed, ruleDiffers);
    expect((await content(desk, stamps: true))['transactions']![dec], posted);
    expect(await n(desk, 'SELECT dirty AS n FROM transactions WHERE id = ?', [dec]), 0);
    expect(await materializeRecurring(desk, now: DateTime(2026, 12, 3, 9)), 0);
  });

  test('a category merged since comes back with its entries, and the merge is forgotten', () async {
    final ids = await ledger();
    final backup = await backups.snapshot();
    await later();
    await ld.deleteCategory(seedId('cat:h:Groceries'), intoId: seedId('cat:h:Other'));
    await syncBoth();

    await backups.replaceWith(backup);

    expect(
      await n(desk, 'SELECT COUNT(*) AS n FROM categories WHERE id = ? AND deleted_at IS NULL', [
        seedId('cat:h:Groceries'),
      ]),
      1,
    );
    expect(await desk.meta('category.merged.${seedId('cat:h:Groceries')}'), isNull);
    // Without that, the next sync moved the entries out again.
    expect(await ld.remapMergedCategories(), 0);
    await syncBoth();
    for (final db in [desk, phone]) {
      expect(
        await n(db, 'SELECT COUNT(*) AS n FROM transactions WHERE id = ? AND category_id = ?', [
          ids['groceries']!,
          seedId('cat:h:Groceries'),
        ]),
        1,
      );
    }
  });

  test('receipts added since stay (deleting the row would delete the file everywhere)', () async {
    await ledger();
    final backup = await backups.snapshot();
    await later();
    final tx = await ld.addTransaction(entry('dinner', 4200));
    final receipt = await ld.addAttachment(
      AttachmentsCompanion.insert(transactionId: tx, fileName: 'r.jpg', mime: 'image/jpeg', sizeBytes: 10),
    );
    await syncBoth();

    await backups.replaceWith(backup);

    expect(await n(desk, 'SELECT COUNT(*) AS n FROM transactions WHERE id = ? AND deleted_at IS NOT NULL', [tx]), 1);
    expect(
      await n(desk, 'SELECT COUNT(*) AS n FROM attachments WHERE id = ? AND deleted_at IS NULL AND dirty = 0', [
        receipt,
      ]),
      1,
    );
  });

  test('replacing from the oldest saved snapshot works, though saving one more rotates it out', () async {
    await ledger();
    final start = DateTime.now().subtract(const Duration(days: 30));
    final first = await withClock(Clock.fixed(start), () => backups.snapshot(label: 'before import'));
    for (var i = 1; i < Backups.keepLabelled; i++) {
      await withClock(Clock.fixed(start.add(Duration(hours: i))), () => backups.snapshot(label: 'before import'));
    }
    await ld.addTransaction(entry('after', 100));
    final changed = await backups.replaceWith(first);
    expect(changed, 1);
    final labelled = (await backups.list()).where((b) => b.label != null).toList();
    expect(labelled, hasLength(Backups.keepLabelled));
    expect(labelled.first.label, Backups.beforeRestore);
    expect(first.existsSync(), isFalse, reason: 'the 11th newest saved snapshot rotated out');
  });

  test('a file that isn’t a Juno backup is refused before anything changes', () async {
    await ledger();
    final current = await content(desk, stamps: true);
    final empty = File('${dir.path}/empty.sqlite')..writeAsBytesSync([]);
    final junk = File('${dir.path}/junk.sqlite')..writeAsStringSync('not a database at all, just text' * 40);
    final foreign = await foreignDb('${dir.path}/foreign.sqlite');
    expect(foreign.lengthSync(), greaterThan(0));
    for (final f in [empty, junk, foreign]) {
      await expectLater(backups.replaceWith(f), throwsFormatException, reason: f.path);
      await expectLater(backups.restore(f), throwsFormatException, reason: f.path);
    }
    expect(await content(desk, stamps: true), current);
    expect((await backups.list()).where((b) => b.label != null), isEmpty, reason: 'nothing saved for a refused file');
  });

  test(
    'years of data (LBP billions, Arabic names, 60 bills): replace matches the backup to the cent, on both devices',
    () async {
      await heavyWorld(desk, txCount: 6000, history: false);
      await syncBoth();
      final backup = await backups.snapshot();
      await later();

      // Weeks of use since, on both devices.
      final rnd = Random(11);
      final ids = [
        for (final r in await desk.customSelect('SELECT id FROM transactions WHERE deleted_at IS NULL').get())
          r.data['id'] as String,
      ];
      for (var i = 0; i < 60; i++) {
        await ld.deleteTransaction(ids[rnd.nextInt(ids.length)]);
      }
      for (var i = 0; i < 60; i++) {
        await lp.updateTransaction(
          ids[rnd.nextInt(ids.length)],
          TransactionsCompanion(amountCents: Value(rnd.nextInt(900000000) + 1)),
        );
      }
      for (var i = 0; i < 40; i++) {
        final day = Day.of(DateTime.now().subtract(Duration(days: rnd.nextInt(1000))));
        await (i.isEven ? ld : lp).addTransaction(entry('since $i', rnd.nextInt(90000) + 1, day: day));
      }
      for (final c in (await desk.select(desk.categories).get()).take(3)) {
        await ld.upsertCategory(c.toCompanion(false).copyWith(name: Value('${c.name} (renamed)')));
      }
      await ld.deleteBudget((await desk.select(desk.budgets).get()).first.id);
      // One bill goes up, then every bill due is posted.
      final accounts = {for (final a in await desk.select(desk.accounts).get()) a.id: a};
      final rules = [
        for (final r in await desk.select(desk.recurringRules).get())
          if (willPost(r, accounts[r.accountId]) && dueDates(r, DateTime.now()).$1.isNotEmpty) r,
      ];
      expect(rules, isNotEmpty);
      await ld.upsertRecurring(
        rules.first.toCompanion(false).copyWith(amountCents: Value(rules.first.amountCents + 100)),
      );
      final posted = await materializeRecurring(desk);
      expect(posted, greaterThan(0));
      await syncBoth();
      final before = await latestStamp(desk);

      final changed = await backups.replaceWith(backup);

      final want = await backupContent(backup);
      final live = await content(desk);
      final backupRules = want['recurring_rules']!;
      var bills = 0;
      for (final t in SyncCore.tables) {
        for (final MapEntry(key: id, value: row) in want[t]!.entries) {
          expect(live[t]![id], row, reason: '$t $id');
        }
        for (final MapEntry(key: id, value: row) in live[t]!.entries) {
          if (want[t]!.containsKey(id)) continue;
          if (row['deleted_at'] != null) continue;
          // The only live rows the backup lacks: bills due by now, exactly as
          // the backup's rule posts them.
          expect(t, 'transactions');
          final rule = backupRules[row['recurring_id']]!;
          expect(id, occurrenceId(rule['id']! as String, row['occurred_on']! as String));
          expect(row['amount_cents'], rule['amount_cents']);
          expect(row['note'], rule['note']);
          expect(row['category_id'], rule['category_id']);
          bills++;
        }
      }
      expect(bills, posted);
      expect(await dirtyRows(desk), changed);
      expect(
        DateTime.parse(
          (await desk.customSelect('SELECT MAX(updated_at) AS u FROM transactions WHERE dirty = 1').getSingle())
                  .data['u']!
              as String,
        ).isAfter(before),
        isTrue,
      );

      // Money, month by month, from raw SQL: the backup's, plus the bills.
      Future<Map<String, int>> monthly(AppDatabase db, String where) async => {
        for (final r
            in await db
                .customSelect(
                  'SELECT substr(occurred_on, 1, 7) AS m, SUM(COALESCE(base_cents, amount_cents)) AS s FROM transactions '
                  "WHERE deleted_at IS NULL AND type = 'expense' AND $where GROUP BY m",
                )
                .get())
          r.data['m'] as String: r.data['s'] as int,
      };
      final copy = File('${backup.path}.sum')..writeAsBytesSync(backup.readAsBytesSync());
      final old = AppDatabase.memory(NativeDatabase(copy));
      final expected = await monthly(old, '1');
      await old.close();
      copy.deleteSync();
      final backupIds = want['transactions']!.keys.toSet();
      for (final MapEntry(key: m, value: v) in (await monthly(
        desk,
        'id NOT IN (${backupIds.map((id) => "'$id'").join(',')})',
      )).entries) {
        expected[m] = (expected[m] ?? 0) + v;
      }
      expect(await monthly(desk, '1'), expected);

      await syncBoth();
      expect(await content(phone, stamps: true), await content(desk, stamps: true));
      expect(await monthly(phone, '1'), expected);
    },
  );

  group('retention', () {
    String day(DateTime d) => '${d.year}${'${d.month}'.padLeft(2, '0')}${'${d.day}'.padLeft(2, '0')}';

    test('14 days, the oldest of 8 weeks and 12 months, from names spanning 14 months; saved ones kept apart', () {
      final names = <String>[
        for (
          var d = DateTime.utc(2025, 10, 15);
          !d.isAfter(DateTime.utc(2026, 12, 18));
          d = d.add(const Duration(days: 1))
        )
          'juno-${day(d)}-090000-120.sqlite',
        // A second, forced one today.
        'juno-20261218-213000-456.sqlite',
        // Saved on purpose, twelve of them over the period.
        for (final (i, d) in [
          '20251020',
          '20251201',
          '20260115',
          '20260301',
          '20260410',
          '20260520',
          '20260630',
          '20260801',
          '20260915',
          '20261031',
          '20261120',
          '20261217',
        ].indexed)
          'juno-$d-100000-before-change-$i.sqlite',
        // Not named by Juno: never removed.
        'my copy.sqlite',
      ];
      final kept = Backups.retain(names);
      final want = {
        // The newest 14 daily.
        'juno-20261218-213000-456.sqlite',
        for (var d = 6; d <= 18; d++) 'juno-202612${'$d'.padLeft(2, '0')}-090000-120.sqlite',
        // The oldest of each of the last 8 ISO weeks (Mondays; 7 and 14 Dec
        // are among the 14 already).
        for (final d in ['20261130', '20261123', '20261116', '20261109', '20261102', '20261026'])
          'juno-$d-090000-120.sqlite',
        // The oldest of each of the last 12 months: the 1sts, Jan–Dec 2026.
        for (var m = 1; m <= 12; m++) 'juno-2026${'$m'.padLeft(2, '0')}01-090000-120.sqlite',
        // The newest 10 saved.
        for (final (i, d) in [
          '20260115',
          '20260301',
          '20260410',
          '20260520',
          '20260630',
          '20260801',
          '20260915',
          '20261031',
          '20261120',
          '20261217',
        ].indexed)
          'juno-$d-100000-before-change-${i + 2}.sqlite',
        'my copy.sqlite',
      };
      expect(kept, want);
      expect(kept.length, 14 + 6 + 12 + 10 + 1);
    });

    test('ISO weeks across New Year and a Beirut clock change', () {
      expect(Backups.isoWeek(DateTime(2027)), 202653, reason: '1 Jan 2027 is in 2026’s week 53');
      expect(Backups.isoWeek(DateTime(2024, 12, 30)), 202501);
      expect(Backups.isoWeek(DateTime(2026, 12, 18)), 202651);
      // 29 Mar 2026: Beirut's clocks skip from 00:00 to 01:00.
      final p = Backups.parseName('juno-20260329-003000-000.sqlite')!;
      expect((p.at.year, p.at.month, p.at.day), (2026, 3, 29));
      expect(Backups.isoWeek(p.at), 202613);
    });

    test('a debug build’s (or any other database’s) backups live apart from the real ones', () {
      expect(Backups.folderFor('juno'), 'backups');
      expect(Backups.folderFor('juno-dev'), 'backups-juno-dev');
      expect(Backups.folderFor('demo'), 'backups-demo');
    });

    test('names: labels are cleaned, and never read as the milliseconds', () {
      expect(Backups.cleanLabel('Before categories!'), 'before-categories');
      expect(Backups.cleanLabel('123'), 'at-123');
      expect(Backups.cleanLabel('قبل التصنيف'), 'saved');
      expect(Backups.parseName('juno-20261218-213000-before-categories.sqlite')?.label, 'before-categories');
      expect(Backups.parseName('juno-20261218-213000-123.sqlite')?.label, isNull);
      expect(Backups.parseName('juno-20261218-213000-123-at-123.sqlite')?.label, 'at-123');
      expect(Backups.parseName('juno-20261218-213000-2026-import.sqlite')?.label, '2026-import');
      expect(Backups.parseName('notes.sqlite'), isNull);
    });

    test('saved snapshots survive weeks of daily ones; the daily due check ignores them', () async {
      await ledger();
      final saved = await withClock(
        Clock.fixed(DateTime(2026, 11, 1, 9)),
        () => backups.snapshot(label: 'Before categories'),
      );
      expect(saved.path, endsWith('-before-categories.sqlite'));
      // A saved snapshot taken today doesn't stand in for today's daily one.
      expect(await withClock(Clock.fixed(DateTime(2026, 11, 1, 10)), backups.snapshotIfDue), isNotNull);
      for (var d = 2; d <= 60; d++) {
        await withClock(Clock.fixed(DateTime(2026, 11, d, 9)), backups.snapshotIfDue);
      }
      final all = await backups.list();
      expect(saved.existsSync(), isTrue);
      expect(all.where((b) => b.label != null), hasLength(1));
      final daily = all.where((b) => b.label == null).map((b) => b.name).toSet();
      expect(daily, Backups.retain(daily));
      expect(daily.length, lessThanOrEqualTo(Backups.keep + Backups.keepWeeks + Backups.keepMonths));
      expect(daily, contains('juno-20261101-100000-000.sqlite'), reason: 'November’s oldest');
    });
  });

  testWidgets('Backups screen: saved copies shown apart; Replace warns, then puts the deleted entry back', (
    tester,
  ) async {
    final tmp = Directory.systemTemp.createTempSync('juno-screen');
    Backups.directory = tmp;
    addTearDown(() {
      Backups.directory = null;
      tmp.deleteSync(recursive: true);
    });
    final h = await boot(
      tester,
      demo: false,
      setup: (db) async {
        final l = Ledger(db);
        final id = await l.addTransaction(entry('groceries', 5400));
        await Backups(db).snapshot(label: 'before-categories');
        await l.deleteTransaction(id);
      },
    );
    await h.go('/settings/backups');
    await h.settle();
    expect(find.text('SAVED BEFORE A CHANGE'), findsOneWidget);
    expect(find.textContaining('Before categories'), findsOneWidget);

    await tester.tap(find.text('Restore…').first);
    await h.settle();
    expect(find.text('Bring back missing entries'), findsOneWidget);
    await tester.tap(find.text('Replace with this backup'));
    await h.settle();
    expect(find.textContaining('entries added since are removed'), findsOneWidget);
    expect(find.textContaining('edits since are undone'), findsOneWidget);
    expect(find.textContaining('saved first'), findsOneWidget);
    await tester.tap(find.text('Replace'));
    await h.settle(20);

    expect(await count(h, "SELECT COUNT(*) AS n FROM transactions WHERE deleted_at IS NULL AND note = 'groceries'"), 1);
    expect(find.textContaining('Before restore'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await h.dispose();
  });
}
