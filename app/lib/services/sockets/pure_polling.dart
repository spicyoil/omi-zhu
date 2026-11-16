import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:omi/models/stt_result.dart';
import 'package:omi/services/on_device/on_device_usage.dart';
import 'package:omi/services/sockets/arm_realtime_backlog_store.dart';
import 'package:omi/services/sockets/arm_stt_backoff.dart';
import 'package:omi/services/sockets/local_stt_failure.dart';
import 'package:omi/services/custom_stt_log_service.dart';
import 'package:omi/services/sockets/pure_socket.dart';
import 'package:omi/services/wals/bulk_offline_sync_gate.dart';
import 'package:omi/utils/audio/audio_transcoder.dart';
import 'package:omi/utils/debug_log_manager.dart';
import 'package:omi/utils/logger.dart';

enum PurePollingStatus { notConnected, connecting, connected, disconnected }

class AudioPollingConfig {
  final Duration bufferDuration;
  final int minBufferSizeBytes;
  final String? serviceId;
  final IAudioTranscoder? transcoder;
  // Ceiling on how much unflushed audio we hold in memory
  // while the custom STT endpoint is unreachable. ~10 minutes of 16kHz/16-bit
  // mono PCM (32000 B/s). The legacy path drops oldest frames past this.
  // The ARM bounded path spills them to disk instead.
  final int maxBufferBytes;

  /// ARM realtime path: seal batches at most [maxBatchDuration], never merge
  /// failed batches, apply exponential backoff. Keep only
  /// ~[maxLiveMemoryDuration] of newest sealed batches in RAM for live STT;
  /// older and failed batches go to the on-disk backlog and are drained on
  /// Wi-Fi or while charging. Disk is capped by [maxDiskBacklogDuration] or
  /// [maxDiskBacklogBytes], whichever is hit first.
  final bool useBoundedBatchQueue;
  final Duration maxBatchDuration;
  final Duration maxLiveMemoryDuration;
  final Duration maxDiskBacklogDuration;
  final int maxDiskBacklogBytes;

  const AudioPollingConfig({
    this.bufferDuration = const Duration(seconds: 3),
    this.minBufferSizeBytes = 8000,
    this.serviceId,
    this.transcoder,
    this.maxBufferBytes = 19200000,
    this.useBoundedBatchQueue = false,
    this.maxBatchDuration = const Duration(seconds: 30),
    this.maxLiveMemoryDuration = const Duration(minutes: 2),
    this.maxDiskBacklogDuration = const Duration(hours: 24),
    this.maxDiskBacklogBytes = 500 * 1024 * 1024,
  });
}

abstract class ISttProvider {
  Future<SttTranscriptionResult?> transcribe(Uint8List audioData, {double audioOffsetSeconds = 0});

  void dispose();
}

/// Providers that upload a stable frame batch (seq + start_utc + frames).
abstract class IFrameBatchSttProvider implements ISttProvider {
  Future<SttTranscriptionResult?> transcribeFrames(
    List<Uint8List> frames, {
    required int seq,
    required DateTime startUtc,
    double audioOffsetSeconds = 0,
  });
}

class _SealedBatch {
  _SealedBatch({required this.seq, required this.startUtc, required this.frames, required this.approxDuration})
    : bytes = frames.fold<int>(0, (sum, f) => sum + f.length);

  final int seq;
  final DateTime startUtc;
  final List<Uint8List> frames;
  final Duration approxDuration;
  final int bytes;
}

class PurePollingSocket implements IPureSocket {
  Timer? _bufferFlushTimer;

  final AudioPollingConfig config;
  final ISttProvider sttProvider;
  final OnDeviceUsageTracker? onDeviceUsage;

  PurePollingStatus _status = PurePollingStatus.notConnected;
  PurePollingStatus get pollingStatus => _status;

  @override
  PureSocketStatus get status {
    switch (_status) {
      case PurePollingStatus.notConnected:
        return PureSocketStatus.notConnected;
      case PurePollingStatus.connecting:
        return PureSocketStatus.connecting;
      case PurePollingStatus.connected:
        return PureSocketStatus.connected;
      case PurePollingStatus.disconnected:
        return PureSocketStatus.disconnected;
    }
  }

  IPureSocketListener? _listener;

  @override
  void setListener(IPureSocketListener listener) {
    _listener = listener;
  }

  final List<Uint8List> _audioFrames = [];
  bool _isProcessing = false;
  LocalSttFailure? localFailure;
  DateTime? _nextRecoveryProbe;
  int _connectionGeneration = 0;
  double _audioOffsetSeconds = 0;

