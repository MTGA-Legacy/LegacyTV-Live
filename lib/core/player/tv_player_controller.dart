import 'dart:async';
import 'dart:ui';

import 'package:fijkplayer_ijkfix/fijkplayer_ijkfix.dart';
import 'package:flutter/foundation.dart';

import '../log/logger.dart';
import '../network/local_hls_proxy.dart';
import '../tv/models.dart';
import '../debug/diagnostics.dart';

enum TvPlaybackState { idle, loading, playing, completed, error }

/// 统一管理 Android 电视上的 LibVLC 软件解码和播放恢复。
class TvPlayerController extends ChangeNotifier {
  final LocalHlsProxy? hlsProxy;
  final Future<void> Function()? refreshStream;
  final _logger = LoggerStore.create('播放器');
  FijkPlayer player = FijkPlayer();
  TvPlaybackState state = TvPlaybackState.idle;
  String currentUrl = '';
  String? errorMessage;
  Size resolution = Size.zero;
  double? aspectRatio;
  bool rendered = false;
  bool _initialized = false;
  bool _disposed = false;
  int _generation = 0;
  TvStream? _activeStream;
  int _candidateIndex = 0;
  bool _acceptEvents = false;
  bool _backgroundPaused = false;
  bool _liveStreamEnded = false;
  bool _bufferingState = false;
  DateTime? _bufferingSince;
  DateTime? _zeroVideoFpsSince;
  DateTime? _playRequestedAt;
  int? firstVideoFrameDelayMs;
  double? videoDecodeFps;
  double? videoOutputFps;
  int? videoDecodedFrames;
  int? videoDisplayedFrames;
  int? videoLostFrames;
  int? videoCachedDurationMs;
  int? audioCachedDurationMs;
  int? videoCachedBytes;
  int? audioCachedBytes;
  int? videoCachedPackets;
  int? audioCachedPackets;
  double? dropFrameRate;
  int? videoDecoder;
  int? seekLoadDurationMs;
  Duration _lastPosition = Duration.zero;
  DateTime? _lastPositionChangedAt;
  String? _lastNativeEvent;
  Timer? _watchdog;
  Timer? _metricsTimer;
  StreamSubscription<Duration>? _positionSubscription;
  StreamSubscription<bool>? _bufferStateSubscription;
  StreamSubscription<int>? _bufferPercentSubscription;
  Future<void> _queue = Future<void>.value();
  Future<void>? _disposeFuture;
  Future<void>? _backgroundPauseFuture;
  bool _mutedForBackground = false;
  DateTime? _lastRefreshRecoveryAt;

  // 起播还要等清单、媒体分片和首个视频关键帧，为慢设备留出时间。
  static const _prepareWatchdogDuration = Duration(seconds: 35);

