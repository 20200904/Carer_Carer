import 'package:flutter_dotenv/flutter_dotenv.dart';

/// Central access point for all environment variables.
/// Call [AppConfig.load()] once in main() before using any values.
class AppConfig {
  AppConfig._();

  static Future<void> load() async {
    await dotenv.load(fileName: '.env');
    _validateRequiredKeys();
  }

  static void _validateRequiredKeys() {
    const required = ['SUPABASE_URL', 'SUPABASE_ANON_KEY', 'BACKEND_URL', 'API_SECRET'];
    final missing = required.where((k) => (dotenv.env[k] ?? '').isEmpty).toList();
    if (missing.isNotEmpty) {
      throw StateError('Missing required .env keys: ${missing.join(', ')}');
    }
  }

  // ── Supabase ──────────────────────────────────────────────────────────
  static String get supabaseUrl => dotenv.env['SUPABASE_URL'] ?? '';
  static String get supabaseAnonKey => dotenv.env['SUPABASE_ANON_KEY'] ?? '';

  // ── Backend ───────────────────────────────────────────────────────────
  static String get backendUrl =>
      dotenv.env['BACKEND_URL'] ?? 'http://localhost:3000';

  // ── Shared secret for app <-> backend auth ────────────────────────────
  static String get apiSecret => dotenv.env['API_SECRET'] ?? '';

  // Note: All AI API keys (Azure OpenAI, Azure Speech) are backend-only.
  // The Flutter app communicates exclusively through the authenticated
  // backend proxy. No AI credentials are stored on the device.
}
