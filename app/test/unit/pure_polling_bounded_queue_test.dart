import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:omi/backend/preferences.dart';
import 'package:omi/models/stt_result.dart';
import 'package:omi/services/sockets/arm_realtime_backlog_store.dart';
import 'package:omi/services/sockets/pure_polling.dart';
import 'package:omi/services/wals/bulk_offline_sync_gate.dart';

void main() {
  late Directory root;
  late ArmRealtimeBacklogStore store;
  late BulkOfflineSyncGate gate;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await SharedPreferencesUtil.init();
    root = await Directory.systemTemp.createTemp('arm_poll_');
    store = ArmRealtimeBacklogStore(root: root);
    gate = BulkOfflineSyncGate.forTest(onWifiOrEthernet: true, isCharging: false);
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  PurePollingSocket socket(_FakeFrameProvider provider) {
    return PurePollingSocket(
      config: const AudioPollingConfig(
        minBufferSizeBytes: 1,
        useBoundedBatchQueue: true,
        bufferDuration: Duration(hours: 1),
        maxBatchDuration: Duration(seconds: 30),
        maxLiveMemoryDuration: Duration(minutes: 2),
      ),
      sttProvider: provider,
      backlogStore: store,
      syncGate: gate,
    );
  }

  test('failed live batch is persisted with the same bytes and is not merged', () async {
    final provider = _FakeFrameProvider();
    provider.enqueueError(Exception('down'));
    provider.enqueueSuccess(SttTranscriptionResult(segments: [SttSegment(text: 'hi', start: 0, end: 1)]));

    final live = socket(provider);
    await live.connect();

    live.send(Uint8List.fromList([1, 2, 3]));
    await live.flushNow();

    expect(await store.count(), 1);
    final persisted = await store.peekOldest();
    expect(persisted!.seq, 0);
    expect(persisted.frames.map((f) => f.toList()).toList(), [
      [1, 2, 3],
    ]);

    live.send(Uint8List.fromList([4, 5, 6]));
    await Future<void>.delayed(const Duration(seconds: 3));
    await live.flushNow();

    expect(provider.calls, greaterThanOrEqualTo(2));
    expect(provider.allFrames.first, [
      [1, 2, 3],
    ]);
    expect(provider.allSeqs.first, 0);
    expect(provider.allFrames.any((f) => f.length == 1 && f.single.toString() == '[4, 5, 6]'), isTrue);
    expect(await store.count(), 1, reason: 'the failed batch stays on disk while a newer live batch is in flight');

    await live.stop();
  });

  test('disk backlog drains only on wifi or charging and is deleted after success', () async {
    final provider = _FakeFrameProvider();
    final start = DateTime.utc(2026, 11, 5, 13, 0, 0);
    await store.persist(
      seq: 7,
      startUtc: start,
      frames: [
        Uint8List.fromList([7, 7, 7]),
      ],
      approxDuration: const Duration(seconds: 10),
    );

    gate.debugSetState(onWifiOrEthernet: false, isCharging: false);
    provider.enqueueSuccess(SttTranscriptionResult(segments: [SttSegment(text: 'x', start: 0, end: 1)]));
    final live = socket(provider);
    await live.connect();
    await live.flushNow();
    expect(provider.calls, 0, reason: 'cellular and not charging must not drain disk');
    expect(await store.count(), 1);

    gate.debugSetState(onWifiOrEthernet: true, isCharging: false);
    await live.flushNow();
    expect(provider.calls, 1);
    expect(provider.lastSeq, 7);
    expect(provider.lastStartUtc, start);
    expect(provider.lastFrames, [
      [7, 7, 7],
    ]);
    expect(await store.count(), 0);

    await live.stop();
  });

  test('disk drain is allowed while charging on cellular', () async {
    final provider = _FakeFrameProvider();
    await store.persist(
      seq: 9,
      startUtc: DateTime.utc(2026, 11, 5, 14, 0, 0),
      frames: [
        Uint8List.fromList([9]),
      ],
      approxDuration: const Duration(seconds: 5),
    );
    gate.debugSetState(onWifiOrEthernet: false, isCharging: true);
    provider.enqueueSuccess(SttTranscriptionResult(segments: [SttSegment(text: 'y', start: 0, end: 1)]));
    final live = socket(provider);
    await live.connect();
    await live.flushNow();
    expect(provider.calls, 1);
    expect(provider.lastSeq, 9);
    expect(await store.count(), 0);
    await live.stop();
  });

  test('failed disk drain keeps the file', () async {
    final provider = _FakeFrameProvider();
    await store.persist(
      seq: 3,
      startUtc: DateTime.utc(2026, 11, 5, 15, 0, 0),
      frames: [
        Uint8List.fromList([3]),
      ],
      approxDuration: const Duration(seconds: 5),
    );
    gate.debugSetState(onWifiOrEthernet: true, isCharging: false);
    provider.enqueueError(Exception('still down'));
    final live = socket(provider);
    await live.connect();
    await live.flushNow();
    expect(provider.calls, 1);
    expect(await store.count(), 1);
    await live.stop();
    expect(await store.count(), 1);
    expect(provider.calls, 1, reason: 'disconnect must not delete or retry a failed disk batch');
  });
}

class _FakeFrameProvider implements ISttProvider, IFrameBatchSttProvider {
  final _behaviors = <Future<SttTranscriptionResult?> Function()>[];
  int calls = 0;
  final allFrames = <List<List<int>>>[];
  final allSeqs = <int>[];
  List<List<int>>? lastFrames;
  int? lastSeq;
  DateTime? lastStartUtc;

  void enqueueError(Object error) => _behaviors.add(() => Future.error(error));
  void enqueueSuccess(SttTranscriptionResult result) => _behaviors.add(() async => result);

  @override
  Future<SttTranscriptionResult?> transcribe(Uint8List audioData, {double audioOffsetSeconds = 0}) {
    throw UnsupportedError('frames only');
  }

  @override
  Future<SttTranscriptionResult?> transcribeFrames(
    List<Uint8List> frames, {
    required int seq,
    required DateTime startUtc,
    double audioOffsetSeconds = 0,
  }) {
    calls++;
    lastFrames = frames.map((f) => f.toList()).toList();
    lastSeq = seq;
    lastStartUtc = startUtc;
    allFrames.add(lastFrames!);
    allSeqs.add(seq);
    final behavior = _behaviors.isNotEmpty ? _behaviors.removeAt(0) : () async => null;
    return behavior();
  }

  @override
  void dispose() {}
}
