import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import 'package:omi/services/sockets/opus_frames_packer.dart';
import 'package:omi/utils/logger.dart';

/// One durable realtime batch on disk (same seq/start_utc/frames as upload).
class ArmPersistedBatch {
  ArmPersistedBatch({
    required this.seq,
    required this.startUtc,
    required this.frames,
    required this.approxDuration,
    required this.filePath,
  }) : bytes = frames.fold<int>(0, (sum, f) => sum + f.length);

  final int seq;
  final DateTime startUtc;
  final List<Uint8List> frames;
  final Duration approxDuration;
  final String filePath;
  final int bytes;
}

/// Append-only on-disk queue for ARM realtime batches that cannot stay in the
/// live memory window. Format per file (atomic write via tmp+rename):
///
/// ```
/// magic "ARMB" | ver u8 | seq u32 LE | start_utc_ms i64 LE |
/// approx_duration_ms u32 LE | body_len u32 LE | opus_frames body
/// ```
///
/// Filenames sort oldest-first: `<startMs>_<seq>.armb`.
///
/// These files are live-STT batches, not sealed WAL custody files. Delete a
/// batch only after its STT request succeeds. The 24h / 500MB cap is the only
/// intentional drop. Sealed recordings are deleted by the offline uploader
/// only after `stored: true` and a matching sha256.
class ArmRealtimeBacklogStore {
  ArmRealtimeBacklogStore({Directory? root, Future<Directory> Function()? resolveRoot})
    : _rootOverride = root,
      _resolveRoot = resolveRoot;

  static const _magic = [0x41, 0x52, 0x4d, 0x42]; // ARMB
  static const _version = 1;
  static const _headerBytes = 4 + 1 + 4 + 8 + 4 + 4; // 25

  final Directory? _rootOverride;
  final Future<Directory> Function()? _resolveRoot;

  int droppedForCapBatches = 0;
  int droppedForCapBytes = 0;

  Future<Directory> _root() async {
    if (_rootOverride != null) {
      if (!await _rootOverride!.exists()) {
        await _rootOverride!.create(recursive: true);
      }
      return _rootOverride!;
    }
    if (_resolveRoot != null) {
      final d = await _resolveRoot!();
      if (!await d.exists()) await d.create(recursive: true);
      return d;
    }
    final support = await getApplicationSupportDirectory();
    final d = Directory('${support.path}/arm_realtime_backlog');
    if (!await d.exists()) await d.create(recursive: true);
    return d;
  }

  String _fileName(int seq, DateTime startUtc) {
    final ms = startUtc.toUtc().millisecondsSinceEpoch.toString().padLeft(13, '0');
    final s = seq.toString().padLeft(10, '0');
    return '${ms}_$s.armb';
  }

  Future<void> persist({
    required int seq,
    required DateTime startUtc,
    required List<Uint8List> frames,
    required Duration approxDuration,
  }) async {
    if (frames.isEmpty) return;
    final root = await _root();
    final body = OpusFramesPacker.pack(frames);
    final bytes = Uint8List(_headerBytes + body.length);
    final bd = ByteData.sublistView(bytes);
    for (var i = 0; i < 4; i++) {
      bytes[i] = _magic[i];
    }
    bd.setUint8(4, _version);
    bd.setUint32(5, seq, Endian.little);
    bd.setInt64(9, startUtc.toUtc().millisecondsSinceEpoch, Endian.little);
    bd.setUint32(17, approxDuration.inMilliseconds, Endian.little);
    bd.setUint32(21, body.length, Endian.little);
    bytes.setRange(_headerBytes, bytes.length, body);

    final name = _fileName(seq, startUtc);
    final dest = File('${root.path}/$name');
    if (await dest.exists()) {
      // Same (seq, start_utc) already durable — idempotent.
      return;
    }
    final tmp = File('${root.path}/$name.tmp');
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename(dest.path);
  }

  Future<List<File>> _listSorted() async {
    final root = await _root();
    if (!await root.exists()) return [];
    final files = <File>[];
    await for (final e in root.list()) {
      if (e is File && e.path.endsWith('.armb')) {
        files.add(e);
      }
    }
    files.sort((a, b) => a.path.compareTo(b.path));
    return files;
  }

