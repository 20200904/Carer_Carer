import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../../core/di/providers.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_surfaces.dart';
import '../../../models/check_in_session.dart';
import '../../../services/burden_service.dart';
import '../../../services/weekly_briefing_service.dart';

class HistoryScreen extends ConsumerWidget {
  const HistoryScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final supabase = ref.watch(supabaseServiceProvider);
    final burden = ref.watch(burdenServiceProvider);
    final burdenSeriesAsync = ref.watch(burdenSeriesProvider);
    final briefingAsync = ref.watch(weeklyBriefingProvider);

    return AppPageScaffold(
      title: 'History',
      subtitle: 'Your rolling burden score, the inputs behind it, and recent check-ins.',
      showBackButton: false,
      child: FutureBuilder(
        future: Future.wait([
          supabase.fetchMetricsSince(days: 30),
          supabase.fetchRecentSessions(),
        ]),
        builder: (context, snapshot) {
          if (!snapshot.hasData || burdenSeriesAsync.isLoading) {
            return const Padding(
              padding: EdgeInsets.only(top: 80),
              child: Center(child: CircularProgressIndicator()),
            );
          }

          final metrics = snapshot.data![0] as List<Map<String, dynamic>>;
          final sessions = snapshot.data![1] as List<CheckInSession>;
          final series = burdenSeriesAsync.value ?? const <BurdenDay>[];
          final summary = burden.summarize(series);

          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const AppSectionLabel('Burden'),
              const SizedBox(height: 12),
              _BurdenHeaderCard(summary: summary),
              const SizedBox(height: 14),
              _WeeklyBriefingCard(asyncBriefing: briefingAsync),
              _WeeklyBriefingSpacing(asyncBriefing: briefingAsync),
              _BurdenTrendCard(series: series),
              const SizedBox(height: 28),
              const AppSectionLabel('Inputs'),
              const SizedBox(height: 12),
              GlassPanel(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Sleep, mood and pain (last 7 days)',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                        color: AppColors.label(context),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'These signals feed the burden score above.',
                      style: TextStyle(
                        fontSize: 13,
                        color: AppColors.hint(context),
                      ),
                    ),
                    const SizedBox(height: 16),
                    SizedBox(height: 220, child: _InputsChart(metrics: metrics)),
                    const SizedBox(height: 10),
                    const _ChartLegend(),
                  ],
                ),
              ),
              const SizedBox(height: 28),
              const AppSectionLabel('Recent Sessions'),
              const SizedBox(height: 12),
              if (sessions.isEmpty)
                GlassPanel(
                  child: Text(
                    'No sessions yet. Tap the orb on the home screen to start your first check-in.',
                    style: TextStyle(
                      fontSize: 16,
                      height: 1.45,
                      color: AppColors.hint(context),
                    ),
                  ),
                )
              else
                ...sessions.map(
                  (session) => Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: _SessionCard(
                      session: session,
                      onTap: () => context.push('/history/${session.id}'),
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

// ─── Burden header (insight band + score) ─────────────────────────────────

class _BurdenHeaderCard extends StatelessWidget {
  final BurdenSummary summary;

  const _BurdenHeaderCard({required this.summary});

  @override
  Widget build(BuildContext context) {
    final bandColor = _bandColor(summary.band);
    return GlassPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: bandColor.withValues(alpha: 0.18),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: bandColor.withValues(alpha: 0.45)),
                ),
                child: Text(
                  summary.band.label.toUpperCase(),
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.8,
                    color: bandColor,
                  ),
                ),
              ),
              const Spacer(),
              Text(
                summary.currentWeekAverage.toStringAsFixed(0),
                style: TextStyle(
                  fontSize: 34,
                  fontWeight: FontWeight.w600,
                  height: 1,
                  letterSpacing: -1.0,
                  color: AppColors.label(context),
                ),
              ),
              const SizedBox(width: 4),
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(
                  '/100',
                  style: TextStyle(
                    fontSize: 13,
                    color: AppColors.hint(context),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Text(
            summary.headline,
            style: TextStyle(
              fontSize: 20,
              fontWeight: FontWeight.w600,
              height: 1.2,
              letterSpacing: -0.4,
              color: AppColors.label(context),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            summary.subline,
            style: TextStyle(
              fontSize: 14,
              height: 1.45,
              color: AppColors.hint(context),
            ),
          ),
        ],
      ),
    );
  }
}

