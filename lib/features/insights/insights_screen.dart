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
import 'package:juno/core/ui/ui.dart';
import 'package:juno/features/activity/tx_row.dart';
import 'package:juno/features/home/home_screen.dart';
import 'package:juno/features/insights/analytics.dart';
import 'package:juno/features/insights/charts.dart';
import 'package:juno/features/insights/health_card.dart';
import 'package:juno/features/insights/suggestions_card.dart';
import 'package:juno/features/smart/advisor.dart';

/// Insights' suggestions — unusual spending, likely subscriptions, budget
/// ideas — computed once per change in the data, not on every redraw, and
/// from the last six months (all they look at), not all history.
final insightIdeasProvider =
    Provider<
      ({List<SpendingAlert> alerts, List<SubscriptionSuggestion> subscriptions, List<BudgetSuggestion> budgets})
    >((
      ref,
    ) {
      final today = ref.watch(todayProvider);
      final lens = ref.watch(scopeFilterProvider);
      final history =
          ref
              .watch(
                txQueryProvider(
                  TxQuery(
                    from: Day.firstOfMonth(DateTime(today.year, today.month - 6)),
                    to: Day.of(today),
                    scope: lens,
                  ),
                ),
              )
              .value ??
          const <Transaction>[];
      return (
        alerts: detectAnomalies(history: history, categoryNames: ref.watch(categoryLabelsProvider)),
        subscriptions: detectSubscriptions(history, ref.watch(recurringProvider).value ?? const <RecurringRule>[]),
        budgets: suggestBudgets(history: history, budgets: ref.watch(budgetsProvider).value ?? const []),
      );
    });

/// The net-worth line ending at [month], computed once per data change.
final netWorthProvider = Provider.family<List<(DateTime, int)>, DateTime>(
  (ref, month) => netWorthSeries(
    accounts: ref.watch(allAccountsProvider).value ?? const <Account>[],
    txs: ref.watch(allTxProvider).value ?? const <Transaction>[],
    perUsd: ref.watch(ratesProvider),
    last: month,
  ),
);

class InsightsScreen extends ConsumerWidget {
  const InsightsScreen({super.key});

  /// Donut and list show this many categories; the rest fold into "Other"
  /// (never a ninth generated hue).
  static const _topN = 6;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.jc;
    final month = ref.watch(selectedMonthProvider);
    final prev = DateTime(month.year, month.month - 1);
    final txs = ref.watch(monthTxProvider(month)).value ?? const <Transaction>[];
    final prevTxs = ref.watch(monthTxProvider(prev)).value ?? const <Transaction>[];
    final trail = ref.watch(trailingTxProvider((month, 6))).value ?? const <Transaction>[];
    final cats = ref.watch(categoryMapProvider);
    final labels = ref.watch(categoryLabelsProvider);
    final lens = ref.watch(scopeFilterProvider);
    final wide = MediaQuery.sizeOf(context).width >= JSize.wideBreakpoint;

    final s = PeriodSummary.of(txs);
    final firstEntry = ref.watch(firstEntryDayProvider).value;
    final current = DateTime(clock.now().year, clock.now().month);
    final pace = MonthPace(
      month: month,
      expense: s.expense,
      projection: month == current ? ref.watch(monthPlanProvider).forecastSpend : null,
    );
    // Mid-month, compare like with like: the first N days of this month
    // against the first N days of last month, not against all of it.
    final toDate = pace.isCurrent ? Day.of(DateTime(prev.year, prev.month, pace.daysElapsed)) : null;
    final ps = PeriodSummary.of(toDate == null ? prevTxs : prevTxs.where((t) => t.occurredOn.compareTo(toDate) <= 0));
    // A day or two of data makes every comparison shout; wait for a few.
    // Nor against a month you'd barely started logging in.
    final comparable = (!pace.isCurrent || pace.daysElapsed >= 3) && monthCovered(prev, firstEntry);
    final insights = compareInsights(
      current: s,
      previous: comparable ? ps : PeriodSummary.of(const []),
      names: labels,
      prevLabel: pace.isCurrent ? 'this point in ${Day.month(prev)}' : Day.month(prev),
      // Under a scope lens every entry is that scope; a share would be 100%.
      scopeShare: lens == null,
    );
    final series = monthlySeries(trail, month, 6);

