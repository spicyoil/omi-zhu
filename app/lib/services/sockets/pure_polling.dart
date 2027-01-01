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
  // Most audio one request carries. A backlog kept through an outage drains oldest first in
  // requests of this size, instead of as one upload past the provider's size limit.
  final Duration maxRequestAudio;
  // How long stop() waits, in all, for the provider to answer for the last words.
  final Duration stopDrainLimit;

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
    this.maxRequestAudio = const Duration(seconds: 60),
    this.stopDrainLimit = const Duration(seconds: 10),
  });
}

/// Why a polling socket is buffering, as the recording screen names it.
enum SttBufferingReason {
  /// The endpoint did not answer, or answered with a server error. Audio is kept and retried.
  unreachable,

  /// The endpoint said the key or address is wrong (401, 402, 403, 404). Audio is kept.
  checkKey,

  /// The provider refused a piece of audio, which is not sent again.
  refused,

  /// The phone is too warm to transcribe on device right now. Audio is kept.
  phoneWarm,
}

/// What polling does with the audio of a failed provider call.
enum SttFailureKind {
  /// Send the same audio again later: a server error, a rate limit, a phone too hot to decode.
  retryable,

  /// The endpoint or its credentials are wrong (401, 402, 403, 404). The audio is kept and the
  /// endpoint is asked again only once per [PurePollingSocket.maxRetryBackoff].
  needsAttention,

  /// The provider refused this audio, or answered 200 with a body the schema cannot read. The
  /// audio is never sent again: a second copy of a billed or malformed request helps nobody.
  rejected,
}

/// A provider failure polling can act on. Carries no response body and no transcript text.
class SttProviderFailure implements Exception {
  const SttProviderFailure(this.kind, this.reason, {this.statusCode, this.retryAfter});

  /// Classifies an HTTP status that is not a success. [retryAfterHeader] is the Retry-After value.
  factory SttProviderFailure.fromStatus(int statusCode, {String? retryAfterHeader}) {
    final seconds = int.tryParse(retryAfterHeader?.trim() ?? '');
    final retryAfter = seconds != null && seconds > 0 ? Duration(seconds: seconds) : null;
    final kind = switch (statusCode) {
      401 || 402 || 403 || 404 => SttFailureKind.needsAttention,
      408 || 425 || 429 => SttFailureKind.retryable,
      >= 500 => SttFailureKind.retryable,
      _ => SttFailureKind.rejected,
    };
    return SttProviderFailure(kind, 'http_$statusCode', statusCode: statusCode, retryAfter: retryAfter);
  }

  /// [reason] of an on-device decode deferred because the phone is hot.
  static const phoneHotReason = 'phone_hot';

  final SttFailureKind kind;
  final String reason;
  final int? statusCode;
  final Duration? retryAfter;

  @override
  String toString() => 'Transcription request failed ($reason, ${kind.name})';
}

