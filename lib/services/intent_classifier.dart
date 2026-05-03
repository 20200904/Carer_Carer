import 'dart:convert';

import 'package:logger/logger.dart';

import '../models/conversation_message.dart';
import 'ai_service.dart';

/// What kind of session the carer is actually having. Decided after the first
/// carer turn so Kera can shift tone, and so end-of-session scoring only runs
/// when the conversation had health/wellbeing content.
enum SessionIntent {
  /// They have a thing to add — a reminder, an appointment, a medication.
  /// Kera answers practically and helps the app capture the detail.
  task,

  /// They want to talk about how they're getting on. Health, mood, sleep,
  /// pain, the weight of the day. Worth scoring at session end.
  checkIn,

  /// They just want company. No probing, no extraction, no scoring.
  chat,
}

/// One LLM pass over the carer's first turn. The output picks the session's
/// mode. We default to [SessionIntent.chat] under any uncertainty — a slightly
/// too-warm reply is harmless, a clinical probe during a lonely moment is the
/// failure we care about.
class IntentClassifier {
  final AiService _ai;
  final Logger _log = Logger();

  IntentClassifier(this._ai);

  /// Returns the chosen mode. Never throws — if the model misbehaves we
  /// fall back to [SessionIntent.chat] for the same safety reason.
  Future<SessionIntent> classify(List<ConversationMessage> messages) async {
    final firstUser = messages.firstWhere(
      (m) => m.role == MessageRole.user,
      orElse: () => ConversationMessage(
        role: MessageRole.user,
        content: '',
        timestamp: DateTime.now(),
      ),
    );
    if (firstUser.content.trim().isEmpty) return SessionIntent.chat;

    final prompt = '''
A carer just opened a voice app and Kera asked "Hello, what's on your mind?"
This is what they said back:

"${firstUser.content.trim()}"

Pick ONE of three labels for what they want from this conversation. Output a
single JSON object only, no prose.

Labels:
- "task"      — they want to add or schedule something concrete: a reminder,
                an alarm, an appointment, a medication time, a wake-up.
                Verbs like "remind me", "set an alarm", "I've got an appointment".
- "check_in"  — they want to talk about themselves: how they slept, how their
                body is, how they're feeling, whether the day was heavy.
                Health, mood, pain, sleep, the weight of caring.
- "chat"      — they just want company. Telling a story, missing someone,
                bored, lonely, want to vent about non-health stuff, or simply
                said hello with nothing specific in mind.

Rules:
- If unsure between check_in and chat, choose "chat". Companionship is the
  safer default — better warm than clinical.
- If they mention BOTH a task and a feeling, choose "task" (Kera will still
  acknowledge the feeling first, but the session is captured as a task).
- If they reply curtly ("hi", "you alright?", "just saying hello"), that's
  "chat", not "check_in".

Schema:
{"mode": "task" | "check_in" | "chat"}
''';

    try {
      final raw = await _ai.completeRaw(prompt, maxTokens: 30);
      final cleaned = raw.replaceAll(RegExp(r'```json?\s*|\s*```'), '').trim();
      final json = jsonDecode(cleaned);
      if (json is! Map<String, dynamic>) return SessionIntent.chat;
      final mode = (json['mode'] as String?)?.toLowerCase().trim();
      return switch (mode) {
        'task' => SessionIntent.task,
        'check_in' || 'checkin' || 'check-in' => SessionIntent.checkIn,
        _ => SessionIntent.chat,
      };
    } catch (e) {
      _log.w('IntentClassifier fell back to chat: $e');
      return SessionIntent.chat;
    }
  }
}
