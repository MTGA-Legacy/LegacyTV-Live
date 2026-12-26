import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../debug/diagnostics.dart';
import '../log/logger.dart';
import '../tv/models.dart';
import '../tv/tv_store.dart';

/// Keeps IJK attached to one loopback playlist URL while the short-lived
/// Yangshipin URL is refreshed in TvStore. Playlists, keys and media segments
/// pass through this server so every request uses the current CDN token and
/// the Android 4.4 player never talks to an expired URL directly.
class LocalHlsProxy {
  static const _manifestRequestTimeout = Duration(seconds: 4);
  static const _mediaConnectTimeout = Duration(seconds: 4);
  static const _mediaHeadersTimeout = Duration(seconds: 6);
  static const _mediaBodyTimeout = Duration(seconds: 12);
  final TvStore store;
  final HttpClient _client = HttpClient();
  final _logger = LoggerStore.create('HLS代理');
  HttpServer? _server;
  Future<void>? _startFuture;
  bool _closing = false;
  int manifestRequests = 0;
  int manifestSuccesses = 0;
  int manifestFailures = 0;
  int consecutiveManifestFailures = 0;
  int? lastManifestStatusCode;
  int? lastManifestDurationMs;
  DateTime? lastManifestAt;
  DateTime? lastManifestSuccessAt;
  int? lastCandidateIndex;
  String? lastCandidateHost;
  int? lastCandidateStatusCode;
  int? lastCandidateDurationMs;
  bool? lastCandidateSuccess;
  int mediaRequests = 0;
  int mediaSuccesses = 0;
  int mediaFailures = 0;
  int consecutiveMediaFailures = 0;
  int? lastMediaStatusCode;
  int? lastMediaBytes;
  int? lastMediaExpectedBytes;
  String? lastMediaErrorStage;
  String? lastMediaErrorType;
  int mediaCancelled = 0;
  int? lastMediaDurationMs;
  int? lastVariantWidth;
  int? lastVariantHeight;
  double? lastVariantFrameRate;
  int? lastVariantBandwidth;
  String? lastVariantQuality;
  int? lastMediaSequence;
  int? lastSegmentCount;
  int manifestCacheHits = 0;
  DateTime? lastManifestCacheAt;
  String? _lastManifestCandidate;
  String? _lastManifestStreamKey;
  String? _lastManifestText;
  String? lastManifestErrorType;
  String? lastManifestErrorStage;

  Map<String, dynamic> get diagnostics => {
        'manifestRequests': manifestRequests,
        'manifestSuccesses': manifestSuccesses,
        'manifestFailures': manifestFailures,
        'consecutiveManifestFailures': consecutiveManifestFailures,
        'lastManifestStatusCode': lastManifestStatusCode,
        'lastManifestDurationMs': lastManifestDurationMs,
        'lastManifestAt': lastManifestAt?.toIso8601String(),
        'lastManifestSuccessAt': lastManifestSuccessAt?.toIso8601String(),
        'lastCandidateIndex': lastCandidateIndex,
        'lastCandidateHost': lastCandidateHost,
        'lastCandidateStatusCode': lastCandidateStatusCode,
        'lastCandidateDurationMs': lastCandidateDurationMs,
        'lastCandidateSuccess': lastCandidateSuccess,
        'mediaRequests': mediaRequests,
        'mediaSuccesses': mediaSuccesses,
        'mediaFailures': mediaFailures,
        'consecutiveMediaFailures': consecutiveMediaFailures,
        'lastMediaStatusCode': lastMediaStatusCode,
        'lastMediaBytes': lastMediaBytes,
        'lastMediaExpectedBytes': lastMediaExpectedBytes,
        'lastMediaErrorStage': lastMediaErrorStage,
        'lastMediaErrorType': lastMediaErrorType,
        'mediaCancelled': mediaCancelled,
        'lastMediaDurationMs': lastMediaDurationMs,
        'lastVariantWidth': lastVariantWidth,
        'lastVariantHeight': lastVariantHeight,
        'lastVariantFrameRate': lastVariantFrameRate,
        'lastVariantBandwidth': lastVariantBandwidth,
        'lastVariantQuality': lastVariantQuality,
        'lastMediaSequence': lastMediaSequence,
        'lastSegmentCount': lastSegmentCount,
        'manifestCacheHits': manifestCacheHits,
        'lastManifestCacheAt': lastManifestCacheAt?.toIso8601String(),
        'lastManifestErrorType': lastManifestErrorType,
        'lastManifestErrorStage': lastManifestErrorStage,
      };

