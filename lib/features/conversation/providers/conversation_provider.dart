import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
// ignore_for_file: cancel_subscriptions
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:just_audio/just_audio.dart';
import 'package:audio_session/audio_session.dart';
import 'package:uuid/uuid.dart';
import '../../../core/constants/app_constants.dart';
import '../../../models/conversation_message.dart';
import '../../../models/check_in_session.dart';
import '../../../models/medication.dart';
import '../../../models/appointment.dart';
import '../../../services/speech_service.dart';
import '../../../services/ai_service.dart';
import '../../../services/alarm_intent_extractor.dart';
import '../../../services/intent_classifier.dart';
import '../../../services/scoring_agent.dart';
import '../../../services/burden_alarm_service.dart';
import '../../../services/calendar_service.dart';
import '../../../services/recent_context_service.dart';
import '../../../services/reminder_service.dart';
import '../../../services/supabase_service.dart';
import '../../../core/di/providers.dart' show VoiceOption;

enum ConversationTurnState {
  idle,
  listening,
  processing,
  speaking,
  finished,
  error,
}

class ConversationState {
  final ConversationTurnState turnState;
  final List<ConversationMessage> messages;
  final bool isSessionActive;
  final String? sessionId;
  final String? errorMessage;
  final double micAmplitude;
  final DateTime? sessionStartedAt;

  /// Reminder Kera thinks the carer just asked for, awaiting explicit
  /// on-screen confirmation. The UI surfaces this as a card the carer must
  /// tap to accept — never set silently.
  final AlarmIntent? pendingReminderIntent;

  /// Brief confirmation banner after a reminder was scheduled. Auto-clears.
  final String? lastReminderConfirmation;

  /// Classified mode of a [ConversationContext.companion] session. Null
  /// before the first carer turn has been classified, and stays null for
  /// scheduled morning/afternoon/evening calls (their tone is set by the
  /// context itself, not by classification).
  final SessionIntent? mode;

  const ConversationState({
    this.turnState = ConversationTurnState.idle,
    this.messages = const [],
    this.isSessionActive = false,
    this.sessionId,
    this.errorMessage,
    this.micAmplitude = 0.0,
    this.sessionStartedAt,
    this.pendingReminderIntent,
    this.lastReminderConfirmation,
    this.mode,
  });

  ConversationState copyWith({
    ConversationTurnState? turnState,
    List<ConversationMessage>? messages,
    bool? isSessionActive,
    String? sessionId,
    String? errorMessage,
    double? micAmplitude,
    DateTime? sessionStartedAt,
    AlarmIntent? pendingReminderIntent,
    bool clearPendingReminder = false,
    String? lastReminderConfirmation,
    bool clearReminderConfirmation = false,
    SessionIntent? mode,
  }) {
    return ConversationState(
      turnState: turnState ?? this.turnState,
      messages: messages ?? this.messages,
      isSessionActive: isSessionActive ?? this.isSessionActive,
      sessionId: sessionId ?? this.sessionId,
      errorMessage: errorMessage,
      micAmplitude: micAmplitude ?? this.micAmplitude,
      sessionStartedAt: sessionStartedAt ?? this.sessionStartedAt,
      pendingReminderIntent: clearPendingReminder
          ? null
          : (pendingReminderIntent ?? this.pendingReminderIntent),
      lastReminderConfirmation: clearReminderConfirmation
          ? null
          : (lastReminderConfirmation ?? this.lastReminderConfirmation),
      mode: mode ?? this.mode,
    );
  }
}

class ConversationNotifier extends StateNotifier<ConversationState> {
  final SpeechService _speech;
  final AiService _ai;
  final ScoringAgent _scoringAgent;
  final RecentContextService _recentContext;
  final CalendarService _calendar;
  final SupabaseService _supabase;
  final BurdenAlarmService? _burdenAlarm;
  final AlarmIntentExtractor _alarmIntentExtractor;
  final IntentClassifier _intentClassifier;
  final ReminderService _reminderService;
  final void Function()? _onReminderScheduled;
  final ConversationContext _context;
  VoiceOption? _voiceOption;
  bool _classifying = false;

