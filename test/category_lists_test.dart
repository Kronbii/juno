// The move to two scopes and the December 2026 starter lists, checked on a
// made-up ledger shaped like a real one from the old app: renamed seed
// categories, a custom household "Other", "Other Personal", a third-scope
// entry, Utilities that are partly maintenance, and a few entries filed in
// the "wrong" scope. Totals are checked with raw SQL, not the app's maths.
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juno/core/db/category_restructure.dart';
import 'package:juno/core/db/database.dart';
import 'package:juno/core/db/ledger.dart';
import 'package:juno/core/db/seed.dart';
import 'package:juno/core/sync/sync_engine.dart';
import 'package:uuid/uuid.dart';

import 'support/fake_remote.dart';

final _t0 = DateTime.utc(2026, 10, 19, 12);
String _id(String k) => const Uuid().v5(Namespace.url.value, 'juno:test:$k');

/// The old app's seeded categories, as a long-time user left them:
/// (id key, name now, scope, deleted). Ids are the old seed ids
/// (`seedId('cat:<seed name>')`), so renames look exactly as they do in
/// the wild.
const _oldCategories = [
  ('Groceries', 'Groceries', 'household', false),
  ('Dining', 'Outings', 'personal', false),
  ('Coffee', 'Coffee', 'personal', true),
  ('Transport', 'Motorcycle', 'personal', false),
  ('Fuel', 'Transportation', 'personal', false),
  ('Rent', 'Rent', 'household', false),
  ('Utilities', 'Utilities', 'household', false),
  ('Internet & phone', 'Internet & phone', 'household', false),
  ('Subscriptions', 'Subscriptions', 'personal', false),
  ('Shopping', 'Shopping', 'personal', false),
  ('Entertainment', 'Dates', 'personal', false),
  ('Other', 'Other Personal', 'personal', false),
  ('Health', 'Health', 'personal', true),
];

String _old(String seedName) => seedId('cat:$seedName');
final _householdOther = _id('cat:household-other');

/// (key, scope, old category id, note, cents) → expected (scope, name).
final _entries = [
  ('rent', 'household', _old('Rent'), '', 60000, ('household', 'Rent')),
  ('net', 'household', _old('Internet & phone'), 'fibre', 5000, ('household', 'Internet')),
  ('gen1', 'household', _old('Utilities'), 'generator fees', 9000, ('household', 'Electricity')),
  ('gen2', 'household', _old('Utilities'), '', 20000, ('household', 'Electricity')),
  ('fix1', 'household', _old('Utilities'), 'house maintenance', 4000, ('household', 'Maintenance')),
  ('fix2', 'household', _old('Utilities'), 'plumber repair', 3000, ('household', 'Maintenance')),
  ('groc-h', 'household', _old('Groceries'), 'market', 4100, ('household', 'Groceries')),
  ('groc-p', 'personal', _old('Groceries'), 'snacks', 1000, ('personal', 'Groceries')),
  ('shop-h', 'household', _old('Shopping'), 'curtains', 6000, ('household', 'Other')),
  ('shop-p', 'personal', _old('Shopping'), 'shoes', 3000, ('personal', 'Shopping')),
  ('moto', 'personal', _old('Transport'), 'fuel', 1700, ('personal', 'Transportation')),
  ('taxi', 'personal', _old('Fuel'), 'taxi', 900, ('personal', 'Transportation')),
  ('out', 'personal', _old('Dining'), 'lunch', 1200, ('personal', 'Outings')),
  ('date', 'personal', _old('Entertainment'), 'cinema', 2000, ('personal', 'Dates')),
  ('subs', 'personal', _old('Subscriptions'), 'music', 999, ('personal', 'Subscriptions')),
  ('oth-p', 'personal', _old('Other'), 'haircut', 1500, ('personal', 'Other')),
  ('oth-h', 'household', _householdOther, 'school', 8000, ('household', 'Other')),
  ('third', 'other', _old('Other'), 'a gift', 5000, ('personal', 'Other')),
];

