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
  String? _lastResolveResult;
  String? _lastResolveError;
  int? _lastResolveDurationMs;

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

  Future<void> load() async {
    loading = true;
    error = null;
    notifyListeners();
    try {
      channels = await provider.listChannels();
      if (channels.isEmpty) throw StateError('频道目录为空');
      final saved = TvPreferences.lastChannel;
      current = channels.firstWhere((e) => e.channelNumber == saved, orElse: () => channels.first);
      await resolveCurrent();
    } catch (e, st) {
      error = '频道目录加载失败';
      _logger.error(error, e, st);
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
    programs = const [];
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
    programs = const [];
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
    notifyListeners();
    await resolveCurrent(playbackTime: playback);
  }

  void setAutoRetry(bool value) {
    TvPreferences.autoRetry = value;
    notifyListeners();
  }

  Future<void> clearProgramCache() async {
    await TvPreferences.clearCache();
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
    error = null;
    notifyListeners();
    await resolveCurrent();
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
        stream = nextStream;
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
      } else if (stream == null || stream!.url.isEmpty) {
        error = '暂时无法获取 ${channel.name} 的直播地址';
        _lastResolveResult = 'empty';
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
        _lastResolveDurationMs = DateTime.now().difference(resolveStartedAt).inMilliseconds;
      }
      if (nextStream != null && (playbackTime == null || programs.isEmpty)) {
        programs = await _loadPrograms(channel);
      }
      if (generation == _resolveGeneration && stream != null && !_backgroundPaused) {
        _scheduleRefresh(channel, playbackTime);
      }
    } catch (e, st) {
      _lastResolveResult = 'error';
      _lastResolveError = '$e';
      _lastResolveDurationMs = DateTime.now().difference(resolveStartedAt).inMilliseconds;
      if (stream == null || stream!.url.isEmpty) {
        error = '直播地址获取失败';
      } else {
        _logger.warning('${channel.name} 地址刷新异常，继续使用当前播放地址：$e');
      }
      _logger.error('${channel.name} 解析失败', e, st);
      if (generation == _resolveGeneration && stream != null && !_backgroundPaused) {
        _scheduleRefresh(channel, playbackTime);
      }
    } finally {
      resolving = false;
      notifyListeners();
    }
  }

  Future<List<TvProgram>> _loadPrograms(TvChannel channel) async {
    final date = DateTime.now();
    final cached = TvPreferences.cachedPrograms(provider.id, channel.id, date);
    if (cached != null) {
      try {
        final payload = jsonDecode(cached);
        if (payload is Map) {
          final savedAt = DateTime.tryParse('${payload['savedAt'] ?? ''}');
          if (savedAt != null && DateTime.now().difference(savedAt) < const Duration(minutes: 5)) {
            final items = payload['programs'];
            if (items is List) return items.whereType<Map>().map((item) => TvProgram.fromJson(Map<String, dynamic>.from(item))).toList(growable: false);
          }
        }
      } catch (_) {
        // 损坏缓存直接回源请求。
      }
    }
    final programs = await provider.listPrograms(channel, date);
    await TvPreferences.savePrograms(provider.id, channel.id, date, jsonEncode({'savedAt': DateTime.now().toIso8601String(), 'programs': programs.map((item) => item.toJson()).toList(growable: false)}));
    return programs;
  }

  void _scheduleRefresh(TvChannel channel, DateTime? playbackTime) {
    _refreshTimer?.cancel();
    _nextRefreshAt = null;
    if (_backgroundPaused || stream?.source != 'bkliveinfo') return;
    final refreshDelay = playbackTime == null ? const Duration(seconds: 10) : const Duration(seconds: 30);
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
  }

  /// 应用回到前台时重新获取一次直播令牌；播放中的播放器由控制器负责恢复。
  void resumeBackgroundRefresh() {
    if (!_backgroundPaused) return;
    _backgroundPaused = false;
    final base = _playbackBase;
    final started = _playbackStartedAt;
    final playback = base == null ? null : base.add(DateTime.now().difference(started ?? DateTime.now()));
    if (current != null) unawaited(resolveCurrent(playbackTime: playback));
  }

  bool get backgroundPaused => _backgroundPaused;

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
