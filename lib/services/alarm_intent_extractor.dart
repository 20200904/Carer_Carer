import 'dart:convert';

import 'package:logger/logger.dart';

import '../models/conversation_message.dart';
import '../models/reminder.dart';
import 'ai_service.dart';

/// A candidate reminder the carer seems to have asked Kera to set, awaiting
/// explicit on-screen confirmation before [ReminderService.schedule] is
/// called. The carer never has a reminder set silently.
class AlarmIntent {
  final ReminderKind kind;
  final String label;
  final int hour;
  final int minute;
  final DateTime? date;
  final ReminderRecurrence recurrence;
  final IntentConfidence confidence;
  final String? rawSnippet;

  const AlarmIntent({
    required this.kind,
    required this.label,
    required this.hour,
    required this.minute,
    this.date,
    required this.recurrence,
    required this.confidence,
    this.rawSnippet,
  });

  /// Mirror of [Reminder.summary] used by the confirmation card so the carer
  /// sees exactly what would be created before they tap Confirm.
  String summary() {
    final timeStr =
        '${hour.toString().padLeft(2, '0')}:${minute.toString().padLeft(2, '0')}';
    final cadence = switch (recurrence) {
      ReminderRecurrence.once => date != null ? _humanDate(date!) : 'once',
      ReminderRecurrence.daily => 'every day',
      ReminderRecurrence.weekdays => 'weekdays',
      ReminderRecurrence.weekends => 'weekends',
      ReminderRecurrence.weekly => 'weekly',
    };
    return '$label · $timeStr · $cadence';
  }

  static String _humanDate(DateTime d) {
    const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    const months = [
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
    ];
    return '${days[d.weekday - 1]} ${d.day} ${months[d.month - 1]}';
  }
}

enum IntentConfidence { low, medium, high }

/// Single-pass LLM extractor. It looks at the most recent few turns and
/// answers a single question: did the carer just ask for a reminder, and if
/// so, what are the precise fields?
///
/// Why a separate extractor instead of folding this into the chat reply:
///  - Keeps the chat prompt focused on warmth and short sentences.
///  - Lets us swap models (cheaper/faster) for intent specifically.
///  - The output is a strict JSON contract the UI can parse without
///    surfacing parser errors mid-conversation.
///
/// Why we are conservative:
///  - The cost of a missed intent is "the carer asks again." The cost of a
///    false positive is "Kera silently sets an alarm at the wrong time" — and
///    even with confirmation, surfacing wrong cards feels untrustworthy.
///  - Confidence "high" is required for the UI to surface the card. Lower
///    confidence is logged for tuning but ignored.
class AlarmIntentExtractor {
  final AiService _ai;
  final Logger _log = Logger();

  AlarmIntentExtractor(this._ai);

