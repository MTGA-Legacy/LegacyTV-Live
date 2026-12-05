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

  TvStore({required this.provider, TvProviderRegistry? registry}) : registry = registry ?? TvProviderRegistry([provider]);

  TvQuality get quality => TvPreferences.quality;
  bool get autoRetry => TvPreferences.autoRetry;

  List<String> get groups => channels.map((e) => e.group).toSet().toList(growable: false);
  List<TvChannel> channelsIn(String group) => channels.where((e) => e.group == group).toList(growable: false);

  TvProgram? get currentProgram {
    if (isCatchup && selectedProgram != null) return selectedProgram;
    final now = DateTime.now();
    for (final program in programs) {
      final start = program.start;
      final end = program.end;
      if (start != null && end != null && !now.isBefore(start) && now.isBefore(end)) return program;
    }
    return programs.isEmpty ? null : programs.first;
  }

  bool get isCatchup => stream?.catchup ?? false;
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
    loading = true;
    error = null;
    notifyListeners();
    try {
      channels = await provider.listChannels();
      if (channels.isEmpty) throw StateError('频道目录为空');
      await TvPreferences.saveChannels(provider.id, channels.map((channel) => channel.toJson()).toList(growable: false));
      final saved = TvPreferences.lastChannel;
      current = channels.firstWhere((e) => e.channelNumber == saved, orElse: () => channels.first);
      await resolveCurrent();
    } catch (e, st) {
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
      loading = false;
      notifyListeners();
    }
  }

  Future<void> select(TvChannel channel) async {
    _refreshTimer?.cancel();
    _resolveGeneration++;
    current = channel;
    TvPreferences.lastChannel = channel.channelNumber;
    stream = null;
    _streamNeedsRestart = true;
    programs = const [];
    _programsLoadedAt = null;
    selectedProgram = null;
    notifyListeners();
    await resolveCurrent();
  }

  Future<void> selectProvider(String id) async {
    final next = registry[id];
    if (next == null || next.id == provider.id) return;
    _refreshTimer?.cancel();
    provider = next;
    TvPreferences.providerId = next.id;
    channels = const [];
    current = null;
    stream = null;
    _streamNeedsRestart = true;
    programs = const [];
    _programsLoadedAt = null;
    selectedProgram = null;
    await load();
  }

  Future<void> setQuality(TvQuality value) async {
    if (TvPreferences.quality == value) return;
    TvPreferences.quality = value;
    if (current == null) return;
    final playback = isCatchup ? playbackTime : null;
    _refreshTimer?.cancel();
    stream = null;
    _streamNeedsRestart = true;
    notifyListeners();
    await resolveCurrent(playbackTime: playback);
  }

  void setAutoRetry(bool value) {
    TvPreferences.autoRetry = value;
    notifyListeners();
  }

  Future<void> clearProgramCache() async {
    await TvPreferences.clearCache();
    _programsLoadedAt = null;
    notifyListeners();
  }

  Future<void> playProgram(TvProgram program) async {
    final channel = current;
    if (channel == null || program.start == null) return;
    _refreshTimer?.cancel();
    _playbackBase = program.start;
    _playbackStartedAt = DateTime.now();
    selectedProgram = program;
    stream = null;
    _streamNeedsRestart = true;
    error = null;
    notifyListeners();
    await resolveCurrent(playbackTime: program.start);
  }

  Future<void> returnToLive() async {
    _refreshTimer?.cancel();
    _playbackBase = null;
    _playbackStartedAt = null;
    selectedProgram = null;
    stream = null;
    _streamNeedsRestart = true;
    error = null;
    notifyListeners();
    await resolveCurrent();
  }

  Future<void> retryCurrentStream() async {
    final playback = isCatchup ? playbackTime : null;
    _refreshTimer?.cancel();
    stream = null;
    _streamNeedsRestart = true;
    error = null;
    notifyListeners();
    await resolveCurrent(playbackTime: playback);
  }

  Future<void> resolveCurrent({DateTime? playbackTime}) async {
    final channel = current;
    if (channel == null) return;
    final generation = ++_resolveGeneration;
    _lastResolveAt = DateTime.now();
    _lastResolveError = null;
    _lastResolveDurationMs = null;
    final resolveStartedAt = DateTime.now();
    resolving = true;
    error = null;
    notifyListeners();
    try {
      final nextStream = await provider.resolveStreamAt(channel, playbackTime, quality: quality);
      if (generation != _resolveGeneration || current != channel) return;
      if (nextStream != null && nextStream.url.isNotEmpty) {
        final hadStream = stream != null && stream!.url.isNotEmpty;
        stream = nextStream;
        if (!hadStream) _streamNeedsRestart = true;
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
        unawaited(TvPreferences.saveRecentRequest(provider.id, channel.id, {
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
        _logger.warning('${channel.name} 地址刷新失败，保留当前播放地址');
        _lastResolveResult = 'kept_previous';
        _lastResolveError = 'provider_returned_empty_previous_retained';
        _lastResolveDurationMs = DateTime.now().difference(resolveStartedAt).inMilliseconds;
      }
      if ((nextStream != null || stream != null) && _programsNeedRefresh) {
        // 节目单请求不能挡住直播首帧；先让地址交给播放器，再后台回填节目单。
        unawaited(_loadPrograms(channel).then((loadedPrograms) {
          if (generation == _resolveGeneration && current == channel && loadedPrograms.isNotEmpty) {
            programs = loadedPrograms;
            notifyListeners();
          }
        }));
      }
      if (generation == _resolveGeneration && stream != null && !_backgroundPaused) {
        _scheduleRefresh(channel, playbackTime);
      }
    } catch (e, st) {
      if (generation != _resolveGeneration || current != channel) return;
      _lastResolveResult = 'error';
      _lastResolveError = '$e';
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
        _logger.warning('${channel.name} 地址刷新异常，继续使用当前播放地址：$e');
      }
      _logger.error('${channel.name} 解析失败', e, st);
      if (generation == _resolveGeneration && stream != null && !_backgroundPaused) {
        _scheduleRefresh(channel, playbackTime);
      }
    } finally {
      if (generation == _resolveGeneration) {
        resolving = false;
        notifyListeners();
      }
    }
  }

  Future<List<TvProgram>> _loadPrograms(TvChannel channel) async {
    final date = DateTime.now();
    final cached = TvPreferences.cachedPrograms(provider.id, channel.id, date);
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
      unawaited(_refreshPrograms(channel, date, stalePrograms));
      return stalePrograms;
    }
    return _refreshPrograms(channel, date, const []);
  }

  Future<List<TvProgram>> _refreshPrograms(TvChannel channel, DateTime date, List<TvProgram> stalePrograms) async {
    final currentProvider = provider;
    final providerId = currentProvider.id;
    final refreshKey = '$providerId:${channel.id}';
    if (_programRefreshKey == refreshKey) return stalePrograms;
    _programRefreshKey = refreshKey;
    try {
      final programs = await currentProvider.listPrograms(channel, date);
      if (programs.isNotEmpty) {
        await TvPreferences.savePrograms(providerId, channel.id, date, jsonEncode({'savedAt': DateTime.now().toIso8601String(), 'programs': programs.map((item) => item.toJson()).toList(growable: false)}));
        if (current?.id == channel.id && provider.id == providerId) {
          this.programs = programs;
          _programsLoadedAt = DateTime.now();
          notifyListeners();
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
    if (cached.url.isEmpty || (cached.expiresAt != null && !DateTime.now().isBefore(cached.expiresAt!))) return null;
    return cached;
  }

  void _scheduleRefresh(TvChannel channel, DateTime? playbackTime) {
    _refreshTimer?.cancel();
    _nextRefreshAt = null;
    if (_backgroundPaused) return;
    // BK 地址令牌大约 12 秒过期，提前 4 秒续期；本地 HLS 代理会把新
    // 清单交给现有 IJK 实例，续期不会重新起播。
    final refreshDelay = playbackTime == null && stream?.source == 'bkliveinfo' ? const Duration(seconds: 8) : const Duration(seconds: 30);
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
    if (_backgroundPaused) return;
    _backgroundPaused = true;
    _refreshTimer?.cancel();
    _refreshTimer = null;
    _nextRefreshAt = null;
    _resolveGeneration++;
    // 直播地址是短时令牌，后台期间不能在恢复时复用旧 URL。
    stream = null;
    _streamNeedsRestart = true;
    resolving = false;
    notifyListeners();
  }

  /// 应用回到前台时重新获取一次直播令牌；播放中的播放器由控制器负责恢复。
  void resumeBackgroundRefresh() {
    if (!_backgroundPaused) return;
    _backgroundPaused = false;
    final base = _playbackBase;
    final started = _playbackStartedAt;
    final playback = base == null ? null : base.add(DateTime.now().difference(started ?? DateTime.now()));
    _replayAfterResume = true;
    if (current != null) unawaited(resolveCurrent(playbackTime: playback));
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
    _refreshTimer?.cancel();
    _nextRefreshAt = null;
    super.dispose();
  }
}