Color _bandColor(BurdenBand band) {
  switch (band) {
    case BurdenBand.light:
      return AppColors.success;
    case BurdenBand.moderate:
      return AppColors.warning;
    case BurdenBand.heavy:
      return AppColors.secondary;
    case BurdenBand.severe:
      return AppColors.emergency;
  }
}

// ─── Burden trend chart (7 + 30 day toggle) ───────────────────────────────

class _BurdenTrendCard extends StatefulWidget {
  final List<BurdenDay> series;

  const _BurdenTrendCard({required this.series});

  @override
  State<_BurdenTrendCard> createState() => _BurdenTrendCardState();
}

class _BurdenTrendCardState extends State<_BurdenTrendCard> {
  int _windowDays = 7;

  @override
  Widget build(BuildContext context) {
    final all = widget.series;
    final visible = all.length <= _windowDays
        ? all
        : all.sublist(all.length - _windowDays);

    return GlassPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '$_windowDays-day burden trend',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                    color: AppColors.label(context),
                  ),
                ),
              ),
              _RangeToggle(
                value: _windowDays,
                onChanged: (v) => setState(() => _windowDays = v),
              ),
            ],
          ),
          const SizedBox(height: 16),
          SizedBox(height: 200, child: _BurdenChart(days: visible)),
        ],
      ),
    );
  }
}

class _RangeToggle extends StatelessWidget {
  final int value;
  final ValueChanged<int> onChanged;

  const _RangeToggle({required this.value, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: AppColors.glassSecondaryFill(context).withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: AppColors.glassBorder(context)),
      ),
      padding: const EdgeInsets.all(3),
      child: Row(
        children: [
          _toggle(context, label: '7d', selected: value == 7, onTap: () => onChanged(7)),
          _toggle(context, label: '30d', selected: value == 30, onTap: () => onChanged(30)),
        ],
      ),
    );
  }

  Widget _toggle(BuildContext context,
      {required String label, required bool selected, required VoidCallback onTap}) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        decoration: BoxDecoration(
          color: selected
              ? AppColors.label(context).withValues(alpha: 0.1)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: selected
                ? AppColors.label(context)
                : AppColors.hint(context),
          ),
        ),
      ),
    );
  }
}

class _BurdenChart extends StatelessWidget {
  final List<BurdenDay> days;

  const _BurdenChart({required this.days});

  @override
  Widget build(BuildContext context) {
    if (days.isEmpty) return const SizedBox.shrink();

    final isWide = days.length > 10;
    final labelEvery = isWide ? (days.length / 6).ceil() : 1;

    return BarChart(
      BarChartData(
        maxY: 100,
        alignment: BarChartAlignment.spaceAround,
        barGroups: List.generate(days.length, (i) {
          final d = days[i];
          final color = d.hasData
              ? _bandColor(bandFor(d.score))
              : AppColors.muted(context).withValues(alpha: 0.3);
          return BarChartGroupData(
            x: i,
            barRods: [
              BarChartRodData(
                toY: d.hasData ? d.score : 4,
                color: color,
                width: isWide ? 6 : 14,
                borderRadius: BorderRadius.circular(6),
                backDrawRodData: BackgroundBarChartRodData(
                  show: true,
                  toY: 100,
                  color: AppColors.glassBorder(context).withValues(alpha: 0.25),
                ),
              ),
            ],
          );
        }),
        titlesData: FlTitlesData(
          leftTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              reservedSize: 30,
              interval: 25,
              getTitlesWidget: (value, _) => Text(
                value.toInt().toString(),
                style: TextStyle(
                  color: AppColors.muted(context),
                  fontSize: 11,
                ),
              ),
            ),
          ),
          bottomTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              reservedSize: 24,
              getTitlesWidget: (value, _) {
                final i = value.toInt();
                if (i < 0 || i >= days.length) return const SizedBox.shrink();
                if (i % labelEvery != 0 && i != days.length - 1) {
                  return const SizedBox.shrink();
                }
                final fmt = isWide ? DateFormat('d/M') : DateFormat('E');
                return Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    fmt.format(days[i].date),
                    style: TextStyle(
                      color: AppColors.muted(context),
                      fontSize: 11,
                    ),
                  ),
                );
              },
            ),
          ),
          rightTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
          topTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
        ),
        gridData: FlGridData(
          show: true,
          horizontalInterval: 25,
          getDrawingHorizontalLine: (value) {
            // Highlight the alarm threshold so the carer can see when they crossed it.
            if (value == BurdenService.alarmThreshold) {
              return FlLine(
                color: AppColors.emergency.withValues(alpha: 0.45),
                strokeWidth: 1,
                dashArray: [4, 4],
              );
            }
            return FlLine(
              color: AppColors.glassBorder(context).withValues(alpha: 0.55),
              strokeWidth: 1,
            );
          },
          drawVerticalLine: false,
        ),
        borderData: FlBorderData(show: false),
      ),
    );
  }
}