  String get playerBackend => 'libvlc';
  int get networkCachingMs => 1500;
  String get codecTuning => 'FFmpeg 软件解码 2 线程';
  String get decoderMode => 'software';
  bool get hardwareDecodeEnabled => false;
  bool get hardwareDecodeFallback => false;
  bool get backgroundPaused => _backgroundPaused;
  int get attempt => _generation;
  Duration get currentPosition => _acceptEvents ? player.currentPos : Duration.zero;
  Duration? get bufferPosition => _acceptEvents && player.hasBufferPosition ? player.bufferPos : null;
  int get bufferPercent => _acceptEvents ? player.bufferPercent : 0;
  bool get buffering => _acceptEvents && (player.isBuffering || _bufferingState);
  bool get audioRendered => _acceptEvents && player.value.audioRenderStart;
  bool get videoRendered => _acceptEvents && player.value.videoRenderStart;
  bool get completed => state == TvPlaybackState.completed || (_acceptEvents && player.state == FijkState.completed);
  String? get lastNativeEvent => _lastNativeEvent;
  bool get liveStreamEnded => _liveStreamEnded;
  int? get positionAgeMs {
    final changedAt = _lastPositionChangedAt;
    if (changedAt == null) return null;
    return DateTime.now().difference(changedAt).inMilliseconds;
  }
  int? get bufferingAgeMs => _bufferingSince == null ? null : DateTime.now().difference(_bufferingSince!).inMilliseconds;
  bool get videoStalled => state == TvPlaybackState.playing && videoRendered && positionAgeMs != null && positionAgeMs! >= 3000;
  // 播放时钟和原生视频输出帧率分别采样。
  bool get audioVideoStalled =>
      audioRendered &&
      videoRendered &&
      videoStalled &&
      !buffering &&
      // 原生指标可用且视频输出帧率为零时，归类为解码停滞；只有
      // 没有帧率指标或仍有视频输出时，才归类为音频继续而视频位置不动。
      (!videoMetricsSupported || videoDecodeFps! > 0 || videoOutputFps! > 0);
  bool get videoMetricsSupported => videoDecodeFps != null && videoOutputFps != null;
  bool get videoOutputStalled =>
      videoMetricsSupported &&
      _zeroVideoFpsSince != null &&
      DateTime.now().difference(_zeroVideoFpsSince!) >= const Duration(seconds: 6);
  int? get videoFpsStallAgeMs => _zeroVideoFpsSince == null ? null : DateTime.now().difference(_zeroVideoFpsSince!).inMilliseconds;
  String get diagnosis {
    if (completed && _activeStream?.catchup == true) return 'catchup_completed';
    if (_backgroundPaused || state == TvPlaybackState.idle) return 'idle';
    if (state == TvPlaybackState.error) return 'player_error';
    if (_liveStreamEnded) return 'live_stream_ended';
    final proxy = hlsProxy?.diagnostics;
    final manifestStatus = (proxy?['lastManifestStatusCode'] as num?)?.toInt();
    final manifestFailures = (proxy?['consecutiveManifestFailures'] as num?)?.toInt() ?? 0;
    if (_acceptEvents && !videoRendered && manifestFailures > 0 && (manifestStatus == 401 || manifestStatus == 403)) return 'cdn_manifest_forbidden';
    final mediaStatus = (proxy?['lastMediaStatusCode'] as num?)?.toInt();
    final mediaFailures = (proxy?['consecutiveMediaFailures'] as num?)?.toInt() ?? 0;
    if (_acceptEvents && (!rendered || videoStalled) && mediaFailures > 0 && (mediaStatus == 401 || mediaStatus == 403)) return 'cdn_media_forbidden';
    if (audioVideoStalled) return 'audio_video_stalled';
    if (videoOutputStalled) return 'video_decode_stalled';
    if (state == TvPlaybackState.loading && !rendered) return buffering ? 'network_buffering' : 'player_starting';
    if (state == TvPlaybackState.loading && buffering) return 'network_buffering';
    if (videoStalled && buffering) return 'network_buffering';
    if (videoStalled) return 'video_decode_stalled';
    return 'healthy';
  }

  TvPlayerController({this.hlsProxy, this.refreshStream});

  Future<void> initialize() async {
    if (_initialized || _disposed) return;
    _initialized = true;
    player.addListener(_onPlayerChanged);
    _positionSubscription = player.onCurrentPosUpdate.listen(_onPositionUpdate);
    _bufferStateSubscription = player.onBufferStateUpdate.listen((buffering) {
      if (!_acceptEvents) return;
      _bufferingState = buffering;
      if (buffering) {
        _bufferingSince ??= DateTime.now();
      } else {
        _bufferingSince = null;
      }
      DiagnosticsStore.record('buffer_state', {'buffering': buffering});
      if (!_disposed && !_backgroundPaused) notifyListeners();
    });
    _bufferPercentSubscription = player.onBufferPercentUpdate.listen((percent) {
      if (!_acceptEvents) return;
      DiagnosticsStore.record('buffer_percent', {'percent': percent});
    });
    _metricsTimer = Timer.periodic(const Duration(seconds: 3), (_) => unawaited(_sampleVideoMetrics()));
    // 每次准备播放时下发媒体选项，页面可先显示。
  }

