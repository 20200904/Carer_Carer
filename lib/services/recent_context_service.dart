import 'package:logger/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'calendar_service.dart';
import 'supabase_service.dart';

/// Builds the small "recent context" snippet that gets injected into the
/// chat system prompt so Kera can reference yesterday's mood or today's
/// appointments without sounding like a stranger.
///
/// Privacy posture (deliberate):
///  - **Ephemeral.** Nothing is stored. The snippet is rebuilt fresh at the
///    start of every session from data the carer has already given us.
///    Right-to-erasure on `check_in_sessions` automatically purges what
///    Kera "remembers".
///  - **Time-bound.** Only the last 7 days are read. Older events fall
///    out of the window naturally — Kera doesn't bring up something from
///    last month.
///  - **Minimised.** Specific health values (8/10 pain, mood score 4) are
///    converted to bands ("heavy day", "broken sleep") before injection.
///    Medication names and locations are never inlined — only counts and
///    short titles.
///  - **Opt-out.** A SharedPreferences flag (`kera_personal_memory_enabled`)
///    lets the carer turn the whole thing off; the snippet is then null
///    and the system prompt has no recent-context block at all.
///  - **Strict usage rule injected with the data.** The prompt explicitly
///    forbids reciting the snippet back, mentioning that notes exist, or
///    raising topics the carer hasn't brought up first.
///
/// What this service deliberately does NOT do:
///  - No persistent embedding store, no fine-tuning, no carer profile graph.
///  - No verbatim quotes from past transcripts. The transcripts already
///    auto-redact at 90 days under migration `002`; the snippet is even
///    stricter — it never carries free-text from them.
class RecentContextService {
  /// Whether the carer has made a deliberate choice yet. Until this is true,
  /// [build] returns null — no context memory before consent.
  static const _decidedKey = 'kera_personal_memory_decided';

  /// The current preference, only meaningful once [_decidedKey] is true.
  static const _enabledKey = 'kera_personal_memory_enabled';

  /// Lookback window. Anything past this drops out of context naturally.
  static const _lookbackDays = 7;

  final SupabaseService _supabase;
  final CalendarService _calendar;
  final Logger _log = Logger();

  RecentContextService({
    required SupabaseService supabase,
    required CalendarService calendar,
  })  : _supabase = supabase,
        _calendar = calendar;

