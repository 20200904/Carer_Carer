import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../services/speech_service.dart';
import '../../services/ai_service.dart';
import '../../services/calendar_service.dart';
import '../../services/supabase_service.dart';
import '../../services/emergency_service.dart';
import '../../services/check_in_debug_service.dart';
import '../../services/twilio_service.dart';
import '../../models/user_profile.dart';
import '../../features/conversation/providers/conversation_provider.dart';

// ── Core Services ─────────────────────────────────────────────────────────

final supabaseServiceProvider = Provider<SupabaseService>((ref) {
  return SupabaseService(Supabase.instance.client);
});

final calendarServiceProvider = Provider<CalendarService>((ref) {
  return CalendarService();
});

final emergencyServiceProvider = Provider<EmergencyService>((ref) {
  return EmergencyService(ref.watch(supabaseServiceProvider));
});

// All AI calls go through the backend proxy — no API keys on device
final speechServiceProvider = Provider<SpeechService>((ref) {
  return SpeechService();
});

final aiServiceProvider = Provider<AiService>((ref) {
  return AiService();
});

final twilioServiceProvider = Provider<TwilioService>((ref) {
  return TwilioService();
});

final checkInDebugServiceProvider = Provider<CheckInDebugService>((ref) {
  return CheckInDebugService();
});

// ── Voice Preference ──────────────────────────────────────────────────────

const _kVoiceKey = 'preferred_voice_id';

/// Azure Speech TTS voice options (en-GB neural voices).
const voiceOptions = [
  VoiceOption(id: 'sonia',   name: 'Sonia (Default)', azureVoice: 'en-GB-SoniaNeural'),
  VoiceOption(id: 'maisie',  name: 'Maisie (Warm)',   azureVoice: 'en-GB-MaisieNeural'),
  VoiceOption(id: 'hollie',  name: 'Hollie (Clear)',  azureVoice: 'en-GB-HollieNeural'),
  VoiceOption(id: 'thomas',  name: 'Thomas (Male)',   azureVoice: 'en-GB-ThomasNeural'),
];

class VoiceOption {
  final String id;
  final String name;
  final String azureVoice;
  const VoiceOption({
    required this.id,
    required this.name,
    required this.azureVoice,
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
      calendar: ref.watch(calendarServiceProvider),
      supabase: ref.watch(supabaseServiceProvider),
      emergency: ref.watch(emergencyServiceProvider),
      context: context,
      voiceOption: ref.read(preferredVoiceProvider),
    );
    ref.listen(preferredVoiceProvider, (_, next) => notifier.updateVoice(next));
    return notifier;
  },
);
