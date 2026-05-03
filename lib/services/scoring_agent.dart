import 'dart:convert';

import 'package:logger/logger.dart';

import 'ai_service.dart';

/// How much of a score we trust.
///
/// `high` — explicit, unambiguous evidence quoted from the carer.
/// `medium` — clear qualitative cue but some interpretation.
/// `low` — weak/indirect signal; treat with suspicion.
/// `none` — topic wasn't discussed, or evidence applied to the cared-for
///          person rather than the carer.
enum ScoreConfidence { none, low, medium, high }

extension ScoreConfidenceX on ScoreConfidence {
  bool get isReliable =>
      this == ScoreConfidence.high || this == ScoreConfidence.medium;
  String get label {
    switch (this) {
      case ScoreConfidence.none:
        return 'none';
      case ScoreConfidence.low:
        return 'low';
      case ScoreConfidence.medium:
        return 'medium';
      case ScoreConfidence.high:
        return 'high';
    }
  }

  static ScoreConfidence parse(String? raw) {
    switch ((raw ?? '').toLowerCase().trim()) {
      case 'high':
        return ScoreConfidence.high;
      case 'medium':
      case 'med':
        return ScoreConfidence.medium;
      case 'low':
        return ScoreConfidence.low;
      default:
        return ScoreConfidence.none;
    }
  }
}

/// One scored field plus the evidence and reasoning that produced it.
class ScoredField<T> {
  final T? value;
  final ScoreConfidence confidence;
  final String? evidence;
  final String? reasoning;

  const ScoredField({
    this.value,
    this.confidence = ScoreConfidence.none,
    this.evidence,
    this.reasoning,
  });

  Map<String, dynamic> toJson() => {
        'value': value,
        'confidence': confidence.label,
        if (evidence != null) 'evidence': evidence,
        if (reasoning != null) 'reasoning': reasoning,
      };
}

/// The agent's complete output for one session.
class AgentScoring {
  final ScoredField<int> sleep;
  final ScoredField<int> pain;
  final ScoredField<int> mood;
  final ScoredField<int> dayHeaviness;
  final ScoredField<String> painLocation;
  final List<Map<String, String>> medications;
  final List<Map<String, String>> appointments;

  /// Dimensions the analyser believed weren't really discussed in this
  /// session. UI / next check-in can use this to know what to ask about.
  final List<String> coverageGaps;

  /// Notes the critique pass produced — typically subject-confusion or
  /// scale-inversion catches. Helpful when auditing wrong scores.
  final List<String> critiqueNotes;

  /// Full per-step audit trail. Logged, not shown in-app.
  final List<Map<String, dynamic>> trace;

  const AgentScoring({
    this.sleep = const ScoredField<int>(),
    this.pain = const ScoredField<int>(),
    this.mood = const ScoredField<int>(),
    this.dayHeaviness = const ScoredField<int>(),
    this.painLocation = const ScoredField<String>(),
    this.medications = const [],
    this.appointments = const [],
    this.coverageGaps = const [],
    this.critiqueNotes = const [],
    this.trace = const [],
  });

  /// Maps to the legacy [ExtractedData] shape so existing call sites can swap
  /// in without a rewrite. Low/none-confidence scores are dropped on the
  /// floor — they don't deserve to drive the burden index.
  ExtractedData toExtractedData({bool gateOnConfidence = true}) {
    int? gated(ScoredField<int> f) {
      if (!gateOnConfidence) return f.value;
      return f.confidence.isReliable ? f.value : null;
    }

    String? gatedString(ScoredField<String> f) {
      if (!gateOnConfidence) return f.value;
      return f.confidence.isReliable ? f.value : null;
    }

    return ExtractedData(
      medications: medications,
      appointments: appointments,
      sleepScore: gated(sleep),
      painScore: gated(pain),
      moodScore: gated(mood),
      painLocation: gatedString(painLocation),
      dayHeaviness: gated(dayHeaviness),
    );
  }
}

/// Multi-step scoring chain that replaces the one-shot extractor.
///
/// Three model passes per session:
///
///  1. **Analysis** — identifies the carer vs cared-for, scores each
///     dimension with quoted evidence and a confidence label.
///  2. **Critique** — re-reads the transcript against the analysis and
///     flags subject confusion, scale inversions, or unsupported numbers.
///     Produces a corrected scoring.
///  3. **Items** — extracts medications and appointments. Independent of
///     the score chain; failures here don't affect scores.
///
/// Each prompt below is a `static const` string so they can be tuned in one
/// place without restructuring the agent.
class ScoringAgent {
  final AiService _ai;
  final Logger _log = Logger();

