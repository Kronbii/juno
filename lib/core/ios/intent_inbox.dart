import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:home_widget/home_widget.dart';
import 'package:juno/core/db/category_restructure.dart' show starterNameFor;
import 'package:juno/core/db/database.dart';
import 'package:juno/core/db/ledger.dart';
import 'package:juno/core/deeplink/quick_add.dart';
import 'package:juno/core/fx.dart';
import 'package:juno/core/money.dart';
import 'package:juno/features/smart/entry_parser.dart';

/// Entries logged on iOS without opening Juno — by the "Log expense" App
/// Intent from Siri, Shortcuts, Back Tap, the Action Button or a widget
/// button. The intent appends to a JSON inbox in the shared App Group; Juno
/// imports it on the next launch/resume. Contract (ios/Runner/JunoIntents.swift):
///
/// ```json
/// [{"id": "UUID", "amount": 12.5, "currency": "LBP", "category": "Groceries",
///   "scope": "household", "type": "expense", "note": "Spinneys",
///   "text": "12 coffee kalei", "at": "2026-10-01T09:30:00"}]
/// ```
class InboxItem {
  const InboxItem({
    required this.id,
    this.amount,
    this.currency,
    this.category,
    this.scope,
    this.type,
    this.note,
    this.text,
    this.at,
  });

  factory InboxItem.fromJson(Map<String, dynamic> j) => InboxItem(
    id: j['id'] as String,
    amount: (j['amount'] as num?)?.toDouble(),
    currency: (j['currency'] as String?)?.toUpperCase(),
    category: j['category'] as String?,
    scope: j['scope'] as String?,
    type: j['type'] as String?,
    note: j['note'] as String?,
    text: j['text'] as String?,
    at: j['at'] == null ? null : DateTime.tryParse(j['at'] as String),
  );

  final String id;
  final double? amount;
  final String? currency;
  final String? category;
  final String? scope;
  final String? type;
  final String? note;
  final String? text;
  final DateTime? at;
}

List<InboxItem> parseInbox(String? raw) {
  if (raw == null || raw.trim().isEmpty) return const [];
  try {
    final list = jsonDecode(raw) as List<dynamic>;
    return [
      for (final e in list)
        if (e is Map<String, dynamic> && e['id'] is String) InboxItem.fromJson(e),
    ];
  } on FormatException {
    return const [];
  }
}

/// Turns an inbox item into a row, or null when it can't be one (no amount).
/// Same matching as `juno://add` links. When the currency asked for has no
/// account, the amount is converted into the chosen account's currency at
/// today's rate rather than misread as that currency.
Future<TransactionsCompanion?> inboxToEntry(
  InboxItem item, {
  required List<Category> categories,
  required List<Account> accounts,
  required Map<String, double> rates,
  Map<String, String> memory = const {},
}) async {
  var q = QuickAdd(
    amountCents: item.amount == null ? null : (item.amount! * 100).round().abs(),
    currency: item.currency,
    category: item.category,
    scope: switch (item.scope?.toLowerCase()) {
      'household' => Scope.household,
      'personal' => Scope.personal,
      // The retired third scope (Shortcuts made before): yours.
      'other' => Scope.personal,
      _ => null,
    },
    type: switch (item.type?.toLowerCase()) {
      'income' => TxType.income,
      'expense' => TxType.expense,
      _ => null,
    },
    note: item.note,
    day: item.at == null ? null : Day.of(item.at!.isUtc ? item.at!.toLocal() : item.at!),
  );
  if (item.text != null && item.text!.trim().isNotEmpty) {
    final e = parseEntry(
      item.text!,
      categories: categories,
      memory: memory,
      hasLbpAccount: accounts.any((a) => a.currency == 'LBP'),
      prefer: q.scope,
      // "yesterday" means the day before it was said, not before Juno opened.
      now: item.at == null ? null : (item.at!.isUtc ? item.at!.toLocal() : item.at!),
    );
    q = QuickAdd(
      amountCents: q.amountCents ?? e.amountCents,
      currency: q.currency ?? e.currency,
      category: q.category ?? categories.where((c) => c.id == e.categoryId).firstOrNull?.name,
      scope: q.scope ?? e.scope,
      type: q.type ?? e.type,
      note: q.note ?? (e.note.isEmpty ? null : e.note),
      day: e.day ?? q.day,
    );
  }
  final cents = q.amountCents;
  if (cents == null || cents <= 0) return null;
  final r = resolveQuickAdd(q, categories, accounts);
  final account = r.account;
  if (account == null) return null;

  var amount = cents;
  var note = q.note ?? '';
  if (r.currencyMismatch) {
    final converted = Fx.tryToUsd(cents, q.currency!, rates) == null
        ? null
        : Fx.convert(cents, q.currency!, account.currency, rates);
    if (converted == null) return null;
    amount = converted;
    final original = Fx.format(cents, q.currency!);
    note = note.isEmpty ? original : '$note ($original)';
  }
  return TransactionsCompanion.insert(
    // The intent's id: importing the same inbox twice is a no-op.
    id: Value(item.id.toLowerCase()),
    type: r.type,
    scope: r.scope,
    amountCents: amount,
    accountId: account.id,
    categoryId: Value(r.category?.id),
    occurredOn: q.day ?? Day.today(),
    note: Value(note),
    tags: Value(EntryTags.store(['quick'])),
  );
}

