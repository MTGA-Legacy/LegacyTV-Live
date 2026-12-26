import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';

import '../log/logger.dart';
import '../player/tv_player_controller.dart';
import '../tv/models.dart';
import '../tv/tv_store.dart';
import 'diagnostics.dart';
import '../app_info.dart';

class DebugServer {
  static const port = 10381;
  final TvStore store;
  final TvPlayerController player;
  final _logger = LoggerStore.create('调试接口');
  HttpServer? _server;
  Future<void>? _startFuture;
  bool _closing = false;

  DebugServer({required this.store, required this.player});

  String get url => 'http://${_server?.address.address ?? '0.0.0.0'}:$port';

  Future<void> start() {
    if (_server != null) return Future<void>.value();
    return _startFuture ??= _start().whenComplete(() => _startFuture = null);
  }

  Future<void> _start() async {
    if (_closing) return;
    final router = Router()
      ..get('/', _index)
      ..get('/api/debug', (_) => _json({
            'apiVersion': 1,
            'endpoints': ['/api/status', '/api/logs.txt', '/api/debug/player', '/api/debug/player/metrics', '/api/debug/diagnosis', '/api/debug/deep', '/api/debug/deep/clear', '/api/debug/tv'],
          }))
      ..get('/api/status', (_) => _json(_status()))
      ..get('/api/debug/player', (_) => _json(_playerStatus()))
      ..get('/api/debug/player/metrics', (_) => _json(_playerMetrics()))
      ..get('/api/debug/diagnosis', (_) => _json(_diagnosis()))
      ..get('/api/debug/deep', (request) {
        final limit = int.tryParse(request.url.queryParameters['limit'] ?? '') ?? 80;
        return _json({
          'enabled': deepDiagnosticsEnabled,
          'events': DiagnosticsStore.events(limit: limit),
        });
      })
      ..get('/api/debug/deep/clear', _clearDeepDiagnostics)
      ..post('/api/debug/deep/clear', _clearDeepDiagnostics)
      ..get('/api/debug/tv', (_) => _json(_tvStatus()))
      ..get('/api/logs', (request) {
        final limit = int.tryParse(request.url.queryParameters['limit'] ?? '') ?? 200;
        return _json({'logs': LoggerStore.history(limit: limit)});
      })
      ..get('/api/logs.txt', (request) {
        final limit = int.tryParse(request.url.queryParameters['limit'] ?? '') ?? 200;
        return shelf.Response.ok(LoggerStore.lines(limit: limit).join('\n'), headers: {'content-type': 'text/plain; charset=utf-8', 'cache-control': 'no-store'});
      })
      ..post('/api/logs/clear', (_) {
        LoggerStore.clear();
        return _json({'ok': true});
      });
    final handler = const shelf.Pipeline().addMiddleware(shelf.logRequests()).addHandler(router.call);
    for (var attempt = 1; attempt <= 3; attempt++) {
      try {
        _server = await shelf_io.serve(handler, InternetAddress.anyIPv4, port);
        if (_closing) {
          await _server?.close(force: true);
          _server = null;
          return;
        }
        _logger.info('调试接口已启动 $url');
        return;
      } on SocketException catch (error, stack) {
        _server = null;
        if (attempt == 3) {
          // 调试端口不能阻塞主界面启动；重试耗尽后只记录诊断。
          _logger.warning('调试接口启动失败（端口 $port）：${error.message}');
          _logger.debug(stack);
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 300));
      } catch (error, stack) {
        _logger.warning('调试接口启动失败：${error.runtimeType}');
        _logger.debug(stack);
        _server = null;
        return;
      }
    }
  }

  Future<shelf.Response> _index(shelf.Request request) async {
    try {
      return shelf.Response.ok(await rootBundle.loadString('assets/web/index.html'), headers: {'content-type': 'text/html; charset=utf-8'});
    } catch (_) {
      return shelf.Response.ok('LegacyTV Live debug server');
    }
  }

  Map<String, dynamic> _status() => {
        'app': 'LegacyTV Live',
        'versionName': legacyVersionName,
        'versionCode': int.tryParse(legacyVersionCode),
        'provider': store.provider.id,
        'channel': store.current?.name,
        'playerState': player.state.name,
        'playerBackend': player.playerBackend,
        'backgroundPaused': player.backgroundPaused || store.backgroundPaused,
        'decoder': player.decoderMode,
        'quality': store.quality == TvQuality.high ? 'high' : 'standard',
        'targetResolution': store.quality == TvQuality.high ? '1920x1080' : '1280x720',
        'autoRetry': store.autoRetry,
        'networkCachingMs': player.networkCachingMs,
        'codecTuning': player.codecTuning,
        'providerTitle': store.provider.title,
        'deepDiagnostics': deepDiagnosticsEnabled,
        'debugServerRunning': _server != null,
        'server': url,
      };

  Map<String, dynamic> _playerStatus() {
    final base = <String, dynamic>{
        ..._status(),
        'nativeState': player.player.state.toString().split('.').last,
        'currentUrlHost': Uri.tryParse(player.currentUrl)?.host,
        'resolution': {'width': player.resolution.width, 'height': player.resolution.height},
        'aspectRatio': player.aspectRatio,
      };
    if (!deepDiagnosticsEnabled) return {...base, 'deepDiagnostics': false};
    return {
      ...base,
      'deepDiagnostics': true,
      'attempt': player.attempt,
      'videoRenderStart': player.videoRendered,
      'audioRenderStart': player.audioRendered,
      'completed': player.completed,
      'buffering': player.buffering,
      'bufferPercent': player.bufferPercent,
      'currentPositionMs': player.currentPosition.inMilliseconds,
      'bufferPositionMs': player.bufferPosition?.inMilliseconds,
      'positionAgeMs': player.positionAgeMs,
      'bufferingAgeMs': player.bufferingAgeMs,
      'videoStalled': player.videoStalled,
      'audioVideoStalled': player.audioVideoStalled,
      'videoDecodeFps': player.videoDecodeFps,
      'videoOutputFps': player.videoOutputFps,
      'videoMetricsSupported': player.videoMetricsSupported,
      'videoDecodedFrames': player.videoDecodedFrames,
      'videoDisplayedFrames': player.videoDisplayedFrames,
      'videoLostFrames': player.videoLostFrames,
      'videoCachedBytes': player.videoCachedBytes,
      'audioCachedBytes': player.audioCachedBytes,
      'videoCachedPackets': player.videoCachedPackets,
      'audioCachedPackets': player.audioCachedPackets,
      'dropFrameRate': player.dropFrameRate,
      'videoDecoder': player.videoDecoder,
      'seekLoadDurationMs': player.seekLoadDurationMs,
      'videoFpsStallAgeMs': player.videoFpsStallAgeMs,
      'videoCachedDurationMs': player.videoCachedDurationMs,
      'audioCachedDurationMs': player.audioCachedDurationMs,
      'firstVideoFrameDelayMs': player.firstVideoFrameDelayMs,
      'hlsManifest': player.hlsProxy?.diagnostics,
      'liveStreamEnded': player.liveStreamEnded,
      'diagnosis': player.diagnosis,
    };
  }

  Map<String, dynamic> _playerMetrics() => {
        ..._playerStatus(),
        if (deepDiagnosticsEnabled) ...{
          'lastNativeEvent': player.lastNativeEvent,
          'errorMessage': player.errorMessage,
        },
      };

  Map<String, dynamic> _diagnosis() {
    if (!deepDiagnosticsEnabled) {
      return {'enabled': false, 'diagnosis': 'disabled', 'recommendation': '当前构建已关闭底层诊断'};
    }
    final diagnosis = player.diagnosis;
    final recommendation = switch (diagnosis) {
      'network_buffering' => '网络或 CDN 分片供应不足，先观察缓冲百分比和备用地址。',
      'idle' => '播放器处于空闲或后台状态。',
      'player_starting' => '尚未收到本轮视频首帧，请查看清单和分片请求结果。',
      'video_decode_stalled' => '视频输出帧率持续为零或视频位置停滞；优先检查软解负载和视频轨。',
      'audio_video_stalled' => '音频已渲染但视频位置持续不变；优先检查软解负载、视频轨和关键帧。',
      'cdn_manifest_forbidden' => 'CDN 清单返回 401/403；地址接口可能成功，但播放令牌或请求头已失效。',
      'cdn_media_forbidden' => 'CDN 分片或密钥返回 401/403；检查清单鉴权参数继承和令牌有效期。',
      'catchup_completed' => '回看流已到末尾，返回直播或重新选择节目。',
      'live_stream_ended' => '直播流意外结束，播放器正在重新连接；若持续出现请检查 CDN 候选和网络。',
      'player_error' => '播放器进入错误态，检查日志中的播放器错误并切换备用地址。',
      _ => '暂未检测到明确故障。',
    };
    return {
      'diagnosis': diagnosis,
      'recommendation': recommendation,
      'player': _playerMetrics(),
      'tv': {
        'channel': store.current?.name,
        'catchup': store.isCatchup,
        'streamSource': store.stream?.source,
        'lastResolveAt': store.lastResolveAt?.toIso8601String(),
        'nextRefreshAt': store.nextRefreshAt?.toIso8601String(),
        'lastResolveResult': store.lastResolveResult,
        'lastResolveError': store.lastResolveError,
        'lastResolveDurationMs': store.lastResolveDurationMs,
      },
    };
  }

  Map<String, dynamic> _tvStatus() => {
        ..._status(),
        'channelCount': store.channels.length,
        'groups': store.groups,
        'resolving': store.resolving,
        'error': store.error,
        // 完整播放 URL 含短时鉴权令牌，深度诊断也不通过局域网接口公开。
        'streamHost': store.stream == null ? null : Uri.tryParse(store.stream!.url)?.host,
        'streamCandidateCount': store.stream?.candidates.length ?? 0,
        'streamSource': store.stream?.source,
        'catchup': store.isCatchup,
        'playbackTime': store.playbackTime?.toIso8601String(),
        'programCount': store.programs.length,
        'currentProgram': store.currentProgram?.title,
        'lastResolveAt': store.lastResolveAt?.toIso8601String(),
        'nextRefreshAt': store.nextRefreshAt?.toIso8601String(),
        'lastResolveResult': store.lastResolveResult,
        'lastResolveError': deepDiagnosticsEnabled ? store.lastResolveError : null,
        'lastResolveDurationMs': store.lastResolveDurationMs,
        'recentRequest': store.recentRequest,
      };

  shelf.Response _clearDeepDiagnostics(shelf.Request request) {
    DiagnosticsStore.clear();
    return _json({'ok': true, 'enabled': deepDiagnosticsEnabled});
  }

  shelf.Response _json(Object body) => shelf.Response.ok(jsonEncode(body), headers: {'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store'});

  Future<void> close() async {
    _closing = true;
    try {
      await _startFuture;
    } catch (error) {
      _logger.warning('等待调试接口启动结束时发生异常：${error.runtimeType}');
    }
    final server = _server;
    _server = null;
    await server?.close(force: true);
  }
}
