import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// The files SQLite may keep beside a database, by suffix.
const companionSuffixes = ['-wal', '-shm', '-journal'];

/// The folder the database `<name>.sqlite` is opened from.
///
/// On Linux that's the app-support folder (`~/.local/share/com.kronbii.juno`)
/// rather than `~/Documents`, where a visible `juno.sqlite` was easy to
/// delete, tidy away or sync by accident. A database still in Documents is
/// moved over once ([moveDatabase]); when that fails, Documents is opened as
/// before. Elsewhere (the iPhone) the folder stays Documents.
///
/// [linux], [support] and [documents] stand in for the platform in tests.
Future<Directory> resolveDatabaseDirectory(
  String name, {
  bool? linux,
  Future<Directory> Function()? support,
  Future<Directory> Function()? documents,
}) async {
  final lookUpDocuments = documents ?? getApplicationDocumentsDirectory;
  if (!(linux ?? Platform.isLinux)) return lookUpDocuments();
  // Only needed to find an old database: a desktop without a Documents
  // folder just has nothing to move.
  Directory? docs;
  try {
    docs = await lookUpDocuments();
  } on Object {
    docs = null;
  }
  try {
    final target = await (support ?? getApplicationSupportDirectory)();
    await target.create(recursive: true);
    return docs == null ? target : moveDatabase(name, from: docs, to: target);
  } on Object {
    if (docs != null) return docs;
    rethrow;
  }
}

/// Moves `<name>.sqlite` and its companions (`-wal`, `-shm`, `-journal`) from
/// [from] to [to], once, and returns the folder to open.
///
/// - [to] already has the database: nothing moves, [to] is opened (whatever
///   is left in [from] is never copied over it).
/// - [from] has none: nothing to move, [to] is opened (a new install).
/// - Otherwise the companions move first and the database last, so the
///   database only appears in [to] once its companions are there: a journal
///   or WAL left behind would lose or corrupt its last writes. A rename, or a
///   copy when the folders are on different disks.
/// - Nothing at [to] is ever overwritten: a companion already there with its
///   twin still in [from] stops the move. (One whose twin is gone was moved
///   by a run cut short, and the move carries on.)
/// - When any step fails the files already moved go back and [from] is
///   opened.
Directory moveDatabase(String name, {required Directory from, required Directory to}) {
  File at(Directory d, String suffix) => File(p.join(d.path, '$name.sqlite$suffix'));
  if (p.equals(p.canonicalize(from.path), p.canonicalize(to.path))) return to;
  if (at(to, '').existsSync()) return to;
  if (!at(from, '').existsSync()) return to;

  final moving = <String>[];
  for (final s in companionSuffixes) {
    final src = at(from, s);
    if (at(to, s).existsSync()) {
      if (src.existsSync()) return from;
      continue;
    }
    if (src.existsSync()) moving.add(s);
  }
  moving.add('');

  final done = <(File src, File dst, bool copied)>[];
  try {
    for (final s in moving) {
      final src = at(from, s);
      final dst = at(to, s);
      done.add((src, dst, _place(src, dst)));
    }
  } on Object {
    for (final (src, dst, copied) in done.reversed) {
      try {
        if (copied) {
          dst.deleteSync();
        } else {
          dst.renameSync(src.path);
        }
      } on Object {
        // Best effort: what stays in [to] is a copy or is found next time.
      }
    }
    return from;
  }
  // Everything is in place: the originals of copied files can go.
  for (final (src, _, copied) in done) {
    if (!copied) continue;
    try {
      src.deleteSync();
    } on Object {
      // A stale copy left in Documents; the database in [to] is the one used.
    }
  }
  return to;
}

/// Puts [src] at [dst], never over an existing file: a rename, or — across
/// disks, where rename fails — a copy under a temporary name renamed into
/// place. Returns whether it copied (the original is still there).
bool _place(File src, File dst) {
  if (dst.existsSync()) throw FileSystemException('Already there', dst.path);
  try {
    src.renameSync(dst.path);
    return false;
  } on FileSystemException {
    final tmp = File('${dst.path}.moving');
    try {
      if (tmp.existsSync()) tmp.deleteSync();
      src.copySync(tmp.path);
      if (dst.existsSync()) throw FileSystemException('Already there', dst.path);
      tmp.renameSync(dst.path);
    } on Object {
      if (tmp.existsSync()) tmp.deleteSync();
      rethrow;
    }
    return true;
  }
}
