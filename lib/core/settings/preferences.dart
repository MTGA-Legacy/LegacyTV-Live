import 'package:shared_preferences/shared_preferences.dart';

class TvPreferences {
  TvPreferences._();
  static late SharedPreferences _prefs;

  static Future<void> init() async => _prefs = await SharedPreferences.getInstance();
  static int get lastChannel => _prefs.getInt('last_channel_number') ?? 1;
  static set lastChannel(int value) => _prefs.setInt('last_channel_number', value);
}