Future<AppDatabase> _oldLedger() async {
  final db = AppDatabase.memory(NativeDatabase.memory());
  await db.customSelect('SELECT 1').get();
  // Forget the new install's starters and its "born restructured" mark.
  await db.delete(db.categories).go();
  await db.clearMeta(restructuredKey);
  for (final (i, (seedName, name, scope, deleted)) in _oldCategories.indexed) {
    await db
        .into(db.categories)
        .insert(
          CategoriesCompanion.insert(
            id: Value(_old(seedName)),
            createdAt: Value(_t0),
            updatedAt: Value(_t0),
            deletedAt: Value(deleted ? _t0 : null),
            name: name,
            icon: 'dots',
            colorIndex: i % 8,
            kind: CategoryKind.expense,
            scope: Value(Scope.values.byName(scope)),
            sort: Value(i),
            dirty: const Value(false),
          ),
        );
  }
  await db
      .into(db.categories)
      .insert(
        CategoriesCompanion.insert(
          id: Value(_householdOther),
          createdAt: Value(_t0),
          updatedAt: Value(_t0),
          name: 'Other',
          icon: 'dots',
          colorIndex: 0,
          kind: CategoryKind.expense,
          scope: const Value(Scope.household),
          sort: const Value(20),
          dirty: const Value(false),
        ),
      );
  for (final name in ['Salary', 'Freelance', 'Other income']) {
    await db
        .into(db.categories)
        .insert(
          CategoriesCompanion.insert(
            id: Value(seedId('cat:$name')),
            createdAt: Value(_t0),
            updatedAt: Value(_t0),
            name: name,
            icon: 'plus',
            colorIndex: 3,
            kind: CategoryKind.income,
            dirty: const Value(false),
          ),
        );
  }
  for (final (k, scope, cat, note, cents, _) in _entries) {
    await db
        .into(db.transactions)
        .insert(
          TransactionsCompanion.insert(
            id: Value(_id(k)),
            createdAt: Value(_t0),
            updatedAt: Value(_t0),
            type: TxType.expense,
            scope: Scope.values.byName(scope),
            amountCents: cents,
            accountId: seedId('acct:checking'),
            categoryId: Value(cat),
            occurredOn: '2026-11-0${1 + k.length % 9}',
            note: Value(note),
            dirty: const Value(false),
          ),
        );
  }
  await db
      .into(db.transactions)
      .insert(
        TransactionsCompanion.insert(
          id: Value(_id('salary')),
          createdAt: Value(_t0),
          updatedAt: Value(_t0),
          type: TxType.income,
          scope: Scope.personal,
          amountCents: 200000,
          accountId: seedId('acct:checking'),
          categoryId: Value(seedId('cat:Salary')),
          occurredOn: '2026-11-01',
          dirty: const Value(false),
        ),
      );
  await db.setMeta('quick.filing.tries.${_id('oth-p')}', '2');
  return db;
}

/// (count, total cents) of live expenses per scope, by raw SQL.
Future<Map<String, (int, int)>> _byScope(AppDatabase db) async => {
  for (final r in await db.customSelect('''
    SELECT scope, COUNT(*) AS n, SUM(amount_cents) AS c FROM transactions
    WHERE deleted_at IS NULL AND type = 'expense' GROUP BY scope''').get())
    r.read<String>('scope'): (r.read<int>('n'), r.read<int>('c')),
};

/// Each live entry's (scope, category name), by raw SQL.
Future<Map<String, (String, String)>> _filing(AppDatabase db) async => {
  for (final r in await db.customSelect('''
    SELECT t.id AS id, t.scope AS scope, c.name AS name FROM transactions t
    JOIN categories c ON c.id = t.category_id WHERE t.deleted_at IS NULL''').get())
    r.read<String>('id'): (r.read<String>('scope'), r.read<String>('name')),
};

Future<List<(String, String)>> _lists(AppDatabase db) async => [
  for (final r in await db.customSelect('''
    SELECT default_scope AS scope, name FROM categories
    WHERE deleted_at IS NULL AND kind = 'expense' ORDER BY sort''').get())
    (r.read<String>('scope'), r.read<String>('name')),
];

Future<List<Map<String, Object?>>> _dump(AppDatabase db, String table) async => [
  for (final r in await db.customSelect('SELECT * FROM $table ORDER BY id').get())
    {
      for (final e in r.data.entries)
        if (e.key != 'dirty') e.key: e.value,
    },
];

