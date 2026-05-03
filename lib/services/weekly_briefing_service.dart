import 'dart:convert';

import 'package:logger/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ai_service.dart';
import 'burden_service.dart';
import 'calendar_service.dart';
import 'supabase_service.dart';

/// Headline + warm prose card the History tab shows above the burden chart.
///
/// Structurally separated from the prose so the UI can lay them out
/// independently — bold headline, calmer body, optional suggestions list.
class WeeklyBriefing {
  final String headline;
  final String body;
  final List<String> suggestions;
  final DateTime? bestRestDay;
  final DateTime generatedAt;

  const WeeklyBriefing({
    required this.headline,
    required this.body,
    required this.suggestions,
    required this.generatedAt,
    this.bestRestDay,
  });

  Map<String, dynamic> toJson() => {
        'headline': headline,
        'body': body,
        'suggestions': suggestions,
        'bestRestDay': bestRestDay?.toIso8601String(),
        'generatedAt': generatedAt.toIso8601String(),
      };

  factory WeeklyBriefing.fromJson(Map<String, dynamic> json) {
    return WeeklyBriefing(
      headline: json['headline'] as String? ?? '',
      body: json['body'] as String? ?? '',
      suggestions: (json['suggestions'] as List<dynamic>?)
              ?.whereType<String>()
              .toList() ??
          const [],
      bestRestDay: json['bestRestDay'] is String
          ? DateTime.tryParse(json['bestRestDay'] as String)
          : null,
      generatedAt: DateTime.tryParse(
              (json['generatedAt'] as String?) ?? '') ??
          DateTime.now(),
    );
  }
}

/// Generates a once-per-week, calendar-aware briefing. Caches by ISO week so
/// the History tab doesn't burn an LLM call on every open.
///
/// The briefing reads:
///   - last 7 days burden + delta vs the prior week
///   - next 7 days events (Supabase appointments + device calendar)
///   - the quietest day in that window (potential rest)
///
/// The model's job is to turn those facts into warm, conversational
/// British English. The service's job is to fetch and cache.
class WeeklyBriefingService {
  static const _cacheKey = 'weekly_briefing_v1';

  final BurdenService _burden;
  final CalendarService _calendar;
  final SupabaseService _supabase;
  final AiService _ai;
  final Logger _log = Logger();

  WeeklyBriefingService({
    required BurdenService burden,
    required CalendarService calendar,
    required SupabaseService supabase,
    required AiService ai,
  })  : _burden = burden,
        _calendar = calendar,
        _supabase = supabase,
        _ai = ai;

  /// Returns the current ISO-week briefing, generating it on first ask of
  /// the week. Pass [force] to regenerate immediately (useful for testing
  /// or when the carer pulls-to-refresh).
  Future<WeeklyBriefing?> getBriefing({
    String? carerName,
    bool force = false,
  }) async {
    if (!force) {
      final cached = await _readCache();
      if (cached != null && _isSameIsoWeek(cached.generatedAt, DateTime.now())) {
        return cached;
      }
    }
    final fresh = await _generate(carerName: carerName);
    if (fresh != null) await _writeCache(fresh);
    return fresh;
  }

  // ─── Generation ───────────────────────────────────────────────────────────

