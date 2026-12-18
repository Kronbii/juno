// Back Tap entries over months of use: nothing is ever dropped silently,
// one bad item never blocks the rest, old Shortcuts still file sensibly,
// and the account picked is the one you put first.
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juno/core/db/database.dart';
import 'package:juno/core/db/seed.dart';
import 'package:juno/core/ios/intent_inbox.dart';

void main() {
  late AppDatabase db;
  setUp(() async {
    db = AppDatabase.memory(NativeDatabase.memory());
    await db.customSelect('SELECT 1').get();
  });
  tearDown(() => db.close());

  Future<int> count() async =>
      (await db.customSelect('SELECT COUNT(*) AS n FROM transactions').getSingle()).read<int>('n');

  test('an item that can’t become an entry is kept for you, and the rest still import', () async {
    final unfinished = <InboxItem>[];
    final added = await IntentInbox.importItems(db, const [
      InboxItem(id: 'a1', text: 'coffee at kalei'), // no amount
      InboxItem(id: 'a2', amount: 5, currency: 'XYZ', note: 'odd'), // no account, no rate
      InboxItem(id: 'a3', amount: 12, note: 'lunch', scope: 'personal'),
    ], onUnfinished: unfinished.add);
    expect(added, 1);
    expect(await count(), 1);
    expect(unfinished.map((i) => i.id), ['a1', 'a2']);

    await IntentInbox.keepUnfinished(db, unfinished);
    await IntentInbox.keepUnfinished(db, unfinished); // twice: still once each
    var waiting = await IntentInbox.watchUnfinished(db).first;
    expect(waiting.map((i) => i.id), ['a1', 'a2']);

    // Finished on another device under the same id: it drops off here too.
    await db
        .into(db.transactions)
        .insert(
          TransactionsCompanion.insert(
            id: const Value('a1'),
            type: TxType.expense,
            scope: Scope.personal,
            amountCents: 400,
            accountId: seedId('acct:checking'),
            occurredOn: '2026-12-18',
          ),
        );
    waiting = await IntentInbox.watchUnfinished(db).first;
    expect(waiting.map((i) => i.id), ['a2']);
    await IntentInbox.dismissUnfinished(db, 'a2');
    expect(await IntentInbox.watchUnfinished(db).first, isEmpty);
  });

  test('the account is the first in your order, not the first to sync in', () async {
    // Savings arrives first by row order, but sits third in your list.
    await db.customStatement('DELETE FROM accounts');
    for (final (id, name, kind, sort) in [
      ('s', 'Savings', 'savings', 2),
      ('c', 'Checking', 'checking', 0),
      ('h', 'Cash', 'cash', 1),
    ]) {
      await db.customStatement(
        "INSERT INTO accounts (id, created_at, updated_at, dirty, name, kind, opening_balance_cents, currency, archived, sort) "
        "VALUES (?, '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z', 0, ?, ?, 0, 'USD', 0, ?)",
        [id, name, kind, sort],
      );
    }
    await IntentInbox.importItems(db, const [InboxItem(id: 'b1', amount: 3, note: 'water')]);
    final row = await db.customSelect("SELECT account_id FROM transactions WHERE id = 'b1'").getSingle();
    expect(row.read<String>('account_id'), 'c');
  });

  group('categories named by older Shortcuts', () {
    late List<Category> cats;
    setUp(() async => cats = await db.select(db.categories).get());

    test('a renamed one is read as the list category it became', () {
      expect(IntentInbox.withKnownCategory(const InboxItem(id: 'x', category: 'Coffee'), cats).category, 'Outings');
      expect(
        IntentInbox.withKnownCategory(const InboxItem(id: 'x', category: 'Utilities'), cats).category,
        'Electricity',
      );
      expect(IntentInbox.withKnownCategory(const InboxItem(id: 'x', category: 'Rent'), cats).category, 'Rent');
    });

    test('an unknown one is dropped so the note decides, and kept as the note when there is none', () {
      final a = IntentInbox.withKnownCategory(const InboxItem(id: 'x', category: 'Zzz', note: 'thing'), cats);
      expect(a.category, isNull);
      expect(a.note, 'thing');
      final b = IntentInbox.withKnownCategory(const InboxItem(id: 'x', category: 'Pet food'), cats);
      expect(b.category, isNull);
      expect(b.note, 'Pet food');
    });
  });
}
