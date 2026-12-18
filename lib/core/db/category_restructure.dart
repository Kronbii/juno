import 'package:drift/drift.dart';
import 'package:juno/core/db/database.dart';
import 'package:juno/core/db/seed.dart';

// Categories used to only *suggest* a scope, so a personal entry could sit in
// Rent, and there was a third "Other" scope beside Other Personal and Other
// household. Now there are two scopes, each with its own short list (see
// `starterCategories`), and every expense is filed in a category of its own
// scope. This file moves an existing ledger to that shape once, and keeps
// entries from older app versions in line after every sync.
//
// Everything is decided by rule, from category names (and, for Utilities,
// the entry's note), never from particular entries: two devices that run it
// on the same data reach the same result, and a ledger the code has never
// seen is handled the same way.
//
// Every write is stamped one millisecond after the version it replaces,
// never "now": two devices restructuring the same rows write identical
// values with identical stamps (a harmless tie), and any real edit made since
// on any device is newer and wins.

/// Set once this device's ledger has the two-scope shape.
const restructuredKey = 'categories.v2';

/// Words in a Utilities entry's note that make it Maintenance rather than
/// Electricity (most "utilities" in Lebanon are the generator).
final _maintenanceWords = RegExp('mainten|maintan|repair|fix|plumb|paint|clean|leak|broken', caseSensitive: false);

/// The starter list name an old category's entries belong to, or null for a
/// category of your own that isn't on the list (it stays as it is).
String? starterNameFor(String categoryName, {String note = ''}) {
  final n = categoryName.trim().toLowerCase();
  return switch (n) {
    'outings' ||
    'dining' ||
    'coffee' ||
    'entertainment' ||
    'food & outings' ||
    'restaurants' ||
    'eating out' => 'Outings',
    'dates' => 'Dates',
    'groceries' || 'household supplies' || 'supermarket' => 'Groceries',
    'shopping' || 'clothes' || 'clothes & accessories' || 'clothing' => 'Shopping',
    'transportation' || 'transport' || 'fuel' || 'motorcycle' || 'taxi' => 'Transportation',
    'subscriptions' => 'Subscriptions',
    'rent' => 'Rent',
    'electricity' || 'generator' => 'Electricity',
    'internet' || 'internet & phone' || 'phone' => 'Internet',
    'maintenance' || 'repairs' => 'Maintenance',
    'utilities' => _maintenanceWords.hasMatch(note) ? 'Maintenance' : 'Electricity',
    'other' ||
    'other personal' ||
    'other household' ||
    'gifts' ||
    'travel' ||
    'health' ||
    'fitness' ||
    'education' ||
    'learning & tech' ||
    'personal care' ||
    'misc' ||
    'miscellaneous' => 'Other',
    _ => null,
  };
}

DateTime _after(DateTime prev) => prev.toUtc().add(const Duration(milliseconds: 1));

String _key(Scope scope, String name) => '${scope.name}:${name.trim().toLowerCase()}';

/// What the restructure did, for a toast and for tests.
class RestructureReport {
  int entriesMoved = 0;
  int categoriesRenamed = 0;
  int categoriesCreated = 0;
  int categoriesFolded = 0;
  int scopesFixed = 0;
}

/// Whether this device still has to restructure (so the caller can take a
/// backup first).
Future<bool> needsRestructure(AppDatabase db) async => await db.meta(restructuredKey) == null;

