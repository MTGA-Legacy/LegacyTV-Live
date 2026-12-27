import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:legacytv_live/core/tv/models.dart';
import 'package:legacytv_live/core/tv/yangshipin_provider.dart';

class _ResponseClient extends http.BaseClient {
  final Map<String, dynamic> payload;
  final Map<String, String> headers;
  int requests = 0;
  Uri? lastUri;
  final uris = <Uri>[];

  _ResponseClient(this.payload, {this.headers = const {}});

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests++;
    lastUri = request.url;
    uris.add(request.url);
    return http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(payload))),
      200,
      headers: headers,
      request: request,
    );
  }
}

void main() {
  test('首选接口标记为加密的 HLS 不会交给播放器', () async {
    final client = _ResponseClient({
      'iretcode': 0,
      'encrypt': 2,
      'playurl': 'https://hlslive-test-cdn.ysp.cctv.cn/live.m3u8?ticket=short',
      'backurl_list': [
        {'url': 'https://bkhlslive-test-cdn.ysp.cctv.cn/backup.m3u8?ticket=short'},
      ],
    });
    final provider = YangshipinProvider(client: client);
    const channel = TvChannel(
      id: 'cctv14',
      name: 'CCTV-14 少儿',
      cnlid: '2027248901',
      livePid: '600001809',
      channelNumber: 15,
    );

    final stream = await provider.resolveStream(channel, quality: TvQuality.standard);

    expect(stream, isNull);
    final primary = client.uris.first;
    expect(primary.queryParameters['defn'], 'hd');
    final playbackSeconds = int.tryParse(primary.queryParameters['playbacktime'] ?? '');
    expect(playbackSeconds, greaterThan(0));
  });

  test('较快返回的加密直播地址不会抢占较慢的可播放辅源', () async {
    final client = MockClient((request) async {
      if (request.url.host == 'bkliveinfo.ysp.cctv.cn') {
        await Future<void>.delayed(const Duration(milliseconds: 1200));
        return http.Response(jsonEncode({
          'iretcode': 0,
          'encrypt': 0,
          'playurl': 'https://hlslive-test-cdn.ysp.cctv.cn/clear.m3u8',
        }), 200);
      }
      final Map<String, dynamic> data;
      switch (request.url.path) {
        case '/v1/player/auth':
          data = {'token': 'test-player-token', 'ts': '123'};
          break;
        case '/web/open/token':
          data = {'token': 'test-sdk-token'};
          break;
        default:
          expect(request.url.path, '/v1/player/get_live_info');
          data = {
            'iretcode': 0,
            'encrypt': 2,
            'playurl': 'https://hlslive-test-cdn.ysp.cctv.cn/encrypted.m3u8',
          };
      }
      return http.Response(jsonEncode({'data': data}), 200);
    });
    final provider = YangshipinProvider(client: client);
    const channel = TvChannel(id: 'cctv1', name: 'CCTV-1', cnlid: '2024787201', livePid: '600001859', channelNumber: 1);

    final stream = await provider.resolveStream(channel);

    expect(stream?.source, 'bkliveinfo');
    expect(stream?.url, endsWith('/clear.m3u8'));
    expect(stream?.encrypted, isFalse);
  });

  test('频道固定清晰度和三种备用地址字段都能解析', () async {
    final client = _ResponseClient({
      'iretcode': 0,
      'playurl': 'https://hlslive-test-cdn.ysp.cctv.cn/live.m3u8?ticket=short',
      'backurl': 'https://bktlivecloud-test-cdn.ysp.cctv.cn/a.m3u8?ticket=short;https://tlivecloud-test-cdn.ysp.cctv.cn/b.m3u8?ticket=short',
    });
    final provider = YangshipinProvider(client: client);
    const channel = TvChannel(
      id: 'cctv-fyjc',
      name: 'CCTV 风云剧场',
      cnlid: '2025637103',
      livePid: '600099658',
      preferredDefn: 'shd',
      channelNumber: 28,
    );

    final stream = await provider.resolveStream(channel);

    expect(stream, isNotNull);
    expect(client.lastUri?.queryParameters['defn'], 'shd');
    expect(stream!.candidates, hasLength(3));
  });

  test('服务器时间偏移时，直播重试会用校正后的时移点重新签名', () async {
    final serverNow = DateTime.now().toUtc().add(const Duration(seconds: 4));
    final client = _ResponseClient({
      'iretcode': 0,
      'playurl': 'https://hlslive-test-cdn.ysp.cctv.cn/live.m3u8?ticket=short',
    }, headers: {'date': HttpDate.format(serverNow)});
    final provider = YangshipinProvider(client: client);
    const channel = TvChannel(
      id: 'cctv1',
      name: 'CCTV-1',
      cnlid: '2024787201',
      livePid: '600001859',
      channelNumber: 1,
    );

    final stream = await provider.resolveStream(channel);

    expect(stream, isNotNull);
    expect(client.requests, 2);
    final firstPlayback = int.parse(client.uris[0].queryParameters['playbacktime']!);
    final correctedPlayback = int.parse(client.uris[1].queryParameters['playbacktime']!);
    expect(correctedPlayback, greaterThan(firstPlayback));
    expect(correctedPlayback - firstPlayback, inInclusiveRange(2, 6));
  });
}