  // Local buffering state, exposed so the recording UI can
  // show "offline, buffering" instead of silently sitting on "Listening"
  // while transcribe() keeps failing. Set on the first failed flush after a
  // success, cleared on the next successful one.
  DateTime? _bufferingSince;
  int _consecutiveFailures = 0;

  DateTime? get bufferingSince => _bufferingSince;
  int get consecutiveFailures => _consecutiveFailures;
  bool get isBuffering => _bufferingSince != null;
  int get bufferedBytes => config.useBoundedBatchQueue ? _boundedBufferedBytes : _totalBufferBytes;
  int get droppedBatchCount => _droppedBatchCount;
  int get droppedFrameBytes => _droppedFrameBytes;
  int get spilledBatchCount => _spilledBatchCount;

  // Bounded-batch state (ARM realtime). Live sealed batches stay in
  // [_pendingBatches] (newest ~maxLiveMemoryDuration). Older and failed
  // batches are persisted with the same seq/start_utc/bytes and drained later.
  final List<_SealedBatch> _pendingBatches = [];
  List<Uint8List> _openFrames = [];
  DateTime? _openBatchStartedAt;
  DateTime? _openFirstFrameUtc;
  int _nextSeq = 0;
  final ArmSttBackoff _backoff = ArmSttBackoff();
  DateTime? _backoffUntil;
  int _droppedBatchCount = 0;
  int _droppedFrameBytes = 0;
  int _spilledBatchCount = 0;
  final List<_SealedBatch> _persistQueue = [];
  Future<void> _persistSerial = Future<void>.value();
  Future<void>? _activeBoundedFlush;

  final ArmRealtimeBacklogStore? backlogStore;
  final BulkOfflineSyncGate? _syncGate;
  BulkOfflineSyncGate get syncGate => _syncGate ?? BulkOfflineSyncGate.instance;

  PurePollingSocket({
    required this.config,
    required this.sttProvider,
    this.onDeviceUsage,
    this.backlogStore,
    BulkOfflineSyncGate? syncGate,
  }) : _syncGate = syncGate;

  @override
  Future<bool> connect() async {
    if (_status == PurePollingStatus.connecting || _status == PurePollingStatus.connected) {
      return false;
    }

    final serviceId = config.serviceId ?? 'Polling';
    CustomSttLogService.instance.info(serviceId, 'Connecting...');
    _status = PurePollingStatus.connecting;

    try {
      _status = PurePollingStatus.connected;
      CustomSttLogService.instance.info(serviceId, 'Connected');
      DebugLogManager.logEvent('polling_socket_connected', {
        'service_id': serviceId,
        'buffer_duration_ms': config.bufferDuration.inMilliseconds,
        'min_buffer_bytes': config.minBufferSizeBytes,
        'bounded_batch_queue': config.useBoundedBatchQueue,
      });
      onConnected();

      _startBufferFlushTimer();
      return true;
    } catch (e) {
      CustomSttLogService.instance.error(serviceId, 'Connection error: $e');
      DebugLogManager.logWarning('polling_socket_connect_error', {'service_id': serviceId, 'error': e.toString()});
      _status = PurePollingStatus.notConnected;
      return false;
    }
  }

  void _startBufferFlushTimer() {
    _bufferFlushTimer?.cancel();
    _bufferFlushTimer = Timer.periodic(config.bufferDuration, (_) {
      _flushBuffer();
    });
  }

  void setAudioOffset(double offsetSeconds) {
    _audioOffsetSeconds = offsetSeconds;
  }

  double get audioOffset => _audioOffsetSeconds;

  int get _totalBufferBytes => _audioFrames.fold<int>(0, (sum, frame) => sum + frame.length);

  int get _boundedBufferedBytes {
    var n = _openFrames.fold<int>(0, (sum, f) => sum + f.length);
    for (final batch in _pendingBatches) {
      n += batch.bytes;
    }
    return n;
  }

  Duration get _pendingBacklogDuration {
    var total = Duration.zero;
    for (final batch in _pendingBatches) {
      total += batch.approxDuration;
    }
    final started = _openBatchStartedAt;
    if (started != null) {
      total += DateTime.now().difference(started);
    }
    return total;
  }