  final AudioRecorder _recorder = AudioRecorder();
  final AudioPlayer _player = AudioPlayer();
  final _uuid = const Uuid();

  StreamSubscription<Amplitude>? _amplitudeSub;
  Timer? _silenceTimer;
  Timer? _maxRecordingTimer;
  bool _isRecording = false;
  String? _calendarContext;
  String? _recentContextSnippet;
  String? _currentAudioPath;

  ConversationNotifier({
    required SpeechService speech,
    required AiService ai,
    required ScoringAgent scoringAgent,
    required RecentContextService recentContext,
    required CalendarService calendar,
    required SupabaseService supabase,
    required AlarmIntentExtractor alarmIntentExtractor,
    required IntentClassifier intentClassifier,
    required ReminderService reminderService,
    required ConversationContext context,
    BurdenAlarmService? burdenAlarm,
    void Function()? onReminderScheduled,
    VoiceOption? voiceOption,
  })  : _speech = speech,
        _ai = ai,
        _scoringAgent = scoringAgent,
        _recentContext = recentContext,
        _calendar = calendar,
        _supabase = supabase,
        _burdenAlarm = burdenAlarm,
        _alarmIntentExtractor = alarmIntentExtractor,
        _intentClassifier = intentClassifier,
        _reminderService = reminderService,
        _onReminderScheduled = onReminderScheduled,
        _context = context,
        _voiceOption = voiceOption,
        super(const ConversationState());

  void updateVoice(VoiceOption option) => _voiceOption = option;

  // ─── Session Control ────────────────────────────────────────────────────

  Future<void> startSession(String userId) async {
    final now = DateTime.now();
    state = state.copyWith(
      isSessionActive: true,
      messages: [],
      turnState: ConversationTurnState.idle,
      sessionStartedAt: now,
    );

    if (await _calendar.hasPermission()) {
      final events = await _calendar.getUpcomingEvents();
      _calendarContext = _calendar.formatEventsForLLM(events);
    }

    // Build the recent-context snippet once per session. Privacy-minimised
    // (band-level summaries, no verbatim transcript text) and ephemeral —
    // not persisted; rebuilt fresh next session from already-stored data.
    _recentContextSnippet = await _recentContext.build();

    if (userId.isNotEmpty && userId != 'demo') {
      final dbContext = _toSessionContext(_context);
      final sessionId = await _supabase.createSession(CheckInSession(
        id: '',
        userId: userId,
        context: dbContext,
        startedAt: now,
      ));
      state = state.copyWith(sessionId: sessionId);
    }

    await _sendKeraGreeting();
    await _startListening();
  }

  Future<void> endSession() async {
    await _stopListening();
    await _player.stop();
    state = state.copyWith(
      isSessionActive: false,
      turnState: ConversationTurnState.finished,
    );

    if (state.sessionId != null && state.messages.isNotEmpty) {
      await _finalizeSession();
    }
  }

  // ─── Conversation Loop ──────────────────────────────────────────────────

  Future<void> _sendKeraGreeting() async {
    state = state.copyWith(turnState: ConversationTurnState.processing);
    final greetingPrompt = _context == ConversationContext.companion
        ? 'They have just tapped the orb. Open with the warm, open question '
            'from your prompt — "Hello, what\'s on your mind?" — and nothing '
            'else. No follow-up question. Under 12 words.'
        : 'Start with a warm ${_context.name} greeting. Keep it under 25 words.';
    try {
      final greeting = await _ai.chat(
        history: [],
        userMessage: greetingPrompt,
        context: _context,
        calendarContext: _calendarContext,
        recentContext: _recentContextSnippet,
      );
      await _playAndAddMessage(greeting, role: MessageRole.assistant);
    } catch (_) {}
  }