  LocalHlsProxy({required this.store}) {
    // Old Android networking stacks are more reliable when idle sockets are
    // retired quickly. A small connection pool also prevents a failed CDN
    // socket from blocking all manifest and segment requests.
    _client.connectionTimeout = const Duration(seconds: 5);
    _client.idleTimeout = const Duration(seconds: 8);
    // 播放器会并行拉取清单、视频分片和密钥；4 个连接时清单可能排在
    // 高码率分片之后，表现为画面停在上一段。6 个连接仍保持较小内存占用。
    _client.maxConnectionsPerHost = 6;
  }

  String? get playlistUrl => playlistUrlFor(0);

  String? playlistUrlFor(int candidateIndex) => _server == null ? null : 'http://127.0.0.1:${_server!.port}/live.m3u8?candidate=$candidateIndex';

  String _localMediaUrl(Uri source) {
    final encoded = base64Url.encode(utf8.encode(source.toString())).replaceAll('=', '');
    return 'http://127.0.0.1:${_server!.port}/hls?url=$encoded';
  }

  Future<void> start() {
    if (_server != null) return Future<void>.value();
    return _startFuture ??= _start().whenComplete(() => _startFuture = null);
  }

  Future<void> _start() async {
    if (_closing) return;
    try {
      _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    } on SocketException catch (error) {
      _logger.warning('本地播放列表代理启动失败：${error.message}');
      _server = null;
      return;
    }
    if (_closing) {
      await _server?.close(force: true);
      _server = null;
      return;
    }
    _server!.listen(_handle, onError: (Object error) => _logger.warning('本地播放列表代理异常：$error'));
  }

  Future<void> _handle(HttpRequest request) async {
    // HttpServer.listen 不等待异步回调。切台关闭连接时避免向已关闭的响应二次写入。
    try {
      await _serve(request);
    } catch (error) {
      if (!_closing) _logger.warning('本地响应结束：${error.runtimeType}');
      try {
        await request.response.close();
      } catch (_) {}
    }
  }

  Future<void> _serve(HttpRequest request) async {
    if (request.method != 'GET' || (request.uri.path != '/live.m3u8' && request.uri.path != '/hls')) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }

    if (request.uri.path == '/hls') {
      await _handleMedia(request);
      return;
    }

    final stream = store.stream;
    if (stream == null || stream.url.isEmpty) {
      _recordManifest(success: false, statusCode: HttpStatus.serviceUnavailable, startedAt: DateTime.now(), reason: 'no_stream');
      request.response.statusCode = HttpStatus.serviceUnavailable;
      await request.response.close();
      return;
    }

