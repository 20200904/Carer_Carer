import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:logger/logger.dart';
import 'package:timezone/timezone.dart' as tz;
import 'package:uuid/uuid.dart';

import '../models/reminder.dart';
import 'supabase_service.dart';

/// Schedules reminders the carer asked for during a chat with Kera.
///
/// Design choices:
///  - **Notifications, not the system Clock app.** We use the same
///    `flutter_local_notifications` plugin already in use for burden alerts,
///    configured at `Importance.max` + `priority.max` + a custom alarm-style
///    title so it rings like an alarm. This gives us one code path on iOS
///    and Android, plus the ability to cancel from the app — using the
///    Android `AlarmClock.ACTION_SET_ALARM` intent would mean reminders we
///    can't programmatically remove.
///  - **DB is the source of truth.** Local notifications are best-effort —
///    they can be lost on factory reset, OS time-change weirdness, or aggressive
///    battery-saver vendor mods. The Supabase row is what the carer sees in
///    the Reminders list and what we re-schedule from on app start.
///  - **Confirmation is upstream.** This service has no UI; it never asks
///    the carer "are you sure". The conversation flow forces an explicit
///    on-screen confirmation before calling [schedule] (see
///    `reminder_confirmation_card.dart`). That is the safety boundary.
class ReminderService {
  static const _channelId = 'kera_reminders';
  static const _channelName = 'Reminders';
  static const _channelDescription =
      'Reminders set during conversations with Kera (medication, appointments, tasks).';

  final SupabaseService _supabase;
  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  final Logger _log = Logger();
  final Uuid _uuid = const Uuid();

  bool _initialized = false;

  ReminderService({required SupabaseService supabase}) : _supabase = supabase;

  /// Idempotent. Notification plugin init may have been done already by the
  /// burden alarm bootstrap — calling `initialize` again is documented-safe.
  Future<void> initialize() async {
    if (_initialized) return;
    try {
      const init = InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
        iOS: DarwinInitializationSettings(
          requestAlertPermission: false,
          requestBadgePermission: false,
          requestSoundPermission: false,
        ),
      );
      await _plugin.initialize(init);
      _initialized = true;
    } catch (e) {
      _log.e('ReminderService.initialize error: $e');
    }
  }

  /// Asks the OS for permission to post + schedule notifications. Mirrors
  /// the pattern used by `BurdenAlarmService` so first-run UX is consistent.
  Future<bool> ensurePermission() async {
    try {
      final ios = _plugin.resolvePlatformSpecificImplementation<
          IOSFlutterLocalNotificationsPlugin>();
      if (ios != null) {
        final granted = await ios.requestPermissions(
          alert: true,
          badge: true,
          sound: true,
        );
        if (granted == true) return true;
      }
      final android = _plugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();
      if (android != null) {
        final granted = await android.requestNotificationsPermission();
        // SCHEDULE_EXACT_ALARM is granted to apps targeting < SDK 33 by default;
        // for SDK 33+ we'd ideally route the user to settings, but the
        // burden_alarm_service path already requests permission gracefully.
        if (granted == true) return true;
      }
      return false;
    } catch (e) {
      _log.e('ReminderService.ensurePermission error: $e');
      return false;
    }
  }

  /// Build a Reminder from raw fields, persist it to Supabase, and schedule
  /// the local notification. Returns the persisted record so the caller has
  /// a stable id to show in the confirmation toast / Reminders list.
  Future<Reminder?> schedule({
    required String userId,
    required ReminderKind kind,
    required String label,
    required int hour,
    required int minute,
    DateTime? date,
    required ReminderRecurrence recurrence,
    String? sourceSessionId,
  }) async {
    await initialize();
    await ensurePermission();

    final id = _uuid.v4();
    final reminder = Reminder(
      id: id,
      userId: userId,
      kind: kind,
      label: label,
      hour: hour,
      minute: minute,
      date: date,
      recurrence: recurrence,
      notificationId: Reminder.notificationIdFromUuid(id),
      sourceSessionId: sourceSessionId,
      createdAt: DateTime.now(),
    );

    try {
      await _supabase.saveReminder(reminder);
    } catch (e) {
      _log.e('schedule: DB save failed, aborting: $e');
      return null;
    }

    try {
      await _scheduleNotification(reminder);
    } catch (e) {
      _log.e('schedule: notification failed, leaving DB row: $e');
    }

    return reminder;
  }

  /// Cancel and soft-delete a reminder.
  Future<void> cancel(Reminder reminder) async {
    await initialize();
    try {
      await _plugin.cancel(reminder.notificationId);
    } catch (e) {
      _log.e('cancel: notification cancel failed: $e');
    }
    try {
      await _supabase.deactivateReminder(reminder.id);
    } catch (e) {
      _log.e('cancel: DB deactivate failed: $e');
      rethrow;
    }
  }

  /// All active reminders for the signed-in carer. Reads straight from DB —
  /// we don't trust `pendingNotificationRequests()` as the source of truth
  /// because the OS can quietly drop scheduled notifications.
  Future<List<Reminder>> list() => _supabase.fetchActiveReminders();

  // ── internals ──────────────────────────────────────────────────────────

  Future<void> _scheduleNotification(Reminder r) async {
    final fireAt = _nextFireTime(r);
    if (fireAt == null) {
      _log.w('schedule: could not compute fireAt for ${r.id}, skipping');
      return;
    }

    final details = NotificationDetails(
      android: AndroidNotificationDetails(
        _channelId,
        _channelName,
        channelDescription: _channelDescription,
        importance: Importance.max,
        priority: Priority.max,
        category: AndroidNotificationCategory.alarm,
        fullScreenIntent: true,
        playSound: true,
        enableVibration: true,
        styleInformation: BigTextStyleInformation(r.label),
      ),
      iOS: const DarwinNotificationDetails(
        presentAlert: true,
        presentBadge: true,
        presentSound: true,
        interruptionLevel: InterruptionLevel.timeSensitive,
      ),
    );

    await _plugin.zonedSchedule(
      r.notificationId,
      _titleFor(r.kind),
      r.label,
      tz.TZDateTime.from(fireAt, tz.local),
      details,
      androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
      uiLocalNotificationDateInterpretation:
          UILocalNotificationDateInterpretation.absoluteTime,
      matchDateTimeComponents: switch (r.recurrence) {
        ReminderRecurrence.once => null,
        // For weekday/weekend/weekly we currently fire daily at the time —
        // simpler than per-weekday scheduling and the carer can dismiss the
        // ones that don't apply. See class-level note in models/reminder.dart.
        _ => DateTimeComponents.time,
      },
    );
  }

  /// Soonest future fire time for [r]. For one-shots returns the explicit
  /// date+time (or null if the date is in the past — caller decides).
  DateTime? _nextFireTime(Reminder r) {
    final now = DateTime.now();
    if (r.recurrence == ReminderRecurrence.once) {
      if (r.date == null) return null;
      final dt =
          DateTime(r.date!.year, r.date!.month, r.date!.day, r.hour, r.minute);
      return dt.isAfter(now) ? dt : null;
    }
    var dt = DateTime(now.year, now.month, now.day, r.hour, r.minute);
    if (!dt.isAfter(now)) {
      dt = dt.add(const Duration(days: 1));
    }
    return dt;
  }

  String _titleFor(ReminderKind kind) => switch (kind) {
        ReminderKind.medication => 'Time for medication',
        ReminderKind.appointment => 'Appointment reminder',
        ReminderKind.task => 'Reminder',
        ReminderKind.selfCare => 'A moment for yourself',
        ReminderKind.other => 'Reminder',
      };
}
