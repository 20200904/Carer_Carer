import 'package:logger/logger.dart';

import 'calendar_service.dart';
import 'supabase_service.dart';

/// One day's burden score and the inputs that produced it.
///
/// `score` is on a 0–100 scale where higher means heavier load on the carer.
/// Anything missing for a day (e.g. no check-in) is recorded as `hasData = false`
/// so the UI can grey out the bar instead of showing a misleading zero.
class BurdenDay {
  final DateTime date;
  final double score;
  final bool hasData;

  // Per-input contribution (already on the 0–100 scale, ready to stack).
  final double sleepContribution;
  final double painContribution;
  final double moodContribution;
  final double appointmentContribution;
  final double medicationContribution;

  /// Carer's self-reported "how heavy did today actually feel?" (1–10).
  /// When set, it overrides the planned-load signal — see BurdenService.
  final int? selfReportedHeaviness;

  const BurdenDay({
    required this.date,
    required this.score,
    required this.hasData,
    this.sleepContribution = 0,
    this.painContribution = 0,
    this.moodContribution = 0,
    this.appointmentContribution = 0,
    this.medicationContribution = 0,
    this.selfReportedHeaviness,
  });
}

/// Bucket labels for the headline insight on the History tab.
enum BurdenBand { light, moderate, heavy, severe }

extension BurdenBandLabel on BurdenBand {
  String get label {
    switch (this) {
      case BurdenBand.light:
        return 'Light';
      case BurdenBand.moderate:
        return 'Moderate';
      case BurdenBand.heavy:
        return 'Heavy';
      case BurdenBand.severe:
        return 'Severe';
    }
  }
}

BurdenBand bandFor(double score) {
  if (score >= 75) return BurdenBand.severe;
  if (score >= 60) return BurdenBand.heavy;
  if (score >= 35) return BurdenBand.moderate;
  return BurdenBand.light;
}

/// Headline summary shown above the burden chart.
class BurdenSummary {
  final double currentWeekAverage;
  final double previousWeekAverage;
  final BurdenBand band;
  final String headline;
  final String subline;

  const BurdenSummary({
    required this.currentWeekAverage,
    required this.previousWeekAverage,
    required this.band,
    required this.headline,
    required this.subline,
  });
}

/// Computes the rolling burden index from data already collected in
/// `check_in_sessions`, `medications`, `appointments`, and (optionally) the
/// device calendar.
///
/// All scoring weights live in this one file so the model is easy to tune.
class BurdenService {
  // Score weights (sum = 100). Health signals dominate; appointment density
  // and medication load are smaller modifiers.
  static const double _sleepWeight = 25;
  static const double _painWeight = 25;
  static const double _moodWeight = 25;
  static const double _appointmentWeight = 15;
  static const double _medicationWeight = 10;

  // Saturation points: at or above these the input contributes its full weight.
  static const int _appointmentSaturationPerDay = 3;
  static const int _medicationSaturation = 5;

  // When the carer self-reports how heavy a day actually felt, we trust them
  // more than the calendar-derived signal. The day's final score is a weighted
  // blend of the computed score and the self-report — at 0.6, the carer's
  // rating dominates but doesn't fully erase the underlying inputs.
  static const double _selfReportWeight = 0.6;

  // Threshold the burden alarm fires at (current-or-upcoming).
  static const double alarmThreshold = 60;

  final SupabaseService _supabase;
  final CalendarService _calendar;
  final Logger _log = Logger();

  BurdenService(this._supabase, this._calendar);

  /// Returns a per-day burden series for the last [days] days, oldest first.
  Future<List<BurdenDay>> fetchSeries({int days = 30}) async {
    final today = _atMidnight(DateTime.now());
    final from = today.subtract(Duration(days: days - 1));

    try {
      final results = await Future.wait([
        _supabase.fetchMetricsSince(days: days),
        _supabase.fetchActiveMedicationCount(),
        _supabase.fetchAppointmentDates(
          from: from,
          to: today,
        ),
      ]);

      final metrics = results[0] as List<Map<String, dynamic>>;
      final medCount = results[1] as int;
      final apptDates = results[2] as List<DateTime>;

      return _buildSeries(
        from: from,
        days: days,
        metrics: metrics,
        medicationCount: medCount,
        appointmentDates: apptDates,
      );
    } catch (e) {
      _log.e('fetchSeries error: $e');
      return List.generate(
        days,
        (i) => BurdenDay(
          date: from.add(Duration(days: i)),
          score: 0,
          hasData: false,
        ),
      );
    }
  }