// ─── Inputs chart (sleep/mood/pain bars, last 7 days) ─────────────────────

class _InputsChart extends StatelessWidget {
  final List<Map<String, dynamic>> metrics;

  const _InputsChart({required this.metrics});

  @override
  Widget build(BuildContext context) {
    final days =
        List.generate(7, (i) => DateTime.now().subtract(Duration(days: 6 - i)));

    double avgForDay(DateTime day, String field) {
      final dayMetrics = metrics.where((m) {
        final dt = DateTime.tryParse(m['started_at'] as String? ?? '');
        if (dt == null) return false;
        return dt.year == day.year &&
            dt.month == day.month &&
            dt.day == day.day;
      }).toList();
      final vals = dayMetrics
          .where((m) => m[field] != null)
          .map((m) => (m[field] as num).toDouble());
      if (vals.isEmpty) return 0;
      return vals.reduce((a, b) => a + b) / vals.length;
    }

    return BarChart(
      BarChartData(
        maxY: 10,
        alignment: BarChartAlignment.spaceAround,
        barGroups: List.generate(7, (i) {
          final day = days[i];
          return BarChartGroupData(
            x: i,
            barsSpace: 4,
            barRods: [
              BarChartRodData(
                toY: avgForDay(day, 'sleep_score'),
                color: AppColors.primaryLight.withValues(alpha: 0.9),
                width: 7,
                borderRadius: BorderRadius.circular(6),
              ),
              BarChartRodData(
                toY: avgForDay(day, 'mood_score'),
                color: AppColors.secondary.withValues(alpha: 0.9),
                width: 7,
                borderRadius: BorderRadius.circular(6),
              ),
              BarChartRodData(
                toY: avgForDay(day, 'pain_score'),
                color: AppColors.emergency.withValues(alpha: 0.85),
                width: 7,
                borderRadius: BorderRadius.circular(6),
              ),
            ],
          );
        }),
        titlesData: FlTitlesData(
          leftTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              reservedSize: 28,
              interval: 5,
              getTitlesWidget: (value, _) => Text(
                value.toInt().toString(),
                style: TextStyle(
                  color: AppColors.muted(context),
                  fontSize: 11,
                ),
              ),
            ),
          ),
          bottomTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              getTitlesWidget: (value, _) {
                final day = days[value.toInt()];
                return Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    DateFormat('E').format(day),
                    style: TextStyle(
                      color: AppColors.muted(context),
                      fontSize: 11,
                    ),
                  ),
                );
              },
            ),
          ),
          rightTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
          topTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
        ),
        gridData: FlGridData(
          show: true,
          horizontalInterval: 5,
          getDrawingHorizontalLine: (_) => FlLine(
            color: AppColors.glassBorder(context).withValues(alpha: 0.55),
            strokeWidth: 1,
          ),
          drawVerticalLine: false,
        ),
        borderData: FlBorderData(show: false),
      ),
    );
  }
}

class _ChartLegend extends StatelessWidget {
  const _ChartLegend();