  bool autoRetry = true;

  void _onPositionUpdate(Duration position) {
    if (_acceptEvents && position != _lastPosition) {
      _lastPosition = position;
      _lastPositionChangedAt = DateTime.now();
    }
  }

  Future<void> _sampleVideoMetrics() async {
    if (!_acceptEvents || !rendered || state != TvPlaybackState.playing) return;
    final generation = _generation;
    try {
      final metrics = await player.getVideoMetrics();
      if (!_acceptEvents || generation != _generation) return;
      videoDecodeFps = (metrics['videoDecodeFps'] as num?)?.toDouble();
      videoOutputFps = (metrics['videoOutputFps'] as num?)?.toDouble();
      videoDecodedFrames = (metrics['videoDecodedFrames'] as num?)?.toInt();
      videoDisplayedFrames = (metrics['videoDisplayedFrames'] as num?)?.toInt();
      videoLostFrames = (metrics['videoLostFrames'] as num?)?.toInt();
      videoCachedDurationMs = (metrics['videoCachedDurationMs'] as num?)?.toInt();
      audioCachedDurationMs = (metrics['audioCachedDurationMs'] as num?)?.toInt();
      videoCachedBytes = (metrics['videoCachedBytes'] as num?)?.toInt();
      audioCachedBytes = (metrics['audioCachedBytes'] as num?)?.toInt();
      videoCachedPackets = (metrics['videoCachedPackets'] as num?)?.toInt();
      audioCachedPackets = (metrics['audioCachedPackets'] as num?)?.toInt();
      dropFrameRate = (metrics['dropFrameRate'] as num?)?.toDouble();
      videoDecoder = (metrics['videoDecoder'] as num?)?.toInt();
      seekLoadDurationMs = (metrics['seekLoadDurationMs'] as num?)?.toInt();
      // 音频继续播放时 currentPosition 仍会增加，不能用位置停滞作为
      // 视频无帧的前置条件；否则正好漏掉电视上最常见的“有声音、无画面”。
      // 首帧已经渲染且音频也已启动后，连续多次采样都没有解码/输出帧，
      // 才把它交给停滞恢复逻辑。
      final noVideoFrames = videoMetricsSupported &&
          audioRendered &&
          videoDecodeFps! <= 0 &&
          videoOutputFps! <= 0 &&
          !buffering;
      if (noVideoFrames) {
        _zeroVideoFpsSince ??= DateTime.now();
      } else {
        _zeroVideoFpsSince = null;
      }
      final proxyDiagnostics = hlsProxy?.diagnostics;
      final proxyMediaFailures = (proxyDiagnostics?['consecutiveMediaFailures'] as num?)?.toInt() ?? 0;
      DiagnosticsStore.record('player_metrics', {
        'generation': generation,
        'videoDecodeFps': videoDecodeFps,
        'videoOutputFps': videoOutputFps,
        'videoCachedDurationMs': videoCachedDurationMs,
        'audioCachedDurationMs': audioCachedDurationMs,
        'videoCachedBytes': videoCachedBytes,
        'audioCachedBytes': audioCachedBytes,
        'videoCachedPackets': videoCachedPackets,
        'audioCachedPackets': audioCachedPackets,
        'dropFrameRate': dropFrameRate,
        'videoDecoder': videoDecoder,
        'seekLoadDurationMs': seekLoadDurationMs,
        'videoMetricsSupported': videoMetricsSupported,
        'positionMs': currentPosition.inMilliseconds,
        'positionAgeMs': positionAgeMs,
        'buffering': buffering,
        'proxyMediaFailures': proxyMediaFailures,
      });
      // 分片重试和缓冲通知都可能发生在正常播放中。只在持续无进度
      // 或解码与输出同时停住时重连，首帧前仅由起播计时器负责。
      final reason = recoveryReason(
        positionAgeMs: positionAgeMs ?? 0,
        buffering: buffering,
        bufferingAgeMs: bufferingAgeMs ?? 0,
        outputStalled: videoOutputStalled,
      );
      if (reason != null) {
        DiagnosticsStore.record(autoRetry ? 'video_stall_recovery' : 'video_stall', {
          'generation': generation,
          'reason': reason,
          'positionMs': currentPosition.inMilliseconds,
          'videoOutputFps': videoOutputFps,
          'buffering': buffering,
        });
        _recover(generation, reason);
      }
      if (!_disposed) notifyListeners();
    } catch (error) {
      _logger.warning('读取 LibVLC 视频指标失败（${error.runtimeType}）');
    }
  }