  /// True once the carer has made an explicit choice (yes or no). Used by
  /// the home screen to know whether to show the first-run consent prompt.
  Future<bool> hasDecided() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(_decidedKey) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Whether the feature is currently active. Returns false when not yet
  /// decided — i.e. context memory is OFF until the carer opts in.
  Future<bool> isEnabled() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!(prefs.getBool(_decidedKey) ?? false)) return false;
      return prefs.getBool(_enabledKey) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Records the carer's first-run choice. Sets both the decided flag and
  /// the enabled flag in one shot so consent state can never be ambiguous.
  Future<void> setDecision(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_decidedKey, true);
    await prefs.setBool(_enabledKey, enabled);
  }

  /// Toggle for the Profile screen. Only call this AFTER [setDecision] —
  /// it does not flip the decided flag, only the active preference.
  Future<void> setEnabled(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_enabledKey, value);
  }

  /// Wipes the consent decision so the first-run prompt will show again.
  /// Useful for testing or if the carer asks to reset.
  Future<void> resetDecision() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_decidedKey);
    await prefs.remove(_enabledKey);
  }

  /// Returns the context snippet, or null if disabled or empty. Safe to
  /// drop straight into the system prompt as a paragraph.
  Future<String?> build() async {
    if (!await isEnabled()) return null;

    try {
      final results = await Future.wait([
        _supabase.fetchMetricsSince(days: _lookbackDays),
        _calendar.hasPermission().then((ok) => ok
            ? _calendar.getUpcomingEvents(days: 1)
            : Future.value(<CalendarEvent>[])),
        _supabase.fetchActiveMedicationCount(),
      ]);

      final metrics = results[0] as List<Map<String, dynamic>>;
      final todayEvents = results[1] as List<CalendarEvent>;
      final medCount = results[2] as int;

      final lines = <String>[];

      final heaviness = _latestHeavinessLine(metrics);
      if (heaviness != null) lines.add('- $heaviness');

      final sleep = _sleepPatternLine(metrics);
      if (sleep != null) lines.add('- $sleep');

      final mood = _moodPatternLine(metrics);
      if (mood != null) lines.add('- $mood');

      final calendarLine = _todayCalendarLine(todayEvents);
      if (calendarLine != null) lines.add('- $calendarLine');

      if (medCount > 0) {
        lines.add('- $medCount active medication${medCount == 1 ? '' : 's'} on file');
      }

      if (lines.isEmpty) return null;

      return [
        'RECENT CONTEXT (last $_lookbackDays days — supplementary)',
        ...lines,
        '',
        'Refer to anything above ONLY if the carer raises a related topic '
            'first. Do NOT recite this list back. Do NOT mention you have '
            'notes or a record. Do NOT volunteer specifics they have not '
            'brought up. If unsure whether to reference something, do not.',
      ].join('\n');
    } catch (e) {
      _log.e('RecentContextService.build error: $e');
      return null;
    }
  }

  // ─── Line builders (band-level only — never raw scores) ──────────────────

  /// "Yesterday felt heavy for them." / null if no recent self-report.
  String? _latestHeavinessLine(List<Map<String, dynamic>> metrics) {
    final entries = metrics
        .map((m) {
          final dt = DateTime.tryParse(m['started_at'] as String? ?? '');
          final h = m['day_heaviness'];
          if (dt == null || h is! num) return null;
          return MapEntry(dt, h.toInt());
        })
        .whereType<MapEntry<DateTime, int>>()
        .toList()
      ..sort((a, b) => b.key.compareTo(a.key));

    if (entries.isEmpty) return null;

    final latest = entries.first;
    final age = DateTime.now().difference(latest.key).inDays;
    final when = age <= 0
        ? 'today'
        : age == 1
            ? 'yesterday'
            : '${age} days ago';

    final band = _heavinessBand(latest.value);
    if (band == null) return null;
    return '$when felt $band for them';
  }

  String? _heavinessBand(int score) {
    if (score >= 8) return 'really heavy';
    if (score >= 6) return 'long and tiring';
    if (score >= 4) return 'mixed';
    if (score >= 1) return 'lighter than usual';
    return null;
  }

  /// "Sleep has been broken on 3 of the last 4 nights." / null if no data.
  String? _sleepPatternLine(List<Map<String, dynamic>> metrics) {
    final scores = metrics
        .map((m) => m['sleep_score'])
        .whereType<num>()
        .map((n) => n.toInt())
        .toList();
    if (scores.isEmpty) return null;

    final brokenCount = scores.where((s) => s <= 4).length;
    if (brokenCount >= 2 && scores.length >= 2) {
      return 'sleep has been broken on $brokenCount of the last ${scores.length} nights';
    }
    final avg = scores.reduce((a, b) => a + b) / scores.length;
    if (avg >= 7) return 'sleep has been settled this week';
    return null;
  }

  /// "They've been a bit low this week." / null. Only flags persistent low mood,
  /// never a single-day dip — that would feel intrusive.
  String? _moodPatternLine(List<Map<String, dynamic>> metrics) {
    final scores = metrics
        .map((m) => m['mood_score'])
        .whereType<num>()
        .map((n) => n.toInt())
        .toList();
    if (scores.length < 3) return null;
    final avg = scores.reduce((a, b) => a + b) / scores.length;
    if (avg <= 4) return "they've been a bit flat this week";
    return null;
  }

  /// "1 thing on the calendar today: memory clinic." Title is truncated and
  /// never includes location or attendee detail. Empty list → null.
  String? _todayCalendarLine(List<CalendarEvent> events) {
    if (events.isEmpty) return null;
    final today = DateTime.now();
    final todays = events.where((e) =>
        e.start.year == today.year &&
        e.start.month == today.month &&
        e.start.day == today.day).toList();
    if (todays.isEmpty) return null;

    final first = _safeTitle(todays.first.title);
    if (todays.length == 1) {
      return '1 thing on the calendar today: $first';
    }
    return '${todays.length} things on the calendar today, starting with $first';
  }

  /// Trim a calendar title to a short, low-detail form. Drops anything after
  /// a comma or a dash — those usually carry location / clinician detail.
  String _safeTitle(String raw) {
    final clean = raw.split(RegExp(r'[,\-—]')).first.trim();
    if (clean.length <= 40) return clean;
    return '${clean.substring(0, 40).trim()}…';
  }
}