  Future<WeeklyBriefing?> _generate({String? carerName}) async {
    try {
      final today = _atMidnight(DateTime.now());
      final endOfNextWeek = today.add(const Duration(days: 7));

      final results = await Future.wait([
        _burden.fetchSeries(days: 14),
        _supabase.fetchAppointmentDates(from: today, to: endOfNextWeek),
        _calendar.getUpcomingEvents(days: 7),
      ]);

      final series = results[0] as List<BurdenDay>;
      final apptDates = results[1] as List<DateTime>;
      final events = results[2] as List<CalendarEvent>;

      final summary = _burden.summarize(series);

      final perDay = _eventsPerDay(today, apptDates, events);
      final bestRest = _quietestDay(perDay);

      final facts = _composeFacts(
        carerName: carerName,
        summary: summary,
        perDay: perDay,
        events: events,
        bestRest: bestRest,
      );

      final prose = await _ai.completeRaw(_briefingPrompt(facts), maxTokens: 600);
      final parsed = _parsePromptOutput(prose);
      if (parsed == null) return null;

      return WeeklyBriefing(
        headline: parsed['headline'] as String,
        body: parsed['body'] as String,
        suggestions: (parsed['suggestions'] as List<dynamic>?)
                ?.whereType<String>()
                .toList() ??
            const [],
        bestRestDay: bestRest,
        generatedAt: DateTime.now(),
      );
    } catch (e) {
      _log.e('WeeklyBriefingService._generate error: $e');
      return null;
    }
  }

  /// The only place the briefing prompt lives. Edit here to retune voice.
  String _briefingPrompt(String facts) => '''
You are Kera, a warm British companion for an unpaid elderly carer. Once a
week, you write them a short briefing for the week ahead. It appears at
the top of their History tab — they will read it, not hear it.

Tone: like a thoughtful friend, not a coach. Plain British English. No
medical advice. No to-do lists. No exclamation marks. Use the carer's
first name once if it is provided.

Goal:
1. Acknowledge how this week has been (one short sentence).
2. Tell them honestly what next week looks like — busy, quiet, or mixed.
3. Point at the quietest day as a possible rest window.
4. Suggest ONE small thing for themselves — a walk, a bath, a coffee with
   someone who isn't the person they care for, half an hour of nothing.
   Concrete and gentle, never preachy.

Output: ONLY valid JSON, no prose around it, in this exact shape:

{
  "headline": "<5-9 words, sentence case, no full stop>",
  "body": "<60-110 words of warm prose. 2-3 short sentences.>",
  "suggestions": ["<one short suggestion>", "<optional second>"]
}

FACTS:
$facts
''';

  // ─── Fact composition ────────────────────────────────────────────────────

  String _composeFacts({
    String? carerName,
    required BurdenSummary summary,
    required Map<DateTime, int> perDay,
    required List<CalendarEvent> events,
    DateTime? bestRest,
  }) {
    final buf = StringBuffer();
    if (carerName != null && carerName.trim().isNotEmpty) {
      buf.writeln('Carer first name: ${carerName.trim()}');
    }

    final delta = summary.currentWeekAverage - summary.previousWeekAverage;
    buf.writeln('This week burden: ${summary.currentWeekAverage.toStringAsFixed(0)}/100 (${summary.band.label.toLowerCase()})');
    buf.writeln('Last week burden: ${summary.previousWeekAverage.toStringAsFixed(0)}/100');
    buf.writeln('Change vs last week: ${delta >= 0 ? '+' : ''}${delta.toStringAsFixed(0)}');
    buf.writeln('');
    buf.writeln('Next 7 days schedule (today onwards):');
    final sortedDays = perDay.keys.toList()..sort();
    for (final day in sortedDays) {
      final count = perDay[day] ?? 0;
      buf.writeln('  ${_dayLabel(day)}: $count event${count == 1 ? '' : 's'}');
    }

    if (events.isNotEmpty) {
      buf.writeln('');
      buf.writeln('Specific upcoming events:');
      for (final e in events.take(8)) {
        final timeStr = e.start.hour != 0 || e.start.minute != 0
            ? ' at ${e.start.hour.toString().padLeft(2, '0')}:${e.start.minute.toString().padLeft(2, '0')}'
            : '';
        buf.writeln('  - ${_dayLabel(e.start)}$timeStr: ${e.title}');
      }
    }

    if (bestRest != null) {
      buf.writeln('');
      buf.writeln('Quietest day in the window: ${_dayLabel(bestRest)} '
          '(${perDay[bestRest] ?? 0} events)');
    } else {
      buf.writeln('');
      buf.writeln('Quietest day: every day has something on it.');
    }

    return buf.toString();
  }

