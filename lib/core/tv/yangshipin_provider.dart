import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:convert/convert.dart' as convert;
import 'package:crypto/crypto.dart';
import 'package:encrypt/encrypt.dart' as encrypt;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart' as http_io;

import '../log/logger.dart';
import '../debug/diagnostics.dart';
import 'models.dart';

/// 央视频电视直播适配器。
///
/// 请求链路为 player/auth -> OpenAPI token -> get_live_info。三步复用同一
/// guid，并携带 player token、SDK 签名、请求序号和 yspticket。
class YangshipinProvider implements TvProvider, TvProviderLifecycle {
  static const _authUri = 'https://player-api.yangshipin.cn/v1/player/auth';
  static const _openTokenUri = 'https://h5access.yangshipin.cn/web/open/token';
  static const _liveInfoUri = 'https://player-api.yangshipin.cn/v1/player/get_live_info';
  static const _bkLiveInfoUri = 'https://bkliveinfo.ysp.cctv.cn/';
  static const _programUri = 'https://capi.yangshipin.cn/api/yspepg/program';
  static const _referer = 'https://www.yangshipin.cn/tv/home';
  static const _appId = '519748109';
  static const _platform = '5910204';
  static const _authSalt = r'n@7QKk%YeSjfw%22';
  static const _liveSalt = r'0f$IVHi9Qno?G';
  static const _openVappId = '59306155';
  static const _openVsecret = 'b42702bf7309a179d102f3d51b1add2fda0bc7ada64cb801';
  static const _aesKey = '48e5918a74ae21c972b90cce8af6c8be';
  static const _aesIv = '9a7e7d23610266b1d9fbf98581384d92';
  static const _ticketKey = 'L@cTjfZHDDk3QVZp';
  static const _ticketIv = 'jbbmj3zgTN2ys@p2';
  static const _cookieBase =
      'versionName=99.99.99; versionCode=999999; vplatform=109; platformVersion=ATV-Native; deviceModel=0.1; newLogin=1';

  // bkliveinfo 使用移动端 cKey 协议。该链路返回标准 HLS；与旧 player/auth
  // 链路相比不依赖网页 SDK token，更适合 API19 设备直接请求。
  static const _bkPlatform = '4330403';
  static const _bkAppVersion = 'V8.22.1035.3031';
  static const _bkAppVersionCode = '300090';
  static const _bkSdtFrom = 'v3021';
  static const _bkPackage = 'com.cctv.yangshipin.app.iphone';
  // 直播首帧不能被某一个接口的超时拖住。央视频的 bkliveinfo 是首选，
  // 旧 player/auth 链路只在首选接口稍慢或返回空时延迟启动，避免电视每次
  // 进入频道都完整等待一轮 8~10 秒的串行回退。
  static const _streamRequestTimeout = Duration(seconds: 6);
  static const _legacyRequestTimeout = Duration(seconds: 6);
  // 回退请求从首选接口开始后约 0.8 秒并行启动，最多占用 5 秒；
  // 连同首选接口的 6 秒截止时间，首次进入的失败路径不会再额外拖到
  // 9 秒以上。正常情况下首选接口仍然先返回，不等待回退。
  static const _legacyFallbackTimeout = Duration(seconds: 5);
  static const _legacyFallbackDelay = Duration(milliseconds: 800);
  // Android 端直接请求 playbacktime=0 会命中实时 CDN 的 403 策略。
  // 直播使用一个很短的时移窗口，既能保持接近实时，也能拿到可播放的 HLS 清单。
  static const _liveTimeshiftHoldbackSeconds = 35;
  static final Uint8List _bkTeaKey = Uint8List.fromList(convert.hex.decode('59b2f7cf725ef43c34fdd7c123411ed3'));
  static final Uint8List _bkGuardTeaKey = Uint8List.fromList(convert.hex.decode('110DBEC10C23E7D2E56A1CAD6914EF1B'));
  static final Uint8List _bkXor = Uint8List.fromList([0x84, 0x2e, 0xed, 0x08, 0xf0, 0x66, 0xe6, 0xea, 0x48, 0xb4, 0xca, 0xa9, 0x91, 0xed, 0x6f, 0xf3]);
  static final Uint8List _bkGuardXor = Uint8List.fromList([0xb3, 0xc9, 0x53, 0xa0, 0x69, 0x13, 0xad, 0x4d]);

  final http.Client _client;
  final _logger = LoggerStore.create('央视频');
  late final String _guid = 'legacytv_${DateTime.now().millisecondsSinceEpoch ~/ 1000}_${_randomString()}';
  String? _sdkToken;
  DateTime? _sdkTokenExpiresAt;
  Duration _serverClockOffset = Duration.zero;
  int _sequence = 0;

  YangshipinProvider({http.Client? client}) : _client = client ?? _createClient();

