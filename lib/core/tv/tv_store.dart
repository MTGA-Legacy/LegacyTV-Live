import 'dart:async';

import 'package:flutter/foundation.dart';

import '../log/logger.dart';
import '../settings/preferences.dart';
import 'models.dart';

class TvStore extends ChangeNotifier {
  final TvProvider provider;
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

  TvStore({required this.provider});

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
    await resolveCurrent();
  }

  Future<void> resolveCurrent({DateTime? playbackTime}) async {
    final channel = current;
    if (channel == null) return;
    final generation = ++_resolveGeneration;
    resolving = true;
    error = null;
    notifyListeners();
    try {
      final nextStream = await provider.resolveStreamAt(channel, playbackTime);
      if (generation != _resolveGeneration || current != channel) return;
      stream = nextStream;
      if (stream == null || stream!.url.isEmpty) error = '暂时无法获取 ${channel.name} 的直播地址';
      if (playbackTime == null || programs.isEmpty) {
        programs = await provider.listPrograms(channel, DateTime.now());
      }
      if (generation == _resolveGeneration && stream != null) _scheduleRefresh(channel, playbackTime);
    } catch (e, st) {
      error = '直播地址获取失败';
      _logger.error('${channel.name} 解析失败', e, st);
    } finally {
      resolving = false;
      notifyListeners();
    }
  }

  void _scheduleRefresh(TvChannel channel, DateTime? playbackTime) {
    _refreshTimer?.cancel();
    if (stream?.source != 'bkliveinfo') return;
    _refreshTimer = Timer(const Duration(seconds: 8), () async {
      if (current != channel) return;
      DateTime? nextPlayback;
      if (playbackTime != null) {
        final base = _playbackBase ?? playbackTime;
        final started = _playbackStartedAt ?? DateTime.now();
        nextPlayback = base.add(DateTime.now().difference(started));
      }
      await resolveCurrent(playbackTime: nextPlayback);
    });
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
    super.dispose();
  }
}
