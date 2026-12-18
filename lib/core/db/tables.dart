import 'package:clock/clock.dart';
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

const _uuid = Uuid();

/// Time-ordered ids, so rows created on different devices still sort.
String newId() => _uuid.v7();

enum TxType { expense, income, transfer }

/// Whose money it is: yours, or the household's. Every expense belongs to
/// exactly one scope.
///
/// `other` was a third scope for a while (gifts to others, work). It is
/// kept only so rows written by older builds still read; the category
/// restructure moves them to personal and nothing new is ever saved with
/// it. Screens offer [userScopes].
enum Scope { personal, household, other }

/// The scopes anyone picks or filters by.
const userScopes = [Scope.personal, Scope.household];

enum AccountKind { cash, checking, savings, credit }

enum CategoryKind { expense, income }

enum Frequency { weekly, monthly, yearly }

/// Columns every synced table carries.
///
/// Dates that are calendar days (when money moved) are stored as
/// `YYYY-MM-DD` text: they have no timezone, compare lexically, and map to a
/// Postgres `date`. Timestamps are UTC.
mixin SyncColumns on Table {
  TextColumn get id => text().clientDefault(newId)();
  TextColumn get userId => text().nullable()();
  DateTimeColumn get createdAt => dateTime().clientDefault(() => clock.now().toUtc())();
  DateTimeColumn get updatedAt => dateTime().clientDefault(() => clock.now().toUtc())();
  DateTimeColumn get deletedAt => dateTime().nullable()();

  /// Local only: changed since the last successful push.
  BoolColumn get dirty => boolean().withDefault(const Constant(true))();

  @override
  Set<Column> get primaryKey => {id};
}

class Accounts extends Table with SyncColumns {
  TextColumn get name => text()();
  TextColumn get kind => textEnum<AccountKind>()();
  IntColumn get openingBalanceCents => integer().withDefault(const Constant(0))();
  TextColumn get currency => text().withDefault(const Constant('USD'))();
  BoolColumn get archived => boolean().withDefault(const Constant(false))();
  IntColumn get sort => integer().withDefault(const Constant(0))();
}

class Categories extends Table with SyncColumns {
  TextColumn get name => text()();

  /// Key into the app's icon map (see `category_style.dart`).
  TextColumn get icon => text()();

  /// Index into the categorical palette, resolved per theme.
  IntColumn get colorIndex => integer()();
  TextColumn get kind => textEnum<CategoryKind>()();

  /// Whose spending this category is: every expense filed under it has this
  /// scope (Rent is household, Dates personal). Two scopes can each have a
  /// category of the same name; they are separate buckets. Meaningless for
  /// income. Stored as `default_scope`, its name from when it was only a
  /// hint, so older app versions keep syncing.
  TextColumn get scope => textEnum<Scope>().named('default_scope').withDefault(const Constant('personal'))();
  IntColumn get sort => integer().withDefault(const Constant(0))();
  BoolColumn get archived => boolean().withDefault(const Constant(false))();
}

