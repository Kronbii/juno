import 'package:clock/clock.dart';
import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';
import 'package:juno/core/db/category_restructure.dart';
import 'package:juno/core/db/db_location.dart';
import 'package:juno/core/db/seed.dart';
import 'package:juno/core/db/tables.dart';
import 'package:juno/core/dev_guard.dart';

export 'package:juno/core/db/tables.dart';

part 'database.g.dart';

@DriftDatabase(
  tables: [
    Accounts,
    Categories,
    Transactions,
    Budgets,
    Goals,
    GoalContributions,
    RecurringRules,
    ImportBatches,
    CurrencyRates,
    Attachments,
    EntryHistory,
    LocalMeta,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase([QueryExecutor? executor]) : super(executor ?? _open());

  /// An in-memory database for tests.
  AppDatabase.memory(super.e);

  /// The app's database: `juno` (debug builds: `juno-dev`, see [DevGuard]),
  /// in app support on Linux and Documents on the iPhone (see
  /// [resolveDatabaseDirectory]).
  static QueryExecutor _open() {
    final name = DevGuard.dbName;
    return driftDatabase(
      name: name,
      native: DriftNativeOptions(databaseDirectory: () => resolveDatabaseDirectory(name)),
    );
  }

  @override
  int get schemaVersion => 7;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await m.createAll();
      await seedDefaults(this);
      // Born scoped: nothing to restructure.
      await setMeta(restructuredKey, '1');
    },
    onUpgrade: (m, from, to) async {
      if (from < 2) {
        await m.addColumn(transactions, transactions.currency);
        await m.addColumn(transactions, transactions.baseCents);
        await m.addColumn(transactions, transactions.toAmountCents);
        await m.addColumn(transactions, transactions.tags);
        await m.createTable(currencyRates);
        await m.createTable(attachments);
        await seedRates(this);
      }
      if (from < 3) {
        // The (recurring_id, occurred_on) unique index could make a moved
        // occurrence fail to merge during sync; ids are deterministic now.
        await customStatement('DROP INDEX IF EXISTS tx_recurring_day');
        await customStatement('CREATE INDEX IF NOT EXISTS tx_recurring ON transactions (recurring_id)');
      }
      if (from < 4) await m.createTable(entryHistory);
      if (from < 5) await m.addColumn(transactions, transactions.splitGroup);
      if (from < 6) {
        await customStatement('CREATE INDEX IF NOT EXISTS tx_account_day ON transactions (account_id, occurred_on)');
        await customStatement('CREATE INDEX IF NOT EXISTS tx_to_account ON transactions (to_account_id)');
        await customStatement('CREATE INDEX IF NOT EXISTS tx_split ON transactions (split_group)');
      }
      if (from < 7) await customStatement('CREATE INDEX IF NOT EXISTS tx_category ON transactions (category_id)');
      // v7: two scopes and the starter lists. Same columns, new shape; the
      // move itself runs at launch (restructureCategories), after a
      // labelled backup, never inside the schema upgrade.
    },
    beforeOpen: (details) async {
      await customStatement('PRAGMA foreign_keys = ON');
    },
  );

  /// Reads a local-only value.
  Future<String?> meta(String key) async =>
      (await (select(localMeta)..where((t) => t.key.equals(key))).getSingleOrNull())?.value;

  Future<void> setMeta(String key, String value) =>
      into(localMeta).insertOnConflictUpdate(LocalMetaData(key: key, value: value));

  Future<void> clearMeta(String key) => (delete(localMeta)..where((t) => t.key.equals(key))).go();
}