    final allCandidates = stream.candidates.isEmpty ? <String>[stream.url] : stream.candidates;
    final streamKey = '${stream.url}|${stream.quality.key}|${allCandidates.join("\u001f")}';
    final requestedIndex = int.tryParse(request.uri.queryParameters['candidate'] ?? '0') ?? 0;
    final startIndex = requestedIndex.clamp(0, allCandidates.length - 1).toInt();
    lastCandidateIndex = startIndex;
    final candidates = <String>[...allCandidates.skip(startIndex), ...allCandidates.take(startIndex)];
    final startedAt = DateTime.now();
    var lastStatusCode = HttpStatus.badGateway;
    var writingResponse = false;
    final encryptionMethods = <String>{};
    for (var offset = 0; offset < candidates.length; offset++) {
      final candidate = candidates[offset];
      final candidateIndex = (startIndex + offset) % allCandidates.length;
      final candidateStartedAt = DateTime.now();
      final deadline = candidateStartedAt.add(_manifestRequestTimeout);
      lastStatusCode = HttpStatus.badGateway;
      lastCandidateIndex = candidateIndex;
      lastCandidateHost = Uri.tryParse(candidate)?.host;
      try {
        // 单个 CDN 节点不能占满短令牌窗口；总计时到期就切备用入口。
        // 清单请求必须有总截止时间。旧实现把连接、响应头和正文分别
        // 计时，坏节点一次就可能阻塞约 9 秒，电视看起来像“卡在上一台”。
        var fetched = await _fetchManifest(Uri.parse(candidate), stream, deadline);
        lastManifestErrorType = null;
        lastManifestErrorStage = null;
        lastStatusCode = fetched.statusCode;
        if (fetched.statusCode != HttpStatus.ok || !fetched.text.trimLeft().startsWith('#EXTM3U')) {
          _recordCandidate(candidateIndex, fetched.statusCode, candidateStartedAt, false);
          continue;
        }

        // 官方地址有时是 master playlist。若把 master 中的 variant 直接
        // 交给 IJK，variant 地址不会经过本地代理，短令牌过期后会出现“有
        // 声无画面、十秒冻结”。这里拍平一层，只把媒体清单交给播放器。
        final variant = _firstVariant(fetched.text, fetched.uri, stream.quality);
        lastVariantWidth = variant?.width;
        lastVariantHeight = variant?.height;
        lastVariantFrameRate = variant?.frameRate;
        lastVariantBandwidth = variant?.bandwidth;
        lastVariantQuality = stream.quality.key;
        if (variant != null) {
          // 主清单选档后的媒体清单也必须受同一个总截止时间约束。
          // 如果只限制主清单，坏 CDN 会在这里按连接、响应头和正文
          // 分段等待，Android 4.4 首次进入会再次出现数秒空等。
          fetched = await _fetchManifest(variant.uri, stream, deadline);
          lastStatusCode = fetched.statusCode;
          if (fetched.statusCode != HttpStatus.ok || !fetched.text.trimLeft().startsWith('#EXTM3U')) {
            _recordCandidate(candidateIndex, fetched.statusCode, candidateStartedAt, false);
            continue;
          }
        }

        final manifest = fetched.text;
        lastMediaSequence = _mediaSequence(manifest);
        lastSegmentCount = _segmentCount(manifest);
        encryptionMethods.addAll(RegExp(r'^#EXT-X-KEY:METHOD=([^,]+)', multiLine: true)
            .allMatches(manifest)
            .map((match) => match.group(1)!.trim()));
        final sourceUri = fetched.uri;
        if (!manifest.split(RegExp(r'\r?\n')).any((line) => line.trim().isNotEmpty && !line.trim().startsWith('#'))) {
          _recordCandidate(candidateIndex, fetched.statusCode, candidateStartedAt, false);
          continue;
        }
        final rewritten = manifest.split('\n').map((line) {
          final trimmed = line.trimRight();
          if (trimmed.isEmpty) return trimmed;
          final withAttributes = trimmed.replaceAllMapped(RegExp(r'URI="([^"]+)"'), (match) {
            final uri = _resolvePlaylistUri(sourceUri, match.group(1)!);
            return 'URI="${_localMediaUrl(uri)}"';
          });
          if (withAttributes.startsWith('#')) return withAttributes;
          return _localMediaUrl(_resolvePlaylistUri(sourceUri, withAttributes));
        }).join('\n');

        writingResponse = true;
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.set(HttpHeaders.contentTypeHeader, 'application/vnd.apple.mpegurl; charset=utf-8')
          ..headers.set(HttpHeaders.cacheControlHeader, 'no-cache, no-store, must-revalidate')
          ..headers.set(HttpHeaders.pragmaHeader, 'no-cache')
          ..headers.set(HttpHeaders.accessControlAllowOriginHeader, '*');
        request.response.write(rewritten);
        await request.response.close();
        _lastManifestCandidate = candidate;
        _lastManifestStreamKey = streamKey;
        _lastManifestText = rewritten;
        lastManifestCacheAt = DateTime.now();
        _recordCandidate(candidateIndex, fetched.statusCode, candidateStartedAt, true);
        _recordManifest(success: true, statusCode: fetched.statusCode, startedAt: startedAt, keyMethods: encryptionMethods.toList());
        DiagnosticsStore.record('hls_manifest', {
          'statusCode': fetched.statusCode,
          'elapsedMs': DateTime.now().difference(startedAt).inMilliseconds,
          'referenceCount': RegExp(r'^(?!#).+', multiLine: true).allMatches(manifest).length,
          'keyMethods': encryptionMethods.toList(growable: false),
          'flattenedVariant': variant != null,
          'variantWidth': lastVariantWidth,
          'variantHeight': lastVariantHeight,
          'variantFrameRate': lastVariantFrameRate,
          'variantBandwidth': lastVariantBandwidth,
          'quality': stream.quality.key,
          'mediaSequence': lastMediaSequence,
          'segmentCount': lastSegmentCount,
        });
        return;
      } catch (error) {
        if (writingResponse || _closing) return;
        lastStatusCode = HttpStatus.badGateway;
        lastManifestErrorType = error.runtimeType.toString();
        lastManifestErrorStage = error is TimeoutException ? error.message ?? 'manifest_total_timeout' : 'manifest_request';
        _recordCandidate(candidateIndex, lastStatusCode, candidateStartedAt, false, error: error.runtimeType.toString());
        _logger.warning('拉取 HLS 播放列表失败（${error.runtimeType}，${lastManifestErrorStage!}）');
      }
    }