  Future<void> _startListening() async {
    if (!state.isSessionActive) return;
    try {
      if (!await _recorder.hasPermission()) {
        state = state.copyWith(
          turnState: ConversationTurnState.error,
          errorMessage: 'Microphone permission is required before Kera can listen.',
        );
        return;
      }

      state = state.copyWith(
        turnState: ConversationTurnState.listening,
        errorMessage: null,
      );
      _isRecording = true;
      _silenceTimer?.cancel();

      final session = await AudioSession.instance;
      await session.configure(const AudioSessionConfiguration(
        avAudioSessionCategory: AVAudioSessionCategory.playAndRecord,
        avAudioSessionCategoryOptions: AVAudioSessionCategoryOptions.defaultToSpeaker,
        avAudioSessionMode: AVAudioSessionMode.spokenAudio,
        avAudioSessionRouteSharingPolicy: AVAudioSessionRouteSharingPolicy.defaultPolicy,
        avAudioSessionSetActiveOptions: AVAudioSessionSetActiveOptions.none,
        androidAudioAttributes: AndroidAudioAttributes(
          contentType: AndroidAudioContentType.speech,
          usage: AndroidAudioUsage.voiceCommunication,
        ),
        androidAudioFocusGainType: AndroidAudioFocusGainType.gain,
        androidWillPauseWhenDucked: true,
      ));
      await session.setActive(true);

      final dir = await getTemporaryDirectory();
      final audioPath = '${dir.path}/cura_${_uuid.v4()}.wav';
      _currentAudioPath = audioPath;

      await _recorder.start(
        const RecordConfig(
          encoder: AudioEncoder.wav,
          sampleRate: AppConstants.audioSampleRate,
          numChannels: 1,
        ),
        path: audioPath,
      );

      _amplitudeSub = _recorder
          .onAmplitudeChanged(const Duration(milliseconds: 100))
          .listen((amp) {
        final normalised = ((amp.current + 60) / 60).clamp(0.0, 1.0);
        state = state.copyWith(micAmplitude: normalised);

        final isSilent = amp.current < AppConstants.silenceThresholdDb;

        if (isSilent) {
          if (_silenceTimer == null) {
            _silenceTimer = Timer(
              Duration(milliseconds: AppConstants.silenceDurationMs),
              () => _onSilenceDetected(audioPath),
            );
          }
        } else {
          _silenceTimer?.cancel();
          _silenceTimer = null;
        }
      });

      _maxRecordingTimer?.cancel();
      _maxRecordingTimer = Timer(
        const Duration(seconds: 30),
        () => finishListeningTurn(),
      );
    } catch (e) {
      state = state.copyWith(
        turnState: ConversationTurnState.error,
        errorMessage: 'Unable to start the microphone. Please check permissions and try again.',
        micAmplitude: 0.0,
      );
    }
  }