/// Moves this device's ledger to two scopes and the starter lists, once.
/// Returns null when it had already run.
Future<RestructureReport?> restructureCategories(AppDatabase db) async {
  if (!await needsRestructure(db)) return null;
  final report = RestructureReport();
  await db.transaction(() async {
    // 1. The third scope goes: what was "other" is yours.
    report.scopesFixed += await _retireOtherScope(db);

    // 2. Each scope gets its starters: your category of that name if there
    //    is one; else the old category whose entries become it, renamed
    //    (so its colour stays and older app versions keep finding it); else
    //    a new one.
    final all = await db.select(db.categories).get();
    final live = [
      for (final c in all)
        if (c.deletedAt == null && c.kind == CategoryKind.expense) c,
    ];
    final counts = await _entryCounts(db);
    final target = <String, String>{}; // scope:name → category id
    final kept = <String>{};
    for (final c in live.where((c) => starterNameFor(c.name) == null)) {
      // Your own categories stay as they are.
      target.putIfAbsent(_key(c.scope, c.name), () => c.id);
      kept.add(c.id);
    }
    final starters = starterCategories.where((s) => s.kind == CategoryKind.expense).toList();
    for (final s in starters) {
      final k = _key(s.scope, s.name);
      final same = live.where((c) => c.scope == s.scope && _key(c.scope, c.name) == k).toList()..sort(_byUse(counts));
      final reuse =
          same.firstOrNull ??
          (live.where((c) => c.scope == s.scope && !kept.contains(c.id) && starterNameFor(c.name) == s.name).toList()
                ..sort(_byUse(counts)))
              .firstOrNull;
      if (reuse != null) {
        if (reuse.name != s.name || reuse.archived) {
          await (db.update(db.categories)..where((c) => c.id.equals(reuse.id))).write(
            CategoriesCompanion(
              name: Value(s.name),
              archived: const Value(false),
              updatedAt: Value(_after(reuse.updatedAt)),
              dirty: const Value(true),
            ),
          );
          report.categoriesRenamed++;
        }
        target[k] = reuse.id;
        kept.add(reuse.id);
      } else {
        final deletedStarter = all.where((c) => c.id == s.id).firstOrNull;
        if (deletedStarter == null) {
          await db
              .into(db.categories)
              .insert(
                CategoriesCompanion.insert(
                  id: Value(s.id),
                  createdAt: Value(seedStamp),
                  updatedAt: Value(seedStamp),
                  name: s.name,
                  icon: s.icon,
                  colorIndex: s.color,
                  kind: s.kind,
                  scope: Value(s.scope),
                ),
                mode: InsertMode.insertOrIgnore,
              );
        } else {
          // Deleted before on another device: back, since the list needs it.
          await (db.update(db.categories)..where((c) => c.id.equals(s.id))).write(
            CategoriesCompanion(
              name: Value(s.name),
              scope: Value(s.scope),
              deletedAt: const Value(null),
              archived: const Value(false),
              updatedAt: Value(_after(deletedStarter.updatedAt)),
              dirty: const Value(true),
            ),
          );
        }
        report.categoriesCreated++;
        target[k] = s.id;
        kept.add(s.id);
      }
    }

    // 3. Entries, bills and budgets go to their category in their own scope.
    final byId = {for (final c in all) c.id: c};
    String? destination(String? categoryId, Scope scope, String note) {
      final c = byId[categoryId];
      if (c == null || c.kind != CategoryKind.expense) return categoryId;
      final name = starterNameFor(c.name, note: note) ?? c.name;
      return target[_key(scope, name)] ?? target[_key(scope, 'Other')];
    }

    for (final t in await (db.select(
      db.transactions,
    )..where((t) => t.deletedAt.isNull() & t.type.equalsValue(TxType.expense) & t.categoryId.isNotNull())).get()) {
      final to = destination(t.categoryId, t.scope, t.note);
      if (to == t.categoryId) continue;
      await (db.update(db.transactions)..where((x) => x.id.equals(t.id))).write(
        TransactionsCompanion(categoryId: Value(to), updatedAt: Value(_after(t.updatedAt)), dirty: const Value(true)),
      );
      report.entriesMoved++;
    }
    for (final r in await (db.select(
      db.recurringRules,
    )..where((r) => r.deletedAt.isNull() & r.type.equalsValue(TxType.expense) & r.categoryId.isNotNull())).get()) {
      final to = destination(r.categoryId, r.scope, r.note);
      if (to == r.categoryId) continue;
      await (db.update(db.recurringRules)..where((x) => x.id.equals(r.id))).write(
        RecurringRulesCompanion(categoryId: Value(to), updatedAt: Value(_after(r.updatedAt)), dirty: const Value(true)),
      );
    }
    await _moveBudgets(db, destination);

    // 4. Old categories whose entries went elsewhere are folded away. An
    //    older app version that still files into one has its entries moved
    //    on after the next sync (see Ledger.remapMergedCategories).
    for (final c in live.where((c) => !kept.contains(c.id))) {
      final into = destination(c.id, c.scope, '');
      final at = _after(c.updatedAt);
      await (db.update(db.categories)..where((x) => x.id.equals(c.id))).write(
        CategoriesCompanion(deletedAt: Value(at), updatedAt: Value(at), dirty: const Value(true)),
      );
      if (into != null && into != c.id) await db.setMeta('category.merged.${c.id}', into);
      report.categoriesFolded++;
    }

    // 5. The starters in the order they were chosen, your own after them.
    final order = [for (final s in starters) target[_key(s.scope, s.name)]!];
    final rest = live.where((c) => kept.contains(c.id) && !order.contains(c.id)).map((c) => c.id);
    var i = 0;
    for (final id in [...order, ...rest]) {
      final c = await (db.select(db.categories)..where((x) => x.id.equals(id))).getSingle();
      final sort = i++;
      if (c.sort == sort) continue;
      await (db.update(db.categories)..where((x) => x.id.equals(id))).write(
        CategoriesCompanion(sort: Value(sort), updatedAt: Value(_after(c.updatedAt)), dirty: const Value(true)),
      );
    }

    // Counters from older AI filing that could strand entries for good.
    await db.customStatement("DELETE FROM local_meta WHERE key LIKE 'quick.filing.tries.%'");
    await conformCategories(db);
    await db.setMeta(restructuredKey, '1');
  });
  return report;
}