  @override
  Widget build(BuildContext context) {
    return Wrap(
      alignment: WrapAlignment.center,
      spacing: 18,
      runSpacing: 6,
      children: [
        _LegendDot(
          color: AppColors.primaryLight.withValues(alpha: 0.9),
          label: 'Sleep',
        ),
        _LegendDot(
          color: AppColors.secondary.withValues(alpha: 0.9),
          label: 'Mood',
        ),
        _LegendDot(
          color: AppColors.emergency.withValues(alpha: 0.85),
          label: 'Pain',
        ),
      ],
    );
  }
}

class _LegendDot extends StatelessWidget {
  final Color color;
  final String label;

  const _LegendDot({required this.color, required this.label});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 10,
          height: 10,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 6),
        Text(
          label,
          style: TextStyle(
            color: AppColors.hint(context),
            fontSize: 13,
          ),
        ),
      ],
    );
  }
}

class _SessionCard extends StatelessWidget {
  final CheckInSession session;
  final VoidCallback onTap;

  const _SessionCard({required this.session, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GlassPanel(
      onTap: onTap,
      child: Row(
        children: [
          Container(
            width: 52,
            height: 52,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: AppColors.glassBorder(context)),
              color: AppColors.glassSecondaryFill(context),
            ),
            child: Icon(
              Icons.chat_bubble_outline_rounded,
              color: AppColors.label(context),
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _titleForSession(session),
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                    color: AppColors.label(context),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  DateFormat('EEE d MMM, HH:mm').format(session.startedAt.toLocal()),
                  style: TextStyle(
                    fontSize: 14,
                    color: AppColors.hint(context),
                  ),
                ),
              ],
            ),
          ),
          Icon(
            Icons.arrow_forward_ios_rounded,
            size: 16,
            color: AppColors.muted(context),
          ),
        ],
      ),
    );
  }

  String _titleForSession(CheckInSession session) {
    switch (session.context) {
      case SessionContext.morning: return 'Morning check-in';
      case SessionContext.afternoon: return 'Afternoon check-in';
      case SessionContext.evening: return 'Evening check-in';
      case SessionContext.adhoc: return 'Check-in';
    }
  }
}

// ─── Weekly briefing (calendar-aware look at the week ahead) ───────────────

class _WeeklyBriefingCard extends StatelessWidget {
  final AsyncValue<WeeklyBriefing?> asyncBriefing;

  const _WeeklyBriefingCard({required this.asyncBriefing});

  @override
  Widget build(BuildContext context) {
    final briefing = asyncBriefing.valueOrNull;
    if (briefing == null) return const SizedBox.shrink();

    final labelColor = AppColors.label(context);
    final hintColor = AppColors.hint(context);
    final accent = AppColors.success;

    return GlassPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: accent.withValues(alpha: 0.4)),
                ),
                child: Text(
                  'WEEK AHEAD',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.8,
                    color: accent,
                  ),
                ),
              ),
              const Spacer(),
              if (briefing.bestRestDay != null)
                Text(
                  'Quietest: ${_shortDay(briefing.bestRestDay!)}',
                  style: TextStyle(fontSize: 12, color: hintColor),
                ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            briefing.headline,
            style: TextStyle(
              fontSize: 19,
              fontWeight: FontWeight.w600,
              height: 1.2,
              letterSpacing: -0.3,
              color: labelColor,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            briefing.body,
            style: TextStyle(
              fontSize: 14,
              height: 1.5,
              color: hintColor,
            ),
          ),
          if (briefing.suggestions.isNotEmpty) ...[
            const SizedBox(height: 14),
            ...briefing.suggestions.map(
              (s) => Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 6, right: 10),
                      child: Container(
                        width: 5,
                        height: 5,
                        decoration: BoxDecoration(
                          color: accent,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        s,
                        style: TextStyle(
                          fontSize: 13.5,
                          height: 1.4,
                          color: labelColor,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  String _shortDay(DateTime d) {
    const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    return '${days[d.weekday - 1]} ${d.day}';
  }
}

class _WeeklyBriefingSpacing extends StatelessWidget {
  final AsyncValue<WeeklyBriefing?> asyncBriefing;

  const _WeeklyBriefingSpacing({required this.asyncBriefing});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: asyncBriefing.valueOrNull == null ? 0 : 14,
    );
  }
}
