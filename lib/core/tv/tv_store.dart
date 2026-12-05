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
  bool loading = true;
  String? error;
  bool resolving = false;

  TvStore({required this.provider});

  List<String> get groups => channels.map((e) => e.group).toSet().toList(growable: false);
  List<TvChannel> channelsIn(String group) => channels.where((e) => e.group == group).toList(growable: false);

  TvProgram? get currentProgram {
    final now = DateTime.now();
    for (final program in programs) {
      final start = program.start;
      final end = program.end;
      if (start != null && end != null && !now.isBefore(start) && now.isBefore(end)) return program;
    }
    return programs.isEmpty ? null : programs.first;
  }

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
    current = channel;
    TvPreferences.lastChannel = channel.channelNumber;
    stream = null;
    programs = const [];
    notifyListeners();
    await resolveCurrent();
  }

  Future<void> resolveCurrent() async {
    final channel = current;
    if (channel == null) return;
    resolving = true;
    error = null;
    notifyListeners();
    try {
      stream = await provider.resolveStream(channel);
      if (stream == null || stream!.url.isEmpty) error = '暂时无法获取 ${channel.name} 的直播地址';
      programs = await provider.listPrograms(channel, DateTime.now());
    } catch (e, st) {
      error = '直播地址获取失败';
      _logger.error('${channel.name} 解析失败', e, st);
    } finally {
      resolving = false;
      notifyListeners();
    }
  }

  void selectOffset(int offset) {
    if (channels.isEmpty || current == null) return;
    final index = channels.indexOf(current!);
    final next = (index + offset) % channels.length;
    select(channels[next < 0 ? next + channels.length : next]);
  }
}