  Future<void> _flushBuffer() async {
    if (config.useBoundedBatchQueue) {
      await _flushBounded();
      return;
    }
    if (_audioFrames.isEmpty || _status != PurePollingStatus.connected) {
      return;
    }

    if (_totalBufferBytes < config.minBufferSizeBytes || _isProcessing) {
      return;
    }

    if (localFailure != null) {
      if (!localFailure!.canProbeRecovery || sttProvider is! RecoverableLocalSttProvider) return;
      if (_nextRecoveryProbe != null && DateTime.now().isBefore(_nextRecoveryProbe!)) return;
      _isProcessing = true;
      final recoveryGeneration = _connectionGeneration;
      try {
        _nextRecoveryProbe = DateTime.now().add(const Duration(seconds: 30));
        if (!await (sttProvider as RecoverableLocalSttProvider).isReadyToRetry()) return;
        if (recoveryGeneration != _connectionGeneration || _status != PurePollingStatus.connected) return;
        localFailure = null;
        onConnected();
      } catch (_) {
        return;
      } finally {
        _isProcessing = false;
      }
    }
    _isProcessing = true;
    final generation = _connectionGeneration;

    final frames = List<Uint8List>.from(_audioFrames);
    _audioFrames.clear();

    Uint8List audioData;

    if (config.transcoder != null) {
      try {
        audioData = config.transcoder!.transcodeFrames(frames);
      } catch (e, trace) {
        Logger.debug("[Polling] Transcoding error: $e");
        _isProcessing = false;
        onError(e, trace);
        return;
      }
    } else {
      final totalLength = frames.fold<int>(0, (sum, frame) => sum + frame.length);
      audioData = Uint8List(totalLength);
      int offset = 0;
      for (final frame in frames) {
        audioData.setRange(offset, offset + frame.length, frame);
        offset += frame.length;
      }
    }

    final serviceId = config.serviceId ?? 'Polling';
    try {
      // Providers own deadlines and resource cleanup. Timing out only this
      // Future would release the processing flag while recognition is still
      // running, allowing the next flush to submit the same audio again.
      final audioStartSeconds = _audioOffsetSeconds;
      final result = await sttProvider.transcribe(audioData, audioOffsetSeconds: audioStartSeconds);
      if (generation != _connectionGeneration) return;
      _bufferingSince = null;
      _consecutiveFailures = 0;
      if (result?.audioEndSeconds != null) _audioOffsetSeconds = result!.audioEndSeconds!;
      if (result != null && result.isNotEmpty) {
        if (result.segments.isNotEmpty) {
          _audioOffsetSeconds = result.audioEndSeconds ?? result.segments.last.end;
        }
        final segmentsJson =
            result.segments.where((s) => s.text.trim().isNotEmpty).map((s) => s.toTranscriptSegmentJson()).toList();
        if (segmentsJson.isNotEmpty) {
          onMessage(jsonEncode(segmentsJson));
          final audioMs = (((result.audioEndSeconds ?? result.segments.last.end) - audioStartSeconds) * 1000).round();
          onDeviceUsage?.record(audioMs: audioMs, segmentCount: segmentsJson.length);
        }
      }
    } catch (e, trace) {
      if (generation != _connectionGeneration) return;
      CustomSttLogService.instance.error(serviceId, 'Transcription error: $e');
      DebugLogManager.logError(e, trace, 'polling_socket_transcription_error', {'service_id': serviceId});
      _consecutiveFailures++;
      _bufferingSince ??= DateTime.now();
      _requeueFrames(frames);
      if (e is LocalSttFailure) {
        localFailure = e;
        _nextRecoveryProbe = DateTime.now().add(const Duration(seconds: 30));
        onError(e, trace); // Local setup is actionable, not a disconnect.
      }
      // Do NOT call onError()/propagate this as a fatal
      // socket error here. sttProvider.transcribe() already retries
      // transient failures internally; a failure this far up means the STT
      // endpoint is genuinely unreachable right now. The old behavior
      // reported this as a fatal error, which CompositeTranscriptionSocket
      // treated as "tear down both sockets" — killing the healthy
      // raw-audio/secondary channel too and forcing a full reconnect every
      // time custom STT hiccuped. Instead: keep the frames buffered above
      // (capped by maxBufferBytes) and let the next timer tick retry, so a
      // transient outage is invisible and a real one just keeps buffering
      // until the endpoint comes back.
    } finally {
      _isProcessing = false;
    }
  }