  Future<void> _onSilenceDetected(String audioPath) async {
    if (!_isRecording || !state.isSessionActive) return;
    _isRecording = false;
    _silenceTimer = null;
    _maxRecordingTimer?.cancel();
    _maxRecordingTimer = null;
    _currentAudioPath = null;

    await _recorder.stop();
    await _amplitudeSub?.cancel();
    await Future.delayed(const Duration(milliseconds: 300));
    state = state.copyWith(
      turnState: ConversationTurnState.processing,
      micAmplitude: 0.0,
    );

    try {
      final transcript = await _speech.transcribeAudio(audioPath);
      try { File(audioPath).deleteSync(); } catch (_) {}

      if (transcript.trim().isEmpty) {
        state = state.copyWith(
          errorMessage: 'I did not catch that. Try again, then tap the orb when you finish speaking.',
          turnState: ConversationTurnState.idle,
        );
        if (state.isSessionActive) await _startListening();
        return;
      }

      final userMsg = ConversationMessage(
        role: MessageRole.user,
        content: transcript,
        timestamp: DateTime.now(),
      );
      state = state.copyWith(messages: [...state.messages, userMsg]);

      // Classify the carer's first turn so Kera's reply can already be in
      // the right tone (rather than only shifting from turn 2 onward).
      // Only matters for companion sessions; scheduled calls keep their
      // time-of-day tone and skip classification.
      await _maybeClassifyMode();

      final history = state.messages.sublist(0, state.messages.length - 1);
      final reply = await _ai.chat(
        history: history,
        userMessage: transcript,
        context: _context,
        calendarContext: _calendarContext,
        recentContext: _recentContextSnippet,
        mode: state.mode,
        toolExecutor: (name, args) async {
          if (name == 'create_calendar_event') {
            final event = CalendarEvent(
              title: args['title'] as String,
              start: DateTime.parse(args['start_datetime'] as String),
              end: args['end_datetime'] != null
                  ? DateTime.parse(args['end_datetime'] as String)
                  : null,
              location: args['location'] as String?,
            );
            final id = await _calendar.createEvent(event);
            return id != null
                ? '{"success": true}'
                : '{"success": false, "error": "Could not save to calendar"}';
          }
          return '{"error": "unknown tool"}';
        },
      );
      await _playAndAddMessage(reply, role: MessageRole.assistant);

      // Run reminder-intent extraction in the background after each turn so a
      // missed-or-slow extractor never blocks the listening cycle. The card
      // shows up under the orb once the result lands.
      unawaited(_maybeDetectReminderIntent());

      if (state.isSessionActive) await _startListening();
    } catch (e) {
      state = state.copyWith(
        turnState: ConversationTurnState.error,
        errorMessage: 'Sorry, I had trouble hearing that. Try again, then tap the orb when you finish speaking.',
      );
      await Future.delayed(const Duration(seconds: 2));
      if (state.isSessionActive) await _startListening();
    }
  }

  Future<void> _playAndAddMessage(String text, {required MessageRole role}) async {
    final stripped = text
        .replaceAll(RegExp(r'\[.*?\]'), '')
        .replaceAll(RegExp(r'\s{2,}'), ' ')
        .trim();
    final displayText = stripped.isNotEmpty ? stripped : text.trim();
    final msg = ConversationMessage(
      role: role,
      content: displayText,
      timestamp: DateTime.now(),
    );
    state = state.copyWith(
      messages: [...state.messages, msg],
      turnState: ConversationTurnState.speaking,
    );

    if (role == MessageRole.assistant) {
      try {
        final voice = _voiceOption;
        final audioBytes = await _speech.synthesizeTTS(
          text,
          voice: voice?.ttsVoice,
        );

        if (audioBytes.isNotEmpty) {
          final dir = await getTemporaryDirectory();
          final path = '${dir.path}/cura_tts_${_uuid.v4()}.mp3';
          await File(path).writeAsBytes(audioBytes);
          await _player.setFilePath(path);

          final completer = Completer<void>();
          StreamSubscription? sub;
          sub = _player.processingStateStream.listen((s) {
            if (s == ProcessingState.completed && !completer.isCompleted) {
              completer.complete();
              sub?.cancel();
            }
          });
          await _player.play();
          await completer.future
              .timeout(const Duration(seconds: 30), onTimeout: () { sub?.cancel(); });
          await _player.stop();
          try { File(path).deleteSync(); } catch (_) {}
          await Future.delayed(const Duration(milliseconds: 600));
        }
      } catch (e) {
        debugPrint('TTS error: $e');
      }
    }
  }

  Future<void> _stopListening() async {
    _silenceTimer?.cancel();
    _maxRecordingTimer?.cancel();
    await _amplitudeSub?.cancel();
    _isRecording = false;
    _currentAudioPath = null;
    if (await _recorder.isRecording()) await _recorder.stop();
  }

