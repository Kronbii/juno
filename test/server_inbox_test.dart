import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juno/core/db/database.dart';
import 'package:juno/core/db/ledger.dart';
import 'package:juno/core/ios/intent_inbox.dart';
import 'package:juno/core/sync/server_inbox.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// juno_inbox in memory, oldest first like the real query.
class FakeInboxRemote implements ServerInboxRemote {
  final rows = <Map<String, dynamic>>[];
  final registered = <(String, String)>[];
  final deletes = <List<String>>[];
  final limits = <int>[];
  bool failRegister = false;
  var _clock = 0;

  void put(Map<String, dynamic> item) => rows.add({
    'id': (item['id'] as String).toLowerCase(),
    'item': item,
    'created_at': DateTime.utc(2026, 12, 18, 9).add(Duration(seconds: _clock++)).toIso8601String(),
  });

  List<String> get ids => [for (final r in rows) r['id'] as String];

  @override
  Future<void> registerDevice(String hash, String label) async {
    if (failRegister) throw Exception('offline');
    registered.add((hash, label));
  }

  @override
  Future<List<Map<String, dynamic>>> fetch(int limit) async {
    limits.add(limit);
    final sorted = [...rows]..sort((a, b) => (a['created_at'] as String).compareTo(b['created_at'] as String));
    return [for (final r in sorted.take(limit)) Map<String, dynamic>.of(r)];
  }

  @override
  Future<void> delete(List<String> ids) async {
    deletes.add(ids);
    rows.removeWhere((r) => ids.contains(r['id']));
  }
}

const idA = '7c9e6679-7425-40de-944b-e07fc1f90ae7';
const idB = '0b8e3a52-5f0c-4a43-9d0e-6b1f2c3d4e5f';
const idC = '3f2504e0-4f89-41d3-9a0c-0305e82c3301';
const idD = 'a1b2c3d4-e5f6-4789-abcd-ef0123456789';