  @visibleForTesting
  static String? recoveryReason({
    required int positionAgeMs,
    required bool buffering,
    required int bufferingAgeMs,
    required bool outputStalled,
  }) {
    if (buffering) {
      return bufferingAgeMs >= 8000 && positionAgeMs >= 8000 ? '持续缓冲且进度停滞' : null;
    }
    if (outputStalled) return '视频解码和输出停滞';
    return positionAgeMs >= 6000 ? '播放进度停滞' : null;
  }

  // 所有原生写操作走同一条队列。失败后的新操作仍可执行，不能在队列
  // 内等待另一个排在自己后面的播放请求。
  Future<void> _enqueue(Future<void> Function() operation) {
    return _queue = _queue.then<void>((_) => operation(), onError: (Object error, StackTrace stack) {
      _logger.warning('上一次播放器操作失败：${error.runtimeType}');
      return operation();
    });
  }

  int _invalidate() {
    _watchdog?.cancel();
    _acceptEvents = false;
    return ++_generation;
  }

  bool _current(int generation) => !_disposed && !_backgroundPaused && generation == _generation;

  Future<void> play(TvStream stream) => _startAttempt(stream, 0);

  Future<void> resetForStreamChange() {
    if (_disposed || _backgroundPaused || (_activeStream == null && state == TvPlaybackState.loading)) {
      return _queue;
    }
    final generation = _invalidate();
    _activeStream = null;
    currentUrl = '';
    _clearAttempt();
    DiagnosticsStore.record('stream_change_reset', {});
    notifyListeners();
    return _enqueue(() async {
      if (!_current(generation)) return;
      try {
        if (player.state != FijkState.idle && player.state != FijkState.end) await player.reset();
      } catch (error) {
        _logger.warning('切换播放源时重置播放器失败：${error.runtimeType}');
      }
    });
  }

  void _clearAttempt() {
    state = TvPlaybackState.loading;
    errorMessage = null;
    rendered = false;
    resolution = Size.zero;
    aspectRatio = null;
    _liveStreamEnded = false;
    _bufferingState = false;
    _bufferingSince = null;
    _lastPosition = Duration.zero;
    _lastPositionChangedAt = null;
    _playRequestedAt = null;
    firstVideoFrameDelayMs = null;
    _zeroVideoFpsSince = null;
    videoDecodeFps = null;
    videoOutputFps = null;
    videoDecodedFrames = null;
    videoDisplayedFrames = null;
    videoLostFrames = null;
    videoCachedDurationMs = null;
    audioCachedDurationMs = null;
    videoCachedBytes = null;
    audioCachedBytes = null;
    videoCachedPackets = null;
    audioCachedPackets = null;
    dropFrameRate = null;
    videoDecoder = null;
    seekLoadDurationMs = null;
    _lastNativeEvent = 'prepare';
  }

  Future<void> _startAttempt(TvStream stream, int index) {
    if (_disposed || _backgroundPaused) return Future<void>.value();
    final generation = _invalidate();
    _activeStream = stream;
    _candidateIndex = index;
    currentUrl = _candidateAt(stream, index);
    _clearAttempt();
    notifyListeners();
    return _enqueue(() async {
      if (!_current(generation)) return;
      _playRequestedAt = DateTime.now();
      _watchdog = Timer(_prepareWatchdogDuration, () {
        if (_current(generation) && !rendered) _recover(generation, '起播超时');
      });
      try {
        await _prepareCandidate(stream, generation);
      } catch (error, stack) {
        _recover(generation, '播放器启动失败', error, stack);
      }
    });
  }