  ArmPersistedBatch? _decode(File file, Uint8List bytes) {
    if (bytes.length < _headerBytes) {
      Logger.debug('ArmRealtimeBacklogStore: truncated header ${file.path}');
      return null;
    }
    for (var i = 0; i < 4; i++) {
      if (bytes[i] != _magic[i]) {
        Logger.debug('ArmRealtimeBacklogStore: bad magic ${file.path}');
        return null;
      }
    }
    final bd = ByteData.sublistView(bytes);
    final ver = bd.getUint8(4);
    if (ver != _version) {
      Logger.debug('ArmRealtimeBacklogStore: unsupported ver=$ver ${file.path}');
      return null;
    }
    final seq = bd.getUint32(5, Endian.little);
    final startMs = bd.getInt64(9, Endian.little);
    final durMs = bd.getUint32(17, Endian.little);
    final bodyLen = bd.getUint32(21, Endian.little);
    if (_headerBytes + bodyLen > bytes.length) {
      Logger.debug('ArmRealtimeBacklogStore: truncated body ${file.path}');
      return null;
    }
    final body = Uint8List.sublistView(bytes, _headerBytes, _headerBytes + bodyLen);
    try {
      final frames = OpusFramesPacker.unpack(body);
      return ArmPersistedBatch(
        seq: seq,
        startUtc: DateTime.fromMillisecondsSinceEpoch(startMs, isUtc: true),
        frames: frames,
        approxDuration: Duration(milliseconds: durMs),
        filePath: file.path,
      );
    } on FormatException catch (e) {
      Logger.debug('ArmRealtimeBacklogStore: bad body ${file.path}: $e');
      return null;
    }
  }

  Future<ArmPersistedBatch?> peekOldest() async {
    final files = await _listSorted();
    for (final f in files) {
      try {
        final bytes = await f.readAsBytes();
        final batch = _decode(f, bytes);
        if (batch != null) return batch;
        // Corrupt — drop so drain is not stuck.
        await f.delete();
      } catch (e) {
        Logger.debug('ArmRealtimeBacklogStore: peek failed ${f.path}: $e');
      }
    }
    return null;
  }

  /// Removes a batch after its upload has succeeded. Callers must not call
  /// this for a failed or unconfirmed request.
  Future<void> delete(ArmPersistedBatch batch) async {
    final f = File(batch.filePath);
    if (await f.exists()) {
      await f.delete();
    }
  }

  Future<int> totalBytes() async {
    final files = await _listSorted();
    var n = 0;
    for (final f in files) {
      n += await f.length();
    }
    return n;
  }

  Future<int> count() async => (await _listSorted()).length;

  /// Drop oldest files until under [maxBytes] and [maxAge] (by start_utc).
  Future<void> trimToCap({required int maxBytes, required Duration maxAge, DateTime? now}) async {
    final files = await _listSorted();
    if (files.isEmpty) return;
    final clock = now ?? DateTime.now().toUtc();
    final cutoff = clock.subtract(maxAge);

    Future<void> drop(File f, int size) async {
      try {
        await f.delete();
        droppedForCapBatches++;
        droppedForCapBytes += size;
        Logger.debug(
          'ArmRealtimeBacklogStore: cap drop ${f.path} ($size B); '
          'total_dropped=$droppedForCapBatches',
        );
      } catch (_) {}
    }

    for (final f in List<File>.from(files)) {
      try {
        final bytes = await f.readAsBytes();
        final batch = _decode(f, bytes);
        if (batch == null) {
          await drop(f, bytes.length);
          continue;
        }
        if (batch.startUtc.isBefore(cutoff)) {
          await drop(f, bytes.length);
        }
      } catch (_) {}
    }

    final remaining = await _listSorted();
    var total = 0;
    for (final f in remaining) {
      total += await f.length();
    }
    while (total > maxBytes && remaining.isNotEmpty) {
      final f = remaining.removeAt(0);
      final size = await f.length();
      await drop(f, size);
      total -= size;
    }
  }
}