int Function(Category, Category) _byUse(Map<String, int> counts) => (a, b) {
  final byCount = (counts[b.id] ?? 0).compareTo(counts[a.id] ?? 0);
  return byCount != 0 ? byCount : a.id.compareTo(b.id);
};

Future<Map<String, int>> _entryCounts(AppDatabase db) async {
  final rows = await db
      .customSelect(
        'SELECT category_id AS id, COUNT(*) AS n FROM transactions '
        'WHERE deleted_at IS NULL AND category_id IS NOT NULL GROUP BY category_id',
      )
      .get();
  return {for (final r in rows) r.read<String>('id'): r.read<int>('n')};
}

/// Rows saved with the retired third scope become personal. Returns how
/// many moved. Run by the restructure and after every sync (an older app
/// version can still save one).
Future<int> _retireOtherScope(AppDatabase db) async {
  var moved = 0;
  for (final t in await (db.select(
    db.transactions,
  )..where((t) => t.deletedAt.isNull() & t.scope.equalsValue(Scope.other))).get()) {
    await (db.update(db.transactions)..where((x) => x.id.equals(t.id))).write(
      TransactionsCompanion(
        scope: const Value(Scope.personal),
        updatedAt: Value(_after(t.updatedAt)),
        dirty: const Value(true),
      ),
    );
    moved++;
  }
  for (final r in await (db.select(
    db.recurringRules,
  )..where((r) => r.deletedAt.isNull() & r.scope.equalsValue(Scope.other))).get()) {
    await (db.update(db.recurringRules)..where((x) => x.id.equals(r.id))).write(
      RecurringRulesCompanion(
        scope: const Value(Scope.personal),
        updatedAt: Value(_after(r.updatedAt)),
        dirty: const Value(true),
      ),
    );
    moved++;
  }
  for (final b in await (db.select(
    db.budgets,
  )..where((b) => b.deletedAt.isNull() & b.scope.equalsValue(Scope.other))).get()) {
    await (db.update(db.budgets)..where((x) => x.id.equals(b.id))).write(
      BudgetsCompanion(
        scope: const Value(Scope.personal),
        updatedAt: Value(_after(b.updatedAt)),
        dirty: const Value(true),
      ),
    );
    moved++;
  }
  for (final c in await (db.select(
    db.categories,
  )..where((c) => c.deletedAt.isNull() & c.scope.equalsValue(Scope.other))).get()) {
    await (db.update(db.categories)..where((x) => x.id.equals(c.id))).write(
      CategoriesCompanion(
        scope: const Value(Scope.personal),
        updatedAt: Value(_after(c.updatedAt)),
        dirty: const Value(true),
      ),
    );
    moved++;
  }
  return moved;
}

