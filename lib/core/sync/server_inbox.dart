import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:juno/core/db/database.dart';
import 'package:juno/core/ios/intent_inbox.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// The server side of the iPhone inbox.
///
/// App Intents (Back Tap, Shortcuts, Siri) run without Juno and can't use
/// its Supabase session, so each signed-in phone holds an upload secret of
/// its own: Juno registers the secret's SHA-256 with the server
/// ([DeviceUploadSecret.ensureRegistered]) and hands the secret to the
/// intents ([uploadConfig], written to [uploadConfigKey] in the App Group).
/// An intent posts its entry to the `inbox` edge function as well as to the
/// phone's local inbox; any signed-in device then turns server entries into
/// transactions on sync ([drainServerInbox]). Entries keep the intent's id,
/// so the phone importing the same entry from its local inbox converges on
/// one row.
abstract class ServerInboxRemote {
  /// Ties [hash] (SHA-256 hex of the device secret) to the signed-in user.
  Future<void> registerDevice(String hash, String label);

  /// The oldest pending entries, at most [limit]: rows of `juno_inbox`,
  /// each `{id, item, created_at}`.
  Future<List<Map<String, dynamic>>> fetch(int limit);

  /// Removes entries by id.
  Future<void> delete(List<String> ids);
}

class SupabaseServerInboxRemote implements ServerInboxRemote {
  SupabaseServerInboxRemote(this._c);

  final SupabaseClient _c;

  // Ids travel in the URL of a delete; 50 keeps it well under URL limits.
  static const _deleteChunk = 50;

  @override
  Future<void> registerDevice(String hash, String label) async {
    await _c.rpc<dynamic>('juno_register_device', params: {'p_hash': hash, 'p_label': label});
  }

  @override
  Future<List<Map<String, dynamic>>> fetch(int limit) async {
    // postgrest-dart's order() defaults to descending: oldest first is explicit.
    final rows = await _c
        .from('juno_inbox')
        .select('id, item, created_at')
        .order('created_at', ascending: true)
        .limit(limit);
    return List<Map<String, dynamic>>.from(rows);
  }

  @override
  Future<void> delete(List<String> ids) async {
    for (var i = 0; i < ids.length; i += _deleteChunk) {
      await _c.from('juno_inbox').delete().inFilter('id', ids.sublist(i, min(i + _deleteChunk, ids.length)));
    }
  }
}

/// This device's upload secret: 32 random bytes, URL-safe base64, made once
/// and kept in SharedPreferences. Only its SHA-256 leaves the device through
/// the app; the secret itself goes to the App Group for the intents.
abstract final class DeviceUploadSecret {
  static const secretKey = 'upload.secret';

  /// The hash last registered with the server.
  static const registeredKey = 'upload.registered';

  /// The secret, created on first use.
  static Future<String> secret(SharedPreferences prefs, {Random? random}) async {
    final existing = prefs.getString(secretKey);
    if (existing != null && existing.isNotEmpty) return existing;
    final r = random ?? Random.secure();
    final value = base64Url.encode([for (var i = 0; i < 32; i++) r.nextInt(256)]).replaceAll('=', '');
    await prefs.setString(secretKey, value);
    return value;
  }

  /// SHA-256 of [secret], lowercase hex: what the server stores.
  static String hashOf(String secret) => sha256.convert(utf8.encode(secret)).toString();

  /// SHA-256 hex of this device's secret (creating the secret if needed).
  static Future<String> hash(SharedPreferences prefs) async => hashOf(await secret(prefs));

  /// Registers this device's secret unless that exact hash already was.
  /// A new secret (after [forget]) registers again. Errors from [remote]
  /// propagate and nothing is remembered, so the next call retries.
  static Future<void> ensureRegistered(
    ServerInboxRemote remote,
    SharedPreferences prefs, {
    required String label,
  }) async {
    final h = await hash(prefs);
    if (prefs.getString(registeredKey) == h) return;
    await remote.registerDevice(h, label);
    await prefs.setString(registeredKey, h);
  }

  /// Drops the secret and its registration (call on sign-out): the next
  /// sign-in, perhaps to another account, gets a fresh secret.
  static Future<void> forget(SharedPreferences prefs) async {
    await prefs.remove(secretKey);
    await prefs.remove(registeredKey);
  }
}

/// App Group key the intents read the upload settings from (a JSON string).
const uploadConfigKey = 'juno.upload';

/// What the Swift uploader needs, JSON-encodable; stored as a JSON string
/// under [uploadConfigKey]. [url] is the Supabase project URL.
Map<String, String> uploadConfig({required String url, required String anonKey, required String secret}) => {
  'url': url.endsWith('/') ? url.substring(0, url.length - 1) : url,
  'anonKey': anonKey,
  'secret': secret,
};

/// Imports pending server entries into [db]. Returns how many rows were added.
///
/// Fetches up to [limit] entries, imports them like the phone's local inbox
/// does, then deletes from the server every entry that is now a transaction
/// (any row with its id, deleted or not) and every entry that can't be
/// parsed. Entries that parse but can't become a transaction (no amount, no
/// account, no rate for their currency) stay on the server and are passed to
/// [onUnfiled], so the app can show them instead of losing them.
Future<int> drainServerInbox({
  required AppDatabase db,
  required ServerInboxRemote remote,
  int limit = 200,
  void Function(List<InboxItem> unfiled)? onUnfiled,
}) async {
  final rows = await remote.fetch(limit);
  if (rows.isEmpty) return 0;

  final items = <InboxItem>[];
  final broken = <String>[];
  for (final row in rows) {
    final id = row['id'];
    if (id is! String) continue; // can't even be deleted by id
    final item = _parse(id, row['item']);
    if (item == null) {
      broken.add(id);
    } else {
      items.add(item);
    }
  }

  // The local inbox's own import. It is annotated @visibleForTesting in
  // intent_inbox.dart; this is a real caller, so that annotation can go.
  // ignore: invalid_use_of_visible_for_testing_member
  final added = items.isEmpty ? 0 : await IntentInbox.importItems(db, items);

  final present = <String>{};
  if (items.isNotEmpty) {
    final t = db.transactions;
    final query = db.selectOnly(t)
      ..addColumns([t.id])
      ..where(t.id.isIn([for (final i in items) i.id.toLowerCase()]));
    present.addAll(await query.map((r) => r.read(t.id)!).get());
  }

  final done = [
    ...broken,
    for (final i in items)
      if (present.contains(i.id.toLowerCase())) i.id,
  ];
  if (done.isNotEmpty) await remote.delete(done);
  final unfiled = [
    for (final i in items)
      if (!present.contains(i.id.toLowerCase())) i,
  ];
  if (unfiled.isNotEmpty) onUnfiled?.call(unfiled);
  return added;
}

/// An inbox item, or null when [raw] doesn't follow the contract (checked
/// here so [InboxItem.fromJson]'s casts can't throw). The row's id wins.
InboxItem? _parse(String id, Object? raw) {
  if (raw is! Map) return null;
  final m = Map<String, dynamic>.from(raw);
  final amount = m['amount'];
  if (amount != null && amount is! num) return null;
  for (final key in const ['currency', 'category', 'scope', 'type', 'note', 'text', 'at']) {
    final v = m[key];
    if (v != null && v is! String) return null;
  }
  return InboxItem.fromJson({...m, 'id': id});
}
