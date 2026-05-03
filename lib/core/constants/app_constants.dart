class AppConstants {
  AppConstants._();

  // Audio
  static const int audioSampleRate = 16000;
  static const double silenceThresholdDb = -30.0;
  static const int silenceDurationMs = 1800;

  // Azure Speech TTS voice options
  static const String defaultVoice = 'en-GB-SoniaNeural';

  // Calendar
  static const int calendarLookAheadDays = 7;
  static const int calendarStripDays = 3;
}