  /// Forward-looking burden score over the next [days] days. Combines stored
  /// appointments, the device calendar (if permission granted), and current
  /// medication load. Sleep/pain/mood are not predictable, so they're held at
  /// the most recent observed values.
  Future<double> upcomingLoad({int days = 7}) async {
    final today = _atMidnight(DateTime.now());
    final to = today.add(Duration(days: days));

    try {
      final results = await Future.wait([
        _supabase.fetchAppointmentDates(from: today, to: to),
        _calendar.getUpcomingEvents(days: days),
        _supabase.fetchActiveMedicationCount(),
        _supabase.fetchMetricsSince(days: 7),
      ]);

      final apptDates = results[0] as List<DateTime>;
      final calendarEvents = results[1] as List<CalendarEvent>;
      final medCount = results[2] as int;
      final recentMetrics = results[3] as List<Map<String, dynamic>>;

      final upcomingDates = <DateTime>[
        ...apptDates,
        ...calendarEvents.map((e) => e.start),
      ];

      // Use the average appointment density per day across the window — the
      // intuition is "next week looks heavy" not "Tuesday is heavy."
      final perDayCounts = <DateTime, int>{};
      for (final d in upcomingDates) {
        final key = _atMidnight(d);
        if (key.isBefore(today) || key.isAfter(to)) continue;
        perDayCounts[key] = (perDayCounts[key] ?? 0) + 1;
      }
      final avgPerDay = perDayCounts.isEmpty
          ? 0.0
          : perDayCounts.values.reduce((a, b) => a + b) / days;

      final apptContribution = _scaledContribution(
        avgPerDay,
        _appointmentSaturationPerDay.toDouble(),
        _appointmentWeight,
      );
      final medContribution = _scaledContribution(
        medCount.toDouble(),
        _medicationSaturation.toDouble(),
        _medicationWeight,
      );

      // Carry the most recent week's averages forward as a baseline for the
      // health inputs we can't predict.
      final recent = _averageMetrics(recentMetrics);
      final sleepContribution = recent.sleep == null
          ? 0.0
          : (1 - (recent.sleep! / 10)).clamp(0.0, 1.0) * _sleepWeight;
      final painContribution = recent.pain == null
          ? 0.0
          : (recent.pain! / 10).clamp(0.0, 1.0) * _painWeight;
      final moodContribution = recent.mood == null
          ? 0.0
          : (1 - (recent.mood! / 10)).clamp(0.0, 1.0) * _moodWeight;

      return (sleepContribution +
              painContribution +
              moodContribution +
              apptContribution +
              medContribution)
          .clamp(0.0, 100.0);
    } catch (e) {
      _log.e('upcomingLoad error: $e');
      return 0;
    }
  }

  /// Convenience: rolls the last 7 days of [series] into the headline shown
  /// at the top of History.
  BurdenSummary summarize(List<BurdenDay> series) {
    final last7 = series.length <= 7 ? series : series.sublist(series.length - 7);
    final prev7 = series.length <= 14
        ? <BurdenDay>[]
        : series.sublist(series.length - 14, series.length - 7);

    final current = _averageOfDays(last7);
    final previous = _averageOfDays(prev7);
    final band = bandFor(current);

    final delta = current - previous;
    String headline;
    String subline;
    if (last7.where((d) => d.hasData).isEmpty) {
      headline = 'No check-ins yet this week.';
      subline = 'Tap the orb on Home to start one — Kera needs a few days of '
          'data to spot patterns.';
    } else if (band == BurdenBand.heavy || band == BurdenBand.severe) {
      headline = "You're trending heavy this week.";
      subline = delta > 5
          ? 'Burden is up ${delta.toStringAsFixed(0)} points vs last week. '
              'Consider blocking a rest hour or rescheduling something non-urgent.'
          : 'Sustained high load. Look for one thing this week you can hand off '
              'or postpone.';
    } else if (band == BurdenBand.moderate) {
      headline = 'Manageable, but watch this week.';
      subline = delta > 5
          ? 'Up ${delta.toStringAsFixed(0)} points vs last week — keep an eye on '
              'sleep and appointment density.'
          : 'Steady moderate load. Protect any rest you have planned.';
    } else {
      headline = 'You\'re running light this week.';
      subline = previous > current && previous > 0
          ? 'Down ${(previous - current).toStringAsFixed(0)} points from last week. '
              'Good time to catch up on rest.'
          : 'Things look balanced — a good window for anything you\'ve been putting off.';
    }

    return BurdenSummary(
      currentWeekAverage: current,
      previousWeekAverage: previous,
      band: band,
      headline: headline,
      subline: subline,
    );
  }

