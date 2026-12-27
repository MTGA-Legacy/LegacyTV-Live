import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:legacytv_live/core/network/local_hls_proxy.dart';
import 'package:legacytv_live/core/settings/preferences.dart';
import 'package:legacytv_live/core/tv/models.dart';
import 'package:legacytv_live/core/tv/tv_store.dart';

class _FakeProvider implements TvProvider {
  final Completer<List<TvProgram>> programs = Completer<List<TvProgram>>();
  final Completer<void> programsStarted = Completer<void>();
  int streamRequests = 0;
  bool returnEmpty = false;

  @override
  String get id => 'test';

  @override
  String get title => '测试';

  @override
  Future<List<TvChannel>> listChannels() async => const [];

  @override
  Future<TvStream?> resolveStream(TvChannel channel, {TvQuality quality = TvQuality.high}) async {
    streamRequests++;
    if (returnEmpty) return null;
    return TvStream(
      url: 'https://live.example.test/stream-$streamRequests.m3u8',
      candidates: ['https://live.example.test/stream-$streamRequests.m3u8'],
      source: 'bkliveinfo',
      quality: quality,
    );
  }

  @override
  Future<TvStream?> resolveStreamAt(TvChannel channel, DateTime? playbackTime, {TvQuality quality = TvQuality.high}) => resolveStream(channel, quality: quality);

  @override
  Future<List<TvProgram>> listPrograms(TvChannel channel, DateTime date) {
    if (!programsStarted.isCompleted) programsStarted.complete();
    return programs.future;
  }
}

class _QueuedProvider extends _FakeProvider {
  final Completer<void> firstRequestStarted = Completer<void>();
  final Completer<void> releaseFirstRequest = Completer<void>();
  final requestedChannels = <String>[];

  @override
  Future<TvStream?> resolveStreamAt(TvChannel channel, DateTime? playbackTime, {TvQuality quality = TvQuality.high}) async {
    requestedChannels.add(channel.id);
    if (requestedChannels.length == 1) {
      firstRequestStarted.complete();
      await releaseFirstRequest.future;
    }
    return TvStream(
      url: 'https://live.example.test/${channel.id}.m3u8',
      candidates: ['https://live.example.test/${channel.id}.m3u8'],
      source: 'bkliveinfo',
      quality: quality,
    );
  }
}

class _DelayedProvider extends _FakeProvider {
  final Completer<void> release = Completer<void>();

