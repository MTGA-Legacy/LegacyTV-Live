/// 电视直播领域模型。
///
/// 页面和播放器只依赖这些模型，因此以后接入咪咕、地方台或其它电视直播
/// 网站时，只需新增一个 [TvProvider]，不需要复制 UI 和播放器逻辑。
class TvChannel {
  final String id;
  final String name;
  final String alias;
  final String group;
  final String logoUrl;
  final String cnlid;
  final String livePid;
  final int channelNumber;

  const TvChannel({
    required this.id,
    required this.name,
    this.alias = '',
    this.group = '央视',
    this.logoUrl = '',
    required this.cnlid,
    this.livePid = '',
    required this.channelNumber,
  });

  String get livePidOrCnlid => livePid.isEmpty ? cnlid : livePid;
}

class TvStream {
  final String url;
  final Map<String, String> headers;
  final DateTime? expiresAt;
  final List<String> candidates;
  final DateTime? playbackTime;
  final bool catchup;
  final bool encrypted;
  final String source;

  const TvStream({
    required this.url,
    this.headers = const {},
    this.expiresAt,
    this.candidates = const [],
    this.playbackTime,
    this.catchup = false,
    this.encrypted = false,
    this.source = '',
  });
}

class TvProgram {
  final String title;
  final DateTime? start;
  final DateTime? end;
  /// 可选的多层节目单分组和子节目，当前页面只展示当前层，后续接入
  /// 央视频节目单接口时无需改变 Provider 接口。
  final String group;
  final List<TvProgram> children;

  const TvProgram({required this.title, this.start, this.end, this.group = '', this.children = const []});
}

abstract interface class TvProvider {
  String get id;
  String get title;

  Future<List<TvChannel>> listChannels();
  Future<TvStream?> resolveStream(TvChannel channel);
  /// 解析直播或某个节目开始时间对应的回看窗口。
  /// Provider 没有回看能力时默认仍解析直播，保持扩展实现的兼容性。
  Future<TvStream?> resolveStreamAt(TvChannel channel, DateTime? playbackTime) => resolveStream(channel);
  Future<List<TvProgram>> listPrograms(TvChannel channel, DateTime date);
}

class TvProviderRegistry {
  final Map<String, TvProvider> _providers;

  TvProviderRegistry(Iterable<TvProvider> providers)
      : _providers = {for (final provider in providers) provider.id: provider};

  TvProvider? operator [](String id) => _providers[id];
  List<TvProvider> get all => _providers.values.toList(growable: false);
}