    final ranked = s.rankedCategories;
    final slices = <Slice>[
      for (final e in ranked.take(_topN))
        Slice(
          id: e.key,
          label: labels[e.key] ?? 'No category',
          value: e.value,
          color: cats[e.key] == null ? otherColor(c) : seriesColor(c, cats[e.key]!.colorIndex),
        ),
      if (ranked.length > _topN)
        // Not "Other": both lists have a category of that name.
        Slice(
          label: 'Smaller categories',
          value: ranked.skip(_topN).fold(0, (a, e) => a + e.value),
          color: otherColor(c),
        ),
    ];

    // Saved is income less all spending, whatever the lens: a salary pays
    // for both scopes.
    final whole = PeriodSummary.of(ref.watch(monthTxAllScopesProvider(month)).value ?? const <Transaction>[]);
    final kpis = Row(
      children: [
        Expanded(
          child: JMicroStat(value: Money.whole(s.expense), label: lens == null ? 'Spent' : '${lens.label} spent'),
        ),
        Expanded(
          child: JMicroStat(value: Money.whole(whole.income), label: 'Income', valueColor: c.income),
        ),
        Expanded(
          child: JMicroStat(
            value: whole.net < 0 ? '−${Money.whole(-whole.net)}' : Money.whole(whole.net),
            label: whole.net < 0 ? 'Overspent' : (lens == null ? 'Saved' : 'Saved · all'),
            valueColor: whole.net < 0 ? c.expense : c.income,
          ),
        ),
        if (pace.isCurrent)
          Expanded(
            child: JMicroStat(value: pace.projected == null ? '—' : Money.whole(pace.projected!), label: 'Projected'),
          ),
      ],
    );