void main() {
  late AppDatabase db;
  late FakeInboxRemote remote;

  setUp(() {
    db = AppDatabase.memory(NativeDatabase.memory());
    remote = FakeInboxRemote();
  });
  tearDown(() => db.close());

  Future<int> count([String? id]) async {
    final row = await db
        .customSelect(
          id == null ? 'SELECT COUNT(*) AS n FROM transactions' : 'SELECT COUNT(*) AS n FROM transactions WHERE id = ?',
          variables: [if (id != null) Variable.withString(id)],
        )
        .getSingle();
    return row.read<int>('n');
  }

  group('drainServerInbox', () {
    test('imports each entry once and deletes what it imported', () async {
      final before = await count();
      remote
        ..put({'id': idA, 'amount': 12.5, 'note': 'Coffee', 'scope': 'personal', 'type': 'expense'})
        ..put({'id': idB, 'text': '40 taxi', 'at': '2026-12-18T09:30:00'});

      expect(await drainServerInbox(db: db, remote: remote), 2);
      expect(remote.limits, [200]);
      expect(remote.rows, isEmpty);
      expect(await count(), before + 2);
      final a = await (db.select(db.transactions)..where((t) => t.id.equals(idA))).getSingle();
      expect(a.amountCents, 1250);
      final b = await (db.select(db.transactions)..where((t) => t.id.equals(idB))).getSingle();
      expect(b.amountCents, 4000);
      expect(b.occurredOn, '2026-12-18');

      // Nothing left: a second drain adds nothing and deletes nothing.
      expect(await drainServerInbox(db: db, remote: remote), 0);
      expect(remote.deletes, hasLength(1));
      expect(await count(), before + 2);
    });

    test('server first, then the phone imports the same id from its local inbox: one row', () async {
      final item = {'id': idA, 'amount': 3, 'note': 'Bread'};
      remote.put(item);
      expect(await drainServerInbox(db: db, remote: remote), 1);

      final local = parseInbox(jsonEncode([item]));
      expect(await IntentInbox.importItems(db, local), 0);
      expect(await count(idA), 1);
    });

    test('phone first, then the server copy arrives: one row, server copy deleted', () async {
      final item = {'id': idA, 'amount': 3, 'note': 'Bread'};
      expect(await IntentInbox.importItems(db, parseInbox(jsonEncode([item]))), 1);

      remote.put(item);
      expect(await drainServerInbox(db: db, remote: remote), 0);
      expect(remote.rows, isEmpty);
      expect(await count(idA), 1);
    });

    test('an uppercase id from the intent still matches the lowercase row', () async {
      remote.put({'id': idA.toUpperCase(), 'amount': 5});
      expect(await drainServerInbox(db: db, remote: remote), 1);
      expect(await count(idA), 1);
      expect(remote.rows, isEmpty);
    });

    test('entries with no amount stay on the server and are reported, not dropped', () async {
      remote
        ..put({'id': idA, 'category': 'Coffee'}) // no amount at all
        ..put({'id': idB, 'text': 'coffee kalei'}) // a sentence with no number
        ..put({'id': idC, 'amount': 7});
      final unfiled = <InboxItem>[];

      expect(await drainServerInbox(db: db, remote: remote, onUnfiled: unfiled.addAll), 1);
      expect(remote.ids, unorderedEquals([idA, idB]));
      expect([for (final i in unfiled) i.id], unorderedEquals([idA, idB]));
      expect(remote.deletes.single, [idC]);
      expect(await count(idA), 0);
      expect(await count(idB), 0);

      // Still there next time, still not imported.
      unfiled.clear();
      expect(await drainServerInbox(db: db, remote: remote, onUnfiled: unfiled.addAll), 0);
      expect(unfiled, hasLength(2));
      expect(remote.ids, hasLength(2));
    });

    test('malformed entries are deleted, the rest still import', () async {
      remote.rows.addAll([
        {'id': idA, 'item': 'not an object', 'created_at': '2026-12-18T09:00:00Z'},
        {
          'id': idB,
          'item': {'id': idB, 'amount': 'twelve'},
          'created_at': '2026-12-18T09:00:01Z',
        },
        {
          'id': idC,
          'item': {'id': idC, 'amount': 4, 'note': 42},
          'created_at': '2026-12-18T09:00:02Z',
        },
        {
          'id': idD,
          'item': {'id': idD, 'amount': 9},
          'created_at': '2026-12-18T09:00:03Z',
        },
      ]);
      expect(await drainServerInbox(db: db, remote: remote), 1);
      expect(remote.rows, isEmpty);
      expect(await count(idD), 1);
      expect(await count(idB), 0);
    });

    test('an entry deleted on a device is not brought back, and leaves the server', () async {
      final ledger = Ledger(db);
      remote.put({'id': idA, 'amount': 8});
      await drainServerInbox(db: db, remote: remote);
      await ledger.deleteTransaction(idA);

      remote.put({'id': idA, 'amount': 8}); // re-sent, e.g. a retried upload
      expect(await drainServerInbox(db: db, remote: remote), 0);
      expect(remote.rows, isEmpty);
      expect(await count(idA), 1);
      final row = await (db.select(db.transactions)..where((t) => t.id.equals(idA))).getSingle();
      expect(row.deletedAt, isNotNull);
    });

    test('takes at most the limit per run, oldest first', () async {
      for (var i = 0; i < 5; i++) {
        remote.put({'id': '00000000-0000-4000-8000-00000000000$i', 'amount': i + 1});
      }
      expect(await drainServerInbox(db: db, remote: remote, limit: 3), 3);
      expect(remote.ids, ['00000000-0000-4000-8000-000000000003', '00000000-0000-4000-8000-000000000004']);
      expect(await drainServerInbox(db: db, remote: remote, limit: 3), 2);
      expect(remote.rows, isEmpty);
    });

    test('an empty inbox touches nothing', () async {
      expect(await drainServerInbox(db: db, remote: remote), 0);
      expect(remote.deletes, isEmpty);
    });
  });

  group('DeviceUploadSecret', () {
    late SharedPreferences prefs;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
    });

    test('one URL-safe 32-byte secret, kept; the hash is its SHA-256 hex', () async {
      final s = await DeviceUploadSecret.secret(prefs);
      expect(s, matches(RegExp(r'^[A-Za-z0-9_-]{43}$')));
      expect(base64Url.decode('$s='), hasLength(32));
      expect(await DeviceUploadSecret.secret(prefs), s);
      expect(prefs.getString(DeviceUploadSecret.secretKey), s);

      final h = await DeviceUploadSecret.hash(prefs);
      expect(h, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(h, sha256.convert(utf8.encode(s)).toString());
    });

    test('registers once per secret, and again after forget()', () async {
      await DeviceUploadSecret.ensureRegistered(remote, prefs, label: 'iPhone');
      await DeviceUploadSecret.ensureRegistered(remote, prefs, label: 'iPhone');
      expect(remote.registered, hasLength(1));
      final first = remote.registered.single.$1;
      expect(first, await DeviceUploadSecret.hash(prefs));
      expect(prefs.getString(DeviceUploadSecret.registeredKey), first);

      await DeviceUploadSecret.forget(prefs);
      await DeviceUploadSecret.ensureRegistered(remote, prefs, label: 'iPhone');
      expect(remote.registered, hasLength(2));
      expect(remote.registered.last.$1, isNot(first));
    });

    test('re-registers when the stored secret changed', () async {
      await DeviceUploadSecret.ensureRegistered(remote, prefs, label: 'iPhone');
      await prefs.setString(DeviceUploadSecret.secretKey, 'another-secret-restored-from-a-backup');
      await DeviceUploadSecret.ensureRegistered(remote, prefs, label: 'iPhone');
      expect(remote.registered, hasLength(2));
      expect(remote.registered.last.$1, DeviceUploadSecret.hashOf('another-secret-restored-from-a-backup'));
    });

    test('a failed registration is retried next time', () async {
      remote.failRegister = true;
      await expectLater(DeviceUploadSecret.ensureRegistered(remote, prefs, label: 'iPhone'), throwsException);
      expect(prefs.getString(DeviceUploadSecret.registeredKey), isNull);

      remote.failRegister = false;
      await DeviceUploadSecret.ensureRegistered(remote, prefs, label: 'iPhone');
      expect(remote.registered, hasLength(1));
    });
  });

  test('uploadConfig is what the Swift uploader reads', () {
    final c = uploadConfig(url: 'https://example.supabase.co/', anonKey: 'anon', secret: 's3cret');
    expect(c, {'url': 'https://example.supabase.co', 'anonKey': 'anon', 'secret': 's3cret'});
    expect(jsonDecode(jsonEncode(c)), c);
    expect(uploadConfigKey, 'juno.upload');
  });
}
