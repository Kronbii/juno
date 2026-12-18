import 'dart:async';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juno/core/db/database.dart';
import 'package:juno/core/db/ledger.dart';
import 'package:juno/core/db/seed.dart';
import 'package:juno/core/deeplink/quick_add.dart';
import 'package:juno/core/money.dart';
import 'package:juno/core/providers.dart';
import 'package:juno/features/add/entry_sheet.dart';
import 'package:juno/features/import/csv_import.dart';

import 'support/harness.dart';
import 'support/starter_keys.dart';

// Categories each belong to one scope; the scope of every expense is its
// category's. These tests hold every way in that could break the rule. The
// move from the old shape is in category_lists_test.dart.

String key(String k) => seedId('cat:${starterKey(k)}');

TransactionsCompanion _spend(String category, Scope scope, {int cents = 1000}) => TransactionsCompanion.insert(
  type: TxType.expense,
  scope: scope,
  amountCents: cents,
  accountId: seedId('acct:cash'),
  categoryId: Value(category),
  occurredOn: Day.today(),
);

/// Live expenses whose category belongs to another scope.
Future<List<String>> _crossed(AppDatabase db) async => [
  for (final r in await db.customSelect('''
    SELECT t.id FROM transactions t JOIN categories c ON c.id = t.category_id
    WHERE t.deleted_at IS NULL AND t.type = 'expense' AND c.kind = 'expense' AND c.default_scope <> t.scope
    UNION ALL
    SELECT r.id FROM recurring_rules r JOIN categories c ON c.id = r.category_id
    WHERE r.deleted_at IS NULL AND r.type = 'expense' AND c.kind = 'expense' AND c.default_scope <> r.scope
  ''').get())
    r.read<String>('id'),
];