  Map<DateTime, int> _eventsPerDay(
    DateTime from,
    List<DateTime> apptDates,
    List<CalendarEvent> events,
  ) {
    final counts = <DateTime, int>{};
    for (var i = 0; i < 7; i++) {
      counts[from.add(Duration(days: i))] = 0;
    }
    for (final d in apptDates) {
      final key = _atMidnight(d);
      if (counts.containsKey(key)) counts[key] = counts[key]! + 1;
    }
    for (final e in events) {
      final key = _atMidnight(e.start);
      if (counts.containsKey(key)) counts[key] = counts[key]! + 1;
    }
    return counts;
  }

  /// Picks the day with the fewest events. Ties: prefer mid-week (Tue/Wed/Thu)
  /// over weekends, since carers often have less external help on weekends.
  DateTime? _quietestDay(Map<DateTime, int> perDay) {
    if (perDay.isEmpty) return null;
    final minCount = perDay.values.reduce((a, b) => a < b ? a : b);
    if (minCount > 1) return null; // nothing genuinely quiet to suggest
    final candidates = perDay.entries
        .where((e) => e.value == minCount)
        .map((e) => e.key)
        .toList();
    candidates.sort((a, b) {
      int rank(int weekday) {
        const order = {
          DateTime.tuesday: 0,
          DateTime.wednesday: 1,
          DateTime.thursday: 2,
          DateTime.monday: 3,
          DateTime.friday: 4,
          DateTime.saturday: 5,
          DateTime.sunday: 6,
        };
        return order[weekday] ?? 9;
      }

      return rank(a.weekday).compareTo(rank(b.weekday));
    });
    return candidates.first;
  }

  // ─── Parsing & cache ─────────────────────────────────────────────────────

  Map<String, dynamic>? _parsePromptOutput(String raw) {
    try {
      final cleaned = raw.replaceAll(RegExp(r'```json?\s*|\s*```'), '').trim();
      final obj = jsonDecode(cleaned);
      if (obj is! Map<String, dynamic>) return null;
      if (obj['headline'] is! String || obj['body'] is! String) return null;
      return obj;
    } catch (e) {
      _log.e('briefing parse error: $e — raw was: $raw');
      return null;
    }
  }

  Future<WeeklyBriefing?> _readCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_cacheKey);
      if (raw == null) return null;
      return WeeklyBriefing.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (e) {
      _log.e('briefing cache read error: $e');
      return null;
    }
  }

  Future<void> _writeCache(WeeklyBriefing briefing) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_cacheKey, jsonEncode(briefing.toJson()));
    } catch (e) {
      _log.e('briefing cache write error: $e');
    }
  }

  // ─── Date helpers ────────────────────────────────────────────────────────

  bool _isSameIsoWeek(DateTime a, DateTime b) {
    final iso = _isoWeek(a);
    final other = _isoWeek(b);
    return iso.$1 == other.$1 && iso.$2 == other.$2;
  }

  /// Returns (isoYear, isoWeek). ISO weeks run Monday–Sunday; the year may
  /// differ from the calendar year at the very start/end of January.
  (int, int) _isoWeek(DateTime date) {
    final thursday = date.add(Duration(days: 4 - (date.weekday)));
    final firstThursday = DateTime(thursday.year, 1, 4);
    final firstWeekStart = firstThursday
        .subtract(Duration(days: firstThursday.weekday - 1));
    final week = ((thursday.difference(firstWeekStart).inDays) ~/ 7) + 1;
    return (thursday.year, week);
  }

  DateTime _atMidnight(DateTime d) => DateTime(d.year, d.month, d.day);

  String _dayLabel(DateTime d) {
    const days = [
      'Monday', 'Tuesday', 'Wednesday', 'Thursday',
      'Friday', 'Saturday', 'Sunday',
    ];
    const months = [
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
    ];
    return '${days[d.weekday - 1]} ${d.day} ${months[d.month - 1]}';
  }
}
