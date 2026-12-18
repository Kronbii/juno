// Where the database lives, and keeping debug builds off real data.
//
// On Linux the database moves once from ~/Documents (visible, easy to delete
// or sync by accident) to the app-support folder, with its journal/WAL
// companions, never over anything already there, and falling back to
// Documents whenever the move can't finish. Debug builds open `juno-dev`
// and don't sync unless asked.
import 'dart:io';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juno/core/db/database.dart';
import 'package:juno/core/db/db_location.dart';
import 'package:juno/core/db/ledger.dart';
import 'package:juno/core/db/seed.dart';
import 'package:juno/core/dev_guard.dart';
import 'package:path/path.dart' as p;

void main() {
  group('database location (Linux)', () {
    late Directory root;
    late Directory docs;
    late Directory support;

    setUp(() {
      root = Directory.systemTemp.createTempSync('juno-location');
      docs = Directory(p.join(root.path, 'Documents'))..createSync();
      support = Directory(p.join(root.path, 'share', 'com.kronbii.juno'));
    });
    tearDown(() async {
      // A test may leave a folder read-only.
      await Process.run('chmod', ['-R', 'u+rwx', root.path]);
      root.deleteSync(recursive: true);
    });

    Future<Directory> resolve({String name = 'juno', bool linux = true}) => resolveDatabaseDirectory(
      name,
      linux: linux,
      support: () async => support,
      documents: () async => docs,
    );

    File at(Directory d, String suffix, {String name = 'juno'}) => File(p.join(d.path, '$name.sqlite$suffix'));

    /// Every file in [d], name → text.
    Map<String, String> files(Directory d) => {
      if (d.existsSync())
        for (final f in d.listSync().whereType<File>()) p.basename(f.path): f.readAsStringSync(),
    };

    test('moves the database with its companions, once', () async {
      at(docs, '').writeAsStringSync('db');
      at(docs, '-wal').writeAsStringSync('wal');
      at(docs, '-shm').writeAsStringSync('shm');
      at(docs, '-journal').writeAsStringSync('journal');

      expect((await resolve()).path, support.path);
      expect(files(support), {
        'juno.sqlite': 'db',
        'juno.sqlite-wal': 'wal',
        'juno.sqlite-shm': 'shm',
        'juno.sqlite-journal': 'journal',
      });
      expect(files(docs), isEmpty);

      // A copy reappearing in Documents later (a sync folder, a restore by
      // hand) is never moved over the one in use.
      at(docs, '').writeAsStringSync('stale');
      expect((await resolve()).path, support.path);
      expect(at(support, '').readAsStringSync(), 'db');
      expect(at(docs, '').readAsStringSync(), 'stale');
    });

    test('a real ledger opens from its new home with every row', () async {
      final old = AppDatabase.memory(NativeDatabase(at(docs, '')));
      await Ledger(old).addTransaction(
        TransactionsCompanion.insert(
          type: TxType.expense,
          scope: Scope.personal,
          amountCents: 145000,
          accountId: seedId('acct:checking'),
          occurredOn: '2026-12-01',
          note: const Value('rent'),
        ),
      );
      await old.close();

      final d = await resolve();
      final moved = AppDatabase.memory(NativeDatabase(File(p.join(d.path, 'juno.sqlite'))));
      final r = await moved.customSelect("SELECT COUNT(*) AS n FROM transactions WHERE note = 'rent'").getSingle();
      expect(r.read<int>('n'), 1);
      await moved.close();
      expect(at(docs, '').existsSync(), isFalse);
    });

    test('a database already in app support wins; Documents is left alone', () async {
      support.createSync(recursive: true);
      at(support, '').writeAsStringSync('new');
      at(docs, '').writeAsStringSync('old');
      at(docs, '-journal').writeAsStringSync('old journal');
      expect((await resolve()).path, support.path);
      expect(files(support), {'juno.sqlite': 'new'});
      expect(files(docs), {'juno.sqlite': 'old', 'juno.sqlite-journal': 'old journal'});
    });

    test('a companion already in app support with its twin in Documents: no move, Documents opens', () async {
      support.createSync(recursive: true);
      at(support, '-wal').writeAsStringSync('someone else’s wal');
      at(docs, '').writeAsStringSync('db');
      at(docs, '-wal').writeAsStringSync('wal');
      expect((await resolve()).path, docs.path);
      expect(files(support), {'juno.sqlite-wal': 'someone else’s wal'});
      expect(files(docs), {'juno.sqlite': 'db', 'juno.sqlite-wal': 'wal'});
    });

    test('a move cut short after the companions carries on with the database', () async {
      support.createSync(recursive: true);
      at(support, '-journal').writeAsStringSync('journal'); // moved last time
      at(docs, '').writeAsStringSync('db');
      expect((await resolve()).path, support.path);
      expect(files(support), {'juno.sqlite': 'db', 'juno.sqlite-journal': 'journal'});
      expect(files(docs), isEmpty);
    });

    test('when the database can’t be moved, the companions go back and Documents opens', () async {
      support.createSync(recursive: true);
      // Something in the way of the database itself (not a file, so not
      // "already there"): its companions move, then it fails.
      Directory(at(support, '').path).createSync();
      at(docs, '').writeAsStringSync('db');
      at(docs, '-wal').writeAsStringSync('wal');
      at(docs, '-shm').writeAsStringSync('shm');
      expect((await resolve()).path, docs.path);
      expect(files(docs), {'juno.sqlite': 'db', 'juno.sqlite-wal': 'wal', 'juno.sqlite-shm': 'shm'});
      expect(files(support), isEmpty);
    });

    test('an app-support folder that can’t be written: Documents opens, untouched', () async {
      if (Platform.environment['USER'] == 'root') return; // root writes anywhere
      support.createSync(recursive: true);
      await Process.run('chmod', ['555', support.path]);
      at(docs, '').writeAsStringSync('db');
      at(docs, '-journal').writeAsStringSync('journal');
      expect((await resolve()).path, docs.path);
      expect(files(docs), {'juno.sqlite': 'db', 'juno.sqlite-journal': 'journal'});
      expect(files(support), isEmpty);
    });

    test('an app-support folder that can’t be made: Documents opens', () async {
      // A file where the folder should be.
      Directory(p.dirname(support.path)).createSync(recursive: true);
      File(support.path).writeAsStringSync('in the way');
      at(docs, '').writeAsStringSync('db');
      expect((await resolve()).path, docs.path);
      expect(at(docs, '').readAsStringSync(), 'db');
    });

    test('a desktop with no Documents folder to look in: app support, nothing to move', () async {
      final d = await resolveDatabaseDirectory(
        'juno',
        linux: true,
        support: () async => support,
        documents: () async => throw const FileSystemException('no XDG documents folder'),
      );
      expect(d.path, support.path);
      expect(support.existsSync(), isTrue);
    });

    test('a new install opens app support (made on the way)', () async {
      expect((await resolve()).path, support.path);
      expect(support.existsSync(), isTrue);
      expect(files(support), isEmpty);
    });

    test('each database name moves on its own', () async {
      at(docs, '', name: 'juno-dev').writeAsStringSync('dev');
      at(docs, '').writeAsStringSync('real');
      expect((await resolve(name: 'juno-dev')).path, support.path);
      expect(files(support), {'juno-dev.sqlite': 'dev'});
      expect(files(docs), {'juno.sqlite': 'real'});
    });

    test('not Linux (the iPhone): Documents, nothing moved', () async {
      at(docs, '').writeAsStringSync('db');
      expect((await resolve(linux: false)).path, docs.path);
      expect(support.existsSync(), isFalse);
      expect(files(docs), {'juno.sqlite': 'db'});
    });

    test('when rename fails (another disk), the files are copied into place', () {
      if (Platform.environment['USER'] == 'root') return; // root writes anywhere
      // A read-only Documents makes rename fail as a cross-disk move would,
      // while still letting the files be read and copied. Removing the
      // originals then fails too: they stay behind, unused.
      support.createSync(recursive: true);
      at(docs, '').writeAsStringSync('db');
      at(docs, '-journal').writeAsStringSync('journal');
      Process.runSync('chmod', ['555', docs.path]);
      expect(moveDatabase('juno', from: docs, to: support).path, support.path);
      expect(files(support), {'juno.sqlite': 'db', 'juno.sqlite-journal': 'journal'});
      expect(files(docs), {'juno.sqlite': 'db', 'juno.sqlite-journal': 'journal'});
    });
  });

  group('dev guard', () {
    tearDown(DevGuard.reset);

    test('tests run as debug builds: off real data by default', () {
      expect(DevGuard.isDebugBuild, isTrue);
      expect(DevGuard.dbName, DevGuard.devDbName);
      expect(syncAllowed, isFalse);
      expect(DevGuard.prefsPrefix, DevGuard.devPrefsPrefix);
    });

    test('a debug build opens juno-dev, keeps its own settings and doesn’t sync', () {
      DevGuard.debugBuildOverride = true;
      DevGuard.dbDefineOverride = '';
      DevGuard.devSyncOverride = false;
      expect(DevGuard.dbName, 'juno-dev');
      expect(DevGuard.onRealData, isFalse);
      expect(syncAllowed, isFalse);
      expect(DevGuard.prefsPrefix, 'juno-dev.');
      expect(DevGuard.prefsPrefix!.startsWith('flutter.'), isFalse, reason: 'the real app would load them');
    });

    test('JUNO_DB and JUNO_DEV_SYNC opt a debug build back in', () {
      DevGuard.debugBuildOverride = true;
      DevGuard.dbDefineOverride = 'juno';
      DevGuard.devSyncOverride = true;
      expect(DevGuard.dbName, 'juno');
      expect(DevGuard.prefsPrefix, isNull, reason: 'the real database comes with the real settings');
      expect(syncAllowed, isTrue);
      DevGuard.dbDefineOverride = 'scratch';
      expect(DevGuard.dbName, 'scratch');
      expect(DevGuard.prefsPrefix, 'juno-dev.');
    });

    test('release builds are unchanged', () {
      DevGuard.debugBuildOverride = false;
      DevGuard.dbDefineOverride = '';
      DevGuard.devSyncOverride = false;
      expect(DevGuard.dbName, 'juno');
      expect(syncAllowed, isTrue);
      expect(DevGuard.prefsPrefix, isNull);
      DevGuard.dbDefineOverride = 'demo';
      expect(DevGuard.dbName, 'demo');
      expect(DevGuard.prefsPrefix, isNull);
    });
  });
}
