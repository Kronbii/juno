import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_slidable/flutter_slidable.dart';
import 'package:go_router/go_router.dart';
import 'package:juno/core/category_style.dart';
import 'package:juno/core/db/database.dart';
import 'package:juno/core/db/ledger.dart';
import 'package:juno/core/fx.dart';
import 'package:juno/core/money.dart';
import 'package:juno/core/providers.dart';
import 'package:juno/core/scope_style.dart';
import 'package:juno/core/ui/ui.dart';
import 'package:juno/features/activity/tx_row.dart';
import 'package:juno/features/add/entry_sheet.dart';
import 'package:juno/features/home/attention.dart';
import 'package:juno/features/insights/analytics.dart';
import 'package:juno/features/plan/budget_widgets.dart';
import 'package:juno/features/plan/recurrence.dart';
import 'package:juno/features/settings/sync_badge.dart';
import 'package:juno/features/smart/advisor.dart';

/// The month at a glance: what you spent, what came in and what you saved;
/// personal against household; where it went; what's new. Anything that
/// needs you (entries to file, Back Tap entries to finish, a sync problem)
/// sits on top, and only when there is something.
class HomeScreen extends ConsumerWidget {
  const HomeScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(todayProvider); // redraw when the day changes
    final now = clock.now();
    final month = DateTime(now.year, now.month);
    final wide = MediaQuery.sizeOf(context).width >= JSize.wideBreakpoint;
    final lens = ref.watch(scopeFilterProvider);

    final main = [
      const AttentionCard(),
      JReveal(child: _SummaryCard(month: month)),
      if (lens == null) ...[const SizedBox(height: JSpace.gap), JReveal(index: 1, child: _SplitCard(month: month))],
      const SizedBox(height: JSpace.gap),
      JReveal(index: 1, child: _TopCategoriesCard(month: month)),
    ];
    final side = [
      const _UpcomingCard(),
      _BudgetsCard(month: month),
      const JReveal(index: 2, child: _RecentCard()),
    ];

    return JScreen(
      // Home is always this month: its name is enough (Insights browses).
      title: '*${Day.monthYear(month).split(' ').first}*',
      actions: [
        // Shares the row with the title; long labels shrink, never overflow.
        if (!wide) const Flexible(child: SyncBadge(compact: true)),
        JIconButton(
          icon: Icons.auto_awesome_outlined,
          tooltip: 'Ask Juno',
          onPressed: () => context.push('/assistant'),
        ),
      ],
      header: const ScopeLens(),
      slivers: [
        if (wide)
          SliverToBoxAdapter(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(flex: 3, child: Column(children: main)),
                const SizedBox(width: JSpace.gap),
                Expanded(flex: 2, child: Column(children: side)),
              ],
            ),
          )
        else
          SliverList.list(
            children: [
              ...main,
              const SizedBox(height: JSpace.gap),
              ...side,
            ],
          ),
      ],
    );
  }
}

/// All / Personal / Household: the lens Home, Activity and Insights read.
/// It narrows spending; income belongs to no one scope.
class ScopeLens extends ConsumerWidget {
  const ScopeLens({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scope = ref.watch(scopeFilterProvider);
    final options = <Scope?>[null, ...userScopes];
    return JChipBar(
      labels: ['All', for (final s in userScopes) s.label],
      accents: [JAccent.brand, for (final s in userScopes) s.accent],
      selectedIndex: options.indexOf(scope),
      onSelected: (i) => ref.read(scopeFilterProvider.notifier).set(options[i]),
    );
  }
}

/// Spent (under the lens), income and saved. Saved is always the whole
/// picture, income less all spending, because a salary pays for both
/// scopes: under a lens it says so.
class _SummaryCard extends ConsumerWidget {
  const _SummaryCard({required this.month});

  final DateTime month;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.jc;
    final lens = ref.watch(scopeFilterProvider);
    final all = PeriodSummary.of(ref.watch(monthTxAllScopesProvider(month)).value ?? const <Transaction>[]);
    final spent = lens == null ? all.expense : all.byScope[lens]!;
    final pace = MonthPace(month: month, expense: spent, projection: ref.watch(monthPlanProvider).forecastSpend);
    final saved = all.net;
    final rate = all.savingsRate;

