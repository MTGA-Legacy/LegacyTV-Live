import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../log/logger.dart';
import '../settings/preferences.dart';
import 'models.dart';
import '../debug/diagnostics.dart';

class TvStore extends ChangeNotifier {
  TvProvider provider;
  final TvProviderRegistry registry;
  final _logger = LoggerStore.create('频道');

  List<TvChannel> channels = const [];
  TvChannel? current;
  TvStream? stream;
  List<TvProgram> programs = const [];
  TvProgram? selectedProgram;
  bool loading = true;
  String? error;
  bool resolving = false;
  Timer? _refreshTimer;
  int _resolveGeneration = 0;
  DateTime? _playbackBase;
  DateTime? _playbackStartedAt;
  bool _backgroundPaused = false;
  DateTime? _lastResolveAt;
  DateTime? _nextRefreshAt;
  DateTime? _programsLoadedAt;
  String? _programRefreshKey;
  String? _lastResolveResult;
  String? _lastResolveError;
  int? _lastResolveDurationMs;
  bool _replayAfterResume = false;
  bool _streamNeedsRestart = false;
  bool _skipCacheUntilReady = false;
  bool _catchupFinished = false;
  bool _disposed = false;
  int _loadGeneration = 0;
  Future<void> _resolveQueue = Future<void>.value();
  Future<void>? _queuedResolveFuture;
  String? _queuedResolveKey;
  int? _queuedResolveGeneration;

  TvStore({required this.provider, TvProviderRegistry? registry}) : registry = registry ?? TvProviderRegistry([provider]);

  TvQuality get quality => TvPreferences.quality;
  bool get autoRetry => TvPreferences.autoRetry;

  List<String> get groups => channels.map((e) => e.group).toSet().toList(growable: false);
  List<TvChannel> channelsIn(String group) => channels.where((e) => e.group == group).toList(growable: false);

  TvProgram? get currentProgram {
    if (isCatchup && selectedProgram != null) return selectedProgram;
    final now = DateTime.now();
    final current = _findCurrentProgram(programs, now);
    if (current != null) return current;
    return programs.isEmpty ? null : programs.first;
  }

  TvProgram? _findCurrentProgram(List<TvProgram> entries, DateTime now) {
    for (final program in entries) {
      final start = program.start;
      final end = program.end;
      if (start != null && end != null && !now.isBefore(start) && now.isBefore(end)) return program;
      final nested = _findCurrentProgram(program.children, now);
      if (nested != null) return nested;
    }
    return null;
  }

  bool get catchupFinished => _catchupFinished;
  bool get isCatchup => _playbackBase != null || stream?.catchup == true;
  DateTime? get catchupPosition {
    final base = _playbackBase ?? stream?.playbackTime;
    final started = _playbackStartedAt;
    return base == null || started == null ? base : base.add(DateTime.now().difference(started));
  }

  void finishCatchup() {
    if (!isCatchup || _catchupFinished) return;
    _catchupFinished = true;
    _refreshTimer?.cancel();
    _nextRefreshAt = null;
    _resolveGeneration++;
    resolving = false;
    _playbackBase = catchupPosition;
    _playbackStartedAt = null;
  }

  DateTime? get playbackTime => stream?.playbackTime;
  DateTime? get playbackStartedAt => _playbackStartedAt;
  DateTime? get lastResolveAt => _lastResolveAt;
  DateTime? get nextRefreshAt => _nextRefreshAt;
  String? get lastResolveResult => _lastResolveResult;
  String? get lastResolveError => _lastResolveError;
  int? get lastResolveDurationMs => _lastResolveDurationMs;
  bool get replayAfterResume => _replayAfterResume;
  bool get streamNeedsRestart => _streamNeedsRestart;
  Map<String, dynamic>? get recentRequest {
    final channel = current;
    if (channel == null) return null;
    final payload = TvPreferences.recentRequest(provider.id, channel.id);
    if (payload == null) return null;
    final streamPayload = payload['stream'];
    if (streamPayload is! Map) return {'savedAt': payload['savedAt']};
    final stream = Map<String, dynamic>.from(streamPayload);
    final url = Uri.tryParse('${stream['url'] ?? ''}');
    return {
      'savedAt': payload['savedAt'],
      'source': stream['source'],
      'host': url?.host,
      'candidateCount': stream['candidates'] is List ? (stream['candidates'] as List).length : 0,
      'catchup': stream['catchup'] == true,
      'expiresAt': stream['expiresAt'],
    };
  }

