class AppConstants {
  AppConstants._();

  // Audio
  static const int audioSampleRate = 16000;
  static const double silenceThresholdDb = -30.0;
  static const int silenceDurationMs = 1800;

  // Azure Speech TTS voice options
  static const String defaultVoice = 'en-GB-SoniaNeural';

  // Conversation
  static const List<String> crisisKeywords = [
    'chest pain', 'can\'t breathe', 'cannot breathe', 'fallen', 'i\'ve fallen',
    'i have fallen', 'stroke', 'unconscious', 'can\'t get up', 'cannot get up',
    'heart attack', 'not breathing', 'collapsed',
  ];

  // Calendar
  static const int calendarLookAheadDays = 7;
  static const int calendarStripDays = 3;
}
