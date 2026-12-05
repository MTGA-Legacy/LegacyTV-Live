import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:legacytv_live/core/tv/models.dart';
import 'package:legacytv_live/core/tv/yangshipin_provider.dart';

class _ResponseClient extends http.BaseClient {
  final Map<String, dynamic> payload;
  int requests = 0;
  Uri? lastUri;

  _ResponseClient(this.payload);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests++;
    lastUri = request.url;
    return http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(payload))),
      200,
      request: request,
    );
  }
}

void main() {
  test('encrypt=2 is reported but a returned official HLS URL is still attempted', () async {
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

    expect(stream, isNotNull);
    expect(stream!.encrypted, isTrue);
    expect(stream.candidates, hasLength(2));
    expect(stream.source, 'bkliveinfo');
    expect(client.requests, 1);
    expect(client.lastUri?.queryParameters['defn'], 'hd');
    expect(client.lastUri?.queryParameters['playbacktime'], '0');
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
}