  bool get _programsNeedRefresh => programs.isEmpty || _programsLoadedAt == null || DateTime.now().difference(_programsLoadedAt!) >= const Duration(minutes: 5);

  Future<void> load() async {
    if (_disposed) return;
    final generation = ++_loadGeneration;
    final loadProvider = provider;
    final providerId = loadProvider.id;
    loading = true;
    error = null;
    _notifyListeners();
    try {
      channels = await loadProvider.listChannels();
      if (_disposed || generation != _loadGeneration || provider != loadProvider) return;
      if (channels.isEmpty) throw StateError('频道目录为空');
      await TvPreferences.saveChannels(providerId, channels.map((channel) => channel.toJson()).toList(growable: false));
      if (_disposed || generation != _loadGeneration || provider != loadProvider) return;
      final saved = TvPreferences.lastChannel;
      current = channels.firstWhere((e) => e.channelNumber == saved, orElse: () => channels.first);
      await resolveCurrent();
    } catch (e, st) {
      if (_disposed || generation != _loadGeneration || provider != loadProvider) return;
      final cached = _cachedChannels();
      if (cached.isNotEmpty) {
        channels = cached;
        final saved = TvPreferences.lastChannel;
        current = channels.firstWhere((e) => e.channelNumber == saved, orElse: () => channels.first);
        _logger.warning('频道目录请求失败，使用本地缓存');
        await resolveCurrent();
      } else {
        error = '频道目录加载失败';
        _logger.error(error, e, st);
      }
    } finally {
      if (!_disposed && generation == _loadGeneration && provider == loadProvider) {
        loading = false;
        _notifyListeners();
      }
    }
  }

  Future<void> select(TvChannel channel) async {
    if (_disposed) return;
    _refreshTimer?.cancel();
    _resolveGeneration++;
    error = null;
    current = channel;
    TvPreferences.lastChannel = channel.channelNumber;
    stream = null;
    _streamNeedsRestart = true;
    programs = const [];
    _programsLoadedAt = null;
    selectedProgram = null;
    _catchupFinished = false;
    _skipCacheUntilReady = false;
    _playbackBase = null;
    _playbackStartedAt = null;
    _programRefreshKey = null;
    _notifyListeners();
    await resolveCurrent();
  }

  Future<void> selectProvider(String id) async {
    if (_disposed) return;
    final next = registry[id];
    if (next == null || next.id == provider.id) return;
    final previous = provider;
    _refreshTimer?.cancel();
    _resolveGeneration++;
    _programRefreshKey = null;
    provider = next;
    TvPreferences.providerId = next.id;
    channels = const [];
    current = null;
    stream = null;
    _streamNeedsRestart = true;
    programs = const [];
    _programsLoadedAt = null;
    selectedProgram = null;
    _catchupFinished = false;
    _skipCacheUntilReady = false;
    _playbackBase = null;
    _playbackStartedAt = null;
    await _closeProviderInstance(previous);
    await load();
  }

  Future<void> setQuality(TvQuality value) async {
    if (_disposed) return;
    if (TvPreferences.quality == value) return;
    // 让已经在网络中的旧清晰度请求失效，避免它返回后覆盖新的 1080p/720p
    // 选择。真正的请求仍由串行队列执行，避免同时打爆短时令牌。
    _resolveGeneration++;
    TvPreferences.quality = value;
    if (current == null || _catchupFinished) return;
    final playback = catchupPosition;
    _refreshTimer?.cancel();
    stream = null;
    _streamNeedsRestart = true;
    _notifyListeners();
    await resolveCurrent(playbackTime: playback, force: true);
  }

