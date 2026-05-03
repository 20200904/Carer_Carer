import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../services/speech_service.dart';
import '../../services/ai_service.dart';
import '../../services/alarm_intent_extractor.dart';
import '../../services/intent_classifier.dart';
import '../../services/scoring_agent.dart';
import '../../services/burden_alarm_service.dart';
import '../../services/burden_service.dart';
import '../../services/calendar_service.dart';
import '../../services/recent_context_service.dart';
import '../../services/reminder_service.dart';
import '../../services/supabase_service.dart';
import '../../services/weekly_briefing_service.dart';
import '../../services/check_in_debug_service.dart';
import '../../services/twilio_service.dart';
import '../../models/reminder.dart';
import '../../models/user_profile.dart';
import '../../features/conversation/providers/conversation_provider.dart';

// ── Core Services ─────────────────────────────────────────────────────────

final supabaseServiceProvider = Provider<SupabaseService>((ref) {
  return SupabaseService(Supabase.instance.client);
});

final calendarServiceProvider = Provider<CalendarService>((ref) {
  return CalendarService();
});

final burdenServiceProvider = Provider<BurdenService>((ref) {
  return BurdenService(
    ref.watch(supabaseServiceProvider),
    ref.watch(calendarServiceProvider),
  );
});

/// 30-day rolling burden series, oldest day first. Drives the History header.
final burdenSeriesProvider = FutureProvider<List<BurdenDay>>((ref) async {
  return ref.watch(burdenServiceProvider).fetchSeries(days: 30);
});

/// Forward-looking burden score for the next 7 days. Drives the threshold
/// alarm in Step 3.
final upcomingBurdenLoadProvider = FutureProvider<double>((ref) async {
  return ref.watch(burdenServiceProvider).upcomingLoad(days: 7);
});

final burdenAlarmServiceProvider = Provider<BurdenAlarmService>((ref) {
  return BurdenAlarmService(ref.watch(burdenServiceProvider));
});

// All AI calls go through the backend proxy — no API keys on device
final speechServiceProvider = Provider<SpeechService>((ref) {
  return SpeechService();
});

final aiServiceProvider = Provider<AiService>((ref) {
  return AiService();
});

final scoringAgentProvider = Provider<ScoringAgent>((ref) {
  return ScoringAgent(ref.watch(aiServiceProvider));
});

final alarmIntentExtractorProvider = Provider<AlarmIntentExtractor>((ref) {
  return AlarmIntentExtractor(ref.watch(aiServiceProvider));
});

final intentClassifierProvider = Provider<IntentClassifier>((ref) {
  return IntentClassifier(ref.watch(aiServiceProvider));
});

final reminderServiceProvider = Provider<ReminderService>((ref) {
  return ReminderService(supabase: ref.watch(supabaseServiceProvider));
});

/// Active reminders for the carer. Used by Profile → Reminders.
final activeRemindersProvider = FutureProvider<List<Reminder>>((ref) async {
  return ref.watch(reminderServiceProvider).list();
});

/// Builds the privacy-minimised "recent context" block injected into Kera's
/// system prompt at session start. See [RecentContextService] for the
/// minimisation rules and the GDPR-shaped opt-out.
final recentContextServiceProvider = Provider<RecentContextService>((ref) {
  return RecentContextService(
    supabase: ref.watch(supabaseServiceProvider),
    calendar: ref.watch(calendarServiceProvider),
  );
});

final weeklyBriefingServiceProvider = Provider<WeeklyBriefingService>((ref) {
  return WeeklyBriefingService(
    burden: ref.watch(burdenServiceProvider),
    calendar: ref.watch(calendarServiceProvider),
    supabase: ref.watch(supabaseServiceProvider),
    ai: ref.watch(aiServiceProvider),
  );
});

/// Cached, calendar-aware weekly briefing shown above the burden chart.
/// Regenerates on the first read of a new ISO week.
final weeklyBriefingProvider = FutureProvider<WeeklyBriefing?>((ref) async {
  final profile = await ref.watch(userProfileProvider.future);
  return ref.watch(weeklyBriefingServiceProvider).getBriefing(
        carerName: profile?.displayName,
      );
});

final twilioServiceProvider = Provider<TwilioService>((ref) {
  return TwilioService();
});

final checkInDebugServiceProvider = Provider<CheckInDebugService>((ref) {
  return CheckInDebugService();
});

// ── Voice Preference ──────────────────────────────────────────────────────

const _kVoiceKey = 'preferred_voice_id';

/// OpenAI TTS voice options.
const voiceOptions = [
  VoiceOption(id: 'nova',    name: 'Nova (Default)',  ttsVoice: 'nova'),
  VoiceOption(id: 'shimmer', name: 'Shimmer (Warm)',  ttsVoice: 'shimmer'),
  VoiceOption(id: 'fable',   name: 'Fable (Clear)',   ttsVoice: 'fable'),
  VoiceOption(id: 'onyx',    name: 'Onyx (Male)',     ttsVoice: 'onyx'),
];

class VoiceOption {
  final String id;
  final String name;
  final String ttsVoice;
  const VoiceOption({
    required this.id,
    required this.name,
    required this.ttsVoice,
  });

  @override
  bool operator ==(Object other) => other is VoiceOption && other.id == id;

  @override
  int get hashCode => id.hashCode;
}

final preferredVoiceProvider =
    StateNotifierProvider<PreferredVoiceNotifier, VoiceOption>(
  (ref) => PreferredVoiceNotifier(),
);

class PreferredVoiceNotifier extends StateNotifier<VoiceOption> {
  PreferredVoiceNotifier() : super(voiceOptions.first) {
    _load();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    final id = prefs.getString(_kVoiceKey);
    if (id != null) {
      final match = voiceOptions.where((v) => v.id == id).firstOrNull;
      if (match != null) state = match;
    }
  }

  Future<void> setVoice(VoiceOption option) async {
    state = option;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kVoiceKey, option.id);
  }
}

// ── User Profile ──────────────────────────────────────────────────────────

final userProfileProvider = FutureProvider<UserProfile?>((ref) async {
  return ref.watch(supabaseServiceProvider).fetchProfile();
});

// ── Conversation ──────────────────────────────────────────────────────────

final conversationProvider = StateNotifierProvider.family<
    ConversationNotifier, ConversationState, ConversationContext>(
  (ref, context) {
    final notifier = ConversationNotifier(
      speech: ref.watch(speechServiceProvider),
      ai: ref.watch(aiServiceProvider),
      scoringAgent: ref.watch(scoringAgentProvider),
      recentContext: ref.watch(recentContextServiceProvider),
      calendar: ref.watch(calendarServiceProvider),
      supabase: ref.watch(supabaseServiceProvider),
      burdenAlarm: ref.watch(burdenAlarmServiceProvider),
      alarmIntentExtractor: ref.watch(alarmIntentExtractorProvider),
      intentClassifier: ref.watch(intentClassifierProvider),
      reminderService: ref.watch(reminderServiceProvider),
      onReminderScheduled: () => ref.invalidate(activeRemindersProvider),
      context: context,
      voiceOption: ref.read(preferredVoiceProvider),
    );
    ref.listen(preferredVoiceProvider, (_, next) => notifier.updateVoice(next));
    return notifier;
  },
);
