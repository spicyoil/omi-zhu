import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:omi/services/sockets/arm_realtime_backlog_store.dart';
import 'package:omi/services/sockets/opus_frames_packer.dart';

void main() {
  late Directory root;
  late ArmRealtimeBacklogStore store;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('arm_backlog_');
    store = ArmRealtimeBacklogStore(root: root);
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('persist round-trips seq/start_utc/frames and is idempotent', () async {
    final frames = [
      Uint8List.fromList([1, 2, 3]),
      Uint8List.fromList([9, 8]),
    ];
    final start = DateTime.utc(2026, 11, 5, 12, 0, 0);
    await store.persist(seq: 42, startUtc: start, frames: frames, approxDuration: const Duration(seconds: 20));
    await store.persist(
      seq: 42,
      startUtc: start,
      frames: [
        Uint8List.fromList([7]),
      ],
      approxDuration: const Duration(seconds: 20),
    );

    final peeked = await store.peekOldest();
    expect(peeked, isNotNull);
    expect(peeked!.seq, 42);
    expect(peeked.startUtc, start);
    expect(peeked.approxDuration, const Duration(seconds: 20));
    expect(peeked.frames.map((f) => f.toList()).toList(), [
      [1, 2, 3],
      [9, 8],
    ]);
    expect(OpusFramesPacker.pack(peeked.frames), OpusFramesPacker.pack(frames));
    expect(await store.count(), 1);

    await store.delete(peeked);
    expect(await store.peekOldest(), isNull);
    expect(await store.count(), 0);
  });

  test('trimToCap drops oldest by age then by bytes', () async {
    final t0 = DateTime.utc(2026, 11, 1);
    for (var i = 0; i < 3; i++) {
      await store.persist(
        seq: i,
        startUtc: t0.add(Duration(hours: i)),
        frames: [Uint8List.fromList(List.filled(100, i))],
        approxDuration: const Duration(seconds: 30),
      );
    }
    expect(await store.count(), 3);

    await store.trimToCap(
      maxBytes: 50 * 1024 * 1024,
      maxAge: const Duration(hours: 1),
      now: t0.add(const Duration(hours: 3)),
    );
    expect(await store.count(), 1);
    expect((await store.peekOldest())!.seq, 2);

    await store.trimToCap(maxBytes: 1, maxAge: const Duration(days: 30), now: t0.add(const Duration(hours: 3)));
    expect(await store.count(), 0);
    expect(store.droppedForCapBatches, greaterThan(0));
  });

  test('peekOldest returns chronological order and drops a corrupt file', () async {
    final t0 = DateTime.utc(2026, 11, 5, 10);
    await store.persist(
      seq: 2,
      startUtc: t0.add(const Duration(minutes: 2)),
      frames: [
        Uint8List.fromList([2]),
      ],
      approxDuration: const Duration(seconds: 1),
    );
    await store.persist(
      seq: 1,
      startUtc: t0,
      frames: [
        Uint8List.fromList([1]),
      ],
      approxDuration: const Duration(seconds: 1),
    );
    final corrupt = File('${root.path}/0000000000000_0000000000.armb');
    await corrupt.writeAsBytes([1, 2, 3, 4]);

    final first = await store.peekOldest();
    expect(first!.seq, 1);
    expect(await corrupt.exists(), isFalse);
    await store.delete(first);
    expect((await store.peekOldest())!.seq, 2);
  });
}