  void _sealOpenBatchIfNeeded({bool force = false}) {
    if (_openFrames.isEmpty || _openFirstFrameUtc == null || _openBatchStartedAt == null) return;
    final age = DateTime.now().difference(_openBatchStartedAt!);
    final openBytes = _openFrames.fold<int>(0, (sum, frame) => sum + frame.length);
    final readyBySize = openBytes >= config.minBufferSizeBytes;
    final readyByMaxAge = age >= config.maxBatchDuration;
    final readyByFlushInterval = readyBySize && age >= config.bufferDuration;
    if (!force && !readyByMaxAge && !readyByFlushInterval) return;

    final frames = List<Uint8List>.from(_openFrames);
    final started = _openBatchStartedAt!;
    final firstUtc = _openFirstFrameUtc!;
    final approx = DateTime.now().difference(started);
    _openFrames = [];
    _openBatchStartedAt = null;
    _openFirstFrameUtc = null;
    _pendingBatches.add(
      _SealedBatch(
        seq: _nextSeq++,
        startUtc: firstUtc,
        frames: frames,
        approxDuration: approx < config.maxBatchDuration ? approx : config.maxBatchDuration,
      ),
    );
    _trimBacklog();
  }

  void _trimBacklog() {
    while (_pendingBacklogDuration > config.maxLiveMemoryDuration && _pendingBatches.length > 1) {
      final spillIndex = _isProcessing && _pendingBatches.length > 1 ? 1 : 0;
      if (spillIndex >= _pendingBatches.length) break;
      _enqueuePersist(_pendingBatches.removeAt(spillIndex));
    }
    while (_boundedBufferedBytes > config.maxBufferBytes && _pendingBatches.length > 1) {
      final spillIndex = _isProcessing && _pendingBatches.length > 1 ? 1 : 0;
      if (spillIndex >= _pendingBatches.length) break;
      _enqueuePersist(_pendingBatches.removeAt(spillIndex));
    }
  }

  void _enqueuePersist(_SealedBatch batch) {
    _persistQueue.add(batch);
    _spilledBatchCount++;
    final serviceId = config.serviceId ?? 'Polling';
    CustomSttLogService.instance.info(
      serviceId,
      'Persisting realtime batch seq=${batch.seq} (${batch.bytes}B) to disk backlog; '
      'spilled_total=$_spilledBatchCount',
    );
    DebugLogManager.logEvent('polling_socket_backlog_spill', {
      'service_id': serviceId,
      'seq': batch.seq,
      'bytes': batch.bytes,
      'spilled_batch_count': _spilledBatchCount,
    });
    _kickPersist();
  }

  void _kickPersist() {
    _persistSerial = _persistSerial.catchError((Object _) {}).then((_) => _writePersistQueue());
  }

  Future<void> _writePersistQueue() async {
    final store = backlogStore;
    if (store == null) {
      while (_persistQueue.isNotEmpty) {
        final dropped = _persistQueue.removeAt(0);
        _droppedBatchCount++;
        _droppedFrameBytes += dropped.bytes;
        CustomSttLogService.instance.warning(
          config.serviceId ?? 'Polling',
          'No backlog store; dropped seq=${dropped.seq} (${dropped.bytes}B)',
        );
      }
      return;
    }
    while (_persistQueue.isNotEmpty) {
      final batch = _persistQueue.removeAt(0);
      try {
        await store.persist(
          seq: batch.seq,
          startUtc: batch.startUtc,
          frames: batch.frames,
          approxDuration: batch.approxDuration,
        );
        await store.trimToCap(maxBytes: config.maxDiskBacklogBytes, maxAge: config.maxDiskBacklogDuration);
        _droppedBatchCount = store.droppedForCapBatches;
        _droppedFrameBytes = store.droppedForCapBytes;
      } catch (e, st) {
        CustomSttLogService.instance.error(
          config.serviceId ?? 'Polling',
          'Failed to persist batch seq=${batch.seq}: $e',
        );
        DebugLogManager.logError(e, st, 'polling_socket_backlog_persist_error', {'seq': batch.seq});
        _persistQueue.insert(0, batch);
        break;
      }
    }
  }

  /// One bounded flush at a time. A caller that arrives mid-flight waits for
  /// that attempt instead of starting a second upload.
  Future<void> _flushBounded() {
    final active = _activeBoundedFlush;
    if (active != null) return active;
    final run = _flushBoundedBody();
    _activeBoundedFlush = run;
    return run.whenComplete(() {
      if (identical(_activeBoundedFlush, run)) _activeBoundedFlush = null;
    });
  }