  Future<void> finishListeningTurn() async {
    final audioPath = _currentAudioPath;
    if (!_isRecording || audioPath == null) return;
    _silenceTimer?.cancel();
    await _onSilenceDetected(audioPath);
  }

  // ─── Mode Classification ────────────────────────────────────────────────

  /// Runs the [IntentClassifier] on the carer's first turn so Kera's reply
  /// can use the matching tone block from the system prompt. Only meaningful
  /// for [ConversationContext.companion] sessions — for scheduled calls the
  /// time-of-day context already chooses the tone, and we keep [state.mode]
  /// null on those so [_finalizeSession] still scores them as check-ins.
  ///
  /// Awaited (not background) on purpose: the LLM latency is small and we
  /// want the very first reply to already be in the right register, rather
  /// than feeling generic until turn 2.
  Future<void> _maybeClassifyMode() async {
    if (_context != ConversationContext.companion) return;
    if (state.mode != null) return;
    if (_classifying) return;
    _classifying = true;
    try {
      final mode = await _intentClassifier.classify(state.messages);
      if (!state.isSessionActive) return;
      state = state.copyWith(mode: mode);
    } catch (e) {
      debugPrint('IntentClassifier error: $e');
    } finally {
      _classifying = false;
    }
  }

  // ─── Reminder Intent ──────────────────────────────────────────────────────

  /// Runs the reminder-intent extractor over the recent transcript. If a
  /// high-confidence intent comes back, surfaces it as `pendingReminderIntent`
  /// — the UI must show a card the carer explicitly accepts before
  /// [confirmPendingReminder] is called. Never schedules silently.
  Future<void> _maybeDetectReminderIntent() async {
    if (state.pendingReminderIntent != null) return; // one at a time
    try {
      final intent = await _alarmIntentExtractor.extract(state.messages);
      if (intent == null) return;
      if (!state.isSessionActive) return;
      state = state.copyWith(pendingReminderIntent: intent);
    } catch (e) {
      debugPrint('Reminder intent detection error: $e');
    }
  }

  /// Carer tapped "Set this reminder" in the confirmation card. Schedule it
  /// and show a brief "✓ Set" banner.
  Future<void> confirmPendingReminder() async {
    final intent = state.pendingReminderIntent;
    if (intent == null) return;

    final userId = _supabase.currentUserId ?? '';
    if (userId.isEmpty) {
      state = state.copyWith(
        clearPendingReminder: true,
        lastReminderConfirmation:
            "Couldn't set the reminder — please try once you're signed in.",
      );
      return;
    }

    try {
      final reminder = await _reminderService.schedule(
        userId: userId,
        kind: intent.kind,
        label: intent.label,
        hour: intent.hour,
        minute: intent.minute,
        date: intent.date,
        recurrence: intent.recurrence,
        sourceSessionId: state.sessionId,
      );
      if (reminder != null) {
        _onReminderScheduled?.call();
        state = state.copyWith(
          clearPendingReminder: true,
          lastReminderConfirmation: 'Reminder set · ${reminder.summary()}',
        );
      } else {
        state = state.copyWith(
          clearPendingReminder: true,
          lastReminderConfirmation:
              "Couldn't save that reminder. You can try again.",
        );
      }
    } catch (e) {
      debugPrint('confirmPendingReminder error: $e');
      state = state.copyWith(
        clearPendingReminder: true,
        lastReminderConfirmation:
            "Couldn't save that reminder. You can try again.",
      );
    }
  }

  /// Carer tapped "Not now". Drop the candidate without scheduling.
  void dismissPendingReminder() {
    if (state.pendingReminderIntent == null) return;
    state = state.copyWith(clearPendingReminder: true);
  }

  /// Lets the screen clear the green "Reminder set" banner once it fades out.
  void clearReminderConfirmation() {
    if (state.lastReminderConfirmation == null) return;
    state = state.copyWith(clearReminderConfirmation: true);
  }

