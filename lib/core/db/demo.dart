import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:drift/drift.dart';
import 'package:juno/core/db/database.dart';
import 'package:juno/core/db/seed.dart';
import 'package:juno/core/fx.dart';
import 'package:juno/core/money.dart';

/// Four months of plausible activity for screenshots and trying the app.
/// Deterministic for a given [now] so test renders are stable.
Future<void> seedDemo(AppDatabase db, {DateTime? now}) async {
  if (await hasDemo(db)) return;
  // All or nothing: a failure part-way must not leave half a demo behind.
  await db.transaction(() => _seedDemo(db, now: now));
}

Future<void> _seedDemo(AppDatabase db, {DateTime? now}) async {
  final today = now ?? clock.now();
  final rnd = math.Random(7);
  // By starter key (see starterCategories).
  String cat(String key) => seedId('cat:$key');
  // The demo lives in its own accounts so it never changes yours; removing
  // it deletes these and leaves your real accounts exactly as they were.
  final stamp = clock.now().toUtc();
  Future<String> demoAccount(String key, String name, AccountKind kind, int opening, {String currency = 'USD'}) async {
    final id = _demo('acct:$key');
    await db
        .into(db.accounts)
        .insertOnConflictUpdate(
          AccountsCompanion.insert(
            id: Value(id),
            name: name,
            kind: kind,
            currency: Value(currency),
            openingBalanceCents: Value(opening),
            sort: const Value(10),
            deletedAt: const Value(null),
            updatedAt: Value(stamp),
            dirty: const Value(true),
          ),
        );
    return id;
  }

  final checking = await demoAccount('checking', 'Demo Checking', AccountKind.checking, 420000);
  final cash = await demoAccount('cash', 'Demo Cash', AccountKind.cash, 80000);
  await demoAccount('savings', 'Demo Savings', AccountKind.savings, 1250000);

  final rows = <TransactionsCompanion>[];
  final lbp = _demo('acct:cash-lbp');
  await db
      .into(db.accounts)
      .insertOnConflictUpdate(
        AccountsCompanion.insert(
          id: Value(lbp),
          name: 'Demo Cash LBP',
          kind: AccountKind.cash,
          currency: const Value('LBP'),
          openingBalanceCents: const Value(450000000),
          sort: const Value(3),
        ),
      );

  void add(
    DateTime d,
    String category,
    int cents,
    Scope scope,
    String note, {
    TxType type = TxType.expense,
    String? account,
    List<String> tags = const [],
  }) {
    if (d.isAfter(today)) return;
    rows.add(
      TransactionsCompanion.insert(
        type: type,
        scope: scope,
        amountCents: cents,
        accountId: account ?? checking,
        categoryId: Value(cat(category)),
        occurredOn: Day.of(d),
        note: Value(note),
        tags: Value(EntryTags.store(tags)),
      ),
    );
  }

  void addLbp(DateTime d, String category, int pounds, Scope scope, String note) {
    if (d.isAfter(today)) return;
    rows.add(
      TransactionsCompanion.insert(
        type: TxType.expense,
        scope: scope,
        amountCents: pounds * 100,
        accountId: lbp,
        categoryId: Value(cat(category)),
        occurredOn: Day.of(d),
        note: Value(note),
        currency: const Value('LBP'),
        baseCents: Value((pounds * 100 / 89500).round()),
      ),
    );
  }

  for (var m = 3; m >= 0; m--) {
    final first = DateTime(today.year, today.month - m);
    final days = Day.daysInMonth(first);
    add(first, 'Salary', 520000, Scope.personal, 'Monthly payroll', type: TxType.income);
    // Dollars changed into pounds for the month's cash spending, as a
    // cross-currency transfer, so the LBP wallet doesn't run dry.
    rows.add(
      TransactionsCompanion.insert(
        type: TxType.transfer,
        scope: Scope.personal,
        amountCents: 3000,
        accountId: checking,
        toAccountId: Value(lbp),
        toAmountCents: const Value(3000 * 89500),
        occurredOn: Day.of(first),
        note: const Value('Changed dollars'),
      ),
    );
    if (m.isEven) {
      add(
        DateTime(first.year, first.month, 18),
        'Freelance',
        85000 + rnd.nextInt(40000),
        Scope.personal,
        'Design retainer',
        type: TxType.income,
      );
    }
    add(DateTime(first.year, first.month, 2), 'h:Rent', 145000, Scope.household, 'Apartment rent');
    add(
      DateTime(first.year, first.month, 6),
      'h:Electricity',
      9000 + rnd.nextInt(5000),
      Scope.household,
      'EDL electricity',
    );
    add(DateTime(first.year, first.month, 9), 'h:Internet', 4500, Scope.household, 'Home fibre');
    add(DateTime(first.year, first.month, 12), 'p:Subscriptions', 1599, Scope.personal, 'Netflix');
    add(DateTime(first.year, first.month, 14), 'p:Subscriptions', 2000, Scope.personal, 'Claude Pro');
    add(DateTime(first.year, first.month, 16), 'h:Subscriptions', 999, Scope.household, 'Shahid family plan');
    add(DateTime(first.year, first.month, 21), 'p:Other', 6000, Scope.personal, 'Gym membership');
    add(DateTime(first.year, first.month, 11), 'p:Dates', 7800, Scope.personal, 'Date night', tags: ['date-night']);
    add(
      DateTime(first.year, first.month, 24),
      'p:Other',
      4500 + rnd.nextInt(3000),
      Scope.personal,
      'Gift for mom',
      tags: ['family', 'gift', '@mom'],
    );
    // Family members you pay for, marked "For" (person tags).
    add(DateTime(first.year, first.month, 8), 'h:Other', 6500, Scope.household, 'Mom’s medication', tags: ['@mom']);
    add(DateTime(first.year, first.month, 17), 'h:Maintenance', 3500, Scope.household, 'Plumber');
    add(DateTime(first.year, first.month, 3), 'h:Other', 22000, Scope.household, 'School fees', tags: ['@karim']);
    add(DateTime(first.year, first.month, 19), 'h:Other', 4800, Scope.household, 'Shoes', tags: ['@karim', '@lea']);
    if (m == 1) {
      final trip = DateTime(first.year, first.month, 5);
      add(trip, 'p:Transportation', 38000, Scope.personal, 'Flight to Istanbul', tags: ['trip-istanbul']);
      add(Day.shift(trip, 1), 'p:Outings', 54000, Scope.personal, 'Hotel Galata', tags: ['trip-istanbul']);
      add(
        Day.shift(trip, 2),
        'p:Outings',
        6200,
        Scope.personal,
        'Karaköy Lokantası',
        tags: ['trip-istanbul'],
      );
    }
    for (var d = 1; d <= days; d++) {
      final day = DateTime(first.year, first.month, d);
      if (rnd.nextDouble() < 0.55) {
        add(
          day,
          'p:Outings',
          350 + rnd.nextInt(300),
          Scope.personal,
          ['Kalei', 'Sip', 'Backburner'][rnd.nextInt(3)],
          account: rnd.nextBool() ? cash : null,
        );
      }
      if (d % 4 == 0) {
        add(
          day,
          'h:Groceries',
          3500 + rnd.nextInt(6500),
          Scope.household,
          ['Spinneys', 'Carrefour', 'Fahed'][rnd.nextInt(3)],
        );
      }
      if (rnd.nextDouble() < 0.22) {
        final cents = 1800 + rnd.nextInt(4200);
        final home = rnd.nextDouble() < 0.3;
        add(
          day,
          home ? 'h:Groceries' : 'p:Outings',
          cents,
          home ? Scope.household : Scope.personal,
          ['Tawlet', 'Em Sherif', 'Toters order', 'Bar Tartine'][rnd.nextInt(4)],
        );
      }
      if (rnd.nextDouble() < 0.18) add(day, 'p:Transportation', 600 + rnd.nextInt(1400), Scope.personal, 'Bolt ride');
      if (d % 9 == 0) add(day, 'p:Transportation', 4000 + rnd.nextInt(2000), Scope.personal, 'Total station');
      if (rnd.nextDouble() < 0.08) {
        add(
          day,
          'p:Shopping',
          2500 + rnd.nextInt(12000),
          Scope.personal,
          ['Amazon', 'ABC Verdun', 'Zara'][rnd.nextInt(3)],
        );
      }
      if (rnd.nextDouble() < 0.05) {
        add(day, 'h:Groceries', 1500 + rnd.nextInt(3500), Scope.household, 'Cleaning supplies');
      }
      if (rnd.nextDouble() < 0.12) {
        addLbp(day, 'p:Transportation', 200000 + rnd.nextInt(6) * 50000, Scope.personal, 'Service taxi');
      }
      if (d == 15) addLbp(day, 'h:Electricity', 1800000, Scope.household, 'Generator subscription');
      if (rnd.nextDouble() < 0.04) add(day, 'p:Other', 2000 + rnd.nextInt(6000), Scope.personal, 'Pharmacy');
    }
  }
  await db
      .into(db.importBatches)
      .insertOnConflictUpdate(
        ImportBatchesCompanion.insert(
          id: Value(demoBatchId),
          filename: 'Sample data',
          rowCount: rows.length,
          deletedAt: const Value(null),
        ),
      );
  await db.batch(
    (b) => b.insertAll(db.transactions, [for (final r in rows) r.copyWith(importBatchId: Value(demoBatchId))]),
  );

  await db.batch((b) {
    b.insertAllOnConflictUpdate(db.budgets, [
      BudgetsCompanion.insert(
        id: Value(_demo('budget:dining')),
        categoryId: Value(cat('p:Outings')),
        scope: const Value(Scope.personal),
        limitCents: 45000,
      ),
      BudgetsCompanion.insert(
        id: Value(_demo('budget:groceries')),
        categoryId: Value(cat('h:Groceries')),
        scope: const Value(Scope.household),
        limitCents: 60000,
      ),
      BudgetsCompanion.insert(
        id: Value(_demo('budget:coffee')),
        categoryId: Value(cat('p:Dates')),
        scope: const Value(Scope.personal),
        limitCents: 10000,
      ),
      BudgetsCompanion.insert(
        id: Value(_demo('budget:household')),
        scope: const Value(Scope.household),
        limitCents: 250000,
      ),
    ]);
    final g1 = _demo('goal:emergency');
    final g2 = _demo('goal:laptop');
    b
      ..insertAllOnConflictUpdate(db.goals, [
        GoalsCompanion.insert(id: Value(g1), name: 'Emergency fund', targetCents: 1800000, colorIndex: const Value(2)),
        GoalsCompanion.insert(
          id: Value(g2),
          name: 'New MacBook',
          targetCents: 320000,
          colorIndex: const Value(6),
          targetDate: Value(Day.of(DateTime(today.year, today.month + 5))),
        ),
      ])
      ..insertAllOnConflictUpdate(db.goalContributions, [
        GoalContributionsCompanion.insert(
          id: Value(_demo('goalcontributions:1')),
          goalId: g1,
          amountCents: 1100000,
          occurredOn: Day.of(Day.shift(today, -90)),
        ),
        GoalContributionsCompanion.insert(
          id: Value(_demo('goalcontributions:2')),
          goalId: g1,
          amountCents: 150000,
          occurredOn: Day.of(Day.shift(today, -30)),
        ),
        GoalContributionsCompanion.insert(
          id: Value(_demo('goalcontributions:3')),
          goalId: g2,
          amountCents: 95000,
          occurredOn: Day.of(Day.shift(today, -20)),
        ),
      ]);
    final nextMonth = DateTime(today.year, today.month + 1);
    b.insertAllOnConflictUpdate(db.recurringRules, [
      RecurringRulesCompanion.insert(
        id: Value(_demo('recurringrules:4')),
        type: TxType.expense,
        scope: Scope.household,
        amountCents: 145000,
        accountId: checking,
        categoryId: Value(cat('h:Rent')),
        note: const Value('Apartment rent'),
        frequency: Frequency.monthly,
        anchorDate: Day.of(DateTime(nextMonth.year, nextMonth.month, 2)),
        nextDue: Day.of(DateTime(nextMonth.year, nextMonth.month, 2)),
      ),
      RecurringRulesCompanion.insert(
        id: Value(_demo('recurringrules:5')),
        type: TxType.expense,
        scope: Scope.personal,
        amountCents: 1599,
        accountId: checking,
        categoryId: Value(cat('p:Subscriptions')),
        note: const Value('Netflix'),
        frequency: Frequency.monthly,
        anchorDate: Day.of(Day.shift(today, 3)),
        nextDue: Day.of(Day.shift(today, 3)),
      ),
      RecurringRulesCompanion.insert(
        id: Value(_demo('recurringrules:6')),
        type: TxType.income,
        scope: Scope.personal,
        amountCents: 520000,
        accountId: checking,
        categoryId: Value(cat('Salary')),
        note: const Value('Monthly payroll'),
        frequency: Frequency.monthly,
        anchorDate: Day.of(nextMonth),
        nextDue: Day.of(nextMonth),
      ),
    ]);
  });
  // Reloading after a removal: bring the demo's own rows back to life.
  final ids = [
    for (final k in ['dining', 'groceries', 'coffee', 'household']) _demo('budget:$k'),
    for (final k in ['emergency', 'laptop']) _demo('goal:$k'),
    for (var i = 1; i <= 8; i++) _demo('goalcontributions:$i'),
    for (var i = 1; i <= 8; i++) _demo('recurringrules:$i'),
  ];
  final marks = List.filled(ids.length, '?').join(',');
  for (final t in ['budgets', 'goals', 'goal_contributions', 'recurring_rules']) {
    await db.customStatement(
      'UPDATE $t SET deleted_at = NULL, updated_at = ?, dirty = 1 WHERE id IN ($marks)',
      [stamp.toIso8601String(), ...ids],
    );
  }
}