void main() {
  group('moving an old ledger to the two lists', () {
    test('every entry lands in its scope’s list as decided; nothing changes scope but the retired one', () async {
      final db = await _oldLedger();
      addTearDown(db.close);
      final before = await _byScope(db);
      final report = await restructureCategories(db);
      expect(report, isNotNull);
      final filing = await _filing(db);
      for (final (k, _, _, note, _, (scope, name)) in _entries) {
        expect(filing[_id(k)], (scope, name), reason: '$k ("$note")');
      }
      final after = await _byScope(db);
      // The third scope's one entry is now personal; the rest stay put, to
      // the cent.
      final third = _entries.firstWhere((e) => e.$1 == 'third').$5;
      expect(after['household'], before['household']);
      expect(after['personal'], (before['personal']!.$1 + 1, before['personal']!.$2 + third));
      expect(after.containsKey('other'), isFalse);
      // Income is untouched.
      expect(filing[_id('salary')], ('personal', 'Salary'));
    });

    test('the lists are exactly the chosen ones, in order; renamed rows keep their ids', () async {
      final db = await _oldLedger();
      addTearDown(db.close);
      await restructureCategories(db);
      expect(await _lists(db), [
        for (final s in starterCategories.where((s) => s.kind == CategoryKind.expense)) (s.scope.name, s.name),
      ]);
      Future<String?> nameOf(String id) async => (await (db.select(
        db.categories,
      )..where((c) => c.id.equals(id) & c.deletedAt.isNull())).getSingleOrNull())?.name;
      // Renamed, not replaced: older app versions still find them.
      expect(await nameOf(_old('Utilities')), 'Electricity');
      expect(await nameOf(_old('Internet & phone')), 'Internet');
      expect(await nameOf(_old('Other')), 'Other');
      expect(await nameOf(_old('Dining')), 'Outings');
      // Folded: Motorcycle's entries went to Transportation, and an older
      // app version filing there later is redirected after sync.
      expect(await nameOf(_old('Transport')), isNull);
      expect(await db.meta('category.merged.${_old('Transport')}'), _old('Fuel'));
    });

    test('runs once, and clears the old AI counters that stranded entries', () async {
      final db = await _oldLedger();
      addTearDown(db.close);
      await restructureCategories(db);
      final snapshot = await _dump(db, 'transactions');
      expect(await restructureCategories(db), isNull);
      expect(await _dump(db, 'transactions'), snapshot);
      expect(await db.meta('quick.filing.tries.${_id('oth-p')}'), isNull);
    });

    test('every write is stamped just after what it replaces and goes out on the next sync', () async {
      final db = await _oldLedger();
      addTearDown(db.close);
      await restructureCategories(db);
      final changed = await db.customSelect('SELECT updated_at, dirty FROM transactions WHERE dirty = 1').get();
      expect(changed, isNotEmpty);
      for (final r in changed) {
        expect(DateTime.parse(r.read<String>('updated_at')), _t0.add(const Duration(milliseconds: 1)));
      }
      final remote = FakeRemote();
      await SyncCore(db, remote).run();
      final waiting = await db.customSelect('SELECT COUNT(*) AS n FROM transactions WHERE dirty = 1').getSingle();
      expect(waiting.read<int>('n'), 0);
      expect(remote.tables['transactions']![_id('shop-h')]!['category_id'], _householdOther);
    });

    test('two devices that restructure the same ledger write identical rows', () async {
      final a = await _oldLedger();
      final b = await _oldLedger();
      addTearDown(a.close);
      addTearDown(b.close);
      await restructureCategories(a);
      await restructureCategories(b);
      for (final t in ['categories', 'transactions', 'recurring_rules', 'budgets']) {
        expect(await _dump(a, t), await _dump(b, t), reason: t);
      }
    });

    test('a device that restructures late never undoes an edit made since on another', () async {
      final remote = FakeRemote();
      final early = await _oldLedger();
      final late = await _oldLedger();
      addTearDown(early.close);
      addTearDown(late.close);
      await restructureCategories(early);
      await SyncCore(early, remote).run();
      // You then move the curtains to Maintenance on the early device.
      final maintenance = (await (early.select(
        early.categories,
      )..where((c) => c.name.equals('Maintenance') & c.deletedAt.isNull())).getSingle()).id;
      await Ledger(early).updateTransaction(_id('shop-h'), TransactionsCompanion(categoryId: Value(maintenance)));
      await SyncCore(early, remote).run();
      // The other device restructures its old copy only now, then syncs.
      await restructureCategories(late);
      await SyncCore(late, remote).run();
      await SyncCore(early, remote).run();
      expect((await _filing(late))[_id('shop-h')], ('household', 'Maintenance'));
      expect((await _filing(early))[_id('shop-h')], ('household', 'Maintenance'));
    });

    test('budgets follow their category, and two that meet become one', () async {
      final db = await _oldLedger();
      addTearDown(db.close);
      for (final (k, cat, cents) in [('b1', _old('Transport'), 5000), ('b2', _old('Fuel'), 7000)]) {
        await db
            .into(db.budgets)
            .insert(
              BudgetsCompanion.insert(
                id: Value(_id(k)),
                createdAt: Value(_t0),
                updatedAt: Value(_t0),
                categoryId: Value(cat),
                scope: const Value(Scope.personal),
                limitCents: cents,
              ),
            );
      }
      await restructureCategories(db);
      final live = await (db.select(db.budgets)..where((b) => b.deletedAt.isNull())).get();
      expect(live, hasLength(1));
      expect(live.single.categoryId, _old('Fuel'));
      expect(live.single.limitCents, 12000);
    });
  });

  group('after the move', () {
    test(
      'an older app version’s entries are put right on sync: retired scope, folded or cross-scope category',
      () async {
        final db = await _oldLedger();
        addTearDown(db.close);
        await restructureCategories(db);
        final later = _t0.add(const Duration(days: 30));
        Future<void> arrive(String k, Scope scope, String category) => db
            .into(db.transactions)
            .insert(
              TransactionsCompanion.insert(
                id: Value(_id(k)),
                createdAt: Value(later),
                updatedAt: Value(later),
                type: TxType.expense,
                scope: scope,
                amountCents: 700,
                accountId: seedId('acct:checking'),
                categoryId: Value(category),
                occurredOn: '2026-12-01',
                dirty: const Value(false),
              ),
            );
        await arrive('late-third', Scope.other, _old('Other'));
        await arrive('late-moto', Scope.personal, _old('Transport'));
        await arrive('late-rent', Scope.personal, _old('Rent'));
        await Ledger(db).remapMergedCategories();
        await conformCategories(db);
        final filing = await _filing(db);
        expect(filing[_id('late-third')], ('personal', 'Other'));
        expect(filing[_id('late-moto')], ('personal', 'Transportation'));
        expect(filing[_id('late-rent')], ('personal', 'Other'), reason: 'a personal entry never lands in Rent');
      },
    );

    test('a new device’s untouched starters fold into your categories once they sync in', () async {
      final remote = FakeRemote();
      final laptop = await _oldLedger();
      addTearDown(laptop.close);
      // The ledger was on the server long before the move.
      for (final t in ['categories', 'transactions']) {
        await laptop.customStatement('UPDATE $t SET dirty = 1');
      }
      await SyncCore(laptop, remote).run();
      await restructureCategories(laptop);
      await SyncCore(laptop, remote).run();
      // A fresh phone seeds the starter list, then pulls your ledger.
      final phone = AppDatabase.memory(NativeDatabase.memory());
      addTearDown(phone.close);
      await phone.customSelect('SELECT 1').get();
      final core = SyncCore(phone, remote);
      await core.run();
      await Ledger(phone).remapMergedCategories();
      final lists = await _lists(phone);
      expect(lists.toSet(), hasLength(lists.length), reason: 'no name twice in one scope: $lists');
      expect(lists.length, starterCategories.where((s) => s.kind == CategoryKind.expense).length);
      expect(await _filing(phone), await _filing(laptop));
    });

    test('Utilities notes: repairs are Maintenance, everything else Electricity', () {
      expect(starterNameFor('Utilities', note: 'generator'), 'Electricity');
      expect(starterNameFor('Utilities'), 'Electricity');
      expect(starterNameFor('Utilities', note: 'House maintanance'), 'Maintenance');
      expect(starterNameFor('utilities ', note: 'fix the leak'), 'Maintenance');
      expect(starterNameFor('My own category'), isNull, reason: 'yours stays as it is');
    });
  });
}