  Future<void> _flushBoundedBody() async {
    if (_status != PurePollingStatus.connected) return;

    _sealOpenBatchIfNeeded(force: false);
    await _persistSerial;

    if (_status != PurePollingStatus.connected) return;
    if (_backoffUntil != null && DateTime.now().isBefore(_backoffUntil!)) return;

    _SealedBatch? live;
    ArmPersistedBatch? disk;
    var fromDisk = false;

    if (_pendingBatches.isNotEmpty) {
      live = _pendingBatches.first;
    } else {
      try {
        await syncGate.refresh();
      } catch (_) {}
      if (!syncGate.allowsAutomaticTransfer) return;
      final store = backlogStore;
      if (store == null) return;
      disk = await store.peekOldest();
      if (disk == null) return;
      fromDisk = true;
    }

    _isProcessing = true;
    final generation = _connectionGeneration;
    final serviceId = config.serviceId ?? 'Polling';
    final seq = fromDisk ? disk!.seq : live!.seq;
    final startUtc = fromDisk ? disk!.startUtc : live!.startUtc;
    final frames = fromDisk ? disk!.frames : live!.frames;

    try {
      SttTranscriptionResult? result;
      if (sttProvider is IFrameBatchSttProvider) {
        result = await (sttProvider as IFrameBatchSttProvider).transcribeFrames(
          frames,
          seq: seq,
          startUtc: startUtc,
          audioOffsetSeconds: _audioOffsetSeconds,
        );
      } else if (config.transcoder != null) {
        final audioData = config.transcoder!.transcodeFrames(frames);
        result = await sttProvider.transcribe(audioData, audioOffsetSeconds: _audioOffsetSeconds);
      } else {
        final totalLength = frames.fold<int>(0, (sum, frame) => sum + frame.length);
        final audioData = Uint8List(totalLength);
        var offset = 0;
        for (final frame in frames) {
          audioData.setRange(offset, offset + frame.length, frame);
          offset += frame.length;
        }
        result = await sttProvider.transcribe(audioData, audioOffsetSeconds: _audioOffsetSeconds);
      }

      if (generation != _connectionGeneration) return;

      if (fromDisk) {
        // Live-STT backlog only. Sealed WAL files are not deleted here.
        await backlogStore?.delete(disk!);
      } else if (_pendingBatches.isNotEmpty &&
          _pendingBatches.first.seq == seq &&
          _pendingBatches.first.startUtc == startUtc) {
        _pendingBatches.removeAt(0);
      }
      _backoff.reset();
      _backoffUntil = null;
      _bufferingSince = null;
      _consecutiveFailures = 0;

      final audioStartSeconds = _audioOffsetSeconds;
      if (result?.audioEndSeconds != null) _audioOffsetSeconds = result!.audioEndSeconds!;
      if (result != null && result.isNotEmpty) {
        if (result.segments.isNotEmpty) {
          _audioOffsetSeconds = result.audioEndSeconds ?? result.segments.last.end;
        }
        final segmentsJson = result.segments
            .where((s) => s.text.trim().isNotEmpty)
            .map((s) => s.toTranscriptSegmentJson())
            .toList();
        if (segmentsJson.isNotEmpty) {
          onMessage(jsonEncode(segmentsJson));
          final audioMs = (((result.audioEndSeconds ?? result.segments.last.end) - audioStartSeconds) * 1000).round();
          onDeviceUsage?.record(audioMs: audioMs, segmentCount: segmentsJson.length);
        }
      }
    } catch (e, trace) {
      if (generation != _connectionGeneration) return;
      CustomSttLogService.instance.error(serviceId, 'Transcription error: $e');
      DebugLogManager.logError(e, trace, 'polling_socket_transcription_error', {'service_id': serviceId});
      _consecutiveFailures++;
      _bufferingSince ??= DateTime.now();
      final delay = _backoff.nextDelay();
      _backoffUntil = DateTime.now().add(delay);
      if (!fromDisk) {
        if (_pendingBatches.isNotEmpty &&
            _pendingBatches.first.seq == seq &&
            _pendingBatches.first.startUtc == startUtc) {
          _enqueuePersist(_pendingBatches.removeAt(0));
        }
        await _persistSerial;
      }
      if (e is LocalSttFailure) {
        localFailure = e;
        _nextRecoveryProbe = DateTime.now().add(const Duration(seconds: 30));
        onError(e, trace);
      }
    } finally {
      _isProcessing = false;
    }
  }

