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
  /// 央视频接口按频道固定接受的清晰度档位。
  final String preferredDefn;
  final int channelNumber;

  const TvChannel({
    required this.id,
    required this.name,
    this.alias = '',
    this.group = '央视',
    this.logoUrl = '',
    required this.cnlid,
    this.livePid = '',
    this.preferredDefn = 'fhd',
    required this.channelNumber,
  });

  String get livePidOrCnlid => livePid.isEmpty ? cnlid : livePid;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'alias': alias,
        'group': group,
        'logoUrl': logoUrl,
        'cnlid': cnlid,
        'livePid': livePid,
        'preferredDefn': preferredDefn,
        'channelNumber': channelNumber,
      };

  factory TvChannel.fromJson(Map<String, dynamic> json) => TvChannel(
        id: '${json['id'] ?? ''}',
        name: '${json['name'] ?? ''}',
        alias: '${json['alias'] ?? ''}',
        group: '${json['group'] ?? '央视'}',
        logoUrl: '${json['logoUrl'] ?? ''}',
        cnlid: '${json['cnlid'] ?? ''}',
        livePid: '${json['livePid'] ?? ''}',
        preferredDefn: '${json['preferredDefn'] ?? 'fhd'}',
        channelNumber: int.tryParse('${json['channelNumber'] ?? 0}') ?? 0,
      );
}

enum TvQuality { high, standard }

extension TvQualityLabel on TvQuality {
  String get label => this == TvQuality.high ? '高质量（1080p）' : '标准质量（720p）';
  String get key => this == TvQuality.high ? 'high' : 'standard';

  static TvQuality fromKey(String? value) => value == 'standard' ? TvQuality.standard : TvQuality.high;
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
  final TvQuality quality;

  const TvStream({
    required this.url,
    this.headers = const {},
    this.expiresAt,
    this.candidates = const [],
    this.playbackTime,
    this.catchup = false,
    this.encrypted = false,
    this.source = '',
    this.quality = TvQuality.high,
  });

  Map<String, dynamic> toJson() => {
        'url': url,
        'headers': headers,
        'expiresAt': expiresAt?.toIso8601String(),
        'candidates': candidates,
        'playbackTime': playbackTime?.toIso8601String(),
        'catchup': catchup,
        'encrypted': encrypted,
        'source': source,
        'quality': quality.key,
      };

  factory TvStream.fromJson(Map<String, dynamic> json) => TvStream(
        url: '${json['url'] ?? ''}',
        headers: json['headers'] is Map
            ? (json['headers'] as Map).map((key, value) => MapEntry('$key', '$value'))
            : const {},
        expiresAt: DateTime.tryParse('${json['expiresAt'] ?? ''}'),
        candidates: json['candidates'] is List ? (json['candidates'] as List).whereType<String>().toList(growable: false) : const [],
        playbackTime: DateTime.tryParse('${json['playbackTime'] ?? ''}'),
        catchup: json['catchup'] == true,
        encrypted: json['encrypted'] == true,
        source: '${json['source'] ?? ''}',
        quality: TvQualityLabel.fromKey('${json['quality'] ?? ''}'),
      );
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

  Map<String, dynamic> toJson() => {
        'title': title,
        'start': start?.toIso8601String(),
        'end': end?.toIso8601String(),
        'group': group,
        'children': children.map((item) => item.toJson()).toList(growable: false),
      };

  factory TvProgram.fromJson(Map<String, dynamic> json) => TvProgram(
        title: '${json['title'] ?? ''}',
        start: DateTime.tryParse('${json['start'] ?? ''}'),
        end: DateTime.tryParse('${json['end'] ?? ''}'),
        group: '${json['group'] ?? ''}',
        children: (json['children'] is List)
            ? (json['children'] as List)
                .whereType<Map>()
                .map((item) => TvProgram.fromJson(Map<String, dynamic>.from(item)))
                .toList(growable: false)
            : const [],
      );
}

abstract interface class TvProvider {
  String get id;
  String get title;

  Future<List<TvChannel>> listChannels();
  Future<TvStream?> resolveStream(TvChannel channel, {TvQuality quality = TvQuality.high});
  /// 解析直播或某个节目开始时间对应的回看窗口。
  /// Provider 没有回看能力时默认仍解析直播，保持扩展实现的兼容性。
  Future<TvStream?> resolveStreamAt(TvChannel channel, DateTime? playbackTime, {TvQuality quality = TvQuality.high}) => resolveStream(channel, quality: quality);
  Future<List<TvProgram>> listPrograms(TvChannel channel, DateTime date);
}

/// 可选的 Provider 资源释放能力，不改变旧 Provider 的接入接口。
abstract interface class TvProviderLifecycle {
  Future<void> close();
}

class TvProviderRegistry {
  final Map<String, TvProvider> _providers;

  TvProviderRegistry(Iterable<TvProvider> providers)
      : _providers = {for (final provider in providers) provider.id: provider};

  TvProvider? operator [](String id) => _providers[id];
  List<TvProvider> get all => _providers.values.toList(growable: false);
  List<String> get ids => _providers.keys.toList(growable: false);
}
