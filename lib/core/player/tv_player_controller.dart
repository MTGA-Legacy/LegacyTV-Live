import 'dart:async';
import 'dart:ui';

import 'package:fijkplayer_ijkfix/fijkplayer_ijkfix.dart';
import 'package:flutter/foundation.dart';

import '../log/logger.dart';
import '../network/local_hls_proxy.dart';
import '../tv/models.dart';
import '../debug/diagnostics.dart';

enum TvPlaybackState { idle, loading, playing, completed, error }

/// Android 4.4 播放控制器。
///
/// 只保留 IJK/FFmpeg 软件解码路径。播放器选项集中在这里，页面不需要知道
/// mediacodec、缓冲或原生状态细节；以后替换内核时也只改这一层。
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
  bool _fallbackInFlight = false;
  bool _refreshRecoveryInFlight = false;
  bool _backgroundPaused = false;
  bool _completionRecoveryInFlight = false;
  bool _completionReported = false;
  bool _liveStreamEnded = false;
  bool _bufferingState = false;
  DateTime? _bufferingSince;
  bool _stallRecoveryInFlight = false;
  DateTime? _zeroVideoFpsSince;
  DateTime? _playRequestedAt;
  int? firstVideoFrameDelayMs;
  double videoDecodeFps = 0;
  double videoOutputFps = 0;
  int? videoCachedDurationMs;
  int? audioCachedDurationMs;
  int? videoCachedBytes;
  int? audioCachedBytes;
  int? videoCachedPackets;
  int? audioCachedPackets;
  double dropFrameRate = 0;
  int? videoDecoder;
  int? seekLoadDurationMs;
  bool _videoMetricsSupported = false;
  int maxBufferBytes = 12 * 1024 * 1024;
  // 这个 IJK/FFmpeg 构建不接受 skip_loop_filter=nonref；下发后会在
  // avformat_find_stream_info 阶段直接拒绝 H.264 视频轨，表现为有地址、
  // 有分片但永远没有首帧。保留构建实际支持的轻量调优项。
  String codecTuning = 'fast=1;threads=2;framedrop=1';
  int _lastProxyMediaFailures = 0;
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
  Future<void>? _streamResetFuture;
  DateTime? _lastRefreshRecoveryAt;

  // API28 ARM64 虚拟机实测 HLS 首次输入探测约需 21 秒：清单和首个
  // 分片已经成功后，IJK 仍要等待足够数据才能创建 H.264/AAC 解码器。
  // 18 秒 watchdog 会在解码器刚启动前误重置播放器。
  static const _prepareWatchdogDuration = Duration(seconds: 35);

  String get decoderMode => 'software';
  bool get hardwareDecodeEnabled => false;
  bool get hardwareDecodeFallback => false;
  bool get backgroundPaused => _backgroundPaused;
  Duration get currentPosition => player.currentPos;
  Duration get bufferPosition => player.bufferPos;
  int get bufferPercent => player.bufferPercent;
  bool get buffering => player.isBuffering || _bufferingState;
  bool get audioRendered => player.value.audioRenderStart;
  bool get videoRendered => player.value.videoRenderStart;
  bool get completed => player.value.completed || player.state == FijkState.completed;
  String? get lastNativeEvent => _lastNativeEvent;
  bool get liveStreamEnded => _liveStreamEnded;
  int? get positionAgeMs {
    final changedAt = _lastPositionChangedAt;
    if (changedAt == null) return null;
    return DateTime.now().difference(changedAt).inMilliseconds;
  }
  int? get bufferingAgeMs => _bufferingSince == null ? null : DateTime.now().difference(_bufferingSince!).inMilliseconds;
  bool get videoStalled => state == TvPlaybackState.playing && videoRendered && positionAgeMs != null && positionAgeMs! >= 3000;
  /// 旧版 IJK 的 currentPosition 在音频继续输出时可能仍会推进；因此同时
  /// 使用位置停滞和原生视频输出帧率停滞两个信号。
  // 位置停滞代表音频时钟还在走、视频时间轴没有推进；它和底层帧率为零
  // 是两种不同证据，分别用于区分“有声无画”和纯视频解码停滞。
  bool get audioVideoStalled =>
      audioRendered &&
      videoRendered &&
      videoStalled &&
      !buffering &&
      // 原生指标可用且视频输出帧率为零时，归类为解码停滞；只有
      // 没有帧率指标或仍有视频输出时，才归类为音频继续而视频位置不动。
      (!_videoMetricsSupported || videoDecodeFps > 0 || videoOutputFps > 0);
  bool get videoMetricsSupported => _videoMetricsSupported;
  bool get videoOutputStalled =>
      _videoMetricsSupported &&
      _zeroVideoFpsSince != null &&
      DateTime.now().difference(_zeroVideoFpsSince!) >= const Duration(seconds: 6);
  int? get videoFpsStallAgeMs => _zeroVideoFpsSince == null ? null : DateTime.now().difference(_zeroVideoFpsSince!).inMilliseconds;
  String get diagnosis {
    if (completed && _activeStream?.catchup == true) return 'catchup_completed';
    if (_liveStreamEnded) return 'live_stream_ended';
    final proxy = hlsProxy?.diagnostics;
    final manifestStatus = (proxy?['lastManifestStatusCode'] as num?)?.toInt();
    final manifestFailures = (proxy?['consecutiveManifestFailures'] as num?)?.toInt() ?? 0;
    if (!videoRendered && manifestFailures > 0 && (manifestStatus == 401 || manifestStatus == 403)) return 'cdn_manifest_forbidden';
    final mediaStatus = (proxy?['lastMediaStatusCode'] as num?)?.toInt();
    final mediaFailures = (proxy?['consecutiveMediaFailures'] as num?)?.toInt() ?? 0;
    if (mediaFailures > 0 && (mediaStatus == 401 || mediaStatus == 403)) return 'cdn_media_forbidden';
    if (audioVideoStalled) return 'audio_video_stalled';
    if (videoOutputStalled) return 'video_decode_stalled';
    if (state == TvPlaybackState.loading && !rendered) return buffering ? 'network_buffering' : 'player_starting';
    if (state == TvPlaybackState.loading && buffering) return 'network_buffering';
    if (videoStalled && buffering) return 'network_buffering';
    if (videoStalled) return 'video_decode_stalled';
    if (state == TvPlaybackState.error) return 'player_error';
    return 'healthy';
  }

  TvPlayerController({this.hlsProxy, this.refreshStream});

  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;
    _disposed = false;
    player.addListener(_onPlayerChanged);
    _positionSubscription = player.onCurrentPosUpdate.listen(_onPositionUpdate);
    _bufferStateSubscription = player.onBufferStateUpdate.listen((buffering) {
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
      DiagnosticsStore.record('buffer_percent', {'percent': percent});
    });
    _metricsTimer = Timer.periodic(const Duration(seconds: 3), (_) => unawaited(_sampleVideoMetrics()));
    // 选项会在每次真正准备播放前由 _prepareCandidate 下发。启动阶段
    // 不必先等待 IJK 原生对象完成同一组选项的初始化，否则老电视会在
    // 页面显示前额外等待一次；播放器方法本身会等待 native setup。
  }

  bool autoRetry = true;

  void _onPositionUpdate(Duration position) {
    if (position != _lastPosition) {
      _lastPosition = position;
      _lastPositionChangedAt = DateTime.now();
    }
  }

  Future<void> _sampleVideoMetrics() async {
    if (_disposed || _backgroundPaused || (state != TvPlaybackState.playing && state != TvPlaybackState.loading) || (!rendered && !audioRendered)) return;
    try {
      final metrics = await player.getVideoMetrics();
      videoDecodeFps = (metrics['videoDecodeFps'] as num?)?.toDouble() ?? 0;
      videoOutputFps = (metrics['videoOutputFps'] as num?)?.toDouble() ?? 0;
      videoCachedDurationMs = (metrics['videoCachedDurationMs'] as num?)?.toInt();
      audioCachedDurationMs = (metrics['audioCachedDurationMs'] as num?)?.toInt();
      videoCachedBytes = (metrics['videoCachedBytes'] as num?)?.toInt();
      audioCachedBytes = (metrics['audioCachedBytes'] as num?)?.toInt();
      videoCachedPackets = (metrics['videoCachedPackets'] as num?)?.toInt();
      audioCachedPackets = (metrics['audioCachedPackets'] as num?)?.toInt();
      dropFrameRate = (metrics['dropFrameRate'] as num?)?.toDouble() ?? 0;
      videoDecoder = (metrics['videoDecoder'] as num?)?.toInt();
      seekLoadDurationMs = (metrics['seekLoadDurationMs'] as num?)?.toInt();
      // 以返回字段判断接口是否存在；帧率为 0 本身正是解码停滞的重要证据，
      // 不能要求先出现一次正值，否则“有声无画”永远不会被识别。
      _videoMetricsSupported =
          _videoMetricsSupported || metrics.containsKey('videoOutputFps') || metrics.containsKey('videoDecodeFps');
      // 音频继续播放时 currentPosition 仍会增加，不能用位置停滞作为
      // 视频无帧的前置条件；否则正好漏掉电视上最常见的“有声音、无画面”。
      // 首帧已经渲染且音频也已启动后，连续多次采样都没有解码/输出帧，
      // 才把它交给停滞恢复逻辑。
      final noVideoFrames = _videoMetricsSupported &&
          audioRendered &&
          videoDecodeFps <= 0 &&
          videoOutputFps <= 0 &&
          !buffering;
      if (noVideoFrames) {
        _zeroVideoFpsSince ??= DateTime.now();
      } else {
        _zeroVideoFpsSince = null;
      }
      final proxyDiagnostics = hlsProxy?.diagnostics;
      final proxyMediaFailures = (proxyDiagnostics?['consecutiveMediaFailures'] as num?)?.toInt() ?? 0;
      final proxyFailureRaised = proxyMediaFailures > _lastProxyMediaFailures;
      _lastProxyMediaFailures = proxyMediaFailures;
      DiagnosticsStore.record('player_metrics', {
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
        'videoMetricsSupported': _videoMetricsSupported,
        'positionMs': currentPosition.inMilliseconds,
        'positionAgeMs': positionAgeMs,
        'buffering': buffering,
        'proxyMediaFailures': proxyMediaFailures,
      });
      final prolongedBuffering = rendered && bufferingAgeMs != null && bufferingAgeMs! >= 8000;
      final proxyMediaFailed = rendered && proxyMediaFailures >= 2 && proxyFailureRaised;
      final stalledWithoutBuffer = rendered && videoStalled && !buffering;
      // 即使底层仍报告少量视频帧，视频时间轴持续停住也需要恢复。
      // 这正是老电视常见的“音频继续、画面冻结”形态；恢复函数自身
      // 有 6 秒冷却，避免把正常的短暂抖动变成频繁重播。
      if ((videoOutputStalled || audioVideoStalled || stalledWithoutBuffer || prolongedBuffering || proxyMediaFailed) && autoRetry) {
        await _recoverVideoStall();
      }
      if (!_disposed) notifyListeners();
    } catch (error) {
      _logger.warning('读取 IJK 视频指标失败（${error.runtimeType}）');
    }
  }

  Future<void> _recoverVideoStall() async {
    if (_stallRecoveryInFlight || _disposed || _backgroundPaused) return;
    final now = DateTime.now();
    final lastRecovery = _lastRefreshRecoveryAt;
    if (lastRecovery != null && now.difference(lastRecovery) < const Duration(seconds: 6)) {
      DiagnosticsStore.record('video_stall_recovery_suppressed', {
        'cooldownMs': 6000 - now.difference(lastRecovery).inMilliseconds,
      });
      return;
    }
    _lastRefreshRecoveryAt = now;
    final generation = _generation;
    _stallRecoveryInFlight = true;
    _zeroVideoFpsSince = null;
    DiagnosticsStore.record('video_stall_recovery', {
      'generation': generation,
      'videoDecodeFps': videoDecodeFps,
      'videoOutputFps': videoOutputFps,
      'positionMs': currentPosition.inMilliseconds,
      'buffering': buffering,
    });
    _logger.warning('视频解码帧率连续为零，尝试恢复播放');
    try {
      final candidates = _activeStream?.candidates ?? const <String>[];
      if (autoRetry && _candidateIndex + 1 < candidates.length) {
        await _tryNextCandidate(generation, '视频画面停滞');
        return;
      }
      if (player.isPlayable()) await player.pause();
      state = TvPlaybackState.loading;
      rendered = false;
      notifyListeners();
      await refreshStream?.call();
      if (generation == _generation) {
        // TvStore 在刷新成功后会通知页面重建播放器。地址请求完成时新
        // 播放任务通常还没有首帧，不能用 rendered=false 把正常恢复判成
        // error；后续 play() 的起播 watchdog 会统一判断真正的失败。
        DiagnosticsStore.record('video_stall_refresh_requested', {});
        if (generation == _generation && !_disposed && !rendered) {
          _startRecoveryWatchdog(generation, '视频画面停滞，重新连接超时');
        }
      }
    } catch (error, stack) {
      if (generation == _generation) {
        try {
          if (player.isPlayable()) await player.stop();
        } catch (_) {
          // Keep the original playback error for diagnostics.
        }
        _setError('视频画面停滞，自动恢复失败', error, stack);
      }
    } finally {
      _stallRecoveryInFlight = false;
    }
  }

  Future<void> play(TvStream stream) async {
    if (_backgroundPaused) return;
    final generation = ++_generation;
    _watchdog?.cancel();
    // 前一次 prepare 失败不能让 Future 队列进入 rejected 状态，否则后续
    // 切台会全部跳过。先消费旧错误，再执行本次播放。
    _queue = _queue.then<void>(
      (_) => _playQueued(stream, generation),
      onError: (Object error, StackTrace stack) {
        _logger.warning('清理上一次播放队列错误：${error.runtimeType}');
        return _playQueued(stream, generation);
      },
    );
    return _queue;
  }

  /// 切台、切清晰度或进入回看时，Store 会先清空 stream 再请求新地址。
  /// 这段窗口不能继续显示旧的 Surface，也不能让旧的 prepare 任务继续
  /// 往音频轨道写数据；把 reset 排进同一个原生操作队列，保证下一次 play
  /// 一定发生在旧实例清理之后。
  Future<void> resetForStreamChange() {
    if (_disposed) return Future<void>.value();
    final pending = _streamResetFuture;
    if (pending != null) return pending;
    ++_generation;
    _watchdog?.cancel();
    _activeStream = null;
    _fallbackInFlight = false;
    _refreshRecoveryInFlight = false;
    _stallRecoveryInFlight = false;
    _lastRefreshRecoveryAt = null;
    currentUrl = '';
    errorMessage = null;
    rendered = false;
    resolution = Size.zero;
    aspectRatio = null;
    state = TvPlaybackState.loading;
    DiagnosticsStore.record('stream_change_reset', {});
    notifyListeners();
    Future<void> reset() async {
      if (_disposed) return;
      try {
        if (player.state != FijkState.idle && player.state != FijkState.end) {
          await player.reset();
        }
      } catch (error, stack) {
        _logger.warning('切换播放源时重置播放器失败：${error.runtimeType}');
        _logger.debug(stack);
      }
      if (!_disposed) notifyListeners();
    }
    final operation = _queue.then<void>((_) => reset(), onError: (Object error, StackTrace stack) {
      _logger.warning('清理上一次播放队列错误：${error.runtimeType}');
      return reset();
    });
    _queue = operation;
    _streamResetFuture = operation.whenComplete(() {
      _streamResetFuture = null;
    });
    return _streamResetFuture!;
  }

  Future<void> _playQueued(TvStream stream, int generation) async {
    if (_disposed || generation != _generation) return;
    state = TvPlaybackState.loading;
    errorMessage = null;
    rendered = false;
    _activeStream = stream;
    _candidateIndex = 0;
    _fallbackInFlight = false;
    _refreshRecoveryInFlight = false;
    currentUrl = _candidateAt(stream, 0);
    _completionRecoveryInFlight = false;
    _completionReported = false;
    _liveStreamEnded = false;
    _bufferingState = false;
    _bufferingSince = null;
    _lastPosition = Duration.zero;
    _lastPositionChangedAt = DateTime.now();
    _playRequestedAt = DateTime.now();
    firstVideoFrameDelayMs = null;
    _zeroVideoFpsSince = null;
    _videoMetricsSupported = false;
    _lastProxyMediaFailures = 0;
    videoDecodeFps = 0;
    videoOutputFps = 0;
    videoCachedDurationMs = null;
    audioCachedDurationMs = null;
    videoCachedBytes = null;
    audioCachedBytes = null;
    videoCachedPackets = null;
    audioCachedPackets = null;
    dropFrameRate = 0;
    videoDecoder = null;
    seekLoadDurationMs = null;
    _stallRecoveryInFlight = false;
    _lastNativeEvent = 'prepare';
    notifyListeners();
    _startPrepareWatchdog(generation);
    try {
      await _prepareCandidate(stream, generation);
    } catch (error, stack) {
      if (generation == _generation) await _tryNextCandidate(generation, '播放器启动失败', error, stack);
    }
  }

  String _candidateAt(TvStream stream, int index) {
    if (stream.candidates.isEmpty) return stream.url;
    return stream.candidates[index.clamp(0, stream.candidates.length - 1).toInt()];
  }

  Future<void> _prepareCandidate(TvStream stream, int generation) async {
    if (generation != _generation || _disposed || _backgroundPaused) return;
    if (player.state != FijkState.idle) await player.reset();
    await _applyOptions(quality: stream.quality);
    final referer = stream.headers['Referer'] ?? stream.headers['referer'] ?? '';
    currentUrl = _candidateAt(stream, _candidateIndex);
    await player.setOption(FijkOption.formatCategory, 'referer', referer);
    await player.setOption(FijkOption.formatCategory, 'user_agent', 'Mozilla/5.0 (Linux; Android 4.4; TV) AppleWebKit/537.36 Chrome/80 Safari/537.36');
    if (generation != _generation) return;
    // 直播和回看都经过代理。回看地址同样带短时令牌，且清单中的相对
    // 分片和鉴权参数需要统一改写；直接把回看 URL 交给 IJK 会在播放
    // 一段时间后失效，也无法进入分片诊断和备用 CDN 切换。
    final proxyUrl = hlsProxy?.playlistUrlFor(_candidateIndex);
    await player.setDataSource(proxyUrl ?? currentUrl);
    if (generation != _generation) return;
    await player.prepareAsync();
    if (generation != _generation) return;
  }

  void _startPrepareWatchdog(int generation) {
    _watchdog?.cancel();
    _watchdog = Timer(_prepareWatchdogDuration, () {
      if (!_disposed && generation == _generation && !rendered) unawaited(_tryNextCandidate(generation, '起播超时'));
    });
  }

  void _startRecoveryWatchdog(int generation, String message) {
    _watchdog?.cancel();
    _watchdog = Timer(_prepareWatchdogDuration, () {
      if (!_disposed && generation == _generation && !rendered && !_refreshRecoveryInFlight) {
        _setError(message, null, null);
      }
    });
  }

  Future<void> _tryNextCandidate(int generation, String message, [Object? error, StackTrace? stack]) async {
    if (_fallbackInFlight || generation != _generation || _disposed) return;
    final stream = _activeStream;
    if (!autoRetry || stream == null || _candidateIndex + 1 >= stream.candidates.length) {
      if (autoRetry && refreshStream != null && !_refreshRecoveryInFlight) {
        final now = DateTime.now();
        final lastRefresh = _lastRefreshRecoveryAt;
        if (lastRefresh != null && now.difference(lastRefresh) < const Duration(seconds: 6)) {
          DiagnosticsStore.record('playback_retry_suppressed', {
            'reason': message,
            'cooldownMs': 6000 - now.difference(lastRefresh).inMilliseconds,
          });
          if (state != TvPlaybackState.error) _setError('直播流暂时不可用，等待地址冷却', error, stack);
          return;
        }
        _lastRefreshRecoveryAt = now;
        _refreshRecoveryInFlight = true;
        _watchdog?.cancel();
        state = TvPlaybackState.loading;
        rendered = false;
        errorMessage = null;
        DiagnosticsStore.record('playback_retry_refresh', {
          'generation': generation,
          'reason': message,
          'candidateCount': stream?.candidates.length ?? 0,
        });
        try {
          await refreshStream!.call();
          // Store 成功刷新后会通知页面启动新的 play()，但地址请求完成时
          // 新播放器通常还没有首帧。不要在这里提前置 error，交给起播
          // watchdog 和下一轮地址刷新判断真正失败。
          if (generation == _generation && !_disposed) {
            notifyListeners();
            if (!rendered) _startRecoveryWatchdog(generation, message);
          }
        } catch (refreshError, refreshStack) {
          if (generation == _generation && !_disposed) {
            _setError('播放地址刷新失败', refreshError, refreshStack);
          }
        } finally {
          _refreshRecoveryInFlight = false;
        }
        return;
      }
      _setError(message, error, stack);
      return;
    }
    _fallbackInFlight = true;
    _watchdog?.cancel();
    _startPrepareWatchdog(generation);
    _candidateIndex++;
    rendered = false;
    _logger.warning('$message，切换第 ${_candidateIndex + 1} 个播放地址');
    try {
      await _prepareCandidate(stream, generation);
    } catch (nextError, nextStack) {
      _fallbackInFlight = false;
      await _tryNextCandidate(generation, '备用播放地址启动失败', nextError, nextStack);
      return;
    }
    _fallbackInFlight = false;
    _refreshRecoveryInFlight = false;
  }

  Future<void> _applyOptions({TvQuality quality = TvQuality.high}) async {
    // 1080p 是默认目标。输入缓冲只增加到 12 MiB，避免老电视在长时间
    // 播放时因为直播分片较大频繁耗尽缓冲；720p 仍保持较小的内存占用。
    // fast 和两路解码线程减少 FFmpeg 软件解码的无效工作，仍然关闭硬解。
    final highQuality = quality == TvQuality.high;
    maxBufferBytes = highQuality ? 12 * 1024 * 1024 : 6 * 1024 * 1024;
    codecTuning = 'fast=1;threads=2;framedrop=1';
    final options = FijkOption()
      ..setHostOption('request-screen-on', 1)
      // 央视频媒体清单已经由本地代理拍平；降低探测窗口可以避免老电视
      // 首次进入时无意义地等待数秒。
      ..setFormatOption('analyzeduration', 500000)
      ..setFormatOption('probesize', 1 * 1024 * 1024)
      ..setFormatOption('rw_timeout', 10 * 1000000)
      ..setFormatOption('timeout', 10 * 1000000)
      ..setFormatOption('reconnect', 1)
      // infbuf=1 会让输入缓存无限增长；在 API19 电视上会表现为先能播，
      // 几十秒后音视频一起停住。使用有限缓存配合轻度丢帧，避免内存堆积。
      ..setFormatOption('max-buffer-size', maxBufferBytes)
      // 直播流的首个关键帧可能晚于首个音频包。打开 IJK 缓冲，避免软件
      // 解码器在关键帧到达前把损坏帧直接送到 SurfaceTexture。
      ..setPlayerOption('packet-buffering', 1)
      ..setPlayerOption('infbuf', 0)
      // 允许软件解码器在落后时丢弃可恢复帧，优先保持音视频时钟继续走。
      ..setPlayerOption('framedrop', 1)
      // 不设置 skip_loop_filter/skip_frame。当前随包 IJK 的 FFmpeg 选项
      // 解析器不接受 nonref 字符串；用 framedrop 控制追赶直播延迟，
      // 保持目标分辨率和画面连续性。
      ..setCodecOption('fast', 1)
      ..setCodecOption('threads', 2)
      ..setPlayerOption('mediacodec', 0)
      ..setPlayerOption('start-on-prepared', 1);
    try {
      await player.applyOptions(options);
    } catch (error, stack) {
      _logger.error('下发软件解码选项失败', error, stack);
    }
  }

  void _onPlayerChanged() {
    if (_disposed || _backgroundPaused) return;
    final value = player.value;
    _lastNativeEvent = player.state.name;
    DiagnosticsStore.record('player_state', {
      'state': player.state.name,
      'audioRendered': value.audioRenderStart,
      'videoRendered': value.videoRenderStart,
      'completed': value.completed,
      'positionMs': player.currentPos.inMilliseconds,
      'bufferPercent': player.bufferPercent,
      'buffering': player.isBuffering,
    });
    final position = player.currentPos;
    if (position != _lastPosition) {
      _lastPosition = position;
      _lastPositionChangedAt = DateTime.now();
    }
    if (value.videoRenderStart && !rendered) {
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
    final size = value.size;
    if (size != null && size.width > 0 && size.height > 0) {
      resolution = size;
      aspectRatio = size.aspectRatio;
    }
    if (player.state == FijkState.idle || player.state == FijkState.initialized || player.state == FijkState.asyncPreparing || (player.state == FijkState.prepared && !value.videoRenderStart)) {
      if (state != TvPlaybackState.loading && state != TvPlaybackState.completed) {
        state = TvPlaybackState.loading;
        notifyListeners();
      }
    }
    if ((player.state == FijkState.prepared || player.state == FijkState.started) && value.videoRenderStart) {
      if (state != TvPlaybackState.playing) {
        state = TvPlaybackState.playing;
        _watchdog?.cancel();
        notifyListeners();
      }
    }
    if (player.state == FijkState.completed) {
      if (_activeStream?.catchup == true && !_completionReported) {
        _completionReported = true;
        state = TvPlaybackState.completed;
        errorMessage = '回看已结束';
        _logger.info('回看播放结束');
        notifyListeners();
      } else if (!_completionRecoveryInFlight) {
        _completionRecoveryInFlight = true;
        _liveStreamEnded = true;
        _logger.warning('直播流意外结束，准备重新连接');
        DiagnosticsStore.record('live_stream_ended', {'positionMs': player.currentPos.inMilliseconds});
        notifyListeners();
        unawaited(_recoverCompletedLive());
      }
    }
    if (player.state == FijkState.error) unawaited(_tryNextCandidate(_generation, '直播流播放失败'));
  }

  Future<void> _recoverCompletedLive() async {
    final generation = _generation;
    if (_activeStream == null || _disposed || _backgroundPaused) return;
    try {
      state = TvPlaybackState.loading;
      rendered = false;
      notifyListeners();
      await refreshStream?.call();
      if (generation == _generation) DiagnosticsStore.record('live_stream_refresh_requested', {});
    } catch (error, stack) {
      if (generation == _generation) _setError('直播流结束后恢复失败', error, stack);
    } finally {
      _completionRecoveryInFlight = false;
    }
  }

  void _setError(String message, [Object? error, StackTrace? stack]) {
    _watchdog?.cancel();
    state = TvPlaybackState.error;
    errorMessage = message;
    _logger.error(message, error, stack);
    notifyListeners();
  }

  /// 后台时停止原生播放；回到前台后获取新地址并启动一个播放器实例。
  Future<void> pauseForBackground() {
    if (_disposed) return Future<void>.value();
    if (_backgroundPaused) return _backgroundPauseFuture ?? Future<void>.value();
    _backgroundPaused = true;
    _generation++;
    _watchdog?.cancel();
    _metricsTimer?.cancel();
    // 页面在生命周期回调前可能已经排入 stream reset。后台停止也必须
    // 使用同一条原生操作队列，避免 reset/prepare 与 stop 并发触发 API19
    // IJK 的 native 状态竞态。
    final operation = _queue.then<void>(
      (_) => _stopForBackground(),
      onError: (Object error, StackTrace stack) {
        _logger.warning('清理播放队列错误，继续后台停止：${error.runtimeType}');
        return _stopForBackground();
      },
    );
    _queue = operation;
    return _backgroundPauseFuture = operation;
  }

  Future<void> _stopForBackground() async {
    final nativeState = player.state;
    // 先静音再停止。老 IJK 在 stop/reset 返回后可能还有一小段音频尾巴，
    // 这一步保证切到后台后不会继续出声；恢复前台时再恢复音量。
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
    await _backgroundPauseFuture;
    if (_disposed || !_backgroundPaused) return;
    _backgroundPaused = false;
    _backgroundPauseFuture = null;
    if (_mutedForBackground) {
      try {
        await player.setVolume(1);
      } catch (error, stack) {
        _logger.warning('前台恢复播放器音量失败：${error.runtimeType}');
        _logger.debug(stack);
      }
      _mutedForBackground = false;
    }
    if (_metricsTimer == null || !_metricsTimer!.isActive) {
      _metricsTimer = Timer.periodic(const Duration(seconds: 3), (_) => unawaited(_sampleVideoMetrics()));
    }
    // TvStore resolves a fresh short-lived URL on resume; TvPage starts exactly
    // one new player instance when that result arrives.
    notifyListeners();
  }

  Future<void> disposePlayer() {
    if (_disposeFuture != null) return _disposeFuture!;
    _disposed = true;
    _backgroundPaused = true;
    _generation++;
    _activeStream = null;
    _fallbackInFlight = false;
    _watchdog?.cancel();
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
      await _queue.timeout(const Duration(seconds: 2));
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
      // Android 4.4 的 stop/release 有异步音频尾巴，先静音可避免返回键
      // 退出后旧 IJK 实例继续出声，重新进入时与新实例叠加。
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