  ScoringAgent(this._ai);

  Future<AgentScoring> score({required String transcript}) async {
    if (transcript.trim().isEmpty) return const AgentScoring();

    final trace = <Map<String, dynamic>>[];

    final analysis = await _safe(
      'analysis',
      trace,
      () => _runAnalysis(transcript),
      fallback: _emptyAnalysis,
    );

    final critique = await _safe(
      'critique',
      trace,
      () => _runCritique(transcript, analysis),
      fallback: () => analysis,
    );

    final items = await _safe(
      'items',
      trace,
      () => _runItems(transcript),
      fallback: () => const _ItemsResult(medications: [], appointments: []),
    );

    final merged = _merge(critique, items, trace);
    return merged;
  }

  // ─── Pass 1: Analysis ─────────────────────────────────────────────────────

  static const _analysisPrompt = '''
You are the scoring analyst for Cura, a UK companion app for unpaid elderly
carers. You are reading a transcript of one check-in conversation between
the carer (USER) and Kera (ASSISTANT).

Your job: produce a structured scoring of the CARER'S OWN wellbeing. The
carer often talks about the person they care for. Those mentions MUST NOT
be scored as the carer's own state. Only score what the carer reports
about themselves.

Score four dimensions on 0–10:
  - sleep   (10 = excellent, 0 = no sleep / awful)
  - pain    (10 = NO pain, 0 = severe pain)        ← inverted on purpose
  - mood    (10 = great, 0 = wretched)
  - dayHeaviness (1 = light day, 10 = crushing)    ← only set in evening sessions

Also extract painLocation if the carer described where THEIR pain was.

Calibration mapping (rough — adjust for nuance and British understatement):
  Sleep   "slept well / fine"        → 7-8
          "alright but woke once"    → 6
          "broken / disturbed / up half the night" → 3-4
          "barely slept / awful"     → 1-2
  Pain    "no pain / fine"           → 10
          "twinge / a bit stiff"     → 7
          "playing up / sore / six"  → 5
          "agony / can't move"       → 1
  Mood    "good / cheerful"          → 8
          "okay / fine / grand"      → 6
          "flat / down / a bit low"  → 4
          "wretched / despairing"    → 2
  Heaviness  "easy / quiet day"      → 2-3
             "normal / okay"         → 5
             "long / tough / wearing"→ 7-8
             "shattered / awful / I'm done" → 9-10

If the carer gave an explicit number, use it directly.

Confidence labels:
  high    — explicit, unambiguous evidence quoted from the carer.
  medium  — clear qualitative cue, modest interpretation.
  low     — weak or indirect signal; you would not be sure on re-read.
  none    — topic not discussed, or evidence is about the cared-for person.

Return ONLY valid JSON, no prose, in this exact shape:

{
  "subjects": {
    "carer_name": "...",         // best guess from transcript, or null
    "cared_for": ["..."]         // names mentioned as cared-for, may be empty
  },
  "sleep":         { "value": 0-10 or null, "confidence": "high|medium|low|none", "evidence": "<quote from carer>", "reasoning": "<one short sentence>" },
  "pain":          { "value": 0-10 or null, "confidence": "...", "evidence": "...", "reasoning": "..." },
  "mood":          { "value": 0-10 or null, "confidence": "...", "evidence": "...", "reasoning": "..." },
  "dayHeaviness":  { "value": 1-10 or null, "confidence": "...", "evidence": "...", "reasoning": "..." },
  "painLocation":  { "value": "..." or null, "confidence": "...", "evidence": "...", "reasoning": "..." },
  "coverageGaps":  ["sleep","pain",...]   // dimensions that were not really raised
}

Rules:
- If the only evidence is about the cared-for person (e.g. "Jim's back is
  sore"), the carer's pain stays null with confidence "none".
- Do not infer a number from silence. If the carer didn't speak about a
  dimension, return null + "none" and add it to coverageGaps.
- "evidence" must be an actual phrase that appeared in the transcript, or
  null if confidence is "none".

TRANSCRIPT:
%TRANSCRIPT%
''';

