import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../debug/diagnostics.dart';
import '../log/logger.dart';
import '../tv/tv_store.dart';

/// Keeps IJK attached to one loopback playlist URL while the short-lived
/// Yangshipin URL is refreshed in TvStore. Segment requests still go directly
/// from IJK to the CDN; only small playlist files pass through this server.
class LocalHlsProxy {
  final TvStore store;
  final HttpClient _client = HttpClient();
  final _logger = LoggerStore.create('HLS代理');
  HttpServer? _server;

  LocalHlsProxy({required this.store});

  String? get playlistUrl => _server == null ? null : 'http://127.0.0.1:${_server!.port}/live.m3u8';

  Future<void> start() async {
    if (_server != null) return;
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen(_handle, onError: (Object error) => _logger.warning('本地播放列表代理异常：$error'));
  }

  Future<void> _handle(HttpRequest request) async {
    if (request.method != 'GET' || request.uri.path != '/live.m3u8') {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }

    final stream = store.stream;
    if (stream == null || stream.url.isEmpty) {
      request.response.statusCode = HttpStatus.serviceUnavailable;
      await request.response.close();
      return;
    }

    final candidates = stream.candidates.isEmpty ? <String>[stream.url] : stream.candidates;
    final startedAt = DateTime.now();
    for (final candidate in candidates) {
      try {
        final upstreamRequest = await _client.getUrl(Uri.parse(candidate)).timeout(const Duration(seconds: 5));
        upstreamRequest.headers.set(HttpHeaders.userAgentHeader, stream.headers['User-Agent'] ?? stream.headers['user-agent'] ?? 'qqlive');
        upstreamRequest.headers.set(HttpHeaders.refererHeader, stream.headers['Referer'] ?? stream.headers['referer'] ?? 'https://live.cctv.cn/');
        upstreamRequest.headers.set(HttpHeaders.acceptHeader, 'application/vnd.apple.mpegurl, */*');
        final upstream = await upstreamRequest.close().timeout(const Duration(seconds: 8));
        final body = await upstream.fold<BytesBuilder>(BytesBuilder(), (builder, chunk) {
          builder.add(chunk);
          return builder;
        }).then((builder) => builder.takeBytes());
        if (upstream.statusCode != HttpStatus.ok) continue;

        final manifest = utf8.decode(body, allowMalformed: true);
        if (!manifest.trimLeft().startsWith('#EXTM3U')) continue;
        final sourceUri = Uri.parse(candidate);
        final rewritten = manifest.split('\n').map((line) {
          final trimmed = line.trimRight();
          if (trimmed.isEmpty) return trimmed;
          final withAttributes = trimmed.replaceAllMapped(RegExp(r'URI="([^"]+)"'), (match) {
            final uri = sourceUri.resolve(match.group(1)!);
            return 'URI="$uri"';
          });
          if (withAttributes.startsWith('#')) return withAttributes;
          return sourceUri.resolve(withAttributes).toString();
        }).join('\n');

        request.response
          ..statusCode = HttpStatus.ok
          ..headers.set(HttpHeaders.contentTypeHeader, 'application/vnd.apple.mpegurl; charset=utf-8')
          ..headers.set(HttpHeaders.cacheControlHeader, 'no-cache, no-store, must-revalidate')
          ..headers.set(HttpHeaders.pragmaHeader, 'no-cache')
          ..headers.set(HttpHeaders.accessControlAllowOriginHeader, '*');
        request.response.write(rewritten);
        await request.response.close();
        DiagnosticsStore.record('hls_manifest', {
          'statusCode': upstream.statusCode,
          'elapsedMs': DateTime.now().difference(startedAt).inMilliseconds,
          'referenceCount': RegExp(r'^(?!#).+', multiLine: true).allMatches(manifest).length,
        });
        return;
      } catch (error) {
        _logger.warning('拉取 HLS 播放列表失败：$error');
      }
    }

    request.response.statusCode = HttpStatus.badGateway;
    await request.response.close();
    DiagnosticsStore.record('hls_manifest', {
      'statusCode': HttpStatus.badGateway,
      'elapsedMs': DateTime.now().difference(startedAt).inMilliseconds,
      'referenceCount': 0,
    });
  }

  Future<void> close() async {
    await _server?.close(force: true);
    _server = null;
    _client.close(force: true);
  }
}