  /// Returns null if no intent. Returns the structured intent at high
  /// confidence only — medium/low are dropped here so the UI never has to
  /// re-judge whether to act.
  Future<AlarmIntent?> extract(List<ConversationMessage> messages) async {
    if (messages.isEmpty) return null;

    // The last user turn plus its preceding Kera reply is enough context —
    // intents past that horizon are usually stale.
    final tail = messages.length > 4
        ? messages.sublist(messages.length - 4)
        : messages;
    final transcript = tail
        .map((m) => '${m.role.name}: ${m.content}')
        .join('\n');

    final today = DateTime.now();
    final todayIso = today.toIso8601String().substring(0, 10);
    final dow = const [
      'Monday',
      'Tuesday',
      'Wednesday',
      'Thursday',
      'Friday',
      'Saturday',
      'Sunday',
    ][today.weekday - 1];

    final prompt = '''
Decide if the CARER has just asked for a reminder, alarm, or wake-up to be set.
Output ONE JSON object only. No prose, no markdown.

Today is $dow $todayIso (UK).

Schemas:
- If they ARE asking:
  {
    "intent": "set_reminder",
    "kind": "medication" | "appointment" | "task" | "self_care" | "other",
    "label": "<= 60 chars, the carer's own words, lightly tidied; do not invent details",
    "hour": 0-23,
    "minute": 0-59,
    "date": "YYYY-MM-DD" or null,
    "recurrence": "once" | "daily" | "weekdays" | "weekends" | "weekly",
    "confidence": "low" | "medium" | "high"
  }
- If they are NOT asking, or you can't confidently pin a time:
  {"intent": "none"}

Rules:
- Trigger only when the carer used a reminder/alarm verb (remind, set an alarm,
  wake me, ping me, alert me, set a reminder) AND a specific time.
- Do NOT infer reminders from a hypothetical mention ("I should probably set
  one"), a question to Kera ("could you remind me sometime?"), or general
  tiredness. They must be asking now, with a time.
- Confidence "high" requires both the time AND the label to be unambiguous,
  AND the carer to have asked clearly. Anything else: "medium" or "low".
- Default recurrence to "once" unless words like "every", "daily", "each
  morning/evening", "every weekday" are present. Map "every weekday" →
  "weekdays", "every weekend" → "weekends", "every Monday/Tue.../" → "weekly".
- For "tomorrow" / "tonight" / "later" — resolve relative to today's date
  ($todayIso). For "tonight" without a clearer time, default hour to 21:00
  ONLY if confidence stays at "low".
- Time MUST be in 24-hour. Convert "8pm" → 20:00, "half eight in the evening"
  → 20:30, "morning" with no number → drop to confidence "low".
- "label" must be the carer's own words, summarised if needed. Do NOT add
  medication brand names they didn't say. Do NOT add medical or treatment
  detail. If they said "the white pills" leave it as that — do not guess.

Recent transcript:
$transcript
''';

    try {
      final raw = await _ai.completeRaw(prompt, maxTokens: 250);
      final cleaned = raw.replaceAll(RegExp(r'```json?\s*|\s*```'), '').trim();
      final json = jsonDecode(cleaned);
      if (json is! Map<String, dynamic>) return null;

      if (json['intent'] != 'set_reminder') return null;

      final confidenceRaw = (json['confidence'] as String? ?? 'low').toLowerCase();
      if (confidenceRaw != 'high') {
        _log.i('AlarmIntentExtractor: dropped non-high intent ($confidenceRaw)');
        return null;
      }

      final hour = (json['hour'] as num?)?.toInt();
      final minute = (json['minute'] as num?)?.toInt();
      final label = (json['label'] as String?)?.trim();
      if (hour == null || minute == null || label == null || label.isEmpty) {
        return null;
      }
      if (hour < 0 || hour > 23 || minute < 0 || minute > 59) return null;

      final dateStr = json['date'] as String?;
      DateTime? date;
      if (dateStr != null && dateStr.isNotEmpty) {
        try {
          date = DateTime.parse(dateStr);
        } catch (_) {
          date = null;
        }
      }

      final kind = _kindFromString(json['kind'] as String?);
      final recurrence = _recurrenceFromString(json['recurrence'] as String?);

      // Once-recurrences must have a date. If the model omitted it, we treat
      // the intent as today provided that today's hour:minute hasn't passed.
      if (recurrence == ReminderRecurrence.once && date == null) {
        final candidate = DateTime(
            today.year, today.month, today.day, hour, minute);
        date = candidate.isAfter(DateTime.now()) ? candidate : null;
        if (date == null) return null;
      }

      return AlarmIntent(
        kind: kind,
        label: label.length > 60 ? label.substring(0, 60) : label,
        hour: hour,
        minute: minute,
        date: date,
        recurrence: recurrence,
        confidence: IntentConfidence.high,
        rawSnippet: tail.last.content,
      );
    } catch (e) {
      _log.e('AlarmIntentExtractor.extract error: $e');
      return null;
    }
  }

  ReminderKind _kindFromString(String? raw) => switch (raw?.toLowerCase()) {
        'medication' || 'meds' || 'medicine' => ReminderKind.medication,
        'appointment' => ReminderKind.appointment,
        'task' => ReminderKind.task,
        'self_care' || 'self-care' || 'selfcare' => ReminderKind.selfCare,
        _ => ReminderKind.other,
      };

  ReminderRecurrence _recurrenceFromString(String? raw) =>
      switch (raw?.toLowerCase()) {
        'daily' => ReminderRecurrence.daily,
        'weekdays' => ReminderRecurrence.weekdays,
        'weekends' => ReminderRecurrence.weekends,
        'weekly' => ReminderRecurrence.weekly,
        _ => ReminderRecurrence.once,
      };
}
