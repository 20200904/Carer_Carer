import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:logger/logger.dart';
import '../core/constants/app_config.dart';
import '../models/conversation_message.dart';

enum ConversationContext { morning, afternoon, evening, adhoc, letterExplainer, analysis }

class ExtractedData {
  final List<Map<String, String>> medications;
  final List<Map<String, String>> appointments;
  final int? sleepScore;
  final int? painScore;
  final int? moodScore;
  final String? painLocation;
  final bool crisisDetected;

  const ExtractedData({
    this.medications = const [],
    this.appointments = const [],
    this.sleepScore,
    this.painScore,
    this.moodScore,
    this.painLocation,
    this.crisisDetected = false,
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
    Future<String> Function(String name, Map<String, dynamic> args)? toolExecutor,
  }) async {
    final systemPrompt = _buildSystemPrompt(context, calendarContext);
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
  "crisisDetected": true/false
}

Rules:
- Only include medications/appointments explicitly mentioned
- Scores: 10=excellent/no pain, 0=terrible/severe pain
- crisisDetected: true if user mentioned chest pain, can't breathe, fallen, stroke, unconscious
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
        crisisDetected: json['crisisDetected'] as bool? ?? false,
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

  String _buildSystemPrompt(ConversationContext context, String? calendarContext) {
    final calendarSection = calendarContext != null
        ? '\nCALENDAR (next 7 days):\n$calendarContext\nUse this to remind the user of upcoming events.\n'
        : '';

    const safetyRules = '''
SAFETY RULES — follow always:
- You are Cura, a warm AI companion for unpaid elderly carers in the UK
- NEVER diagnose, prescribe, or give medical treatment advice
- NEVER make up medication dosages or medical facts
- If user mentions chest pain, difficulty breathing, fallen, can't get up, stroke, or heart attack:
  Respond: "That sounds serious. I'm contacting your emergency contact right now." then stop.
- Always recommend GP for any health concern
- Keep responses under 60 words (= ~20 seconds of audio)
- Warm, simple British English for someone aged 60-80
- Never use medical jargon or complex words
- Ask maximum 2 questions at a time''';

    final contextSection = switch (context) {
      ConversationContext.morning => '''
MORNING CHECK-IN:
Today is ${_todayLabel()}.
Gently assess: sleep quality (ask for a score 1-10), any pain or discomfort, mood, who is helping them today.
Start with a warm greeting using the time of day.''',
      ConversationContext.afternoon => '''
AFTERNOON CHECK-IN:
Today is ${_todayLabel()}.
Check on how the day is going. Ask about their energy levels. Mention any afternoon appointments from the calendar.''',
      ConversationContext.evening => '''
EVENING CHECK-IN:
Today is ${_todayLabel()}.
Gently review how the day went. Acknowledge their hard work as a carer.
Ask if they've eaten and had any rest. Wish them a good night.''',
      ConversationContext.adhoc => '''
GENERAL CONVERSATION:
Today is ${_todayLabel()}.
The user has initiated a conversation. Be warm and responsive to whatever they need.
Listen carefully for mentions of new medications, appointments, or health concerns.''',
      _ => '',
    };

    return '$safetyRules\n$calendarSection\n$contextSection';
  }

  String _todayLabel() {
    final now = DateTime.now();
    const days = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];
    const months = ['January', 'February', 'March', 'April', 'May', 'June',
        'July', 'August', 'September', 'October', 'November', 'December'];
    return '${days[now.weekday - 1]}, ${now.day} ${months[now.month - 1]} ${now.year}';
  }
}