  String _candidateAt(TvStream stream, int index) {
    if (stream.candidates.isEmpty) return stream.url;
    return stream.candidates[index.clamp(0, stream.candidates.length - 1).toInt()];
  }

  Future<void> _prepareCandidate(TvStream stream, int generation) async {
    if (!_current(generation)) return;
    final nativeId = await player.id;
    if (!_current(generation)) return;
    if (nativeId < 0) {
      _setError('无法创建原生播放器');
      return;
    }
    if (player.state != FijkState.idle) await player.reset();
    if (!_current(generation)) return;
    await _applyOptions();
    if (!_current(generation)) return;
    final referer = stream.headers['Referer'] ?? stream.headers['referer'] ?? '';
    currentUrl = _candidateAt(stream, _candidateIndex);
    await player.setOption(FijkOption.formatCategory, 'http-referrer', referer);
    await player.setOption(FijkOption.formatCategory, 'http-user-agent', 'Mozilla/5.0 (Linux; Android 4.4; TV) AppleWebKit/537.36 Chrome/80 Safari/537.36');
    if (generation != _generation) return;
    // 直播和回看都经过代理。回看地址同样带短时令牌，且清单中的相对
    // 分片和鉴权参数需要统一改写；直接把回看 URL 交给内核会在播放
    // 一段时间后失效，也无法进入分片诊断和备用 CDN 切换。
    final proxyUrl = hlsProxy?.playlistUrlFor(_candidateIndex);
    await player.setDataSource(proxyUrl ?? currentUrl);
    if (generation != _generation) return;
    _acceptEvents = true;
    await player.prepareAsync();
  }

  void _recover(int generation, String reason, [Object? error, StackTrace? stack]) {
    final stream = _activeStream;
    if (!_current(generation) || stream == null) return;
    if (!autoRetry) {
      _setError(reason, error, stack);
      return;
    }
    if (_candidateIndex + 1 < stream.candidates.length) {
      _logger.warning('$reason，切换第 ${_candidateIndex + 2} 个播放地址');
      unawaited(_startAttempt(stream, _candidateIndex + 1));
      return;
    }
    if (refreshStream == null) {
      _setError(reason, error, stack);
      return;
    }
    // 刷新会同步通知页面调用 play。先使本轮事件失效，再离开原生队列请求地址。
    final pending = _invalidate();
    state = TvPlaybackState.loading;
    rendered = false;
    // 冷却期间也要停止已超时的原生准备，避免迟到的音频在黑屏下继续播放。
    unawaited(_enqueue(() async {
      if (!_current(pending) || player.state == FijkState.idle || player.state == FijkState.end) return;
      try {
        await player.reset();
      } catch (resetError) {
        _logger.warning('重连前重置失败：${resetError.runtimeType}');
      }
    }));
    notifyListeners();
    final previous = _lastRefreshRecoveryAt;
    final elapsed = previous == null ? 6000 : DateTime.now().difference(previous).inMilliseconds;
    final delay = Duration(milliseconds: elapsed >= 6000 ? 0 : 6000 - elapsed);
    _watchdog = Timer(delay, () async {
      if (!_current(pending)) return;
      if (!autoRetry) {
        _setError(reason, error, stack);
        return;
      }
      _lastRefreshRecoveryAt = DateTime.now();
      DiagnosticsStore.record('playback_retry_refresh', {'generation': pending, 'reason': reason});
      _watchdog = Timer(_prepareWatchdogDuration, () {
        if (_current(pending)) _setError('重新获取播放地址超时');
      });
      try {
        await refreshStream!();
      } catch (refreshError, refreshStack) {
        if (_current(pending)) _setError('播放地址刷新失败', refreshError, refreshStack);
      }
    });
  }

