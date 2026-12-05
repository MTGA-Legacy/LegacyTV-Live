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
  Timer? _watchdog;
  Future<void> _queue = Future<void>.value();

  String get decoderMode => 'software';
  bool get hardwareDecodeEnabled => false;
  bool get hardwareDecodeFallback => false;

  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;
    _disposed = false;
    player.addListener(_onPlayerChanged);
    await _applyOptions();
  }

  Future<void> play(TvStream stream) async {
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
    currentUrl = stream.url;
    notifyListeners();
    try {
      if (player.state != FijkState.idle) await player.reset();
      await _applyOptions();
      final referer = stream.headers['Referer'] ?? stream.headers['referer'] ?? '';
      await player.setOption(FijkOption.formatCategory, 'referer', referer);
      await player.setOption(FijkOption.formatCategory, 'user_agent', 'Mozilla/5.0 (Linux; Android 4.4; TV) AppleWebKit/537.36 Chrome/80 Safari/537.36');
      if (generation != _generation) return;
      await player.setDataSource(stream.url);
      if (generation != _generation) return;
      await player.prepareAsync();
      if (generation != _generation) return;
      _watchdog = Timer(const Duration(seconds: 18), () {
        if (!_disposed && generation == _generation && !rendered) {
          _setError('起播超时');
        }
      });
    } catch (error, stack) {
      if (generation == _generation) _setError('播放器启动失败', error, stack);
    }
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
    if (_disposed) return;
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
    if (player.state == FijkState.error) _setError('直播流播放失败');
  }

  void _setError(String message, [Object? error, StackTrace? stack]) {
    _watchdog?.cancel();
    state = TvPlaybackState.error;
    errorMessage = message;
    _logger.error(message, error, stack);
    notifyListeners();
  }

  Future<void> disposePlayer() async {
    if (_disposed) return;
    _disposed = true;
    _generation++;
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