  // ── internals ─────────────────────────────────────────────────────────────

  List<BurdenDay> _buildSeries({
    required DateTime from,
    required int days,
    required List<Map<String, dynamic>> metrics,
    required int medicationCount,
    required List<DateTime> appointmentDates,
  }) {
    final medContribution = _scaledContribution(
      medicationCount.toDouble(),
      _medicationSaturation.toDouble(),
      _medicationWeight,
    );

    final apptCountByDay = <DateTime, int>{};
    for (final d in appointmentDates) {
      final key = _atMidnight(d);
      apptCountByDay[key] = (apptCountByDay[key] ?? 0) + 1;
    }

    return List.generate(days, (i) {
      final day = from.add(Duration(days: i));
      final dayMetrics = metrics.where((m) {
        final dt = DateTime.tryParse(m['started_at'] as String? ?? '');
        if (dt == null) return false;
        return dt.year == day.year &&
            dt.month == day.month &&
            dt.day == day.day;
      }).toList();

      final avg = _averageMetrics(dayMetrics);
      final hasHealthData = avg.sleep != null || avg.pain != null || avg.mood != null;

      final sleepContribution = avg.sleep == null
          ? 0.0
          : (1 - (avg.sleep! / 10)).clamp(0.0, 1.0) * _sleepWeight;
      final painContribution = avg.pain == null
          ? 0.0
          : (avg.pain! / 10).clamp(0.0, 1.0) * _painWeight;
      final moodContribution = avg.mood == null
          ? 0.0
          : (1 - (avg.mood! / 10)).clamp(0.0, 1.0) * _moodWeight;

      final apptCount = (apptCountByDay[day] ?? 0).toDouble();
      final apptContribution = _scaledContribution(
        apptCount,
        _appointmentSaturationPerDay.toDouble(),
        _appointmentWeight,
      );

      final computed = (sleepContribution +
              painContribution +
              moodContribution +
              apptContribution +
              medContribution)
          .clamp(0.0, 100.0);

      // If the carer left an evening self-rating, blend it in. Take the
      // highest heaviness reported that day in case there were multiple
      // evening sessions.
      final selfReports = dayMetrics
          .map((m) => m['day_heaviness'])
          .whereType<num>()
          .map((n) => n.toInt())
          .toList();
      final selfReport = selfReports.isEmpty
          ? null
          : selfReports.reduce((a, b) => a > b ? a : b);

      final score = selfReport == null
          ? computed
          : (computed * (1 - _selfReportWeight) +
                  (selfReport * 10) * _selfReportWeight)
              .clamp(0.0, 100.0);

      return BurdenDay(
        date: day,
        score: score,
        hasData: hasHealthData || apptCount > 0 || selfReport != null,
        sleepContribution: sleepContribution,
        painContribution: painContribution,
        moodContribution: moodContribution,
        appointmentContribution: apptContribution,
        medicationContribution: medContribution,
        selfReportedHeaviness: selfReport,
      );
    });
  }

  _AverageMetrics _averageMetrics(List<Map<String, dynamic>> rows) {
    double? avg(String field) {
      final vals = rows
          .map((r) => r[field])
          .whereType<num>()
          .map((n) => n.toDouble())
          .toList();
      if (vals.isEmpty) return null;
      return vals.reduce((a, b) => a + b) / vals.length;
    }

    return _AverageMetrics(
      sleep: avg('sleep_score'),
      pain: avg('pain_score'),
      mood: avg('mood_score'),
    );
  }

  double _averageOfDays(List<BurdenDay> days) {
    final withData = days.where((d) => d.hasData).toList();
    if (withData.isEmpty) return 0;
    return withData.map((d) => d.score).reduce((a, b) => a + b) / withData.length;
  }

  double _scaledContribution(double value, double saturation, double weight) {
    if (saturation <= 0) return 0;
    return (value / saturation).clamp(0.0, 1.0) * weight;
  }

  DateTime _atMidnight(DateTime d) => DateTime(d.year, d.month, d.day);
}

class _AverageMetrics {
  final double? sleep;
  final double? pain;
  final double? mood;

  const _AverageMetrics({this.sleep, this.pain, this.mood});
}
