import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:omi/backend/schema/bt_device/bt_device.dart';
import 'package:omi/models/stt_response_schema.dart';
import 'package:omi/services/custom_stt_log_service.dart';
import 'package:omi/services/sockets/arm_realtime_stt_provider.dart';
import 'package:omi/utils/audio/audio_transcoder.dart';

void main() {
  const token = 'test-token-not-a-secret';

  setUp(() {
    CustomSttLogService.instance.clear();
  });

  ArmRealtimeSttProvider provider({
    required BleAudioCodec codec,
    required http.Client Function() clientFactory,
    Duration requestTimeout = const Duration(seconds: 30),
  }) {
    return ArmRealtimeSttProvider(
      apiUrl: 'https://arm.example/stt',
      schema: SttResponseSchema.simpleText,
      sourceCodec: codec,
      sampleRate: 16000,
      defaultHeaders: {'Authorization': 'Bearer $token'},
      requestTimeout: requestTimeout,
      wavTranscoder: PassThroughTranscoder(),
      clientFactory: clientFactory,
    );
  }

  test('opus 415 falls back to wav with the same seq and start_utc', () async {
    final seen = <http.MultipartRequest>[];
    final statuses = [415, 200];
    final client = provider(
      codec: BleAudioCodec.opus,
      clientFactory: () => _ScriptedClient((request) async {
        final multipart = request as http.MultipartRequest;
        seen.add(multipart);
        final status = statuses.removeAt(0);
        final body = status == 200 ? '{"text":"hi"}' : '{"error":"no"}';
        return _response(status, body);
      }),
    );

    final start = DateTime.utc(2026, 11, 5, 12);
    final result = await client.transcribeFrames(
      [
        Uint8List.fromList([1, 2, 3]),
      ],
      seq: 4,
      startUtc: start,
    );

    expect(result?.rawText, 'hi');
    expect(client.forceWav, isTrue);
    expect(seen, hasLength(2));
    expect(seen[0].fields['codec'], 'opus_frames');
    expect(seen[0].fields['seq'], '4');
    expect(seen[0].fields['start_utc'], start.toIso8601String());
    expect(seen[0].files.single.filename, 'audio.opusframes');
    expect(seen[1].fields.containsKey('codec'), isFalse);
    expect(seen[1].fields['seq'], '4');
    expect(seen[1].fields['start_utc'], start.toIso8601String());
    expect(seen[1].files.single.filename, 'audio.wav');
    expect(seen.every((request) => request.headers['Authorization'] == 'Bearer $token'), isTrue);
    expect(CustomSttLogService.instance.logsAsText.contains(token), isFalse);
  });

  test('non-200 does not fall back and does not report success', () async {
    var calls = 0;
    final client = provider(
      codec: BleAudioCodec.opus,
      clientFactory: () => _ScriptedClient((request) async {
        calls++;
        return _response(500, 'no');
      }),
    );

    expect(
      () => client.transcribeFrames(
        [
          Uint8List.fromList([1]),
        ],
        seq: 1,
        startUtc: DateTime.utc(2026),
      ),
      throwsA(isA<ArmSttUploadException>().having((e) => e.statusCode, 'status', 500)),
    );
    expect(calls, 1);
    expect(client.forceWav, isFalse);
  });

  test('pcm sends wav directly', () async {
    http.MultipartRequest? seen;
    final client = provider(
      codec: BleAudioCodec.pcm16,
      clientFactory: () => _ScriptedClient((request) async {
        seen = request as http.MultipartRequest;
        return _response(200, '{"text":"pcm"}');
      }),
    );

    final result = await client.transcribeFrames(
      [
        Uint8List.fromList([8, 8]),
      ],
      seq: 2,
      startUtc: DateTime.utc(2026, 1, 2),
    );
    expect(result?.rawText, 'pcm');
    expect(seen!.files.single.filename, 'audio.wav');
    expect(seen!.fields.containsKey('codec'), isFalse);
    expect(seen!.fields['seq'], '2');
  });

  test('timeout aborts by closing the client', () async {
    final hanging = _HangClient();
    final client = provider(
      codec: BleAudioCodec.pcm16,
      requestTimeout: const Duration(milliseconds: 40),
      clientFactory: () => hanging,
    );

    await expectLater(
      client.transcribeFrames(
        [
          Uint8List.fromList([1]),
        ],
        seq: 1,
        startUtc: DateTime.utc(2026),
      ),
      throwsA(isA<ArmSttUploadException>()),
    );
    expect(hanging.closes, 1);
    expect(CustomSttLogService.instance.logsAsText.contains(token), isFalse);
  });
}

http.StreamedResponse _response(int status, String body) {
  return http.StreamedResponse(Stream<List<int>>.value(utf8.encode(body)), status);
}

class _ScriptedClient extends http.BaseClient {
  _ScriptedClient(this._handler);
  final Future<http.StreamedResponse> Function(http.BaseRequest request) _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => _handler(request);
}

class _HangClient extends http.BaseClient {
  int closes = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => Completer<http.StreamedResponse>().future;

  @override
  void close() {
    closes++;
    super.close();
  }
}
