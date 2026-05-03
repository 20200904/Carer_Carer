import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:logger/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'burden_service.dart';

/// Decides when to fire the burden-threshold alarm and produces the practical
/// action suggestions that go in the notification body.
///
/// The notification only ever offers things the carer can do **for themselves**
/// (reschedule, block a rest hour, hand a task off). It never proposes
/// contacting anyone — that's a deliberate product call: this app's job is to
/// reduce the carer's load, not introduce social friction.
class BurdenAlarmService {
  static const _channelId = 'kera_burden';
  static const _channelName = 'Burden alerts';
  static const _channelDescription =
      'Heads-up when your current or upcoming load looks heavy.';
  static const _notificationId = 7001;
  static const _lastFiredKey = 'burden_alarm_last_fired';
  static const _cooldown = Duration(hours: 12);

  final BurdenService _burden;
  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  final Logger _log = Logger();

  bool _initialized = false;

  BurdenAlarmService(this._burden);

  /// One-time setup. Safe to call multiple times — subsequent calls are no-ops.
  Future<void> initialize() async {
    if (_initialized) return;
    try {
      const initSettings = InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
        iOS: DarwinInitializationSettings(
          requestAlertPermission: false,
          requestBadgePermission: false,
          requestSoundPermission: false,
        ),
      );
      await _plugin.initialize(initSettings);
      _initialized = true;
    } catch (e) {
      _log.e('BurdenAlarmService.initialize error: $e');
    }
  }

  /// Asks the OS for permission to post notifications. iOS prompts immediately;
  /// on Android 13+ this triggers the system permission dialog.
  Future<bool> requestPermission() async {
    try {
      final ios = _plugin
          .resolvePlatformSpecificImplementation<
              IOSFlutterLocalNotificationsPlugin>();
      if (ios != null) {
        final granted = await ios.requestPermissions(
          alert: true,
          badge: true,
          sound: true,
        );
        if (granted == true) return true;
      }

      final android = _plugin
          .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();
      if (android != null) {
        final granted = await android.requestNotificationsPermission();
        if (granted == true) return true;
      }
      return false;
    } catch (e) {
      _log.e('requestPermission error: $e');
      return false;
    }
  }

  /// Computes current + upcoming burden and posts the notification if either
  /// is over threshold. Honours a [_cooldown] window so we don't badger the
  /// carer every time they open the app.
  Future<void> evaluateAndNotify({bool force = false}) async {
    try {
      await initialize();

      final series = await _burden.fetchSeries(days: 14);
      final summary = _burden.summarize(series);
      final upcoming = await _burden.upcomingLoad(days: 7);

      final peak = math.max(summary.currentWeekAverage, upcoming);
      if (peak < BurdenService.alarmThreshold) return;

      if (!force && !await _cooldownElapsed()) return;

      final body = _composeBody(
        currentScore: summary.currentWeekAverage,
        upcomingScore: upcoming,
      );

      await _plugin.show(
        _notificationId,
        _composeTitle(summary.currentWeekAverage, upcoming),
        body,
        const NotificationDetails(
          android: AndroidNotificationDetails(
            _channelId,
            _channelName,
            channelDescription: _channelDescription,
            importance: Importance.high,
            priority: Priority.high,
            styleInformation: BigTextStyleInformation(''),
          ),
          iOS: DarwinNotificationDetails(
            presentAlert: true,
            presentBadge: true,
            interruptionLevel: InterruptionLevel.timeSensitive,
          ),
        ),
      );

      await _markFired();
    } catch (e) {
      _log.e('evaluateAndNotify error: $e');
    }
  }

  // ── internals ─────────────────────────────────────────────────────────────

  /// Title leads with recognition, not alarm. The carer audience already knows
  /// they're stretched — the job here is to make them feel seen, not to
  /// surprise them with a metric.
  String _composeTitle(double current, double upcoming) {
    if (current >= 75 || upcoming >= 75) return 'You\'ve been carrying a lot';
    if (upcoming > current + 8) return 'A heavier week is coming';
    return 'You\'ve done a lot this week';
  }

  /// Body leads with validation, then offers exactly one concrete option.
  /// Deliberately not a list of self-care prescriptions — that reads as
  /// another to-do for someone already drowning in to-dos.
  String _composeBody({
    required double currentScore,
    required double upcomingScore,
  }) {
    final validation = currentScore >= 75 || upcomingScore >= 75
        ? "It's okay to step back. The work you've been doing is real, "
            'and you don\'t have to push through everything alone.'
        : "It's okay to take an hour back for yourself today. "
            'You\'ve earned it.';

    final option = upcomingScore >= currentScore + 8
        ? 'If one thing in the next few days could be moved or skipped, '
            'this is the week to do it.'
        : 'A 30-minute rest, somewhere quiet, is enough to count.';

    return '$validation\n\n$option';
  }

  Future<bool> _cooldownElapsed() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final ms = prefs.getInt(_lastFiredKey);
      if (ms == null) return true;
      final last = DateTime.fromMillisecondsSinceEpoch(ms);
      return DateTime.now().difference(last) >= _cooldown;
    } catch (_) {
      return true;
    }
  }

  Future<void> _markFired() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(
        _lastFiredKey,
        DateTime.now().millisecondsSinceEpoch,
      );
    } catch (_) {}
  }
}
