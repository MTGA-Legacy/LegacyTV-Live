import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../tv/models.dart';

class TvPreferences {
  TvPreferences._();
  static late SharedPreferences _prefs;

  static Future<void> init() async => _prefs = await SharedPreferences.getInstance();
  static int get lastChannel => _prefs.getInt('last_channel_number') ?? 1;
  static set lastChannel(int value) => _prefs.setInt('last_channel_number', value);
  static String get providerId => _prefs.getString('provider_id') ?? 'yangshipin';
  static set providerId(String value) => _prefs.setString('provider_id', value);
  static TvQuality get quality => TvQualityLabel.fromKey(_prefs.getString('quality'));
  static set quality(TvQuality value) => _prefs.setString('quality', value.key);
  static bool get autoRetry => _prefs.getBool('auto_retry') ?? true;
  static set autoRetry(bool value) => _prefs.setBool('auto_retry', value);

  static String _programKey(String providerId, String channelId, DateTime date) =>
      'programs_${providerId}_${channelId}_${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';

  static String? cachedPrograms(String providerId, String channelId, DateTime date) => _prefs.getString(_programKey(providerId, channelId, date));
  static Future<void> savePrograms(String providerId, String channelId, DateTime date, String value) => _prefs.setString(_programKey(providerId, channelId, date), value);

  static String _channelKey(String providerId) => 'channels_$providerId';
  static String? cachedChannels(String providerId) => _prefs.getString(_channelKey(providerId));
  static Future<void> saveChannels(String providerId, List<Map<String, dynamic>> channels) => _prefs.setString(_channelKey(providerId), jsonEncode(channels));

  static String _requestKey(String providerId, String channelId) => 'recent_request_${providerId}_$channelId';
  static Map<String, dynamic>? recentRequest(String providerId, String channelId) {
    final value = _prefs.getString(_requestKey(providerId, channelId));
    if (value == null) return null;
    try {
      final decoded = jsonDecode(value);
      return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
    } catch (_) {
      return null;
    }
  }

  static Future<void> saveRecentRequest(String providerId, String channelId, Map<String, dynamic> value) => _prefs.setString(_requestKey(providerId, channelId), jsonEncode(value));

  static Future<void> clearCache() async {
    final keys = _prefs.getKeys().where((key) => key.startsWith('programs_')).toList(growable: false);
    for (final key in keys) {
      await _prefs.remove(key);
    }
  }
}