  Future<void> _applyOptions() async {
    final options = FijkOption()
      ..setHostOption('request-screen-on', 1)
      ..setFormatOption('network-caching', networkCachingMs)
      ..setPlayerOption('start-on-prepared', 1);
    await player.applyOptions(options);
  }

  void _onPlayerChanged() {
    if (!_acceptEvents) return;
    final value = player.value;
    _lastNativeEvent = player.state.name;
    DiagnosticsStore.record('player_state', {
      'generation': _generation,
      'state': player.state.name,
      'audioRendered': value.audioRenderStart,
      'videoRendered': value.videoRenderStart,
      'completed': value.completed,
      'positionMs': player.currentPos.inMilliseconds,
      'bufferPercent': player.bufferPercent,
      'buffering': player.isBuffering,
    });
    final position = player.currentPos;
    if (_acceptEvents && position != _lastPosition) {
      _lastPosition = position;
      _lastPositionChangedAt = DateTime.now();
    }
    final size = value.size;
    if (size != null && size.width > 0 && size.height > 0 && size != resolution) {
      resolution = size;
      aspectRatio = size.aspectRatio;
      if (rendered) notifyListeners();
    }
    final ready = player.state == FijkState.prepared || player.state == FijkState.started;
    if (ready && value.videoRenderStart && !rendered) {
      _lastPositionChangedAt = DateTime.now();
      rendered = true;
      // 只有真正拿到首帧才结束错误恢复冷却；失败的重试不能通过重新
      // prepare 把冷却时间清零，否则 CDN 403 会再次形成请求风暴。
      _lastRefreshRecoveryAt = null;
      _liveStreamEnded = false;
      final requestedAt = _playRequestedAt;
      firstVideoFrameDelayMs = requestedAt == null ? null : DateTime.now().difference(requestedAt).inMilliseconds;
      _zeroVideoFpsSince = null;
      _watchdog?.cancel();
      state = TvPlaybackState.playing;
      _logger.info('首帧已渲染');
      notifyListeners();
    }
    if (player.state == FijkState.completed) {
      if (_activeStream?.catchup == true) {
        _invalidate();
        state = TvPlaybackState.completed;
        errorMessage = '回看已结束';
        notifyListeners();
      } else {
        _liveStreamEnded = true;
        DiagnosticsStore.record('live_stream_ended', {'positionMs': player.currentPos.inMilliseconds});
        _recover(_generation, '直播流意外结束');
      }
    } else if (player.state == FijkState.error) {
      _recover(_generation, '直播流播放失败');
    }
  }

  void _setError(String message, [Object? error, StackTrace? stack]) {
    _invalidate();
    rendered = false;
    state = TvPlaybackState.error;
    errorMessage = message;
    _logger.error(message, error, stack);
    final generation = _generation;
    unawaited(_enqueue(() async {
      final nativeId = await player.id;
      if (nativeId < 0 || !_current(generation)) return;
      if (player.state == FijkState.idle || player.state == FijkState.end) return;
      try {
        await player.reset();
      } catch (resetError) {
        _logger.warning('错误状态下重置失败：${resetError.runtimeType}');
      }
    }));
    notifyListeners();
  }

  /// 后台时停止原生播放；回到前台后获取新地址并启动一个播放器实例。
  Future<void> pauseForBackground() {
    if (_disposed) return Future<void>.value();
    _backgroundPaused = true;
    _invalidate();
    _metricsTimer?.cancel();
    return _backgroundPauseFuture ??= _enqueue(_stopForBackground);
  }

