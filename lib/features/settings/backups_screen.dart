import 'dart:io';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:juno/core/db/backups.dart';
import 'package:juno/core/providers.dart';
import 'package:juno/core/sync/sync_engine.dart';
import 'package:juno/core/toast.dart';
import 'package:juno/core/ui/ui.dart';

enum _Way { replace, bringBack }

class BackupsScreen extends ConsumerStatefulWidget {
  const BackupsScreen({super.key});

  @override
  ConsumerState<BackupsScreen> createState() => _BackupsScreenState();
}

class _BackupsScreenState extends ConsumerState<BackupsScreen> {
  List<BackupFile>? _list;
  bool _busy = false;

  Backups get _backups => Backups(ref.read(databaseProvider));

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    try {
      final l = await _backups.list();
      if (mounted) setState(() => _list = l);
    } on Object {
      if (mounted) setState(() => _list = const []);
    }
  }

  Future<void> _run(Future<void> Function() job) async {
    setState(() => _busy = true);
    try {
      await job();
    } on FormatException catch (e) {
      showToast(e.message);
    } on Object catch (e) {
      showToast('Backup action failed: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
      await _refresh();
    }
  }

  static String _when(DateTime d) {
    final t = TimeOfDay.fromDateTime(d);
    return '${d.day}/${d.month}/${d.year} · ${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  }

  static String _size(int bytes) =>
      bytes < 1024 * 1024 ? '${(bytes / 1024).round()} KB' : '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';

  /// `before-restore` → "Before restore".
  static String _labelText(String label) {
    final s = label.replaceAll('-', ' ');
    return s.isEmpty ? s : s[0].toUpperCase() + s.substring(1);
  }

  /// Offers both ways back for [file], then runs the one picked. [title]
  /// names it in the sheet; [asOf] ends "how it was …" in the warning.
  Future<void> _choose(File file, {required String title, required String asOf}) async {
    final way = await showJSheet<_Way>(context, title: 'Restore *$title*', child: const _RestoreChoice());
    if (!mounted) return;
    switch (way) {
      case _Way.replace:
        await _replace(file, asOf);
      case _Way.bringBack:
        await _bringBack(file);
      case null:
        break;
    }
  }

  Future<void> _replace(File file, String asOf) async {
    final c = context.jc;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Replace with this backup?'),
        content: Text(
          'Your data goes back to how it was $asOf, on every device that syncs:\n\n'
          '• entries added since are removed\n'
          '• edits since are undone\n\n'
          'A backup of how things are now is saved first, so you can come back to it.',
          style: JType.body.copyWith(color: c.inkMuted),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('Replace', style: TextStyle(color: c.expense)),
          ),
        ],
      ),
    );
    if (!(ok ?? false) || !mounted) return;
    await _run(() async {
      final sync = ref.read(syncEngineProvider.notifier);
      // Hear about the other devices' latest changes first, so they're
      // undone too; then send the result everywhere.
      await sync.syncNow();
      final n = await _backups.replaceWith(file);
      await sync.syncNow();
      showToast(n == 0 ? 'Already the same as that backup' : 'Replaced: $n change${n == 1 ? '' : 's'}');
    });
  }

  Future<void> _bringBack(File file) => _run(() async {
    final n = await _backups.restore(file);
    await ref.read(syncEngineProvider.notifier).syncNow();
    showToast(
      n == 0 ? 'Nothing missing: this device has all of that backup' : 'Brought back $n item${n == 1 ? '' : 's'}',
    );
  });

  Future<void> _fromFile() async {
    final File tmp;
    try {
      final files = await FilePicker.pickFiles(dialogTitle: 'Choose a Juno backup');
      if (files.isEmpty) return;
      tmp = File('${Directory.systemTemp.path}/juno-import-${clock.now().microsecondsSinceEpoch}.sqlite');
      await tmp.writeAsBytes(await files.first.readAsBytes());
    } on Object catch (e) {
      showToast('Couldn’t read that file: $e');
      return;
    }
    try {
      await _choose(tmp, title: 'from a file', asOf: 'in that file');
    } finally {
      if (tmp.existsSync()) await tmp.delete();
    }
  }

  Widget _row(BackupFile b) {
    final label = b.label;
    return JSettingRow(
      icon: label == null ? Icons.inventory_2_outlined : Icons.bookmark_outline_rounded,
      title: _when(b.at),
      subtitle: label == null ? _size(b.bytes) : '${_labelText(label)} · ${_size(b.bytes)}',
      trailing: JButton(
        label: 'Restore…',
        kind: JButtonKind.ghost,
        dense: true,
        onPressed: _busy ? null : () => _choose(b.file, title: _when(b.at), asOf: 'on ${_when(b.at)}'),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.jc;
    final list = _list;
    final saved = [...?list?.where((b) => b.label != null)];
    final daily = [...?list?.where((b) => b.label == null)];
    return JScreen(
      eyebrow: 'Settings · Backups',
      title: 'Copies on *this device*',
      subtitle:
          'One a day, kept daily for two weeks, weekly for two months and monthly for a year. '
          'They live only here: export one to keep it elsewhere.',
      actions: [
        JIconButton(icon: Icons.arrow_back_rounded, tooltip: 'Back', onPressed: () => Navigator.of(context).maybePop()),
      ],
      slivers: [
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: JSpace.sm,
                runSpacing: JSpace.sm,
                children: [
                  JButton(
                    label: _busy ? 'Working…' : 'Back up now',
                    icon: Icons.backup_outlined,
                    onPressed: _busy
                        ? null
                        : () => _run(() async {
                            await _backups.snapshot();
                            showToast('Backup saved');
                          }),
                  ),
                  if (list != null && list.isNotEmpty)
                    JButton(
                      label: 'Export latest',
                      icon: Icons.ios_share_rounded,
                      kind: JButtonKind.secondary,
                      onPressed: _busy
                          ? null
                          : () => _run(() async {
                              final f = list.first.file;
                              await FilePicker.saveFile(
                                fileName: f.uri.pathSegments.last,
                                bytes: Uint8List.fromList(await f.readAsBytes()),
                              );
                            }),
                    ),
                  JButton(
                    label: 'Restore from file…',
                    icon: Icons.settings_backup_restore_rounded,
                    kind: JButtonKind.ghost,
                    onPressed: _busy ? null : _fromFile,
                  ),
                ],
              ),
              if (list == null)
                const SizedBox(height: 60)
              else if (list.isEmpty) ...[
                const JSectionLabel('Daily'),
                Text('No copies yet. The first is saved today.', style: JType.body.copyWith(color: c.inkMuted)),
              ] else ...[
                if (saved.isNotEmpty) ...[
                  const JSectionLabel('Saved before a change'),
                  JGroup(children: [for (final b in saved) _row(b)]),
                ],
                if (daily.isNotEmpty) ...[
                  const JSectionLabel('Daily'),
                  JGroup(children: [for (final b in daily) _row(b)]),
                ],
              ],
            ],
          ),
        ),
      ],
    );
  }
}

/// The two ways back, the one that undoes mistakes first.
class _RestoreChoice extends StatelessWidget {
  const _RestoreChoice();

  @override
  Widget build(BuildContext context) {
    final c = context.jc;
    final note = JType.body.copyWith(fontSize: 13, color: c.inkMuted);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        JButton(
          label: 'Replace with this backup',
          icon: Icons.history_rounded,
          expand: true,
          onPressed: () => Navigator.pop(context, _Way.replace),
        ),
        const SizedBox(height: JSpace.sm),
        Text(
          'Everything goes back to how it was, on every device. Entries added since are removed, edits since are undone.',
          style: note,
        ),
        const SizedBox(height: JSpace.xl),
        JButton(
          label: 'Bring back missing entries',
          icon: Icons.playlist_add_rounded,
          kind: JButtonKind.secondary,
          expand: true,
          onPressed: () => Navigator.pop(context, _Way.bringBack),
        ),
        const SizedBox(height: JSpace.sm),
        Text(
          'Only adds what this device has lost entirely, say after a reset. Deletions and edits since stay.',
          style: note,
        ),
      ],
    );
  }
}
