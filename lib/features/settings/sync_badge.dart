import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:juno/core/providers.dart';
import 'package:juno/core/sync/sync_engine.dart';
import 'package:juno/core/ui/ui.dart';

/// "Synced 5 min ago", "3 waiting", "Sync failed"… and the colour that goes
/// with it. Text carries the state; colour only reinforces it.
(String, Color) syncLabel(JColors c, SyncStatus s, {required int waiting, DateTime? now}) => switch (s.phase) {
  SyncPhase.disabled => ('Local only', c.inkFaint),
  SyncPhase.signedOut => ('Sign in to sync', c.warn),
  SyncPhase.syncing => ('Syncing…', c.warn),
  SyncPhase.error => ('Sync failed', c.expense),
  SyncPhase.idle when waiting > 0 => ('$waiting waiting to sync', c.warn),
  SyncPhase.idle when s.lastSynced == null => ('Not synced yet', c.warn),
  SyncPhase.idle => ('Synced ${timeAgo(s.lastSynced!, now ?? clock.now())}', c.income),
};

/// "just now", "5 min ago", "3 h ago", "yesterday", "4 days ago".
String timeAgo(DateTime then, DateTime now) {
  final d = now.difference(then);
  if (d.inMinutes < 1) return 'just now';
  if (d.inMinutes < 60) return '${d.inMinutes} min ago';
  if (d.inHours < 24) return '${d.inHours} h ago';
  if (d.inDays < 2) return 'yesterday';
  return '${d.inDays} days ago';
}

/// Where sync stands, on every screen that shows it: the desktop rail and
/// the phone's Home. Tapping opens Cloud sync.
class SyncBadge extends ConsumerWidget {
  const SyncBadge({this.compact = false, this.tappable = true, super.key});

  final bool compact;
  final bool tappable;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.jc;
    ref.watch(todayProvider); // "5 min ago" stays roughly current
    final (label, color) = syncLabel(
      c,
      ref.watch(syncEngineProvider),
      waiting: ref.watch(waitingEntriesProvider).value ?? 0,
    );
    final row = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        JDot(color, size: 7),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: JType.body.copyWith(fontSize: 12.5, color: c.inkMuted),
          ),
        ),
      ],
    );
    if (!tappable) return row;
    return Semantics(
      button: true,
      label: 'Sync: $label',
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => context.go('/settings/sync'),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: compact ? 6 : 4),
            child: Align(widthFactor: 1, child: row),
          ),
        ),
      ),
    );
  }
}