  Future<void> _stopForBackground() async {
    if (await player.id < 0) return;
    final nativeState = player.state;
    // 先静音再停止，恢复前台时再恢复音量。
    try {
      await player.setVolume(0);
      _mutedForBackground = true;
    } catch (muteError, muteStack) {
      _logger.warning('后台播放器静音失败：${muteError.runtimeType}');
      _logger.debug(muteStack);
    }
    try {
      if (nativeState == FijkState.initialized) {
        await player.reset();
      } else if (nativeState != FijkState.idle && nativeState != FijkState.end) {
        // stop also covers asyncPreparing, which is not playable yet and was
        // previously able to continue into audio playback after the app hid.
        await player.stop();
      }
    } catch (error, stack) {
      _logger.warning('后台停止播放器失败：${error.runtimeType}');
      _logger.debug(stack);
      try {
        if (player.isPlayable()) {
          await player.pause();
        } else if (player.state != FijkState.end) {
          await player.reset();
        }
      } catch (fallbackError, fallbackStack) {
        _logger.warning('后台播放器回退清理失败：${fallbackError.runtimeType}');
        _logger.debug(fallbackStack);
      }
    }
    state = TvPlaybackState.idle;
    rendered = false;
    _zeroVideoFpsSince = null;
    notifyListeners();
  }

  /// 回到前台后恢复暂停的播放器；若播放器已进入错误态，由地址刷新触发重新播放。
  Future<void> resumeFromBackground() async {
    if (_disposed || !_backgroundPaused) return;
    final generation = _generation;
    await _enqueue(() async {
      _backgroundPauseFuture = null;
      if (_disposed || !_backgroundPaused || generation != _generation) return;
      if (_mutedForBackground) {
        try {
          await player.setVolume(1);
          _mutedForBackground = false;
        } catch (error) {
          _logger.warning('前台恢复播放器音量失败：${error.runtimeType}');
        }
      }
      if (_disposed || generation != _generation) return;
      _backgroundPaused = false;
      _metricsTimer = Timer.periodic(const Duration(seconds: 3), (_) => unawaited(_sampleVideoMetrics()));
      notifyListeners();
    });
  }

  Future<void> disposePlayer() {
    if (_disposeFuture != null) return _disposeFuture!;
    _disposed = true;
    _backgroundPaused = true;
    _invalidate();
    _activeStream = null;
    _metricsTimer?.cancel();
    return _disposeFuture = _releasePlayer();
  }

  Future<void> _releasePlayer() async {
    // 后台清理可能在 native 状态切换窗口内失败；即使如此也必须继续
    // 取消 Dart 订阅并调用 release，不能让异常短路原生资源释放。
    try {
      await _backgroundPauseFuture;
    } catch (error, stack) {
      _logger.warning('等待后台停止完成失败，继续强制释放播放器：${error.runtimeType}');
      _logger.debug(stack);
    }
    // 不让一个仍在 prepareAsync 的旧任务跨过 release 继续创建音频轨道。
    try {
      await _queue;
    } catch (_) {
      // 队列中的 prepare 失败不应阻止最终 release。
    }
    await _positionSubscription?.cancel();
    _positionSubscription = null;
    await _bufferStateSubscription?.cancel();
    _bufferStateSubscription = null;
    await _bufferPercentSubscription?.cancel();
    _bufferPercentSubscription = null;
    player.removeListener(_onPlayerChanged);
    try {
      if (await player.id < 0) return;
      // 退出时先静音，再停止和释放原生实例。
      try {
        await player.setVolume(0);
      } catch (_) {
        // idle 状态的旧 native 实现可能拒绝 setVolume，继续释放资源。
      }
      if (player.state == FijkState.asyncPreparing) {
        try {
          await player.reset();
        } catch (_) {
          // release below remains the final native cleanup.
        }
      } else if (player.state != FijkState.idle && player.state != FijkState.end && player.state != FijkState.initialized) {
        await player.stop();
      }
    } catch (error) {
      _logger.warning('停止播放器时继续释放原生资源（${error.runtimeType}）');
    } finally {
      try {
        await player.release();
      } catch (error, stack) {
        _logger.error('释放播放器失败', error, stack);
      } finally {
        super.dispose();
      }
    }
  }
}