    final breakdown = JCard(
      title: 'Where it went',
      child: s.expense == 0
          ? Text('No spending recorded for ${Day.month(month)}.', style: JType.body.copyWith(color: c.inkMuted))
          : LayoutBuilder(
              builder: (context, box) {
                final side = box.maxWidth > 520;
                final donut = Donut(slices: slices, centerLabel: 'Spent');
                final list = RankedBars(
                  slices: slices,
                  onTap: (sl) {
                    if (sl.id != null) context.push('/insights/category/${sl.id}');
                  },
                );
                return side
                    ? Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          donut,
                          const SizedBox(width: JSpace.xl),
                          Expanded(child: list),
                        ],
                      )
                    : Column(
                        children: [
                          Center(child: donut),
                          const SizedBox(height: JSpace.lg),
                          list,
                        ],
                      );
              },
            ),
    );

    final ideas = ref.watch(insightIdeasProvider);
    final isCurrentMonth = pace.isCurrent;
    if (isCurrentMonth) {
      for (final a in ideas.alerts) {
        insights.insert(0, Insight(a.text, InsightTone.bad, categoryId: a.categoryId));
      }
    }
    final subsFound = isCurrentMonth ? ideas.subscriptions : const <SubscriptionSuggestion>[];
    final budgetIdeas = isCurrentMonth ? ideas.budgets : const <BudgetSuggestion>[];
    final suggestions = (subsFound.isEmpty && budgetIdeas.isEmpty)
        ? null
        : SuggestionsCard(subscriptions: subsFound.take(2).toList(), budgets: budgetIdeas.take(2).toList());

    final feed = JCard(
      title: 'What changed',
      child: insights.isEmpty
          ? Text(
              'Log a few weeks of entries and patterns will show up here.',
              style: JType.body.copyWith(color: c.inkMuted),
            )
          : Column(
              children: [
                for (final i in insights)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // Tone is carried by the icon shape, not colour alone.
                        Icon(
                          switch (i.tone) {
                            InsightTone.good => Icons.south_east_rounded,
                            InsightTone.bad => Icons.north_east_rounded,
                            InsightTone.neutral => Icons.circle_outlined,
                          },
                          size: i.tone == InsightTone.neutral ? 10 : 15,
                          color: switch (i.tone) {
                            InsightTone.good => c.income,
                            InsightTone.bad => c.expense,
                            InsightTone.neutral => c.inkFaint,
                          },
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(i.text, style: JType.body.copyWith(fontSize: 14, color: c.ink)),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
    );

    final byDay = <String, int>{};
    for (final t in txs.where((t) => t.type == TxType.expense)) {
      byDay[t.occurredOn] = (byDay[t.occurredOn] ?? 0) + t.usd;
    }
    final calendar = JCard(
      title: 'Day by day',
      child: SpendCalendar(
        month: month,
        byDay: byDay,
        onDay: (day) => showDaySheet(context, day),
      ),
    );

    final trend = JCard(
      title: 'Six months · in vs out',
      child: IncomeExpenseBars(points: series),
    );
    final scopeTrend = JCard(
      title: 'Six months · personal vs household',
      child: ScopeStackBars(points: series),
    );

    final merchants = topMerchants(txs);

    final lists = JCard(
      title: 'Top places',
      child: merchants.isEmpty
          ? Text(
              'Add notes or import with descriptions to see where you spend most.',
              style: JType.body.copyWith(color: c.inkMuted),
            )
          : Column(
              children: [
                for (final m in merchants)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            m.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: JType.bodyStrong.copyWith(color: c.ink, fontSize: 14),
                          ),
                        ),
                        Text('${m.count}×  ', style: JType.chipLabel.copyWith(color: c.inkFaint)),
                        Text(Money.whole(m.total), style: JType.rowMetric.copyWith(color: c.ink)),
                      ],
                    ),
                  ),
              ],
            ),
    );

    final worth = ref.watch(netWorthProvider(month));
    final worthNow = worth.isEmpty ? 0 : worth.last.$2;
    final worthDelta = worth.length < 2 ? 0 : worthNow - worth[worth.length - 2].$2;
    final netWorth = JCard(
      title: 'Net worth · 12 months',
      trailing: Text(
        worth.isEmpty
            ? '—'
            : '${Money.whole(worthNow)}  ${worthDelta >= 0 ? '+' : '\u2212'}${Money.whole(worthDelta.abs())} vs last month',
        style: JType.chipLabel.copyWith(color: worthDelta >= 0 ? c.income : c.expense),
      ),
      child: NetWorthLine(points: worth),
    );

    // An entry with two tags counts toward both, so tag totals can exceed
    // the month's spend.
    final byTag = <String, int>{};
    for (final t in txs.where((t) => t.type == TxType.expense)) {
      for (final tag in t.tagList.where((x) => !EntryTags.isPerson(x) && !EntryTags.isInternal(x))) {
        byTag[tag] = (byTag[tag] ?? 0) + t.usd;
      }
    }
    final tagSlices = (byTag.entries.toList()..sort((a, b) => b.value.compareTo(a.value)))
        .take(8)
        .map((e) => Slice(label: '#${e.key}', value: e.value, color: c.inkMuted))
        .toList();
    final tagsCard = JCard(
      title: 'By tag',
      child: tagSlices.isEmpty
          ? Text(
              'Tag entries (trip, gift, work…) to see spending that cuts across categories.',
              style: JType.body.copyWith(color: c.inkMuted),
            )
          : RankedBars(slices: tagSlices),
    );

    final forWhom = spendByPerson(txs);
    final peopleCard = forWhom.people.isEmpty
        ? null
        : JCard(
            title: 'For whom',
            accent: JAccent.household,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                RankedBars(
                  slices: [
                    for (final (tag, cents) in forWhom.people)
                      Slice(label: EntryTags.personName(tag), value: cents, color: c.household),
                    if (forWhom.unassigned > 0)
                      Slice(label: 'Whole household', value: forWhom.unassigned, color: c.inkFaint),
                  ],
                ),
                const SizedBox(height: JSpace.sm),
                Text(
                  'From entries marked “For” someone. An entry for two people is split between them.',
                  style: JType.body.copyWith(fontSize: 12, color: c.inkFaint),
                ),
              ],
            ),
          );

    Widget gap() => const SizedBox(height: JSpace.gap);

    // Cards that only earn their place with something to show.
    final optional = [
      ?suggestions,
      ?peopleCard,
      if (tagSlices.isNotEmpty) tagsCard,
      if (merchants.isNotEmpty) lists,
    ];
    final header = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _MonthPicker(month: month),
        const SizedBox(height: JSpace.md),
        kpis,
        const SizedBox(height: JSpace.md),
        Align(
          alignment: Alignment.centerLeft,
          child: JButton(
            label: 'Month in review',
            icon: Icons.auto_stories_outlined,
            kind: JButtonKind.secondary,
            dense: true,
            onPressed: () => context.push('/insights/review'),
          ),
        ),
        const SizedBox(height: JSpace.lg),
      ],
    );

    return JScreen(
      title: 'Insights',
      header: const ScopeLens(),
      slivers: [
        SliverToBoxAdapter(child: header),
        SliverToBoxAdapter(
          child: wide
              // Two independent columns: each stacks its own cards, so a tall
              // card never leaves a hole beside a short one.
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      flex: 3,
                      child: Column(
                        children: [
                          breakdown,
                          if (lens == null) ...[gap(), scopeTrend],
                          gap(),
                          trend,
                          gap(),
                          calendar,
                        ],
                      ),
                    ),
                    const SizedBox(width: JSpace.gap),
                    Expanded(
                      flex: 2,
                      child: Column(
                        children: [
                          feed,
                          gap(),
                          const MoneyHealthCard(),
                          gap(),
                          netWorth,
                          for (final o in optional) ...[gap(), o],
                        ],
                      ),
                    ),
                  ],
                )
              : Column(
                  children: [
                    breakdown,
                    gap(),
                    feed,
                    if (lens == null) ...[gap(), scopeTrend],
                    gap(),
                    trend,
                    gap(),
                    const MoneyHealthCard(),
                    gap(),
                    calendar,
                    gap(),
                    netWorth,
                    for (final o in optional) ...[gap(), o],
                  ],
                ),
        ),
      ],
    );
  }
}