void main() {
  group('every write keeps spending in its category’s scope', () {
    late AppDatabase db;
    late Ledger l;
    setUp(() async {
      db = AppDatabase.memory(NativeDatabase.memory());
      await db.customSelect('SELECT 1').get();
      l = Ledger(db);
    });
    tearDown(() => db.close());

    Future<Transaction> row(String id) => (db.select(db.transactions)..where((t) => t.id.equals(id))).getSingle();

    test('adding: the category decides the scope', () async {
      expect((await row(await l.addTransaction(_spend(key('Rent'), Scope.personal)))).scope, Scope.household);
      expect((await row(await l.addTransaction(_spend(key('Dates'), Scope.household)))).scope, Scope.personal);
      // Income keeps the scope it is given.
      final salary = await l.addTransaction(
        _spend(key('Salary'), Scope.household).copyWith(type: const Value(TxType.income)),
      );
      expect((await row(salary)).scope, Scope.household);
    });

    test('editing: a new category brings its scope; a new scope alone leaves the category behind', () async {
      final id = await l.addTransaction(_spend(key('Dates'), Scope.personal));
      await l.updateTransaction(id, TransactionsCompanion(categoryId: Value(key('Groceries'))));
      expect((await row(id)).scope, Scope.household);
      await l.updateTransaction(id, const TransactionsCompanion(scope: Value(Scope.personal)));
      final t = await row(id);
      expect(t.scope, Scope.personal);
      expect(t.categoryId, isNull);
      // The entry sheet sends every field back: an unchanged category with
      // a changed scope is a scope change.
      await l.updateTransaction(id, TransactionsCompanion(categoryId: Value(key('Dates'))));
      await l.updateTransaction(
        id,
        TransactionsCompanion(categoryId: Value(key('Dates')), scope: const Value(Scope.household)),
      );
      expect((await row(id)).categoryId, isNull);
      expect(await _crossed(db), isEmpty);
    });

    test('splitting: each part takes its category’s scope; amounts still add up', () async {
      final id = await l.addTransaction(_spend(key('Groceries'), Scope.household, cents: 10000));
      final parts = await l.splitTransaction(id, [
        (key('Groceries'), Scope.household, 6000),
        (key('Food & Outings'), Scope.household, 4000),
      ]);
      expect((await row(parts.last)).scope, Scope.personal);
      expect((await db.select(db.transactions).get()).fold(0, (a, t) => a + t.amountCents), 10000);
    });

    test('importing, recurring bills and budgets follow too', () async {
      await l.commitImport('x.csv', [_spend(key('Rent'), Scope.personal)]);
      expect((await db.select(db.transactions).get()).single.scope, Scope.household);
      final rule = await l.upsertRecurring(
        RecurringRulesCompanion.insert(
          type: TxType.expense,
          scope: Scope.personal,
          amountCents: 999,
          accountId: seedId('acct:cash'),
          categoryId: Value(key('household:Subscriptions')),
          frequency: Frequency.monthly,
          anchorDate: Day.today(),
          nextDue: Day.today(),
        ),
      );
      expect(
        (await (db.select(db.recurringRules)..where((r) => r.id.equals(rule))).getSingle()).scope,
        Scope.household,
      );
      final budget = await l.upsertBudget(
        BudgetsCompanion.insert(categoryId: Value(key('Dates')), scope: const Value(Scope.household), limitCents: 1),
      );
      expect((await (db.select(db.budgets)..where((b) => b.id.equals(budget))).getSingle()).scope, Scope.personal);
      expect(await _crossed(db), isEmpty);
    });

    test('moving a category to another scope moves everything filed in it', () async {
      final id = await l.addTransaction(_spend(key('Learning & Tech'), Scope.personal));
      await l.upsertRecurring(
        RecurringRulesCompanion.insert(
          type: TxType.expense,
          scope: Scope.personal,
          amountCents: 999,
          accountId: seedId('acct:cash'),
          categoryId: Value(key('Learning & Tech')),
          frequency: Frequency.monthly,
          anchorDate: Day.today(),
          nextDue: Day.today(),
        ),
      );
      final lt = await (db.select(db.categories)..where((c) => c.id.equals(key('Learning & Tech')))).getSingle();
      await l.upsertCategory(lt.toCompanion(true).copyWith(scope: const Value(Scope.household)));
      expect((await row(id)).scope, Scope.household);
      expect((await row(id)).dirty, isTrue);
      expect(await _crossed(db), isEmpty);
      expect(await l.watchHistory(id).first, isNotEmpty, reason: 'the move can be seen and rolled back');
    });
  });

  group('two scopes, one name', () {
    late List<Category> cats;
    setUp(() async {
      final db = AppDatabase.memory(NativeDatabase.memory());
      await db.customSelect('SELECT 1').get();
      cats = await db.select(db.categories).get();
      await db.close();
    });

    test('quick add: the scope asked for, else the one on screen, picks', () {
      final accounts = <Account>[];
      ResolvedEntry r(String q) => resolveQuickAdd(QuickAdd.parse(Uri.parse('juno://add?$q'))!, cats, accounts);
      expect(r('amount=10&category=subscriptions&scope=household').category!.id, key('household:Subscriptions'));
      expect(r('amount=10&category=subscriptions&scope=personal').category!.id, key('Subscriptions'));
      expect(
        resolveQuickAdd(
          QuickAdd.parse(Uri.parse('juno://add?amount=10&category=subscriptions'))!,
          cats,
          accounts,
          prefer: Scope.household,
        ).scope,
        Scope.household,
      );
      // A category with one home decides the scope, whatever was asked.
      final rent = r('amount=600&category=rent&scope=personal');
      expect(rent.category!.id, key('Rent'));
      expect(rent.scope, Scope.household);
      expect(r('amount=5&note=x&scope=other').scope, Scope.personal, reason: 'the retired third scope is yours');
    });

    test('CSV import matches names in the scope being imported into', () {
      final t = CsvTable.parse('Date,Description,Amount,Category\n2026-10-01,Shahid,-9.99,Subscriptions\n');
      final m = ColumnMapping.guess(t);
      List<ImportRow> rows(Scope s) =>
          buildRows(table: t, mapping: m, existingHashes: {}, memory: {}, categories: cats, scope: s);
      expect(rows(Scope.household).single.categoryId, key('household:Subscriptions'));
      expect(rows(Scope.personal).single.categoryId, key('Subscriptions'));
    });

    test('labels say the scope only where the name is shared', () {
      final labels = categoryLabels(cats);
      expect(labels[key('Subscriptions')], 'Subscriptions · Personal');
      expect(labels[key('household:Subscriptions')], 'Subscriptions · Household');
      expect(labels[key('Rent')], 'Rent');
      expect(labels[key('Salary')], 'Salary');
    });
  });

  testWidgets('settings: categories sit under their scope, each list with its own Other', (tester) async {
    // Tall enough to lay out every section at once.
    final h = await boot(tester, demo: false, size: const Size(393, 2200));
    await h.go('/settings/categories');
    double y(String text) => tester.getTopLeft(find.text(text).first).dy;
    expect(y('PERSONAL'), lessThan(y('Dates')));
    expect(y('Dates'), lessThan(y('HOUSEHOLD')));
    expect(y('HOUSEHOLD'), lessThan(y('Rent')));
    expect(find.text('OTHER'), findsNothing, reason: 'two scopes only');
    for (final shared in ['Groceries', 'Subscriptions', 'Other']) {
      expect(find.text(shared), findsNWidgets(2), reason: '$shared is in both lists');
    }
    expect(tester.takeException(), isNull);
    await h.dispose();
  });

  testWidgets('entry sheet: the grid is the scope’s; switching scope drops a category from another', (tester) async {
    final h = await boot(tester, demo: false);
    unawaited(showEntrySheet(h.ctx));
    await h.settle();
    expect(find.text('Dates'), findsOneWidget);
    expect(find.text('Rent'), findsNothing);
    await tester.tap(find.text('Dates'));
    await h.settle(1);
    await tester.tap(find.descendant(of: find.byType(ScopeToggle), matching: find.text('Household')));
    await h.settle(1);
    expect(find.text('Rent'), findsOneWidget);
    expect(find.text('Dates'), findsNothing);
    // The keypad: the first text field is the note now.
    await tester.tap(find.text('2').last);
    await tester.tap(find.text('5').last);
    await h.settle(1);
    await tester.tap(find.textContaining(r'Log $25.00').first);
    await h.settle();
    final t = (await tester.runAsync(() => h.ledger.transactions(const TxQuery())))!.single;
    expect(t.scope, Scope.household);
    expect(t.categoryId, isNull, reason: 'Dates was personal; it did not come along');
    expect(tester.takeException(), isNull);
    await h.dispose();
  });
}