  /// Puts frames that failed to transcribe back at the front of the buffer
  /// (ahead of anything captured since the attempt started), trimming the
  /// oldest audio if the combined buffer now exceeds [AudioPollingConfig.maxBufferBytes].
  void _requeueFrames(List<Uint8List> frames) {
    _audioFrames.insertAll(0, frames);

    var droppedBytes = 0;
    while (_totalBufferBytes > config.maxBufferBytes && _audioFrames.isNotEmpty) {
      final dropped = _audioFrames.removeAt(0);
      droppedBytes += dropped.length;
      _audioOffsetSeconds += (config.transcoder ?? PassThroughTranscoder()).sourceSeconds(dropped);
    }
    if (droppedBytes > 0) {
      final serviceId = config.serviceId ?? 'Polling';
      CustomSttLogService.instance.warning(
        serviceId,
        'Buffer cap exceeded while offline, dropped $droppedBytes bytes of oldest audio',
      );
      DebugLogManager.logWarning('polling_socket_buffer_overflow', {
        'service_id': serviceId,
        'dropped_bytes': droppedBytes,
      });
    }
  }

  @override
  Future disconnect() async {
    _bufferFlushTimer?.cancel();

    if (config.useBoundedBatchQueue) {
      _sealOpenBatchIfNeeded(force: true);
      if (_pendingBatches.isNotEmpty || _activeBoundedFlush != null) {
        await _flushBounded();
      }
      while (_pendingBatches.isNotEmpty) {
        _enqueuePersist(_pendingBatches.removeAt(0));
      }
      await _persistSerial;
    } else if (_audioFrames.isNotEmpty && !_isProcessing) {
      await _flushBuffer();
    }
    onDeviceUsage?.flush();

    _connectionGeneration++;
    _status = PurePollingStatus.disconnected;
    CustomSttLogService.instance.info(config.serviceId ?? 'Polling', 'Disconnected');
    onClosed();
  }

  @override
  Future stop() async {
    DebugLogManager.logEvent('polling_socket_stopping', {'service_id': config.serviceId ?? 'Polling'});
    await disconnect();
    _bufferFlushTimer?.cancel();
    _audioFrames.clear();
    _openFrames = [];
    _openBatchStartedAt = null;
    _openFirstFrameUtc = null;
    _pendingBatches.clear();
    _persistQueue.clear();
    _audioOffsetSeconds = 0;
    sttProvider.dispose();
  }

  @override
  void onClosed([int? closeCode]) {
    _status = PurePollingStatus.disconnected;
    CustomSttLogService.instance.info(config.serviceId ?? 'Polling', 'Closed');
    DebugLogManager.logEvent('polling_socket_closed', {
      'service_id': config.serviceId ?? 'Polling',
      'close_code': closeCode ?? -1,
    });
    _listener?.onClosed(closeCode);
  }

  @override
  void onError(Object err, StackTrace trace) {
    CustomSttLogService.instance.error(config.serviceId ?? 'Polling', 'Error: $err');
    DebugLogManager.logError(err, trace, 'polling_socket_error', {'service_id': config.serviceId ?? 'Polling'});
    _listener?.onError(err, trace);
  }

  @override
  void onMessage(dynamic message) {
    _listener?.onMessage(message);
  }

  @override
  void onConnected() {
    _listener?.onConnected();
  }

  @override
  void send(dynamic message) {
    Uint8List? frame;
    if (message is Uint8List) {
      frame = message;
    } else if (message is List<int>) {
      frame = Uint8List.fromList(message);
    } else {
      Logger.debug("[Polling] Unsupported message type: ${message.runtimeType}");
      return;
    }

    if (config.useBoundedBatchQueue) {
      final now = DateTime.now();
      _openBatchStartedAt ??= now;
      _openFirstFrameUtc ??= now.toUtc();
      _openFrames.add(frame);
      if (now.difference(_openBatchStartedAt!) >= config.maxBatchDuration) {
        _sealOpenBatchIfNeeded(force: true);
      }
      _trimBacklog();
      return;
    }

    _audioFrames.add(frame);
    if (localFailure != null) _requeueFrames([]);
  }

  Future<void> retryLocalTranscription() async {
    _nextRecoveryProbe = null;
    if (localFailure?.canProbeRecovery == false) localFailure = null;
    await _flushBuffer();
  }

  Future<void> flushNow() async {
    if (config.useBoundedBatchQueue) {
      _sealOpenBatchIfNeeded(force: true);
    }
    await _flushBuffer();
  }
}