  void setAutoRetry(bool value) {
    if (_disposed) return;
    TvPreferences.autoRetry = value;
    if (stream == null && current != null && !_catchupFinished) {
      _scheduleRefresh(current!, catchupPosition);
    }
    _notifyListeners();
  }

  Future<void> clearProgramCache() async {
    if (_disposed) return;
    await TvPreferences.clearCache();
    _programsLoadedAt = null;
    _notifyListeners();
  }

  /// 节目单为空时由电视页面触发一次轻量重试，不影响当前播放地址。
  Future<void> retryPrograms() async {
    if (_disposed || current == null) return;
    final channel = current!;
    final providerId = provider.id;
    _programsLoadedAt = null;
    _programRefreshKey = null;
    final loaded = await _loadPrograms(channel, providerId);
    if (_disposed || current != channel || provider.id != providerId) return;
    if (loaded.isNotEmpty) {
      programs = loaded;
      _programsLoadedAt = DateTime.now();
    }
    _notifyListeners();
  }

  Future<void> playProgram(TvProgram program) async {
    if (_disposed) return;
    final channel = current;
    if (channel == null || program.start == null) return;
    _refreshTimer?.cancel();
    _resolveGeneration++;
    _catchupFinished = false;
    _playbackBase = program.start;
    _playbackStartedAt = DateTime.now();
    selectedProgram = program;
    stream = null;
    _streamNeedsRestart = true;
    error = null;
    _notifyListeners();
    await resolveCurrent(playbackTime: program.start);
  }

  Future<void> returnToLive() async {
    if (_disposed) return;
    _refreshTimer?.cancel();
    _resolveGeneration++;
    _catchupFinished = false;
    _skipCacheUntilReady = false;
    _playbackBase = null;
    _playbackStartedAt = null;
    selectedProgram = null;
    stream = null;
    _streamNeedsRestart = true;
    error = null;
    _notifyListeners();
    await resolveCurrent();
  }

  Future<void> retryCurrentStream() async {
    if (_disposed || _backgroundPaused || _catchupFinished) return;
    if (current == null) return load();
    final playback = catchupPosition;
    _refreshTimer?.cancel();
    _resolveGeneration++;
    // 故障重连和冷启动不同。清除失效地址并禁止从偏好缓存立即取回同一地址。
    _skipCacheUntilReady = true;
    stream = null;
    _streamNeedsRestart = true;
    _lastResolveResult = 'retry_pending';
    error = null;
    resolving = true;
    _notifyListeners();
    await resolveCurrent(playbackTime: playback, force: true);
  }

  /// 将地址解析串行化，并合并同一频道、同一清晰度、同一回看位置的并发请求。
  /// 播放器超时、定时续期和页面操作可能同时触发解析；如果让它们并行，
  /// 央视频的短时令牌会被快速替换，代理拿到的清单也会互相覆盖。
  Future<void> resolveCurrent({DateTime? playbackTime, bool force = false}) {
    if (_disposed || _backgroundPaused || _catchupFinished || current == null) return Future<void>.value();
    final requestedChannel = current!;
    final requestedProvider = provider;
    final requestedQuality = quality;
    final channelId = requestedChannel.id;
    final playbackKey = playbackTime?.millisecondsSinceEpoch;
    final requestKey = '${requestedProvider.id}|$channelId|${requestedQuality.key}|${playbackKey ?? 'live'}';
    final queued = _queuedResolveFuture;
    if (!force && queued != null && _queuedResolveGeneration == _resolveGeneration && _queuedResolveKey == requestKey) return queued;

    final generation = ++_resolveGeneration;
    final operation = _resolveQueue.then<void>(
      (_) => _resolveCurrentNow(
        generation: generation,
        playbackTime: playbackTime,
        expectedChannel: requestedChannel,
        expectedProvider: requestedProvider,
        expectedQuality: requestedQuality,
      ),
      onError: (Object error, StackTrace stack) {
        _logger.warning('清理上一次地址解析队列错误：${error.runtimeType}');
        return _resolveCurrentNow(
          generation: generation,
          playbackTime: playbackTime,
          expectedChannel: requestedChannel,
          expectedProvider: requestedProvider,
          expectedQuality: requestedQuality,
        );
      },
    );
    _queuedResolveGeneration = generation;
    _queuedResolveKey = requestKey;
    _queuedResolveFuture = operation;
    _resolveQueue = operation.whenComplete(() {
      if (identical(_queuedResolveFuture, operation)) {
        _queuedResolveFuture = null;
        _queuedResolveKey = null;
      }
    });
    return operation;
  }