/// The reason the recording screen shows for [failure]. Anything not classified (a network error,
/// a timeout) reads as unreachable.
SttBufferingReason bufferingReasonFor(SttProviderFailure? failure) {
  if (failure == null) return SttBufferingReason.unreachable;
  if (failure.reason == SttProviderFailure.phoneHotReason) return SttBufferingReason.phoneWarm;
  return switch (failure.kind) {
    SttFailureKind.needsAttention => SttBufferingReason.checkKey,
    SttFailureKind.rejected => SttBufferingReason.refused,
    SttFailureKind.retryable => SttBufferingReason.unreachable,
  };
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
  // The request that is out, if any. One at a time.
  Future<bool>? _running;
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

  /// Longest wait between two attempts while the provider keeps failing.
  static const maxRetryBackoff = Duration(seconds: 60);

  // Timer flushes wait until this passes after a failure. flushNow() and disconnect() do not.
  DateTime? _nextAttemptAt;
  final DateTime Function() _now;

  SttBufferingReason _bufferingReason = SttBufferingReason.unreachable;

  DateTime? get bufferingSince => _bufferingSince;

  /// Why the latest attempt failed, while [isBuffering]; null otherwise.
  SttBufferingReason? get bufferingReason => _bufferingSince == null ? null : _bufferingReason;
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
    DateTime Function()? now,
  }) : _syncGate = syncGate,
       _now = now ?? DateTime.now;

  @override
  Future<bool> connect() async {
    if (_status == PurePollingStatus.connecting || _status == PurePollingStatus.connected) {
      return false;
    }

    final serviceId = config.serviceId ?? 'Polling';
    CustomSttLogService.instance.info(serviceId, 'Connecting...');
    _status = PurePollingStatus.connecting;
    _nextAttemptAt = null; // A reconnect is a fresh start for the provider too.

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

  // The request that last failed, kept exactly as it was sent. A retry sends these bytes again
  // instead of transcoding the frames a second time: an Opus decoder's state has moved past them,
  // so a second decode would not produce the same audio. Counted in the buffer; turned back into
  // plain frames only when the buffer is over its cap and the oldest audio has to go.
  ({List<Uint8List> frames, Uint8List audio})? _retry;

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

  // Bytes in [_audioFrames], kept as a running total: send() checks the cap on every frame.
  int _frameBytes = 0;

  int get _totalBufferBytes => _frameBytes + (_retry?.frames.fold<int>(0, (sum, frame) => sum + frame.length) ?? 0);

  /// Sends the oldest buffered audio once. Returns true only when the provider accepted it.
  /// [force] skips the wait a failure set; the timer never forces. [last] says no more audio is
  /// coming, so a piece too small to be worth a request of its own goes out too.
  Future<bool> _flushBuffer({bool force = false, bool last = false}) async {
    if (config.useBoundedBatchQueue) {
      await _flushBounded();
      return false;
    }
    if ((_audioFrames.isEmpty && _retry == null) || _status != PurePollingStatus.connected || _running != null) {
      return false;
    }

    if (_totalBufferBytes < config.minBufferSizeBytes && !(last && _tailIsAudible)) return false;

    final nextAttemptAt = _nextAttemptAt;
    if (!force && nextAttemptAt != null && _now().isBefore(nextAttemptAt)) return false;

    return _running = _sendOldest().whenComplete(() => _running = null);
  }

  /// Providers refuse audio shorter than a tenth of a second. Formats with no source clock are sent.
  bool get _tailIsAudible {
    if (_retry != null) return true;
    final seconds = _sourceSeconds(_audioFrames);
    return seconds == 0 || seconds >= 0.1;
  }

  Future<bool> _sendOldest() async {
    if (localFailure != null) {
      if (!localFailure!.canProbeRecovery || sttProvider is! RecoverableLocalSttProvider) return false;
      if (_nextRecoveryProbe != null && DateTime.now().isBefore(_nextRecoveryProbe!)) return false;
      final recoveryGeneration = _connectionGeneration;
      try {
        _nextRecoveryProbe = DateTime.now().add(const Duration(seconds: 30));
        if (!await (sttProvider as RecoverableLocalSttProvider).isReadyToRetry()) return false;
        if (recoveryGeneration != _connectionGeneration || _status != PurePollingStatus.connected) return false;
        localFailure = null;
        onConnected();
      } catch (_) {
        return false;
      }
    }
    final generation = _connectionGeneration;

    final retry = _retry;
    _retry = null;
    final frames = retry?.frames ?? _takeRequestFrames();

    Uint8List audioData;

    if (retry != null) {
      audioData = retry.audio;
    } else if (config.transcoder != null) {
      try {
        audioData = config.transcoder!.transcodeFrames(frames);
      } catch (e, trace) {
        Logger.debug("[Polling] Transcoding error: $e");
        onError(e, trace);
        return false;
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
    final audioStartSeconds = _audioOffsetSeconds;
    try {
      // Providers own deadlines and resource cleanup. Timing out only this
      // Future would release the processing flag while recognition is still
      // running, allowing the next flush to submit the same audio again.
      final result = await sttProvider.transcribe(audioData, audioOffsetSeconds: audioStartSeconds);
      if (generation != _connectionGeneration) return false;
      _bufferingSince = null;
      _consecutiveFailures = 0;
      _nextAttemptAt = null;
      // send() trims newer audio past the cap while a slow request is out; that skipped time stays.
      final trimmedSeconds = _audioOffsetSeconds - audioStartSeconds;
      // The next request starts where this one's audio ended, silence included. Providers that
      // report no end time are moved by the source duration actually sent: the last segment's end
      // would place everything after a quiet stretch too early, more so now that a backlog is
      // split into several requests. Formats with no source clock keep the segment-end fallback.
      final sentSeconds = _sourceSeconds(frames);
      if (result?.audioEndSeconds != null) {
        _audioOffsetSeconds = result!.audioEndSeconds! + trimmedSeconds;
      } else if (sentSeconds > 0) {
        _audioOffsetSeconds = audioStartSeconds + sentSeconds + trimmedSeconds;
      }
      if (result != null && result.isNotEmpty) {
        if (result.segments.isNotEmpty && result.audioEndSeconds == null && sentSeconds == 0) {
          _audioOffsetSeconds = result.segments.last.end;
        }
        final segmentsJson =
            result.segments.where((s) => s.text.trim().isNotEmpty).map((s) => s.toTranscriptSegmentJson()).toList();
        if (segmentsJson.isNotEmpty) {
          onMessage(jsonEncode(segmentsJson));
          final audioMs = (((result.audioEndSeconds ?? result.segments.last.end) - audioStartSeconds) * 1000).round();
          onDeviceUsage?.record(audioMs: audioMs, segmentCount: segmentsJson.length);
        }
      }
      return true;
    } catch (e, trace) {
      if (generation != _connectionGeneration) return false;
      CustomSttLogService.instance.error(serviceId, 'Transcription error: $e');
      DebugLogManager.logError(e, trace, 'polling_socket_transcription_error', {'service_id': serviceId});
      _consecutiveFailures++;
      _bufferingSince ??= _now();
      final failure = e is SttProviderFailure ? e : null;
      _bufferingReason = bufferingReasonFor(failure);
      if (failure?.kind == SttFailureKind.rejected) {
        _dropRejectedFrames(frames, failure!);
      } else if (_audioOffsetSeconds != audioStartSeconds) {
        // The cap already dropped newer audio while this request was out, so this older audio
        // goes too: kept, it would be sent again with a start time past the dropped stretch.
        _dropOverCapRequest(frames);
      } else {
        _retry = (frames: frames, audio: audioData);
        _trimToCap();
      }
      if (e is LocalSttFailure) {
        localFailure = e;
        _nextRecoveryProbe = DateTime.now().add(const Duration(seconds: 30));
        onError(e, trace); // Local setup is actionable, not a disconnect.
      } else {
        _nextAttemptAt = _now().add(_retryDelay(failure));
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
      return false;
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

  /// Removes the oldest frames, up to [AudioPollingConfig.maxRequestAudio], for one request.
  /// Formats without a source clock report zero seconds and go out whole, as before.
  List<Uint8List> _takeRequestFrames() {
    final transcoder = config.transcoder ?? PassThroughTranscoder();
    final limit = config.maxRequestAudio.inMicroseconds / Duration.microsecondsPerSecond;
    var seconds = 0.0;
    var count = 0;
    while (count < _audioFrames.length && (count == 0 || seconds < limit)) {
      seconds += transcoder.sourceSeconds(_audioFrames[count]);
      count++;
    }
    // A remainder too small to be sent on its own rides with this request. Left behind, the last
    // flush of a disconnect would skip it and stop() would discard it.
    var restBytes = 0;
    for (var i = count; i < _audioFrames.length && restBytes < config.minBufferSizeBytes; i++) {
      restBytes += _audioFrames[i].length;
    }
    if (restBytes < config.minBufferSizeBytes) count = _audioFrames.length;
    final frames = _audioFrames.sublist(0, count);
    _audioFrames.removeRange(0, count);
    _frameBytes -= frames.fold<int>(0, (sum, frame) => sum + frame.length);
    return frames;
  }

  double _sourceSeconds(List<Uint8List> frames) {
    final transcoder = config.transcoder ?? PassThroughTranscoder();
    var seconds = 0.0;
    for (final frame in frames) {
      seconds += transcoder.sourceSeconds(frame);
    }
    return seconds;
  }

  /// Wait before the next timer attempt: one flush interval after the first failure, doubling to
  /// [maxRetryBackoff]. A wrong endpoint or key waits the maximum at once. A Retry-After is
  /// honoured up to the same maximum.
  Duration _retryDelay(SttProviderFailure? failure) {
    if (failure?.kind == SttFailureKind.needsAttention) return maxRetryBackoff;
    final doublings = (_consecutiveFailures - 1).clamp(0, 6);
    var delay = config.bufferDuration * (1 << doublings);
    final retryAfter = failure?.retryAfter;
    if (retryAfter != null && retryAfter > delay) delay = retryAfter;
    return delay > maxRetryBackoff ? maxRetryBackoff : delay;
  }

  /// Audio the provider refused is not sent again. The timeline still moves past it so the next
  /// chunk keeps its true start time.
  void _dropRejectedFrames(List<Uint8List> frames, SttProviderFailure failure) {
    final droppedBytes = frames.fold<int>(0, (sum, frame) => sum + frame.length);
    _audioOffsetSeconds += _sourceSeconds(frames);
    final serviceId = config.serviceId ?? 'Polling';
    CustomSttLogService.instance.warning(
      serviceId,
      'Provider refused this audio (${failure.reason}); dropped $droppedBytes bytes without sending them again',
    );
    DebugLogManager.logWarning('polling_socket_rejected_audio', {
      'service_id': serviceId,
      'reason': failure.reason,
      'dropped_bytes': droppedBytes,
    });
  }

  /// Trims the oldest audio once the buffer, the kept retry included, exceeds
  /// [AudioPollingConfig.maxBufferBytes]. The retry is the oldest audio held, so it goes back to
  /// the front of the frames first and is trimmed frame by frame like the rest.
  void _dropOverCapRequest(List<Uint8List> frames) {
    _audioOffsetSeconds += _sourceSeconds(frames);
    _logBufferOverflow(frames.fold<int>(0, (sum, frame) => sum + frame.length));
  }

  void _trimToCap() {
    if (_totalBufferBytes <= config.maxBufferBytes) return;
    final retry = _retry;
    if (retry != null) {
      _audioFrames.insertAll(0, retry.frames);
      _frameBytes += retry.frames.fold<int>(0, (sum, frame) => sum + frame.length);
      _retry = null;
    }

    var droppedBytes = 0;
    while (_totalBufferBytes > config.maxBufferBytes && _audioFrames.isNotEmpty) {
      final dropped = _audioFrames.removeAt(0);
      _frameBytes -= dropped.length;
      droppedBytes += dropped.length;
      _audioOffsetSeconds += (config.transcoder ?? PassThroughTranscoder()).sourceSeconds(dropped);
    }
    _logBufferOverflow(droppedBytes);
  }

  void _logBufferOverflow(int droppedBytes) {
    if (droppedBytes <= 0) return;
    final serviceId = config.serviceId ?? 'Polling';
    CustomSttLogService.instance.warning(
      serviceId,
      'Buffer cap exceeded while transcription was behind, dropped $droppedBytes bytes of oldest audio',
    );
    DebugLogManager.logWarning('polling_socket_buffer_overflow', {
      'service_id': serviceId,
      'dropped_bytes': droppedBytes,
    });
  }

  @override
  Future disconnect() => _drainAndClose(joinRunning: false);

  /// One last attempt for what is buffered, a bounded request at a time, stopping at a failure.
  /// [joinRunning] first lets the request that is out finish: it holds words said just before Stop.
  /// The whole wait shares one [AudioPollingConfig.stopDrainLimit]; closing drops any later answer.
  Future<void> _drainAndClose({required bool joinRunning}) async {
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
    } else {
      var expired = false;
      Future<void> drain() async {
        if (joinRunning) await _running;
        while (!expired && await _flushBuffer(force: true, last: true)) {}
      }

      await drain().timeout(config.stopDrainLimit, onTimeout: () => expired = true);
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
    await _drainAndClose(joinRunning: true);
    _audioFrames.clear();
    _frameBytes = 0;
    _openFrames = [];
    _openBatchStartedAt = null;
    _openFirstFrameUtc = null;
    _pendingBatches.clear();
    _persistQueue.clear();
    _retry = null;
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
    _frameBytes += frame.length;
    _trimToCap();
  }

  Future<void> retryLocalTranscription() async {
    _nextRecoveryProbe = null;
    if (localFailure?.canProbeRecovery == false) localFailure = null;
    // The kept request first, as it was sent, then what was captured while transcription was paused.
    while (await _flushBuffer(force: true)) {}
  }

  Future<void> flushNow() async {
    if (config.useBoundedBatchQueue) {
      _sealOpenBatchIfNeeded(force: true);
    }
    await _flushBuffer(force: true);
  }
}