/// Category budgets follow their category; two that land on the same one
/// become one, their limits added.
Future<void> _moveBudgets(AppDatabase db, String? Function(String?, Scope, String) destination) async {
  final live = await (db.select(db.budgets)..where((b) => b.deletedAt.isNull() & b.categoryId.isNotNull())).get();
  final cats = {for (final c in await db.select(db.categories).get()) c.id: c};
  final byCategory = <String, Budget>{};
  for (final b in live..sort((a, b) => a.id.compareTo(b.id))) {
    final from = cats[b.categoryId];
    final to = destination(b.categoryId, b.scope ?? from?.scope ?? Scope.personal, '');
    if (to == null) continue;
    final twin = byCategory[to];
    if (twin != null) {
      await (db.update(db.budgets)..where((t) => t.id.equals(twin.id))).write(
        BudgetsCompanion(
          limitCents: Value(twin.limitCents + b.limitCents),
          updatedAt: Value(_after(twin.updatedAt)),
          dirty: const Value(true),
        ),
      );
      final at = _after(b.updatedAt);
      await (db.update(db.budgets)..where((t) => t.id.equals(b.id))).write(
        BudgetsCompanion(deletedAt: Value(at), updatedAt: Value(at), dirty: const Value(true)),
      );
      byCategory[to] = twin.copyWith(limitCents: twin.limitCents + b.limitCents, updatedAt: _after(twin.updatedAt));
      continue;
    }
    final scope = cats[to]?.scope ?? b.scope;
    if (to != b.categoryId || scope != b.scope) {
      await (db.update(db.budgets)..where((t) => t.id.equals(b.id))).write(
        BudgetsCompanion(
          categoryId: Value(to),
          scope: Value(scope),
          updatedAt: Value(_after(b.updatedAt)),
          dirty: const Value(true),
        ),
      );
    }
    byCategory[to] = b.copyWith(categoryId: Value(to), scope: Value(scope), updatedAt: _after(b.updatedAt));
  }
}

/// Keeps every expense and recurring bill in a category of its own scope,
/// after every sync. Older app versions can still save an entry for the
/// retired third scope, or a personal entry in Rent: the entry's scope was
/// the choice made, so it stays, and the entry moves to the category of the
/// same name in that scope if there is one, otherwise to that scope's Other.
/// Also folds a fresh device's untouched starters into your categories of
/// the same name once they sync in. Returns how many rows changed.
Future<int> conformCategories(AppDatabase db) async {
  var moved = await _retireOtherScope(db);
  moved += await _foldDuplicateStarters(db);
  final cats = await (db.select(db.categories)..where((c) => c.deletedAt.isNull())).get();
  final byId = {for (final c in cats) c.id: c};
  final spending = cats.where((c) => c.kind == CategoryKind.expense && !c.archived).toList();

  String? home(String? categoryId, Scope scope) {
    final c = byId[categoryId];
    if (c == null || c.kind != CategoryKind.expense || c.scope == scope) return categoryId;
    Category? find(String name) => spending.where((k) => _key(k.scope, k.name) == _key(scope, name)).firstOrNull;
    return (find(c.name) ?? find('Other'))?.id;
  }

  for (final t in await (db.select(
    db.transactions,
  )..where((t) => t.deletedAt.isNull() & t.type.equalsValue(TxType.expense) & t.categoryId.isNotNull())).get()) {
    final to = home(t.categoryId, t.scope);
    if (to == t.categoryId) continue;
    await (db.update(db.transactions)..where((x) => x.id.equals(t.id))).write(
      TransactionsCompanion(categoryId: Value(to), updatedAt: Value(_after(t.updatedAt)), dirty: const Value(true)),
    );
    moved++;
  }
  for (final r in await (db.select(
    db.recurringRules,
  )..where((r) => r.deletedAt.isNull() & r.type.equalsValue(TxType.expense) & r.categoryId.isNotNull())).get()) {
    final to = home(r.categoryId, r.scope);
    if (to == r.categoryId) continue;
    await (db.update(db.recurringRules)..where((x) => x.id.equals(r.id))).write(
      RecurringRulesCompanion(categoryId: Value(to), updatedAt: Value(_after(r.updatedAt)), dirty: const Value(true)),
    );
    moved++;
  }
  // A category budget is for that category's scope.
  for (final b in await (db.select(db.budgets)..where((b) => b.deletedAt.isNull() & b.categoryId.isNotNull())).get()) {
    final c = byId[b.categoryId];
    if (c == null || c.kind != CategoryKind.expense || b.scope == c.scope) continue;
    await (db.update(db.budgets)..where((x) => x.id.equals(b.id))).write(
      BudgetsCompanion(scope: Value(c.scope), updatedAt: Value(_after(b.updatedAt)), dirty: const Value(true)),
    );
    moved++;
  }
  return moved;
}