  Future<void> _resolveCurrentNow({
    required int generation,
    DateTime? playbackTime,
    required TvChannel expectedChannel,
    required TvProvider expectedProvider,
    required TvQuality expectedQuality,
  }) async {
    if (_disposed || _backgroundPaused) return;
    final channel = current;
    if (channel == null || channel != expectedChannel || provider != expectedProvider || quality != expectedQuality) return;
    if (generation != _resolveGeneration) return;
    _lastResolveAt = DateTime.now();
    _lastResolveError = null;
    _lastResolveDurationMs = null;
    final resolveStartedAt = DateTime.now();
    resolving = true;
    error = null;
    // 短时直播令牌在应用刚启动或切回前台时通常仍有效。先交给播放器
    // 使用最近成功地址，再在后台解析新令牌；这样网络握手不会阻塞首帧。
    // 回看地址与直播不同，不能跨时间点复用。
    if (stream == null && playbackTime == null) {
      final cached = _recentStream(channel);
      if (cached != null) {
        final cachedPayload = TvPreferences.recentRequest(provider.id, channel.id);
        final savedAt = DateTime.tryParse('${cachedPayload?['savedAt'] ?? ''}');
        stream = cached;
        _streamNeedsRestart = true;
        _lastResolveResult = 'cached_pending';
        DiagnosticsStore.record('resolve_cache', {
          'channel': channel.name,
          'quality': expectedQuality.key,
          'ageMs': savedAt == null ? null : DateTime.now().difference(savedAt).inMilliseconds,
        });
      }
    }
    _notifyListeners();
    try {
      final nextStream = await provider.resolveStreamAt(channel, playbackTime, quality: expectedQuality);
      if (generation != _resolveGeneration || current != channel) return;
      if (nextStream != null && nextStream.url.isNotEmpty) {
        final hadStream = stream != null && stream!.url.isNotEmpty;
        final needsNewPlayer = !hadStream || nextStream.catchup != stream?.catchup;
        _skipCacheUntilReady = false;
        stream = nextStream;
        if (needsNewPlayer) _streamNeedsRestart = true;
        error = null;
        _lastResolveResult = 'ok';
        _lastResolveDurationMs = DateTime.now().difference(resolveStartedAt).inMilliseconds;
        DiagnosticsStore.record('resolve', {
          'channel': channel.name,
          'result': 'ok',
          'elapsedMs': DateTime.now().difference(resolveStartedAt).inMilliseconds,
          'candidateCount': nextStream.candidates.length,
          'catchup': nextStream.catchup,
        });
        if (!nextStream.catchup) unawaited(TvPreferences.saveRecentRequest(provider.id, channel.id, {
          'savedAt': DateTime.now().toIso8601String(),
          'stream': nextStream.toJson(),
        }));
      } else if (stream == null || stream!.url.isEmpty) {
        final cached = playbackTime == null ? _recentStream(channel) : null;
        if (cached != null) {
          stream = cached;
          _streamNeedsRestart = true;
          error = null;
          _lastResolveResult = 'cached';
          _logger.warning('${channel.name} 地址获取为空，使用最近成功请求缓存');
        } else {
          error = '暂时无法获取 ${channel.name} 的直播地址';
          _lastResolveResult = 'empty';
          _lastResolveError = 'provider_returned_empty';
        }
        _lastResolveDurationMs = DateTime.now().difference(resolveStartedAt).inMilliseconds;
        DiagnosticsStore.record('resolve', {
          'channel': channel.name,
          'result': 'empty',
          'elapsedMs': DateTime.now().difference(resolveStartedAt).inMilliseconds,
        });
      } else {
        // 直播地址是短时令牌，刷新偶发失败时保留旧地址，避免界面瞬间变成
        // “无法获取地址”，也避免把正在播放的画面主动清掉。
        _streamNeedsRestart = false;
        _logger.warning('${channel.name} 地址刷新失败，保留当前播放地址');
        _lastResolveResult = 'kept_previous';
        _lastResolveError = 'provider_returned_empty_previous_retained';
        _lastResolveDurationMs = DateTime.now().difference(resolveStartedAt).inMilliseconds;
      }
      if ((nextStream != null || stream != null) && _programsNeedRefresh) {
        // 节目单请求不能挡住直播首帧；先让地址交给播放器，再后台回填节目单。
        final providerId = provider.id;
        unawaited(_loadPrograms(channel, providerId).then((loadedPrograms) {
          if (!_disposed && generation == _resolveGeneration && current == channel && provider.id == providerId && loadedPrograms.isNotEmpty) {
            programs = loadedPrograms;
            _notifyListeners();
          }
        }));
      }
      if (generation == _resolveGeneration && !_backgroundPaused) {
        _scheduleRefresh(channel, playbackTime);
      }
    } catch (e, st) {
      if (generation != _resolveGeneration || current != channel) return;
      _lastResolveResult = 'error';
      _lastResolveError = e.runtimeType.toString();
      _lastResolveDurationMs = DateTime.now().difference(resolveStartedAt).inMilliseconds;
      if (stream == null || stream!.url.isEmpty) {
        final cached = playbackTime == null ? _recentStream(channel) : null;
        if (cached != null) {
          stream = cached;
          _streamNeedsRestart = true;
          error = null;
          _lastResolveResult = 'cached';
          _logger.warning('${channel.name} 地址请求失败，使用最近成功请求缓存');
        } else {
          error = '直播地址获取失败';
        }
      } else {
        _streamNeedsRestart = false;
        _logger.warning('${channel.name} 地址刷新异常，继续使用当前播放地址：$e');
      }
      _logger.error('${channel.name} 解析失败', e, st);
      if (generation == _resolveGeneration && !_backgroundPaused) {
        _scheduleRefresh(channel, playbackTime);
      }
    } finally {
      if (generation == _resolveGeneration) {
        resolving = false;
        _notifyListeners();
      }
    }
  }