  Future<_AnalysisResult> _runAnalysis(String transcript) async {
    final prompt = _analysisPrompt.replaceFirst('%TRANSCRIPT%', transcript);
    final raw = await _ai.completeRaw(prompt, maxTokens: 1200);
    return _AnalysisResult.fromJson(_parseJson(raw));
  }

  // ─── Pass 2: Critique ─────────────────────────────────────────────────────

  static const _critiquePrompt = '''
You are the critique reviewer for Cura's scoring chain. A first-pass
analyst has produced a scoring of one carer check-in. Your job is to
catch errors before the scores feed into the carer's burden index.

Review for:
  1. SUBJECT CONFUSION — is any score actually about the cared-for person,
     not the carer? If so, set the score to null and confidence "none".
  2. SCALE INVERSION — pain is INVERTED (10 = no pain). Did the analyst
     flip it? Symptom: high pain words ("agony", "playing up") paired
     with a high score, or low pain words paired with a low score.
  3. UNSUPPORTED NUMBERS — does the cited evidence actually justify the
     value? If the evidence is "fine" but the score is 3, that's wrong.
  4. CONFIDENCE INFLATION — was confidence set to "high" without an
     explicit phrase or number from the carer? Downgrade if so.
  5. COVERAGE — does the analyst's coverageGaps list match reality? Add
     missed gaps; remove gaps that were actually discussed.

Return ONLY valid JSON, in the SAME shape as the analyst's output (the
five scored fields, painLocation, coverageGaps, plus a "critiqueNotes"
array of short strings explaining each correction you made). If a field
was correct, copy it through unchanged.

Add a top-level field "subjects" copied through from the analyst.

ORIGINAL TRANSCRIPT:
%TRANSCRIPT%

ANALYST'S DRAFT (JSON):
%DRAFT%
''';

  Future<_AnalysisResult> _runCritique(
    String transcript,
    _AnalysisResult analysis,
  ) async {
    final prompt = _critiquePrompt
        .replaceFirst('%TRANSCRIPT%', transcript)
        .replaceFirst('%DRAFT%', jsonEncode(analysis.toJson()));
    final raw = await _ai.completeRaw(prompt, maxTokens: 1200);
    return _AnalysisResult.fromJson(_parseJson(raw));
  }

  // ─── Pass 3: Items ────────────────────────────────────────────────────────

  static const _itemsPrompt = '''
Extract any medications and appointments mentioned in this carer check-in.
Today is %TODAY%. Resolve relative dates ("Thursday", "next week") to
absolute YYYY-MM-DD.

Include items whether they relate to the carer or the cared-for person —
both kinds belong in the schedule.

Return ONLY valid JSON:

{
  "medications": [
    {"name": "...", "dosage": "...", "frequency": "..."}
  ],
  "appointments": [
    {"title": "...", "provider": "...", "date": "YYYY-MM-DD",
     "time": "HH:MM", "location": "..."}
  ]
}

Rules:
- Only include items the carer actually mentioned. Do not invent.
- Omit a field within an item rather than guessing — empty string is fine.

TRANSCRIPT:
%TRANSCRIPT%
''';

  Future<_ItemsResult> _runItems(String transcript) async {
    final today = DateTime.now().toIso8601String().substring(0, 10);
    final prompt = _itemsPrompt
        .replaceFirst('%TODAY%', today)
        .replaceFirst('%TRANSCRIPT%', transcript);
    final raw = await _ai.completeRaw(prompt, maxTokens: 800);
    return _ItemsResult.fromJson(_parseJson(raw));
  }

  // ─── Plumbing ─────────────────────────────────────────────────────────────

  AgentScoring _merge(
    _AnalysisResult scoring,
    _ItemsResult items,
    List<Map<String, dynamic>> trace,
  ) {
    return AgentScoring(
      sleep: scoring.sleep,
      pain: scoring.pain,
      mood: scoring.mood,
      dayHeaviness: scoring.dayHeaviness,
      painLocation: scoring.painLocation,
      medications: items.medications,
      appointments: items.appointments,
      coverageGaps: scoring.coverageGaps,
      critiqueNotes: scoring.critiqueNotes,
      trace: trace,
    );
  }

  Future<T> _safe<T>(
    String stepName,
    List<Map<String, dynamic>> trace,
    Future<T> Function() body, {
    required T Function() fallback,
  }) async {
    final started = DateTime.now();
    try {
      final result = await body();
      trace.add({
        'step': stepName,
        'ok': true,
        'ms': DateTime.now().difference(started).inMilliseconds,
      });
      return result;
    } catch (e) {
      _log.e('ScoringAgent step "$stepName" failed: $e');
      trace.add({
        'step': stepName,
        'ok': false,
        'error': e.toString(),
        'ms': DateTime.now().difference(started).inMilliseconds,
      });
      return fallback();
    }
  }

