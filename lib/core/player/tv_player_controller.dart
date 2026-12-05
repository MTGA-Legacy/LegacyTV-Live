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
  bool _backgroundPaused = false;
  bool _wasPlayingBeforePause = false;
  bool _completionRecoveryInFlight = false;
  bool _completionReported = false;
  bool _liveStreamEnded = false;
  bool _bufferingState = false;
  Duration _lastPosition = Duration.zero;
  DateTime? _lastPositionChangedAt;
  String? _lastNativeEvent;
  Timer? _watchdog;
  StreamSubscription<Duration>? _positionSubscription;
  StreamSubscription<bool>? _bufferStateSubscription;
  StreamSubscription<int>? _bufferPercentSubscription;
  Future<void> _queue = Future<void>.value();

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
  bool get videoStalled => state == TvPlaybackState.playing && audioRendered && videoRendered && (_activeStream?.catchup == true || currentPosition > Duration.zero) && positionAgeMs != null && positionAgeMs! >= 3000;
  String get diagnosis {
    if (completed && _activeStream?.catchup == true) return 'catchup_completed';
    if (_liveStreamEnded) return 'live_stream_ended';
    if (state == TvPlaybackState.loading && buffering) return 'network_buffering';
    if (videoStalled && buffering) return 'network_buffering';
    if (videoStalled) return 'video_decode_stalled';
    if (state == TvPlaybackState.error) return 'player_error';
    return 'healthy';
  }

  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;
    _disposed = false;
    player.addListener(_onPlayerChanged);
    _positionSubscription = player.onCurrentPosUpdate.listen(_onPositionUpdate);
    _bufferStateSubscription = player.onBufferStateUpdate.listen((buffering) {
      _bufferingState = buffering;
      DiagnosticsStore.record('buffer_state', {'buffering': buffering});
      if (!_disposed && !_backgroundPaused) notifyListeners();
    });
    _bufferPercentSubscription = player.onBufferPercentUpdate.listen((percent) {
      DiagnosticsStore.record('buffer_percent', {'percent': percent});
    });
    await _applyOptions();
  }

  bool autoRetry = true;

  void _onPositionUpdate(Duration position) {
    if (position != _lastPosition) {
      _lastPosition = position;
      _lastPositionChangedAt = DateTime.now();
    }
  }

  Future<void> play(TvStream stream) async {
    if (_backgroundPaused) return;
    final generation = ++_generation;
    _watchdog?.cancel();
    _queue = _queue.then((_) => _playQueued(stream, generation));
    return _queue;
  }

  Future<void> _playQueued(TvStream stream, int generation) async {
    if (_disposed || generation != _generation) return;
    state = TvPlaybackState.loading;
    errorMessage = null;
    rendered = false;
    _activeStream = stream;
    _candidateIndex = 0;
    _fallbackInFlight = false;
    currentUrl = _candidateAt(stream, 0);
    _completionRecoveryInFlight = false;
    _completionReported = false;
    _liveStreamEnded = false;
    _bufferingState = false;
    _lastPosition = Duration.zero;
    _lastPositionChangedAt = DateTime.now();
    _lastNativeEvent = 'prepare';
    notifyListeners();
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
    await _applyOptions();
    final referer = stream.headers['Referer'] ?? stream.headers['referer'] ?? '';
    currentUrl = _candidateAt(stream, _candidateIndex);
    await player.setOption(FijkOption.formatCategory, 'referer', referer);
    await player.setOption(FijkOption.formatCategory, 'user_agent', 'Mozilla/5.0 (Linux; Android 4.4; TV) AppleWebKit/537.36 Chrome/80 Safari/537.36');
    if (generation != _generation) return;
    final proxyUrl = !stream.catchup && _candidateIndex == 0 ? hlsProxy?.playlistUrl : null;
    await player.setDataSource(proxyUrl ?? currentUrl);
    if (generation != _generation) return;
    await player.prepareAsync();
    if (generation != _generation) return;
    _watchdog?.cancel();
    _watchdog = Timer(const Duration(seconds: 18), () {
      if (!_disposed && generation == _generation && !rendered) unawaited(_tryNextCandidate(generation, '起播超时'));
    });
  }

  TvPlayerController({this.hlsProxy});

  Future<void> _tryNextCandidate(int generation, String message, [Object? error, StackTrace? stack]) async {
    if (_fallbackInFlight || generation != _generation || _disposed) return;
    final stream = _activeStream;
    if (!autoRetry || stream == null || _candidateIndex + 1 >= stream.candidates.length) {
      _setError(message, error, stack);
      return;
    }
    _fallbackInFlight = true;
    _watchdog?.cancel();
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
  }

  Future<void> _applyOptions() async {
    final options = FijkOption()
      ..setHostOption('request-screen-on', 1)
      ..setFormatOption('analyzeduration', 2000000)
      ..setFormatOption('probesize', 5 * 1024 * 1024)
      ..setFormatOption('rw_timeout', 10 * 1000000)
      ..setFormatOption('timeout', 10 * 1000000)
      ..setFormatOption('reconnect', 1)
      ..setFormatOption('max-buffer-size', 2 * 1024 * 1024)
      // 直播流的首个关键帧可能晚于首个音频包。打开 IJK 缓冲，避免软件
      // 解码器在关键帧到达前把损坏帧直接送到 SurfaceTexture。
      ..setPlayerOption('packet-buffering', 1)
      ..setPlayerOption('infbuf', 1)
      // 轻度丢帧只用于追赶直播延迟，避免高丢帧导致画面出现块状损坏。
      ..setPlayerOption('framedrop', 1)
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
      _liveStreamEnded = false;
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
    final stream = _activeStream;
    if (stream == null || _disposed || _backgroundPaused) return;
    try {
      state = TvPlaybackState.loading;
      rendered = false;
      notifyListeners();
      await _prepareCandidate(stream, generation);
    } catch (error, stack) {
      if (generation == _generation) await _tryNextCandidate(generation, '直播流结束后恢复失败', error, stack);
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

  /// 暂停后台播放但保留当前播放器和位置，回到前台后继续播放。
  Future<void> pauseForBackground() async {
    if (_disposed || _backgroundPaused) return;
    _backgroundPaused = true;
    _generation++;
    _watchdog?.cancel();
    _wasPlayingBeforePause = player.isPlayable() && (player.state == FijkState.started || player.state == FijkState.prepared);
    if (player.isPlayable()) {
      try {
        await player.pause();
      } catch (error, stack) {
        _logger.warning('后台暂停播放器失败：$error');
        _logger.debug(stack);
      }
    }
    notifyListeners();
  }

  /// 回到前台后恢复暂停的播放器；若播放器已进入错误态，由地址刷新触发重新播放。
  Future<void> resumeFromBackground() async {
    if (_disposed || !_backgroundPaused) return;
    _backgroundPaused = false;
    if (_wasPlayingBeforePause && (player.state == FijkState.paused || player.state == FijkState.prepared)) {
      try {
        await player.start();
      } catch (error, stack) {
        _logger.warning('前台恢复播放器失败：$error');
        _logger.debug(stack);
      }
    }
    _wasPlayingBeforePause = false;
    notifyListeners();
  }

  Future<void> disposePlayer() async {
    if (_disposed) return;
    _disposed = true;
    _backgroundPaused = true;
    _generation++;
    _activeStream = null;
    _fallbackInFlight = false;
    _watchdog?.cancel();
    await _positionSubscription?.cancel();
    _positionSubscription = null;
    await _bufferStateSubscription?.cancel();
    _bufferStateSubscription = null;
    await _bufferPercentSubscription?.cancel();
    _bufferPercentSubscription = null;
    player.removeListener(_onPlayerChanged);
    try {
      if (player.state != FijkState.idle) await player.stop();
      await player.release();
    } catch (error, stack) {
      _logger.error('释放播放器失败', error, stack);
    }
    super.dispose();
  }
}
