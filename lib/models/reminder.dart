/// What kind of thing the carer is reminding themselves about. Used by the UI
/// to colour/icon the reminder, and by the notification copy to phrase it
/// gently — a medication reminder is worded differently from a self-care one.
enum ReminderKind {
  medication,
  appointment,
  task,
  selfCare,
  other,
}

extension ReminderKindCodec on ReminderKind {
  String get dbValue => switch (this) {
        ReminderKind.medication => 'medication',
        ReminderKind.appointment => 'appointment',
        ReminderKind.task => 'task',
        ReminderKind.selfCare => 'self_care',
        ReminderKind.other => 'other',
      };

  static ReminderKind fromDb(String? raw) => switch (raw) {
        'medication' => ReminderKind.medication,
        'appointment' => ReminderKind.appointment,
        'task' => ReminderKind.task,
        'self_care' => ReminderKind.selfCare,
        _ => ReminderKind.other,
      };
}

/// How often the reminder fires. v1 schedules `once` and `daily` precisely;
/// the other recurrences are stored but currently scheduled as daily — the
/// carer can cancel on days that don't apply. Kept as separate values so a
/// later release can wire up weekday-aware scheduling without a migration.
enum ReminderRecurrence {
  once,
  daily,
  weekdays,
  weekends,
  weekly,
}

extension ReminderRecurrenceCodec on ReminderRecurrence {
  String get dbValue => switch (this) {
        ReminderRecurrence.once => 'once',
        ReminderRecurrence.daily => 'daily',
        ReminderRecurrence.weekdays => 'weekdays',
        ReminderRecurrence.weekends => 'weekends',
        ReminderRecurrence.weekly => 'weekly',
      };

  static ReminderRecurrence fromDb(String? raw) => switch (raw) {
        'once' => ReminderRecurrence.once,
        'daily' => ReminderRecurrence.daily,
        'weekdays' => ReminderRecurrence.weekdays,
        'weekends' => ReminderRecurrence.weekends,
        'weekly' => ReminderRecurrence.weekly,
        _ => ReminderRecurrence.once,
      };
}

/// A reminder the carer asked Kera to set. Stored both locally (as a scheduled
/// `flutter_local_notifications` entry, keyed by [notificationId]) and in
/// Supabase (so the reminders list survives reinstall).
///
/// Two non-obvious invariants:
///  - [notificationId] is a deterministic 31-bit int derived from [id], so
///    cancellation can find the OS-level entry from the DB row alone.
///  - [label] is the carer's own words. We deliberately do NOT have the LLM
///    rewrite or "sanitise" the label — reminders are private to the carer
///    and reading "Jim's blood pressure pills" is far more useful than a
///    generic "evening medication". Lock-screen visibility is the carer's
///    own choice via OS notification settings.
class Reminder {
  final String id;
  final String userId;
  final ReminderKind kind;
  final String label;
  final int hour;
  final int minute;
  final DateTime? date;
  final ReminderRecurrence recurrence;
  final int notificationId;
  final String? sourceSessionId;
  final bool isActive;
  final DateTime createdAt;

  const Reminder({
    required this.id,
    required this.userId,
    required this.kind,
    required this.label,
    required this.hour,
    required this.minute,
    this.date,
    required this.recurrence,
    required this.notificationId,
    this.sourceSessionId,
    this.isActive = true,
    required this.createdAt,
  });

  /// Stable 31-bit positive int suitable as a notification id. Same input id
  /// always produces the same output, so we can cancel by hash without
  /// storing/retrieving a separate counter.
  static int notificationIdFromUuid(String uuid) {
    return uuid.hashCode & 0x7FFFFFFF;
  }

  factory Reminder.fromJson(Map<String, dynamic> json) {
    return Reminder(
      id: json['id'] as String,
      userId: json['user_id'] as String,
      kind: ReminderKindCodec.fromDb(json['kind'] as String?),
      label: json['label'] as String,
      hour: (json['hour'] as num).toInt(),
      minute: (json['minute'] as num).toInt(),
      date: (json['date'] as String?) != null
          ? DateTime.parse(json['date'] as String)
          : null,
      recurrence: ReminderRecurrenceCodec.fromDb(json['recurrence'] as String?),
      notificationId: (json['notification_id'] as num).toInt(),
      sourceSessionId: json['source_session_id'] as String?,
      isActive: json['is_active'] as bool? ?? true,
      createdAt: DateTime.parse(json['created_at'] as String),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'user_id': userId,
        'kind': kind.dbValue,
        'label': label,
        'hour': hour,
        'minute': minute,
        'date': date?.toIso8601String().substring(0, 10),
        'recurrence': recurrence.dbValue,
        'notification_id': notificationId,
        'source_session_id': sourceSessionId,
        'is_active': isActive,
      };

  /// Human-readable summary used by the confirmation card and reminders list.
  /// "Take Jim's pills · 8:00 every day" / "GP appointment · Tue 14 May, 10:30".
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