  _AnalysisResult _emptyAnalysis() => _AnalysisResult(
        sleep: const ScoredField<int>(),
        pain: const ScoredField<int>(),
        mood: const ScoredField<int>(),
        dayHeaviness: const ScoredField<int>(),
        painLocation: const ScoredField<String>(),
        coverageGaps: const ['sleep', 'pain', 'mood'],
        critiqueNotes: const ['analysis pass failed; defaulted to empty'],
      );

  Map<String, dynamic> _parseJson(String raw) {
    final cleaned = raw.replaceAll(RegExp(r'```json?\s*|\s*```'), '').trim();
    final obj = jsonDecode(cleaned);
    if (obj is! Map<String, dynamic>) {
      throw FormatException('Expected JSON object, got ${obj.runtimeType}');
    }
    return obj;
  }
}

// ─── Internal result types ──────────────────────────────────────────────────

class _AnalysisResult {
  final ScoredField<int> sleep;
  final ScoredField<int> pain;
  final ScoredField<int> mood;
  final ScoredField<int> dayHeaviness;
  final ScoredField<String> painLocation;
  final List<String> coverageGaps;
  final List<String> critiqueNotes;

  const _AnalysisResult({
    this.sleep = const ScoredField<int>(),
    this.pain = const ScoredField<int>(),
    this.mood = const ScoredField<int>(),
    this.dayHeaviness = const ScoredField<int>(),
    this.painLocation = const ScoredField<String>(),
    this.coverageGaps = const [],
    this.critiqueNotes = const [],
  });

  factory _AnalysisResult.fromJson(Map<String, dynamic> json) {
    return _AnalysisResult(
      sleep: _intField(json['sleep']),
      pain: _intField(json['pain']),
      mood: _intField(json['mood']),
      dayHeaviness: _intField(json['dayHeaviness']),
      painLocation: _stringField(json['painLocation']),
      coverageGaps: (json['coverageGaps'] as List<dynamic>?)
              ?.whereType<String>()
              .toList() ??
          const [],
      critiqueNotes: (json['critiqueNotes'] as List<dynamic>?)
              ?.whereType<String>()
              .toList() ??
          const [],
    );
  }

  Map<String, dynamic> toJson() => {
        'sleep': sleep.toJson(),
        'pain': pain.toJson(),
        'mood': mood.toJson(),
        'dayHeaviness': dayHeaviness.toJson(),
        'painLocation': painLocation.toJson(),
        'coverageGaps': coverageGaps,
        'critiqueNotes': critiqueNotes,
      };

  static ScoredField<int> _intField(dynamic raw) {
    if (raw is! Map) return const ScoredField<int>();
    final v = raw['value'];
    int? parsed;
    if (v is num) parsed = v.toInt();
    if (v is String) parsed = int.tryParse(v);
    return ScoredField<int>(
      value: parsed,
      confidence: ScoreConfidenceX.parse(raw['confidence'] as String?),
      evidence: raw['evidence'] as String?,
      reasoning: raw['reasoning'] as String?,
    );
  }

  static ScoredField<String> _stringField(dynamic raw) {
    if (raw is! Map) return const ScoredField<String>();
    final v = raw['value'];
    return ScoredField<String>(
      value: v is String && v.trim().isNotEmpty ? v : null,
      confidence: ScoreConfidenceX.parse(raw['confidence'] as String?),
      evidence: raw['evidence'] as String?,
      reasoning: raw['reasoning'] as String?,
    );
  }
}

class _ItemsResult {
  final List<Map<String, String>> medications;
  final List<Map<String, String>> appointments;

  const _ItemsResult({required this.medications, required this.appointments});

  factory _ItemsResult.fromJson(Map<String, dynamic> json) {
    List<Map<String, String>> coerce(dynamic raw) {
      if (raw is! List) return const [];
      return raw
          .whereType<Map>()
          .map((m) =>
              m.map((k, v) => MapEntry(k.toString(), v?.toString() ?? '')))
          .toList();
    }

    return _ItemsResult(
      medications: coerce(json['medications']),
      appointments: coerce(json['appointments']),
    );
  }
}
