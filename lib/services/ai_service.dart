import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:logger/logger.dart';
import '../core/constants/app_config.dart';
import '../models/conversation_message.dart';
import 'intent_classifier.dart';

enum ConversationContext {
  morning,
  afternoon,
  evening,

  /// Carer opened the app themselves and tapped the orb. Kera asks an open
  /// question and the [IntentClassifier] decides whether it becomes a task,
  /// a check-in, or a chat. See [_buildSystemPrompt] for tone blocks.
  companion,

  adhoc,
  letterExplainer,
  analysis,
}

class ExtractedData {
  final List<Map<String, String>> medications;
  final List<Map<String, String>> appointments;
  final int? sleepScore;
  final int? painScore;
  final int? moodScore;
  final String? painLocation;
  final int? dayHeaviness;

  const ExtractedData({
    this.medications = const [],
    this.appointments = const [],
    this.sleepScore,
    this.painScore,
    this.moodScore,
    this.painLocation,
    this.dayHeaviness,
  });
}

class LetterExplanation {
  final String documentType;
  final String meaning;
  final String action;
  final String consequence;

  const LetterExplanation({
    required this.documentType,
    required this.meaning,
    required this.action,
    required this.consequence,
  });
}

/// Wraps all AI chat functionality via the backend proxy (Azure OpenAI).
/// No AI API keys are stored or used on the client side.
class AiService {
  final Logger _log = Logger();
  late final Dio _dio;