  /// Android 4.4 的默认连接池容易长时间复用已经失效的 CDN/TLS 连接。
  /// Provider 自己使用一个小连接池，并给连接和空闲 socket 设置上限，
  /// 避免频道切换或短时令牌刷新被旧连接拖住。
  static http.Client _createClient() {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 5)
      ..idleTimeout = const Duration(seconds: 8)
      ..maxConnectionsPerHost = 6
      ..userAgent = 'LegacyTV-Live/7 (Android TV; Android 4.4)';
    return http_io.IOClient(client);
  }

  @override
  Future<void> close() async => _client.close();

  @override
  String get id => 'yangshipin';

  @override
  String get title => '央视频';

  @override
  Future<List<TvChannel>> listChannels() async => _channels;

  @override
  Future<TvStream?> resolveStream(TvChannel channel, {TvQuality quality = TvQuality.high}) => resolveStreamAt(channel, null, quality: quality);

  @override
  Future<TvStream?> resolveStreamAt(TvChannel channel, DateTime? playbackTime, {TvQuality quality = TvQuality.high}) async {
    final nowSeconds = _clockNow().millisecondsSinceEpoch ~/ 1000;
    final playbackSeconds = playbackTime == null
        ? math.max(0, nowSeconds - _liveTimeshiftHoldbackSeconds)
        : playbackTime.millisecondsSinceEpoch ~/ 1000;
    final bk = _resolveBkStream(
      channel,
      playbackSeconds,
      catchup: playbackTime != null,
      quality: quality,
      deadline: DateTime.now().add(_streamRequestTimeout),
    );
    // 回看只使用 bkliveinfo，避免旧接口把固定的回看时间误当成直播。
    if (playbackTime != null) return bk;
    return _resolveLiveWithDelayedFallback(channel, quality, bk);
  }

  /// 首选接口在正常网络下通常很快返回；只有它超过一个短窗口仍未返回时，
  /// 才启动旧接口。这样既保留兼容链路，也把“首次进入固定等待 8 秒”的
  /// 体验压缩到首个可用接口的响应时间。
  Future<TvStream?> _resolveLiveWithDelayedFallback(
    TvChannel channel,
    TvQuality quality,
    Future<TvStream?> primary,
  ) {
    final result = Completer<TvStream?>();
    Timer? fallbackTimer;
    Future<TvStream?>? fallback;
    var primaryDone = false;
    var fallbackDone = false;

    void finishIfEmpty() {
      if (primaryDone && (fallback == null || fallbackDone) && !result.isCompleted) {
        result.complete(null);
      }
    }

    void startFallback() {
      if (fallback != null || result.isCompleted) return;
      fallback = _resolveLegacyStream(channel, quality: quality).timeout(_legacyFallbackTimeout);
      fallback!.then(
        (stream) {
          fallbackDone = true;
          if (stream != null && !result.isCompleted) result.complete(stream);
          finishIfEmpty();
        },
        onError: (Object error, StackTrace stack) {
          fallbackDone = true;
          _logger.warning('${channel.name} 旧直播接口回退失败（${error.runtimeType}）');
          finishIfEmpty();
        },
      );
    }

    fallbackTimer = Timer(_legacyFallbackDelay, startFallback);
    primary.then(
      (stream) {
        primaryDone = true;
        fallbackTimer?.cancel();
        if (stream != null && !result.isCompleted) {
          result.complete(stream);
        } else {
          // 首选接口明确返回空时，不再等待延迟窗口。
          startFallback();
        }
        finishIfEmpty();
      },
      onError: (Object error, StackTrace stack) {
        primaryDone = true;
        fallbackTimer?.cancel();
        _logger.warning('${channel.name} 首选直播接口异常（${error.runtimeType}），启动旧接口回退');
        startFallback();
        finishIfEmpty();
      },
    );
    return result.future;
  }

  Future<TvStream?> _resolveBkStream(
    TvChannel channel,
    int playbackSeconds, {
    required bool catchup,
    required TvQuality quality,
    bool retryForbidden = true,
    bool retryClock = true,
    DateTime? deadline,
  }) async {
    final requestDeadline = deadline ?? DateTime.now().add(_streamRequestTimeout);
    final remaining = requestDeadline.difference(DateTime.now());
    if (remaining <= Duration.zero) {
      _recordHttp('bkliveinfo', null, DateTime.now(), 'timeout', details: {'quality': quality.key, 'defn': _defnFor(channel, quality), 'stage': 'deadline'});
      return null;
    }
    final requestStartedAt = DateTime.now();
    final defn = _defnFor(channel, quality);
    try {
      final key = _createBkCKey(channel.cnlid, _clockNow().millisecondsSinceEpoch ~/ 1000);
      final values = <String, String>{
        'atime': '120',
        'livepid': channel.livePidOrCnlid,
        'cnlid': channel.cnlid,
        'appVer': _bkAppVersion,
        'app_version': _bkAppVersionCode,
        'caplv': '1',
        'cmd': '2',
        'defn': defn,
        'device': 'iPhone',
        'encryptVer': '4.2',
        'getpreviewinfo': '0',
        'hevclv': '0',
        'lang': 'zh-Hans_CN',
        'livequeue': '0',
        'logintype': '1',
        'nettype': '1',
        'newnettype': '1',
        'newplatform': _bkPlatform,
        'platform': _bkPlatform,
        'sdtfrom': _bkSdtFrom,
        'spacode': '23',
        'spaudio': '1',
        'spdemuxer': '6',
        'spdrm': '2',
        'spdynamicrange': '1',
        'spflv': '1',
        'spflvaudio': '1',
        'sphdrfps': '60',
        'sphttps': '1',
        'spvcode': base64.encode(utf8.encode(quality == TvQuality.high ? 'H(30:1080,60:1080|30:1080,60:1080)' : 'H(30:720,60:720|30:720,60:720)')),
        'spvideo': '4',
        'stream': '1',
        'system': '1',
        'sysver': 'ios18.2.1',
        'uhd_flag': '0',
        'cKey': key.cKey,
        'guid': key.guid,
        'fntick': '${key.timestamp}',
        'flowid': key.flowId,
        'playbacktime': '$playbackSeconds',
      };
      final uri = Uri.parse(_bkLiveInfoUri).replace(queryParameters: values);
      final response = await _client.get(uri, headers: const {
        'User-Agent': 'qqlive',
        'Accept': 'application/json',
        'Accept-Encoding': 'identity',
        'Cache-Control': 'no-cache',
        // 复用同一条 TLS 连接可明显减少 Android 4.4 首次进入时的握手等待。
        // HttpClient 自身仍有 idleTimeout，失效连接会自动回收。
        'Connection': 'keep-alive',
        'Referer': 'https://live.cctv.cn/',
      }).timeout(remaining < _streamRequestTimeout ? remaining : _streamRequestTimeout);
      final clockChanged = _syncServerClock(response, 'bkliveinfo');
      if (clockChanged && retryClock) {
        // 时间校正会改变直播请求的时移点。回看时间是用户选择的固定节目
        // 时间，保持不变；直播则按校正后的服务器时间重新计算 holdback，
        // 否则第二次请求仍带着旧时间，CDN 可能继续返回 403。
        final correctedPlaybackSeconds = catchup
            ? playbackSeconds
            : math.max(0, _clockNow().millisecondsSinceEpoch ~/ 1000 - _liveTimeshiftHoldbackSeconds);
        DiagnosticsStore.record('stream_retry', {
          'endpoint': 'bkliveinfo',
          'reason': 'clock_offset_corrected',
          'attempt': 2,
        });
        return _resolveBkStream(channel, correctedPlaybackSeconds, catchup: catchup, quality: quality, retryForbidden: false, retryClock: false, deadline: requestDeadline);
      }
      if (response.statusCode != 200) {
        final forbidden = response.statusCode == 401 || response.statusCode == 403;
        _recordHttp('bkliveinfo', response.statusCode, requestStartedAt, forbidden ? 'forbidden' : 'http_error', details: {
          'quality': quality.key,
          'defn': defn,
          'retryable': forbidden && retryForbidden,
        });
        _logger.warning('${channel.name} bkliveinfo HTTP ${response.statusCode}');
        if (forbidden && retryForbidden) {
          DiagnosticsStore.record('stream_retry', {
            'endpoint': 'bkliveinfo',
            'reason': 'http_${response.statusCode}',
            'attempt': 2,
          });
          return _resolveBkStream(channel, playbackSeconds, catchup: catchup, quality: quality, retryForbidden: false, deadline: requestDeadline);
        }
        return null;
      }
      final payload = jsonDecode(utf8.decode(response.bodyBytes));
      final payloadMap = payload is Map ? payload : null;
      final iretcode = '${payloadMap?['iretcode'] ?? ''}';
      final encryption = int.tryParse('${payloadMap?['encrypt'] ?? 0}') ?? 0;
      if (payloadMap == null || iretcode != '0') {
        final rejectedPrimary = '${payloadMap?['playurl'] ?? ''}'.trim();
        final rejectedBackups = payloadMap?['backurl_list'] ?? payloadMap?['backurlList'] ?? payloadMap?['backurl'];
        final rejectedBackupCount = rejectedBackups is List
            ? rejectedBackups.length
            : rejectedBackups is String
                ? rejectedBackups.split(RegExp(r'[;,]')).where((item) => item.trim().isNotEmpty).length
                : rejectedBackups is Map
                    ? 1
                    : 0;
        DiagnosticsStore.record('stream_response', {
          'endpoint': 'bkliveinfo',
          'phase': 'stream',
          'statusCode': response.statusCode,
          'elapsedMs': DateTime.now().difference(requestStartedAt).inMilliseconds,
          'quality': quality.key,
          'defn': defn,
          'iretcode': iretcode,
          'encrypt': encryption,
          'parseResult': 'rejected',
          'hasPrimaryUrl': rejectedPrimary.isNotEmpty,
          'rawCandidateCount': (rejectedPrimary.isNotEmpty ? 1 : 0) + rejectedBackupCount,
          'backupCount': rejectedBackupCount,
          'candidateCount': 0,
        });
        _recordHttp('bkliveinfo', response.statusCode, requestStartedAt, 'rejected', details: {
          'quality': quality.key,
          'defn': defn,
          'iretcode': iretcode,
          'encrypt': encryption,
          'hasPrimaryUrl': rejectedPrimary.isNotEmpty,
          'rawCandidateCount': (rejectedPrimary.isNotEmpty ? 1 : 0) + rejectedBackupCount,
          'backupCount': rejectedBackupCount,
        });
        _logger.warning('${channel.name} bkliveinfo 拒绝解析（iretcode=${payloadMap == null ? 'invalid' : iretcode}，encrypt=$encryption）');
        return null;
      }
      if (encryption != 0) {
        _recordHttp('bkliveinfo', response.statusCode, requestStartedAt, 'unsupported_encryption', candidateCount: 0, details: {
          'quality': quality.key,
          'defn': defn,
          'encrypt': encryption,
        });
        return null;
      }
      final urls = <String>[];
      final primary = '${payloadMap['playurl'] ?? ''}'.trim();
      if (primary.isNotEmpty) urls.add(primary);
      final backups = payloadMap['backurl_list'] ?? payloadMap['backurlList'] ?? payloadMap['backurl'];
      if (backups is List) {
        for (final item in backups) {
          final url = item is String ? item : item is Map ? '${item['url'] ?? item['playurl'] ?? ''}' : '';
          if (url.trim().isNotEmpty) urls.add(url.trim());
        }
      } else if (backups is String) {
        urls.addAll(backups.split(RegExp(r'[;,]')).map((item) => item.trim()).where((item) => item.isNotEmpty));
      } else if (backups is Map) {
        final url = '${backups['url'] ?? backups['playurl'] ?? ''}'.trim();
        if (url.isNotEmpty) urls.add(url);
      }
      final unique = urls.where(_isAllowedPlaybackUrl).toSet().toList();
      unique.sort((a, b) => _bkUrlScore(a).compareTo(_bkUrlScore(b)));
      DiagnosticsStore.record('stream_response', {
        'endpoint': 'bkliveinfo',
        'phase': 'stream',
        'statusCode': response.statusCode,
        'elapsedMs': DateTime.now().difference(requestStartedAt).inMilliseconds,
        'quality': quality.key,
        'defn': defn,
        'iretcode': iretcode,
        'encrypt': encryption,
        'hasPrimaryUrl': primary.isNotEmpty,
        'primaryAllowed': primary.isNotEmpty && _isAllowedPlaybackUrl(primary),
        'rawCandidateCount': urls.length,
        'backupCount': backups is List ? backups.length : backups is String ? backups.split(RegExp(r'[;,]')).where((item) => item.trim().isNotEmpty).length : backups is Map ? 1 : 0,
        'candidateCount': unique.length,
      });
      if (unique.isEmpty) {
        _recordHttp('bkliveinfo', response.statusCode, requestStartedAt, 'empty', candidateCount: 0, details: {
          'quality': quality.key,
          'defn': defn,
          'iretcode': iretcode,
          'encrypt': encryption,
          'rawCandidateCount': urls.length,
        });
        _logger.warning('${channel.name} bkliveinfo 没有可用播放地址（encrypt=$encryption）');
        return null;
      }
      _recordHttp('bkliveinfo', response.statusCode, requestStartedAt, 'ok', candidateCount: unique.length, details: {
        'quality': quality.key,
        'defn': defn,
        'iretcode': iretcode,
        'encrypt': encryption,
        'rawCandidateCount': urls.length,
      });
      _logger.info('${channel.name} bkliveinfo 已获取 ${unique.length} 个地址${catchup ? '（回看）' : '（时移直播）'}');
      return TvStream(
        url: unique.first,
        candidates: unique,
        headers: const {'User-Agent': 'qqlive', 'Referer': 'https://live.cctv.cn/'},
        expiresAt: _clockNow().add(Duration(seconds: catchup ? 45 : 12)),
        playbackTime: catchup ? DateTime.fromMillisecondsSinceEpoch(playbackSeconds * 1000) : null,
        catchup: catchup,
        source: 'bkliveinfo',
        quality: quality,
      );
    } catch (error, stack) {
      _recordHttp('bkliveinfo', null, requestStartedAt, 'exception', details: {'quality': quality.key, 'defn': defn});
      _logger.error('${channel.name} bkliveinfo 请求异常', error, stack);
      return null;
    }
  }

  Future<TvStream?> _resolveLegacyStream(TvChannel channel, {required TvQuality quality, bool retryForbidden = true}) async {
    for (var attempt = 1; attempt <= 1; attempt++) {
      final guid = _guid;
      final requestStartedAt = DateTime.now();
      final defn = _defnFor(channel, quality);
      DateTime? streamRequestStartedAt;
      try {
        final auth = await _authenticate(channel, guid);
        if (auth == null) {
          _logger.warning('${channel.name} auth 未返回 token（第 $attempt 次）');
          continue;
        }
        final sdkToken = await _openToken(guid);
        if (sdkToken == null || sdkToken.isEmpty) {
          _logger.warning('${channel.name} OpenAPI token 未返回（第 $attempt 次）');
          continue;
        }
        final sequence = _nextSequence();
        final requestId = _requestId();
        final request = _buildRequest(channel, guid, quality);
        final sdkInput = _md5(_canonicalParameters(request));
        final sdkSign = _openApiSignature(guid, sdkToken, sdkInput, sequence, requestId);
        final headers = _headers(guid, auth.token, json: true)
          ..addAll({
            'Yspsdkinput': sdkInput,
            'Yspsdksign': sdkSign,
            'Seqid': '$sequence',
            'Request-id': requestId,
            'Yspticket': _playerTicket(channel.livePidOrCnlid, auth.timestamp, guid),
          });
        request['rand_str'] = _randomString();
        request['signature'] = _md5('${_canonicalParameters(request)}$_liveSalt');
        streamRequestStartedAt = DateTime.now();
        final response = await _client
            .post(Uri.parse(_liveInfoUri), headers: headers, body: jsonEncode(request))
            .timeout(_legacyRequestTimeout);
        if (response.statusCode != 200) {
          final forbidden = response.statusCode == 401 || response.statusCode == 403;
          _recordHttp('get_live_info', response.statusCode, streamRequestStartedAt, forbidden ? 'forbidden' : 'http_error', details: {
            'quality': quality.key,
            'defn': defn,
            'stage': 'stream',
            'retryable': forbidden,
          });
          _logger.warning('${channel.name} get_live_info HTTP ${response.statusCode}（第 $attempt 次）');
          if (forbidden && retryForbidden) {
            _sdkToken = null;
            _sdkTokenExpiresAt = null;
            DiagnosticsStore.record('stream_retry', {
              'endpoint': 'get_live_info',
              'reason': 'http_${response.statusCode}',
              'attempt': 2,
              'tokenCacheCleared': true,
            });
            return _resolveLegacyStream(channel, quality: quality, retryForbidden: false);
          }
          continue;
        }
        final json = jsonDecode(utf8.decode(response.bodyBytes));
        final data = json is Map ? json['data'] : null;
        final code = data is Map ? '${data['iretcode'] ?? data['code'] ?? ''}' : '';
        final encryption = data is Map ? int.tryParse('${data['encrypt'] ?? 0}') ?? 0 : 0;
        final url = data is Map ? '${data['playurl'] ?? ''}'.trim() : '';
        final allowed = url.isNotEmpty && _isAllowedPlaybackUrl(url);
        final playable = allowed && code == '0' && encryption == 0;
        DiagnosticsStore.record('stream_response', {
          'endpoint': 'get_live_info',
          'phase': 'stream',
          'statusCode': response.statusCode,
          'elapsedMs': DateTime.now().difference(streamRequestStartedAt).inMilliseconds,
          'quality': quality.key,
          'defn': defn,
          'iretcode': code,
          'encrypt': encryption,
          'hasPrimaryUrl': url.isNotEmpty,
          'primaryAllowed': allowed,
          'rawCandidateCount': url.isNotEmpty ? 1 : 0,
          'candidateCount': playable ? 1 : 0,
        });
        if (playable) {
          _recordHttp('get_live_info', response.statusCode, streamRequestStartedAt, 'ok', candidateCount: 1, details: {'quality': quality.key, 'defn': defn, 'stage': 'stream', 'iretcode': code, 'encrypt': encryption});
          _logger.info('${channel.name} 已获取直播地址（encrypt=$encryption）');
          return TvStream(url: url, headers: const {'Referer': _referer}, source: 'get_live_info', quality: quality);
        }
        if (allowed && code == '0' && encryption != 0) {
          _recordHttp('get_live_info', response.statusCode, streamRequestStartedAt, 'unsupported_encryption', candidateCount: 0, details: {'quality': quality.key, 'defn': defn, 'encrypt': encryption});
          return null;
        }
        _recordHttp('get_live_info', response.statusCode, streamRequestStartedAt, 'rejected', candidateCount: 0, details: {'quality': quality.key, 'defn': defn, 'stage': 'stream', 'iretcode': code, 'encrypt': encryption, 'hasPrimaryUrl': url.isNotEmpty, 'primaryAllowed': allowed});
        _logger.warning('${channel.name} 返回无可用 playurl（iretcode=$code）');
      } catch (error, stack) {
        final startedAt = streamRequestStartedAt ?? requestStartedAt;
        _recordHttp(
          streamRequestStartedAt == null ? 'legacy_resolve' : 'get_live_info',
          null,
          startedAt,
          'exception',
          details: {
            'quality': quality.key,
            'defn': defn,
            'stage': streamRequestStartedAt == null ? 'fallback' : 'stream',
          },
        );
        _logger.error('${channel.name} 请求异常（第 $attempt 次）', error, stack);
      }
    }
    return null;
  }

  static int _u32(int value) => value & 0xffffffff;

  static Uint8List _be32(int value) {
    final v = _u32(value);
    return Uint8List.fromList([v >> 24, (v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff]);
  }

  static int _readU32(Uint8List bytes, int offset) =>
      (bytes[offset] << 24) | (bytes[offset + 1] << 16) | (bytes[offset + 2] << 8) | bytes[offset + 3];

  static Uint8List _teaBlock(Uint8List block, Uint8List key) {
    var y = _readU32(block, 0);
    var z = _readU32(block, 4);
    var sum = 0;
    final k = <int>[_readU32(key, 0), _readU32(key, 4), _readU32(key, 8), _readU32(key, 12)];
    for (var round = 0; round < 16; round++) {
      sum = _u32(sum + 0x9e3779b9);
      y = _u32(y + _u32(_u32(_u32(z << 4) + k[0]) ^ _u32(z + sum) ^ _u32((z >> 5) + k[1])));
      z = _u32(z + _u32(_u32(_u32(y << 4) + k[2]) ^ _u32(y + sum) ^ _u32((y >> 5) + k[3])));
    }
    return Uint8List.fromList([..._be32(y), ..._be32(z)]);
  }

  static Uint8List _teaPacket(Uint8List data, Uint8List key) {
    final random = math.Random.secure();
    final pad = (8 - ((data.length + 10) % 8)) % 8;
    final plain = <int>[(random.nextInt(256) & 0xf8) | pad];
    plain.addAll(List<int>.generate(pad, (_) => random.nextInt(256)));
    plain.addAll(List<int>.generate(2, (_) => random.nextInt(256)));
    plain.addAll(data);
    plain.addAll(List<int>.filled(7, 0));
    var previousPlain = Uint8List(8);
    var previousCipher = Uint8List(8);
    final output = <int>[];
    for (var offset = 0; offset < plain.length; offset += 8) {
      final mixed = Uint8List.fromList(List<int>.generate(8, (i) => plain[offset + i] ^ previousCipher[i]));
      final encrypted = _teaBlock(mixed, key);
      final cipher = Uint8List.fromList(List<int>.generate(8, (i) => encrypted[i] ^ previousPlain[i]));
      output.addAll(cipher);
      previousPlain = mixed;
      previousCipher = cipher;
    }
    return Uint8List.fromList(output);
  }

  static int _checksum(Uint8List bytes) {
    var value = 0;
    for (final byte in bytes) value = (0x83 * value + byte) & 0x7fffffff;
    return value;
  }

  static Uint8List _lp(Object value) {
    final bytes = value is Uint8List ? value : Uint8List.fromList(utf8.encode('$value'));
    return Uint8List.fromList([(bytes.length >> 8) & 0xff, bytes.length & 0xff, ...bytes]);
  }

  static String _tail(Object value) {
    final text = '$value';
    return text.length >= 5 ? text.substring(text.length - 5) : '';
  }

  static Uint8List _randomBytes(int count) {
    final random = math.Random.secure();
    return Uint8List.fromList(List<int>.generate(count, (_) => random.nextInt(256)));
  }

  static String _uuidV4Upper() {
    final bytes = _randomBytes(16);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    return convert.hex.encode(bytes).toUpperCase();
  }

  _BkKey _createBkCKey(String channelId, int timestamp) {
    final guidBytes = _randomBytes(16);
    final guid = convert.hex.encode(guidBytes);
    final guardBody = Uint8List.fromList([
      ..._be32(timestamp),
      ..._lp(_tail(guid)),
      ..._lp(_tail('null')),
      ..._lp(_tail('null')),
      ..._lp('-1'),
    ]);
    final guardPlain = _lp(guardBody);
    final guardEncrypted = Uint8List.fromList([
      ..._teaPacket(guardPlain, _bkGuardTeaKey),
      ..._be32(_checksum(guardPlain)),
    ]);
    for (var i = 0; i < guardEncrypted.length; i++) guardEncrypted[i] ^= _bkGuardXor[i & 7];
    final guard = convert.hex.encode(guardEncrypted).toUpperCase();
    final uid = convert.hex.encode(_randomBytes(4)).toUpperCase();
    final body = Uint8List.fromList([
      ...convert.hex.decode('0000004200000004000004d2'),
      ..._be32(int.parse(_bkPlatform)),
      ..._be32(0),
      ..._be32(timestamp),
      ..._lp('dcgh'),
      ..._lp('_zj1A5Gh6QYcxWjIUGos2w=='),
      ..._lp(_bkAppVersion),
      ..._lp(channelId),
      ..._lp(guid),
      ..._be32(1),
      ..._be32(1),
      ..._lp(uid),
      ..._lp('nil'),
      ..._lp('57eab0c4-2c58-44c6-8ae9-dd2757525dc5'),
      ..._lp('nil'),
      ..._lp('v0.1.000'),
      ..._lp(_bkPackage),
      ..._lp(_bkPlatform),
      ..._lp('ex_json_bus'),
      ..._lp('ex_json_vs'),
      ..._lp(guard),
    ]);
    final packet = Uint8List.fromList([..._lp(body), ...const <int>[]]);
    packet.setRange(18, 22, _be32(_checksum(packet)));
    final encrypted = Uint8List.fromList([..._teaPacket(packet, _bkTeaKey), ..._be32(_checksum(packet))]);
    for (var i = 0; i < encrypted.length; i++) encrypted[i] ^= _bkXor[i & 15];
    final encoded = base64.encode(encrypted).replaceAll('+', '_').replaceAll('/', '-').replaceAll('=', '');
    final flow = '${_uuidV4Upper()}_$_bkPlatform';
    return _BkKey('--01$encoded', guid, timestamp, flow);
  }

  static bool _isAllowedPlaybackUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) return false;
    final host = uri.host.toLowerCase();
    return host == 'cctv.cn' || host.endsWith('.cctv.cn') || host == 'cctv.com' || host.endsWith('.cctv.com');
  }

  static int _bkUrlScore(String url) {
    final host = Uri.parse(url).host.toLowerCase();
    if (host.startsWith('bktlivecloud-')) return 0;
    if (host.startsWith('bkhlslive')) return 1;
    if (host.startsWith('tlivecloud-')) return 2;
    if (host.startsWith('hlslive')) return 3;
    return 4;
  }

  static String _defnFor(TvChannel channel, TvQuality quality) {
    // shd 频道没有 hd 档位，标准质量也必须保留 shd 才能通过官方校验。
    if (channel.preferredDefn == 'shd') return 'shd';
    return quality == TvQuality.high ? channel.preferredDefn : 'hd';
  }

  Future<_AuthResult?> _authenticate(TvChannel channel, String guid) async {
    final requestStartedAt = DateTime.now();
    final values = <String, dynamic>{
      'pid': channel.livePidOrCnlid,
      'guid': guid,
      'appid': 'ysp_pc',
      'rand_str': _randomString(),
    };
    values['signature'] = _md5('${_canonicalParameters(values)}$_authSalt');
    final response = await _client
        .post(Uri.parse(_authUri), headers: _headers(guid, null), body: _form(values))
        .timeout(_legacyRequestTimeout);
    if (response.statusCode != 200) {
      _recordHttp('auth', response.statusCode, requestStartedAt, 'http_error');
      _logger.warning('${channel.name} auth HTTP ${response.statusCode}');
      return null;
    }
    final json = jsonDecode(utf8.decode(response.bodyBytes));
    final data = json is Map ? json['data'] : null;
    final token = data is Map ? '${data['token'] ?? ''}'.trim() : '';
    final timestamp = data is Map ? '${data['ts'] ?? ''}'.trim() : '';
    if (token.isEmpty || timestamp.isEmpty) {
      _recordHttp('auth', response.statusCode, requestStartedAt, 'rejected');
      return null;
    }
    _recordHttp('auth', response.statusCode, requestStartedAt, 'ok');
    return _AuthResult(token, timestamp);
  }

  Future<String?> _openToken(String guid) async {
    final requestStartedAt = DateTime.now();
    final cached = _sdkToken;
    if (cached != null && _sdkTokenExpiresAt != null && _clockNow().isBefore(_sdkTokenExpiresAt!)) {
      _recordHttp('open_token', 200, requestStartedAt, 'cached', details: {'cacheHit': true});
      return cached;
    }
    final ts = _clockNow().millisecondsSinceEpoch;
    final query = <String, String>{
      'yspappid': _appId,
      'guid': guid,
      'vappid': _openVappId,
      'vsecret': _openVsecret,
      'raw': '1',
      'version': 'v1',
      'ts': '$ts',
      'rnd': _md5('token_rnd;$_appId;v1;$guid;$ts;'),
    };
    final response = await _client
        .get(Uri.parse(_openTokenUri).replace(queryParameters: query), headers: _headers(guid, null))
        .timeout(_legacyRequestTimeout);
    if (response.statusCode != 200) {
      _recordHttp('open_token', response.statusCode, requestStartedAt, 'http_error');
      _logger.warning('OpenAPI token HTTP ${response.statusCode}');
      return null;
    }
    final json = jsonDecode(utf8.decode(response.bodyBytes));
    final data = json is Map ? json['data'] : null;
    final token = data is Map ? '${data['token'] ?? ''}'.trim() : '';
    final expire = data is Map ? int.tryParse('${data['expire'] ?? 0}') ?? 0 : 0;
    if (token.isEmpty) {
      _recordHttp('open_token', response.statusCode, requestStartedAt, 'rejected');
      return null;
    }
    _recordHttp('open_token', response.statusCode, requestStartedAt, 'ok');
    _sdkToken = token;
    _sdkTokenExpiresAt = _clockNow().add(Duration(milliseconds: math.max(expire, 60000) - 5000));
    return token;
  }

  Map<String, String> _headers(String guid, String? token, {bool json = false}) => {
        'Content-Type': json ? 'application/json;charset=UTF-8' : 'application/x-www-form-urlencoded;charset=UTF-8',
        'Accept': 'application/json',
        'Accept-Encoding': 'identity',
        'Cache-Control': 'no-cache',
        // auth -> open_token -> get_live_info 会连续请求；关闭连接会让
        // Android 4.4 每次重新做 TLS 握手，首次进入常见 6~8 秒等待。
        'Connection': 'keep-alive',
        'Referer': _referer,
        'Cookie': 'guid=$guid; $_cookieBase',
        'Yspappid': _appId,
        'User-Agent': 'ATV-Native/0.1 (Android TV; Rust)',
        if (token != null) 'Yspplayertoken': token,
      };

  Map<String, dynamic> _buildRequest(TvChannel channel, String guid, TvQuality quality) {
    final timestamp = (_clockNow().millisecondsSinceEpoch + 500) ~/ 1000;
    return {
      'adjust': 1,
      'appVer': 'V1.0.0',
      'app_version': 'V1.0.0',
      'cKey': _makeCKey(channel.cnlid, timestamp, guid),
      'channel': 'ysp_tx',
      'cmd': '2',
      'cnlid': channel.cnlid,
      'defn': _defnFor(channel, quality),
      'devid': 'devid',
      'dtype': '1',
      'encryptVer': '8.1',
      'guid': guid,
      'livepid': channel.livePidOrCnlid,
      'otype': 'ojson',
      'platform': _platform,
      'sphttps': '1',
      'stream': '2',
    };
  }

  String _openApiSignature(String guid, String token, String input, int sequence, String requestId) {
    final suffix = '$input-$guid-$sequence-$requestId';
    return '${_md5('$guid;www.yangshipin.cn;$token;https:;$_appId;$suffix;')}-$suffix';
  }

  String _playerTicket(String pid, String serverTimestamp, String guid) {
    const alphabet = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
    var state = ((_clockNow().millisecondsSinceEpoch ~/ 1000) - 1) & 0xffffffff;
    var nonce = '';
    for (var i = 0; i < 10; i++) {
      state = (state * 6364136223846793005 + 1) & 0xffffffffffffffff;
      nonce += alphabet[(state >> 33) % alphabet.length];
    }
    final input = '$pid&$serverTimestamp&$guid&$_appId&$nonce';
    final cipher = encrypt.Encrypter(encrypt.AES(encrypt.Key.fromUtf8(_ticketKey), mode: encrypt.AESMode.ctr, padding: null));
    return convert.hex.encode(cipher.encrypt(input, iv: encrypt.IV.fromUtf8(_ticketIv)).bytes);
  }

  String _canonicalParameters(Map<String, dynamic> values) {
    final keys = values.keys.toList()..sort();
    return keys.map((key) => '$key=${values[key]}').join('&');
  }

  String _form(Map<String, dynamic> values) => values.entries.map((entry) => '${entry.key}=${entry.value}').join('&');

  String _md5(String value) => md5.convert(utf8.encode(value)).toString();

  int _nextSequence() => ++_sequence;

  String _requestId() => '999999${_randomString()}${_clockNow().millisecondsSinceEpoch}';

  DateTime _clockNow() => DateTime.now().add(_serverClockOffset);

  /// Android 4.4 电视常见系统时间漂移。央视频接口仍可能返回 HTTP 200，
  /// 但随后生成的 CDN 播放令牌会全部 403。用响应 Date 校正一次并重新签名，
  /// 只记录偏移量，不记录令牌或完整播放地址。
  bool _syncServerClock(http.Response response, String endpoint) {
    final raw = response.headers['date'];
    if (raw == null || raw.isEmpty) return false;
    try {
      final server = HttpDate.parse(raw).toUtc();
      final local = DateTime.now().toUtc();
      final next = server.difference(local);
      if (next.inHours.abs() > 24) return false;
      final changed = (next - _serverClockOffset).inSeconds.abs() >= 2;
      if (changed) {
        _serverClockOffset = next;
        DiagnosticsStore.record('clock_sync', {
          'endpoint': endpoint,
          'offsetMs': _serverClockOffset.inMilliseconds,
        });
      }
      return changed;
    } catch (_) {
      return false;
    }
  }

  String _randomString() {
    const chars = 'ABCDEFGHIJKlMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
    final random = math.Random();
    return List.generate(10, (_) => chars[random.nextInt(chars.length)]).join();
  }

  String _makeCKey(String cnlid, int timestamp, String guid) {
    final page = _truncate('https://www.yangshipin.cn/tv/home');
    final userAgent = _truncate('atv-native/0.1 (android tv; rust)');
    final referrer = _truncate('https://www.yangshipin.cn/');
    final value = '|$cnlid|$timestamp|mg3c3b04ba|V1.0.0|$guid|$_platform|$page|$userAgent|$referrer|ATV-Native|ATV-Native|Android TV|';
    var hash = 0;
    for (final unit in value.codeUnits) hash = (hash * 31 + unit) & 0xffffffff;
    if (hash >= 0x80000000) hash -= 0x100000000;
    final input = '|$hash$value';
    final key = encrypt.Key(Uint8List.fromList(convert.hex.decode(_aesKey)));
    final iv = encrypt.IV(Uint8List.fromList(convert.hex.decode(_aesIv)));
    final cipher = encrypt.Encrypter(encrypt.AES(key, mode: encrypt.AESMode.cbc));
    return '--01${convert.hex.encode(cipher.encrypt(input, iv: iv).bytes).toUpperCase()}';
  }

  String _truncate(String value) => String.fromCharCodes(value.runes.take(24));

  @override
  Future<List<TvProgram>> listPrograms(TvChannel channel, DateTime date) async {
    final pid = channel.livePidOrCnlid;
    final localDate = date.toLocal();
    final day = '${localDate.year.toString().padLeft(4, '0')}'
        '${localDate.month.toString().padLeft(2, '0')}'
        '${localDate.day.toString().padLeft(2, '0')}';
    final uri = Uri.parse('$_programUri/$pid/$day');
    final requestStartedAt = DateTime.now();
    try {
      final response = await _client
          .get(uri, headers: _headers(_guid, null))
          .timeout(const Duration(seconds: 12));
      if (response.statusCode != 200) {
        _recordHttp('program', response.statusCode, requestStartedAt, 'http_error');
        _logger.warning('${channel.name} 节目单 HTTP ${response.statusCode}');
        return const [];
      }
      final programs = _parsePrograms(response.bodyBytes, channel.group);
      _recordHttp('program', response.statusCode, requestStartedAt, programs.isEmpty ? 'empty' : 'ok', candidateCount: programs.length);
      _logger.info('${channel.name} 节目单已加载 ${programs.length} 项');
      return programs;
    } catch (error, stack) {
      _recordHttp('program', null, requestStartedAt, 'exception');
      _logger.error('${channel.name} 节目单请求异常', error, stack);
      return const [];
    }
  }

  void _recordHttp(String endpoint, int? statusCode, DateTime startedAt, String parseResult, {int? candidateCount, Map<String, dynamic>? details}) {
    DiagnosticsStore.record('http_request', {
      'endpoint': endpoint,
      'stage': endpoint,
      'statusCode': statusCode,
      'elapsedMs': DateTime.now().difference(startedAt).inMilliseconds,
      'parseResult': parseResult,
      if (candidateCount != null) 'candidateCount': candidateCount,
      if (details != null) ...details,
    });
  }

  List<TvProgram> _parsePrograms(List<int> bytes, String group) {
    final reader = _ProtoReader(Uint8List.fromList(bytes));
    final programs = <TvProgram>[];
    while (!reader.isDone) {
      final tag = reader.readTag();
      if (tag == null) break;
      switch (tag.fieldNumber) {
        case 2 when tag.wireType == 2:
          final program = _parseProgram(reader.readBytes(), group);
          if (program != null) programs.add(program);
          break;
        default:
          reader.skip(tag.wireType);
      }
    }
    programs.sort((a, b) => (a.start ?? DateTime.fromMillisecondsSinceEpoch(0))
        .compareTo(b.start ?? DateTime.fromMillisecondsSinceEpoch(0)));
    return programs;
  }

  TvProgram? _parseProgram(Uint8List bytes, String group) {
    final reader = _ProtoReader(bytes);
    String? title;
    int? startSeconds;
    int? endSeconds;
    while (!reader.isDone) {
      final tag = reader.readTag();
      if (tag == null) break;
      switch (tag.fieldNumber) {
        case 2 when tag.wireType == 2:
          title = reader.readString();
          break;
        case 3 when tag.wireType == 0:
          startSeconds = reader.readVarint();
          break;
        case 4 when tag.wireType == 0:
          endSeconds = reader.readVarint();
          break;
        default:
          reader.skip(tag.wireType);
      }
    }
    if (title == null || title.trim().isEmpty || startSeconds == null || endSeconds == null) return null;
    final start = DateTime.fromMillisecondsSinceEpoch(startSeconds * 1000, isUtc: true).toLocal();
    final end = DateTime.fromMillisecondsSinceEpoch(endSeconds * 1000, isUtc: true).toLocal();
    return TvProgram(title: title.trim(), start: start, end: end, group: group);
  }

  // 频道编号、livePid 和 preferredDefn 来自央视频公开频道表。
  // 未登录的 VIP 频道不放入匿名列表，否则接口会返回 iretcode=25。
  static const _channels = <TvChannel>[
    TvChannel(id: 'cctv1', name: 'CCTV1 综合', cnlid: '2024078201', livePid: '600001859', channelNumber: 1),
    TvChannel(id: 'cctv2', name: 'CCTV2 财经', cnlid: '2024075401', livePid: '600001800', channelNumber: 2),
    TvChannel(id: 'cctv3', name: 'CCTV3 综艺', cnlid: '2024068501', livePid: '600001801', channelNumber: 3),
    TvChannel(id: 'cctv4', name: 'CCTV4 中文国际', cnlid: '2029797101', livePid: '600001814', channelNumber: 4),
    TvChannel(id: 'cctv5', name: 'CCTV5 体育', cnlid: '2024078401', livePid: '600001818', channelNumber: 5),
    TvChannel(id: 'cctv5p', name: 'CCTV5+ 体育赛事', cnlid: '2024078001', livePid: '600001817', channelNumber: 6),
    TvChannel(id: 'cctv6', name: 'CCTV6 电影', cnlid: '2013693901', livePid: '600108442', channelNumber: 7),
    TvChannel(id: 'cctv7', name: 'CCTV7 国防军事', cnlid: '2024072001', livePid: '600004092', channelNumber: 8),
    TvChannel(id: 'cctv8', name: 'CCTV8 电视剧', cnlid: '2029793001', livePid: '600001803', channelNumber: 9),
    TvChannel(id: 'cctv9', name: 'CCTV9 纪录', cnlid: '2024078601', livePid: '600004078', channelNumber: 10),
    TvChannel(id: 'cctv10', name: 'CCTV10 科教', cnlid: '2024078701', livePid: '600001805', channelNumber: 11),
    TvChannel(id: 'cctv11', name: 'CCTV11 戏曲', cnlid: '2027248701', livePid: '600001806', channelNumber: 12),
    TvChannel(id: 'cctv12', name: 'CCTV12 社会与法', cnlid: '2027248801', livePid: '600001807', channelNumber: 13),
    TvChannel(id: 'cctv13', name: 'CCTV13 新闻', cnlid: '2029797201', livePid: '600001811', channelNumber: 14),
    TvChannel(id: 'cctv14', name: 'CCTV14 少儿', cnlid: '2027248901', livePid: '600001809', channelNumber: 15),
    TvChannel(id: 'cctv15', name: 'CCTV15 音乐', cnlid: '2027249001', livePid: '600001815', channelNumber: 16),
    TvChannel(id: 'cctv16', name: 'CCTV16 奥林匹克', cnlid: '2027249101', livePid: '600098637', channelNumber: 17),
    TvChannel(id: 'cctv16-4k', name: 'CCTV16 4K', cnlid: '2027249301', livePid: '600099502', channelNumber: 18),
    TvChannel(id: 'cctv17', name: 'CCTV17 农业农村', cnlid: '2027249401', livePid: '600001810', channelNumber: 19),
    TvChannel(id: 'cctv4k', name: 'CCTV4K 超高清', cnlid: '2029810301', livePid: '600002264', channelNumber: 20),
    TvChannel(id: 'cctv8k', name: 'CCTV8K 超高清', cnlid: '2026774101', livePid: '600156816', channelNumber: 21),
    TvChannel(id: 'cgtn', name: 'CGTN', group: '国际', cnlid: '2024181701', livePid: '600014550', channelNumber: 22),
    TvChannel(id: 'cgtn-french', name: 'CGTN 法语', group: '国际', cnlid: '2024181801', livePid: '600084704', channelNumber: 23),
    TvChannel(id: 'cgtn-russian', name: 'CGTN 俄语', group: '国际', cnlid: '2024181901', livePid: '600084758', channelNumber: 24),
    TvChannel(id: 'cgtn-arabic', name: 'CGTN 阿拉伯语', group: '国际', cnlid: '2024182001', livePid: '600084782', channelNumber: 25),
    TvChannel(id: 'cgtn-spanish', name: 'CGTN 西班牙语', group: '国际', cnlid: '2024182101', livePid: '600084744', channelNumber: 26),
    TvChannel(id: 'cgtn-documentary', name: 'CGTN 纪录', group: '国际', cnlid: '2024182301', livePid: '600084781', channelNumber: 27),
    TvChannel(id: 'cctv-fyjc', name: 'CCTV 风云剧场', cnlid: '2025637103', livePid: '600099658', preferredDefn: 'shd', channelNumber: 28),
    TvChannel(id: 'cctv-dyjc', name: 'CCTV 第一剧场', cnlid: '2026874203', livePid: '600099655', preferredDefn: 'shd', channelNumber: 29),
    TvChannel(id: 'cctv-hjjc', name: 'CCTV 怀旧剧场', cnlid: '2026874303', livePid: '600099620', preferredDefn: 'shd', channelNumber: 30),
    TvChannel(id: 'beijing', name: '北京卫视', group: '卫视', cnlid: '2024052703', livePid: '600002309', channelNumber: 31),
    TvChannel(id: 'jiangsu', name: '江苏卫视', group: '卫视', cnlid: '2024171103', livePid: '600002521', channelNumber: 32),
    TvChannel(id: 'dongfang', name: '东方卫视', group: '卫视', cnlid: '2024054503', livePid: '600002483', channelNumber: 33),
    TvChannel(id: 'zhejiang', name: '浙江卫视', group: '卫视', cnlid: '2024054703', livePid: '600002520', channelNumber: 34),
    TvChannel(id: 'hunan', name: '湖南卫视', group: '卫视', cnlid: '2024054803', livePid: '600002475', channelNumber: 35),
    TvChannel(id: 'hubei', name: '湖北卫视', group: '卫视', cnlid: '2024171203', livePid: '600002508', channelNumber: 36),
    TvChannel(id: 'guangdong', name: '广东卫视', group: '卫视', cnlid: '2024060903', livePid: '600002485', channelNumber: 37),
    TvChannel(id: 'guangxi', name: '广西卫视', group: '卫视', cnlid: '2024060703', livePid: '600002509', channelNumber: 38),
    TvChannel(id: 'heilongjiang', name: '黑龙江卫视', group: '卫视', cnlid: '2029797003', livePid: '600002498', channelNumber: 39),
    TvChannel(id: 'hainan', name: '海南卫视', group: '卫视', cnlid: '2024055603', livePid: '600002506', channelNumber: 40),
    TvChannel(id: 'chongqing', name: '重庆卫视', group: '卫视', cnlid: '2024061103', livePid: '600002531', channelNumber: 41),
    TvChannel(id: 'shenzhen', name: '深圳卫视', group: '卫视', cnlid: '2024061303', livePid: '600002481', channelNumber: 42),
    TvChannel(id: 'sichuan', name: '四川卫视', group: '卫视', cnlid: '2024061403', livePid: '600002516', channelNumber: 43),
    TvChannel(id: 'henan', name: '河南卫视', group: '卫视', cnlid: '2029797303', livePid: '600002525', channelNumber: 44),
    TvChannel(id: 'fujian', name: '东南卫视', group: '卫视', cnlid: '2024061503', livePid: '600002484', channelNumber: 45),
    TvChannel(id: 'guizhou', name: '贵州卫视', group: '卫视', cnlid: '2024061603', livePid: '600002490', channelNumber: 46),
    TvChannel(id: 'jiangxi', name: '江西卫视', group: '卫视', cnlid: '2024061703', livePid: '600002503', channelNumber: 47),
    TvChannel(id: 'liaoning', name: '辽宁卫视', group: '卫视', cnlid: '2024171303', livePid: '600002505', channelNumber: 48),
    TvChannel(id: 'anhui', name: '安徽卫视', group: '卫视', cnlid: '2024171403', livePid: '600002532', channelNumber: 49),
    TvChannel(id: 'hebei', name: '河北卫视', group: '卫视', cnlid: '2024171503', livePid: '600002493', channelNumber: 50),
    TvChannel(id: 'shandong', name: '山东卫视', group: '卫视', cnlid: '2029787903', livePid: '600002513', channelNumber: 51),
    TvChannel(id: 'tianjin', name: '天津卫视', group: '卫视', cnlid: '2019927003', livePid: '600152137', channelNumber: 52),
    TvChannel(id: 'jilin', name: '吉林卫视', group: '卫视', cnlid: '2025561503', livePid: '600190405', channelNumber: 53),
    TvChannel(id: 'shaanxi', name: '陕西卫视', group: '卫视', cnlid: '2029795103', livePid: '600190400', channelNumber: 54),
    TvChannel(id: 'ningxia', name: '宁夏卫视', group: '卫视', cnlid: '2025608503', livePid: '600190737', channelNumber: 55),
    TvChannel(id: 'inner-mongolia', name: '内蒙古卫视', group: '卫视', cnlid: '2025561203', livePid: '600190401', channelNumber: 56),
    TvChannel(id: 'yunnan', name: '云南卫视', group: '卫视', cnlid: '2025561303', livePid: '600190402', channelNumber: 57),
    TvChannel(id: 'shanxi', name: '山西卫视', group: '卫视', cnlid: '2025560803', livePid: '600190407', channelNumber: 58),
    TvChannel(id: 'qinghai', name: '青海卫视', group: '卫视', cnlid: '2025559103', livePid: '600190406', channelNumber: 59),
    TvChannel(id: 'tibet', name: '西藏卫视', group: '卫视', cnlid: '2025558003', livePid: '600190403', channelNumber: 60),
    TvChannel(id: 'cetv1', name: 'CETV1', group: '教育', cnlid: '2022823801', livePid: '600171827', channelNumber: 61),
    TvChannel(id: 'xinjiang', name: '新疆卫视', group: '卫视', cnlid: '2019927403', livePid: '600152138', channelNumber: 62),
  ];
}

