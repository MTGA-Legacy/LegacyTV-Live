import 'package:flutter/foundation.dart';
import 'package:talker_flutter/talker_flutter.dart';

import '../debug/diagnostics.dart';

class AppLogger {
  final List<String> prefixes;
  const AppLogger(this.prefixes);

  String _message(Object? message) => '${prefixes.map((e) => '[$e]').join()} $message';
  void debug(Object? message) => LoggerStore.debug(_message(message));
  void info(Object? message) => LoggerStore.info(_message(message));
  void warning(Object? message) => LoggerStore.warning(_message(message));
  void error(Object? message, [Object? error, StackTrace? stack]) => LoggerStore.error(_message(message), error, stack);
}

class LoggerStore {
  static const maxEntries = 300;
  static final List<Map<String, dynamic>> _history = [];
  static Talker? _talker;
  static bool enabled = true;

  static Talker get _logger => _talker ??= TalkerFlutter.init(
        settings: TalkerSettings(enabled: enabled, useHistory: false, useConsoleLogs: enabled),
      );

  static void init() {
    enabled = kDebugMode;
    _talker = TalkerFlutter.init(
      settings: TalkerSettings(enabled: enabled, useHistory: enabled, useConsoleLogs: enabled),
    );
  }

  static AppLogger create(String name) => AppLogger([name]);
  static void debug(Object? message) => _write('debug', message, () => _logger.debug(message));
  static void info(Object? message) => _write('info', message, () => _logger.info(message));
  static void warning(Object? message) => _write('warning', message, () => _logger.warning(message));
  static void error(Object? message, [Object? error, StackTrace? stack]) {
    _record('error', message, error, stack);
    if (enabled) _logger.error(message, error, stack);
  }

  static void _write(String level, Object? message, void Function() sink) {
    _record(level, message, null, null);
    if (enabled) sink();
  }

  static void _record(String level, Object? message, Object? error, StackTrace? stack) {
    _history.add({
      'time': DateTime.now().toIso8601String(),
      'level': level,
      'message': _sanitize(message),
      if (error != null && deepDiagnosticsEnabled) 'exception': _sanitize(error),
      if (stack != null && deepDiagnosticsEnabled) 'stack': '$stack',
    });
    if (_history.length > maxEntries) _history.removeRange(0, _history.length - maxEntries);
  }

  static String _sanitize(Object? value) {
    final text = '$value';
    if (deepDiagnosticsEnabled) return text;
    return text.replaceAll(RegExp(r'https?://[^\s]+'), '[url]');
  }

  static List<Map<String, dynamic>> history({int limit = 200}) {
    final count = limit.clamp(1, maxEntries).toInt();
    final start = _history.length > count ? _history.length - count : 0;
    return _history.sublist(start).map((e) => Map<String, dynamic>.from(e)).toList(growable: false);
  }

  static List<String> lines({int limit = 200}) => history(limit: limit).map((e) {
        final error = e['exception'] == null ? '' : ' | ${e['exception']}';
        return '[${e['time']}] [${e['level']}] ${e['message']}$error';
      }).toList(growable: false);

  static void clear() => _history.clear();
}