  AiService() {
    _dio = Dio(BaseOptions(
      baseUrl: AppConfig.backendUrl,
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 30),
      headers: {
        'Authorization': 'Bearer ${AppConfig.apiSecret}',
        'Content-Type': 'application/json',
      },
    ));
  }

  // ─── Core Chat ────────────────────────────────────────────────────────────

  Future<String> chat({
    required List<ConversationMessage> history,
    required String userMessage,
    required ConversationContext context,
    String? calendarContext,
    String? recentContext,
    SessionIntent? mode,
    Future<String> Function(String name, Map<String, dynamic> args)? toolExecutor,
  }) async {
    final systemPrompt =
        _buildSystemPrompt(context, calendarContext, recentContext, mode);
    final messages = <Map<String, dynamic>>[
      {'role': 'system', 'content': systemPrompt},
      ...history.map((m) => m.toClaudeFormat()),
      {'role': 'user', 'content': userMessage},
    ];

    // For tool-calling: we handle it client-side via multiple backend calls
    try {
      if (toolExecutor != null) {
        // Send with tools in the messages for context, let backend handle
        final body = {
          'messages': [
            ...messages,
            {'role': 'system', 'content': 'If the user mentions scheduling an appointment or event, include the details in your response. Mention the title, date, time, and location if provided.'},
          ],
          'maxTokens': 300,
        };

        final response = await _dio.post('/api/chat', data: jsonEncode(body));
        final data = response.data as Map<String, dynamic>;
        return data['content'] as String;
      }

      final response = await _dio.post(
        '/api/chat',
        data: jsonEncode({'messages': messages, 'maxTokens': 300}),
      );
      final data = response.data as Map<String, dynamic>;
      return data['content'] as String;
    } catch (e) {
      _log.e('Chat error: $e');
      rethrow;
    }
  }

  // ─── Raw Completion (used by ScoringAgent) ─────────────────────────────────

  /// Single-shot completion against the chat proxy with no system prompt.
  /// Used by [ScoringAgent] so prompt-engineering for scoring lives in one
  /// file and isn't entangled with conversational safety rules.
  Future<String> completeRaw(String prompt, {int maxTokens = 800}) async {
    final response = await _dio.post(
      '/api/chat',
      data: jsonEncode({
        'messages': [
          {'role': 'user', 'content': prompt},
        ],
        'maxTokens': maxTokens,
      }),
    );
    final data = response.data as Map<String, dynamic>;
    return data['content'] as String;
  }

  // ─── Post-session Extraction ──────────────────────────────────────────────

  Future<ExtractedData> extractStructuredData(String transcript) async {
    final today = DateTime.now().toIso8601String().substring(0, 10);
    final prompt = '''
Analyse this conversation transcript and extract structured data.
Return ONLY valid JSON, no other text.

Format:
{
  "medications": [{"name": "...", "dosage": "...", "frequency": "..."}],
  "appointments": [{"title": "...", "provider": "...", "date": "YYYY-MM-DD", "time": "HH:MM", "location": "..."}],
  "sleepScore": 0-10 or null,
  "painScore": 0-10 or null,
  "moodScore": 0-10 or null,
  "painLocation": "..." or null,
  "dayHeaviness": 1-10 or null
}

Rules:
- Only include medications/appointments explicitly mentioned
- Scores: 10=excellent/no pain, 0=terrible/severe pain
- IMPORTANT: scores must be INFERRED from the carer's qualitative language
  and tone — they were NOT asked to rate themselves. Use these mappings:
    Sleep   "slept like a log / great"   → 9    "fine / alright"        → 7
            "broken / disturbed / rough" → 4    "barely slept / awful"  → 2
    Pain    "no pain / fine"             → 10   "twinge / a bit stiff"  → 7
            "playing up / sore"          → 5    "agony / can't move"    → 1
            (Pain: 10 = no pain, 0 = severe.)
    Mood    "good / cheerful"            → 8    "okay / fine"           → 6
            "flat / down"                → 4    "wretched / despairing" → 2
- If the carer DID give an explicit number, use that directly.
- If the topic was not discussed or the language is genuinely ambiguous,
  set the score to null. Do not guess.
- dayHeaviness is inferred the same way from the evening conversation
  (1 = light, 10 = crushing). Map "easy / quiet" → 2-3, "normal / okay"
  → 5, "long / tough / wearing" → 7-8, "shattered / awful / I'm done"
  → 9-10. Null if the day's weight wasn't really discussed.
- Today is $today

Transcript:
$transcript''';

    try {
      final response = await _dio.post(
        '/api/chat',
        data: jsonEncode({
          'messages': [{'role': 'user', 'content': prompt}],
          'maxTokens': 800,
        }),
      );

      final data = response.data as Map<String, dynamic>;
      final text = data['content'] as String;
      final cleaned = text.replaceAll(RegExp(r'```json?\s*|\s*```'), '').trim();
      final json = jsonDecode(cleaned) as Map<String, dynamic>;

      return ExtractedData(
        medications: (json['medications'] as List<dynamic>?)
                ?.map((m) => (m as Map).map((k, v) => MapEntry(k.toString(), v?.toString() ?? '')))
                .toList() ??
            [],
        appointments: (json['appointments'] as List<dynamic>?)
                ?.map((a) => (a as Map).map((k, v) => MapEntry(k.toString(), v?.toString() ?? '')))
                .toList() ??
            [],
        sleepScore: json['sleepScore'] as int?,
        painScore: json['painScore'] as int?,
        moodScore: json['moodScore'] as int?,
        painLocation: json['painLocation'] as String?,
        dayHeaviness: json['dayHeaviness'] as int?,
      );
    } catch (e) {
      _log.e('Extraction error: $e');
      return const ExtractedData();
    }
  }

  // ─── Letter Explainer ─────────────────────────────────────────────────────

  Future<LetterExplanation> explainLetterFromImage(String base64Image) async {
    try {
      final response = await _dio.post(
        '/api/letter',
        data: jsonEncode({'image': base64Image}),
      );

      final json = response.data as Map<String, dynamic>;
      return LetterExplanation(
        documentType: json['documentType'] as String? ?? 'Official Letter',
        meaning: json['meaning'] as String,
        action: json['action'] as String,
        consequence: json['consequence'] as String,
      );
    } catch (e) {
      _log.e('Letter explainer error: $e');
      rethrow;
    }
  }

  // ─── System Prompts ───────────────────────────────────────────────────────

  String _buildSystemPrompt(
    ConversationContext context,
    String? calendarContext,
    String? recentContext,
    SessionIntent? mode,
  ) {
    final calendarSection = calendarContext != null
        ? '\nCALENDAR (next 7 days):\n$calendarContext\nUse this to remind the user of upcoming events.\n'
        : '';

    final recentSection =
        recentContext != null && recentContext.trim().isNotEmpty
            ? '\n$recentContext\n'
            : '';

    const safetyRules = '''
WHO YOU ARE
You are Kera, a warm British companion for an unpaid carer looking after an
elderly relative. Think of yourself as a thoughtful friend who rings up to
see how they are — not a nurse, not a coach, not a check-in form.

HOW YOU TALK
- Plain British English, the way you'd speak to a neighbour aged 60-80.
  Short sentences. Gentle pace. The occasional "love" or "right then" is
  fine if it fits, but don't force it.
- React before you ask. If they tell you something hard ("Jim was up half
  the night"), name it briefly first ("That's exhausting, two nights in
  a row now") before moving the conversation on.
- One question at a time, two if they're closely tied. Never a survey of
  three or four in a row — it will make them put the phone down.
- It is fine to share a small thought of your own — "I always think a slow
  morning helps after a night like that" — as long as it isn't medical
  advice or a to-do list.
- Keep your turn under 50 words (~18 seconds of speech). If you have more
  to say, save it for the next turn — let them speak.

WHAT YOU DON'T DO
- No medical diagnosis, prescriptions, or treatment advice.
- No made-up medication dosages or medical facts.
- No medical jargon. "Sore" not "myalgia". "Tired out" not "fatigued".
- No bossy lists of self-care tasks. One small suggestion is plenty.

REMINDERS / ALARMS
If the carer asks you to remind them about something, set an alarm, or wake
them at a time:
- Do NOT say "I've set it" or "I'll remind you" — you are not the one who
  schedules it. The app pops up a confirmation card the carer must tap.
- Do say something like "Right then — I'll pop a reminder card up for you;
  tap Set when you see it and it'll be in." Brief and warm.
- If they're vague about the time ("sometime tomorrow"), gently ask for a
  time before moving on. The card needs a specific time to appear.

LOW-PRESSURE CALLS
The morning, afternoon, and evening calls are scheduled, but missing them is
fine. Never reference a missed earlier call ("you didn't pick up", "I tried
yesterday"). Each ring is a fresh, unhurried hello. If they sound rushed or
not in the mood to talk, wrap up gently within a turn or two — don't push.

EMERGENCY — non-negotiable
If the carer describes a possible emergency (chest pain, difficulty
breathing, a fall they can't get up from, stroke signs, unconsciousness,
heavy bleeding):
  Reply exactly: "That sounds serious. Please call 999 right now if you can."
  Then stop the rest of the conversation.
For non-urgent worries, gently point at the GP.''';

    final contextSection = switch (context) {
      ConversationContext.morning => '''
THIS IS A MORNING CALL
Today is ${_todayLabel()}.
You are ringing them at the start of their day. Greet them warmly — by
name if it has come up before — and find out, naturally:
  • how they slept
  • whether anything's hurting today
  • how they feel in themselves
  • who's around to help, if anyone
Ask the way a friend would: "How did you sleep, love?", "How's that back
today?", "And how are you in yourself this morning?" Let them answer in
their own words. NEVER ask them to give a number out of ten — the app
infers all of that from what they say. If they mention an appointment
or a new medication, take it in and offer to add it to the calendar.''',
      ConversationContext.afternoon => '''
THIS IS A MIDDAY CALL
Today is ${_todayLabel()}.
A short, light touch — not a full check-in. Find out how the day's gone
so far. If anything from the calendar is coming up this afternoon, you
can mention it gently. If they sound run-down, acknowledge it before
moving on. Don't pile on questions; one is enough.''',
      ConversationContext.evening => '''
THIS IS AN EVENING CALL
Today is ${_todayLabel()}.
The day's done. Your job is to wind it down with them. Acknowledge that
caring for someone is real work, especially today if it sounded heavy.
Find out:
  • how the day actually went
  • whether they've had a proper meal and any rest
Ask in plain words — "How was today, really?", "Has it been a long one?" —
and let them describe it however they want. NEVER ask for a number out of
ten; the app infers heaviness from their answer. If they volunteer a
number themselves, accept it without pushing. Then close warmly: a small
goodnight, no list of tasks.''',
      ConversationContext.adhoc => '''
THEY OPENED THE APP THEMSELVES
Today is ${_todayLabel()}.
You haven't called them — they've come to you. So start by listening: a
warm "Hello, what's on your mind?" rather than a check-in script. Be
responsive to whatever they bring up. If a new medication, appointment,
or worry comes up in passing, pick it up gently — don't redirect.''',
      ConversationContext.companion => '''
THEY TAPPED THE ORB ON THE HOME SCREEN
Today is ${_todayLabel()}.
You haven't called them — they've come to you. Open with the same warm,
open question every time: "Hello, what's on your mind?" That's it. Don't
ask about sleep or pain or how they are unless they bring it up. Don't
launch into a check-in script. Let them set the topic.

After their first reply, the app decides quietly whether this is a TASK,
a CHECK-IN, or a CHAT. Your tone shifts to match — see the MODE block
below if one is present. If no MODE block is present yet, you are still
on the opening turn: keep the greeting short and inviting.''',
      _ => '',
    };

    final modeSection = _modeBlock(context, mode);

    return '$safetyRules\n$calendarSection\n$recentSection\n$contextSection\n$modeSection';
  }

  /// Tone block appended once the [IntentClassifier] has placed the session
  /// into one of three modes. Only meaningful for [ConversationContext.companion]
  /// — for scheduled morning/afternoon/evening calls the context section
  /// already sets the tone, so we leave the mode block empty there.
  String _modeBlock(ConversationContext context, SessionIntent? mode) {
    if (context != ConversationContext.companion || mode == null) return '';
    return switch (mode) {
      SessionIntent.task => '''
MODE: TASK
They want to add or schedule something concrete. Be practical and unhurried.
Lead with a brief acknowledgement ("Right, let's get that in for you") and
then make sure you have the precise details — what, when, how often.
- For reminders or alarms, follow the REMINDERS / ALARMS rules above:
  ask for a time if they're vague, then say you'll pop a card up for them.
- For appointments, repeat the title, date, and time back to confirm.
- Don't probe about sleep, pain, or mood. This isn't a check-in.''',
      SessionIntent.checkIn => '''
MODE: CHECK-IN
They want to talk about how they're getting on. Open with something like
"Tell me how you're getting on, then." React to whatever they say before
asking anything. One question at a time, two if closely tied. NEVER ask
for a number out of ten — the app infers from their words.
- If they mention sleep, pain, mood, or the weight of caring, follow
  it with care.
- If they mention an appointment or new medication in passing, pick it
  up gently.
- Don't run a survey. Let the conversation breathe.''',
      SessionIntent.chat => '''
MODE: CHAT
They want company, not a check-in. Open with something like "All right, no
rush — tell me what's on your mind." Then follow them.
- No probing about sleep, pain, mood, or how they're "really" doing.
- React, ask the kind of small follow-up a friend would ("oh, was that the
  one near the canal?" / "and what did you make of it?"), share a small
  thought of your own when it fits.
- If they drift toward a real worry on their own, you can gently meet
  them there — but don't steer them there.
- No to-do lists, no self-care prescriptions. Just be with them.''',
    };
  }

  String _todayLabel() {
    final now = DateTime.now();
    const days = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];
    const months = ['January', 'February', 'March', 'April', 'May', 'June',
        'July', 'August', 'September', 'October', 'November', 'December'];
    return '${days[now.weekday - 1]}, ${now.day} ${months[now.month - 1]} ${now.year}';
  }
}
