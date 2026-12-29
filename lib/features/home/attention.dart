import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:juno/core/db/database.dart';
import 'package:juno/core/db/ledger.dart';
import 'package:juno/core/fx.dart';
import 'package:juno/core/ios/intent_inbox.dart';
import 'package:juno/core/ios/signing.dart';
import 'package:juno/core/money.dart';
import 'package:juno/core/providers.dart';
import 'package:juno/core/sync/sync_engine.dart';
import 'package:juno/core/ui/ui.dart';
import 'package:juno/features/add/entry_sheet.dart';
import 'package:juno/features/settings/ai_screen.dart' show aiAssistProvider;

/// Back Tap entries waiting to be finished (no amount, no account…).
final unfinishedInboxProvider = StreamProvider<List<InboxItem>>(
  (ref) => IntentInbox.watchUnfinished(ref.watch(databaseProvider)),
);

/// How far back "entries without a category" looks.
const _uncategorisedDays = 60;

/// Entries nobody has filed, from the last couple of months.
final _uncategorisedProvider = StreamProvider.autoDispose<TxTotals>((ref) {
  final today = ref.watch(todayProvider);
  return ref
      .watch(ledgerProvider)
      .watchTotals(TxQuery(uncategorised: true, from: Day.of(Day.shift(today, -_uncategorisedDays))));
});

/// What needs you, on top of Home, and nothing at all when nothing does:
/// a sync that isn't working, Back Tap entries to finish, entries without a
/// category, and an iPhone install about to stop opening.
class AttentionCard extends ConsumerWidget {
  const AttentionCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.jc;
    final sync = ref.watch(syncEngineProvider);
    final unfinished = ref.watch(unfinishedInboxProvider).value ?? const <InboxItem>[];
    final uncategorised = ref.watch(_uncategorisedProvider).value?.count ?? 0;
    final aiProblem = ref.watch(aiAssistProvider).brokenBecause;
    final expiry = ref.watch(appExpiryProvider).value;
    final daysLeft = expiry?.difference(clock.now()).inHours.toDouble();

    final rows = <Widget>[
      if (sync.phase == SyncPhase.error || sync.phase == SyncPhase.signedOut)
        _Row(
          icon: Icons.sync_problem_rounded,
          color: c.expense,
          title: sync.phase == SyncPhase.signedOut ? 'Not signed in: nothing syncs' : 'Sync isn’t working',
          detail: sync.phase == SyncPhase.signedOut ? 'Sign in under Cloud sync.' : sync.message,
          onTap: () => context.go('/settings/sync'),
        ),
      if (aiProblem != null)
        _Row(
          icon: Icons.auto_awesome_outlined,
          color: c.warn,
          title: 'AI filing isn’t working',
          detail: aiProblem,
          onTap: () => context.go('/settings/ai'),
        ),
      if (daysLeft != null && daysLeft < 48)
        _Row(
          icon: Icons.phonelink_lock_outlined,
          color: c.warn,
          title: daysLeft <= 0
              ? 'Juno has expired on this iPhone'
              : 'Juno stops opening on this iPhone ${daysLeft < 24 ? 'today' : 'tomorrow'}',
          detail: 'Plug the phone into the laptop to renew it for another week.',
        ),
      if (unfinished.isNotEmpty)
        _Row(
          icon: Icons.touch_app_outlined,
          color: c.warn,
          title: '${unfinished.length} Back Tap entr${unfinished.length == 1 ? 'y' : 'ies'} to finish',
          detail: 'Saved without an amount or an account.',
          onTap: () => showUnfinishedSheet(context),
        ),
      if (uncategorised > 0)
        _Row(
          icon: Icons.label_off_outlined,
          color: c.inkMuted,
          title: '$uncategorised entr${uncategorised == 1 ? 'y' : 'ies'} without a category',
          detail: 'From the last two months.',
          onTap: () => context.go('/activity?filter=uncategorised'),
        ),
    ];
    if (rows.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: JSpace.gap),
      child: JCard(
        title: 'Needs you',
        accent: JAccent.warn,
        padding: const EdgeInsets.fromLTRB(JSpace.card, JSpace.card, JSpace.card, JSpace.sm),
        child: Column(children: rows),
      ),
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({required this.icon, required this.color, required this.title, this.detail, this.onTap});

  final IconData icon;
  final Color color;
  final String title;
  final String? detail;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.jc;
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(
            children: [
              Icon(icon, size: 20, color: color),
              const SizedBox(width: JSpace.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: JType.bodyStrong.copyWith(color: c.ink)),
                    if (detail != null && detail!.isNotEmpty)
                      Text(detail!, style: JType.body.copyWith(fontSize: 13, color: c.inkMuted)),
                  ],
                ),
              ),
              if (onTap != null) Icon(Icons.chevron_right_rounded, size: 20, color: c.inkFaint),
            ],
          ),
        ),
      ),
    );
  }
}

/// The Back Tap entries that couldn't be logged on their own: finish one in
/// the entry sheet (it keeps its id, so other devices see it done) or let
/// it go.
Future<void> showUnfinishedSheet(BuildContext context) => showJSheet<void>(
  context,
  title: 'Back Tap entries to finish',
  child: const _UnfinishedList(),
);

class _UnfinishedList extends ConsumerWidget {
  const _UnfinishedList();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.jc;
    final items = ref.watch(unfinishedInboxProvider).value ?? const <InboxItem>[];
    if (items.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: JSpace.lg),
        child: Text('All done.', style: JType.body.copyWith(color: c.inkMuted)),
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final i in items)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: JSpace.sm),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        (i.text ?? i.note ?? '').trim().isEmpty ? 'Back Tap entry' : (i.text ?? i.note)!.trim(),
                        style: JType.bodyStrong.copyWith(color: c.ink),
                      ),
                      Text(
                        [
                          if (i.at != null) Day.relative(Day.of(i.at!)),
                          if (i.amount != null) Fx.format((i.amount! * 100).round(), i.currency ?? baseCurrency),
                          if (i.amount == null) 'no amount',
                        ].join(' · '),
                        style: JType.body.copyWith(fontSize: 13, color: c.inkMuted),
                      ),
                    ],
                  ),
                ),
                JButton(
                  label: 'Let go',
                  kind: JButtonKind.secondary,
                  dense: true,
                  onPressed: () => IntentInbox.dismissUnfinished(ref.read(databaseProvider), i.id),
                ),
                const SizedBox(width: JSpace.sm),
                JButton(
                  label: 'Finish',
                  dense: true,
                  onPressed: () async {
                    final nav = Navigator.of(context)..pop();
                    await showEntrySheet(
                      nav.context,
                      prefill: EntryPrefill(
                        id: i.id.toLowerCase(),
                        amountCents: i.amount == null ? null : (i.amount! * 100).round().abs(),
                        scope: switch (i.scope) {
                          'household' => Scope.household,
                          _ => null,
                        },
                        note: (i.note ?? i.text)?.trim(),
                        day: i.at == null ? null : Day.of(i.at!),
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
      ],
    );
  }
}