    return JCard(
      accent: lens?.accent ?? JAccent.brand,
      padding: const EdgeInsets.all(JSpace.tile),
      title: lens == null ? 'Spent' : '${lens.label} spending',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: CountUpMoney(spent, style: JType.heroMetric.copyWith(fontSize: 46, color: c.ink)),
          ),
          const SizedBox(height: JSpace.sm),
          Text(
            spent == 0
                ? 'Nothing logged yet this month.'
                : [
                    '${Money.whole(pace.avgDaily)} a day',
                    if (pace.projected case final p?) 'on pace for ${Money.whole(p)}',
                  ].join(' · '),
            style: JType.body.copyWith(color: c.inkMuted),
          ),
          const SizedBox(height: JSpace.lg),
          Divider(color: c.hairline),
          const SizedBox(height: JSpace.md),
          Row(
            children: [
              Expanded(
                child: lens == null
                    ? JMicroStat(value: Money.whole(all.income), label: 'Income', valueColor: c.ink)
                    : JMicroStat(
                        value: all.expense == 0 ? '—' : '${(spent / all.expense * 100).round()}%',
                        label: 'Of all spending',
                      ),
              ),
              Expanded(
                child: JMicroStat(
                  value: saved < 0 ? '−${Money.whole(-saved)}' : Money.whole(saved),
                  label: saved < 0 ? 'Overspent' : (lens == null ? 'Saved' : 'Saved · all'),
                  valueColor: saved < 0 ? c.expense : c.income,
                ),
              ),
              Expanded(
                child: JMicroStat(
                  value: rate == null || saved < 0 ? '—' : '${(rate * 100).round()}%',
                  label: 'Of income saved',
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Personal against household this month. Tapping a side looks at it alone.
class _SplitCard extends ConsumerWidget {
  const _SplitCard({required this.month});

  final DateTime month;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.jc;
    final s = PeriodSummary.of(ref.watch(monthTxAllScopesProvider(month)).value ?? const <Transaction>[]);
    final total = userScopes.fold(0, (a, scope) => a + s.byScope[scope]!);

    Widget side(Scope scope, CrossAxisAlignment align) {
      final cents = s.byScope[scope]!;
      return Expanded(
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () => ref.read(scopeFilterProvider.notifier).set(scope),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              crossAxisAlignment: align,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(scope.icon, size: 16, color: scope.color(c)),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        scope.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: JType.bodyStrong.copyWith(color: c.ink),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(Money.whole(cents), style: JType.panelMetric.copyWith(color: c.ink)),
                ),
                Text(
                  total == 0 ? '—' : '${(cents / total * 100).round()}%',
                  style: JType.body.copyWith(fontSize: 13, color: c.inkMuted),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return JCard(
      title: 'Personal and household',
      child: Column(
        children: [
          Row(
            children: [side(Scope.personal, CrossAxisAlignment.start), side(Scope.household, CrossAxisAlignment.end)],
          ),
          const SizedBox(height: JSpace.md),
          _SplitBar(parts: [for (final scope in userScopes) (s.byScope[scope]!, scope.color(c))]),
        ],
      ),
    );
  }
}

class _SplitBar extends StatelessWidget {
  const _SplitBar({required this.parts});

  final List<(int cents, Color color)> parts;

  @override
  Widget build(BuildContext context) {
    final c = context.jc;
    final total = parts.fold(0, (a, p) => a + p.$1);
    final filled = [
      for (final p in parts)
        if (p.$1 > 0) p,
    ];
    return SizedBox(
      height: 8,
      child: total == 0
          ? Container(
              decoration: BoxDecoration(color: c.hairline, borderRadius: BorderRadius.circular(4)),
            )
          : Row(
              children: [
                for (var i = 0; i < filled.length; i++) ...[
                  // 2px surface gap between fills (dataviz spacer rule).
                  if (i > 0) const SizedBox(width: 2),
                  Expanded(
                    flex: (filled[i].$1 / total * 1000).round().clamp(1, 1000),
                    child: Container(
                      decoration: BoxDecoration(color: filled[i].$2, borderRadius: BorderRadius.circular(4)),
                    ),
                  ),
                ],
              ],
            ),
    );
  }
}

/// The month's biggest categories under the lens; each opens its detail.
class _TopCategoriesCard extends ConsumerWidget {
  const _TopCategoriesCard({required this.month});

  final DateTime month;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.jc;
    final s = PeriodSummary.of(ref.watch(monthTxProvider(month)).value ?? const <Transaction>[]);
    final cats = ref.watch(categoryMapProvider);
    final labels = ref.watch(categoryLabelsProvider);
    final lens = ref.watch(scopeFilterProvider);
    final ranked = s.rankedCategories.where((e) => e.value > 0).take(4).toList();
    final top = ranked.isEmpty ? 0 : ranked.first.value;
    Color colorOf(String? id) => id == null ? otherColor(c) : seriesColor(c, cats[id]?.colorIndex ?? 0);
    return JCard(
      title: 'Where it went',
      onTap: () => context.go('/insights'),
      child: ranked.isEmpty
          ? Padding(
              padding: const EdgeInsets.symmetric(vertical: JSpace.sm),
              child: Text('Nothing spent yet this month.', style: JType.body.copyWith(color: c.inkMuted)),
            )
          : Column(
              children: [
                for (final e in ranked)
                  InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: e.key == null ? null : () => context.push('/insights/category/${e.key}'),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Row(
                        children: [
                          Icon(
                            e.key == null ? Icons.help_outline_rounded : categoryIcon(cats[e.key]?.icon),
                            size: 18,
                            color: colorOf(e.key),
                          ),
                          const SizedBox(width: JSpace.md),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  e.key == null
                                      ? 'No category'
                                      // Under a lens every name is that scope's.
                                      : lens == null
                                      ? labels[e.key] ?? cats[e.key]?.name ?? '?'
                                      : cats[e.key]?.name ?? '?',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: JType.bodyStrong.copyWith(color: c.ink),
                                ),
                                const SizedBox(height: 4),
                                FractionallySizedBox(
                                  widthFactor: top == 0 ? 0 : (e.value / top).clamp(0.02, 1.0),
                                  alignment: Alignment.centerLeft,
                                  child: Container(
                                    height: 3,
                                    decoration: BoxDecoration(
                                      color: colorOf(e.key),
                                      borderRadius: BorderRadius.circular(2),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: JSpace.md),
                          Text(Money.whole(e.value), style: JType.rowMetric.copyWith(color: c.ink)),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
    );
  }
}

/// Budgets, only once you have some.
class _BudgetsCard extends ConsumerWidget {
  const _BudgetsCard({required this.month});

  final DateTime month;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final budgets = ref.watch(budgetsProvider).value ?? const <Budget>[];
    if (budgets.isEmpty) return const SizedBox.shrink();
    final txs = ref.watch(monthTxAllScopesProvider(month)).value ?? const <Transaction>[];
    final statuses = budgetStatuses(budgets, txs);
    return Padding(
      padding: const EdgeInsets.only(bottom: JSpace.gap),
      child: JCard(
        title: 'Budgets',
        onTap: () => context.go('/plan'),
        child: Column(
          children: [
            for (final s in statuses.take(3)) ...[
              BudgetLine(status: s),
              if (s != statuses.take(3).last) const SizedBox(height: JSpace.lg),
            ],
          ],
        ),
      ),
    );
  }
}

/// Bills due in the next week, only when there are some.
class _UpcomingCard extends ConsumerWidget {
  const _UpcomingCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.jc;
    final rules = ref.watch(postingRulesProvider);
    final cats = ref.watch(categoryMapProvider);
    final accounts = ref.watch(accountMapProvider);
    final today = Day.of(ref.watch(todayProvider));
    final horizon = Day.of(Day.shift(ref.watch(todayProvider), 7));
    final lens = ref.watch(scopeFilterProvider);
    final soon = rules
        .where(
          (r) =>
              r.isLive &&
              (lens == null || r.type != TxType.expense || r.scope == lens) &&
              r.nextDue.compareTo(today) >= 0 &&
              r.nextDue.compareTo(horizon) <= 0,
        )
        .toList();
    if (soon.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: JSpace.gap),
      child: JCard(
        title: 'Due this week',
        onTap: () => context.go('/plan'),
        child: Column(
          children: [
            for (final r in soon.take(4))
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(
                  children: [
                    SizedBox(
                      width: 80,
                      child: Text(
                        Day.relative(r.nextDue),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: JType.body.copyWith(fontSize: 13, color: c.inkMuted),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        r.note.isNotEmpty ? r.note : cats[r.categoryId]?.name ?? 'Recurring',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: JType.bodyStrong.copyWith(color: c.ink),
                      ),
                    ),
                    const SizedBox(width: JSpace.sm),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 140),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerRight,
                        child: Text(
                          '${r.type == TxType.income ? '+' : '−'}'
                          '${Fx.format(r.amountCents, accounts[r.accountId]?.currency ?? baseCurrency)}',
                          style: JType.rowMetric.copyWith(
                            fontSize: 13,
                            color: r.type == TxType.income ? c.income : c.inkMuted,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _RecentCard extends ConsumerWidget {
  const _RecentCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scope = ref.watch(scopeFilterProvider);
    final txs = ref.watch(txQueryProvider(TxQuery(scope: scope, limit: 5))).value;
    return JCard(
      title: 'Recent',
      onTap: () => context.go('/activity'),
      padding: const EdgeInsets.fromLTRB(JSpace.card, JSpace.card, JSpace.card, JSpace.sm),
      child: txs == null
          ? const SizedBox(height: 80)
          : txs.isEmpty
          ? Padding(
              padding: const EdgeInsets.only(bottom: JSpace.sm),
              child: JEmpty(
                icon: Icons.receipt_long_outlined,
                title: 'No entries yet',
                message: 'Log your first expense: amount, personal or household, category.',
                action: JButton(
                  label: 'New entry',
                  icon: Icons.add_rounded,
                  dense: true,
                  onPressed: () => showEntrySheet(context),
                ),
              ),
            )
          : SlidableAutoCloseBehavior(
              child: Column(children: [for (final t in txs) TxRow(tx: t, showDate: true)]),
            ),
    );
  }
}
