/// 编译期开关：所有构建默认关闭，只有显式传入 dart-define 才开启。
///
/// Release 测试包：`--dart-define=LEGACYTV_DEEP_DIAGNOSTICS=true`
/// 正式 Release 不传该参数，因此不会保留底层事件采集。
const bool deepDiagnosticsEnabled =
    bool.fromEnvironment('LEGACYTV_DEEP_DIAGNOSTICS', defaultValue: false);

class DiagnosticsStore {
  static const _maxEvents = 180;
  static final List<Map<String, dynamic>> _events = <Map<String, dynamic>>[];

  static void record(String type, Map<String, dynamic> data) {
    if (!deepDiagnosticsEnabled) return;
    _events.add({
      'time': DateTime.now().toIso8601String(),
      'type': type,
      ...data,
    });
    if (_events.length > _maxEvents) {
      _events.removeRange(0, _events.length - _maxEvents);
    }
  }

  static List<Map<String, dynamic>> events({int limit = 80}) {
    final count = limit.clamp(1, _maxEvents).toInt();
    final start = _events.length > count ? _events.length - count : 0;
    return _events.sublist(start).map(Map<String, dynamic>.from).toList(growable: false);
  }

  static void clear() => _events.clear();
}
