import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:convert/convert.dart' as convert;
import 'package:crypto/crypto.dart';
import 'package:encrypt/encrypt.dart' as encrypt;
import 'package:http/http.dart' as http;

import '../log/logger.dart';
import 'models.dart';

/// 央视频电视直播适配器。
///
/// 直播地址由央视频接口按频道实时签发。请求参数沿用央视频网页端使用的 cKey 算法，后续可在同一接口
/// 下增加其它央视频频道或替换为新的官方接口。
class YangshipinProvider implements TvProvider {
  static const _authUri = 'https://player-api.yangshipin.cn/v1/player/auth';
  static const _liveInfoUri = 'https://player-api.yangshipin.cn/v1/player/get_live_info';
  static const _referer = 'https://www.yangshipin.cn/';
  static const _appId = '519748109';
  static const _platform = '5910204';
  static const _salt = r'0f$IVHi9Qno?G';
  static const _aesKey = '48e5918a74ae21c972b90cce8af6c8be';
  static const _aesIv = '9a7e7d23610266b1d9fbf98581384d92';
  static const _guid = 'legacytv';
  static const _cookieBase = 'versionName=99.99.99; versionCode=999999; vplatform=109; platformVersion=Chrome; deviceModel=120; appid=1400421205; yspappid=519748109';
  String? _playerToken;

  final http.Client _client;
  final _logger = LoggerStore.create('央视频');

  YangshipinProvider({http.Client? client}) : _client = client ?? http.Client();

  @override
  String get id => 'yangshipin';

  @override
  String get title => '央视频';

  @override
  Future<List<TvChannel>> listChannels() async => _channels;

  @override
  Future<TvStream?> resolveStream(TvChannel channel) async {
    for (var attempt = 1; attempt <= 2; attempt++) {
      final timestamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final guid = '${_guid}_$timestamp';
      try {
        final token = await _authenticate(channel, guid, timestamp);
        if (token == null || token.isEmpty) {
          _logger.warning('${channel.name} auth 未返回 token（第 $attempt 次）');
          continue;
        }
        final request = _buildRequest(channel, timestamp, guid);
        final response = await _client
            .post(
              Uri.parse(_liveInfoUri),
              headers: _headers(guid, token, json: true),
              body: jsonEncode(request),
            )
            .timeout(const Duration(seconds: 15));

        if (response.statusCode != 200) {
          _logger.warning('${channel.name} get_live_info HTTP ${response.statusCode}（第 $attempt 次）');
          _playerToken = null;
          continue;
        }
        final json = jsonDecode(utf8.decode(response.bodyBytes));
        final data = json is Map ? json['data'] : null;
        final url = data is Map ? '${data['playurl'] ?? ''}'.trim() : '';
        if (url.isNotEmpty) {
          _logger.info('${channel.name} 已获取直播地址');
          return TvStream(url: url, headers: const {'Referer': _referer});
        }
        _logger.warning('${channel.name} 返回数据没有 playurl：${json is Map ? json['code'] : 'unknown'}');
      } catch (error, stack) {
        _logger.error('${channel.name} 请求异常（第 $attempt 次）', error, stack);
      }
    }
    return null;
  }

  Future<String?> _authenticate(TvChannel channel, String guid, int timestamp) async {
    final token = _playerToken;
    if (token != null && token.isNotEmpty) return token;
    final rand = _randomString();
    final signature = md5.convert(utf8.encode('appid=ysp_pc&guid=$guid&pid=${channel.livePidOrCnlid}&rand_str=$rand')).toString();
    final body = 'pid=${channel.livePidOrCnlid}&guid=$guid&appid=ysp_pc&rand_str=$rand&signature=$signature';
    final response = await _client
        .post(
          Uri.parse(_authUri),
          headers: _headers(guid, null),
          body: body,
        )
        .timeout(const Duration(seconds: 15));
    if (response.statusCode != 200) {
      _logger.warning('${channel.name} auth HTTP ${response.statusCode}');
      return null;
    }
    final json = jsonDecode(utf8.decode(response.bodyBytes));
    final data = json is Map ? json['data'] : null;
    final result = data is Map ? '${data['token'] ?? ''}'.trim() : '';
    if (result.isEmpty) return null;
    _playerToken = result;
    return result;
  }

  Map<String, String> _headers(String guid, String? token, {bool json = false}) => {
    'Content-Type': json ? 'application/json;charset=UTF-8' : 'application/x-www-form-urlencoded;charset=UTF-8',
    'Accept': 'application/json',
    'Referer': _referer,
    'Cookie': 'guid=$guid; $_cookieBase',
    'Yspappid': _appId,
    'User-Agent': 'Mozilla/5.0 (Linux; Android 4.4; TV) AppleWebKit/537.36 Chrome/80 Safari/537.36',
    if (token != null) 'Yspplayertoken': token,
  };

  @override
  Future<List<TvProgram>> listPrograms(TvChannel channel, DateTime date) async {
    // 节目单接口使用央视频 protobuf。保留 Provider 接口，待协议字段稳定后
    // 只补充这里的解析，不会再次改动频道页和播放器。
    return const [];
  }

  String _randomString() {
    const chars = 'ABCDEFGHIJKlMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
    final random = math.Random();
    return List.generate(10, (_) => chars[random.nextInt(chars.length)]).join();
  }