class _MonthPicker extends ConsumerWidget {
  const _MonthPicker({required this.month});

  final DateTime month;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.jc;
    ref.watch(todayProvider); // redraw when the day changes
    final now = clock.now();
    final isCurrent = month.year == now.year && month.month == now.month;
    final n = ref.read(selectedMonthProvider.notifier);
    return Row(
      children: [
        JIconButton(
          icon: Icons.chevron_left_rounded,
          tooltip: 'Previous month',
          size: 38,
          onPressed: () => n.shift(-1),
        ),
        Expanded(
          child: Center(
            child: Text(Day.monthYear(month), style: JType.panelTitle.copyWith(color: c.ink)),
          ),
        ),
        JIconButton(
          icon: Icons.chevron_right_rounded,
          tooltip: 'Next month',
          size: 38,
          onPressed: isCurrent ? null : () => n.shift(1),
          color: isCurrent ? c.hairlineStrong : null,
        ),
      ],
    );
  }
}

/// A day's entries in a sheet (from the calendar).
Future<void> showDaySheet(BuildContext context, String day) => showJSheet<void>(
  context,
  title: '*${Day.relative(day)}*',
  child: Consumer(
    builder: (context, ref, _) {
      final txs = ref.watch(txQueryProvider(TxQuery(from: day, to: day, scope: ref.watch(scopeFilterProvider)))).value;
      if (txs == null) return const SizedBox(height: 80);
      if (txs.isEmpty) {
        return Text('Nothing logged.', style: JType.body.copyWith(color: context.jc.inkMuted));
      }
      return SlidableAutoCloseBehavior(
        child: Column(children: [for (final t in txs) TxRow(tx: t)]),
      );
    },
  ),
);