  // ─── Session Finalisation ─────────────────────────────────────────────────

  Future<void> _finalizeSession() async {
    if (state.sessionId == null || state.messages.isEmpty) return;

    final transcript = state.messages.map((m) => m.toJson()).toList();
    final fullText =
        state.messages.map((m) => '${m.role.name}: ${m.content}').join('\n');

    // Chat-mode companion sessions skip scoring, structured extraction, and
    // burden re-evaluation. The carer just wanted company — running an
    // extraction pass over a story about their grandson would be both wrong
    // and a privacy creep. We still persist the transcript for the carer's
    // own record.
    if (state.mode == SessionIntent.chat) {
      await _supabase.finalizeSession(
        sessionId: state.sessionId!,
        transcript: transcript,
        startedAt: state.sessionStartedAt ?? DateTime.now(),
        endedAt: DateTime.now(),
      );
      return;
    }

    final scoring = await _scoringAgent.score(transcript: fullText);
    if (scoring.coverageGaps.isNotEmpty) {
      debugPrint('[ScoringAgent] coverage gaps: ${scoring.coverageGaps}');
    }
    if (scoring.critiqueNotes.isNotEmpty) {
      debugPrint('[ScoringAgent] critique notes: ${scoring.critiqueNotes}');
    }
    debugPrint('[ScoringAgent] trace: ${scoring.trace}');
    final extracted = scoring.toExtractedData();

    await _supabase.finalizeSession(
      sessionId: state.sessionId!,
      transcript: transcript,
      startedAt: state.sessionStartedAt ?? DateTime.now(),
      endedAt: DateTime.now(),
      sleepScore: extracted.sleepScore,
      painScore: extracted.painScore,
      moodScore: extracted.moodScore,
      painLocation: extracted.painLocation,
      dayHeaviness: extracted.dayHeaviness,
    );

    final userId = _supabase.currentUserId ?? '';

    for (final med in extracted.medications) {
      await _supabase.saveMedication(Medication(
        id: _uuid.v4(),
        userId: userId,
        name: med['name'] ?? '',
        dosage: med['dosage'],
        frequency: med['frequency'],
        sourceSessionId: state.sessionId,
        createdAt: DateTime.now(),
      ));
    }

    for (final appt in extracted.appointments) {
      DateTime? dt;
      try {
        if (appt['date'] != null) {
          dt = DateTime.parse('${appt['date']}T${appt['time'] ?? '00:00'}');
        }
      } catch (_) {}

      final appointment = Appointment(
        id: _uuid.v4(),
        userId: userId,
        title: appt['title'] ?? 'Appointment',
        provider: appt['provider'],
        appointmentDateTime: dt,
        location: appt['location'],
        sourceSessionId: state.sessionId,
        createdAt: DateTime.now(),
      );
      await _supabase.saveAppointment(appointment);

      if (dt != null && await _calendar.hasPermission()) {
        await _calendar.createEvent(CalendarEvent(
          title: appointment.title,
          start: dt,
          location: appointment.location,
          notes: 'Added by Kera',
        ));
      }
    }

    // Re-evaluate burden with the freshly-saved scores so a session that pushed
    // the carer over threshold triggers the alarm immediately.
    final alarm = _burdenAlarm;
    if (alarm != null) {
      unawaited(alarm.evaluateAndNotify());
    }
  }

  SessionContext _toSessionContext(ConversationContext c) {
    switch (c) {
      case ConversationContext.morning:
        return SessionContext.morning;
      case ConversationContext.afternoon:
        return SessionContext.afternoon;
      case ConversationContext.evening:
        return SessionContext.evening;
      default:
        return SessionContext.adhoc;
    }
  }

  @override
  void dispose() {
    _amplitudeSub?.cancel();
    _silenceTimer?.cancel();
    _maxRecordingTimer?.cancel();
    _recorder.dispose();
    _player.dispose();
    _speech.dispose();
    super.dispose();
  }
}