/// A fresh install seeds the starter list before its first sync; then your
/// own categories arrive, some with the same names. The untouched starter
/// (still carrying the seed stamp) folds into yours, entries and all. Only
/// untouched seeds are ever folded: two categories you made stay two.
Future<int> _foldDuplicateStarters(AppDatabase db) async {
  final cats = await (db.select(
    db.categories,
  )..where((c) => c.deletedAt.isNull() & c.kind.equalsValue(CategoryKind.expense))).get();
  bool untouched(Category c) => c.updatedAt.toUtc().isBefore(DateTime.utc(2001));
  final groups = <String, List<Category>>{};
  for (final c in cats) {
    (groups[_key(c.scope, c.name)] ??= []).add(c);
  }
  var moved = 0;
  for (final group in groups.values.where((g) => g.length > 1)) {
    final yours = group.where((c) => !untouched(c)).toList()..sort((a, b) => a.id.compareTo(b.id));
    final seeds = group.where(untouched).toList()..sort((a, b) => a.id.compareTo(b.id));
    // Keep yours; with only seeds, the lowest id (the same on every device).
    final keep = yours.isNotEmpty ? yours.first : seeds.removeAt(0);
    for (final s in seeds) {
      for (final t in await (db.select(db.transactions)..where((t) => t.categoryId.equals(s.id))).get()) {
        await (db.update(db.transactions)..where((x) => x.id.equals(t.id))).write(
          TransactionsCompanion(
            categoryId: Value(keep.id),
            updatedAt: Value(_after(t.updatedAt)),
            dirty: const Value(true),
          ),
        );
        moved++;
      }
      for (final r in await (db.select(db.recurringRules)..where((r) => r.categoryId.equals(s.id))).get()) {
        await (db.update(db.recurringRules)..where((x) => x.id.equals(r.id))).write(
          RecurringRulesCompanion(
            categoryId: Value(keep.id),
            updatedAt: Value(_after(r.updatedAt)),
            dirty: const Value(true),
          ),
        );
        moved++;
      }
      for (final b in await (db.select(db.budgets)..where((b) => b.categoryId.equals(s.id))).get()) {
        await (db.update(db.budgets)..where((x) => x.id.equals(b.id))).write(
          BudgetsCompanion(categoryId: Value(keep.id), updatedAt: Value(_after(b.updatedAt)), dirty: const Value(true)),
        );
        moved++;
      }
      final at = _after(s.updatedAt);
      await (db.update(db.categories)..where((x) => x.id.equals(s.id))).write(
        CategoriesCompanion(deletedAt: Value(at), updatedAt: Value(at), dirty: const Value(true)),
      );
      await db.setMeta('category.merged.${s.id}', keep.id);
      moved++;
    }
  }
  return moved;
}
