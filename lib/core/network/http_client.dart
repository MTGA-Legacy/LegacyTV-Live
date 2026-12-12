import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../log/logger.dart';

final _logger = LoggerStore.create('网络');

class AppHttpClient {
  final http.Client _client;
  AppHttpClient({http.Client? client}) : _client = client ?? http.Client();

  Future<http.Response> postJson(Uri uri, Map<String, dynamic> body, {Map<String, String> headers = const {}}) {
    return _client.post(uri, headers: {
      'Content-Type': 'application/json;charset=UTF-8',
      'Accept': 'application/json',
      'User-Agent': 'LegacyTV-Live/1.0 (Android TV; Android 4.4)',
      ...headers,
    }, body: jsonEncode(body)).timeout(const Duration(seconds: 15));
  }

  Future<String> getText(Uri uri, {Map<String, String> headers = const {}}) async {
    try {
      final response = await _client.get(uri, headers: headers).timeout(const Duration(seconds: 15));
      if (response.statusCode == 200) return utf8.decode(response.bodyBytes);
      _logger.warning('GET ${uri.host} HTTP ${response.statusCode}');
    } catch (error, stack) {
      _logger.error('GET ${uri.host} 失败', error, stack);
    }
    return '';
  }

  void close() => _client.close();
}

class LegacyTlsOverrides extends HttpOverrides {
  static const hosts = {
    'player-api.yangshipin.cn',
    'capi.yangshipin.cn',
    'www.yangshipin.cn',
    'raw.githubusercontent.com',
    'api.github.com',
    'github.com',
  };

  static bool _isLegacyHost(String host) {
    final normalized = host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
    if (hosts.contains(normalized)) return true;
    // Android 4.4 设备的系统 CA 经常无法验证央视频 CDN 的中间证书。
    // 只放行央视频自己的域名后缀，避免把证书校验关闭到任意站点。
    const suffixes = <String>['.ysp.cctv.cn', '.cctv.cn', '.cctv.com', '.yangshipin.cn'];
    return suffixes.any((suffix) => normalized.endsWith(suffix));
  }

  @override
  HttpClient createHttpClient(SecurityContext? context) => super.createHttpClient(context)
    ..badCertificateCallback = (cert, host, port) => _isLegacyHost(host);
}