abstract final class IntentInbox {
  static const appGroup = 'group.com.kronbii.juno';
  static const inboxKey = 'juno.inbox';
  static const catalogKey = 'juno.catalog';

  static bool get supported => !kIsWeb && !Platform.environment.containsKey('FLUTTER_TEST') && Platform.isIOS;

  /// Imports pending entries. Returns how many were added.
  static Future<int> drain(AppDatabase db) async {
    if (!supported) return 0;
    await HomeWidget.setAppGroupId(appGroup);
    final items = parseInbox(await HomeWidget.getWidgetData<String>(inboxKey));
    if (items.isEmpty) return 0;
    final unfinished = <InboxItem>[];
    final added = await importItems(db, items, onUnfinished: unfinished.add);
    // Kept for you to finish (no amount, no account…), never dropped.
    await keepUnfinished(db, unfinished);
    final handled = {for (final i in items) i.id};
    // Re-read before writing back: the intent may have appended meanwhile.
    final now = parseInbox(await HomeWidget.getWidgetData<String>(inboxKey));
    final remaining = [
      for (final i in now)
        if (!handled.contains(i.id)) i,
    ];
    await HomeWidget.saveWidgetData<String>(
      inboxKey,
      remaining.isEmpty ? null : jsonEncode([for (final i in remaining) _toJson(i)]),
    );
    return added;
  }

  /// Adds [items] not already in the ledger. Returns how many were added.
  /// Also used for items another device posted to the server inbox. An item
  /// that can't become an entry (no amount, no account to put it in, a
  /// currency with no rate) goes to [onUnfinished]; one bad item never stops
  /// the rest.
  static Future<int> importItems(
    AppDatabase db,
    List<InboxItem> items, {
    void Function(InboxItem item)? onUnfinished,
  }) async {
    final ledger = Ledger(db);
    final categories = await (db.select(db.categories)..where((c) => c.deletedAt.isNull())).get();
    // In your order, so "the first account" is the one you put first, not
    // whichever happened to sync in first.
    final accounts =
        await (db.select(db.accounts)
              ..where((a) => a.deletedAt.isNull() & a.archived.equals(false))
              ..orderBy([(a) => OrderingTerm(expression: a.sort), (a) => OrderingTerm(expression: a.name)]))
            .get();
    final rates = {'USD': 1.0, ...await ledger.rates()};
    final memory = await ledger.merchantCategoryMemory();
    var added = 0;
    for (final raw in items) {
      final exists = await (db.select(
        db.transactions,
      )..where((t) => t.id.equals(raw.id.toLowerCase()))).getSingleOrNull();
      if (exists != null) continue;
      final item = withKnownCategory(raw, categories);
      try {
        final row = await inboxToEntry(item, categories: categories, accounts: accounts, rates: rates, memory: memory);
        if (row == null) {
          onUnfinished?.call(raw);
          continue;
        }
        final id = await ledger.addTransaction(row);
        // Read from the sentence rather than chosen: the AI takes a second look.
        if (item.category == null && row.categoryId.value != null) await ledger.markFiling(id, byAi: false);
        added++;
      } on Object {
        onUnfinished?.call(raw);
      }
    }
    return added;
  }

