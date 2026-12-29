// Savings and personal vs household, as the owner reads them: the scope
// lens narrows spending only (income is no one scope's), Saved is always
// income less all spending, entries dated later this month are committed
// rather than spent, and the screens say all of this in words. Figures are
// checked against raw SQL and sums worked out by hand.
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juno/core/db/database.dart';
import 'package:juno/core/db/ledger.dart';
import 'package:juno/core/db/seed.dart';
import 'package:juno/core/ios/signing.dart';
import 'package:juno/core/money.dart';
import 'package:juno/core/providers.dart';
import 'package:juno/features/add/entry_sheet.dart';
import 'package:juno/features/insights/analytics.dart';
import 'package:juno/features/settings/sync_badge.dart';
import 'package:juno/features/smart/advisor.dart';

import 'support/harness.dart';

TransactionsCompanion _tx(TxType type, Scope scope, int cents, String day, {String? cat, String note = ''}) =>
    TransactionsCompanion.insert(
      type: type,
      scope: scope,
      amountCents: cents,
      accountId: seedId('acct:checking'),
      categoryId: Value(cat == null ? null : seedId('cat:$cat')),
      occurredOn: day,
      note: Value(note),
    );

/// A month: salary $2,000 (saved as personal, as the old app did), personal
/// spending $600, household rent $900.
Future<void> _month(AppDatabase db, String ym) async {
  for (final t in [
    _tx(TxType.income, Scope.personal, 200000, '$ym-01', cat: 'Salary'),
    _tx(TxType.expense, Scope.personal, 60000, '$ym-05', cat: 'p:Outings'),
    _tx(TxType.expense, Scope.household, 90000, '$ym-02', cat: 'h:Rent'),
  ]) {
    await db.into(db.transactions).insert(t);
  }
}