  Future<List<TvProgram>> _loadPrograms(TvChannel channel, String providerId) async {
    final date = DateTime.now();
    final cached = TvPreferences.cachedPrograms(providerId, channel.id, date);
    List<TvProgram> stalePrograms = const [];
    if (cached != null) {
      try {
        final payload = jsonDecode(cached);
        if (payload is Map) {
          final items = payload['programs'];
          if (items is List) {
            stalePrograms = items.whereType<Map>().map((item) => TvProgram.fromJson(Map<String, dynamic>.from(item))).toList(growable: false);
          }
          final savedAt = DateTime.tryParse('${payload['savedAt'] ?? ''}');
          if (savedAt != null && DateTime.now().difference(savedAt) < const Duration(minutes: 5)) {
            if (items is List) {
              _programsLoadedAt = DateTime.now();
              return items.whereType<Map>().map((item) => TvProgram.fromJson(Map<String, dynamic>.from(item))).toList(growable: false);
            }
          }
        }
      } catch (_) {
        // 损坏缓存直接回源请求。
      }
    }
    if (stalePrograms.isNotEmpty) {
      // 先显示旧节目单，过期数据在后台刷新；这样网络波动不会让电视页
      // 瞬间变成空白，也不会阻塞直播首帧。
      _programsLoadedAt = DateTime.now();
      unawaited(_refreshPrograms(channel, date, stalePrograms, providerId));
      return stalePrograms;
    }
    return _refreshPrograms(channel, date, const [], providerId);
  }