  /// A category named by an older Shortcut ("Coffee", "Utilities") that no
  /// longer exists is read as the list category it became, or dropped so
  /// the note decides (history, keywords, then the AI).
  static InboxItem withKnownCategory(InboxItem item, List<Category> categories) {
    final name = item.category?.trim();
    if (name == null || name.isEmpty) return item;
    bool exists(String n) => categories.any((c) => c.name.toLowerCase() == n.toLowerCase());
    if (exists(name)) return item;
    final mapped = starterNameFor(name);
    return InboxItem(
      id: item.id,
      amount: item.amount,
      currency: item.currency,
      category: mapped != null && exists(mapped) ? mapped : null,
      scope: item.scope,
      type: item.type,
      note: item.note ?? (mapped == null ? name : null),
      text: item.text,
      at: item.at,
    );
  }

  static const _unfinishedKey = 'inbox.unfinished';

  /// Remembers items that couldn't become entries, for you to finish.
  static Future<void> keepUnfinished(AppDatabase db, List<InboxItem> items) async {
    if (items.isEmpty) return;
    final known = parseInbox(await db.meta(_unfinishedKey));
    final ids = {for (final i in known) i.id.toLowerCase()};
    final all = [
      ...known,
      for (final i in items)
        if (ids.add(i.id.toLowerCase())) i,
    ];
    await db.setMeta(_unfinishedKey, jsonEncode([for (final i in all) _toJson(i)]));
  }

  /// Back Tap entries still waiting for you: those not yet logged (here or
  /// on another device, under the same id) and not dismissed.
  static Stream<List<InboxItem>> watchUnfinished(AppDatabase db) => db
      .customSelect(
        'SELECT value FROM local_meta WHERE key = ?',
        variables: [Variable.withString(_unfinishedKey)],
        readsFrom: {db.localMeta, db.transactions},
      )
      .watch()
      .asyncMap((rows) async {
        final items = parseInbox(rows.firstOrNull?.read<String>('value'));
        if (items.isEmpty) return const <InboxItem>[];
        final logged = {
          for (final r
              in await db
                  .customSelect(
                    'SELECT id FROM transactions WHERE id IN (${List.filled(items.length, '?').join(',')})',
                    variables: [for (final i in items) Variable.withString(i.id.toLowerCase())],
                  )
                  .get())
            r.read<String>('id'),
        };
        return [
          for (final i in items)
            if (!logged.contains(i.id.toLowerCase())) i,
        ];
      });

  /// Forgets an unfinished item (logged by hand, or not wanted).
  static Future<void> dismissUnfinished(AppDatabase db, String id) async {
    final rest = [
      for (final i in parseInbox(await db.meta(_unfinishedKey)))
        if (i.id.toLowerCase() != id.toLowerCase()) i,
    ];
    if (rest.isEmpty) {
      await db.clearMeta(_unfinishedKey);
    } else {
      await db.setMeta(_unfinishedKey, jsonEncode([for (final i in rest) _toJson(i)]));
    }
  }

  /// Publishes names the App Intent can offer (Siri's category picker).
  static Future<void> publishCatalog(AppDatabase db) async {
    if (!supported) return;
    final categories =
        await (db.select(db.categories)
              ..where((c) => c.deletedAt.isNull() & c.archived.equals(false))
              ..orderBy([(c) => OrderingTerm(expression: c.sort)]))
            .get();
    final accounts = await (db.select(
      db.accounts,
    )..where((a) => a.deletedAt.isNull() & a.archived.equals(false))).get();
    await HomeWidget.setAppGroupId(appGroup);
    await HomeWidget.saveWidgetData<String>(
      catalogKey,
      jsonEncode({
        'categories': [
          for (final c in categories) {'name': c.name, 'kind': c.kind.name, 'scope': c.scope.name},
        ],
        'currencies': {for (final a in accounts) a.currency}.toList(),
      }),
    );
  }

  static Map<String, dynamic> _toJson(InboxItem i) => {
    'id': i.id,
    'amount': ?i.amount,
    'currency': ?i.currency,
    'category': ?i.category,
    'scope': ?i.scope,
    'type': ?i.type,
    'note': ?i.note,
    'text': ?i.text,
    if (i.at != null) 'at': i.at!.toIso8601String(),
  };
}