/// Every demo row has an id derived from this prefix (transactions are
/// tied to [demoBatchId]), so the whole set can be found and removed.
String _demo(String key) => seedId('demo:$key');

final demoBatchId = seedId('demo:batch');

Future<bool> hasDemo(AppDatabase db) async {
  final b = await (db.select(db.importBatches)..where((t) => t.id.equals(demoBatchId))).getSingleOrNull();
  return b != null && b.deletedAt == null;
}

/// Soft-deletes everything [seedDemo] created — the deletions sync, so the
/// cloud copy is cleaned too. Your own accounts, categories and entries are
/// never touched.
Future<void> removeDemo(AppDatabase db) async {
  final now = clock.now().toUtc();
  final gone = Value(now);
  const dirty = Value(true);
  await db.transaction(() async {
    await (db.update(db.transactions)..where((t) => t.importBatchId.equals(demoBatchId))).write(
      TransactionsCompanion(deletedAt: gone, updatedAt: Value(now), dirty: dirty),
    );
    // Recurring rules may already have posted occurrences after seeding.
    final ruleIds = [for (var i = 1; i <= 8; i++) _demo('recurringrules:$i')];
    await (db.update(db.transactions)..where((t) => t.recurringId.isIn(ruleIds))).write(
      TransactionsCompanion(deletedAt: gone, updatedAt: Value(now), dirty: dirty),
    );
    await (db.update(db.importBatches)..where((t) => t.id.equals(demoBatchId))).write(
      ImportBatchesCompanion(deletedAt: gone, updatedAt: Value(now), dirty: dirty),
    );
    await (db.update(db.recurringRules)..where((t) => t.id.isIn(ruleIds))).write(
      RecurringRulesCompanion(deletedAt: gone, updatedAt: Value(now), dirty: dirty),
    );
    for (final k in ['dining', 'groceries', 'coffee', 'household']) {
      await (db.update(db.budgets)..where((t) => t.id.equals(_demo('budget:$k')))).write(
        BudgetsCompanion(deletedAt: gone, updatedAt: Value(now), dirty: dirty),
      );
    }
    for (final k in ['emergency', 'laptop']) {
      await (db.update(db.goals)..where((t) => t.id.equals(_demo('goal:$k')))).write(
        GoalsCompanion(deletedAt: gone, updatedAt: Value(now), dirty: dirty),
      );
    }
    final contribIds = [for (var i = 1; i <= 8; i++) _demo('goalcontributions:$i')];
    await (db.update(db.goalContributions)..where((t) => t.id.isIn(contribIds))).write(
      GoalContributionsCompanion(deletedAt: gone, updatedAt: Value(now), dirty: dirty),
    );
    await (db.update(db.accounts)..where(
          (t) => t.id.isIn([
            for (final k in ['checking', 'cash', 'savings', 'cash-lbp']) _demo('acct:$k'),
          ]),
        ))
        .write(AccountsCompanion(deletedAt: gone, updatedAt: Value(now), dirty: dirty));
  });
}
