import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
// ignore: depend_on_referenced_packages
import 'package:http_parser/http_parser.dart';

import 'package:omi/backend/schema/bt_device/bt_device.dart';
import 'package:omi/models/stt_response_schema.dart';
import 'package:omi/models/stt_result.dart';
import 'package:omi/services/custom_stt_log_service.dart';
import 'package:omi/services/sockets/opus_frames_packer.dart';
import 'package:omi/services/sockets/pure_polling.dart';
import 'package:omi/utils/audio/audio_transcoder.dart';

/// STT provider that posts either packed Opus frames or WAV to the ARM
/// transcription endpoint.
///
/// This is live STT, not the sealed-WAL custody upload. A non-200 response
/// throws so the bounded queue can keep the same seq/start_utc/bytes. The
/// phone WAL copy is deleted only by the offline uploader after `stored: true`
/// and a matching sha256; this provider never deletes those files.
///
/// No Omi/Firebase credential is added here. Callers pass the headers from
/// [armRealtimeHeaders], which uses the `ARM_UPLOAD_TOKEN` dart-define.
class ArmRealtimeSttProvider implements ISttProvider, IFrameBatchSttProvider {
  ArmRealtimeSttProvider({
    required this.apiUrl,
    required this.schema,
    required this.sourceCodec,
    required this.sampleRate,
    this.defaultHeaders = const {},
    this.defaultFields = const {},
    this.audioFieldName = 'file',
    this.channels = 1,
    this.requestTimeout = const Duration(seconds: 30),
    IAudioTranscoder? wavTranscoder,
    http.Client Function()? clientFactory,
  }) : _wavTranscoder =
           wavTranscoder ??
           AudioTranscoderFactory.createToWav(sourceCodec: sourceCodec, sampleRate: sampleRate, channels: channels),
       _clientFactory = clientFactory ?? http.Client.new;

  final String apiUrl;
  final SttResponseSchema schema;
  final Map<String, String> defaultHeaders;
  final Map<String, String> defaultFields;
  final String audioFieldName;
  final BleAudioCodec sourceCodec;
  final int sampleRate;
  final int channels;
  final Duration requestTimeout;
  final IAudioTranscoder _wavTranscoder;
  final http.Client Function() _clientFactory;

  /// Once the server rejects opus_frames (400/415), stay on WAV for the session.
  bool _forceWav = false;
  bool get forceWav => _forceWav;

  bool get _codecIsOpus => sourceCodec.isOpusSupported();
  bool get _preferOpusFrames => _codecIsOpus && !_forceWav;

  @override
  Future<SttTranscriptionResult?> transcribe(Uint8List audioData, {double audioOffsetSeconds = 0}) {
    throw UnsupportedError('ArmRealtimeSttProvider requires transcribeFrames');
  }

  @override
  Future<SttTranscriptionResult?> transcribeFrames(
    List<Uint8List> frames, {
    required int seq,
    required DateTime startUtc,
    double audioOffsetSeconds = 0,
  }) async {
    if (frames.isEmpty) return null;

    if (_preferOpusFrames) {
      try {
        return await _post(
          body: OpusFramesPacker.pack(frames),
          filename: 'audio.opusframes',
          contentType: MediaType('application', 'octet-stream'),
          extraFields: {
            'codec': 'opus_frames',
            'sample_rate': '$sampleRate',
            'channels': '$channels',
            'seq': '$seq',
            'start_utc': startUtc.toUtc().toIso8601String(),
          },
          audioOffsetSeconds: audioOffsetSeconds,
          opusAttempt: true,
        );
      } on OpusFramesNotSupported {
        _forceWav = true;
        CustomSttLogService.instance.warning(
          'ArmSTT',
          'Server rejected opus_frames; falling back to WAV for this session',
        );
      }
    }

    final wav = _wavTranscoder.transcodeFrames(frames);
    return _post(
      body: wav,
      filename: 'audio.wav',
      contentType: MediaType('audio', 'wav'),
      extraFields: {'seq': '$seq', 'start_utc': startUtc.toUtc().toIso8601String()},
      audioOffsetSeconds: audioOffsetSeconds,
      opusAttempt: false,
    );
  }

  Future<SttTranscriptionResult?> _post({
    required Uint8List body,
    required String filename,
    required MediaType contentType,
    required Map<String, String> extraFields,
    required double audioOffsetSeconds,
    required bool opusAttempt,
  }) async {
    final uri = Uri.parse(apiUrl);
    // Per-request client so closing it aborts the socket. A Future.timeout
    // alone would leave the TCP upload running after the caller moved on.
    final client = _clientFactory();
    try {
      final request = http.MultipartRequest('POST', uri)
        ..headers.addAll(defaultHeaders)
        ..fields.addAll(defaultFields)
        ..fields.addAll(extraFields)
        ..files.add(http.MultipartFile.fromBytes(audioFieldName, body, filename: filename, contentType: contentType));

      final streamed = await client.send(request).timeout(requestTimeout);
      final response = await http.Response.fromStream(streamed).timeout(requestTimeout);

      if (response.statusCode == 200) {
        CustomSttLogService.instance.info('ArmSTT', 'Transcription ok (${body.length}B, $filename)');
        final decoded = jsonDecode(response.body);
        if (decoded is! Map<String, dynamic>) {
          throw ArmSttUploadException('unparseable response');
        }
        return SttTranscriptionResult.fromJsonWithSchema(decoded, schema, audioOffsetSeconds: audioOffsetSeconds);
      }

      if (opusAttempt && (response.statusCode == 400 || response.statusCode == 415)) {
        throw OpusFramesNotSupported();
      }

      // Non-200 must surface as an error so the same batch is kept. Returning
      // null would drop audio and retry an ever-growing WAV.
      final msg = 'HTTP ${response.statusCode}';
      CustomSttLogService.instance.error('ArmSTT', msg);
      throw ArmSttUploadException(msg, statusCode: response.statusCode);
    } on TimeoutException {
      CustomSttLogService.instance.warning('ArmSTT', 'Request timed out after ${requestTimeout.inSeconds}s; aborting');
      throw ArmSttUploadException('timeout after ${requestTimeout.inSeconds}s');
    } on OpusFramesNotSupported {
      rethrow;
    } on ArmSttUploadException {
      rethrow;
    } on SocketException catch (e) {
      throw ArmSttUploadException('network: ${e.osError?.message ?? e.message}');
    } on http.ClientException catch (e) {
      throw ArmSttUploadException('client: ${e.message}');
    } catch (e) {
      CustomSttLogService.instance.error('ArmSTT', 'Exception: $e');
      rethrow;
    } finally {
      client.close();
    }
  }

  @override
  void dispose() {}
}

/// Server does not accept codec=opus_frames yet.
class OpusFramesNotSupported implements Exception {}

class ArmSttUploadException implements Exception {
  ArmSttUploadException(this.message, {this.statusCode});
  final String message;
  final int? statusCode;
  @override
  String toString() => 'ArmSttUploadException: $message';
}