  Future<List<TvProgram>> _refreshPrograms(TvChannel channel, DateTime date, List<TvProgram> stalePrograms, String providerId) async {
    if (_disposed || provider.id != providerId) return stalePrograms;
    final currentProvider = provider;
    final refreshKey = '$providerId:${channel.id}:${date.year}-${date.month}-${date.day}';
    if (_programRefreshKey == refreshKey) return stalePrograms;
    _programRefreshKey = refreshKey;
    try {
      final programs = await currentProvider.listPrograms(channel, date);
      if (programs.isNotEmpty) {
        await TvPreferences.savePrograms(providerId, channel.id, date, jsonEncode({'savedAt': DateTime.now().toIso8601String(), 'programs': programs.map((item) => item.toJson()).toList(growable: false)}));
        if (!_disposed && current?.id == channel.id && provider.id == providerId) {
          this.programs = programs;
          _programsLoadedAt = DateTime.now();
          _notifyListeners();
        }
        return programs;
      }
      if (stalePrograms.isNotEmpty) _logger.warning('${channel.name} 节目单请求为空，保留过期缓存');
      return stalePrograms;
    } catch (error, stack) {
      if (stalePrograms.isNotEmpty) {
        _logger.warning('${channel.name} 节目单请求失败，保留过期缓存：$error');
        return stalePrograms;
      }
      _logger.error('${channel.name} 节目单加载失败', error, stack);
      return const [];
    } finally {
      if (_programRefreshKey == refreshKey) _programRefreshKey = null;
    }
  }

