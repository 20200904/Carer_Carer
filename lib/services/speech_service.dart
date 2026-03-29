import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:logger/logger.dart';
import '../core/constants/app_config.dart';

/// Handles STT and TTS via the backend proxy (Azure Speech Services).
/// No AI API keys are stored or used on the client side.
class SpeechService {
  final Logger _log = Logger();
  late final Dio _dio;

  SpeechService() {
    _dio = Dio(BaseOptions(
      baseUrl: AppConfig.backendUrl,
      connectTimeout: const Duration(seconds: 10),
      sendTimeout: const Duration(seconds: 30),
      receiveTimeout: const Duration(seconds: 30),
      headers: {
        'Authorization': 'Bearer ${AppConfig.apiSecret}',
      },
    ));
  }

  // ─── STT: Backend → Azure Speech ──────────────────────────────────────────

  Future<String> transcribeAudio(String audioFilePath) async {
    try {
      final formData = FormData.fromMap({
        'audio': await MultipartFile.fromFile(audioFilePath, filename: 'audio.wav'),
      });

      _log.i('STT: sending audio to backend');
      final response = await _dio.post('/api/transcribe', data: formData);

      final data = response.data as Map<String, dynamic>;
      final text = data['text'] as String? ?? '';
      _log.i('STT complete (${text.length} chars)');
      return text;
    } on DioException catch (e) {
      _log.e('STT error: ${e.response?.statusCode}');
      return '';
    } catch (e) {
      _log.e('STT error: $e');
      return '';
    }
  }

  // ─── TTS: Backend → Azure Speech ──────────────────────────────────────────

  Future<Uint8List> synthesizeTTS(String text, {String? voice}) async {
    try {
      final response = await _dio.post(
        '/api/tts',
        data: {
          'text': text,
          if (voice != null) 'voice': voice,
        },
        options: Options(responseType: ResponseType.bytes),
      );
      return Uint8List.fromList(response.data as List<int>);
    } catch (e) {
      _log.e('TTS error: $e');
      rethrow;
    }
  }

  void dispose() {}
}