void main() {
  group('the lens narrows spending only', () {
    late AppDatabase db;
    setUp(() async {
      db = AppDatabase.memory(NativeDatabase.memory());
      await db.customSelect('SELECT 1').get();
      await _month(db, '2026-12');
    });
    tearDown(() => db.close());

    test('a household lens still sees the salary; spending is the scope’s alone', () async {
      final l = Ledger(db);
      for (final (scope, spent) in [(null, 150000), (Scope.personal, 60000), (Scope.household, 90000)]) {
        final s = PeriodSummary.of(await l.transactions(TxQuery(from: '2026-12-01', to: '2026-12-31', scope: scope)));
        expect(s.income, 200000, reason: 'income under $scope');
        expect(s.expense, spent, reason: 'spending under $scope');
      }
      // Oracle: the same by raw SQL.
      final income = await db
          .customSelect("SELECT SUM(amount_cents) AS c FROM transactions WHERE type = 'income'")
          .getSingle();
      expect(income.read<int>('c'), 200000);
    });

    test('saved is income less all spending, the same under every lens', () async {
      final all = PeriodSummary.of(await Ledger(db).transactions(const TxQuery(from: '2026-12-01', to: '2026-12-31')));
      expect(all.net, 200000 - 60000 - 90000);
      expect(all.savingsRate, closeTo(0.25, 1e-9));
      expect(
        underLens(
          await Ledger(db).transactions(const TxQuery()),
          Scope.household,
        ).where((t) => t.type == TxType.income),
        hasLength(1),
      );
    });
  });

  test('an entry dated later this month is committed, not spent, and counted once', () {
    final today = DateTime(2026, 12, 10, 12);
    Transaction row(String day, int cents) => Transaction(
      id: day,
      createdAt: today,
      updatedAt: today,
      dirty: false,
      type: TxType.expense,
      scope: Scope.household,
      amountCents: cents,
      accountId: 'a',
      occurredOn: day,
      note: '',
      merchant: '',
      currency: 'USD',
      tags: '',
    );
    final plan = planMonth(
      monthTxs: [row('2026-12-05', 1000), row('2026-12-28', 50000)],
      rules: const [],
      accounts: const {},
      rates: const {'USD': 1},
      now: today,
      usualRest: 20000,
    );
    expect(plan.spent, 1000, reason: 'rent on the 28th hasn’t happened yet');
    expect(plan.committed, 50000);
    // spent + max(usual rest, committed): never spent + rent + rent.
    expect(plan.forecastSpend, 1000 + 50000);
  });

  test('a deleted goal takes its deposits with it', () async {
    final db = AppDatabase.memory(NativeDatabase.memory());
    addTearDown(db.close);
    final l = Ledger(db);
    final id = await l.upsertGoal(GoalsCompanion.insert(name: 'Car', targetCents: 100000));
    await l.addContribution(id, 5000);
    await l.deleteGoal(id);
    final live = await db
        .customSelect('SELECT COUNT(*) AS n FROM goal_contributions WHERE deleted_at IS NULL')
        .getSingle();
    expect(live.read<int>('n'), 0);
  });

  test('the sync line says when, or how many wait, in words', () {
    final now = DateTime(2026, 12, 18, 21);
    expect(timeAgo(now.subtract(const Duration(seconds: 20)), now), 'just now');
    expect(timeAgo(now.subtract(const Duration(minutes: 5)), now), '5 min ago');
    expect(timeAgo(now.subtract(const Duration(hours: 3)), now), '3 h ago');
    expect(timeAgo(now.subtract(const Duration(hours: 30)), now), 'yesterday');
    expect(timeAgo(now.subtract(const Duration(days: 4)), now), '4 days ago');
  });

  test('the iPhone install’s expiry is read from its profile', () {
    const profile =
        'junk\u0000<plist><dict><key>Name</key><string>x</string>'
        '<key>ExpirationDate</key>\n\t<date>2026-12-20T14:30:12Z</date></dict></plist>junk';
    expect(parseProfileExpiry(profile), DateTime.utc(2026, 12, 20, 14, 30, 12));
    expect(parseProfileExpiry('no plist here'), isNull);
  });

  group('on screen', () {
    setUpAll(loadFonts);

    testWidgets('Home: spent, income, saved; under a lens it says whose and keeps saved whole', (tester) async {
      final now = clock.now();
      final ym = '${now.year}-${now.month.toString().padLeft(2, '0')}';
      final h = await boot(tester, demo: false, setup: (db) => _month(db, ym));
      // Two scopes, no third chip.
      expect(find.text('All'), findsOneWidget);
      expect(find.text('Personal'), findsWidgets);
      expect(find.text('Household'), findsWidgets);
      expect(find.text('Other'), findsNothing);
      expect(find.text('SAVED'), findsOneWidget);
      expect(find.text(Money.whole(50000)), findsWidgets, reason: r'$2,000 − $600 − $900');
      expect(find.text('25%'), findsOneWidget, reason: 'of income saved');

      await tester.tap(find.text('Household').first);
      await h.settle();
      expect(find.text('HOUSEHOLD SPENDING'), findsOneWidget);
      expect(find.text('SAVED · ALL'), findsOneWidget);
      expect(find.text(Money.whole(50000)), findsWidgets, reason: 'saved does not change with the lens');
      expect(find.text('60%'), findsOneWidget, reason: r'$900 of $1,500 spent');
      expect(tester.takeException(), isNull);
      await h.dispose();
    });

    testWidgets('Activity rows say Personal or Household, never #quick or the main account', (tester) async {
      final now = clock.now();
      final day = Day.of(now);
      final h = await boot(
        tester,
        demo: false,
        setup: (db) => db
            .into(db.transactions)
            .insert(
              _tx(TxType.expense, Scope.household, 1200, day, cat: 'h:Groceries', note: 'Spinneys').copyWith(
                tags: const Value(',quick,'),
              ),
            ),
      );
      await h.go('/activity');
      final row = find.textContaining('Groceries · Household');
      expect(row, findsOneWidget);
      expect(find.textContaining('#quick'), findsNothing);
      expect(find.textContaining('Checking'), findsNothing, reason: 'the first account goes unsaid');
      expect(tester.takeException(), isNull);
      await h.dispose();
    });

    testWidgets('Home says when AI filing is broken, not only Settings', (tester) async {
      final h = await boot(
        tester,
        demo: false,
        prefs: {'ai.lastError': 'invalid_api_key · HTTP 502 (provider 401) · 2026-12-29 16:34'},
      );
      expect(find.text('AI filing isn’t working'), findsOneWidget);
      expect(find.textContaining('needs a new one'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await h.dispose();
    });

    testWidgets('closing a half-typed entry asks first; keeping it keeps it', (tester) async {
      final h = await boot(tester, demo: false);
      unawaited(showEntrySheet(h.ctx));
      await h.settle();
      await tester.tap(find.text('4').last);
      await h.settle(1);
      // Back (a tap outside or a swipe down pops the same way).
      await tester.binding.handlePopRoute();
      await h.settle(2);
      expect(find.text('Discard this entry?'), findsOneWidget);
      await tester.tap(find.text('Keep editing'));
      await h.settle(2);
      expect(find.textContaining(r'Log $4.00'), findsOneWidget, reason: 'still open, amount kept');
      await tester.binding.handlePopRoute();
      await h.settle(2);
      await tester.tap(find.text('Discard'));
      await h.settle(2);
      expect(find.textContaining(r'Log $4.00'), findsNothing);
      expect(tester.takeException(), isNull);
      await h.dispose();
    });
  });
}
