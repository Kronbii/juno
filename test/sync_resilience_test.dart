// Sync over months of real use: bills posting between syncs, a server that
// stops answering mid-run, and what the status line says when it fails.
import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juno/core/db/database.dart';
import 'package:juno/core/db/ledger.dart';
import 'package:juno/core/db/seed.dart';
import 'package:juno/core/sync/sync_engine.dart';
import 'package:juno/features/plan/recurrence.dart';

import 'support/fake_remote.dart';

Future<String> _nextDue(AppDatabase db) async => (await db.select(db.recurringRules).getSingle()).nextDue;

Future<AppDatabase> _device() async {
  final db = AppDatabase.memory(NativeDatabase.memory());
  addTearDown(db.close);
  return db;
}

Future<void> _addRule(AppDatabase db) => db
    .into(db.recurringRules)
    .insert(
      RecurringRulesCompanion.insert(
        id: const Value('01a15560-0000-7000-8000-000000000001'),
        type: TxType.expense,
        scope: Scope.personal,
        amountCents: 999,
        accountId: seedId('acct:checking'),
        frequency: Frequency.monthly,
        anchorDate: '2026-10-19',
        nextDue: '2026-11-19',
      ),
    );

void main() {
  group('a bill’s next due date', () {
    test('survives every later sync once the bill has posted', () async {
      final db = await _device();
      final remote = FakeRemote();
      await _addRule(db);
      await SyncCore(db, remote).run();
      expect(await materializeRecurring(db, now: DateTime(2026, 12, 15, 12)), 1);
      expect(await _nextDue(db), '2026-12-19');
      // Pulls re-read the newest rows every run (the overlap window), so
      // the rule comes back each time with the server's older date.
      for (var i = 0; i < 3; i++) {
        await SyncCore(db, remote).run();
        expect(await _nextDue(db), '2026-12-19', reason: 'sync $i put the bill back on a posted day');
      }
      // Oracle: only the Nov posting exists (Dec 19 isn't due on the 15th),
      // once, and another materialise after the syncs posts nothing.
      expect(await materializeRecurring(db, now: DateTime(2026, 12, 15, 12)), 0);
      final rows = await db.customSelect('SELECT occurred_on FROM transactions WHERE recurring_id IS NOT NULL').get();
      expect(rows.map((r) => r.read<String>('occurred_on')).toList(), ['2026-11-19']);
    });

    test('still follows a real edit made on another device', () async {
      final remote = FakeRemote();
      final laptop = await _device();
      final phone = await _device();
      await _addRule(laptop);
      await SyncCore(laptop, remote).run();
      await SyncCore(phone, remote).run();
      await materializeRecurring(laptop, now: DateTime(2026, 12, 15, 12));
      // The phone moves the bill to the 25th: a real edit, newer.
      await phone
          .update(phone.recurringRules)
          .write(
            RecurringRulesCompanion(
              nextDue: const Value('2026-12-25'),
              anchorDate: const Value('2026-12-25'),
              updatedAt: Value(DateTime.now().toUtc().add(const Duration(seconds: 5))),
              dirty: const Value(true),
            ),
          );
      await SyncCore(phone, remote).run();
      await SyncCore(laptop, remote).run();
      expect(await _nextDue(laptop), '2026-12-25');
    });
  });

  test('an attachment marked uploaded stays uploaded when an older copy comes back', () async {
    final db = await _device();
    final remote = FakeRemote();
    await db
        .into(db.attachments)
        .insert(
          AttachmentsCompanion.insert(
            id: const Value('a1'),
            transactionId: 't1',
            fileName: 'r.jpg',
            mime: 'image/jpeg',
            sizeBytes: 10,
          ),
        );
    await SyncCore(db, remote).run();
    // Uploading flips the flag locally without an edit stamp.
    await db.customStatement("UPDATE attachments SET uploaded = 1 WHERE id = 'a1'");
    await SyncCore(db, remote).run();
    final row = await db.customSelect("SELECT uploaded FROM attachments WHERE id = 'a1'").getSingle();
    expect(row.read<int>('uploaded'), 1);
  });

  group('a server that stops answering', () {
    late Duration saved;
    setUp(() {
      saved = SyncCore.callTimeout;
      SyncCore.callTimeout = const Duration(milliseconds: 50);
    });
    tearDown(() => SyncCore.callTimeout = saved);

    test('fails the run instead of hanging, and the next run catches up', () async {
      final db = await _device();
      final remote = FakeRemote()..hang = true;
      await db
          .into(db.transactions)
          .insert(
            TransactionsCompanion.insert(
              type: TxType.expense,
              scope: Scope.personal,
              amountCents: 1200,
              accountId: seedId('acct:checking'),
              occurredOn: '2026-12-18',
            ),
          );
      final core = SyncCore(db, remote);
      final started = DateTime.now();
      await core.run().timeout(const Duration(seconds: 10));
      expect(DateTime.now().difference(started), lessThan(const Duration(seconds: 5)));
      expect(core.failures, greaterThan(0));
      expect(core.firstError, isA<TimeoutException>());
      final waiting = await db
          .customSelect('SELECT COUNT(*) AS n FROM transactions WHERE dirty = 1 AND amount_cents = 1200')
          .getSingle();
      expect(waiting.read<int>('n'), 1, reason: 'nothing is marked pushed when the push timed out');

      remote.hang = false;
      final next = SyncCore(db, remote);
      await next.run();
      expect(next.failures, 0);
      expect(remote.tables['transactions']!.values.where((r) => r['amount_cents'] == 1200), hasLength(1));
    });
  });

  // Sync writes with raw SQL, which drift's live queries don't notice by
  // themselves: the badge kept saying "1 waiting to sync" long after the
  // entry had gone up, and entries pulled from the phone stayed off screen.
  group('screens follow what sync does', () {
    TransactionsCompanion lunch() => TransactionsCompanion.insert(
      type: TxType.expense,
      scope: Scope.personal,
      amountCents: 1200,
      accountId: seedId('acct:checking'),
      occurredOn: '2026-12-28',
    );

    test('"1 waiting to sync" goes away once the entry is up', () async {
      final db = await _device();
      final remote = FakeRemote();
      final seen = <int>[];
      final sub = Ledger(db).watchWaitingEntries().listen(seen.add);
      addTearDown(sub.cancel);
      await pumpEventQueue();
      await Ledger(db).addTransaction(lunch());
      await pumpEventQueue();
      expect(seen.last, 1);
      await SyncCore(db, remote).run();
      await pumpEventQueue();
      expect(remote.tables['transactions'], hasLength(1));
      expect(seen.last, 0);
    });

    test('an entry from another device shows without touching anything', () async {
      final remote = FakeRemote();
      final phone = await _device();
      final laptop = await _device();
      await SyncCore(laptop, remote).run();
      final seen = <int>[];
      final sub = Ledger(laptop).watchTransactions(const TxQuery()).listen((t) => seen.add(t.length));
      addTearDown(sub.cancel);
      await pumpEventQueue();
      expect(seen.last, 0);
      await Ledger(phone).addTransaction(lunch());
      await SyncCore(phone, remote).run();
      await SyncCore(laptop, remote).run();
      await pumpEventQueue();
      expect(seen.last, 1);
    });
  });

  group('the status line', () {
    test('says the server is unreachable, not a count of tables', () {
      expect(describeSyncError(TimeoutException('x'), 10), contains('Couldn’t reach'));
      expect(describeSyncError(const SocketException('Failed host lookup'), 10), contains('Couldn’t reach'));
      expect(describeSyncError(Exception('ClientException: Connection closed'), 3), contains('Couldn’t reach'));
    });
    test('asks to sign in again when the session is gone', () {
      expect(describeSyncError(Exception('JWT expired'), 1), contains('Sign in again'));
    });
    test('otherwise counts what failed', () {
      expect(describeSyncError(Exception('row rejected by server'), 2), contains('(2)'));
    });
  });
}