  Map<String, dynamic> _buildRequest(TvChannel channel, int timestamp, String guid) {
    final cKey = _makeCKey(channel.cnlid, timestamp, guid);
    final values = <String, dynamic>{
      'adjust': 1,
      'appVer': 'V1.0.0',
      'app_version': 'V1.0.0',
      'cKey': cKey,
      'channel': 'ysp_tx',
      'cmd': '2',
      'cnlid': channel.cnlid,
      'defn': 'fhd',
      'devid': 'devid',
      'dtype': 1,
      'encryptVer': '8.1',
      'guid': guid,
      'livepid': channel.livePidOrCnlid,
      'otype': 'ojson',
      'platform': _platform,
      'rand_str': '$timestamp',
      'sphttps': '1',
      'stream': '2',
    };
    final query = values.entries.map((entry) => '${entry.key}=${entry.value}').join('&');
    values['signature'] = md5.convert(utf8.encode(query + _salt)).toString();
    return values;
  }

  String _makeCKey(String cnlid, int timestamp, String guid) {
    final value = '|$cnlid|$timestamp|mg3c3b04ba|V1.0.0|$guid|$_platform|https://www.yangshipin.c|mozilla/5.0 (windows nt ||Mozilla|Netscape|Win32|';
    var hash = 0;
    for (final byte in utf8.encode(value)) {
      hash = (hash * 31 + byte) & 0xffffffff;
    }
    if (hash >= 0x80000000) hash -= 0x100000000;
    final input = '|$hash$value';
    final key = encrypt.Key(Uint8List.fromList(convert.hex.decode(_aesKey)));
    final iv = encrypt.IV(Uint8List.fromList(convert.hex.decode(_aesIv)));
    final cipher = encrypt.Encrypter(encrypt.AES(key, mode: encrypt.AESMode.cbc));
    final encrypted = cipher.encrypt(input, iv: iv).bytes;
    return '--01${convert.hex.encode(encrypted).toUpperCase()}';
  }

  static const _channels = <TvChannel>[
    TvChannel(id: 'cctv1', name: 'CCTV-1 综合', alias: 'CCTV1', livePid: '600001859', cnlid: '2022576801', channelNumber: 1),
    TvChannel(id: 'cctv2', name: 'CCTV-2 财经', alias: 'CCTV2', livePid: '600001800', cnlid: '2022576701', channelNumber: 2),
    TvChannel(id: 'cctv3', name: 'CCTV-3 综艺', alias: 'CCTV3', livePid: '600001801', cnlid: '2022576501', channelNumber: 3),
    TvChannel(id: 'cctv4', name: 'CCTV-4 中文国际', alias: 'CCTV4', livePid: '600001814', cnlid: '2022576601', channelNumber: 4),
    TvChannel(id: 'cctv5', name: 'CCTV-5 体育', alias: 'CCTV5', livePid: '600001818', cnlid: '2022576401', channelNumber: 5),
    TvChannel(id: 'cctv5p', name: 'CCTV-5+ 体育赛事', alias: 'CCTV5P', livePid: '600001817', cnlid: '2022576301', channelNumber: 6),
    TvChannel(id: 'cctv6', name: 'CCTV-6 电影', alias: 'CCTV6', livePid: '600108442', cnlid: '2013693901', channelNumber: 7),
    TvChannel(id: 'cctv7', name: 'CCTV-7 国防军事', alias: 'CCTV7', livePid: '600004092', cnlid: '2022576201', channelNumber: 8),
    TvChannel(id: 'cctv8', name: 'CCTV-8 电视剧', alias: 'CCTV8', livePid: '600001803', cnlid: '2022576101', channelNumber: 9),
    TvChannel(id: 'cctv9', name: 'CCTV-9 纪录', alias: 'CCTV9', livePid: '600004078', cnlid: '2022576001', channelNumber: 10),
    TvChannel(id: 'cctv10', name: 'CCTV-10 科教', alias: 'CCTV10', livePid: '600001805', cnlid: '2022573001', channelNumber: 11),
    TvChannel(id: 'cctv11', name: 'CCTV-11 戏曲', alias: 'CCTV11', livePid: '600001806', cnlid: '2022575901', channelNumber: 12),
    TvChannel(id: 'cctv12', name: 'CCTV-12 社会与法', alias: 'CCTV12', livePid: '600001807', cnlid: '2022575801', channelNumber: 13),
    TvChannel(id: 'cctv13', name: 'CCTV-13 新闻', alias: 'CCTV13', livePid: '600001811', cnlid: '2022575701', channelNumber: 14),
    TvChannel(id: 'cctv14', name: 'CCTV-14 少儿', alias: 'CCTV14', livePid: '600001809', cnlid: '2022575601', channelNumber: 15),
    TvChannel(id: 'cctv15', name: 'CCTV-15 音乐', alias: 'CCTV15', livePid: '600001815', cnlid: '2022575501', channelNumber: 16),
    TvChannel(id: 'cctv16', name: 'CCTV-16 奥林匹克', alias: 'CCTV16', livePid: '600098637', cnlid: '2022575401', channelNumber: 17),
    TvChannel(id: 'cctv17', name: 'CCTV-17 农业农村', alias: 'CCTV17', livePid: '600001810', cnlid: '2022575301', channelNumber: 18),
    TvChannel(id: 'beijing', name: '北京卫视', group: '卫视', livePid: '600002309', cnlid: '2000272103', channelNumber: 21),
    TvChannel(id: 'dongfang', name: '东方卫视', group: '卫视', livePid: '600002483', cnlid: '2000292403', channelNumber: 22),
    TvChannel(id: 'hunan', name: '湖南卫视', group: '卫视', livePid: '600002475', cnlid: '2000296203', channelNumber: 23),
    TvChannel(id: 'zhejiang', name: '浙江卫视', group: '卫视', livePid: '600002520', cnlid: '2000295503', channelNumber: 24),
    TvChannel(id: 'guangdong', name: '广东卫视', group: '卫视', livePid: '600002485', cnlid: '2000292703', channelNumber: 25),
  ];
}