class _AuthResult {
  final String token;
  final String timestamp;
  const _AuthResult(this.token, this.timestamp);
}

class _BkKey {
  final String cKey;
  final String guid;
  final int timestamp;
  final String flowId;

  const _BkKey(this.cKey, this.guid, this.timestamp, this.flowId);
}

class _ProtoTag {
  final int fieldNumber;
  final int wireType;
  const _ProtoTag(this.fieldNumber, this.wireType);
}

/// 央视频节目单是 protobuf 二进制响应。这里仅读取节目单需要的字段，
/// 避免给 API19 设备增加 protobuf runtime 依赖。
class _ProtoReader {
  final Uint8List bytes;
  int offset = 0;

  _ProtoReader(this.bytes);

  bool get isDone => offset >= bytes.length;

  _ProtoTag? readTag() {
    if (isDone) return null;
    final tag = readVarint();
    final fieldNumber = tag >> 3;
    final wireType = tag & 0x07;
    if (fieldNumber == 0) throw const FormatException('protobuf field number is zero');
    return _ProtoTag(fieldNumber, wireType);
  }

  int readVarint() {
    var value = 0;
    var shift = 0;
    while (!isDone && shift < 64) {
      final byte = bytes[offset++];
      value |= (byte & 0x7f) << shift;
      if ((byte & 0x80) == 0) return value;
      shift += 7;
    }
    throw const FormatException('invalid protobuf varint');
  }

  Uint8List readBytes() {
    final length = readVarint();
    if (length < 0 || offset + length > bytes.length) {
      throw const FormatException('invalid protobuf length');
    }
    final value = Uint8List.sublistView(bytes, offset, offset + length);
    offset += length;
    return value;
  }

  String readString() => utf8.decode(readBytes(), allowMalformed: true);

  void skip(int wireType) {
    switch (wireType) {
      case 0:
        readVarint();
        return;
      case 1:
        _skipBytes(8);
        return;
      case 2:
        _skipBytes(readVarint());
        return;
      case 5:
        _skipBytes(4);
        return;
      default:
        throw FormatException('unsupported protobuf wire type: $wireType');
    }
  }

  void _skipBytes(int count) {
    if (count < 0 || offset + count > bytes.length) {
      throw const FormatException('invalid protobuf field length');
    }
    offset += count;
  }
}