    // CDN 清单偶发超时不应立即让 IJK 丢失整个播放链路。短时间内复用
    // 最近一次同一候选的已改写清单，让播放器继续请求下一个分片；下一次
    // 播放列表刷新仍会回到上游，令牌恢复后自动切换到新清单。
    final cachedAt = lastManifestCacheAt;
    final currentCandidate = allCandidates[startIndex];
    if (_lastManifestText != null && cachedAt != null && currentCandidate == _lastManifestCandidate && streamKey == _lastManifestStreamKey && DateTime.now().difference(cachedAt) <= const Duration(seconds: 4)) {
      manifestCacheHits++;
      request.response
        ..statusCode = HttpStatus.ok
        ..headers.set(HttpHeaders.contentTypeHeader, 'application/vnd.apple.mpegurl; charset=utf-8')
        ..headers.set(HttpHeaders.cacheControlHeader, 'no-cache, no-store, must-revalidate')
        ..headers.set(HttpHeaders.pragmaHeader, 'no-cache')
        ..headers.set(HttpHeaders.accessControlAllowOriginHeader, '*');
      request.response.write(_lastManifestText);
      await request.response.close();
      _recordManifest(success: true, statusCode: HttpStatus.ok, startedAt: startedAt, reason: 'stale_cache');
      DiagnosticsStore.record('hls_manifest_cache', {
        'candidateIndex': startIndex,
        'ageMs': DateTime.now().difference(cachedAt).inMilliseconds,
      });
      return;
    }
    request.response.statusCode = HttpStatus.badGateway;
    await request.response.close();
    _recordManifest(success: false, statusCode: lastStatusCode, startedAt: startedAt, reason: 'upstream_unavailable');
    DiagnosticsStore.record('hls_manifest', {
      'statusCode': HttpStatus.badGateway,
      'upstreamStatusCode': lastStatusCode,
      'elapsedMs': DateTime.now().difference(startedAt).inMilliseconds,
      'referenceCount': 0,
      'keyMethods': encryptionMethods.toList(growable: false),
    });
  }

  Future<void> _handleMedia(HttpRequest request) async {
    final encoded = request.uri.queryParameters['url'];
    if (encoded == null || encoded.isEmpty) {
      request.response.statusCode = HttpStatus.badRequest;
      await request.response.close();
      return;
    }
    Uri? source;
    try {
      var value = encoded;
      value += '=' * ((4 - value.length % 4) % 4);
      source = Uri.parse(utf8.decode(base64Url.decode(value)));
    } catch (_) {
      request.response.statusCode = HttpStatus.badRequest;
      await request.response.close();
      return;
    }
    final sourceUri = source;
    if (sourceUri.scheme != 'http' && sourceUri.scheme != 'https') {
      request.response.statusCode = HttpStatus.badRequest;
      await request.response.close();
      return;
    }
    final startedAt = DateTime.now();
    final id = ++mediaRequests;
    final response = request.response;
    HttpClientRequest? upstreamRequest;
    int? status;
    int? expected;
    var bytes = 0;
    var fetchAttempts = 0;
    var stage = 'connect';
    var committed = false;
    var success = false;
    var cancelled = false;
    String? errorType;
    try {
      final stream = store.stream;
      Uint8List? completeBody;
      HttpClientResponse? completedResponse;
      for (var attempt = 0; attempt < 2; attempt++) {
        fetchAttempts++;
        final outbound = await _open(sourceUri, _mediaConnectTimeout);
        upstreamRequest = outbound;
        outbound.headers.set(HttpHeaders.userAgentHeader, stream?.headers['User-Agent'] ?? stream?.headers['user-agent'] ?? 'qqlive');
        outbound.headers.set(HttpHeaders.refererHeader, stream?.headers['Referer'] ?? stream?.headers['referer'] ?? 'https://live.cctv.cn/');
        outbound.headers.set(HttpHeaders.acceptHeader, '*/*');
        outbound.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
        outbound.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        for (final name in [HttpHeaders.rangeHeader, HttpHeaders.ifRangeHeader]) {
          final value = request.headers.value(name);
          if (value != null) outbound.headers.set(name, value);
        }
        stage = 'headers';
        final upstream = await outbound.close().timeout(_mediaHeadersTimeout);
        status = upstream.statusCode;
        if (status < 200 || status >= 300) {
          stage = 'status';
          await upstream.timeout(_mediaBodyTimeout).drain<void>();
          response.statusCode = status;
          committed = true;
          await response.close().timeout(_mediaBodyTimeout);
          return;
        }

        expected = upstream.contentLength >= 0 ? upstream.contentLength : null;
        bytes = 0;
        final body = BytesBuilder(copy: false);
        try {
          stage = 'body';
          await for (final chunk in upstream.timeout(_mediaBodyTimeout)) {
            body.add(chunk);
            bytes += chunk.length;
          }
          if (expected != null && bytes != expected) throw const HttpException('Incomplete body');
          completedResponse = upstream;
          completeBody = body.takeBytes();
          break;
        } catch (error) {
          errorType = error.runtimeType.toString();
          if (attempt == 1) rethrow;
          stage = 'retry';
          outbound.abort();
        }
      }
      final upstream = completedResponse;
      final body = completeBody;
      final completedStatus = status;
      if (upstream == null || body == null || completedStatus == null) {
        throw const HttpException('Incomplete body');
      }

      response.statusCode = completedStatus;
      response.headers.set(HttpHeaders.cacheControlHeader, 'no-cache, no-store, must-revalidate');
      response.headers.set(HttpHeaders.accessControlAllowOriginHeader, '*');
      for (final name in [
        HttpHeaders.contentTypeHeader, HttpHeaders.contentRangeHeader, HttpHeaders.acceptRangesHeader,
        HttpHeaders.etagHeader, HttpHeaders.lastModifiedHeader,
      ]) {
        final value = upstream.headers[name];
        if (value != null) response.headers.set(name, value);
      }
      stage = 'downstream';
      if (expected != null) response.contentLength = expected;
      response.add(body);
      committed = true;
      await response.close().timeout(_mediaBodyTimeout);
      success = true;
    } catch (error) {
      errorType = error.runtimeType.toString();
      cancelled = _closing || stage == 'downstream';
      upstreamRequest?.done.ignore();
      upstreamRequest?.abort();
      try {
        if (!committed) {
          response.headers.removeAll(HttpHeaders.contentRangeHeader);
          response.statusCode = HttpStatus.badGateway;
        }
        await response.close().timeout(_mediaBodyTimeout);
      } catch (_) {
        // 已提交的短正文只能关闭连接，不能改写为新的 HTTP 响应。
      }
    } finally {
      if (cancelled) {
        mediaCancelled++;
      } else if (success) {
        mediaSuccesses++;
        consecutiveMediaFailures = 0;
      } else {
        mediaFailures++;
        consecutiveMediaFailures++;
      }
      lastMediaStatusCode = status;
      lastMediaBytes = bytes;
      lastMediaExpectedBytes = expected;
      lastMediaDurationMs = DateTime.now().difference(startedAt).inMilliseconds;
      lastMediaErrorStage = success ? null : stage;
      lastMediaErrorType = errorType;
      DiagnosticsStore.record('hls_segment', {
        'requestId': id,
        'host': sourceUri.host,
        'statusCode': status,
        'elapsedMs': lastMediaDurationMs,
        'bytes': bytes,
        'expectedBytes': expected,
        'attempts': fetchAttempts,
        'success': success,
        'cancelled': cancelled,
        if (!success) 'stage': stage,
        if (errorType != null) 'errorType': errorType,
      });
    }
  }

  // Future.timeout 不会撤销底层 getUrl。迟到的请求必须主动归还连接池。
  Future<HttpClientRequest> _open(Uri uri, Duration timeout) {
    var expired = false;
    return _client.getUrl(uri).then((request) {
      if (expired) {
        request.done.ignore();
        request.abort();
      }
      return request;
    }).timeout(timeout, onTimeout: () {
      expired = true;
      throw TimeoutException('connect');
    });
  }

  void _recordCandidate(int index, int statusCode, DateTime startedAt, bool success, {String? error}) {
    lastCandidateIndex = index;
    lastCandidateStatusCode = statusCode;
    lastCandidateDurationMs = DateTime.now().difference(startedAt).inMilliseconds;
    lastCandidateSuccess = success;
    DiagnosticsStore.record('hls_candidate', {
      'candidateIndex': index,
      'candidateHost': lastCandidateHost,
      'candidateCount': store.stream?.candidates.length ?? 0,
      'statusCode': statusCode,
      'elapsedMs': lastCandidateDurationMs,
      'success': success,
      if (error != null) 'errorType': error,
    });
  }

  Future<_HlsManifest> _fetchManifest(Uri uri, TvStream stream, DateTime deadline) async {
    Duration remaining() {
      final time = deadline.difference(DateTime.now());
      if (time <= Duration.zero) throw TimeoutException('manifest_total_timeout');
      return time;
    }

    final request = await _open(uri, remaining());
    request.headers.set(HttpHeaders.userAgentHeader, stream.headers['User-Agent'] ?? stream.headers['user-agent'] ?? 'qqlive');
    request.headers.set(HttpHeaders.refererHeader, stream.headers['Referer'] ?? stream.headers['referer'] ?? 'https://live.cctv.cn/');
    request.headers.set(HttpHeaders.acceptHeader, 'application/vnd.apple.mpegurl, */*');
    request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    late final HttpClientResponse response;
    final body = BytesBuilder();
    try {
      final headerTimeout = remaining();
      response = await request.close().timeout(headerTimeout, onTimeout: () => throw TimeoutException('manifest_headers'));
      // 使用绝对截止时间，避免慢速小块响应不断延长整个清单的等待。
      final iterator = StreamIterator<List<int>>(response);
      try {
        while (true) {
          final bodyTimeout = remaining();
          if (!await iterator.moveNext().timeout(bodyTimeout, onTimeout: () => throw TimeoutException('manifest_body'))) break;
          body.add(iterator.current);
        }
      } finally {
        await iterator.cancel();
      }
    } catch (_) {
      request.done.ignore();
      request.abort();
      rethrow;
    }
    // 相对分片必须以最终重定向地址为基址。使用请求前的地址会让 CDN
    // 重定向后的 playlist 解析到错误主机，表现为有声无画面或持续卡顿。
    var effectiveUri = uri;
    for (final redirect in response.redirects) {
      effectiveUri = effectiveUri.resolve(redirect.location.toString());
    }
    return _HlsManifest(response.statusCode, utf8.decode(body.takeBytes(), allowMalformed: true), effectiveUri);
  }

  _HlsVariant? _firstVariant(String text, Uri base, TvQuality quality) {
    final lines = text.split(RegExp(r'\r?\n'));
    _HlsVariant? selected;
    // 不要用一个可能小于候选评分的固定上限。没有精确目标档位时，
    // 高质量要优先选择不低于 1080p 的档位，避免因为“距离 720p 更近”
    // 而静默降档；标准质量则优先选择不高于 720p 的档位，控制老电视
    // 的软件解码负载。
    int? selectedScore;
    final targetHeight = quality == TvQuality.high ? 1080 : 720;
    for (var index = 0; index < lines.length; index++) {
      if (!lines[index].trim().startsWith('#EXT-X-STREAM-INF')) continue;
      final attributes = lines[index].trim();
      String? value = RegExp(r'\bURI="([^"]+)"', caseSensitive: false).firstMatch(attributes)?.group(1);
      if (value == null) {
        for (var next = index + 1; next < lines.length; next++) {
          final nextValue = lines[next].trim();
          if (nextValue.isEmpty || nextValue.startsWith('#')) continue;
          value = nextValue;
          break;
        }
      }
      if (value == null || value.isEmpty) continue;
      final uri = _resolvePlaylistUri(base, value);
      final resolution = RegExp(r'RESOLUTION=(\d+)x(\d+)', caseSensitive: false).firstMatch(attributes);
      final width = int.tryParse(resolution?.group(1) ?? '');
      final height = int.tryParse(resolution?.group(2) ?? '');
      final bandwidth = int.tryParse(RegExp(r'(?:AVERAGE-BANDWIDTH|BANDWIDTH)=(\d+)', caseSensitive: false).firstMatch(attributes)?.group(1) ?? '');
      final frameRate = double.tryParse(RegExp(r'FRAME-RATE=([0-9.]+)', caseSensitive: false).firstMatch(attributes)?.group(1) ?? '');
      final candidate = _HlsVariant(uri, width, height, frameRate, bandwidth);
      final score = height == null
          ? 1000000000
          : quality == TvQuality.high
              ? (height >= targetHeight ? height - targetHeight : 1000000 + targetHeight - height)
              : (height <= targetHeight ? targetHeight - height : 1000000 + height - targetHeight);
      // 同一分辨率下优先 30fps，再优先较低码率。对 API19 的软件解码而言，
      // 这仍是 1080p，但能减少每秒帧数和每秒需要处理的数据量；如果只有
      // 60fps 或只有一个 1080p 档位，则仍然保持 1080p，不静默降到 720p。
      final framePenalty = height == targetHeight && frameRate != null && frameRate > 30 ? 100000000 : 0;
      final adjustedScore = score * 1000000000 + framePenalty + (bandwidth ?? 0);
      final bestScore = selectedScore;
      if (bestScore == null || adjustedScore < bestScore) {
        selected = candidate;
        selectedScore = adjustedScore;
      }
    }
    return selected;
  }

  int? _mediaSequence(String text) {
    final match = RegExp(r'^#EXT-X-MEDIA-SEQUENCE:(\d+)', multiLine: true).firstMatch(text);
    return int.tryParse(match?.group(1) ?? '');
  }

  int _segmentCount(String text) => RegExp(r'^(?!#).+', multiLine: true).allMatches(text).length;

  Uri _resolvePlaylistUri(Uri base, String value) {
    final resolved = base.resolve(value);
    // 一些央视频 CDN 把鉴权票据放在 playlist URL 的 query 中，分片只给
    // 相对路径。RFC 解析会自然丢弃 base query，导致首个清单成功但随后
    // 所有分片都返回 403；仅在相对地址自身没有 query 时继承票据。
    final raw = Uri.tryParse(value);
    if (raw != null && !raw.hasScheme && raw.host.isEmpty && raw.query.isEmpty && base.query.isNotEmpty && resolved.query.isEmpty) {
      return resolved.replace(query: base.query);
    }
    return resolved;
  }

  void _recordManifest({required bool success, required int statusCode, required DateTime startedAt, String? reason, List<String> keyMethods = const []}) {
    manifestRequests++;
    if (success) {
      manifestSuccesses++;
      consecutiveManifestFailures = 0;
      lastManifestSuccessAt = DateTime.now();
    } else {
      manifestFailures++;
      consecutiveManifestFailures++;
    }
    lastManifestAt = DateTime.now();
    lastManifestStatusCode = statusCode;
    lastManifestDurationMs = DateTime.now().difference(startedAt).inMilliseconds;
    DiagnosticsStore.record('hls_manifest_result', {
      'success': success,
      'statusCode': statusCode,
      'elapsedMs': lastManifestDurationMs,
      'consecutiveFailures': consecutiveManifestFailures,
      if (reason != null) 'reason': reason,
      'keyMethods': keyMethods,
    });
  }

  Future<void> close() async {
    _closing = true;
    await _startFuture;
    final server = _server;
    _server = null;
    await server?.close(force: true);
    _client.close(force: true);
  }
}

class _HlsManifest {
  final int statusCode;
  final String text;
  final Uri uri;

  const _HlsManifest(this.statusCode, this.text, this.uri);
}

class _HlsVariant {
  final Uri uri;
  final int? width;
  final int? height;
  final double? frameRate;
  final int? bandwidth;

  const _HlsVariant(this.uri, this.width, this.height, this.frameRate, this.bandwidth);
}