@TableIndex(name: 'tx_day', columns: {#occurredOn})
@TableIndex(name: 'tx_recurring', columns: {#recurringId})
// Balances sum each account's rows up to today; without these, every save
// re-scanned all history per account (300 ms at 20k entries).
@TableIndex(name: 'tx_account_day', columns: {#accountId, #occurredOn})
@TableIndex(name: 'tx_to_account', columns: {#toAccountId})
// Sync's split check looks parts up by group on every run.
@TableIndex(name: 'tx_split', columns: {#splitGroup})
// Category moves and merges look entries up by category after every sync.
@TableIndex(name: 'tx_category', columns: {#categoryId})
class Transactions extends Table with SyncColumns {
  TextColumn get type => textEnum<TxType>()();
  TextColumn get scope => textEnum<Scope>()();

  /// Always positive; [type] carries the sign.
  IntColumn get amountCents => integer()();
  TextColumn get accountId => text()();

  /// Destination account for transfers.
  TextColumn get toAccountId => text().nullable()();
  TextColumn get categoryId => text().nullable()();

  /// `YYYY-MM-DD`.
  TextColumn get occurredOn => text()();
  TextColumn get note => text().withDefault(const Constant(''))();
  TextColumn get merchant => text().withDefault(const Constant(''))();
  TextColumn get recurringId => text().nullable()();
  TextColumn get importBatchId => text().nullable()();

  /// For imported rows: hash of (day, amount, description) to flag repeats.
  TextColumn get dedupeHash => text().nullable()();

  /// Currency of [amountCents] — the account's currency at entry time.
  TextColumn get currency => text().withDefault(const Constant('USD'))();

  /// The amount in USD (base currency) at the rate used when it was entered.
  /// Null means the entry is already USD. Totals and insights read this via
  /// `Transaction.usd` so mixed-currency months still add up.
  IntColumn get baseCents => integer().nullable()();

  /// For transfers between accounts in different currencies: what the
  /// destination account received, in its own currency.
  IntColumn get toAmountCents => integer().nullable()();

  /// Tags as `,trip,gift,` — delimited at both ends so a LIKE '%,tag,%'
  /// match never hits a prefix of another tag.
  TextColumn get tags => text().withDefault(const Constant(''))();

  /// Entries split from one payment share this id (null = not split).
  TextColumn get splitGroup => text().nullable()();
}

/// A monthly limit. Null [categoryId] means an overall cap for the scope;
/// null [scope] means it applies across both scopes.
class Budgets extends Table with SyncColumns {
  TextColumn get categoryId => text().nullable()();
  TextColumn get scope => textEnum<Scope>().nullable()();
  IntColumn get limitCents => integer()();
}

class Goals extends Table with SyncColumns {
  TextColumn get name => text()();
  IntColumn get targetCents => integer()();

  /// `YYYY-MM-DD`, optional.
  TextColumn get targetDate => text().nullable()();
  IntColumn get colorIndex => integer().withDefault(const Constant(0))();
  BoolColumn get archived => boolean().withDefault(const Constant(false))();
}

class GoalContributions extends Table with SyncColumns {
  TextColumn get goalId => text()();

  /// Negative for a withdrawal.
  IntColumn get amountCents => integer()();
  TextColumn get occurredOn => text()();
  TextColumn get note => text().withDefault(const Constant(''))();
}

/// A template that materialises into transactions as each due date passes.
class RecurringRules extends Table with SyncColumns {
  TextColumn get type => textEnum<TxType>()();
  TextColumn get scope => textEnum<Scope>()();
  IntColumn get amountCents => integer()();
  TextColumn get accountId => text()();
  TextColumn get categoryId => text().nullable()();
  TextColumn get note => text().withDefault(const Constant(''))();
  TextColumn get frequency => textEnum<Frequency>()();
  IntColumn get interval => integer().withDefault(const Constant(1))();

  /// First occurrence, `YYYY-MM-DD`. Monthly rules keep this day-of-month.
  TextColumn get anchorDate => text()();

  /// Next occurrence not yet materialised.
  TextColumn get nextDue => text()();
  TextColumn get endDate => text().nullable()();
  BoolColumn get active => boolean().withDefault(const Constant(true))();
}

/// Units of [code] per 1 USD (LBP ≈ 89,500). The row id is the code.
class CurrencyRates extends Table with SyncColumns {
  TextColumn get code => text()();
  RealColumn get perUsd => real()();
}

/// A receipt or document attached to a transaction. The file lives at a
/// path derived from the id (locally and in Supabase Storage), so nothing
/// device-specific is synced.
class Attachments extends Table with SyncColumns {
  TextColumn get transactionId => text()();
  TextColumn get fileName => text()();
  TextColumn get mime => text()();
  IntColumn get sizeBytes => integer()();

  /// Whether the file has reached cloud storage. Another device seeing
  /// `true` without a local copy downloads it.
  BoolColumn get uploaded => boolean().withDefault(const Constant(false))();
}

class ImportBatches extends Table with SyncColumns {
  TextColumn get filename => text()();
  IntColumn get rowCount => integer()();
}

/// Previous versions of entries, written on every edit and delete so you
/// can see what changed and roll back. Local to the device (not synced).
@TableIndex(name: 'history_tx', columns: {#transactionId})
class EntryHistory extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get transactionId => text()();

  /// The row as it was *before* the change, as JSON.
  TextColumn get snapshot => text()();

  /// 'edit' or 'delete'.
  TextColumn get action => text()();
  DateTimeColumn get at => dateTime()();
}

/// Local key/value state that never syncs (last pull time, seed flags).
class LocalMeta extends Table {
  TextColumn get key => text()();
  TextColumn get value => text()();

  @override
  Set<Column> get primaryKey => {key};
}