  @override
  Future<TvStream?> resolveStreamAt(TvChannel channel, DateTime? playbackTime, {TvQuality quality = TvQuality.high}) async {
    await release.future;
    return TvStream(
      url: 'https://live.example.test/refreshed.m3u8',
      candidates: const ['https://live.example.test/refreshed.m3u8'],
      source: 'bkliveinfo',
      quality: quality,
    );
  }
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await TvPreferences.init();
  });

  test('直播地址不等待节目单，令牌续期不要求重建播放器', () async {
    final provider = _FakeProvider();
    final store = TvStore(provider: provider)
      ..current = const TvChannel(
        id: 'cctv3',
        name: 'CCTV-3',
        cnlid: 'cctv3',
        channelNumber: 3,
      );
    final programsLoaded = Completer<void>();
    store.addListener(() {
      if (store.programs.isNotEmpty && !programsLoaded.isCompleted) programsLoaded.complete();
    });

    final firstResolve = store.resolveCurrent();
    await provider.programsStarted.future;
    await Future<void>.delayed(const Duration(milliseconds: 30));
    final playbackReadyBeforePrograms = store.stream != null && !store.resolving;
    expect(provider.programs.isCompleted, isFalse);
    expect(store.streamNeedsRestart, isTrue);
    store.consumeStreamRestart();

    await store.resolveCurrent();
    expect(store.stream?.url, 'https://live.example.test/stream-2.m3u8');
    expect(store.streamNeedsRestart, isFalse);

    provider.programs.complete(const [TvProgram(title: '测试节目')]);
    await firstResolve;
    await programsLoaded.future;
    expect(playbackReadyBeforePrograms, isTrue);
    expect(store.programs.single.title, '测试节目');
    store.dispose();
  });

  test('最近成功请求不会跨清晰度复用', () async {
    final provider = _FakeProvider();
    final store = TvStore(provider: provider)
      ..current = const TvChannel(id: 'cctv3', name: 'CCTV-3', cnlid: 'cctv3', channelNumber: 3);
    const cachedStream = TvStream(
      url: 'https://live.example.test/high.m3u8',
      expiresAt: null,
      quality: TvQuality.high,
    );
    await TvPreferences.saveRecentRequest('test', 'cctv3', {
      'savedAt': DateTime.now().toIso8601String(),
      'stream': cachedStream.toJson(),
    });
    TvPreferences.quality = TvQuality.standard;
    provider.returnEmpty = true;
    await store.resolveCurrent();
    expect(store.lastResolveResult, 'empty');
    expect(store.stream, isNull);
    store.dispose();
  });

  test('同一地址解析请求合并，避免刷新与播放器恢复并发打爆令牌', () async {
    final provider = _FakeProvider();
    final store = TvStore(provider: provider)
      ..current = const TvChannel(id: 'cctv3', name: 'CCTV-3', cnlid: 'cctv3', channelNumber: 3);
    final first = store.resolveCurrent();
    final second = store.resolveCurrent();
    expect(identical(first, second), isTrue);
    await Future.wait([first, second]);
    expect(provider.streamRequests, 1);
    store.dispose();
  });

  test('有效直播缓存先交给播放器，后台地址解析不阻塞首帧', () async {
    final provider = _DelayedProvider();
    final store = TvStore(provider: provider)
      ..current = const TvChannel(id: 'cctv3', name: 'CCTV-3', cnlid: 'cctv3', channelNumber: 3);
    const cachedStream = TvStream(
      url: 'https://live.example.test/cached.m3u8',
      candidates: ['https://live.example.test/cached.m3u8'],
      source: 'bkliveinfo',
      quality: TvQuality.high,
    );
    await TvPreferences.saveRecentRequest('test', 'cctv3', {
      'savedAt': DateTime.now().toIso8601String(),
      'stream': cachedStream.toJson(),
    });

    final resolving = store.resolveCurrent();
    await Future<void>.delayed(Duration.zero);
    expect(store.stream?.url, cachedStream.url);
    expect(store.lastResolveResult, 'cached_pending');

    provider.programs.complete(const []);
    provider.release.complete();
    await resolving;
    expect(store.stream?.url, 'https://live.example.test/refreshed.m3u8');
    expect(store.lastResolveResult, 'ok');
    store.dispose();
  });

  test('切台时会丢弃队列中尚未开始的旧频道解析', () async {
    final provider = _QueuedProvider();
    const firstChannel = TvChannel(id: 'first', name: '第一台', cnlid: 'first', channelNumber: 1);
    const secondChannel = TvChannel(id: 'second', name: '第二台', cnlid: 'second', channelNumber: 2);
    final store = TvStore(provider: provider)
      ..channels = const [firstChannel, secondChannel]
      ..current = firstChannel;

    final first = store.resolveCurrent();
    await provider.firstRequestStarted.future;
    final queuedOld = store.resolveCurrent(force: true);
    final switched = store.select(secondChannel);
    provider.releaseFirstRequest.complete();
    await Future.wait([first, queuedOld, switched]);

    expect(provider.requestedChannels, ['first', 'second']);
    expect(store.current, secondChannel);
    expect(store.stream?.url, 'https://live.example.test/second.m3u8');
    store.dispose();
  });

  test('重试时不重开失效的内存地址或近期缓存，待新地址就绪再启动', () async {
    final provider = _DelayedProvider();
    const old = TvStream(url: 'http://127.0.0.1/old.m3u8');
    final store = TvStore(provider: provider)
      ..current = const TvChannel(id: 'one', name: '频道', cnlid: 'one', channelNumber: 1)
      ..stream = old;
    addTearDown(store.dispose);
    await TvPreferences.saveRecentRequest('test', 'one', {
      'savedAt': DateTime.now().toIso8601String(),
      'stream': old.toJson(),
    });
    final retry = store.retryCurrentStream();
    await Future<void>.delayed(Duration.zero);
    expect(store.stream, isNull);
    expect(store.resolving, isTrue);
    provider.release.complete();
    await retry;
    expect(store.stream?.url, endsWith('refreshed.m3u8'));
    expect(store.streamNeedsRestart, isTrue);
  });

  test('直播启动拒绝回看缓存，关闭自动重试时无地址不安排下一次请求', () async {
    final provider = _FakeProvider()..returnEmpty = true;
    final store = TvStore(provider: provider)
      ..current = const TvChannel(id: 'one', name: '频道', cnlid: 'one', channelNumber: 1);
    addTearDown(store.dispose);
    await TvPreferences.saveRecentRequest('test', 'one', {
      'savedAt': DateTime.now().toIso8601String(),
      'stream': const TvStream(url: 'http://127.0.0.1/replay.m3u8', catchup: true).toJson(),
    });
    store.setAutoRetry(false);
    await store.resolveCurrent();
    expect(store.stream, isNull);
    expect(store.nextRefreshAt, isNull);
  });

  test('分片转发保留 Range 和 206 元数据，按完整响应结算一次', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final store = TvStore(provider: _FakeProvider())
      ..stream = TvStream(url: 'http://127.0.0.1:${upstream.port}/index.m3u8');
    final proxy = LocalHlsProxy(store: store);
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await proxy.close();
      await upstream.close(force: true);
      store.dispose();
    });
    final firstChunk = Completer<void>();
    final finish = Completer<void>();
    upstream.listen((request) async {
      final response = request.response;
      if (request.uri.path.endsWith('.m3u8')) {
        response.write('#EXTM3U\n#EXTINF:5,\npart.ts\n');
      } else if (request.headers.value(HttpHeaders.rangeHeader) == 'bytes=2-5') {
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes 2-5/8');
        response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        response.contentLength = 4;
        response.add([2, 3]);
        await response.flush();
        firstChunk.complete();
        await finish.future;
        response.add([4, 5]);
      } else {
        response.statusCode = HttpStatus.notFound;
      }
      await response.close();
    });
    await proxy.start();
    final manifest = await (await client.getUrl(Uri.parse(proxy.playlistUrl!))).close();
    final media = Uri.parse((await manifest.transform(utf8.decoder).join()).trim().split('\n').last);
    final outbound = await client.getUrl(media);
    outbound.headers.set(HttpHeaders.rangeHeader, 'bytes=2-5');
    final pending = outbound.close();
    await firstChunk.future.timeout(const Duration(seconds: 3));
    expect(proxy.mediaSuccesses, 0);
    finish.complete();
    final partial = await pending;
    expect(partial.statusCode, 206);
    expect(partial.headers.value(HttpHeaders.contentRangeHeader), 'bytes 2-5/8');
    expect(partial.headers.value(HttpHeaders.acceptRangesHeader), 'bytes');
    expect(await partial.expand((chunk) => chunk).toList(), [2, 3, 4, 5]);
    final missing = await (await client.getUrl(media)).close();
    expect(missing.statusCode, 404);
    await missing.drain<void>();
    await Future<void>.delayed(Duration.zero);
    expect(proxy.mediaRequests, 2);
    expect(proxy.mediaSuccesses, 1);
    expect(proxy.mediaFailures, 1);
    expect(proxy.consecutiveMediaFailures, 1);
  });

  test('本地 HLS 地址保持固定并在请求时使用最新直播清单', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final upstreamRoot = 'http://127.0.0.1:${upstream.port}/channel/';
    upstream.listen((request) {
      final name = request.uri.pathSegments.last;
      final segment = name == 'query.m3u8' ? '${name.replaceFirst('.m3u8', '.ts')}' : '${name.replaceFirst('.m3u8', '.ts')}?token=$name';
      request.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType('application', 'vnd.apple.mpegurl')
        ..write('#EXTM3U\n#EXTINF:5,\n$segment\n');
      request.response.close();
    });

    final store = TvStore(provider: _FakeProvider())
      ..stream = TvStream(url: '${upstreamRoot}first.m3u8?auth=one', source: 'bkliveinfo');
    final proxy = LocalHlsProxy(store: store);
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await proxy.close();
      await upstream.close(force: true);
      store.dispose();
    });
    await proxy.start();
    final fixedPlaylistUrl = proxy.playlistUrl!;

    Future<String> readPlaylist() async {
      final request = await client.getUrl(Uri.parse(fixedPlaylistUrl));
      final response = await request.close();
      return response.transform(utf8.decoder).join();
    }

    final first = await readPlaylist();
    expect(first, contains('/hls?url='));
    final firstMediaUrl = RegExp(r'http://127\.0\.0\.1:\d+/hls\?url=[^\s]+').firstMatch(first)!.group(0)!;
    final firstMediaRequest = await client.getUrl(Uri.parse(firstMediaUrl));
    final firstMediaResponse = await firstMediaRequest.close();
    expect(firstMediaResponse.statusCode, HttpStatus.ok);
    expect(await firstMediaResponse.transform(utf8.decoder).join(), contains('#EXTM3U'));

    store.stream = TvStream(url: '${upstreamRoot}query.m3u8?auth=one', source: 'bkliveinfo');
    final inheritedQuery = await readPlaylist();
    expect(inheritedQuery, contains('/hls?url='));

    store.stream = TvStream(url: '${upstreamRoot}second.m3u8?auth=two', source: 'bkliveinfo');
    final second = await readPlaylist();
    expect(proxy.playlistUrl, fixedPlaylistUrl);
    expect(second, contains('/hls?url='));
  });

  test('主线路分片截断时使用备用清单中的同一分片', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final root = 'http://127.0.0.1:${upstream.port}';
    final store = TvStore(provider: _FakeProvider())
      ..stream = TvStream(url: '$root/primary/live.m3u8', candidates: [
        '$root/primary/live.m3u8',
        '$root/backup/live.m3u8',
      ]);
    final proxy = LocalHlsProxy(store: store);
    final client = HttpClient();
    final paths = <String>[];
    addTearDown(() async {
      client.close(force: true);
      await proxy.close();
      await upstream.close(force: true);
      store.dispose();
    });
    upstream.listen((request) async {
      final path = request.uri.path;
      paths.add(path);
      final response = request.response;
      if (path == '/primary/live.m3u8') {
        response.write('#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:101\n#EXTINF:5,\n101.ts\n');
      } else if (path == '/backup/live.m3u8') {
        response.write('#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:100\n#EXTINF:5,\n100.ts\n#EXTINF:5,\n101.ts\n');
      } else if (path == '/primary/101.ts') {
        final socket = await response.detachSocket(writeHeaders: false);
        socket.add(ascii.encode('HTTP/1.1 200 OK\r\nContent-Length: 8\r\nConnection: close\r\n\r\nABC'));
        await socket.flush();
        await socket.close();
        return;
      } else if (path == '/backup/101.ts') {
        response.write('COMPLETE');
      } else {
        response.statusCode = HttpStatus.notFound;
      }
      await response.close();
    });
    await proxy.start();
    final manifest = await (await client.getUrl(Uri.parse(proxy.playlistUrl!))).close();
    final media = (await manifest.transform(utf8.decoder).join()).trim().split('\n').last;
    final segment = await (await client.getUrl(Uri.parse(media))).close();
    expect(segment.statusCode, HttpStatus.ok);
    expect(await segment.transform(utf8.decoder).join(), 'COMPLETE');
    expect(paths, ['/primary/live.m3u8', '/primary/101.ts', '/backup/live.m3u8', '/backup/101.ts']);
    expect(proxy.mediaFailovers, 1);
    expect(proxy.mediaFailures, 0);
  });

  test('整段被截断后按 206 范围拼接，后续优先按已验证的范围请求', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final root = 'http://127.0.0.1:${upstream.port}';
    final store = TvStore(provider: _FakeProvider())
      ..stream = TvStream(url: '$root/live.m3u8', source: 'bkliveinfo');
    final proxy = LocalHlsProxy(store: store);
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await proxy.close();
      await upstream.close(force: true);
      store.dispose();
    });
    const size = 600000;
    final sample = List<int>.generate(size, (i) => (i ~/ 251) % 251);
    var fullRequests = 0;
    upstream.listen((request) async {
      final response = request.response;
      if (request.uri.path == '/live.m3u8') {
        response.write('#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:1\n#EXTINF:5,\n1.ts\n');
      } else {
        final range = RegExp(r'^bytes=(\d+)-(\d+)$')
            .firstMatch(request.headers.value(HttpHeaders.rangeHeader) ?? '');
        if (range == null) {
          fullRequests++;
          final socket = await response.detachSocket(writeHeaders: false);
          socket.add(ascii.encode('HTTP/1.1 200 OK\r\nContent-Length: $size\r\nConnection: close\r\n\r\nABC'));
          await socket.flush();
          await socket.close();
          return;
        }
        final start = int.parse(range[1]!);
        final end = int.parse(range[2]!);
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$size');
        response.contentLength = end - start + 1;
        response.add(sample.sublist(start, end + 1));
      }
      await response.close();
    });
    await proxy.start();
    final manifest = await (await client.getUrl(Uri.parse(proxy.playlistUrl!))).close();
    final uri = Uri.parse((await manifest.transform(utf8.decoder).join()).trim().split('\n').last);
    final full = await (await client.getUrl(uri)).close();
    expect(full.statusCode, HttpStatus.ok);
    expect(full.contentLength, size);
    expect(await full.expand((chunk) => chunk).toList(), orderedEquals(sample));
    final startToEnd = await client.getUrl(uri);
    startToEnd.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
    final partial = await startToEnd.close();
    expect(partial.statusCode, HttpStatus.partialContent);
    expect(partial.headers.value(HttpHeaders.contentRangeHeader), 'bytes 0-${size - 1}/$size');
    expect(await partial.expand((chunk) => chunk).toList(), orderedEquals(sample));
    expect(fullRequests, 1);
    expect(proxy.mediaBlockRecoveries, 1);
    expect(proxy.mediaBlockSuccesses, 2);
  });

  test('备用候选锁定并按清晰度选择 master 清单档位', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final root = 'http://127.0.0.1:${upstream.port}/';
    upstream.listen((request) {
      final path = request.uri.path;
      if (path.endsWith('/bad.m3u8')) {
        request.response
          ..statusCode = HttpStatus.badGateway
          ..write('bad');
      } else if (path == '/master.m3u8') {
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType('application', 'vnd.apple.mpegurl')
          ..write('#EXTM3U\n'
              '#EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=1920x1080,FRAME-RATE=60\n1080-60.m3u8\n'
              '#EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1920x1080,FRAME-RATE=30\n1080-30.m3u8\n'
              '#EXT-X-STREAM-INF:BANDWIDTH=1500000,RESOLUTION=1280x720\n720.m3u8\n');
      } else if (path.endsWith('/inline-master.m3u8')) {
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType('application', 'vnd.apple.mpegurl')
          ..write('#EXTM3U\n'
              '#EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1920x1080,FRAME-RATE=30,URI="inline-1080.m3u8"\n'
              '#EXT-X-STREAM-INF:BANDWIDTH=1500000,RESOLUTION=1280x720,URI="inline-720.m3u8"\n');
      } else if (path.endsWith('/inline-1080.m3u8') || path.endsWith('/inline-720.m3u8')) {
        final height = path.endsWith('/inline-720.m3u8') ? '720' : '1080';
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType('application', 'vnd.apple.mpegurl')
          ..write('#EXTM3U\n#EXTINF:5,\ninline-$height.ts\n');
      } else if (path.endsWith('/1080-60.m3u8') || path.endsWith('/1080-30.m3u8') || path.endsWith('/720.m3u8')) {
        final height = path.endsWith('/720.m3u8') ? '720' : '1080';
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType('application', 'vnd.apple.mpegurl')
          ..write('#EXTM3U\n#EXTINF:5,\n$height.ts\n');
      } else if (path.endsWith('/fallback-master.m3u8')) {
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType('application', 'vnd.apple.mpegurl')
          ..write('#EXTM3U\n'
              '#EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=2560x1440\n1440.m3u8\n');
      } else if (path.endsWith('/1440.m3u8')) {
        const height = '1440';
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType('application', 'vnd.apple.mpegurl')
          ..write('#EXTM3U\n#EXTINF:5,\n$height.ts\n');
      } else {
        request.response.statusCode = HttpStatus.notFound;
      }
      request.response.close();
    });

    final store = TvStore(provider: _FakeProvider())
      ..stream = TvStream(
        url: '${root}bad.m3u8',
        candidates: ['${root}bad.m3u8', '${root}master.m3u8'],
        source: 'bkliveinfo',
        quality: TvQuality.standard,
      );
    final proxy = LocalHlsProxy(store: store);
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await proxy.close();
      await upstream.close(force: true);
      store.dispose();
    });
    await proxy.start();

    final request = await client.getUrl(Uri.parse(proxy.playlistUrlFor(1)!));
    final response = await request.close();
    final playlist = await response.transform(utf8.decoder).join();
    expect(response.statusCode, HttpStatus.ok);
    expect(playlist, contains('/hls?url='));
    final encodedStandard = RegExp(r'/hls\?url=([^\n]+)').firstMatch(playlist)!.group(1)!;
    final decodedStandard = utf8.decode(base64Url.decode(encodedStandard + '=' * ((4 - encodedStandard.length % 4) % 4)));
    expect(decodedStandard, endsWith('/720.ts'));
    expect(decodedStandard, isNot(endsWith('/1080.ts')));
    expect(proxy.diagnostics['lastCandidateIndex'], 1);
    expect(proxy.diagnostics['lastCandidateSuccess'], isTrue);

    store.stream = TvStream(
      url: '${root}master.m3u8',
      candidates: ['${root}master.m3u8'],
      source: 'bkliveinfo',
      quality: TvQuality.high,
    );
    final highRequest = await client.getUrl(Uri.parse(proxy.playlistUrlFor(0)!));
    final highResponse = await highRequest.close();
    final highPlaylist = await highResponse.transform(utf8.decoder).join();
    expect(highResponse.statusCode, HttpStatus.ok);
    expect(highPlaylist, contains('/hls?url='));
    final encodedHigh = RegExp(r'/hls\?url=([^\n]+)').firstMatch(highPlaylist)!.group(1)!;
    final decodedHigh = utf8.decode(base64Url.decode(encodedHigh + '=' * ((4 - encodedHigh.length % 4) % 4)));
    expect(decodedHigh, endsWith('/1080.ts'));
    expect(proxy.diagnostics['lastVariantWidth'], 1920);
    expect(proxy.diagnostics['lastVariantHeight'], 1080);
    expect(proxy.diagnostics['lastVariantFrameRate'], 30);
    expect(proxy.diagnostics['lastVariantBandwidth'], 2500000);

    store.stream = TvStream(
      url: '${root}inline-master.m3u8',
      candidates: ['${root}inline-master.m3u8'],
      source: 'bkliveinfo',
      quality: TvQuality.high,
    );
    final inlineRequest = await client.getUrl(Uri.parse(proxy.playlistUrlFor(0)!));
    final inlineResponse = await inlineRequest.close();
    final inlinePlaylist = await inlineResponse.transform(utf8.decoder).join();
    expect(inlineResponse.statusCode, HttpStatus.ok);
    final encodedInline = RegExp(r'/hls\?url=([^\n]+)').firstMatch(inlinePlaylist)!.group(1)!;
    final decodedInline = utf8.decode(base64Url.decode(encodedInline + '=' * ((4 - encodedInline.length % 4) % 4)));
    expect(decodedInline, endsWith('/inline-1080.ts'));
    expect(proxy.diagnostics['lastVariantHeight'], 1080);

    // 目标清晰度不存在时仍要选择最接近的媒体档位，不能把 master 清单
    // 原样交给 IJK。这个场景会让旧的 1 << 30 上限无法选中任何候选。
    store.stream = TvStream(
      url: '${root}fallback-master.m3u8',
      candidates: ['${root}fallback-master.m3u8'],
      source: 'bkliveinfo',
      quality: TvQuality.high,
    );
    final fallbackRequest = await client.getUrl(Uri.parse(proxy.playlistUrlFor(0)!));
    final fallbackResponse = await fallbackRequest.close();
    final fallbackPlaylist = await fallbackResponse.transform(utf8.decoder).join();
    expect(fallbackResponse.statusCode, HttpStatus.ok);
    final encodedFallback = RegExp(r'/hls\?url=([^\n]+)').firstMatch(fallbackPlaylist)!.group(1)!;
    final decodedFallback = utf8.decode(base64Url.decode(encodedFallback + '=' * ((4 - encodedFallback.length % 4) % 4)));
    expect(decodedFallback, endsWith('/1440.ts'));
  });
}
