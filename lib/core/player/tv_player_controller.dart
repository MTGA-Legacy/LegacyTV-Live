import 'dart:async';
import 'dart:ui';

import 'package:fijkplayer_ijkfix/fijkplayer_ijkfix.dart';
import 'package:flutter/foundation.dart';

import '../log/logger.dart';
import '../tv/models.dart';

enum TvPlaybackState { idle, loading, playing, error }

/// Android 4.4 播放控制器。
///
/// 只保留 IJK/FFmpeg 软件解码路径。播放器选项集中在这里，页面不需要知道
/// mediacodec、缓冲或原生状态细节；以后替换内核时也只改这一层。
class TvPlayerController extends ChangeNotifier {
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
  Timer? _watchdog;
  Future<void> _queue = Future<void>.value();

  String get decoderMode => 'software';
  bool get hardwareDecodeEnabled => false;
  bool get hardwareDecodeFallback => false;
  bool get backgroundPaused => _backgroundPaused;

  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;
    _disposed = false;
    player.addListener(_onPlayerChanged);
    await _applyOptions();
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
    await player.setDataSource(currentUrl);
    if (generation != _generation) return;
    await player.prepareAsync();
    if (generation != _generation) return;
    _watchdog?.cancel();
    _watchdog = Timer(const Duration(seconds: 18), () {
      if (!_disposed && generation == _generation && !rendered) unawaited(_tryNextCandidate(generation, '起播超时'));
    });
  }

  Future<void> _tryNextCandidate(int generation, String message, [Object? error, StackTrace? stack]) async {
    if (_fallbackInFlight || generation != _generation || _disposed) return;
    final stream = _activeStream;
    if (stream == null || _candidateIndex + 1 >= stream.candidates.length) {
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
    if (value.videoRenderStart && !rendered) {
      rendered = true;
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
    if (player.state == FijkState.prepared || player.state == FijkState.started) {
      if (state != TvPlaybackState.playing) {
        state = TvPlaybackState.playing;
        _watchdog?.cancel();
        notifyListeners();
      }
    }
    if (player.state == FijkState.error) unawaited(_tryNextCandidate(_generation, '直播流播放失败'));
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
    _wasPlayingBeforePause = player.isPlayable() && player.state == FijkState.started;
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
    if (_wasPlayingBeforePause && player.state == FijkState.paused) {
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