  List<TvChannel> _cachedChannels() {
    final value = TvPreferences.cachedChannels(provider.id);
    if (value == null) return const [];
    try {
      final payload = jsonDecode(value);
      if (payload is! List) return const [];
      return payload.whereType<Map>().map((item) => TvChannel.fromJson(Map<String, dynamic>.from(item))).where((channel) => channel.id.isNotEmpty).toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  TvStream? _recentStream(TvChannel channel) {
    final payload = TvPreferences.recentRequest(provider.id, channel.id);
    if (payload == null) return null;
    final savedAt = DateTime.tryParse('${payload['savedAt'] ?? ''}');
    final streamPayload = payload['stream'];
    if (savedAt == null || streamPayload is! Map || DateTime.now().difference(savedAt) > const Duration(seconds: 45)) return null;
    final cached = TvStream.fromJson(Map<String, dynamic>.from(streamPayload));
    // 清晰度是用户显式选择的策略，不能用另一档位的短时地址冒充当前请求。
    if (_skipCacheUntilReady || cached.catchup || cached.quality != quality ||
        (provider.id == 'yangshipin' && cached.encrypted)) return null;
    if (cached.url.isEmpty || (cached.expiresAt != null && !DateTime.now().isBefore(cached.expiresAt!))) return null;
    return cached;
  }

  void _scheduleRefresh(TvChannel channel, DateTime? playbackTime) {
    _refreshTimer?.cancel();
    _nextRefreshAt = null;
    if (_backgroundPaused || _catchupFinished || (stream == null && !autoRetry)) return;
    // BK 地址令牌大约 12 秒过期，提前 4 秒续期；本地 HLS 代理会把新
    // 清单交给现有 IJK 实例，续期不会重新起播。首次解析没有拿到地址时
    // 也使用同一个计时器做轻量退避，避免页面永久停在“无法获取地址”。
    final refreshDelay = stream == null
        ? const Duration(seconds: 5)
        : playbackTime == null && stream?.source == 'bkliveinfo'
            ? const Duration(seconds: 8)
            : const Duration(seconds: 30);
    _nextRefreshAt = DateTime.now().add(refreshDelay);
    _refreshTimer = Timer(refreshDelay, () async {
      if (_backgroundPaused || current != channel) return;
      DateTime? nextPlayback;
      if (playbackTime != null) {
        final base = _playbackBase ?? playbackTime;
        final started = _playbackStartedAt ?? DateTime.now();
        nextPlayback = base.add(DateTime.now().difference(started));
      }
      await resolveCurrent(playbackTime: nextPlayback);
    });
  }

  /// 应用进入后台时停止地址刷新，避免电视退到桌面后仍持续请求接口。
  void pauseBackgroundRefresh() {
    if (_disposed || _backgroundPaused) return;
    _backgroundPaused = true;
    _skipCacheUntilReady = true;
    _refreshTimer?.cancel();
    _refreshTimer = null;
    _nextRefreshAt = null;
    _resolveGeneration++;
    if (_catchupFinished) return;
    // 回看暂停期间保持当前位置；恢复后从冻结的位置继续计算播放时间，
    // 不把应用在后台停留的墙上时间误算成已经播放的进度。
    if (_playbackBase != null && _playbackStartedAt != null) {
      _playbackBase = _playbackBase!.add(DateTime.now().difference(_playbackStartedAt!));
      _playbackStartedAt = null;
    }
    // 直播地址是短时令牌，后台期间不能在恢复时复用旧 URL。
    stream = null;
    _streamNeedsRestart = true;
    resolving = false;
    _notifyListeners();
  }

  /// 应用回到前台时重新获取一次直播令牌；播放中的播放器由控制器负责恢复。
  void resumeBackgroundRefresh() {
    if (_disposed || !_backgroundPaused) return;
    _backgroundPaused = false;
    if (_catchupFinished) return;
    final base = _playbackBase;
    final started = _playbackStartedAt;
    final playback = base == null ? null : base.add(started == null ? Duration.zero : DateTime.now().difference(started));
    if (playback != null) {
      _playbackBase = playback;
      _playbackStartedAt = DateTime.now();
    }
    _replayAfterResume = true;
    if (current != null) unawaited(resolveCurrent(playbackTime: playback, force: true));
  }

  bool get backgroundPaused => _backgroundPaused;

  void consumeReplayAfterResume() {
    _replayAfterResume = false;
  }

  void consumeStreamRestart() {
    _streamNeedsRestart = false;
    _replayAfterResume = false;
  }

  void selectOffset(int offset) {
    if (channels.isEmpty || current == null) return;
    final index = channels.indexOf(current!);
    final next = (index + offset) % channels.length;
    select(channels[next < 0 ? next + channels.length : next]);
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _resolveGeneration++;
    _loadGeneration++;
    _refreshTimer?.cancel();
    _nextRefreshAt = null;
    unawaited(_closeProvider());
    super.dispose();
  }

  /// 退出应用时等待 Provider 关闭连接池；同步 [dispose] 仍保留给页面和
  /// 测试使用，避免把异步资源释放强塞进 ChangeNotifier 的同步接口。
  Future<void> close() async {
    if (_disposed) return;
    _disposed = true;
    _resolveGeneration++;
    _loadGeneration++;
    _refreshTimer?.cancel();
    _nextRefreshAt = null;
    try {
      await _closeProviderInstance(provider);
    } finally {
      super.dispose();
    }
  }

  Future<void> _closeProvider() async {
    await _closeProviderInstance(provider);
  }

  Future<void> _closeProviderInstance(TvProvider target) async {
    if (target is! TvProviderLifecycle) return;
    final lifecycle = target as TvProviderLifecycle;
    try {
      await lifecycle.close();
    } catch (error, stack) {
      _logger.warning('关闭 Provider 网络连接失败：${error.runtimeType}');
      _logger.debug(stack);
    }
  }

  void _notifyListeners() {
    if (!_disposed) notifyListeners();
  }
}
