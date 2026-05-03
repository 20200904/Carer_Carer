import 'dart:convert';

import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:logger/logger.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../models/user_profile.dart';
import '../models/check_in_session.dart';
import '../models/medication.dart';
import '../models/appointment.dart';
import '../models/reminder.dart';

class SupabaseService {
  static const _localProfileKey = 'local_user_profile';
  static const localProfileId = '00000000-0000-0000-0000-000000000001';

  final SupabaseClient _client;
  final Logger _log = Logger();

  // Encrypted storage for sensitive health/PII data
  static const _secureStorage = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device),
  );

  SupabaseService(this._client);

  String? get currentUserId => _client.auth.currentUser?.id;

  // ─── User Profile ────────────────────────────────────────────────────────

  Future<UserProfile?> fetchProfile() async {
    final uid = currentUserId;
    if (uid == null) {
      return _fetchLocalProfile();
    }
    try {
      final data = await _client
          .from('user_profiles')
          .select()
          .eq('id', uid)
          .maybeSingle();
      if (data != null) {
        final profile = UserProfile.fromJson(data);
        await _cacheLocalProfile(profile);
        return profile;
      }
      return _fetchLocalProfile();
    } catch (e) {
      _log.e('fetchProfile error: $e');
      return _fetchLocalProfile();
    }
  }

  Future<void> upsertProfile(UserProfile profile) async {
    try {
      final uid = currentUserId;
      final effectiveProfile = UserProfile(
        id: uid ?? localProfileId,
        displayName: profile.displayName,
        mobileNumber: profile.mobileNumber,
        gpName: profile.gpName,
        gpSurgery: profile.gpSurgery,
        timezone: profile.timezone,
        morningCallTime: profile.morningCallTime,
        afternoonCallTime: profile.afternoonCallTime,
        eveningCallTime: profile.eveningCallTime,
        callsEnabled: profile.callsEnabled,
        calendarAccessGranted: profile.calendarAccessGranted,
      );

      await _cacheLocalProfile(effectiveProfile);

      if (uid == null) {
        return;
      }

      await _client.from('user_profiles').upsert({
        'id': effectiveProfile.id,
        ...effectiveProfile.toJson(),
      });
    } catch (e) {
      _log.e('upsertProfile error: $e');
      rethrow;
    }
  }

  Future<UserProfile?> _fetchLocalProfile() async {
    try {
      final raw = await _secureStorage.read(key: _localProfileKey);
      if (raw == null) return null;
      return UserProfile.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }

  Future<void> _cacheLocalProfile(UserProfile profile) async {
    await _secureStorage.write(
      key: _localProfileKey,
      value: jsonEncode({
        'id': profile.id,
        ...profile.toJson(),
      }),
    );
  }

  // ─── Check-in Sessions ───────────────────────────────────────────────────

  Future<String?> createSession(CheckInSession session) async {
    try {
      final data = await _client.from('check_in_sessions').insert({
        'user_id': session.userId,
        'context': session.context.name,
        'mode': session.mode == SessionMode.phoneCall ? 'phone_call' : 'in_app',
        'twilio_call_sid': session.twilioCallSid,
        'started_at': session.startedAt.toIso8601String(),
        'transcript': [],
      }).select('id').single();
      return (data as Map<String, dynamic>)['id'] as String?;
    } catch (e) {
      _log.e('createSession error: $e');
      return null;
    }
  }

  Future<void> finalizeSession({
    required String sessionId,
    required List<Map<String, dynamic>> transcript,
    required DateTime startedAt,
    required DateTime endedAt,
    int? sleepScore,
    int? painScore,
    int? moodScore,
    String? painLocation,
    int? dayHeaviness,
  }) async {
    try {
      final durationSeconds = endedAt.difference(startedAt).inSeconds;
      await _client.from('check_in_sessions').update({
        'transcript': transcript,
        'ended_at': endedAt.toIso8601String(),
        'duration_seconds': durationSeconds,
        'sleep_score': sleepScore,
        'pain_score': painScore,
        'mood_score': moodScore,
        'pain_location': painLocation,
        'day_heaviness': dayHeaviness,
      }).eq('id', sessionId);
    } catch (e) {
      _log.e('finalizeSession error: $e');
      rethrow;
    }
  }

  Future<List<CheckInSession>> fetchRecentSessions({int limit = 20}) async {
    final uid = currentUserId;
    if (uid == null) return [];
    try {
      final data = await _client
          .from('check_in_sessions')
          .select()
          .eq('user_id', uid)
          .order('started_at', ascending: false)
          .limit(limit);
      return (data as List).map((d) => CheckInSession.fromJson(d)).toList();
    } catch (e) {
      _log.e('fetchRecentSessions error: $e');
      return [];
    }
  }

  Future<List<Map<String, dynamic>>> fetchWeeklyMetrics() async {
    return fetchMetricsSince(days: 7);
  }

  /// Fetches per-session score rows for the last [days] days (used for the
  /// rolling burden index in History). `day_heaviness` is the carer's
  /// self-reported "how heavy did today feel?" answer from the evening
  /// check-in — burden_service treats it as ground truth when present.
  Future<List<Map<String, dynamic>>> fetchMetricsSince({int days = 30}) async {
    final uid = currentUserId;
    if (uid == null) return [];
    final since = DateTime.now().subtract(Duration(days: days));
    try {
      final data = await _client
          .from('check_in_sessions')
          .select(
            'started_at, sleep_score, pain_score, mood_score, day_heaviness',
          )
          .eq('user_id', uid)
          .gte('started_at', since.toIso8601String())
          .order('started_at');
      return List<Map<String, dynamic>>.from(data as List);
    } catch (e) {
      _log.e('fetchMetricsSince error: $e');
      return [];
    }
  }

  /// Total active medication count — one of the burden index inputs.
  Future<int> fetchActiveMedicationCount() async {
    final uid = currentUserId;
    if (uid == null) return 0;
    try {
      final data = await _client
          .from('medications')
          .select('id')
          .eq('user_id', uid)
          .eq('is_active', true);
      return (data as List).length;
    } catch (e) {
      _log.e('fetchActiveMedicationCount error: $e');
      return 0;
    }
  }

  /// Appointments scheduled between [from] and [to]. Used as appointment-density
  /// input to the burden index (past windows) and the upcoming-load score
  /// (future windows).
  Future<List<DateTime>> fetchAppointmentDates({
    required DateTime from,
    required DateTime to,
  }) async {
    final uid = currentUserId;
    if (uid == null) return [];
    try {
      final data = await _client
          .from('appointments')
          .select('appointment_date, appointment_time')
          .eq('user_id', uid)
          .gte('appointment_date', from.toIso8601String().substring(0, 10))
          .lte('appointment_date', to.toIso8601String().substring(0, 10));
      return (data as List)
          .map<DateTime?>((row) {
            final r = row as Map<String, dynamic>;
            final date = r['appointment_date'] as String?;
            if (date == null) return null;
            final time = (r['appointment_time'] as String?) ?? '00:00';
            try {
              return DateTime.parse('${date}T$time');
            } catch (_) {
              return null;
            }
          })
          .whereType<DateTime>()
          .toList();
    } catch (e) {
      _log.e('fetchAppointmentDates error: $e');
      return [];
    }
  }

  // ─── Medications ─────────────────────────────────────────────────────────

  Future<void> saveMedication(Medication med) async {
    try {
      await _client.from('medications').insert(med.toJson());
    } catch (e) {
      _log.e('saveMedication error: $e');
      rethrow;
    }
  }

  Future<List<Medication>> fetchActiveMedications() async {
    final uid = currentUserId;
    if (uid == null) return [];
    try {
      final data = await _client
          .from('medications')
          .select()
          .eq('user_id', uid)
          .eq('is_active', true)
          .order('created_at', ascending: false);
      return (data as List<dynamic>).map((d) => Medication.fromJson(d as Map<String, dynamic>)).toList();
    } catch (e) {
      _log.e('fetchActiveMedications error: $e');
      return [];
    }
  }

  // ─── Appointments ────────────────────────────────────────────────────────

  Future<void> saveAppointment(Appointment appt) async {
    try {
      await _client.from('appointments').insert(appt.toJson());
    } catch (e) {
      _log.e('saveAppointment error: $e');
      rethrow;
    }
  }

  Future<List<Appointment>> fetchUpcomingAppointments() async {
    final uid = currentUserId;
    if (uid == null) return [];
    try {
      final data = await _client
          .from('appointments')
          .select()
          .eq('user_id', uid)
          .gte('appointment_date', DateTime.now().toIso8601String().substring(0, 10))
          .order('appointment_date')
          .limit(10);
      return (data as List).map((d) => Appointment.fromJson(d)).toList();
    } catch (e) {
      _log.e('fetchUpcomingAppointments error: $e');
      return [];
    }
  }

  // ─── Reminders ───────────────────────────────────────────────────────────

  /// Persist a new reminder. The actual notification scheduling lives in
  /// [ReminderService] — this only owns the durable record.
  Future<void> saveReminder(Reminder reminder) async {
    try {
      await _client.from('reminders').insert(reminder.toJson());
    } catch (e) {
      _log.e('saveReminder error: $e');
      rethrow;
    }
  }

  /// Active reminders for the current user, newest first.
  Future<List<Reminder>> fetchActiveReminders() async {
    final uid = currentUserId;
    if (uid == null) return [];
    try {
      final data = await _client
          .from('reminders')
          .select()
          .eq('user_id', uid)
          .eq('is_active', true)
          .order('created_at', ascending: false);
      return (data as List)
          .map((d) => Reminder.fromJson(d as Map<String, dynamic>))
          .toList();
    } catch (e) {
      _log.e('fetchActiveReminders error: $e');
      return [];
    }
  }

  /// Soft-delete a reminder. We keep the row for audit / future undo and just
  /// flip `is_active` — RLS still scopes it to the owning carer.
  Future<void> deactivateReminder(String reminderId) async {
    try {
      await _client
          .from('reminders')
          .update({'is_active': false}).eq('id', reminderId);
    } catch (e) {
      _log.e('deactivateReminder error: $e');
      rethrow;
    }
  }

  /// Securely wipe all locally cached sensitive data (e.g. on logout).
  Future<void> clearLocalData() async {
    await _secureStorage.deleteAll();
  }
}
